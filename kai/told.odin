package kai

import "base:runtime"
import "core:mem"
import "mirai:store"

// What a server said last of a team or of one of its repositories, kept on
// the machine so its views, a pull and a publish's checks work while the
// server is away: the document as the server sent it, which this package does
// not read, and the revisions it names, which a sweep keeps as it keeps what a
// workspace names (reach.odin).

SERVER_NAMESPACE :: "kai-server"

// Keeps doc and the revisions it names under name, committed.
told_set :: proc(s:^store.Store,name:string,revisions:[]Revision,doc:[]u8,namespace:=SERVER_NAMESPACE) -> Error {
    w:=writer_make(context.temp_allocator)
    write_value(&w,u32le(len(revisions)))
    write_bytes(&w,mem.slice_data_cast([]u8,revisions))
    write_bytes(&w,doc)
    if w.failed {return .Out_Of_Memory}
    address:=object_put(s,.Told,w.data[:]) or_return
    if e:=store.ref_set(s,namespace,name,address);e!=.None {return store_error(e)}
    return store_error(store.commit(s))
}

// What told_set kept under name, in allocator: Missing when nothing.
told_get :: proc(s:^store.Store,name:string,allocator:=context.temp_allocator,namespace:=SERVER_NAMESPACE) -> (revisions:[]Revision,doc:[]u8,error:Error) {
    address,e:=store.ref_get(s,namespace,name)
    if e!=.None {return nil,nil,store_error(e)}
    return told_read(s,address,allocator)
}

// Forgets what was kept under name.
told_remove :: proc(s:^store.Store,name:string) -> Error {
    if e:=store.ref_remove(s,SERVER_NAMESPACE,name);e!=.None && e!=.Missing {return store_error(e)}
    return .None
}

@(private)
told_read :: proc(s:^store.Store,address:store.Hash,allocator:runtime.Allocator) -> (revisions:[]Revision,doc:[]u8,error:Error) {
    bytes:=object_get(s,address,.Told,allocator) or_return
    r:=Reader{data=bytes}
    count:=u64(read_value(&r,u32le))
    if !count_fits(&r,count,size_of(Revision)) {return nil,nil,.Corrupt}
    revisions=mem.slice_data_cast([]Revision,read_bytes(&r,int(count)*size_of(Revision)))
    return revisions,bytes[r.at:],.None
}
