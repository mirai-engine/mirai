package hub

import "core:net"
import "mirai:kai"
import "mirai:kai/authority"

// What the program that runs a server adds to it: requests of its own, who a
// device belongs to, listeners beside the server's, and what it keeps in the
// server's folder. The server runs whole without one, and an extension reads
// and writes the server's state through what this package makes public. Any
// procedure may be nil. data goes to each and lives until close returned.
Extension :: struct {
    data:rawptr,
    // Its flags, as the usage of serve lists them, and the taking of one: how
    // many arguments from name on are its own (0: none), and whether value
    // reads. value is "" when the arguments end at name.
    usage:string,
    flag:proc(data:rawptr,name,value:string) -> (taken:int,ok:bool),
    // The server's folder is open, its secrets are read and nothing listens
    // yet. why: "", or what is wrong and what to do. An extension that knows
    // whose the devices are sets sv.backing.accounts here.
    open:proc(data:rawptr,sv:^Server) -> (why:string),
    // The server listens, at address.
    start:proc(data:rawptr,sv:^Server,address:net.Address) -> (why:string),
    // Prints what whoever runs the server is told of it.
    said:proc(data:rawptr,sv:^Server),
    // sv.stopping is set: what it listens on ends, and its threads.
    stop:proc(data:rawptr,sv:^Server),
    // Frees what open made, or as much of it as open got to.
    close:proc(data:rawptr,sv:^Server),
    // Serves a request of a kind from kai.MSG_EXTENSION on, as the server's own
    // are: false ends the connection. The server's fence is held shared.
    request:proc(data:rawptr,se:^Caller,kind:kai.Msg,id:u32,r:^kai.Reader) -> bool,
    // A connection ended: what the extension kept in se.extension goes.
    leave:proc(data:rawptr,se:^Caller),
    // Before each sweep of the stores. now: Unix seconds.
    sweep:proc(data:rawptr,sv:^Server,now:i64),
    // Says what is wrong with what it keeps (problem). v.sv has its root, its
    // backing and its blobs alone.
    verify:proc(data:rawptr,v:^Verify),
    // Holds what it keeps under root to change its format, then, once the
    // server's documents are written (done) or were left as they are, does so
    // and lets go. Both on one thread, the second whenever the first ran.
    migrate_begin:proc(data:rawptr,root:string) -> (why:string),
    migrate_end:proc(data:rawptr,done:bool) -> (why:string),
    // Copies what it keeps to a snapshot at dest (server_checkpoint).
    checkpoint:proc(data:rawptr,sv:^Server,dest:string) -> authority.Error,
}
