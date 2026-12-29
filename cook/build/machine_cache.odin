package build

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:time"
import "mirai:cook/cache"
import ka "mirai:cook/kai"
import "mirai:cook/workspace"
import "mirai:project"
import "mirai:store"

// The libraries of the engine, of plugins and of projects, and the stages of
// the shaders, are kept in the machine store (cook/cache.entry_put), for every
// checkout of the machine. A library is published into the folder that loads
// it as a file of its own, decoded from the store: the store keeps its chunks
// compressed, so no file of the cache can be linked or cloned. The sweep of
// the machine's store (machine_store_close) is the one collection of what
// builds keep: it forgets the entries read longest ago (store.CACHE_TTL and
// the budget of cook/cache.machine_policy).

// The files of a binary in an entry: the binary and, on Windows, its symbols.
@(private)
CACHE_BINARY :: "binary"
@(private)
CACHE_SYMBOLS :: "symbols"

// How often builds sweep the machine's store, at most.
@(private)
SWEEP_EVERY :: 24*time.Hour

// The file of the machine's store whose time says when a build last swept it.
@(private)
SWEPT_FILE :: "swept"

// The folders of the shared cache that held what the machine store keeps: removed once seen.
@(private)
RETIRED_CACHES :: [?]string{"engine-libraries","plugins","targets","shaders/stages"}

// The store of root, the machine's when "", open for the caches of a build;
// unopened when it does not open, and then every library compiles.
@(private)
machine_store_open :: proc(root:string) -> (s:store.Store) {
    at:=root if root!="" else store.default_root(context.temp_allocator)
    if at=="" {return}
    opened,error:=store.open(at,runtime.heap_allocator())
    if error!=.None {
        if error==.Unsupported_Layout {fmt.eprintfln("mirai: build cache at %s uses an incompatible store layout (%s); rebuilding without cache",at,store.error_text(error))}
        return
    }
    return opened
}

// Sweeps s once SWEEP_EVERY passed since a build last did, with what Kai
// holds live (cook/kai.sweep), and closes it. Before that, only what is due goes
// (cook/kai.cache_upkeep), as when the disk is low. MIRAI_CACHE_SWEEP=0 leaves
// both to `mirai kai clean`.
@(private)
machine_store_close :: proc(s:^store.Store,engine_root:string) {
    if s.state==nil {return}
    defer store.close(s)
    if os.get_env("MIRAI_CACHE_SWEEP",context.temp_allocator)=="0" {return}
    marker:=project.path(s.root,SWEPT_FILE,allocator=context.temp_allocator)
    if info,error:=os.stat(marker,context.temp_allocator);error==nil && time.diff(info.modification_time,time.now())<SWEEP_EVERY {
        _,_=ka.cache_upkeep(s,engine_root)
        return
    }
    if result,error:=ka.sweep(s,engine_root);error==.None && !result.busy {_=os.write_entire_file(marker,[]u8{})}
}

// Removes the folders of the shared cache of root that RETIRED_CACHES names.
@(private)
retired_caches_remove :: proc(root:string) {
    found:=make([dynamic]string,context.temp_allocator)
    for name in RETIRED_CACHES {
        if path:=workspace.cache_folder(root,name,context.temp_allocator);os.exists(path) {append(&found,path)}
    }
    if len(found)>0 {remove_later(found[:])}
}

// Keeps the binary at from, with its symbols when symbols and it has them,
// as the entry ref of the cache name. A failure only costs building it again.
@(private)
binary_cache_put :: proc(s:^store.Store,name,ref,from:string,symbols:=ODIN_OS==.Windows) -> bool {
    if s==nil || s.state==nil {return false}
    binary,error:=os.read_entire_file(from,context.allocator)
    if error!=nil {return false}
    defer delete(binary)
    files:=make([dynamic]cache.Entry_File,0,2,context.temp_allocator)
    append(&files,cache.Entry_File{CACHE_BINARY,binary})
    pdb:[]u8
    defer delete(pdb)
    if symbols {
        if data,read_error:=os.read_entire_file(binary_pdb(from),context.allocator);read_error==nil {
            pdb=data
            append(&files,cache.Entry_File{CACHE_SYMBOLS,pdb})
        }
    }
    return cache.entry_put(s,name,ref,files[:])
}

// Publishes the binary of the entry ref of the cache name at to, with its
// symbols beside it when symbols, or none when the entry has none. False
// when there is no such entry or it cannot be published whole.
@(private)
binary_cache_publish :: proc(s:^store.Store,name,ref,to:string,symbols:=ODIN_OS==.Windows) -> bool {
    e,found:=cache.entry_open(s,name,ref)
    if !found {return false}
    defer cache.entry_close(&e)
    if cache.entry_file(&e,CACHE_BINARY)<0 {return false}
    pdb:=binary_pdb(to)
    if symbols {
        if cache.entry_file(&e,CACHE_SYMBOLS)>=0 {
            if !entry_publish(&e,CACHE_SYMBOLS,pdb) {return false}
        } else if os.is_file(pdb) && os.remove(pdb)!=nil {
            return false
        }
    }
    if !entry_publish(&e,CACHE_BINARY,to) {
        if symbols {_=os.remove(pdb)}
        return false
    }
    cache.entry_used(&e)
    return true
}

// Writes a file of an entry beside to and renames it into place.
@(private)
entry_publish :: proc(e:^cache.Entry,file,to:string) -> bool {
    folder,_:=os.split_path(to)
    staged,named:=binary_temp_path(folder)
    if !named || !cache.entry_write(e,file,staged) {return false}
    if publish(staged,to) {return true}
    _=os.remove(staged)
    return false
}
