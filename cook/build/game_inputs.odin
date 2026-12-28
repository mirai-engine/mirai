package build

import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mirai:cook/shaders"
import "mirai:kai"
import "mirai:online"
import "mirai:project"
import "mirai:store"
import "mirai:std/base"
import "mirai:std/blake3"
import "mirai:std/serial"
import "mirai:std/subprocess"

// A packaged engine carries its source revision. In a checkout, include local edits too.
engine_revision :: proc(root:string,require_clean:=false,unversioned:^bool=nil) -> string {
    if unversioned!=nil {unversioned^=false}
    a:=context.temp_allocator
    if project.engine_installed(root) {
        m,e:=project.engine_manifest_read(root)
        if e.code!=.None {return ""}
        return strings.clone(base.text_get(m.commit[:]),a)
    }
    head,out,_,e:=subprocess.exec({command={"git","-C",root,"rev-parse","HEAD"}},a)
    if e!=nil || head.exit_code!=0 {
        if unversioned!=nil {unversioned^=true}
        return ""
    }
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

// Local entries cover files missing from Kai or found stale by publication.
@(private)
GAME_INDEX :: "game-sources.index"

@(private)
GAME_INDEX_MAGIC :: [4]u8{'G','S','I','2'}

@(private)
Game_Index_Header :: struct #packed {
    magic:[4]u8,
    selection,inputs:store.Hash,
}

@(private)
Game_Index :: struct {
    using header:Game_Index_Header,
    local:kai.Stat_Index,
}

@(private)
game_index_read :: proc(path:string) -> (result:Game_Index) {
    data,e:=serial.file_read(path,context.temp_allocator,limit=128<<20)
    if e!=.None || len(data)<size_of(blake3.Hash)+size_of(Game_Index_Header) {return}
    payload:=data[size_of(blake3.Hash):]
    checksum:=blake3.hash(payload)
    if !slice.equal(data[:len(checksum)],checksum[:]) {return}
    copy(mem.ptr_to_bytes(&result.header),payload)
    if result.magic!=GAME_INDEX_MAGIC || kai.stat_decode(payload[size_of(Game_Index_Header):],&result.local)!=.None {return {}}
    return
}

@(private)
game_index_write :: proc(path:string,index:^Game_Index) {
    data,e:=kai.stat_encode(&index.local,context.temp_allocator)
    if e!=.None || os.make_directory_all(os.dir(path))!=nil {return}
    bytes,err:=make([]u8,size_of(blake3.Hash)+size_of(Game_Index_Header)+len(data),context.temp_allocator)
    if err!=nil {return}
    payload:=bytes[size_of(blake3.Hash):]
    index.magic=GAME_INDEX_MAGIC
    copy(payload,mem.ptr_to_bytes(&index.header))
    copy(payload[size_of(Game_Index_Header):],data)
    checksum:=blake3.hash(payload)
    copy(bytes,checksum[:])
    _=serial.file_write_atomic(path,bytes)
}

// The shipped fingerprint alone cannot detect edits made before the next cook.
release_sources :: proc(owner,engine_root:string,hashed:^int=nil,snapshot:=kai.Snapshot_Index{},
                        verified:^kai.Stat_Index=nil,unversioned:^bool=nil) -> string {
    a:=context.temp_allocator
    context.allocator=a
    verify:=verified!=nil
    if verify {verified^={}}
    if hashed!=nil {hashed^=0}
    if unversioned!=nil {unversioned^=false}
    cache:=project.cache_path(owner,GAME_INDEX,allocator=a)
    previous:=game_index_read(cache)
    Input :: struct {path,relative:string,row:kai.Stat_Row}
    paths:=make([dynamic]Input,a)
    current:=snapshot
    covered:=current.tree!={} && current.record!={}
    selected,err:=make([]u8,(len(current.files.rows)+7)/8,a)
    if err!=nil {return ""}
    now:=time.now()._nsec
    walker:=os.walker_create(owner)
    defer os.walker_destroy(&walker)
    for f in base.source_walk(&walker) {
        if f.type==.Directory {
            if project.path_same(os.dir(f.fullpath),owner) {
                switch f.name {
                case "game","assets","shaders","plugins","settings":
                case: os.walker_skip_dir(&walker)
                }
            }
            continue
        }
        if strings.has_suffix(f.name,"_test.odin") {continue}
        // The first build generates bindings from the Slang inputs in this same snapshot.
        if f.name==shaders.BINDINGS_FILE && os.base(os.dir(f.fullpath))==shaders.BINDINGS_FOLDER {
            continue
        }
        if project.path_same(os.dir(f.fullpath),owner) && !strings.has_suffix(f.name,".mirai") {
            continue
        }
        path,e:=strings.clone(f.fullpath,a)
        if e!=nil {return ""}
        relative:=strings.trim_prefix(slashes(path[len(owner):],a),"/")
        row:=kai.Stat_Row{size=u64(f.size),mtime_ns=f.modification_time._nsec,inode=u64(f.inode)}
        at:int
        if address,ok:=kai.snapshot_file(&current,relative,f,&at);ok {
            // A full read may have disproved a Kai hit with the same timestamp and inode.
            local,known:=kai.stat_cached(&previous.local,relative,row.size,row.mtime_ns,row.inode,false)
            if !verify && known && local!=address {
                covered=false
            } else {
                selected[at/8]|=1<<uint(at%8)
                row.address=address
            }
        } else {covered=false}
        if _,err:=append(&paths,Input{path,relative,row});err!=nil {return ""}
    }
    if _,e:=os.walker_error(&walker);e!=nil {return ""}
    next:Game_Index
    // A tree may include editor files. Bind the projection to exactly the rows still on disk.
    if covered {
        key:blake3.Hasher
        blake3.update(&key,current.tree[:])
        blake3.update(&key,current.record[:])
        blake3.update(&key,selected)
        next.selection=store.Hash(blake3.final(&key))
        if !verify && previous.selection==next.selection {
            return game_revision(owner,engine_root,previous.inputs,unversioned)
        }
    }
    slice.sort_by(paths[:],proc(x,y:Input) -> bool {return x.relative<y.relative})
    writer:store.Object_Writer
    buf:[65536]u8
    started:=false
    defer if started {store.object_writer_destroy(&writer)}
    h:blake3.Hasher
    for input in paths {
        key,row:=input.relative,input.row
        if verify || row.address=={} {
            // Racy files are read again until their timestamp settles.
            stable:=row.mtime_ns<now-kai.SETTLED_NANOSECONDS && kai.path_valid(key)
            hash,known:=kai.stat_cached(&previous.local,key,row.size,row.mtime_ns,row.inode,false)
            if verify || !stable || !known {
                if !started {
                    if kai.address_writer_init(&writer,a)!=.None {return ""}
                    started=true
                }
                if hashed!=nil {hashed^+=1}
                hash,known=kai.file_address(&writer,buf[:],input.path,row.size)
                if !known {return ""}
            }
            row.address=hash
            if hash!=input.row.address {next.selection={}}
            if stable && hash!=input.row.address && !kai.stat_append(&next.local,key,row) {return ""}
            if verify && current.tree!={} && kai.path_valid(key) && !kai.stat_append(verified,key,row) {
                return ""
            }
        }
        blake3.update(&h,transmute([]u8)key)
        blake3.update(&h,[]u8{0})
        blake3.update(&h,row.address[:])
    }
    next.inputs=store.Hash(blake3.final(&h))
    if started || previous.selection!=next.selection || len(previous.local.rows)!=len(next.local.rows) {
        game_index_write(cache,&next)
    }
    return game_revision(owner,engine_root,next.inputs,unversioned)
}

@(private)
game_revision :: proc(owner,root:string,inputs:store.Hash,unversioned:^bool) -> string {
    path:=root if root!="" else project.engine_root_find("",context.temp_allocator)
    engine:=engine_revision(path,unversioned=unversioned)
    if engine=="" {return ""}
    h:blake3.Hasher
    blake3.update(&h,transmute([]u8)engine)
    m,e:=project.manifest_read(project.path(owner,project.PROJECT_FILE,allocator=context.temp_allocator))
    if e.code==.None {
        // A capture or a PNG outside assets/ can change without a source tree change.
        if cover:=game_cover(owner,&m);len(cover)>0 {blake3.update(&h,cover)}
    }
    hash:=inputs
    blake3.update(&h,hash[:])
    digest:=blake3.final(&h)
    return string(hex.encode(digest[:],context.temp_allocator))
}

@(private)
GAME_RECEIPT :: ".mirai/cache/game.inputs"

@(private)
game_receipt :: proc(inputs:string,target:online.Release_Target,optimized:bool,tree:store.Hash) -> string {
    names:=online.RELEASE_TARGETS
    hash:=tree
    return fmt.tprintf("%s %s %s %t %s",project.ENGINE_VERSION,names[target],inputs,optimized,
                       string(hex.encode(hash[:],context.temp_allocator)))
}

game_receipt_write :: proc(folder,inputs:string,target:online.Release_Target,optimized:bool) -> bool {
    file:=project.path(folder,GAME_RECEIPT,allocator=context.temp_allocator)
    // An unversioned local build must never retain a receipt from a previous build.
    if inputs=="" {return !os.exists(file) || os.remove(file)==nil}
    if os.make_directory_all(os.dir(file))!=nil {return false}
    files,_,e:=release_files(nil,folder,"","",target==.Windows_X86_64,omit_receipt=true)
    if e!=.None {return false}
    tree,te:=kai.tree_build(nil,files)
    if te!=.None {return false}
    text:=game_receipt(inputs,target,optimized,tree)
    return serial.file_write_atomic(file,transmute([]u8)text)==.None
}

// Whether the folder at tree, which is to be signed, is a build of the project for target,
// also when another machine made it.
game_tree_check :: proc(s:^store.Store,tree:store.Hash,entry,game_id,inputs:string,
                        target:online.Release_Target,mode:^bool=nil) -> string {
    a:=context.temp_allocator
    files:=make([dynamic]kai.File,a)
    if e:=kai.tree_files(s,tree,&files,a);e!=.None {return fmt.tprintf("Invalid game files: %s",kai.error_text(e))}
    texts:[3]string // of the receipt, the manifest and mirai.play
    own:=make([]kai.File,len(files),a)
    count:=0
    starts:=false
    for f in files {
        starts||=f.path==entry && f.kind==.Executable
        for name,i in ([3]string{GAME_RECEIPT,project.PROJECT_FILE,"mirai.play"}) {
            if f.path!=name || f.size==0 {continue}
            if f.size>1<<20 {return fmt.tprintf("%s is too large",name)}
            o,oe:=store.object_open(s,f.address)
            if oe!=.None {return "Cannot read the game's files back"}
            defer store.object_close(&o)
            bytes:=make([]u8,int(f.size),a)
            if store.object_read(&o,0,bytes)!=.None {return "Cannot read the game's files back"}
            texts[i]=string(bytes)
        }
        if f.path!=GAME_RECEIPT && f.path!="mirai.play" {own[count]=f;count+=1}
    }
    m,err:=project.manifest_parse(texts[1])
    if err.code!=.None || base.text_get(m.game_id[:])!=game_id {
        return "project.mirai is invalid or has a different game_id"
    }
    if !strings.has_prefix(texts[2],fmt.tprintf("%s\n\n",game_id)) {
        return "Invalid Play game_id or release template"
    }
    buffer:[len(project.Name)]u8
    name:=project.executable_name(&m,buffer[:])
    suffix:=target==.Windows_X86_64?".exe":""
    if !starts || entry!=fmt.tprintf("%s%s",name,suffix) {return "Invalid game executable"}
    if texts[0]=="" {return "Missing build receipt. Rebuild with mirai build game"}
    fields:=strings.fields(texts[0],a)
    if len(fields)!=5 {return "Invalid build receipt"}
    optimized:=fields[3]=="true"
    if mode!=nil {mode^=optimized}
    built,te:=kai.tree_build(nil,own[:count])
    if te!=.None || texts[0]!=game_receipt(inputs,target,optimized,built) {
        return "Build target, engine version, project inputs or shipped files changed. Rebuild the game"
    }
    return ""
}
