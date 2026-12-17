package build

import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "mirai:project"
import "mirai:std/blake3"
import "mirai:std/serial"

Release_Pack_Info :: struct {
    entry_path: string, // Owned by the caller's allocator.
    file_count: int,
    uncompressed_bytes, archive_bytes: i64,
    digest: blake3.Hash,
}

Release_Pack_Error :: enum {
    None, IO, Out_Of_Memory, Unsafe_Path, Source_Or_Secret, Invalid_Entry,
    Bad_Magic, Version_Mismatch, Corrupt, Digest_Mismatch, Limit, Already_Installed,
}

// MREL v1. Each record is followed by its UTF-8 path and raw file bytes.
// The signed release manifest carries the digest of the entire stream.
@(private)
Release_Header :: struct #packed {
    magic: [4]u8,
    version, files, entry: u32le,
}

@(private)
Release_Record :: struct #packed {
    length, executable: u16le,
    size: u64le,
}

@(private)
RELEASE_MAGIC :: [4]u8{'M','R','E','L'}
@(private)
RELEASE_PATH_MAX :: 4096

@(private)
release_path_check :: proc(path:string) -> Release_Pack_Error {
    if path=="" || len(path)>RELEASE_PATH_MAX || !utf8.valid_string(path) {return .Unsafe_Path}
    buffer:[RELEASE_PATH_MAX]u8
    start:=0
    mirai:=false
    for i in 0..=len(path) {
        if i<len(path) && path[i]!='/' {
            c:=path[i]
            if c<32 || strings.index_byte(`\:*?"<>|`,c)>=0 {return .Unsafe_Path}
            buffer[i]=c+32 if 'A'<=c && c<='Z' else c
            continue
        }
        if start==i || path[i-1]=='.' || path[i-1]==' ' {return .Unsafe_Path}
        part:=string(buffer[start:i])
        stem,_,_:=strings.partition(part,".")
        switch strings.trim_right(stem," ") {
        case "nul","aux","prn","con","conin$","conout$": return .Unsafe_Path
        }
        if len(stem)==4 && (stem[:3]=="com" || stem[:3]=="lpt") && '0'<=stem[3] && stem[3]<='9' {
            return .Unsafe_Path
        }
        if mirai && part!="cache" {return .Source_Or_Secret}
        mirai=false
        switch part {
        case "src",".git",".env","key","cook.mirai","plugin.mirai": return .Source_Or_Secret
        case ".mirai":
            if start!=0 {return .Source_Or_Secret}
            mirai=true
        }
        if strings.has_prefix(part,".env.") {return .Source_Or_Secret}
        switch filepath.ext(part) {
        case ".odin",".slang",".key",".pem",".pdb": return .Source_Or_Secret
        }
        start=i+1
    }
    return .None
}

@(private)
release_id_valid :: proc(id:string) -> bool {
    return !strings.contains(id,"/") && release_path_check(id)==.None
}

release_install_dir :: proc(root,game_id,release_id:string,allocator:=context.allocator) -> string {
    if root=="" || !release_id_valid(game_id) || !release_id_valid(release_id) {return ""}
    return project.path(root,game_id,"releases",release_id,allocator=allocator)
}

release_saves_dir :: proc(root,game_id:string,allocator:=context.allocator) -> string {
    if root=="" || !release_id_valid(game_id) {return ""}
    return project.path(root,game_id,"saves",allocator=allocator)
}

@(private)
Release_Stream :: struct {
    hash: blake3.Hasher,
    output: ^serial.Atomic_File,
}

// The same stream feeds a fingerprint, an archive, or a staged install.
@(private)
release_emit :: proc(s:^Release_Stream,data:[]u8) -> bool {
    return blake3.update(&s.hash,data) && (s.output==nil || serial.file_atomic_write(s.output,data))
}

@(private)
release_transfer :: proc(s:^Release_Stream,file:^os.File,size:i64,content:^blake3.Hasher=nil) -> bool {
    buffer:[64<<10]u8
    for remaining:=size;remaining>0; {
        chunk:=buffer[:min(i64(len(buffer)),remaining)]
        n,err:=os.read_full(file,chunk)
        if err!=nil || n!=len(chunk) || !release_emit(s,chunk) {return false}
        if content!=nil && !blake3.update(content,chunk) {return false}
        remaining-=i64(n)
    }
    return true
}

@(private)
release_build :: proc(
    shipped,archive,entry:string,play:string,windows:bool,installed:=false,omit_receipt:=false,
) -> (info:Release_Pack_Info,error:Release_Pack_Error) {
    Item :: struct {name:string, record:Release_Record}
    a:=context.temp_allocator
    if shipped=="" || strings.contains(shipped,"\x00") {return {},.Unsafe_Path}
    folder,err:=os.lstat(shipped,a)
    if err!=nil || folder.type!=.Directory {return {},.Unsafe_Path}
    root:=project.path_absolute(shipped,a)
    if root=="" {return {},.IO}
    files:=make([dynamic]Item,a)
    walker:=os.walker_create(root)
    defer os.walker_destroy(&walker)
    found_play,found_source:=false,false
    for f in os.walker_walk(&walker) {
        if f.fullpath=="" {return {},.IO}
        name,e:=os.get_relative_path(root,f.fullpath,a)
        if e!=nil {return {},.IO}
        when ODIN_OS==.Windows {name=slashes(name,a)}
        if check:=release_path_check(name);check!=.None {return {},check}
        if f.type==.Directory {continue}
        if f.type!=.Regular {return {},.Unsafe_Path}
        if omit_receipt && name==GAME_RECEIPT {continue}
        executable:=.Execute_User in f.mode
        if windows {executable=strings.equal_fold(filepath.ext(name),".exe")}
        if installed && name=="mirai.play" {
            found_play=true
            continue
        }
        if installed && name==PLAY_SOURCE {
            found_source=true
            continue
        }
        if play!="" && (strings.equal_fold(name,"mirai.play") ||
                        strings.equal_fold(name,PLAY_SOURCE)) {return {},.Unsafe_Path}
        record:=Release_Record{u16le(len(name)),u16le(executable),u64le(f.size)}
        if _,ae:=append(&files,Item{name,record});ae!=nil {return {},.Out_Of_Memory}
        if f.size<0 || f.size>max(i64)-info.uncompressed_bytes {return {},.Limit}
        info.uncompressed_bytes+=f.size
    }
    if _,e:=os.walker_error(&walker);e!=nil {return {},.IO}
    if installed && !(found_play && found_source) {return {},.Corrupt}
    if play!="" {
        if i64(len(play))>max(i64)-info.uncompressed_bytes {return {},.Limit}
        item:=Item{"mirai.play",{len("mirai.play"),0,u64le(len(play))}}
        if _,e:=append(&files,item);e!=nil {return {},.Out_Of_Memory}
        info.uncompressed_bytes+=i64(len(play))
    }
    if len(files)>int(max(u32)) {return {},.Limit}
    slice.sort_by(files[:],proc(a,b:Item) -> bool {return a.name<b.name})
    wanted:=entry
    if wanted=="" {
        m,me:=project.manifest_read(project.path(root,project.PROJECT_FILE,allocator=a))
        if me.code!=.None {return {},.Invalid_Entry}
        buffer:[len(project.Name)]u8
        name:=project.executable_name(&m,buffer[:])
        wanted=strings.concatenate({name,windows?".exe":""},a)
    }
    header:=Release_Header{RELEASE_MAGIC,1,u32le(len(files)),0}
    for &f,i in files {
        // A Windows staging directory cannot carry the Unix entry's execute bit.
        when ODIN_OS==.Windows {
            if !windows {f.record.executable=u16le(f.name==wanted)}
        }
        if f.name==wanted && f.record.executable==1 {
            header.entry=u32le(i)
            info.entry_path=f.name
        }
    }
    if info.entry_path=="" {return {},.Invalid_Entry}
    info.file_count=len(files)
    stream:Release_Stream
    out:serial.Atomic_File
    if archive!="" {
        if strings.contains(archive,"\x00") {return {},.Unsafe_Path}
        target:=project.path_absolute(archive,a)
        if target=="" || len(target)>len(root) && target[len(root)]=='/' &&
           project.path_same(target[:len(root)],root) {
            return {},.Unsafe_Path
        }
        opened,e:=serial.file_atomic_begin(archive)
        if e!=.None {return {},.IO}
        out=opened
        stream.output=&out
    }
    defer if out.file!=nil {serial.file_atomic_abort(&out)}
    // The receipt covers file records only. Adding the receipt and Play changes the header.
    if !omit_receipt && !release_emit(&stream,mem.ptr_to_bytes(&header)) {return {},.IO}
    for &f in files {
        if !release_emit(&stream,mem.ptr_to_bytes(&f.record)) ||
           !release_emit(&stream,transmute([]u8)f.name) {return {},.IO}
        if play!="" && f.name=="mirai.play" {
            if !release_emit(&stream,transmute([]u8)play) {return {},.IO}
            continue
        }
        file,e:=os.open(project.path(root,f.name,allocator=a))
        if e!=nil {return {},.IO}
        defer os.close(file)
        size,se:=os.file_size(file)
        if se!=nil || size!=i64(f.record.size) {return {},.IO}
        if !release_transfer(&stream,file,size) {return {},.IO}
    }
    if out.file!=nil && serial.file_atomic_commit(&out)!=.None {return {},.IO}
    info.archive_bytes=i64(stream.hash.length)
    info.digest=blake3.final(&stream.hash)
    return
}

// By default use the same launch name as target_output. The returned entry_path
// belongs to allocator. The caller supplies a completed, quiescent build.
release_pack_dir :: proc(
    shipped_dir,out_archive_path:string,entry_path:="",allocator:=context.allocator,
    play:="",windows:=ODIN_OS==.Windows,
) -> (Release_Pack_Info,Release_Pack_Error) {
    if out_archive_path=="" {return {},.Unsafe_Path}
    info,error:=release_build(shipped_dir,out_archive_path,entry_path,play,windows)
    if error!=.None {return {},error}
    path,e:=strings.clone(info.entry_path,allocator)
    if e!=nil {return {},.Out_Of_Memory}
    info.entry_path=path
    return info,.None
}

release_inputs_fingerprint :: proc(
    shipped_dir:string,entry_path:="",play:="",windows:=ODIN_OS==.Windows,
) -> (blake3.Hash,bool) {
    info,error:=release_build(shipped_dir,"",entry_path,play,windows)
    return info.digest,error==.None
}

@(private)
release_read :: proc(s:^Release_Stream,file:^os.File,buf:[]u8) -> bool {
    n,e:=os.read_full(file,buf)
    return e==nil && n==len(buf) && blake3.update(&s.hash,buf)
}

@(private)
release_scan :: proc(
    file:^os.File,digest:blake3.Hash,stage:string,limit:i64,count:int,proof:^Game_Proof=nil,
) -> Release_Pack_Error {
    s:Release_Stream
    h:Release_Header
    if !release_read(&s,file,mem.ptr_to_bytes(&h)) {return .Corrupt}
    if h.magic!=RELEASE_MAGIC {return .Bad_Magic}
    if h.version!=1 {return .Version_Mismatch}
    if h.entry>=h.files {return .Invalid_Entry}
    if limit<0 || int(h.files)>count {return .Limit}
    size,se:=os.file_size(file)
    if se!=nil || size<0 {return .IO}
    remaining:=limit
    names:[2][RELEASE_PATH_MAX]u8
    previous:string
    for i in 0..<int(h.files) {
        r:Release_Record
        if !release_read(&s,file,mem.ptr_to_bytes(&r)) || r.executable>1 {return .Corrupt}
        if i==int(h.entry) && r.executable!=1 {return .Invalid_Entry}
        if r.length==0 || r.length>RELEASE_PATH_MAX {return .Unsafe_Path}
        buf:=names[i%2][:int(r.length)]
        if !release_read(&s,file,buf) {return .Corrupt}
        path:=string(buf)
        release_path_check(path) or_return
        if path<=previous {return .Unsafe_Path}
        previous=path
        if u64(r.size)>u64(remaining) {return .Limit}
        if s.hash.length>u64(size) || u64(r.size)>u64(size)-s.hash.length {return .Corrupt}
        remaining-=i64(r.size)
        content:^blake3.Hasher
        if proof!=nil {
            if i==int(h.entry) {proof.entry=strings.clone(path,context.temp_allocator)}
            if path!=GAME_RECEIPT && path!="mirai.play" {
                content=&proof.hash
                if !blake3.update(content,mem.ptr_to_bytes(&r)) ||
                   !blake3.update(content,buf) {return .Limit}
            }
            if path==GAME_RECEIPT || path==project.PROJECT_FILE || path=="mirai.play" {
                if r.size>1<<20 {return .Limit}
                data,err:=make([]u8,int(r.size),context.temp_allocator)
                if err!=nil {return .Out_Of_Memory}
                if !release_read(&s,file,data) {return .Corrupt}
                if content!=nil && !blake3.update(content,data) {return .Limit}
                switch path {
                case GAME_RECEIPT: proof.receipt=string(data)
                case project.PROJECT_FILE: proof.manifest=string(data)
                case "mirai.play": proof.play=string(data)
                }
                continue
            }
        }
        output:serial.Atomic_File
        if stage!="" {
            to,ae:=strings.concatenate({stage,"/",path},context.temp_allocator)
            if ae!=nil {return .Out_Of_Memory}
            if e:=os.make_directory_all(os.dir(to));e!=nil && e!=.Exist {return .IO}
            f,e:=os.open(to,{.Write,.Create,.Excl},os.Permissions_Default_File)
            if e!=nil {return .IO}
            output.file=f
            s.output=&output
        }
        ok:=release_transfer(&s,file,i64(r.size),content)
        if output.file!=nil {
            when ODIN_OS!=.Windows {
                if r.executable==1 && os.fchmod(output.file,os.perm(0o755))!=nil {ok=false}
            }
            if os.close(output.file)!=nil {return .IO}
        }
        if !ok {return .IO}
    }
    if s.hash.length!=u64(size) {return .Corrupt}
    if blake3.final(&s.hash)!=digest {return .Digest_Mismatch}
    return .None
}

release_verify_archive :: proc(
    archive_path:string,expected_digest:blake3.Hash,
) -> Release_Pack_Error {
    if archive_path=="" || strings.contains(archive_path,"\x00") {return .Unsafe_Path}
    file,e:=os.open(archive_path)
    if e!=nil {return .IO}
    defer os.close(file)
    return release_scan(file,expected_digest,"",max(i64),max(int))
}

release_extract_safe :: proc(
    archive_path:string,expected_digest:blake3.Hash,dest_dir:string,max_bytes:i64,max_files:int,
) -> Release_Pack_Error {
    if dest_dir=="" || strings.contains(dest_dir,"\x00") {return .Unsafe_Path}
    if archive_path=="" || strings.contains(archive_path,"\x00") {return .Unsafe_Path}
    file,e:=os.open(archive_path)
    if e!=nil {return .IO}
    defer os.close(file)
    release_scan(file,expected_digest,"",max_bytes,max_files) or_return
    if _,err:=os.lstat(dest_dir,context.temp_allocator);err!=.Not_Exist {return .Already_Installed}
    parent:=os.dir(dest_dir)
    if parent=="" {parent="."}
    if err:=os.make_directory_all(parent);err!=nil && err!=.Exist {return .IO}
    stage,err:=os.make_directory_temp(parent,".release-*",context.temp_allocator)
    if err!=nil {return .IO}
    defer os.remove_all(stage)
    // Rehash what is installed, even if another process changes the open file.
    if _,seek:=os.seek(file,0,.Start);seek!=nil {return .IO}
    release_scan(file,expected_digest,stage,max_bytes,max_files) or_return
    if os.rename(stage,dest_dir)!=nil {return .IO}
    return .None
}
