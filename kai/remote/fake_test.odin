package remote

import "core:fmt"
import "core:net"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:kai"

// A server of these tests that answers as its script says: it accepts one
// connection, runs the handshake and gives the connection to script.
@(private)
Fake :: struct {
    identity:kai.Identity,
    listener:net.TCP_Socket,
    port:int,
    script:proc(f:^Fake,c:^kai.Conn),
    data:rawptr,
    stop:bool, // atomic: the script ends
    thread:^thread.Thread,
}

@(private)
fake_start :: proc(f:^Fake,script:proc(f:^Fake,c:^kai.Conn),data:rawptr=nil) -> bool {
    f^={identity=kai.identity_make(),script=script,data=data}
    listener,e:=net.listen_tcp({net.IP4_Loopback,0})
    if e!=nil {return false}
    bound,_:=net.bound_endpoint(listener)
    f.listener,f.port=listener,bound.port
    f.thread=thread.create_and_start_with_poly_data(f,proc(f:^Fake) {
        defer kai.thread_end()
        socket,remote,e:=net.accept_tcp(f.listener)
        if e!=nil {return}
        c,ce:=kai.conn_accept(socket,remote,f.identity)
        if ce!=.None {
            net.close(socket)
            return
        }
        defer kai.conn_free(c)
        kai.conn_patience(c,2*time.Millisecond)
        f.script(f,c)
    })
    return f.thread!=nil
}

// Ends the script and waits for it; the connection ends with it.
@(private)
fake_stop :: proc(f:^Fake) {
    sync.atomic_store(&f.stop,true)
    // An accept that nobody dialled wakes for one more connection.
    if s,e:=net.dial_tcp_from_endpoint({net.IP4_Loopback,f.port});e==nil {net.close(s)}
    thread.join(f.thread)
    thread.destroy(f.thread)
    net.close(f.listener)
}

@(private)
fake_name :: proc(f:^Fake) -> string {
    return kai.server_text(fmt.tprintf("127.0.0.1:%d",f.port),f.identity.key)
}

// The next request, its id and its body after the id; ok false once the
// script is stopped or the connection ended.
@(private)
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
@(private)
fake_send :: proc(c:^kai.Conn,kind:kai.Msg,id:u32,parts:..[]u8) -> bool {
    head:=transmute([4]u8)u32le(id)
    body:=make([dynamic]u8,context.temp_allocator)
    append(&body,..head[:])
    for p in parts {append(&body,..p)}
    return kai.conn_send(c,kind,body[:])
}
