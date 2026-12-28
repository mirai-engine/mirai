package build

import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "base:runtime"
import "mirai:kai"
import "mirai:online"
import "mirai:project"
import "mirai:std/jobs"
import "mirai:store"

// A game that is published is its shipped folder as a commit of Kai would have it:
// files and folders of the machine's store, cut and named as those of a project are,
// so what a project, another system or another release has alike is there already.

Release_Pack_Info :: struct {
    entry_path: string, // Owned by the caller's allocator.
    file_count: int,
    bytes: i64,       // of its files
    stored: i64,      // what the store keeps them in, each chunk once; 0 without a store
    tree: store.Hash, // the folder of Kai they are
}

Release_Pack_Error :: enum {
    None, IO, Out_Of_Memory, Unsafe_Path, Source_Or_Secret, Invalid_Entry,
    Corrupt, Limit,
}

@(private)
RELEASE_PATH_MAX :: kai.PATH_MAX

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

@(private)
release_error :: proc(e:kai.Error) -> Release_Pack_Error {
    #partial switch e {
    case .None: return .None
    case .Out_Of_Memory: return .Out_Of_Memory
    case .Invalid_Argument: return .Unsafe_Path
    case .Too_Large: return .Limit
    case .Corrupt,.Missing: return .Corrupt
    }
    return .IO
}

// The files of a shipped folder by path, put in s when there is one. play is the
// mirai.play of the release, which the folder does not have; installed: that file, and
// the one that keeps it, are the installation's own and not the release's. entry is ""
// for the program the manifest of the project names.
@(private)
release_files :: proc(s:^store.Store,shipped,entry,play:string,windows:bool,omit_receipt:=false,installed:=false) -> (
    files:[]kai.File,info:Release_Pack_Info,error:Release_Pack_Error,
) {
    a:=context.temp_allocator
    if shipped=="" || strings.contains(shipped,"\x00") {return nil,{},.Unsafe_Path}
    folder,err:=os.lstat(shipped,a)
    if err!=nil || folder.type!=.Directory {return nil,{},.Unsafe_Path}
    root:=project.path_absolute(shipped,a)
    if root=="" {return nil,{},.IO}
    found:=make([dynamic]kai.File,a)
    walker:=os.walker_create(root)
    defer os.walker_destroy(&walker)
    for f in os.walker_walk(&walker) {
        if f.fullpath=="" {return nil,{},.IO}
        name,e:=os.get_relative_path(root,f.fullpath,a)
        if e!=nil {return nil,{},.IO}
        when ODIN_OS==.Windows {name=slashes(name,a)}
        if check:=release_path_check(name);check!=.None {return nil,{},check}
        if f.type==.Directory {continue}
        if f.type!=.Regular {return nil,{},.Unsafe_Path}
        if omit_receipt && name==GAME_RECEIPT {continue}
        if play!="" && (strings.equal_fold(name,"mirai.play") || strings.equal_fold(name,PLAY_SOURCE)) {
            if installed {continue}
            return nil,{},.Unsafe_Path
        }
        executable:=.Execute_User in f.mode
        if windows {executable=strings.equal_fold(filepath.ext(name),".exe")}
        if f.size<0 || f.size>online.RELEASE_BYTES_MAX-info.bytes || len(found)>=online.RELEASE_FILES_MAX {return nil,{},.Limit}
        if _,ae:=append(&found,kai.File{path=name,kind=executable?.Executable:.File,size=u64(f.size)});ae!=nil {return nil,{},.Out_Of_Memory}
        info.bytes+=f.size
    }
    if _,e:=os.walker_error(&walker);e!=nil {return nil,{},.IO}
    if play!="" {
        append(&found,kai.File{path="mirai.play",size=u64(len(play))})
        info.bytes+=i64(len(play))
    }
    slice.sort_by(found[:],proc(a,b:kai.File) -> bool {return a.path<b.path})
    wanted:=entry
    if wanted=="" {
        m,me:=project.manifest_read(project.path(root,project.PROJECT_FILE,allocator=a))
        if me.code!=.None {return nil,{},.Invalid_Entry}
        buffer:[len(project.Name)]u8
        name:=project.executable_name(&m,buffer[:])
        wanted=strings.concatenate({name,windows?".exe":""},a)
    }
    for &f in found {
        // A Windows staging directory cannot carry the Unix entry's execute bit.
        when ODIN_OS==.Windows {
            if !windows {f.kind=f.path==wanted?.Executable:.File}
        }
        if f.path==wanted && f.kind==.Executable {info.entry_path=f.path}
    }
    if info.entry_path=="" {return nil,{},.Invalid_Entry}
    info.file_count=len(found)
    writer:store.Object_Writer
    if kai.address_writer_init(&writer)!=.None {return nil,{},.Out_Of_Memory}
    defer store.object_writer_destroy(&writer)
    system:jobs.Job_System
    on:jobs.Worker_Ref
    if s!=nil && jobs.system_init(&system,{threads=jobs.THREADS_AUTO,allocator=runtime.heap_allocator()}) {on={system=&system,worker=jobs.OWNER}}
    defer if on.system!=nil {jobs.system_destroy(&system)}
    buffer,be:=make([]u8,1<<20)
    if be!=nil {return nil,{},.Out_Of_Memory}
    defer delete(buffer)
    for &f in found {
        file:^os.File
        rest:=transmute([]u8)play
        if play=="" || f.path!="mirai.play" {
            rest=nil
            e:os.Error
            if file,e=os.open(project.path(root,f.path,allocator=a));e!=nil {return nil,{},.IO}
        }
        defer if file!=nil {os.close(file)}
        p:store.Put
        if s!=nil {
            e:store.Error
            if p,e=store.put_begin(s,worker=on,profile=.Ultra);e!=.None {return nil,{},release_error(kai.store_error(e))}
        }
        defer store.put_abandon(&p) // nothing after put_finish
        size:u64
        for {
            bytes:=rest
            rest=nil
            if file!=nil {
                n,e:=os.read(file,buffer)
                if e!=nil && e!=.EOF {return nil,{},.IO}
                bytes=buffer[:max(n,0)]
            }
            if len(bytes)==0 {break}
            size+=u64(len(bytes))
            e:=s!=nil?store.put_write(&p,bytes):store.object_write(&writer,bytes)
            if e!=.None {return nil,{},release_error(kai.store_error(e))}
        }
        e:store.Error
        if s!=nil {f.address,_,e=store.put_finish(&p)} else {f.address,_,e=store.object_finish(&writer)}
        if e!=.None {return nil,{},release_error(kai.store_error(e))}
        // One that changed as it was read is not the one that was listed.
        if size!=f.size {return nil,{},.IO}
    }
    return found[:],info,.None
}

// Puts a completed, quiescent build in s: the folder of Kai it is. By default its
// program is the one target_output names. The returned entry_path belongs to allocator.
release_pack_dir :: proc(
    s:^store.Store,shipped_dir:string,entry_path:="",allocator:=context.allocator,
    play:="",windows:=ODIN_OS==.Windows,
) -> (info:Release_Pack_Info,error:Release_Pack_Error) {
    files:[]kai.File
    files,info=release_files(s,shipped_dir,entry_path,play,windows) or_return
    tree,e:=kai.tree_build(s,files)
    if e!=.None {return {},release_error(e)}
    if ce:=store.commit(s);ce!=.None {return {},release_error(kai.store_error(ce))}
    info.tree=tree
    seen:=make(map[store.Hash]struct{},context.temp_allocator)
    if info.stored,error=release_weigh(s,tree,&seen);error!=.None {return {},error}
    path,me:=strings.clone(info.entry_path,allocator)
    if me!=nil {return {},.Out_Of_Memory}
    info.entry_path=path
    return info,.None
}

// The bytes s keeps the folder at tree in, beyond the chunks in seen, which takes its own.
release_weigh :: proc(s:^store.Store,tree:store.Hash,seen:^map[store.Hash]struct{}) -> (bytes:i64,error:Release_Pack_Error) {
    span:=kai.span_make()
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    if e:=kai.tree_chunks(s,&span,tree,seen,&chunks);e!=.None {return 0,release_error(e)}
    for c in chunks {
        n,here:=store.chunk_stored(s,c)
        if !here {return 0,.Corrupt}
        bytes+=i64(n)
    }
    return
}

// The folder of Kai a shipped folder is, which no store takes.
release_inputs_fingerprint :: proc(
    shipped_dir:string,entry_path:="",play:="",windows:=ODIN_OS==.Windows,
) -> (store.Hash,bool) {
    files,_,error:=release_files(nil,shipped_dir,entry_path,play,windows)
    if error!=.None {return {},false}
    tree,e:=kai.tree_build(nil,files)
    return tree,e==.None
}

// Where an installed copy holds a chunk; a wanted chunk no copy holds has no path.
@(private)
Release_Local :: struct {path:string,offset:i64}

// What the files of a release are made of, and which of it an installation has to bring.
@(private)
Release_Plan :: struct {
    files:[]kai.File,
    leaves:[][]store.Entry, // of each file, in order
    local:map[store.Hash]Release_Local,
    missing:[dynamic]store.Hash,
    bytes,missing_bytes:i64,
}

// The files of the folder at tree, of which s has what names them. Its publisher
// signed the tree and may be hostile. copies: the folders of installed releases of the game.
@(private)
release_plan :: proc(s:^store.Store,tree:store.Hash,entry:string,copies:[]string) -> (p:Release_Plan,error:Release_Pack_Error) {
    a:=context.temp_allocator
    files:=make([dynamic]kai.File,a)
    if e:=kai.tree_files(s,tree,&files,a);e!=.None {return p,release_error(e)}
    if len(files)>online.RELEASE_FILES_MAX {return p,.Limit}
    p.files=files[:]
    p.leaves=make([][]store.Entry,len(files),a)
    p.local=make(map[store.Hash]Release_Local,a)
    p.missing=make([dynamic]store.Hash,a)
    scratch:=kai.scratch_make()
    order,sizes:=make([dynamic]store.Hash,a),make(map[store.Hash]u64,a)
    starts:=false
    for f,i in files {
        release_path_check(f.path) or_return
        if f.kind!=.File && f.kind!=.Executable {return p,.Corrupt}
        starts||=f.path==entry && f.kind==.Executable
        if f.size>u64(online.RELEASE_BYTES_MAX-p.bytes) {return p,.Limit}
        p.bytes+=i64(f.size)
        if f.size==0 {continue}
        leaves:=make([dynamic]store.Entry,a)
        if e:=kai.object_leaves(s,f.address,scratch,&leaves);e!=.None {return p,release_error(e)}
        sum:u64
        for x in leaves {
            if x.size==0 || x.size>store.CHUNK_MAX || x.size>f.size-sum {return p,.Corrupt}
            sum+=x.size
            if x.address in p.local {continue}
            p.local[x.address]={}
            sizes[x.address]=x.size
            append(&order,x.address)
        }
        if sum!=f.size {return p,.Corrupt}
        p.leaves[i]=leaves[:]
    }
    if !starts {return p,.Invalid_Entry}
    release_local_index(copies,&p.local)
    for address in order {
        if p.local[address].path!="" {continue}
        append(&p.missing,address)
        p.missing_bytes+=i64(sizes[address])
    }
    return p,.None
}

// Finds the wanted chunks in the games installed at dirs, whose files are cut as
// those of a release are.
@(private)
release_local_index :: proc(dirs:[]string,local:^map[store.Hash]Release_Local) {
    c:store.Chunker
    if len(dirs)==0 || store.chunker_init(&c)!=.None {return}
    defer store.chunker_destroy(&c)
    buffer,me:=make([]u8,1<<20)
    if me!=nil {return}
    defer delete(buffer)
    for dir in dirs {
        walker:=os.walker_create(dir)
        defer os.walker_destroy(&walker)
        for f in os.walker_walk(&walker) {
            if f.type!=.Regular || f.size==0 {continue}
            file,e:=os.open(f.fullpath)
            if e!=nil {continue}
            defer os.close(file)
            path:=strings.clone(f.fullpath,context.temp_allocator)
            store.chunker_reset(&c)
            offset:i64
            for ended:=false;!ended; {
                n,re:=os.read(file,buffer)
                if re!=nil && re!=.EOF {break}
                if n>0 {if store.chunker_feed(&c,buffer[:n])!=.None {break}}
                else {
                    store.chunker_end(&c)
                    ended=true
                }
                for chunk in store.chunker_next(&c) {
                    address:=store.address_of_bytes(chunk)
                    if l,wanted:=local[address];wanted && l.path=="" {local[address]={path,offset}}
                    offset+=i64(len(chunk))
                }
            }
        }
    }
}

// Writes the files of a plan under dest, each chunk from an installed copy that holds
// it, checked, or else from s.
@(private)
release_rebuild :: proc(s:^store.Store,p:^Release_Plan,dest:string) -> Release_Pack_Error {
    buffer,me:=make([]u8,store.CHUNK_MAX)
    if me!=nil {return .Out_Of_Memory}
    defer delete(buffer)
    held:^os.File
    held_path:string
    defer if held!=nil {os.close(held)}
    for f,i in p.files {
        to:=project.path(dest,f.path,allocator=context.temp_allocator)
        if folder:=os.dir(to);!os.is_dir(folder) && os.make_directory_all(folder)!=nil {return .IO}
        output,e:=os.open(to,{.Write,.Create,.Excl},os.Permissions_Default_File)
        if e!=nil {return .IO}
        defer if output!=nil {os.close(output)}
        for x in p.leaves[i] {
            bytes:=buffer[:x.size]
            if l:=p.local[x.address];l.path!="" {
                if held_path!=l.path {
                    if held!=nil {os.close(held)}
                    if held,e=os.open(l.path);e!=nil {held,held_path=nil,"";return .IO}
                    held_path=l.path
                }
                if n,re:=os.read_at(held,bytes,l.offset);n!=len(bytes) || re!=nil && re!=.EOF {return .IO}
                if store.address_of_bytes(bytes)!=x.address {return .Corrupt} // it changed since it was found
            } else {
                read,re:=store.chunk_read(s,x.address,buffer)
                if re!=.None {return release_error(kai.store_error(re))}
                if len(read)!=int(x.size) {return .Corrupt}
                bytes=read
            }
            if n,we:=os.write(output,bytes);we!=nil || n!=len(bytes) {return .IO}
        }
        when ODIN_OS!=.Windows {
            if f.kind==.Executable && os.fchmod(output,os.perm(0o755))!=nil {return .IO}
        }
        closed:=os.close(output)
        output=nil
        if closed!=nil {return .IO}
    }
    return .None
}
