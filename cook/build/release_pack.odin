package build

import "base:runtime"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "mirai:asset"
import "mirai:kai"
import "mirai:online"
import "mirai:project"
import "mirai:std/blake3"
import "mirai:std/compressor/data"
import "mirai:std/serial"
import "mirai:store"

Release_Pack_Info :: struct {
    entry_path: string, // Owned by the caller's allocator.
    file_count: int,
    uncompressed_bytes, archive_bytes: i64,
    digest: blake3.Hash, // of the archive's bytes, when one was written
    tree: blake3.Hash,   // of its tree, which the installed files rebuild
}

Release_Pack_Error :: enum {
    None, IO, Out_Of_Memory, Unsafe_Path, Source_Or_Secret, Invalid_Entry,
    Bad_Magic, Version_Mismatch, Corrupt, Digest_Mismatch, Limit, Already_Installed,
}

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
        case "src",".git",".kai",".env","key","cook.mirai","plugin.mirai": return .Source_Or_Secret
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

// Bytes of a tree an archive may claim, read whole into memory.
@(private) RELEASE_TREE_MAX :: 256<<20
@(private) RELEASE_READ :: 1<<20

@(private)
Release_Out :: struct {
    hash:blake3.Hasher,
    file:serial.Atomic_File,
    bytes:i64,
}

@(private)
release_put :: proc(o:^Release_Out,data:[]u8) -> bool {
    o.bytes+=i64(len(data))
    return blake3.update(&o.hash,data) && serial.file_atomic_write(&o.file,data)
}

@(private)
release_append :: proc(b:^[dynamic]u8,data:[]u8) -> bool {
    _,e:=append(b,..data)
    return e==nil
}

// Cuts a file, or bytes in memory, into the store's content-defined chunks.
// The bulk of an asset is cut apart from what is before it (asset.bulk_offset).
@(private)
Release_Cutter :: struct {
    chunker:store.Chunker,
    buffer:[]u8, // RELEASE_READ bytes
    file:^os.File,
    left:i64,
    bytes:[]u8,
    rest:[]u8,  // read and not yet given to the chunker
    split:int,  // bytes up to the bulk, while they are not given
    first:bool, // nothing was read yet
    done:bool,
}

@(private)
cutter_init :: proc(c:^Release_Cutter) -> bool {
    if store.chunker_init(&c.chunker)!=.None {return false}
    buffer,e:=make([]u8,RELEASE_READ)
    c.buffer=buffer
    return e==nil
}

@(private)
cutter_destroy :: proc(c:^Release_Cutter) {
    store.chunker_destroy(&c.chunker)
    delete(c.buffer)
}

@(private)
cutter_start :: proc(c:^Release_Cutter,file:^os.File,size:i64,bytes:[]u8) {
    store.chunker_reset(&c.chunker)
    c.file,c.left,c.bytes=file,size,bytes
    c.rest,c.split,c.first,c.done=nil,0,true,false
}

// The next chunk, valid until the next call. failed: the file is shorter than its size.
@(private)
cutter_next :: proc(c:^Release_Cutter) -> (chunk:[]u8,ok,failed:bool) {
    for {
        if chunk,ok=store.chunker_next(&c.chunker);ok {return chunk,true,false}
        if c.done {return nil,false,false}
        if c.chunker.ended {store.chunker_reset(&c.chunker)} // the bulk, after what was before it
        if len(c.rest)==0 {
            c.rest=c.bytes
            if c.file!=nil {
                c.rest=c.buffer[:min(c.left,i64(len(c.buffer)))]
                if len(c.rest)>0 {
                    if n,e:=os.read_full(c.file,c.rest);e!=nil || n!=len(c.rest) {return nil,false,true}
                }
                c.left-=i64(len(c.rest))
            }
            c.bytes=nil
            if c.first {c.split=asset.bulk_offset(c.rest)}
            c.first=false
        }
        piece:=c.rest
        if c.split>0 {piece=piece[:min(c.split,len(piece))]}
        c.rest=c.rest[len(piece):]
        if len(piece)>0 && store.chunker_feed(&c.chunker,piece)!=.None {return nil,false,true}
        if c.split>0 {
            c.split-=len(piece)
            if c.split==0 {
                store.chunker_end(&c.chunker)
                continue
            }
        }
        if len(c.rest)==0 && (c.file==nil || c.left==0) {
            store.chunker_end(&c.chunker)
            c.done=true
        }
    }
}

@(private)
release_build :: proc(
    shipped,archive,entry:string,play:string,windows:bool,omit_receipt:=false,
) -> (info:Release_Pack_Info,error:Release_Pack_Error) {
    Item :: struct {name:string, record:online.Release_Record}
    a:=context.temp_allocator
    if shipped=="" || strings.contains(shipped,"\x00") {return {},.Unsafe_Path}
    folder,err:=os.lstat(shipped,a)
    if err!=nil || folder.type!=.Directory {return {},.Unsafe_Path}
    root:=project.path_absolute(shipped,a)
    if root=="" {return {},.IO}
    files:=make([dynamic]Item,a)
    walker:=os.walker_create(root)
    defer os.walker_destroy(&walker)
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
        if play!="" && (strings.equal_fold(name,"mirai.play") ||
                        strings.equal_fold(name,PLAY_SOURCE)) {return {},.Unsafe_Path}
        record:=online.Release_Record{u16le(len(name)),u16le(executable),0,u64le(f.size)}
        if _,ae:=append(&files,Item{name,record});ae!=nil {return {},.Out_Of_Memory}
        if f.size<0 || f.size>max(i64)-info.uncompressed_bytes {return {},.Limit}
        info.uncompressed_bytes+=f.size
    }
    if _,e:=os.walker_error(&walker);e!=nil {return {},.IO}
    if play!="" {
        if i64(len(play))>max(i64)-info.uncompressed_bytes {return {},.Limit}
        item:=Item{"mirai.play",{len("mirai.play"),0,0,u64le(len(play))}}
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
    header:=online.Release_Header{magic=online.RELEASE_MAGIC,version=online.RELEASE_FORMAT,files=u32le(len(files))}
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
    root_path :: proc(root:string,name:string) -> string {
        return project.path(root,name,allocator=context.temp_allocator)
    }
    // Opens what an item holds: Play's template in memory or the file of the same size.
    open_item :: proc(c:^Release_Cutter,root,name,play:string,size:u64le) -> (^os.File,bool) {
        if play!="" && name=="mirai.play" {
            cutter_start(c,nil,0,transmute([]u8)play)
            return nil,true
        }
        file,e:=os.open(root_path(root,name))
        if e!=nil {return nil,false}
        actual,se:=os.file_size(file)
        if se!=nil || actual!=i64(size) {
            os.close(file)
            return nil,false
        }
        cutter_start(c,file,actual,nil)
        return file,true
    }
    info.file_count=len(files)
    if archive!="" {
        if strings.contains(archive,"\x00") {return {},.Unsafe_Path}
        target:=project.path_absolute(archive,a)
        if target=="" || len(target)>len(root) && target[len(root)]=='/' &&
           project.path_same(target[:len(root)],root) {
            return {},.Unsafe_Path
        }
    }
    cutter:Release_Cutter
    defer cutter_destroy(&cutter)
    if !cutter_init(&cutter) {return {},.Out_Of_Memory}
    records:[dynamic]u8
    addresses:[dynamic]store.Hash
    first:[dynamic]bool
    seen:map[store.Hash]struct{}
    defer {
        delete(records)
        delete(addresses)
        delete(first)
        delete(seen)
    }
    for &f in files {
        at:=len(records)
        if !release_append(&records,mem.ptr_to_bytes(&f.record)) ||
           !release_append(&records,transmute([]u8)f.name) {return {},.Out_Of_Memory}
        file,opened:=open_item(&cutter,root,f.name,play,f.record.size)
        if !opened {return {},.IO}
        defer if file!=nil {os.close(file)}
        count:=0
        for {
            chunk,ok,failed:=cutter_next(&cutter)
            if failed {return {},.IO}
            if !ok {break}
            c:=online.Release_Chunk{store.address_of_bytes(chunk),u32le(len(chunk))}
            _,known:=seen[c.address]
            if !release_append(&records,mem.ptr_to_bytes(&c)) {return {},.Out_Of_Memory}
            if _,e:=append(&addresses,c.address);e!=nil {return {},.Out_Of_Memory}
            if _,e:=append(&first,!known);e!=nil {return {},.Out_Of_Memory}
            if _,e:=map_insert(&seen,c.address,struct{}{});e!=nil {return {},.Out_Of_Memory}
            count+=1
        }
        f.record.chunks=u32le(count)
        copy(records[at:],mem.ptr_to_bytes(&f.record))
    }
    if len(seen)>int(max(u32)) {return {},.Limit}
    header.chunks=u32le(len(seen))
    header.tree=u64le(size_of(online.Release_Header)+len(records))
    // The receipt covers file records only. Adding the receipt and Play changes the header.
    tree:blake3.Hasher
    if !omit_receipt {blake3.update(&tree,mem.ptr_to_bytes(&header))}
    blake3.update(&tree,records[:])
    info.tree=blake3.final(&tree)
    if archive=="" {return}
    out:Release_Out
    opened,e:=serial.file_atomic_begin(archive)
    if e!=.None {return {},.IO}
    out.file=opened
    defer if out.file.file!=nil {serial.file_atomic_abort(&out.file)}
    if !release_put(&out,mem.ptr_to_bytes(&header)) || !release_put(&out,records[:]) {return {},.IO}
    frames:=make([dynamic]online.Release_Frame,0,len(seen))
    defer delete(frames)
    encoder:data.Encoder
    if data.encoder_init(&encoder)!=.None {return {},.Out_Of_Memory}
    defer data.encoder_destroy(&encoder)
    scratch,se:=make([]u8,data.bound(store.CHUNK_MAX))
    if se!=nil {return {},.Out_Of_Memory}
    defer delete(scratch)
    k:=0
    for f in files {
        file,opened:=open_item(&cutter,root,f.name,play,f.record.size)
        if !opened {return {},.IO}
        defer if file!=nil {os.close(file)}
        for {
            chunk,ok,failed:=cutter_next(&cutter)
            if failed {return {},.IO}
            if !ok {break}
            // A file that changed between the passes.
            if k>=len(addresses) || store.address_of_bytes(chunk)!=addresses[k] {return {},.IO}
            if first[k] {
                frame:=online.Release_Frame{store.CODEC_NONE,u32le(len(chunk))}
                stored:=chunk
                // The hub reads the catalog files while verifying the archive.
                if f.name!=online.RELEASE_COVER && f.name!=online.RELEASE_ABOUT {
                    n,ee:=data.encode(&encoder,.Ultra,chunk,scratch)
                    if ee==.None && n>0 && n<len(chunk) {frame,stored={store.CODEC_MDC3,u32le(n)},scratch[:n]}
                }
                if !release_put(&out,stored) {return {},.IO}
                if _,ae:=append(&frames,frame);ae!=nil {return {},.Out_Of_Memory}
            }
            k+=1
        }
    }
    if k!=len(addresses) || !release_put(&out,mem.slice_to_bytes(frames[:])) {return {},.IO}
    info.archive_bytes=out.bytes
    info.digest=blake3.final(&out.hash)
    if serial.file_atomic_commit(&out.file)!=.None {return {},.IO}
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

// The tree of a shipped folder, as an archive of it signs it.
release_inputs_fingerprint :: proc(
    shipped_dir:string,entry_path:="",play:="",windows:=ODIN_OS==.Windows,
) -> (blake3.Hash,bool) {
    info,error:=release_build(shipped_dir,"",entry_path,play,windows)
    return info.tree,error==.None
}

// Where the bytes of an archive come from: its file, a download or the ranges fetched of one.
@(private)
Release_Source :: struct {
    data:rawptr,
    read:proc(data:rawptr,offset:i64,out:[]u8) -> bool,
    size:i64,
}

@(private)
release_file_read :: proc(data:rawptr,offset:i64,out:[]u8) -> bool {
    n,e:=os.read_at((^os.File)(data),out,offset)
    return e==nil && n==len(out)
}

@(private)
Release_File :: struct {
    path:string, // in the plan's tree
    record:online.Release_Record,
    tree:[2]int,   // its record, path and chunks in the tree
    chunks:[2]int, // into the plan's chunks
}

@(private)
Release_Frame_At :: struct {
    address:store.Hash,
    offset:i64,
    stored,raw:u32,
    codec:u8,
}

// What an archive holds, checked against its signed tree before any frame is read.
@(private)
Release_Plan :: struct {
    tree:[]u8,
    entry:int,
    files:[]Release_File,
    chunks:[dynamic]online.Release_Chunk,
    frame_of:[dynamic]u32, // per chunk
    frames:[dynamic]Release_Frame_At,
}

@(private)
release_plan_destroy :: proc(p:^Release_Plan) {
    delete(p.tree)
    delete(p.files)
    delete(p.chunks)
    delete(p.frame_of)
    delete(p.frames)
    p^={}
}

// limit bounds the bytes of the files and count their number.
@(private)
release_plan :: proc(src:Release_Source,tree:blake3.Hash,limit:i64,count:int) ->
    (p:Release_Plan,error:Release_Pack_Error) {
    defer if error!=.None {release_plan_destroy(&p)}
    h:online.Release_Header
    if src.size<size_of(h) || !src.read(src.data,0,mem.ptr_to_bytes(&h)) {return p,.Corrupt}
    if h.magic!=online.RELEASE_MAGIC {return p,.Bad_Magic}
    if h.version!=online.RELEASE_FORMAT {return p,.Version_Mismatch}
    table:=i64(h.chunks)*size_of(online.Release_Frame)
    if u64(h.tree)<size_of(h) || u64(h.tree)>RELEASE_TREE_MAX || i64(h.tree)>src.size-table {
        return p,.Corrupt
    }
    e:runtime.Allocator_Error
    if p.tree,e=make([]u8,int(h.tree));e!=nil {return p,.Out_Of_Memory}
    if !src.read(src.data,0,p.tree) {return p,.IO}
    if blake3.hash(p.tree)!=tree {return p,.Digest_Mismatch}
    release_plan_tree(&p,limit,count) or_return
    frames:=&p.frames
    entries,te:=make([]online.Release_Frame,len(frames^))
    if te!=nil {return p,.Out_Of_Memory}
    defer delete(entries)
    if len(entries)>0 && !src.read(src.data,src.size-table,mem.slice_to_bytes(entries)) {return p,.IO}
    at:=i64(h.tree)
    for &frame,k in frames^ {
        x:=entries[k]
        switch x.codec {
        case store.CODEC_NONE: if u32(x.stored)!=frame.raw {return p,.Corrupt}
        case store.CODEC_MDC3: if x.stored==0 || u32(x.stored)>=frame.raw {return p,.Corrupt}
        case: return p,.Corrupt
        }
        frame.offset,frame.stored,frame.codec=at,u32(x.stored),x.codec
        at+=i64(x.stored)
    }
    if at!=src.size-table {return p,.Corrupt}
    return p,.None
}

// Reads the files and the chunks of p.tree, whose bytes are checked already, and
// leaves where their frames are.
@(private)
release_plan_tree :: proc(p:^Release_Plan,limit:i64,count:int) -> Release_Pack_Error {
    head:=kai.Reader{data=p.tree}
    h:=kai.read_value(&head,online.Release_Header)
    if head.short || h.magic!=online.RELEASE_MAGIC || h.version!=online.RELEASE_FORMAT || u64(h.tree)!=u64(len(p.tree)) {return .Corrupt}
    if h.entry>=h.files {return .Invalid_Entry}
    if limit<0 || i64(h.files)>i64(count) {return .Limit}
    e:runtime.Allocator_Error
    if p.files,e=make([]Release_File,int(h.files));e!=nil {return .Out_Of_Memory}
    p.entry=int(h.entry)
    chunks,frame_of,frames:=&p.chunks,&p.frame_of,&p.frames
    index:map[store.Hash]u32
    defer delete(index)
    r:=kai.Reader{data=p.tree,at=size_of(h)}
    remaining:=limit
    previous:string
    for &f,i in p.files {
        start:=r.at
        f.record=kai.read_value(&r,online.Release_Record)
        if r.short || f.record.executable>1 {return .Corrupt}
        if i==int(h.entry) && f.record.executable!=1 {return .Invalid_Entry}
        if f.record.length==0 || f.record.length>RELEASE_PATH_MAX {return .Unsafe_Path}
        f.path=string(kai.read_bytes(&r,int(f.record.length)))
        if r.short {return .Corrupt}
        release_path_check(f.path) or_return
        if f.path<=previous {return .Unsafe_Path}
        previous=f.path
        if u64(f.record.size)>u64(remaining) {return .Limit}
        remaining-=i64(f.record.size)
        f.chunks[0]=len(chunks^)
        sum:u64
        for _ in 0..<int(f.record.chunks) {
            c:=kai.read_value(&r,online.Release_Chunk)
            if r.short || c.size==0 || c.size>store.CHUNK_MAX {return .Corrupt}
            sum+=u64(c.size)
            if sum>u64(f.record.size) {return .Corrupt}
            k,known:=index[c.address]
            if !known {
                k=u32(len(frames^))
                if _,me:=map_insert(&index,c.address,k);me!=nil {return .Out_Of_Memory}
                if _,ae:=append(frames,Release_Frame_At{address=c.address,raw=u32(c.size)});ae!=nil {
                    return .Out_Of_Memory
                }
            } else if p.frames[k].raw!=u32(c.size) {return .Corrupt}
            if _,ae:=append(chunks,c);ae!=nil {return .Out_Of_Memory}
            if _,ae:=append(frame_of,k);ae!=nil {return .Out_Of_Memory}
        }
        if sum!=u64(f.record.size) {return .Corrupt}
        f.chunks[1]=len(chunks^)
        f.tree={start,r.at}
    }
    if r.at!=len(p.tree) || len(frames^)!=int(h.chunks) {return .Corrupt}
    return .None
}

@(private)
INSTALL_TREE :: "mirai.tree" // of an installed game: the signed tree of its files

// Whether the files under dir are those of p and no others. play stands for the
// mirai.play of the release, which the installation wrote again for itself.
@(private)
release_tree_holds :: proc(p:^Release_Plan,dir,play:string,windows:bool) -> bool {
    a:=context.temp_allocator
    at:=make(map[string]int,a)
    for f,i in p.files {at[f.path]=i}
    walker:=os.walker_create(dir)
    defer os.walker_destroy(&walker)
    found:=0
    for f in os.walker_walk(&walker) {
        name,e:=os.get_relative_path(dir,f.fullpath,a)
        if e!=nil || f.fullpath=="" {return false}
        when ODIN_OS==.Windows {name=slashes(name,a)}
        if f.type==.Directory {continue}
        if f.type!=.Regular {return false}
        if name=="mirai.play" || name==PLAY_SOURCE || name==INSTALL_TREE {continue}
        i,known:=at[name]
        if !known {return false}
        x:=&p.files[i].record
        executable:=.Execute_User in f.mode
        if windows {executable=strings.equal_fold(filepath.ext(name),".exe")}
        if f.size!=i64(x.size) || u16(executable)!=u16(x.executable) {return false}
        found+=1
    }
    if _,e:=os.walker_error(&walker);e!=nil {return false}
    buffer,me:=make([]u8,store.CHUNK_MAX)
    if me!=nil {return false}
    defer delete(buffer)
    for f in p.files {
        file:^os.File
        if f.path=="mirai.play" {
            found+=1
            if i64(f.record.size)!=i64(len(play)) {return false}
        } else {
            e:os.Error
            if file,e=os.open(project.path(dir,f.path,allocator=a));e!=nil {return false}
        }
        defer if file!=nil {os.close(file)}
        from:=0
        for c in p.chunks[f.chunks[0]:f.chunks[1]] {
            bytes:=buffer[:c.size]
            if file==nil {copy(bytes,play[from:])}
            else if n,e:=os.read_full(file,bytes);e!=nil || n!=len(bytes) {return false}
            if store.address_of_bytes(bytes)!=c.address {return false}
            from+=len(bytes)
        }
    }
    return found==len(p.files)
}

// Where an installed copy holds a chunk; a wanted chunk no copy holds has no path.
@(private)
Release_Local :: struct {path:string,offset:i64}

// Finds the wanted chunks in the games installed at dirs, by the tree each keeps.
// A file that changed since holds none of its chunks where the tree says.
@(private)
release_local_index :: proc(dirs:[]string,local:^map[store.Hash]Release_Local) {
    buffer,me:=make([]u8,store.CHUNK_MAX)
    if me!=nil {return}
    defer delete(buffer)
    for dir in dirs {
        p:Release_Plan
        defer release_plan_destroy(&p)
        e:os.Error
        if p.tree,e=os.read_entire_file(project.path(dir,INSTALL_TREE,allocator=context.temp_allocator),context.allocator);e!=nil {continue}
        if release_plan_tree(&p,max(i64),max(int))!=.None {continue}
        for f in p.files {
            path:=project.path(dir,f.path,allocator=context.temp_allocator)
            file,fe:=os.open(path)
            if fe!=nil {continue}
            defer os.close(file)
            offset:i64
            for c in p.chunks[f.chunks[0]:f.chunks[1]] {
                if l,wanted:=local[c.address];wanted && l.path=="" {
                    bytes:=buffer[:c.size]
                    n,re:=os.read_at(file,bytes,offset)
                    if re==nil && n==len(bytes) && store.address_of_bytes(bytes)==c.address {local[c.address]={path,offset}}
                }
                offset+=i64(c.size)
            }
        }
    }
}

// Writes the plan's files under stage (or only checks them), each chunk from an installed copy
// when local holds it, else decoded from its frame, and always checked against its address.
@(private)
release_unpack :: proc(p:^Release_Plan,src:Release_Source,local:^map[store.Hash]Release_Local,
                       stage:string,proof:^Game_Proof=nil) -> (error:Release_Pack_Error) {
    raw_buffer,re:=make([]u8,store.CHUNK_MAX)
    stored_buffer,se:=make([]u8,store.CHUNK_MAX)
    defer {delete(raw_buffer);delete(stored_buffer)}
    if re!=nil || se!=nil {return .Out_Of_Memory}
    decoder:data.Decoder
    if data.decoder_init(&decoder)!=.None {return .Out_Of_Memory}
    defer data.decoder_destroy(&decoder)
    held:^os.File
    held_path:string
    defer if held!=nil {os.close(held)}
    for f,i in p.files {
        kept:[]u8
        if proof!=nil {
            if i==p.entry {proof.entry=strings.clone(f.path,context.temp_allocator)}
            if f.path!=GAME_RECEIPT && f.path!="mirai.play" {
                if !blake3.update(&proof.hash,p.tree[f.tree[0]:f.tree[1]]) {return .Limit}
            }
            if f.path==GAME_RECEIPT || f.path==project.PROJECT_FILE || f.path=="mirai.play" {
                if f.record.size>1<<20 {return .Limit}
                e:runtime.Allocator_Error
                if kept,e=make([]u8,int(f.record.size),context.temp_allocator);e!=nil {return .Out_Of_Memory}
            }
        }
        output:^os.File
        defer if output!=nil {os.close(output)}
        if stage!="" {
            to,ae:=strings.concatenate({stage,"/",f.path},context.temp_allocator)
            if ae!=nil {return .Out_Of_Memory}
            if os.make_directory_all(os.dir(to))!=nil {return .IO}
            file,e:=os.open(to,{.Write,.Create,.Excl},os.Permissions_Default_File)
            if e!=nil {return .IO}
            output=file
        }
        at:=0
        for k in f.chunks[0]..<f.chunks[1] {
            c:=p.chunks[k]
            raw:=raw_buffer[:c.size]
            found:=false
            if local!=nil {
                if l,ok:=local[c.address];ok && l.path!="" {
                    if held_path!=l.path {
                        if held!=nil {os.close(held)}
                        held,_=os.open(l.path)
                        held_path=l.path
                    }
                    if held!=nil {
                        n,e:=os.read_at(held,raw,l.offset)
                        found=e==nil && n==len(raw) && store.address_of_bytes(raw)==c.address
                    }
                }
            }
            if !found {
                frame:=p.frames[p.frame_of[k]]
                stored:=stored_buffer[:frame.stored]
                if !src.read(src.data,frame.offset,stored) {return .IO}
                if frame.codec==store.CODEC_NONE {copy(raw,stored)}
                else if data.decode(&decoder,data.MDC3,stored,raw)!=.None {return .Corrupt}
                if store.address_of_bytes(raw)!=c.address {return .Corrupt}
            }
            if kept!=nil {copy(kept[at:],raw)}
            at+=len(raw)
            if output!=nil {
                if n,e:=os.write(output,raw);e!=nil || n!=len(raw) {return .IO}
            }
        }
        if output!=nil {
            when ODIN_OS!=.Windows {
                if f.record.executable==1 && os.fchmod(output,os.perm(0o755))!=nil {return .IO}
            }
            closed:=os.close(output)
            output=nil
            if closed!=nil {return .IO}
        }
        if kept!=nil {
            switch f.path {
            case GAME_RECEIPT: proof.receipt=string(kept)
            case project.PROJECT_FILE: proof.manifest=string(kept)
            case "mirai.play": proof.play=string(kept)
            }
        }
    }
    return .None
}

// Checks every file of an archive against its tree, then extracts it into dest when given,
// checking each chunk again so a file changed meanwhile never installs.
@(private)
release_archive_read :: proc(archive_path:string,tree:blake3.Hash,limit:i64,count:int,
                             dest:="",proof:^Game_Proof=nil) -> Release_Pack_Error {
    if archive_path=="" || strings.contains(archive_path,"\x00") {return .Unsafe_Path}
    file,e:=os.open(archive_path)
    if e!=nil {return .IO}
    defer os.close(file)
    size,se:=os.file_size(file)
    if se!=nil {return .IO}
    src:=Release_Source{file,release_file_read,size}
    p:=release_plan(src,tree,limit,count) or_return
    defer release_plan_destroy(&p)
    release_unpack(&p,src,nil,"",proof) or_return
    if dest=="" {return .None}
    if _,err:=os.lstat(dest,context.temp_allocator);err!=.Not_Exist {return .Already_Installed}
    parent:=os.dir(dest)
    if parent=="" {parent="."}
    if os.make_directory_all(parent)!=nil {return .IO}
    stage,err:=os.make_directory_temp(parent,".release-*",context.temp_allocator)
    if err!=nil {return .IO}
    defer os.remove_all(stage)
    release_unpack(&p,src,nil,stage) or_return
    if os.rename(stage,dest)!=nil {return .IO}
    return .None
}

release_verify_archive :: proc(archive_path:string,tree:blake3.Hash) -> Release_Pack_Error {
    return release_archive_read(archive_path,tree,max(i64),max(int))
}

release_extract_safe :: proc(
    archive_path:string,tree:blake3.Hash,dest_dir:string,max_bytes:i64,max_files:int,
) -> Release_Pack_Error {
    if dest_dir=="" || strings.contains(dest_dir,"\x00") {return .Unsafe_Path}
    return release_archive_read(archive_path,tree,max_bytes,max_files,dest_dir)
}
