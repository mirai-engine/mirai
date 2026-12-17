package build

import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "mirai:cook/shaders"
import "mirai:kai"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/blake3"
import "mirai:std/serial"

// The shipped fingerprint alone cannot detect edits made before the next cook.
release_sources :: proc(owner:string) -> string {
    a:=context.temp_allocator
    paths:=make([dynamic]string,a)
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
        if _,err:=append(&paths,path);err!=nil {return ""}
    }
    if _,e:=os.walker_error(&walker);e!=nil {return ""}
    slice.sort(paths[:])
    h:blake3.Hasher
    for path in paths {
        f,e:=os.open(path)
        if e!=nil {return ""}
        defer os.close(f)
        content:blake3.Hasher
        buf:[65536]u8
        for {
            n,re:=os.read(f,buf[:])
            if n>0 {blake3.update(&content,buf[:n])}
            if re==.EOF || n==0 && re==nil {break}
            if re!=nil {return ""}
        }
        hash:=blake3.final(&content)
        relative:=slashes(path[len(owner):],a)
        blake3.update(&h,transmute([]u8)relative)
        blake3.update(&h,hash[:])
    }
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
    if inputs=="" || base.make_directory_all(os.dir(file))!=nil {return false}
    info,e:=release_build(folder,"","","",target==.Windows_X86_64,omit_receipt=true)
    if e!=.None {return false}
    text:=game_receipt(inputs,target,optimized,info.digest)
    return serial.file_write_atomic(file,transmute([]u8)text)==.None
}

// Validate the bytes being signed, including platforms supplied by another machine.
game_archive_check :: proc(archive:string,digest:blake3.Hash,entry,game_id,inputs:string,
                           target:kai.Release_Target,public:bool) -> string {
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
    if public && !optimized {return "Public builds require mirai build game --release"}
    if proof.receipt!=game_receipt(inputs,target,optimized,blake3.final(&proof.hash)) {
        return "Build target, engine version, project inputs or shipped files changed. Rebuild the game"
    }
    return ""
}
