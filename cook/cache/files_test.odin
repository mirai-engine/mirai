package cache

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:testing"
import "core:time"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:store"

// The files of an entry come back by name, whole, from any store of its root,
// and one written out is a file of its own; the refs of a cache list the last
// read first, a read sets a stale ref again, and a forgotten entry is gone.
@(test)
an_entry_gives_back_its_files_by_name_and_as_files :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    folder:=base.test_folder(t,"cache-entries")
    if folder=="" {return}
    root:=fmt.tprintf("%s/store",folder)
    writer,writer_error:=store.open(root,context.temp_allocator)
    if !testing.expect_value(t,writer_error,store.Error.None) {return}
    defer store.close(&writer)
    reader,reader_error:=store.open(root,context.temp_allocator)
    if !testing.expect_value(t,reader_error,store.Error.None) {return}
    defer store.close(&reader)

    big:=make([]u8,3*store.CHUNK_MAX+17,context.temp_allocator)
    for &b,i in big {b=u8(i*31>>3)}
    small:=transmute([]u8)string("entry")
    // A ref only moves forward in time: the stale ones are written stale.
    long_ago:=time.time_add(time.now(),-2*store.CACHE_TOUCH)
    testing.expect(t,entry_put(&writer,"libs","lib-a",{{"binary",big},{"symbols",small},{"empty",nil}},long_ago))
    testing.expect(t,!entry_put(&writer,"libs","Not A Ref",{{"binary",small}}),"a name the store refuses")
    testing.expect(t,!entry_put(&writer,"libs","lib-none",{}),"an entry of no file")

    e,found:=entry_open(&reader,"libs","lib-a")
    if !testing.expect(t,found) {return}
    defer entry_close(&e)
    testing.expect_value(t,len(e.names),3)
    read,read_ok:=entry_read(&e,"binary",context.temp_allocator)
    testing.expect(t,read_ok && string(read)==string(big),"the first file whole")
    read,read_ok=entry_read(&e,"symbols",context.temp_allocator)
    testing.expect(t,read_ok && string(read)=="entry","a file after a large one")
    read,read_ok=entry_read(&e,"empty",context.temp_allocator)
    testing.expect(t,read_ok && len(read)==0,"an empty file")
    _,read_ok=entry_read(&e,"missing",context.temp_allocator)
    testing.expect(t,!read_ok,"a file the entry does not have")

    path:=fmt.tprintf("%s/binary.so",folder)
    testing.expect(t,entry_write(&e,"binary",path))
    written,written_error:=os.read_entire_file(path,context.temp_allocator)
    testing.expect(t,written_error==nil && string(written)==string(big),"written out whole")
    testing.expect(t,!entry_write(&e,"binary",path),"never over a file that is there")
    testing.expect(t,!entry_write(&e,"missing",fmt.tprintf("%s/missing.so",folder)))
    testing.expect(t,!os.exists(fmt.tprintf("%s/missing.so",folder)),"nothing is left of a write that failed")

    // The last set or read first; a read sets a stale ref again, in touched when given.
    testing.expect(t,entry_put(&writer,"libs","lib-b",{{"binary",small}},time.time_add(long_ago,time.Second)))
    testing.expect(t,entry_put(&writer,"libs","other-c",{{"binary",small}}))
    listed:=entries_of(&reader,"libs","lib-")
    testing.expectf(t,len(listed)==2 && listed[0].name=="lib-b" && listed[1].name=="lib-a","%v",listed)
    stale,stale_found:=entry_open(&reader,"libs","lib-a")
    if !testing.expect(t,stale_found) {return}
    touched:=make([dynamic]store.Ref_Set,context.temp_allocator)
    entry_used(&stale,&touched)
    testing.expect(t,len(touched)==1 && touched[0].name=="lib-a","a stale ref goes to touched")
    // Its names outlive the entry and the memory it was read into.
    buffer:[4096]u8
    arena:mem.Arena
    mem.arena_init(&arena,buffer[:])
    held,held_found:=entry_open(&reader,"libs","lib-a",mem.arena_allocator(&arena))
    kept:=make([dynamic]store.Ref_Set,context.temp_allocator)
    if held_found {
        entry_used(&held,&kept)
        entry_close(&held)
    }
    slice.fill(buffer[:],0)
    testing.expect(t,held_found && len(kept)==1 && kept[0].name=="lib-a" && kept[0].namespace!="","the names of a touched ref outlive the entry")
    entry_used(&stale)
    entry_close(&stale)
    listed=entries_of(&reader,"libs","lib-")
    testing.expectf(t,len(listed)==2 && listed[0].name=="lib-a","a read sets it again: %v",listed)

    entry_forget(&writer,"libs","lib-b")
    _,gone:=entry_open(&reader,"libs","lib-b")
    testing.expect(t,!gone,"a forgotten entry is gone")
}

// An object under a ref of a cache that is not laid out as an entry is a
// miss: another version, more files than it says, sizes that do not add up
// to the object, or no meta.
@(test)
an_object_not_laid_out_as_an_entry_is_a_miss :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    folder:=base.test_folder(t,"cache-hostile-entries")
    if folder=="" {return}
    s,error:=store.open(fmt.tprintf("%s/store",folder),context.temp_allocator)
    if !testing.expect_value(t,error,store.Error.None) {return}
    defer store.close(&s)
    Case :: struct {version:u32,count:u64,sizes:[]u64,data:string,meta:bool}
    cases:=[]Case{
        {ENTRY_VERSION,1,{4},"data",true},
        {ENTRY_VERSION+1,1,{4},"data",true},
        {ENTRY_VERSION,2,{4},"data",true},
        {ENTRY_VERSION,1,{5},"data",true},
        {ENTRY_VERSION,1,{3},"data",true},
        {ENTRY_VERSION,0,{},"data",true},
        {ENTRY_VERSION,ENTRY_FILES_MAX+1,{4},"data",true},
        {ENTRY_VERSION,1,{4},"data",false},
    }
    namespace:[store.NAME_MAX]u8
    for c,i in cases {
        meta:serial.Writer
        serial.writer_init(&meta,64,context.temp_allocator)
        serial.write_u32(&meta,c.version)
        serial.write_varint(&meta,c.count)
        for size in c.sizes {
            serial.write_string(&meta,"file")
            serial.write_varint(&meta,size)
        }
        p,begun:=store.put_begin(&s)
        if !testing.expect_value(t,begun,store.Error.None) {return}
        testing.expect_value(t,store.put_write(&p,transmute([]u8)c.data),store.Error.None)
        object,_,finished:=store.put_finish(&p,serial.writer_bytes(&meta) if c.meta else nil)
        if !testing.expect_value(t,finished,store.Error.None) {return}
        name:=fmt.tprintf("case-%d",i)
        testing.expect_value(t,store.ref_set(&s,folder_namespace("libs",&namespace),name,object),store.Error.None)
        e,found:=entry_open(&s,"libs",name)
        entry_close(&e)
        testing.expectf(t,found==(i==0),"case %d: found %v",i,found)
    }
}
