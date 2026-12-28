package service

import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/hub"

// An S3 bucket on loopback that counts what is read of it. It takes any
// signature: the tests of kai/hub check those the server makes.
@(private)
Bucket :: struct {
    cfg:hub.S3_Config,
    listener:net.TCP_Socket,
    port:int,
    worker:^thread.Thread,
    stop:bool,
    objects:map[string][]u8, // of the worker
    gets,read_bytes:int,     // atomic
}

@(private)
bucket_start :: proc(m:^Bucket) -> bool {
    listener,e:=net.listen_tcp({net.IP4_Loopback,0})
    if e!=nil {return false}
    bound,_:=net.bound_endpoint(listener)
    m.listener,m.port=listener,bound.port
    endpoint:=fmt.tprintf("http://127.0.0.1:%d",m.port)
    m.cfg={endpoint=endpoint,public_endpoint=endpoint,bucket="bucket",access_key="example",secret_key="secret"}
    m.worker=thread.create_and_start_with_poly_data(m,proc(m:^Bucket) {
        defer kai.thread_end()
        m.objects=make(map[string][]u8,context.temp_allocator)
        for !sync.atomic_load(&m.stop) {
            socket,_,err:=net.accept_tcp(m.listener)
            if err!=nil {return}
            defer net.close(socket)
            net.set_option(socket,.Receive_Timeout,2*time.Second)
            net.set_option(socket,.Send_Timeout,2*time.Second)
            bucket_answer(m,socket)
        }
    })
    if m.worker==nil {net.close(listener);return false}
    return true
}

@(private)
bucket_stop :: proc(m:^Bucket) {
    sync.atomic_store(&m.stop,true)
    if s,e:=net.dial_tcp_from_endpoint({net.IP4_Loopback,m.port});e==nil {net.close(s)}
    thread.join(m.worker)
    thread.destroy(m.worker)
    net.close(m.listener)
}

@(private="file")
bucket_answer :: proc(m:^Bucket,socket:net.TCP_Socket) {
    received:=make([dynamic]u8,context.temp_allocator)
    buf:=make([]u8,64<<10,context.temp_allocator)
    more :: proc(socket:net.TCP_Socket,received:^[dynamic]u8,buf:[]u8) -> bool {
        n,e:=net.recv_tcp(socket,buf)
        if e!=nil || n<=0 {return false}
        append(received,..buf[:n])
        return true
    }
    end:=-1
    for end<0 {
        if !more(socket,&received,buf) {return}
        end=strings.index(string(received[:]),"\r\n\r\n")
    }
    head:=strings.clone(string(received[:end]),context.temp_allocator)
    request,_:=strings.split_iterator(&head,"\r\n")
    method,_:=strings.split_iterator(&request," ")
    target,_:=strings.split_iterator(&request," ")
    path,_,_:=strings.partition(target,"?")
    length:=0
    span:=""
    for line in strings.split_iterator(&head,"\r\n") {
        name,_,value:=strings.partition(line,":")
        switch strings.to_lower(name,context.temp_allocator) {
        case "content-length": length,_=strconv.parse_int(strings.trim_space(value),10)
        case "range": span=strings.trim_prefix(strings.trim_space(value),"bytes=")
        }
    }
    for len(received)<end+4+length {
        if !more(socket,&received,buf) {return}
    }
    object,held:=m.objects[path]
    status,extra:=200,""
    switch {
    case method=="PUT":
        if held {status=412} else {m.objects[strings.clone(path,context.temp_allocator)]=received[end+4:][:length]}
        object=nil
    case !held: status=404
    case method=="DELETE":
        delete_key(&m.objects,path)
        status,object=204,nil
    case method=="GET":
        first,_,last:=strings.partition(span,"-")
        from,a:=strconv.parse_int(first,10)
        to,b:=strconv.parse_int(last,10)
        if !a || !b || from<0 || to<from || to>=len(object) {status,object=416,nil;break}
        extra=fmt.tprintf("Content-Range: bytes %d-%d/%d\r\n",from,to,len(object))
        status,object=206,object[from:to+1]
        sync.atomic_add(&m.gets,1)
        sync.atomic_add(&m.read_bytes,len(object))
    }
    said:=fmt.tprintf("HTTP/1.1 %d Bucket\r\n%sContent-Length: %d\r\n\r\n",status,extra,len(object))
    if hub.http_send(socket,transmute([]u8)said) && method!="HEAD" {hub.http_send(socket,object)}
}
