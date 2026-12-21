package build

import "base:runtime"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mirai:kai"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"

// The last generation of the world of a project, kept with what it was
// generated from: the generator (the program running it), the manifest of
// the project and the listing of every folder the generator walks, each Odin
// file by name, size, time and inode. When none of them changed, the sources
// are not parsed again. A folder with a file written within
// kai.SETTLED_NANOSECONDS keeps no generation, since a change within the same
// tick of its time would not show. Kept in <project>/.mirai/build/world.cache.

@(private)
WORLD_CACHE_MAGIC :: u32(0x4d574331) // "MWC1"

// What a generation is made from, stated without opening a source.
@(private)
World_Inputs :: struct {
    key:u64,           // the generator and the manifest
    folders:[]string,  // walked, in name order
    listings:[]u64,    // of each folder
    settled:bool,      // no file was written within the settling window
    reason:string,     // why the last generation was not taken
}

@(private)
world_cache_file :: proc(root:string) -> string {
    return project.path(project.folder_path(root,.Generated,context.temp_allocator),"build","world.cache",allocator=context.temp_allocator)
}

@(private)
world_cache_inputs :: proc(p:^project.Project,shipped:bool) -> (inputs:World_Inputs) {
    walk:Generator
    walk.packages.allocator,walk.walked.allocator=context.temp_allocator,context.temp_allocator
    {
        context.allocator=context.temp_allocator
        packages_find(&walk,p)
    }
    key:=base.hash_combine(program_identity(),u64(shipped))
    for text in ([]string{p.root,p.engine_root}) {key=base.hash_combine(key,base.name_hash(text))}
    for define in manifest_defines(&p.manifest,context.temp_allocator) {key=base.hash_combine(key,base.name_hash(define))}
    for index in p.active {key=base.hash_combine(key,u64(index))}
    // The manifests say which plugins are active, what they depend on and which ship.
    manifests:=make([dynamic]string,context.temp_allocator)
    append(&manifests,project.path(p.root,project.PROJECT_FILE,allocator=context.temp_allocator))
    for &plugin in p.plugins {append(&manifests,project.path(plugin.folder,project.PLUGIN_FILE,allocator=context.temp_allocator))}
    for file in manifests {
        key=base.hash_combine(key,base.name_hash(file))
        if state,error:=base.file_state(file);error==nil {
            key=base.hash_combine(key,state.size)
            key=base.hash_combine(key,u64(time.to_unix_nanoseconds(state.modified)))
        }
    }
    inputs.key=key
    slice.sort(walk.walked[:])
    inputs.folders=walk.walked[:]
    inputs.listings=make([]u64,len(walk.walked),context.temp_allocator)
    inputs.settled=true
    now:=time.to_unix_nanoseconds(time.now())
    for folder,i in walk.walked {
        settled:bool
        inputs.listings[i],settled=folder_listing(folder,now)
        inputs.settled&&=settled
    }
    return
}

// The program that runs, by the size and time of its file: what reads the
// sources is the code it was built from.
@(private)
program_identity :: proc() -> (key:u64) {
    key=u64(WORLD_CACHE_MAGIC)
    if program,error:=os.get_executable_path(context.temp_allocator);error==nil {
        if state,state_error:=base.file_state(program);state_error==nil {
            key=base.hash_combine(key,state.size)
            key=base.hash_combine(key,u64(time.to_unix_nanoseconds(state.modified)))
        }
    }
    return
}

// What the listing of a folder says of its Odin sources but tests and of
// its folders: their names, and the size, time and inode of each source.
// settled is false when it cannot be listed or a source was written within
// kai.SETTLED_NANOSECONDS of now.
@(private)
folder_listing :: proc(folder:string,now:i64) -> (h:u64,settled:bool) {
    entries,error:=base.source_list(folder,context.temp_allocator)
    if error!=nil {return 0,false}
    slice.sort_by(entries,proc(a,b:base.Folder_Entry) -> bool {return a.name<b.name})
    h=base.name_hash(folder)
    settled=true
    for e in entries {
        if e.kind==.Folder {
            h=base.hash_combine(h,base.name_hash(e.name))
            continue
        }
        if !strings.has_suffix(e.name,".odin") || strings.has_suffix(e.name,"_test.odin") {continue}
        h=base.hash_combine(h,base.name_hash(e.name))
        h=base.hash_combine(h,e.size)
        h=base.hash_combine(h,u64(e.modified))
        h=base.hash_combine(h,e.inode)
        if e.modified>=now-kai.SETTLED_NANOSECONDS {settled=false}
    }
    return
}

@(private)
LIBRARY_NAMES_MAGIC :: u32(0x4d4c4e31) // "MLN1"

// What the sources of a plugin library name of the declarations of others
// (declared_named) and the files they load, as the last reading found them,
// when the listings of its folders (folder_listing) are what that reading
// listed: then its sources are neither parsed nor read. Kept beside its stamp.
@(private)
library_names_take :: proc(lib:^Plugin_Library,key:u64) -> (names:map[string]bool,loaded:[]string,ok:bool) {
    data,error:=serial.file_read(library_names_file(lib),context.temp_allocator,limit=64<<20)
    if error!=.None {return}
    r:=Cache_Reader{data=data}
    if cache_u32(&r)!=LIBRARY_NAMES_MAGIC || cache_u64(&r)!=key {return}
    names=make(map[string]bool,context.temp_allocator)
    count:=min(int(cache_u32(&r)),len(data))
    for _ in 0..<count {
        name:=cache_text(&r)
        names[name]=true
    }
    list:=make([dynamic]string,0,min(int(cache_u32(&r)),len(data)),context.temp_allocator)
    for _ in 0..<cap(list) {append(&list,cache_text(&r))}
    if r.short || r.at!=len(data) {return nil,nil,false}
    return names,list[:],true
}

@(private)
library_names_keep :: proc(lib:^Plugin_Library,key:u64,names:map[string]bool,loaded:[]string) {
    w:=make([dynamic]u8,context.temp_allocator)
    cache_put_u32(&w,LIBRARY_NAMES_MAGIC)
    cache_put_u64(&w,key)
    sorted:=make([dynamic]string,0,len(names),context.temp_allocator)
    for name in names {append(&sorted,name)}
    slice.sort(sorted[:])
    cache_put_u32(&w,u32(len(sorted)))
    for name in sorted {cache_put_text(&w,name)}
    cache_put_u32(&w,u32(len(loaded)))
    for file in loaded {cache_put_text(&w,file)}
    file:=library_names_file(lib)
    if base.make_directory_all(os.dir(file))!=nil {return}
    _=serial.file_write_atomic(file,w[:])
}

@(private)
library_names_file :: proc(lib:^Plugin_Library) -> string {
    return strings.concatenate({strings.trim_suffix(lib.stamp,".stamp"),".names"},context.temp_allocator)
}

// The last generation, when it was made from these inputs; otherwise
// inputs.reason says what changed.
@(private)
world_cache_take :: proc(p:^project.Project,inputs:^World_Inputs,allocator:runtime.Allocator) -> (out:Generated,ok:bool) {
    data,error:=serial.file_read(world_cache_file(p.root),context.temp_allocator,limit=256<<20)
    if error!=.None {
        inputs.reason="no generation kept"
        return
    }
    r:=Cache_Reader{data=data}
    if cache_u32(&r)!=WORLD_CACHE_MAGIC {
        inputs.reason="the generation kept is of another version"
        return
    }
    key:=cache_u64(&r)
    count:=int(cache_u32(&r))
    if r.short || count>len(data) {
        inputs.reason="the generation kept is damaged"
        return
    }
    folders:=make(map[string]u64,count,context.temp_allocator)
    for _ in 0..<count {
        folder:=cache_text(&r)
        listing:=cache_u64(&r)
        folders[folder]=listing
    }
    if r.short {
        inputs.reason="the generation kept is damaged"
        return
    }
    if key!=inputs.key {
        inputs.reason="the generator or the plugins of the project changed"
        return
    }
    for folder,i in inputs.folders {
        if listing,found:=folders[folder];!found || listing!=inputs.listings[i] {
            shown:=folder
            for root in ([2]string{p.root,p.engine_root}) {
                if len(folder)>len(root) && folder[len(root)]=='/' && project.path_same(folder[:len(root)],root) {shown=folder[len(root)+1:];break}
            }
            inputs.reason=fmt.tprintf("%s changed",shown)
            return
        }
    }
    if len(folders)!=len(inputs.folders) {
        inputs.reason="a folder of sources was removed"
        return
    }
    context.allocator=allocator
    texts:[5]string
    for &text in texts {text=strings.clone(cache_text(&r))}
    out.game_world,out.editor_world,out.shipped_world,out.editor_main,out.game_main=texts[0],texts[1],texts[2],texts[3],texts[4]
    if out.shipped_world=="" {out.shipped_world=out.game_world}
    out.schema=slice.clone(transmute([]u8)cache_text(&r))
    lists:[2][]string
    for &list in lists {
        list=make([]string,min(int(cache_u32(&r)),len(data)))
        for &text in list {text=strings.clone(cache_text(&r))}
    }
    out.rollback,out.machine_settings=lists[0],lists[1]
    out.asset_refs=make([]Asset_Ref,min(int(cache_u32(&r)),len(data)))
    for &ref in out.asset_refs {
        ref.path,ref.file=strings.clone(cache_text(&r)),strings.clone(cache_text(&r))
        ref.id={cache_u64(&r),cache_u64(&r)}
        ref.line,ref.column=int(cache_u32(&r)),int(cache_u32(&r))
        flags:=cache_u32(&r)
        ref.spawn,ref.shipped=flags&1!=0,flags&2!=0
    }
    if r.short || r.at!=len(data) {
        inputs.reason="the generation kept is damaged"
        return {},false
    }
    return out,true
}

// Keeps a generation made from settled inputs.
@(private)
world_cache_keep :: proc(p:^project.Project,inputs:^World_Inputs,out:^Generated) {
    file:=world_cache_file(p.root)
    if !inputs.settled {
        _=os.remove(file)
        return
    }
    w:=make([dynamic]u8,context.temp_allocator)
    cache_put_u32(&w,WORLD_CACHE_MAGIC)
    cache_put_u64(&w,inputs.key)
    cache_put_u32(&w,u32(len(inputs.folders)))
    for folder,i in inputs.folders {
        cache_put_text(&w,folder)
        cache_put_u64(&w,inputs.listings[i])
    }
    // The world that ships is most often the game world.
    shipped:=out.shipped_world if out.shipped_world!=out.game_world else ""
    for text in ([5]string{out.game_world,out.editor_world,shipped,out.editor_main,out.game_main}) {cache_put_text(&w,text)}
    cache_put_text(&w,string(out.schema))
    for list in ([2][]string{out.rollback,out.machine_settings}) {
        cache_put_u32(&w,u32(len(list)))
        for text in list {cache_put_text(&w,text)}
    }
    cache_put_u32(&w,u32(len(out.asset_refs)))
    for ref in out.asset_refs {
        cache_put_text(&w,ref.path)
        cache_put_text(&w,ref.file)
        cache_put_u64(&w,ref.id[0])
        cache_put_u64(&w,ref.id[1])
        cache_put_u32(&w,u32(ref.line))
        cache_put_u32(&w,u32(ref.column))
        cache_put_u32(&w,u32(ref.spawn)|u32(ref.shipped)<<1)
    }
    if base.make_directory_all(os.dir(file))!=nil {return}
    _=serial.file_write_atomic(file,w[:])
}

@(private)
Cache_Reader :: struct {data:[]u8,at:int,short:bool}

@(private)
cache_take :: proc(r:^Cache_Reader,n:int) -> []u8 {
    if r.short || n<0 || n>len(r.data)-r.at {
        r.short=true
        return nil
    }
    r.at+=n
    return r.data[r.at-n:r.at]
}

@(private)
cache_u32 :: proc(r:^Cache_Reader) -> u32 {
    bytes:=cache_take(r,4)
    return 0 if bytes==nil else endian.unchecked_get_u32le(bytes)
}

@(private)
cache_u64 :: proc(r:^Cache_Reader) -> u64 {
    bytes:=cache_take(r,8)
    return 0 if bytes==nil else endian.unchecked_get_u64le(bytes)
}

// Lent from the data read.
@(private)
cache_text :: proc(r:^Cache_Reader) -> string {
    return string(cache_take(r,int(cache_u32(r))))
}

@(private)
cache_put_u32 :: proc(w:^[dynamic]u8,value:u32) {
    bytes:[4]u8
    endian.unchecked_put_u32le(bytes[:],value)
    append(w,..bytes[:])
}

@(private)
cache_put_u64 :: proc(w:^[dynamic]u8,value:u64) {
    bytes:[8]u8
    endian.unchecked_put_u64le(bytes[:],value)
    append(w,..bytes[:])
}

@(private)
cache_put_text :: proc(w:^[dynamic]u8,text:string) {
    cache_put_u32(w,u32(len(text)))
    append(w,text)
}
