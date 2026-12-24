package hub

import "core:fmt"
import "core:math/rand"
import "core:net"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// Sessions over UDP (kai.Udp) against a server that runs, through a path that
// does to their datagrams what networks do. What runs over them is that of
// every other test here, which takes them too: MIRAI_KAI_TRANSPORT=eco.

PATH_HELD :: 8192 // datagrams in flight

// The path of one machine to the server: a port the machine sends to and one
// the server is reached from, with a thread that carries what comes to either.
@(private="file")
Path :: struct {
    front,back:net.UDP_Socket,
    port:int,           // of front
    server,machine:net.Endpoint,
    thread:^thread.Thread,
    // Atomics, that a test sets while it runs.
    stop,cut,moves:bool, // moves: back takes another port, as a router that forgets does
    loss,twice:int,      // of a thousand
    jitter:int,          // each waits this long at most, in microseconds, and comes after later ones
    delay:int,           // and this long at least
    carried,moved,lost:int,
}

@(private="file")
Held :: struct {due:time.Tick,size:i32,out:bool,bytes:[1300]u8}

@(private="file")
path_socket :: proc() -> (socket:net.UDP_Socket,port:int,ok:bool) {
    e:net.Network_Error
    if socket,e=net.make_bound_udp_socket(net.IP4_Loopback,0);e!=nil {return}
    bound,be:=net.bound_endpoint(socket)
    net.set_option(socket,.Receive_Buffer_Size,4<<20)
    return socket,bound.port,be==nil && net.set_blocking(socket,false)==nil
}

@(private="file")
path_open :: proc(t:^testing.T,p:^Path,sv:^Server) -> bool {
    p.server={net.IP4_Loopback,sv.port}
    front,back:bool
    p.front,p.port,front=path_socket()
    p.back,_,back=path_socket()
    if !testing.expect(t,front && back,"the path binds its ports") {return false}
    p.thread=thread.create_and_start_with_poly_data(p,path_run)
    return p.thread!=nil
}

@(private="file")
path_close :: proc(p:^Path) {
    sync.atomic_store(&p.stop,true)
    if p.thread!=nil {thread.destroy(p.thread)}
    net.close(p.front)
    net.close(p.back)
}

@(private="file")
path_run :: proc(p:^Path) {
    defer kai.thread_end()
    held:=make([]Held,PATH_HELD)
    defer delete(held)
    free_at:=make([dynamic]int,0,PATH_HELD)
    defer delete(free_at)
    waits:=make([dynamic]int,0,PATH_HELD)
    defer delete(waits)
    for k in 0..<PATH_HELD {append(&free_at,k)}
    buffer:[1300]u8
    for !sync.atomic_load(&p.stop) {
        idle:=true
        if sync.atomic_exchange(&p.moves,false) {
            if socket,_,ok:=path_socket();ok {
                net.close(p.back)
                p.back=socket
                sync.atomic_add(&p.moved,1)
            }
        }
        for out in ([2]bool{true,false}) {
            for _ in 0..<64 {
                n,from,e:=net.recv_udp(out?p.front:p.back,buffer[:])
                if e!=nil || n<=0 {break}
                idle=false
                if out {p.machine=from}
                copies:=1
                if rand.int_max(1000)<sync.atomic_load(&p.twice) {copies=2}
                if sync.atomic_load(&p.cut) || rand.int_max(1000)<sync.atomic_load(&p.loss) {
                    sync.atomic_add(&p.lost,1)
                    copies=0
                }
                for _ in 0..<copies {
                    if len(free_at)==0 {break}
                    k:=pop(&free_at)
                    wait:=sync.atomic_load(&p.delay)
                    if jitter:=sync.atomic_load(&p.jitter);jitter>0 {wait+=rand.int_max(jitter)}
                    held[k].due,held[k].size,held[k].out=time.tick_add(time.tick_now(),time.Duration(wait)*time.Microsecond),i32(n),out
                    copy(held[k].bytes[:],buffer[:n])
                    append(&waits,k)
                }
            }
        }
        now:=time.tick_now()
        for at:=0;at<len(waits); {
            h:=&held[waits[at]]
            if time.tick_diff(h.due,now)<0 {at+=1;continue}
            if h.out {net.send_udp(p.back,h.bytes[:h.size],p.server)} else {net.send_udp(p.front,h.bytes[:h.size],p.machine)}
            sync.atomic_add(&p.carried,1)
            append(&free_at,waits[at])
            ordered_remove(&waits,at)
            idle=false
        }
        if idle {time.sleep(100*time.Microsecond)}
    }
}

// The name of the server through the path.
@(private="file")
path_name :: proc(p:^Path,sv:^Server) -> string {
    return strings.concatenate({"eco://",server_name(sv,fmt.tprintf("127.0.0.1:%d",p.port))},context.temp_allocator)
}

// How many links and connections the server carries over UDP.
@(private="file")
carried :: proc(sv:^Server) -> (links,connections:int) {
    sync.mutex_lock(&sv.udp.lock)
    defer sync.mutex_unlock(&sv.udp.lock)
    for _,l in sv.udp.links {
        links+=1
        connections+=l.connections
    }
    return
}

// A repository and an output of the cache go from one machine to another over
// either transport: a push large enough for several connections, which over
// UDP are streams of one link, and whatever carries one machine carries
// nothing of the other.
@(test)
a_repository_and_its_cache_go_over_either_transport :: proc(t:^testing.T) {
    schemes:=[]string{"tcp://","eco://","auto://"}
    for scheme,round in schemes {
        folder:=base.test_folder(t,fmt.tprintf("kai-udp-sync-%d",round))
        sv:Server
        if !rig_start(t,&sv,folder) {return}
        name:=strings.concatenate({scheme,rig_name(&sv)},context.temp_allocator)
        // The other machine always goes over TCP: both see one server.
        a,b:Machine
        if machine_open(t,&a,name,folder,"a") && machine_open(t,&b,strings.concatenate({"tcp://",rig_name(&sv)},context.temp_allocator),folder,"b") {
            testing.expectf(t,(a.l.c.stream!=nil)==(scheme!="tcp://") && b.l.c.stream==nil,"%s says what carries it",scheme)
            sync_both(t,&sv,&a,&b,scheme)
        }
        machine_close(&a)
        machine_close(&b)
        began:=time.tick_now()
        server_stop(&sv)
        testing.expectf(t,time.tick_since(began)<3*time.Second,"%s: the server stops at once: %v",scheme,time.tick_since(began))
        verify_clean(t,folder)
    }
}

@(private="file")
sync_both :: proc(t:^testing.T,sv:^Server,a,b:^Machine,said:string) {
    team,repo,ok:=rig_team(t,a)
    if !ok {return}
    testing.expect_value(t,remote.member_set(&a.l,team,{key=b.identity.key,role=.Writer,name="Ben",device="b"}),kai.Error.None)
    files:=make([][2]string,601,context.temp_allocator)
    for &f,i in files[:600] {f={fmt.tprintf("d/%03d.txt",i),fmt.tprintf("file %d of %s",i,said)}}
    files[600]={"big.bin",rig_noise(12<<20)}
    revision:=rig_commit(t,&a.s,&a.identity,files)
    Watch :: struct {sv:^Server,links,connections:int,stop:bool}
    w:=Watch{sv=sv}
    watcher:=thread.create_and_start_with_poly_data(&w,proc(w:^Watch) {
        defer kai.thread_end()
        for !sync.atomic_load(&w.stop) {
            links,connections:=carried(w.sv)
            w.links,w.connections=max(w.links,links),max(w.connections,connections)
            time.sleep(200*time.Microsecond)
        }
    })
    moved,me:=remote.publish(&a.l,&a.s,team,repo,"main",{},revision,nil)
    sync.atomic_store(&w.stop,true)
    thread.destroy(watcher)
    testing.expectf(t,me==.None && moved.held==revision,"%s: it is published: %v %v",said,me,moved)
    if a.l.c.stream!=nil {
        testing.expectf(t,w.links==1 && w.connections>1,"%s: %d connections share %d link",said,w.connections,w.links)
    }
    testing.expect_value(t,remote.pull_graph(&b.l,&b.s,team,repo,revision,nil),kai.Error.None)
    testing.expect_value(t,remote.fetch_files(&b.l,&b.s,team,repo,revision),kai.Error.None)
    lacking,le:=remote.files_lacking(&b.s,revision)
    testing.expectf(t,le==.None && len(lacking)==0,"%s: another machine reads all of it: %v, %d lacking",said,le,len(lacking))

    // The cache, from the machine of TCP to the one under test.
    key:=store.address_of_bytes(transmute([]u8)string("an input"))
    output,pe:=store.put(&b.s,transmute([]u8)rig_noise(1<<20))
    testing.expect(t,pe==.None && store.commit(&b.s)==.None)
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,kai.object_chunks(&b.s,output,kai.scratch_make(),nil,&chunks),kai.Error.None)
    testing.expect_value(t,remote.put(&b.l,&b.s,team,kai.CACHE,chunks[:]),kai.Error.None)
    _,ce:=remote.cache_put(&b.l,team,key,output)
    testing.expect_value(t,ce,kai.Error.None)
    got:[2]store.Hash
    testing.expect_value(t,remote.cache_get(&a.l,team,{key,output},got[:]),kai.Error.None)
    testing.expectf(t,got[0]==output && got[1]=={},"%s: a hit and a miss",said)
    testing.expect_value(t,remote.fetch_objects(&a.l,&a.s,team,kai.CACHE,got[:1]),kai.Error.None)
    for c in chunks {
        if !testing.expectf(t,store.chunk_has(&a.s,c),"%s: the output came whole",said) {break}
    }
}

// What a network does to a push under way does not end its session, nor that
// of a watcher: datagrams lost, doubled and out of order, another port in the
// middle of it, and a path that carries nothing for a while.
@(test)
a_session_over_udp_outlives_what_its_path_does :: proc(t:^testing.T) {
    Case :: struct {name:string,loss,twice,jitter,delay:int,moves:int,cut:time.Duration}
    cases:=[]Case{
        {name="loss, doubles and disorder",loss=30,twice=30,jitter=4000,delay=1000},
        {name="another port",delay=2000,moves=3},
        {name="a path that is silent",delay=2000,cut=1500*time.Millisecond},
    }
    for c,round in cases {
        folder:=base.test_folder(t,fmt.tprintf("kai-udp-path-%d",round))
        sv:Server
        if !rig_start(t,&sv,folder) {return}
        defer server_stop(&sv)
        p:=new(Path)
        defer free(p)
        if !path_open(t,p,&sv) {return}
        defer path_close(p)
        p.loss,p.twice,p.jitter,p.delay=c.loss,c.twice,c.jitter,c.delay
        a,b:Machine
        defer {machine_close(&a);machine_close(&b)}
        if !machine_open(t,&a,path_name(p,&sv),folder,"a") || !machine_open(t,&b,strings.concatenate({"tcp://",rig_name(&sv)},context.temp_allocator),folder,"b") {return}
        team,repo,ok:=rig_team(t,&a)
        if !ok {return}
        testing.expect_value(t,remote.member_set(&a.l,team,{key=b.identity.key,role=.Writer,name="Ben",device="b"}),kai.Error.None)
        // A connection beside it watches, and the push is told of on it.
        watcher:remote.Session
        if !testing.expect_value(t,remote.session_beside(&watcher,&a.l),kai.Error.None) {return}
        defer remote.session_close(&watcher)
        testing.expect_value(t,remote.watch(&watcher,team),kai.Error.None)
        revision:=rig_commit(t,&a.s,&a.identity,{{"big.bin",rig_noise(12<<20)}})
        Push :: struct {a:^Machine,team:kai.Team_Id,repo:kai.Repo_Id,next:kai.Revision,moved:remote.Moved,error:kai.Error,progress:remote.Progress,done:bool}
        x:=Push{a=&a,team=team,repo=repo,next=revision}
        a.l.progress=&x.progress
        began:=time.tick_now()
        run:=thread.create_and_start_with_poly_data(&x,proc(x:^Push) {
            defer kai.thread_end()
            x.moved,x.error=remote.publish(&x.a.l,&x.a.s,x.team,x.repo,"main",{},x.next,nil)
            sync.atomic_store(&x.done,true)
        })
        for k in 0..<c.moves {
            for sync.atomic_load(&x.progress.bytes)<i64(k+1)*2<<20 && !sync.atomic_load(&x.done) {time.sleep(200*time.Microsecond)}
            sync.atomic_store(&p.moves,true)
            for sync.atomic_load(&p.moved)<=k {time.sleep(100*time.Microsecond)}
            testing.expectf(t,!sync.atomic_load(&x.done),"%s: the push was under way",c.name)
        }
        if c.cut>0 {
            for sync.atomic_load(&x.progress.bytes)<2<<20 && !sync.atomic_load(&x.done) {time.sleep(200*time.Microsecond)}
            sync.atomic_store(&p.cut,true)
            time.sleep(c.cut)
            testing.expectf(t,!sync.atomic_load(&x.done),"%s: the push was under way",c.name)
            sync.atomic_store(&p.cut,false)
        }
        thread.destroy(run)
        a.l.progress=nil
        testing.expectf(t,x.error==.None && x.moved.held==revision,"%s: the push goes on: %v",c.name,x.error)
        testing.expectf(t,time.tick_since(began)<20*time.Second,"%s: and does not take forever: %v",c.name,time.tick_since(began))
        if c.loss>0 {testing.expectf(t,p.lost>50,"%s: %d lost",c.name,p.lost)}
        testing.expectf(t,p.moved==c.moves,"%s: %d of %d moves",c.name,p.moved,c.moves)
        told:=false
        for _ in 0..<20 {
            event,e:=remote.event_wait(&watcher,2*time.Second)
            if !testing.expectf(t,e==.None && !event.lost,"%s: the watcher stays: %v",c.name,e) {break}
            if event.kind==.Refs {told=true;break}
        }
        testing.expectf(t,told,"%s: the watcher is told of the push",c.name)
        links,_:=carried(&sv)
        testing.expectf(t,links==1,"%s: all of it on the link it began with: %d",c.name,links)
        testing.expect_value(t,remote.pull_graph(&b.l,&b.s,team,repo,revision,nil),kai.Error.None)
        testing.expect_value(t,remote.fetch_files(&b.l,&b.s,team,repo,revision),kai.Error.None)
        lacking,le:=remote.files_lacking(&b.s,revision)
        testing.expectf(t,le==.None && len(lacking)==0,"%s: and it is whole",c.name)
    }
}

// A watcher whose server went away and came back at its port goes on watching
// within its grace, over the transport it began with.
@(test)
a_watch_over_udp_comes_back_with_its_server :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-udp-again")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    running:=true
    defer if running {server_stop(&sv)}
    a:Machine
    defer machine_close(&a)
    if !machine_open(t,&a,strings.concatenate({"eco://",rig_name(&sv)},context.temp_allocator),folder,"a") {return}
    team,_,_:=rig_team(t,&a)
    testing.expect_value(t,remote.watch(&a.l,team),kai.Error.None)
    port:=sv.port
    server_stop(&sv)
    running=false
    why,ok:=server_start(&sv,{root=rig_root(folder),host="127.0.0.1",port=port,open=true})
    if !testing.expectf(t,ok,"it starts again: %s",why) {return}
    running=true
    began:=time.tick_now()
    for {
        event,e:=remote.event_wait(&a.l,time.Second,8*time.Second)
        if !testing.expect_value(t,e,kai.Error.None) {return}
        if event.lost {break}
        if !testing.expect(t,time.tick_since(began)<10*time.Second,"it is told that it missed what came between") {return}
    }
    testing.expect(t,a.l.c.stream!=nil,"over UDP again")
    _,_,e:=remote.team_read(&a.l,team)
    testing.expect_value(t,e,kai.Error.None)
}

// What a live session says at 60 Hz arrives soon beside a push that fills the
// link, through a path that loses some of all and then a good part of it: what
// the push has to send again holds up nothing but the push.
@(test)
datagrams_do_not_wait_for_what_is_long :: proc(t:^testing.T) {
    x:=new(Live_Team)
    defer free(x)
    ok:=live_team(t,x,"kai-udp-live",true)
    defer live_team_close(x)
    if !ok {return}
    folder:=base.test_folder(t,"kai-udp-live-guest")
    p:=new(Path)
    defer free(p)
    if !path_open(t,p,&x.sv) {return}
    defer path_close(p)
    // The guest is behind the path; the host watches over UDP too.
    guest,host:Machine
    defer {machine_close(&guest);machine_close(&host)}
    if !machine_open(t,&guest,path_name(p,&x.sv),folder,"guest") || !machine_open(t,&host,strings.concatenate({"eco://",rig_name(&x.sv)},context.temp_allocator),folder,"host") {return}
    for m,k in ([]^Machine{&guest,&host}) {
        testing.expect_value(t,remote.member_set(&x.ana.l,x.team,{key=m.identity.key,role=.Writer,name=k==0?"guest":"host",device="pc"}),kai.Error.None)
        testing.expect_value(t,remote.watch(&m.l,x.team),kai.Error.None)
    }
    hh,gh:=[32]u8{1=3},[32]u8{1=5}
    testing.expect_value(t,remote.live_open(&host.l,x.team,x.repo,{2=9},hh,nil),kai.Error.None)
    _,je:=remote.live_join(&guest.l,x.team,x.repo,host.identity.key,gh,nil)
    testing.expect_value(t,je,kai.Error.None)
    if !testing.expect_value(t,relay_ask(&guest.l,x.team),kai.Error.None) {return}

    Push :: struct {l:^remote.Session,s:^store.Store,team:kai.Team_Id,repo:kai.Repo_Id,next:kai.Revision,error:kai.Error,progress:remote.Progress,done:bool}
    p.loss,p.delay,p.jitter=20,5000,2000
    revision:=rig_commit(t,&guest.s,&guest.identity,{{"big.bin",rig_noise(24<<20)}})
    long:remote.Session
    push:=Push{l=&long,s=&guest.s,team=x.team,repo=x.repo,next=revision}
    if !testing.expect_value(t,remote.session_beside(&long,&guest.l),kai.Error.None) {return}
    defer remote.session_close(&long)
    long.progress=&push.progress
    run:=thread.create_and_start_with_poly_data(&push,proc(x:^Push) {
        defer kai.thread_end()
        x.error=remote.push_head(x.l,x.s,x.team,x.repo,x.next,nil)
        sync.atomic_store(&x.done,true)
    })
    // The host: when each number arrived.
    COUNT :: 180
    Take :: struct {l:^remote.Session,at:[COUNT]time.Tick,stop:bool,failed:bool}
    take:=new(Take)
    defer free(take)
    take.l=&host.l
    reader:=thread.create_and_start_with_poly_data(take,proc(x:^Take) {
        defer kai.thread_end()
        for !sync.atomic_load(&x.stop) {
            event,e:=remote.event_wait(x.l,50*time.Millisecond)
            if e!=.None {x.failed=true;return}
            if event.kind!=.Session_Data || len(event.packet)<2 {continue}
            if k:=int(event.packet[0])|int(event.packet[1])<<8;k<COUNT && x.at[k]=={} {x.at[k]=time.tick_now()}
        }
    })
    sent:[COUNT]time.Tick
    began:=time.tick_now()
    early:=false
    for k in 0..<COUNT {
        time.sleep(max(0,time.Duration(k)*time.Second/60-time.tick_since(began)))
        if k==COUNT/2 {sync.atomic_store(&p.loss,80)}
        early||=sync.atomic_load(&push.done)
        body:[64]u8
        body[0],body[1]=u8(k),u8(k>>8)
        o:=x.team
        sent[k]=time.tick_now()
        testing.expect(t,kai.conn_send_datagram(guest.l.c,.Session_Data,{0,0,0,0},o[:],hh[:],body[:]))
    }
    time.sleep(100*time.Millisecond)
    moved:=sync.atomic_load(&push.progress.bytes)
    // A path that does nothing more, and the push ends.
    sync.atomic_store(&p.loss,0)
    sync.atomic_store(&p.delay,0)
    sync.atomic_store(&p.jitter,0)
    sync.atomic_store(&take.stop,true)
    thread.destroy(reader)
    thread.destroy(run)
    long.progress=nil
    testing.expect(t,!take.failed && !early,"the push was under way all along, and the host stayed")
    testing.expectf(t,moved>1<<20 && push.error==.None,"it filled the link: %d bytes: %v",moved,push.error)
    parts:=[]struct {name:string,from,to:int} {{"with 2% lost",0,COUNT/2},{"with 8% lost",COUNT/2,COUNT}}
    for part in parts {
        took:=make([dynamic]f64,context.temp_allocator)
        for k in part.from..<part.to {
            if take.at[k]!={} {append(&took,time.duration_milliseconds(time.tick_diff(sent[k],take.at[k])))}
        }
        slice.sort(took[:])
        if !testing.expectf(t,len(took)*10>=(part.to-part.from)*7,"%s: %d of %d arrive",part.name,len(took),part.to-part.from) {continue}
        testing.expectf(t,took[len(took)*9/10]<100,"%s: nine of ten within %.1f ms, the last %.1f ms",part.name,took[len(took)*9/10],took[len(took)-1])
    }
}
