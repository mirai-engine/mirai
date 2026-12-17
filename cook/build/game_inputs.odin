package build

import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mirai:cook/shaders"
import "mirai:kai"
import "mirai:project"
import "mirai:store"
import "mirai:std/base"
import "mirai:std/blake3"
import "mirai:std/serial"
import "mirai:std/subprocess"

// A packaged engine carries its source revision. In a checkout, include local edits too.
engine_revision :: proc(root:string,require_clean:=false) -> string {
    a:=context.temp_allocator
    if project.engine_installed(root) {
        m,e:=project.engine_manifest_read(root)
        if e.code!=.None {return ""}
        return strings.clone(base.text_get(m.commit[:]),a)
    }
    head,out,_,e:=subprocess.exec({command={"git","-C",root,"rev-parse","HEAD"}},a)
    if e!=nil || head.exit_code!=0 {return ""}
    commit:=strings.trim_space(string(out))
    state,changed,_,err:=subprocess.exec({command={"git","-C",root,"--no-optional-locks",
        "status","--porcelain=v1","-z","--no-renames","-uall","--","*.odin","*.slang",
        "*.h","*.c","*.mirai","scripts/setup_game_deps.py"}},a)
    if err!=nil || state.exit_code!=0 {return ""}
    if len(changed)==0 {return commit}
    if require_clean {return ""}
    h:blake3.Hasher
    blake3.update(&h,transmute([]u8)commit)
    rest:=string(changed)
    for record in strings.split_iterator(&rest,"\x00") {
        if record=="" {continue}
        if len(record)<4 || record[2]!=' ' {return ""}
        path:=record[3:]
        blake3.update(&h,transmute([]u8)path)
        blake3.update(&h,[]u8{0})
        hash:blake3.Hash
        if record[0]!='D' && record[1]!='D' {
            contents,re:=os.read_entire_file(project.path(root,path,allocator=a),a)
            if re!=nil {return ""}
            hash=blake3.hash(contents)
        }
        blake3.update(&h,hash[:])
    }
    digest:=blake3.final(&h)
    return string(hex.encode(digest[:20],a))
}

// A separate stat index keeps raw file digests, not the object addresses of a Kai snapshot.
@(private)
GAME_INDEX :: "game-sources.index"

@(private)
game_index_read :: proc(path:string) -> kai.Stat_Index {
    data,e:=serial.file_read(path,context.temp_allocator,limit=128<<20)
    if e!=.None || len(data)<size_of(blake3.Hash) {return {}}
    bytes:=data[size_of(blake3.Hash):]
    checksum:=blake3.hash(bytes)
    if !slice.equal(data[:len(checksum)],checksum[:]) {return {}}
    index:kai.Stat_Index
    if kai.stat_decode(bytes,&index)!=.None {return {}}
    return index
}

@(private)
game_index_write :: proc(path:string,index:^kai.Stat_Index) {
    data,e:=kai.stat_encode(index,context.temp_allocator)
    if e!=.None || base.make_directory_all(os.dir(path))!=nil {return}
    checksum:=blake3.hash(data)
    f,err:=serial.file_atomic_begin(path)
    if err!=.None {return}
    if !serial.file_atomic_write(&f,checksum[:]) || !serial.file_atomic_write(&f,data) {
        serial.file_atomic_abort(&f)
        return
    }
    _=serial.file_atomic_commit(&f)
}

// The shipped fingerprint alone cannot detect edits made before the next cook.
release_sources :: proc(owner,engine_root:string,hashed:^int=nil) -> string {
    a:=context.temp_allocator
    context.allocator=a
    if hashed!=nil {hashed^=0}
    revision:=engine_revision(engine_root if engine_root!="" else project.engine_root_find("",a))
    if revision=="" {return ""}
    Input :: struct {path,relative:string,row:kai.Stat_Row}
    paths:=make([dynamic]Input,a)
    now:=time.now()._nsec
    walker:=os.walker_create(owner)
    defer os.walker_destroy(&walker)
    for f in os.walker_walk(&walker) {
        if f.fullpath=="" {return ""}
        if f.type==.Directory {
            if project.path_same(os.dir(f.fullpath),owner) {
                switch f.name {
                case "game","assets","shaders","plugins","settings":
                case: os.walker_skip_dir(&walker)
                }
            } else if strings.has_prefix(f.name,".") {os.walker_skip_dir(&walker)}
            continue
        }
        if f.type!=.Regular || strings.has_suffix(f.name,"_test.odin") {continue}
        // The first build generates bindings from the Slang inputs in this same snapshot.
        if f.name==shaders.BINDINGS_FILE && os.base(os.dir(f.fullpath))==shaders.BINDINGS_FOLDER {
            continue
        }
        if project.path_same(os.dir(f.fullpath),owner) && !strings.has_suffix(f.name,".mirai") {
            continue
        }
        path,e:=strings.clone(f.fullpath,a)
        if e!=nil {return ""}
        relative:=slashes(path[len(owner):],a)
        row:=kai.Stat_Row{size=u64(f.size),mtime_ns=f.modification_time._nsec,inode=u64(f.inode)}
        if _,err:=append(&paths,Input{path,relative,row});err!=nil {return ""}
    }
    if _,e:=os.walker_error(&walker);e!=nil {return ""}
    slice.sort_by(paths[:],proc(x,y:Input) -> bool {return x.relative<y.relative})
    cache:=project.cache_path(owner,GAME_INDEX,allocator=a)
    previous:=game_index_read(cache)
    next:kai.Stat_Index
    changed:=false
    h:blake3.Hasher
    blake3.update(&h,transmute([]u8)revision)
    for input in paths {
        key:=strings.trim_prefix(input.relative,"/")
        row:=input.row
        // Cache only settled, non-empty files. A newly written file may change in the same tick.
        stable:=row.size>0 && row.mtime_ns<now-kai.SETTLED_NANOSECONDS && kai.path_valid(key)
        hash,known:=kai.stat_cached(&previous,key,row.size,row.mtime_ns,row.inode,false)
        if !stable || !known {
            if hashed!=nil {hashed^+=1}
            f,e:=os.open(input.path)
            if e!=nil {return ""}
            defer os.close(f)
            content:blake3.Hasher
            buf:[65536]u8
            for {
                n,re:=os.read(f,buf[:])
                if n>0 && !blake3.update(&content,buf[:n]) {return ""}
                if re==.EOF || n==0 && re==nil {break}
                if re!=nil {return ""}
            }
            if content.length!=row.size {return ""}
            hash=store.Hash(blake3.final(&content))
            changed=changed || stable
        }
        if stable {
            row.path_at,row.path_len,row.address=u32(len(next.pool)),u16(len(key)),hash
            if _,e:=append(&next.pool,key);e!=nil {return ""}
            if _,e:=append(&next.rows,row);e!=nil {return ""}
        }
        blake3.update(&h,transmute([]u8)input.relative)
        blake3.update(&h,hash[:])
    }
    if changed || len(previous.rows)!=len(next.rows) {game_index_write(cache,&next)}
    digest:=blake3.final(&h)
    return string(hex.encode(digest[:],a))
}

@(private)
GAME_RECEIPT :: ".mirai/cache/game.inputs"

@(private)
Game_Proof :: struct {
    hash:blake3.Hasher,
    manifest,receipt,play,entry:string,
}

@(private)
game_receipt :: proc(inputs:string,target:kai.Release_Target,optimized:bool,digest:blake3.Hash) -> string {
    names:=kai.RELEASE_TARGETS
    hash:=digest
    return fmt.tprintf("%s %s %s %t %s",project.ENGINE_VERSION,names[target],inputs,optimized,
                       string(hex.encode(hash[:],context.temp_allocator)))
}

game_receipt_write :: proc(folder,inputs:string,target:kai.Release_Target,optimized:bool) -> bool {
    file:=project.path(folder,GAME_RECEIPT,allocator=context.temp_allocator)
    // An unversioned local build must never retain a receipt from a previous build.
    if inputs=="" {return !os.exists(file) || os.remove(file)==nil}
    if base.make_directory_all(os.dir(file))!=nil {return false}
    info,e:=release_build(folder,"","","",target==.Windows_X86_64,omit_receipt=true)
    if e!=.None {return false}
    text:=game_receipt(inputs,target,optimized,info.digest)
    return serial.file_write_atomic(file,transmute([]u8)text)==.None
}

// Validate the bytes being signed, including platforms supplied by another machine.
game_archive_check :: proc(archive:string,digest:blake3.Hash,entry,game_id,inputs:string,
                           target:kai.Release_Target,public:bool,mode:^bool=nil) -> string {
    file,e:=os.open(archive)
    if e!=nil {return "Cannot read game archive"}
    defer os.close(file)
    proof:Game_Proof
    if err:=release_scan(file,digest,"",kai.RELEASE_BYTES_MAX,1000000,&proof);err!=.None {
        return fmt.tprintf("Invalid game archive: %v",err)
    }
    m,err:=project.manifest_parse(proof.manifest)
    if err.code!=.None || base.text_get(m.game_id[:])!=game_id {
        return "project.mirai is invalid or has a different game_id"
    }
    if !strings.has_prefix(proof.play,fmt.tprintf("%s\n\n",game_id)) {
        return "Invalid Play game_id or release template"
    }
    buffer:[len(project.Name)]u8
    name:=project.executable_name(&m,buffer[:])
    suffix:=target==.Windows_X86_64?".exe":""
    if proof.entry!=entry || entry!=fmt.tprintf("%s%s",name,suffix) {return "Invalid game executable"}
    if proof.receipt=="" {return "Missing build receipt. Rebuild with mirai build game"}
    fields:=strings.fields(proof.receipt,context.temp_allocator)
    if len(fields)!=5 {return "Invalid build receipt"}
    optimized:=fields[3]=="true"
    if mode!=nil {mode^=optimized}
    if public && !optimized {return "Public builds require mirai build game --release"}
    if proof.receipt!=game_receipt(inputs,target,optimized,blake3.final(&proof.hash)) {
        return "Build target, engine version, project inputs or shipped files changed. Rebuild the game"
    }
    return ""
}
