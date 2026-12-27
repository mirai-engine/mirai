package hub

import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"

HTTP_Event :: enum {refs,locks,proposals}

// A slow browser coalesces changes by kind. Publishers never wait for TCP.
@(private)
http_notify :: proc(sv:^Server,repo:kai.Repo_Id,kind:HTTP_Event) {
    h:=sv.http
    if h==nil {return}
    sync.mutex_lock(&h.lock)
    for &w in h.workers {if w.watch==repo {w.pending+=bit_set[HTTP_Event]{kind}}}
    sync.mutex_unlock(&h.lock)
}

@(private)
http_subscribe :: proc(q:^HTTP_Request,id:kai.Repo_Id) -> HTTP_Response {
    h:=q.sv.http
    sync.mutex_lock(&h.lock)
    defer sync.mutex_unlock(&h.lock)
    if h.streams>=len(h.workers)/2 {return http_error(503)}
    h.streams+=1
    q.worker.watch=id
    return {stream=true}
}

@(private)
http_stream :: proc(q:^HTTP_Request) {
    w,h:=q.worker,q.sv.http
    id:=w.watch
    defer {
        sync.mutex_lock(&h.lock)
        w.watch,w.pending={},{}
        h.streams-=1
        sync.mutex_unlock(&h.lock)
    }
    if !web_send(w,"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nX-Accel-Buffering: no\r\nConnection: close\r\n\r\n: connected\n\n") {return}
    tick:=time.tick_now()
    cookie:=q.cookie
    if cookie!="" {cookie=strings.clone(cookie)}
    defer if cookie!="" {delete(cookie)}
    for !sync.atomic_load(&q.sv.stopping) {
        time.sleep(100*time.Millisecond)
        probe:[1]u8
        if _,e:=net.recv_tcp(w.socket,probe[:]);e!=.Would_Block {return}
        sync.mutex_lock(&h.lock)
        pending:=w.pending
        w.pending={}
        sync.mutex_unlock(&h.lock)
        if pending=={} && time.tick_since(tick)<15*time.Second {continue}
        free_all(context.temp_allocator)
        q.cookie=cookie
        if cookie!="" && !web_authenticate(q,cookie) {return}
        r,e:=authority.repo_read(q.sv.backing,id)
        if e!=.None || authority.repo_role(q.sv.backing,&r,q.user.id)<.Reader {return}
        if pending=={} && !web_send(w,": keepalive\n\n") {return}
        for kind in pending {
            data:=http_json(struct {kind,repo_id:string}{fmt.tprintf("%v",kind),id_text(id)})
            if !web_send(w,fmt.tprintf("event: update\ndata: %s\n\n",data.body)) {return}
        }
        tick=time.tick_now()
    }
}
