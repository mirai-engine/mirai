package kai_cache

import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/hub"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// A client of a cache whose server goes away and comes back: while it is
// away a request fails at once and the server is dialed again only after a
// wait that doubles, what is given waits in the queue and never holds up
// whoever gave it, and once it is back the client takes and gives again,
// with the outputs that came whole taken although others did not.
@(test)
cache_client_recovers_after_outage :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-cache-outage")
    root:=strings.concatenate({folder,"/server"},context.temp_allocator)
    sv:hub.Server
    if why,ok:=hub.server_start(&sv,{root=root,host="127.0.0.1",port=-1,open=true,cache_quota=hub.CACHE_QUOTA});!testing.expectf(t,ok,"the server starts: %s",why) {return}
    running:=true
    defer if running {hub.server_stop(&sv)}
    port:=sv.port
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",port))
    s,se:=store.open(strings.concatenate({folder,"/machine"},context.temp_allocator))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&s)
    machine:remote.Machine
    if !testing.expect_value(t,remote.machine_open(&machine,&s),kai.Error.None) {return}
    defer remote.machine_close(&machine)
    admin:remote.Session
    if !testing.expect_value(t,remote.session_open(&admin,server,kai.identity_make()),kai.Error.None) {return}
    team:=kai.random_id(kai.Team_Id)
    testing.expect_value(t,remote.team_create(&admin,team,"studio","ana","desk",{}),kai.Error.None)
    secret,te:=remote.token_make(&admin,team,{.Cache_Read,.Cache_Write},"ci",3600)
    remote.session_close(&admin)
    if !testing.expect_value(t,te,kai.Error.None) {return}
    giver:mem.Arena
    mem.arena_init(&giver,make([]u8,1<<20))
    defer delete(giver.data)
    c:Client
    if !testing.expect(t,client_open_token(&c,&machine,remote.invite_text(server,team,secret,remote.TOKEN_MARK)),"the token reads") {return}
    defer client_close(&c)

    output :: proc(s:^store.Store,seed:u8) -> store.Hash {
        bytes:=make([]u8,96<<10,context.temp_allocator)
        crypto.rand_bytes(bytes)
        bytes[0]=seed
        o,_:=store.put(s,bytes)
        store.commit(s)
        return o
    }
    keys:=[2]store.Hash{store.address_of_bytes({1}),store.address_of_bytes({2})}
    first:=output(&s,1)
    // The queue's thread keeps its temporary memory apart from the giver's.
    {
        context.temp_allocator=mem.arena_allocator(&giver)
        _=make([]u8,100,context.temp_allocator)
        testing.expect(t,give(&c,&s,keys[0],first),"the output is queued")
    }
    drain(&c)
    testing.expect_value(t,sync.atomic_load(&c.given),1)
    testing.expect_value(t,giver.offset,100)
    outputs:[2]store.Hash
    testing.expect(t,fetch(&c,&s,keys[:],outputs[:]) && outputs[0]==first && outputs[1]=={},"a hit and a miss in one ask")

    // The server goes away.
    hub.server_stop(&sv)
    running=false
    began:=time.tick_now()
    testing.expect(t,!fetch(&c,&s,keys[:],outputs[:]),"with the server away nothing is known of the keys")
    dials:=c.ask.dials
    for _ in 0..<20 {fetch(&c,&s,keys[:],outputs[:])}
    testing.expectf(t,c.ask.dials==dials,"within its wait the server is not dialed again: %d dials, then %d",dials,c.ask.dials)
    second:=output(&s,2)
    queued:=time.tick_now()
    testing.expect(t,give(&c,&s,keys[1],second),"what is given while the server is away is queued")
    testing.expectf(t,time.tick_since(queued)<100*time.Millisecond,"a give never waits on the server: %v",time.tick_since(queued))
    drain(&c)
    testing.expectf(t,time.tick_since(began)<5*time.Second,"nothing hangs on a server that is away: %v",time.tick_since(began))
    testing.expect_value(t,sync.atomic_load(&c.dropped),1)

    // It comes back on the same port: once the wait passes, the client takes and gives again.
    if why,ok:=hub.server_start(&sv,{root=root,host="127.0.0.1",port=port,open=true,cache_quota=hub.CACHE_QUOTA});!testing.expectf(t,ok,"the server starts again: %s",why) {return}
    running=true
    back:=time.tick_now()
    for !fetch(&c,&s,keys[:],outputs[:]) {
        if !testing.expect(t,time.tick_since(back)<10*time.Second,"the client asks again once its wait passed") {return}
        time.sleep(100*time.Millisecond)
    }
    testing.expect(t,outputs[0]==first && outputs[1]=={},"what the server kept is taken again")
    testing.expect(t,give(&c,&s,keys[1],second),"the output is queued")
    drain(&c)
    testing.expect_value(t,sync.atomic_load(&c.given),2)
    testing.expect(t,fetch(&c,&s,keys[:],outputs[:]) && outputs[0]==first && outputs[1]==second,"both keys are hits")
}

@(test)
hosted_dial_outlasts_peer_budget :: proc(t:^testing.T) {
    Slow_Hub :: struct {link:kai.Link,identity:kai.Identity}
    h:=Slow_Hub{identity=kai.identity_make()}
    if !testing.expect(t,kai.link_bind(&h.link,net.IP4_Loopback,0)) {return}
    defer kai.link_stop(&h.link)
    server:=kai.server_text(fmt.tprintf("127.0.0.1:%d",kai.link_port(&h.link)),h.identity.key)
    machine:=remote.Machine{identity=kai.identity_make(),allocator=context.allocator}
    c:Client
    token:=remote.invite_text(server,{0=1},{0=2},remote.TOKEN_MARK)
    if !testing.expect(t,client_open_token(&c,&machine,token,{toolchain={0=1},metered=true})) {
        return
    }
    defer client_close(&c)
    worker:=thread.create_and_start_with_poly_data(&h,proc(h:^Slow_Hub) {
        defer kai.thread_end()
        // What comes meanwhile waits in the socket.
        time.sleep(remote.DDC_PEER_TIMEOUT+250*time.Millisecond)
        if !kai.link_serve(&h.link,h.identity,1) {return}
        conn:=kai.link_accept(&h.link)
        if conn==nil {return}
        defer kai.conn_free(conn)
        buffer:[256]u8
        kind,body,ok:=kai.conn_receive(conn,buffer[:],wait=2*time.Second)
        if ok && kind==.Token_Use && len(body)>=4 {kai.conn_send(conn,.Ok,body[:4],{1})}
    })
    if !testing.expect(t,worker!=nil) {return}
    testing.expect(t,reach(&c,&c.send))
    kai.link_accept_end(&h.link)
    thread.join(worker)
    thread.destroy(worker)
}

@(test)
direct_ddc_hits_before_hosted_and_rebuild :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-direct-ddc")
    sv:hub.Server
    why,ok:=hub.server_start(&sv,{root=fmt.tprintf("%s/server",folder),
                                 host="127.0.0.1",port=-1,open=true,cache_quota=hub.CACHE_QUOTA})
    if !testing.expectf(t,ok,"%s",why) {return}
    defer hub.server_stop(&sv)
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    stores:[3]store.Store
    machines:[3]remote.Machine
    defer {
        for &x in machines {remote.machine_close(&x)}
        for &s in stores {store.close(&s)}
    }
    for &x,i in machines {
        name:=fmt.tprintf("machine%d",i)
        stores[i],_=store.open(fmt.tprintf("%s/%s",folder,name))
        if !testing.expect_value(t,remote.machine_open(&x,&stores[i]),kai.Error.None) {return}
        testing.expect_value(t,remote.machine_profile_set(&x,name,"desk"),kai.Error.None)
    }
    team,oe:=remote.machine_team_create(&machines[0],server,"studio",sv.operator)
    if !testing.expect_value(t,oe,kai.Error.None) {return}
    for &x in machines[1:] {
        invite,_:=remote.machine_invite(&machines[0],team,.Writer,x.name)
        _,e:=remote.machine_join(&x,invite)
        if !testing.expect_value(t,e,kai.Error.None) {return}
    }
    tool:=store.Hash{0=1}
    producer,reader,cloud:Client
    client_open(&producer,&machines[0],team,{toolchain=tool})
    open:=true
    defer if open {client_close(&producer)}
    client_open(&reader,&machines[1],team,{toolchain=tool,metered=true})
    defer client_close(&reader)
    client_open(&cloud,&machines[2],team,{toolchain=tool,metered=true})
    defer client_close(&cloud)
    testing.expect(t,reader.watcher==nil && cloud.watcher==nil)
    start:=time.tick_now()
    for !sync.atomic_load(&producer.advertised) && time.tick_since(start)<3*time.Second {
        thread.yield()
    }
    if !testing.expect(t,sync.atomic_load(&producer.advertised),"producer advertises") {return}

    keys:=[5]store.Hash{{0=1},{0=2},{0=3},{0=4},{0=5}}
    bytes:=make([]u8,300<<10,context.temp_allocator)
    crypto.rand_bytes(bytes)
    bytes[0]=1
    first,_:=store.put(&stores[0],bytes)
    exe,_:=store.put(&stores[0],transmute([]u8)string("\x7fELFprogram"))
    declined,_:=store.put(&stores[0],{1,2,3})
    store.commit(&stores[0])
    // Failed hosted writes leave these objects only on the producer.
    away(&producer)
    for a,i in ([3]store.Hash{first,exe,declined}) {
        testing.expect(t,give(&producer,&stores[0],keys[i],a))
    }
    drain(&producer)
    testing.expect_value(t,sync.atomic_load(&producer.given),0)
    sv.options.cache_quota=hub.CACHE_QUOTA
    hosted_only,_:=store.put(&stores[2],{4,5,6})
    store.commit(&stores[2])
    testing.expect(t,give(&cloud,&stores[2],keys[3],hosted_only))
    drain(&cloud)
    testing.expect_value(t,sync.atomic_load(&cloud.given),1)
    accept :: proc(user:rawptr,i:int,s:^store.Store,a:store.Hash) -> bool {return i!=2}
    out:[5]store.Hash
    reader.options.toolchain={0=2}
    testing.expect(t,fetch(&reader,&stores[1],keys[:1],out[:1]))
    testing.expect_value(t,out[0],store.Hash{})
    reader.options.toolchain=tool
    testing.expect(t,fetch(&reader,&stores[1],keys[:],out[:],accept))
    testing.expect_value(t,out,([5]store.Hash{first,{},{},hosted_only,{}}))
    testing.expect(t,reader.ask.l.deadline=={} && cloud.send.l.deadline=={})
    testing.expect(t,sync.atomic_load(&producer.counts.sent)>0)
    testing.expect(t,kai.object_whole(&stores[1],first,kai.scratch_make()))
    local,_:=store.put(&stores[1],bytes)
    testing.expect_value(t,local,first)
    // An object on the producer, outside the requested output's closure.
    private,_:=store.put(&stores[0],{99,98,97})
    store.commit(&stores[0])
    sources:[kai.SOURCES_MAX]kai.Cache_Source
    n,err:=remote.cache_sources(&reader.ask.l,team,tool,false,&sources)
    if !testing.expect(t,n==1 && err==.None) {return}
    x:remote.Session
    deadline:=time.tick_add(time.tick_now(),remote.DDC_PEER_TIMEOUT)
    err=remote.cache_peer_open(&x,&reader.ask.l,sources[0],deadline,n)
    if !testing.expect_value(t,err,kai.Error.None) {return}
    defer remote.session_close(&x)
    testing.expect_value(t,remote.cache_get(&x,team,keys[:1],out[:1]),kai.Error.None)
    lacking:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect(t,remote.get(&x,&stores[1],team,kai.CACHE,{private},&lacking)!=.None)
    testing.expect(t,!store.chunk_here(&stores[1],private))
    client_close(&producer)
    open=false
    testing.expect(t,fetch(&reader,&stores[1],keys[:],out[:]))
    testing.expect_value(t,out,([5]store.Hash{{},{},{},hosted_only,{}}))
}

@(test)
peer_outputs_reject_native_and_shader_code :: proc(t:^testing.T) {
    for h in ([]string{"MZ","PE\x00\x00","\x7fELF","\xfe\xed\xfa\xce","\xcf\xfa\xed\xfe",
                        "\xca\xfe\xba\xbe","DXBC","MTLB","\x03\x02\x23\x07","\x00asm"}) {
        testing.expect(t,executable(transmute([]u8)h))
    }
}

// Slow answers in a row turn the server off for a while, then one ask tries it again.
@(test)
a_slow_server_is_asked_nothing_for_a_while :: proc(t:^testing.T) {
    Step :: struct {
        at:time.Duration, // of the ask
        slow:bool,        // its answer
        asked:bool,       // it is allowed
    }
    SHORT :: Options{slow_calls=1,slow_cooldown=time.Second}
    s :: time.Second
    cases:=[?]struct{name:string,options:Options,steps:[]Step}{
        {"fast",{},{{0,false,true},{1*s,false,true},{2*s,false,true}}},
        {"slow in a row",{},{{0,true,true},{1*s,true,true},{2*s,true,true},{3*s,false,false},{31*s,false,false}}},
        {"a fast one between",{},{{0,true,true},{1*s,true,true},{2*s,false,true},{3*s,true,true},{4*s,true,true},{5*s,false,true}}},
        {"tried again and fast",{},{{0,true,true},{0,true,true},{0,true,true},{29*s,false,false},{30*s,false,true},{31*s,true,true},{32*s,true,true},{33*s,false,true}}},
        {"tried again and slow",{},{{0,true,true},{0,true,true},{0,true,true},{30*s,true,true},{31*s,false,false},{59*s,false,false},{60*s,false,true},{61*s,false,true}}},
        {"options",SHORT,{{0,true,true},{s/2,false,false},{1*s,false,true}}},
    }
    start:=time.tick_now()
    for c in cases {
        v:Speed
        for x,i in c.steps {
            now:=time.tick_add(start,x.at)
            allowed:=speed_allows(v,now)
            testing.expectf(t,allowed==x.asked,"%s, %d: asked %v",c.name,i,allowed)
            if allowed {speed_note(&v,c.options,x.slow,now)}
        }
    }
}

@(test)
an_answer_is_slow_by_key_and_a_body_by_its_rate :: proc(t:^testing.T) {
    ms :: time.Millisecond
    cases:=[?]struct{name:string,options:Options,keys:int,answer:time.Duration,outputs:int,bytes:u64,body:time.Duration,slow:bool}{
        {"quick",{},1,20*ms,1,64<<10,30*ms,false},
        {"at the limit",{},1,60*ms,0,0,0,false},
        {"over it",{},1,61*ms,0,0,0,true},
        {"many keys wait once",{},100,200*ms,0,0,0,false},
        {"many keys, too long",{},10,700*ms,0,0,0,true},
        {"a small body of some trips",{},1,30*ms,1,4<<10,200*ms,false},
        {"a body that trickles",{},1,30*ms,1,100<<10,2000*ms,true},
        {"a large body at a good rate",{},1,30*ms,1,64<<20,4000*ms,false},
        {"another limit",{slow_after=200*ms},1,150*ms,0,0,0,false},
        {"another limit, over it",{slow_after=5*ms},1,6*ms,0,0,0,true},
        {"never",{slow_after=-1},1,10*time.Second,1,1,10*time.Second,false},
    }
    for c in cases {
        slow:=speed_slow(c.options,c.keys,c.answer,c.outputs,c.bytes,c.body)
        testing.expectf(t,slow==c.slow,"%s: slow is %v",c.name,slow)
    }
}

// A client whose server is too slow says it knows nothing, so the caller builds,
// and leaves what is in the store readable; and it writes no shader it may not.
@(test)
a_client_leaves_a_slow_server_and_comes_back :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-cache-slow")
    sv:hub.Server
    if why,ok:=hub.server_start(&sv,{root=fmt.tprintf("%s/server",folder),host="127.0.0.1",port=-1,open=true,cache_quota=hub.CACHE_QUOTA});!testing.expectf(t,ok,"%s",why) {return}
    defer hub.server_stop(&sv)
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    s,se:=store.open(fmt.tprintf("%s/machine",folder))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&s)
    machine:remote.Machine
    if !testing.expect_value(t,remote.machine_open(&machine,&s),kai.Error.None) {return}
    defer remote.machine_close(&machine)
    admin:remote.Session
    if !testing.expect_value(t,remote.session_open(&admin,server,kai.identity_make()),kai.Error.None) {return}
    team:=kai.random_id(kai.Team_Id)
    testing.expect_value(t,remote.team_create(&admin,team,"studio","ana","desk",{}),kai.Error.None)
    secret,te:=remote.token_make(&admin,team,{.Cache_Read,.Cache_Write},"ci",3600)
    remote.session_close(&admin)
    if !testing.expect_value(t,te,kai.Error.None) {return}
    c:Client
    COOLDOWN :: 300*time.Millisecond
    if !testing.expect(t,client_open_token(&c,&machine,remote.invite_text(server,team,secret,remote.TOKEN_MARK),{slow_after=1,slow_calls=2,slow_cooldown=COOLDOWN})) {return}
    defer client_close(&c)
    output,_:=store.put(&s,{1,2,3})
    testing.expect_value(t,store.ref_set(&s,"cache-x","local",output),store.Error.None)
    key:=store.address_of_bytes({1})
    testing.expect(t,!give(&c,&s,key,output,trusted=true) && c.count==0,"code is refused of who may not write it")
    testing.expect(t,give(&c,&s,key,output))
    drain(&c)
    testing.expect_value(t,sync.atomic_load(&c.given),1)
    outputs:[1]store.Hash
    for _ in 0..<2 {testing.expect(t,fetch(&c,&s,{key},outputs[:]) && outputs[0]==output,"a slow answer is still one")}
    off:=time.tick_now()
    testing.expect(t,c.speed.off && !fetch(&c,&s,{key},outputs[:]) && outputs[0]=={},"then nothing is asked")
    testing.expect_value(t,sync.atomic_load(&c.skipped),1)
    local,le:=store.cache_get(&s,"cache-x","local")
    testing.expect(t,le==.None && local==output,"what is here is read as ever")
    c.options.slow_after=-1
    for !fetch(&c,&s,{key},outputs[:]) {
        if !testing.expect(t,time.tick_since(off)<5*time.Second,"it is asked again after its wait") {return}
        time.sleep(20*time.Millisecond)
    }
    testing.expect(t,outputs[0]==output && !c.speed.off && time.tick_since(off)>COOLDOWN/2)
}
