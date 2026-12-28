package store

import "base:intrinsics"
import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:std/base"

// A content-addressed store of the machine. Chunks live in append-only packs,
// each appended only by the writer that made it; an object is a tree of chunks
// named by its root; a ref names an address. Several Store values and
// processes share one root: readers take a pack's frames only up to its last
// commit, and an index generation, written only by a sweep, folds the sealed
// packs. Readers take no lock. A batch holds the root's lock shared from its
// first put until its commit, and a sweep holds it exclusive, so a sweep never
// runs between a batch's lookups and the commit that names what they found.
// One Store value serves every thread of a process: its state is guarded by
// one mutex, and a ^Store may be handed to any thread.

// The first line of the root's LAYOUT file; another one is refused.
LAYOUT_VERSION :: "6"
LAYOUT :: "mirai store " + LAYOUT_VERSION + "\n"
@(private) LAYOUT_FOLDER :: "/v" + LAYOUT_VERSION
ROOT_MAX :: 1024 // bytes of a root path
NAME_MAX :: 128  // bytes of a ref namespace or name

GRACE :: time.Hour   // a chunk written or touched within it is kept by a sweep
PACK_MAX :: 256<<20  // bytes after which a writer seals its pack and begins another
BATCH_MAX :: 16<<20  // bytes written since the last commit that commit on their own

@(private)
PATH_BYTES :: ROOT_MAX+256

@(private)
Lock_Mode :: enum u8 {Shared,Exclusive}

Error :: enum u8 {
    None,
    Missing,            // no chunk, object or ref with that name
    Corrupt,            // bytes that do not match their address, or a damaged file of the root
    Invalid_Argument,
    Out_Of_Memory,
    Io,
    No_Space,           // the volume is full, or the user's quota is spent: a sweep or freeing space there lets it go on
    Unsupported_Layout, // a root written by another layout of the store
}

// What an error means for whoever keeps the root, and how to go on.
error_text :: proc(error:Error) -> string {
    switch error {
    case .None: return "no error"
    case .Missing: return "it is not in the store: put or fetch it again"
    case .Corrupt: return "the store holds bytes that do not match their address: a sweep and a scrub drop them, and putting or fetching it again mends it"
    case .Invalid_Argument: return "an argument out of its range"
    case .Out_Of_Memory: return "memory ran out"
    case .Io: return "the file system refused an operation on the store's folder: give this user access to it"
    case .No_Space: return "the volume of the store is full: free space there, or let a sweep remove what is no longer used"
    case .Unsupported_Layout: return "the store was written by another version of this program: keep that folder and open a compatible store or a new folder"
    }
    return ""
}

Store :: struct {
    root:string, // owned, without a trailing separator
    allocator:runtime.Allocator, // of root
    state:^State,
    read_index:Maybe(Error),
}

// What a Store value knows of its root, shared by its copies and guarded by
// lock: the packs, the current generation, the chunks and refs of the packs
// the generation does not hold, and its own writer.
@(private)
State :: struct {
    allocator:runtime.Allocator, // the heap: of everything the state holds and the store's own scratch
    lock:sync.Mutex,
    written:sync.Cond, // signalled when a write in flight lands
    gate:sync.Mutex,   // taken before lock by whoever changes how root_lock is held
    root_lock:^os.File,
    shared:bool,       // root_lock is held shared: a batch is open or an operation entered
    entered:int,       // operations between batch_enter and batch_leave
    packs:[dynamic]Pack,
    pack_index:map[Pack_Id]int,
    files:int,         // packs whose file is open
    clock:u64,         // of the uses of pack files
    generation:Generation,
    table:Table,
    refs:map[string]Ref_Value, // the newest ref frame of each name in the packs the generation does not hold
    tombs:map[Tomb_Key]struct{},
    touched:map[Hash]i64, // newest Touch of a chunk in the packs the generation does not hold
    writer:Writer,
    stages:[dynamic]^Stage,
    builders:[dynamic]^Object_Writer,
    scrub_pack:int,
    scrub_at:int,
    hooks:^Hooks,
    lender:Lender, // zero: the store keeps the bytes of all its chunks
    lent:i64,      // bytes its lent chunks take there, as the file LENT_FILE says
    coders:[dynamic]^Coder,
    packs_listed:i64, // the time of the packs folder when its listing can be trusted while it keeps it; 0: list it
}

// What a test counts and decides of a store's file operations.
@(private)
Hooks :: struct {
    creates,opens,renames,flushes,writes,listings:int,
    folders:int, // folders synced
    scans:int, // packs without trailer read for their commits
    limited:bool,
    undeletable:bool, // removing a file fails, as one mapped by a process on Windows
    space:i64, // bytes the volume still takes while limited
    flushing:proc(data:rawptr), // before each flush
    listed:proc(data:rawptr,path:string), // after each folder listing
    data:rawptr,
}

// Opens the store at root, making its folders the first time.
open :: proc(root:string,allocator:=context.allocator) -> (s:Store,error:Error) {
    trimmed:=root
    for len(trimmed)>1 && (trimmed[len(trimmed)-1]=='/' || trimmed[len(trimmed)-1]=='\\') {trimmed=trimmed[:len(trimmed)-1]}
    if trimmed=="" || len(trimmed)>ROOT_MAX {return {},.Invalid_Argument}
    for c in transmute([]u8)trimmed {
        if c==0 {return {},.Invalid_Argument}
    }
    clean,no_path:=filepath.clean(trimmed,context.temp_allocator)
    if no_path!=nil {return {},.Out_Of_Memory}
    local:=os.base(clean)=="store" && os.base(os.dir(clean))==".mirai"
    if local {trimmed=clean}
    layout_open(trimmed,local) or_return
    cloned,clone_error:=make([]u8,len(trimmed),allocator)
    if clone_error!=nil {return {},.Out_Of_Memory}
    copy(cloned,trimmed)
    // The state outlives the calls and crosses the threads of whoever opened
    // the store, whatever allocator it gave: it lives on the heap.
    state,state_error:=new(State,runtime.heap_allocator())
    if state_error!=nil {
        delete(cloned,allocator)
        return {},.Out_Of_Memory
    }
    state.allocator=runtime.heap_allocator()
    s={root=string(cloned),allocator=allocator,state=state}
    state_init(&s)
    lock_buffer:[PATH_BYTES]u8
    state.root_lock,error=io_open(&s,join(&lock_buffer,s.root,"lock") or_return,{.Read,.Write,.Create})
    if error!=.None {
        state_destroy(&s)
        delete(s.root,allocator)
        return {},error
    }
    sync.mutex_lock(&state.lock)
    error=refresh_locked(&s)
    sync.mutex_unlock(&state.lock)
    if error!=.None {
        state_destroy(&s)
        delete(s.root,allocator)
        return {},error
    }
    return s,.None
}

// Commits what this value wrote, seals its pack and lets the root go.
close :: proc(s:^Store) {
    if s!=nil && s.read_index!=nil {s^={};return}
    if s==nil || s.state==nil {
        if s!=nil {s^={}}
        return
    }
    sync.mutex_lock(&s.state.lock)
    writer_close_locked(s)
    sync.mutex_unlock(&s.state.lock)
    state_destroy(s)
    delete(s.root,s.allocator)
    s^={}
}

// The store of the machine, one for Mirai and the kai of its own, whose device
// key stays there across pack layout changes: $KAI_HOME/store when it is set,
// otherwise ~/.kai/store. "" when the system says no folder.
@(private)
machine_folder :: proc() -> string {
    if set,_:=os.lookup_env(HOME_ENV,context.temp_allocator);set!="" {return folder_join(set,"/store")}
    home,_:=os.user_home_dir(context.temp_allocator)
    return folder_join(home,"/.kai/store")
}

HOME_ENV :: "KAI_HOME" // the folder that holds the store of the machine

// folder and rest with '/' alone, in the temp allocator; "" for no folder.
@(private)
folder_join :: proc(folder,rest:string) -> string {
    if folder=="" {return ""}
    clean,_:=strings.replace_all(folder,"\\","/",context.temp_allocator)
    path,e:=strings.concatenate({strings.trim_right(clean,"/"),rest},context.temp_allocator)
    return e==nil?path:""
}

// Only the automatic machine store may select a separate pack tree. Explicit
// roots still go through open's strict layout check.
default_root :: proc(allocator:=context.allocator) -> string {
    return default_root_at(machine_folder(),allocator)
}

@(private)
default_root_at :: proc(folder:string,allocator:=context.temp_allocator) -> string {
    if folder=="" {return ""}
    _,e:=layout_check(folder)
    if e==.Unsupported_Layout {
        path,err:=strings.concatenate({folder,LAYOUT_FOLDER},allocator)
        return err==nil?path:""
    }
    path,err:=strings.clone(folder,allocator)
    return err==nil?path:""
}

// Non-pack machine files belong to the shared folder only for its own versioned root.
machine_root :: proc(s:^Store) -> string {
    if strings.has_suffix(s.root,LAYOUT_FOLDER) {
        parent:=strings.trim_suffix(s.root,LAYOUT_FOLDER)
        if parent!="" && parent==machine_folder() {return parent}
    }
    return s.root
}

// Project-local caches can be rebuilt. Keep the old tree beside the new cache under
// a unique name, and hold an initialization lock outside the tree while it moves.
@(private)
layout_open :: proc(root:string,local:bool) -> Error {
    buffer:[PATH_BYTES]u8
    guard:^os.File
    defer if guard!=nil {os.close(guard)}
    if local {
        parent:=os.dir(root)
        folder_make(parent) or_return
        path:=join(&buffer,parent,"store.open.lock") or_return
        file,err:=file_open(path,{.Read,.Write,.Create})
        if err!=nil {return os_error(err)}
        guard=file
        locked:=file_lock(guard,.Exclusive,true) or_return
        if !locked {return .Io}
    }
    // The folder of the machine's store is its user's alone when it is made here.
    if folder:=machine_folder();folder!="" && (root==folder || strings.trim_suffix(root,LAYOUT_FOLDER)==folder) {
        home:=strings.trim_suffix(folder,"/store")
        if !os.exists(home) {
            folder_make(os.dir(home)) or_return
            if made:=base.folder_create_new(home,{.Read_User,.Write_User,.Execute_User});made!=nil && made!=.Exist {return os_error(made)}
        }
    }
    folder_make(root) or_return
    fresh,error:=layout_check(root)
    if error==.Unsupported_Layout && local {
        archived:string
        archived=layout_archive(root) or_return
        fmt.eprintfln("mirai: resetting incompatible local store %s (previous store at %s)",root,archived)
        folder_make(root) or_return
        fresh,error=true,.None
    }
    if error!=.None {return error}
    for folder in ([?]string{"packs","index","leases","tmp"}) {
        folder_make(join(&buffer,root,folder) or_return) or_return
    }
    if fresh {
        path:=join(&buffer,root,"LAYOUT") or_return
        file_write(nil,root,path,{transmute([]u8)string(LAYOUT)}) or_return
    }
    return .None
}

@(private)
layout_archive :: proc(root:string) -> (path:string,error:Error) {
    info,stat:=os.lstat(root,context.temp_allocator)
    if stat!=nil {return "",os_error(stat)}
    if info.type!=.Directory {return "",.Unsupported_Layout}
    folder,created:=os.make_directory_temp(os.dir(root),"store.incompatible-*",context.temp_allocator)
    if created!=nil {return "",os_error(created)}
    path=fmt.tprintf("%s/store",folder)
    if moved:=os.rename(root,path);moved!=nil {
        _=os.remove(folder)
        return "",os_error(moved)
    }
    return path,.None
}

// A root holds LAYOUT; one that holds the lowercase layout file of the store
// before packs, or a LAYOUT of another line, is refused. fresh: the root has
// neither, and gets LAYOUT once its folders are made.
@(private)
layout_check :: proc(root:string) -> (fresh:bool,error:Error) {
    buffer:[PATH_BYTES]u8
    path:=join(&buffer,root,"LAYOUT") or_return
    file,open_error:=file_open(path)
    if open_error==nil {
        defer os.close(file)
        read:[len(LAYOUT)+1]u8
        n,err:=os.read_at(file,read[:],0)
        if err!=nil && err!=.EOF {return false,os_error(err)}
        if n!=len(LAYOUT) || string(read[:n])!=LAYOUT {return false,.Unsupported_Layout}
        return false,.None
    }
    if open_error!=.Not_Exist {return false,.Io}
    old_buffer:[PATH_BYTES]u8
    for old in ([?]string{"layout","blobs"}) {
        if os.exists(join(&old_buffer,root,old) or_return) {return false,.Unsupported_Layout}
    }
    return true,.None
}

// Copies parts joined by '/' into buffer.
@(private)
join :: proc(buffer:^[PATH_BYTES]u8,parts:..string) -> (string,Error) {
    n:=0
    for part,i in parts {
        if i>0 {
            if n>=len(buffer) {return "",.Invalid_Argument}
            buffer[n]='/'
            n+=1
        }
        if len(part)>len(buffer)-n {return "",.Invalid_Argument}
        copy(buffer[n:],part)
        n+=len(part)
    }
    return string(buffer[:n]),.None
}

@(private)
folder_make :: proc(path:string) -> Error {
    if os.is_directory(path) {return .None}
    made:=os.make_directory_all(path)
    if made!=nil && !os.is_directory(path) {return os_error(made)}
    return .None
}

@(private)
os_error :: proc(error:os.Error) -> Error {
    if error==nil {return .None}
    #partial switch e in error {
    case runtime.Allocator_Error:
        return .Out_Of_Memory
    case os.General_Error:
        if e==.Not_Exist {return .Missing}
    }
    return .No_Space if no_space(error) else .Io
}

// Writes chunks to a file of the root's tmp folder, syncs it and renames it to
// path, which then holds all of it or what it held before, also after a power cut.
@(private)
file_write :: proc(s:^Store,root,path:string,chunks:[][]u8,modified:Maybe(time.Time)=nil) -> Error {
    temp_buffer:[PATH_BYTES]u8
    temp,file:=temp_create(s,root,&temp_buffer) or_return
    error:Error
    at:i64
    for chunk in chunks {
        if error=io_write_at(s,file,chunk,at);error!=.None {break}
        at+=i64(len(chunk))
    }
    if error==.None {error=io_sync(s,file)}
    os.close(file)
    if when_,ok:=modified.?;ok && error==.None {error=os_error(os.change_times(temp,when_,when_))}
    if error==.None {error=io_rename(s,temp,path)}
    if error!=.None {
        io_remove(s,temp)
        return error
    }
    io_folder_sync(s,path[:strings.last_index_byte(path,'/')])
    return .None
}

// A new file of the root's tmp folder, open to write; its path is in buffer.
@(private)
temp_create :: proc(s:^Store,root:string,buffer:^[PATH_BYTES]u8) -> (path:string,file:^os.File,error:Error) {
    for _ in 0..<TEMP_ATTEMPTS {
        path=temp_name(root,"write-",buffer) or_return
        created,create_error:=io_create(s,path)
        if create_error==.None {return path,created,.None}
        if create_error!=.Invalid_Argument {return "",nil,create_error}
    }
    return "",nil,.Io
}

@(private)
TEMP_ATTEMPTS :: 8

// tmp/<prefix><random hex>, random from the system so that processes sharing
// the root do not collide.
@(private)
temp_name :: proc(root,prefix:string,buffer:^[PATH_BYTES]u8) -> (string,Error) {
    random:Hash
    crypto.rand_bytes(random[:16])
    text:[64]u8
    name:[96]u8
    if len(prefix)>len(name)-32 {return "",.Invalid_Argument}
    copy(name[:],prefix)
    copy(name[len(prefix):],hex(random,&text)[:32])
    return join(buffer,root,"tmp",string(name[:len(prefix)+32]))
}

// The file operations a test counts and can refuse as a full volume. A store
// value of nil counts nothing.

// Creates path, which must not exist; Invalid_Argument when it does.
@(private)
io_create :: proc(s:^Store,path:string) -> (^os.File,Error) {
    if h:=hooks_of(s);h!=nil {intrinsics.atomic_add(&h.creates,1)}
    file,error:=file_open(path,{.Read,.Write,.Create,.Excl})
    if error==.Exist {return nil,.Invalid_Argument}
    if error!=nil {return nil,os_error(error)}
    return file,.None
}

@(private)
io_open :: proc(s:^Store,path:string,flags:=os.File_Flags{.Read}) -> (^os.File,Error) {
    if h:=hooks_of(s);h!=nil {intrinsics.atomic_add(&h.opens,1)}
    file,error:=file_open(path,flags)
    if error!=nil {return nil,os_error(error)}
    return file,.None
}

@(private)
io_write_at :: proc(s:^Store,file:^os.File,bytes:[]u8,offset:i64) -> Error {
    if h:=hooks_of(s);h!=nil {
        intrinsics.atomic_add(&h.writes,1)
        if h.limited {
            // The end this write reaches is taken from the volume at once, whatever other threads take.
            size,_:=os.file_size(file)
            grows:=max(offset+i64(len(bytes))-size,0)
            for {
                space:=intrinsics.atomic_load(&h.space)
                if grows>space {return .No_Space}
                if _,ok:=intrinsics.atomic_compare_exchange_strong(&h.space,space,space-grows);ok {break}
            }
        }
    }
    n,error:=os.write_at(file,bytes,offset)
    if error!=nil {return os_error(error)}
    if n!=len(bytes) {return .Io}
    return .None
}

// Makes a file just made in folder or renamed into it, or one removed from
// it, outlive a power cut. A file system that syncs no folder keeps an order of
// its own, so that is no error.
@(private)
io_folder_sync :: proc(s:^Store,folder:string) {
    if h:=hooks_of(s);h!=nil {intrinsics.atomic_add(&h.folders,1)}
    base.folder_sync(folder)
}

@(private)
io_sync :: proc(s:^Store,file:^os.File) -> Error {
    if h:=hooks_of(s);h!=nil {
        intrinsics.atomic_add(&h.flushes,1)
        if h.flushing!=nil {h.flushing(h.data)}
    }
    return os_error(os.sync(file))
}

@(private)
io_rename :: proc(s:^Store,from,to:string) -> Error {
    if h:=hooks_of(s);h!=nil {intrinsics.atomic_add(&h.renames,1)}
    return os_error(rename_replace(from,to))
}

// Removes path, giving its bytes back to a limited volume.
@(private)
io_remove :: proc(s:^Store,path:string) -> Error {
    h:=hooks_of(s)
    if h!=nil && h.undeletable {return .Io}
    size:i64
    if h!=nil && h.limited {
        if info,error:=os.stat(path,context.temp_allocator);error==nil {size=info.size}
    }
    removed:=file_remove(path)
    if removed!=nil {return os_error(removed)}
    if h!=nil && h.limited {intrinsics.atomic_add(&h.space,size)}
    return .None
}

// The bytes the volume of the root still takes; max(i64) when the system does not say.
@(private)
io_room :: proc(s:^Store) -> i64 {
    if h:=hooks_of(s);h!=nil && h.limited {return intrinsics.atomic_load(&h.space)}
    free,known:=base.disk_free(s.root)
    return free if known else max(i64)
}

// The time a file or folder was last changed, in nanoseconds.
@(private)
io_time :: proc(s:^Store,path:string) -> (i64,Error) {
    info,error:=os.stat(path,s.state.allocator)
    if error!=nil {return 0,os_error(error)}
    defer os.file_info_delete(info,s.state.allocator)
    return info.modification_time._nsec,.None
}

@(private)
io_list :: proc(s:^Store,path:string) -> ([]os.File_Info,Error) {
    if h:=hooks_of(s);h!=nil {intrinsics.atomic_add(&h.listings,1)}
    entries,error:=os.read_all_directory_by_path(path,s.state.allocator)
    if error!=nil {return nil,os_error(error)}
    if h:=hooks_of(s);h!=nil && h.listed!=nil {h.listed(h.data,path)}
    return entries,.None
}

@(private)
hooks_of :: proc "contextless" (s:^Store) -> ^Hooks {
    if s==nil || s.state==nil {return nil}
    return s.state.hooks
}
