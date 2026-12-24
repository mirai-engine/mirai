package remote

import "core:fmt"
import "core:net"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:kai"

// A server of these tests that answers as its script says: it accepts each
// connection and gives it to script.
Fake :: struct {
    identity:kai.Identity,
    link:kai.Link,
    port:int,
    script:proc(f:^Fake,c:^kai.Conn),
    data:rawptr,
    connections:int,
    stop:bool, // atomic: the script ends
    thread:^thread.Thread,
}

fake_start :: proc(f:^Fake,script:proc(f:^Fake,c:^kai.Conn),data:rawptr=nil,
                   connections:=1) -> bool {
    f^={identity=kai.identity_make(),script=script,data=data,connections=connections}
    if !kai.link_bind(&f.link,net.IP4_Loopback,0) {return false}
    f.port=kai.link_port(&f.link)
    if !kai.link_serve(&f.link,f.identity,8) {return false}
    f.thread=thread.create_and_start_with_poly_data(f,proc(f:^Fake) {
        defer kai.thread_end()
        // Once it served all it was to, it is away.
        defer kai.link_accept_end(&f.link)
        for _ in 0..<f.connections {
            if sync.atomic_load(&f.stop) {return}
            c:=kai.link_accept(&f.link)
            if c==nil {return}
            defer kai.conn_free(c)
            kai.conn_patience(c,2*time.Millisecond)
            f.script(f,c)
        }
    })
    return f.thread!=nil
}

// Ends the script and waits for it; the connection ends with it.
fake_stop :: proc(f:^Fake) {
    sync.atomic_store(&f.stop,true)
    kai.link_accept_end(&f.link)
    thread.join(f.thread)
    thread.destroy(f.thread)
    kai.link_stop(&f.link)
}

fake_name :: proc(f:^Fake) -> string {
    return kai.server_text(fmt.tprintf("127.0.0.1:%d",f.port),f.identity.key)
}

// The next request, its id and its body after the id; ok false once the
// script is stopped or the connection ended.
fake_receive :: proc(f:^Fake,c:^kai.Conn,buffer:[]u8,wait:=time.Duration(0)) -> (kind:kai.Msg,id:u32,body:[]u8,ok:bool) {
    started:=time.tick_now()
    for !sync.atomic_load(&f.stop) {
        bytes:[]u8
        kind,bytes,ok=kai.conn_receive(c,buffer,&f.stop,10*time.Millisecond)
        if ok {
            if len(bytes)<4 {return {},0,nil,false}
            return kind,u32(bytes[0])|u32(bytes[1])<<8|u32(bytes[2])<<16|u32(bytes[3])<<24,bytes[4:],true
        }
        if wait>0 && time.tick_since(started)>=wait {return}
    }
    return
}

// Sends a message of kind for the request id: its parts after the id.
fake_send :: proc(c:^kai.Conn,kind:kai.Msg,id:u32,parts:..[]u8) -> bool {
    head:=transmute([4]u8)u32le(id)
    body:=make([dynamic]u8,context.temp_allocator)
    append(&body,..head[:])
    for p in parts {append(&body,..p)}
    return kai.conn_send(c,kind,body[:])
}
