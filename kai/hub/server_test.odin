package hub

import "core:crypto"
import "core:fmt"
import "core:net"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// A machine of these tests: a store, a device key and a connection to the server.
@(private="file")
Device :: struct {
    s:store.Store,
    identity:kai.Identity,
    l:remote.Session,
}

@(private="file")
device_open :: proc(t:^testing.T,d:^Device,sv:^Server,folder,name:string,loc:=#caller_location) -> bool {
    e:store.Error
    d.s,e=store.open(strings.concatenate({folder,"/",name},context.temp_allocator))
    if !testing.expect_value(t,e,store.Error.None,loc) {return false}
    d.identity=kai.identity_make()
    return testing.expect_value(t,remote.session_open(&d.l,test_server(sv),d.identity),kai.Error.None,loc)
}

@(private="file")
device_close :: proc(d:^Device) {
    remote.session_close(&d.l)
    store.close(&d.s)
}

@(private="file")
test_server :: proc(sv:^Server) -> string {
    return server_name(sv,fmt.tprintf("127.0.0.1:%d",sv.port))
}

@(private="file")
test_start :: proc(t:^testing.T,sv:^Server,folder:string,options:=Server_Options{}) -> bool {
    o:=options
    o.root,o.host,o.port=strings.concatenate({folder,"/server"},context.temp_allocator),"127.0.0.1",-1
    why,ok:=server_start(sv,o)
    return testing.expectf(t,ok,"the server starts: %s",why)
}

// A change of files (path, text) on parents in s, signed by identity.
@(private="file")
change_of :: proc(t:^testing.T,s:^store.Store,identity:^kai.Identity,files:[][2]string,parents:[]kai.Revision={},loc:=#caller_location) -> kai.Revision {
    list:=make([dynamic]kai.File,context.temp_allocator)
    for f in files {
        address,e:=store.put(s,transmute([]u8)f[1])
        testing.expect_value(t,e,store.Error.None,loc)
        append(&list,kai.File{path=f[0],kind=.File,address=address,size=u64(len(f[1]))})
    }
    slice.sort_by(list[:],proc(a,b:kai.File) -> bool {return a.path<b.path})
    tree,te:=kai.tree_build(s,list[:])
    testing.expect_value(t,te,kai.Error.None,loc)
    c:=kai.Change{id=kai.random_id(kai.Change_Id),tree=tree,author=identity.key,created=1,written=1,description="work",parents=parents}
    revision,ce:=kai.change_put(s,&c,identity)
    testing.expect_value(t,ce,kai.Error.None,loc)
    testing.expect_value(t,store.commit(s),store.Error.None,loc)
    return revision
}

// A text of size bytes no chunk of which repeats.
@(private="file")
noise_text :: proc(size:int,seed:u8) -> string {
    bytes:=make([]u8,size,context.temp_allocator)
    crypto.rand_bytes(bytes)
    bytes[0]=seed
    return string(bytes)
}

// The connections the server holds of key once proved.
@(private="file")
connections_of :: proc(sv:^Server,key:kai.Key) -> (n:int) {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    for x in sv.slots {
        if x.open && x.c!=nil && x.c.peer==key {n+=1}
    }
    return
}

// Waits up to five seconds for the server to hold n connections of key.
@(private="file")
connections_wait :: proc(t:^testing.T,sv:^Server,key:kai.Key,n:int,loc:=#caller_location) -> bool {
    started:=time.tick_now()
    for connections_of(sv,key)!=n {
        if time.tick_since(started)>5*time.Second {return testing.expectf(t,false,"the server holds %d connections of the key, not %d",connections_of(sv,key),n,loc=loc)}
        time.sleep(5*time.Millisecond)
    }
    return true
}

// The chunks of every object revision reaches in s, in the order a push sends them.
@(private="file")
chunks_of :: proc(t:^testing.T,s:^store.Store,revision:kai.Revision,loc:=#caller_location) -> []store.Hash {
    span:=kai.span_make()
    kai.span_history(s,&span,{revision})
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    listed:=make(map[store.Hash]struct{},allocator=context.temp_allocator)
    scratch:=kai.scratch_make()
    for list in ([3][]store.Hash{span.files[:],span.folders[:],span.changes[:]}) {
        for a in list {testing.expect_value(t,kai.object_chunks(s,a,scratch,&listed,&chunks),kai.Error.None,loc)}
    }
    return chunks[:]
}

// An org exists only by who may make one, and what each device does in it is
// its role's: the operator's secret makes it, an invite admits one device
// once, a reader pushes nothing, and a device of no org learns nothing of it.
@(test)
an_org_on_a_server_is_made_and_joined_by_who_may :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-org")
    sv:Server
    if !test_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    admin,writer,reader,stranger:Device
    if !device_open(t,&admin,&sv,folder,"admin") || !device_open(t,&writer,&sv,folder,"writer") ||
       !device_open(t,&reader,&sv,folder,"reader") || !device_open(t,&stranger,&sv,folder,"stranger") {return}
    defer device_close(&admin)
    defer device_close(&writer)
    defer device_close(&reader)
    defer device_close(&stranger)
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&stranger.l,org,"studio","eve","laptop",{}),kai.Error.Unauthorized)
    testing.expect_value(t,remote.org_create(&admin.l,org,"studio","ana","desk",sv.operator),kai.Error.None)
    testing.expect_value(t,remote.org_create(&admin.l,org,"studio","ana","desk",sv.operator),kai.Error.Invalid_Argument)
    testing.expect_value(t,admin.l.refusal,kai.Refusal.Exists)
    testing.expect_value(t,remote.repo_set(&admin.l,org,{id=repo,name="game"}),kai.Error.None)
    _,_,se:=remote.org_read(&stranger.l,org)
    testing.expect_value(t,se,kai.Error.Missing)
    _,ie:=remote.invite_make(&writer.l,org,.Writer,"bo",3600)
    testing.expect_value(t,ie,kai.Error.Unauthorized)
    secret,me:=remote.invite_make(&admin.l,org,.Writer,"bo",3600)
    testing.expect_value(t,me,kai.Error.None)
    role,re:=remote.invite_redeem(&writer.l,org,secret,"bo","laptop")
    testing.expect_value(t,re,kai.Error.None)
    testing.expect_value(t,role,kai.Role.Writer)
    _,re=remote.invite_redeem(&stranger.l,org,secret,"eve","laptop")
    testing.expect_value(t,re,kai.Error.Missing)
    secret,_=remote.invite_make(&admin.l,org,.Reader,"cy",3600)
    _,re=remote.invite_redeem(&reader.l,org,secret,"cy","laptop")
    testing.expect_value(t,re,kai.Error.None)
    o,_,oe:=remote.org_read(&writer.l,org)
    testing.expect_value(t,oe,kai.Error.None)
    testing.expect_value(t,len(o.members),3)
    testing.expect_value(t,len(o.invites),0)
    // A reader's push is refused where it starts, and its head never moves.
    revision:=change_of(t,&reader.s,&reader.identity,{{"a.txt","one"}})
    testing.expect_value(t,remote.push_head(&reader.l,&reader.s,org,repo,revision,nil),kai.Error.Unauthorized)
    refs,_,fe:=remote.refs_read(&reader.l,org,repo)
    testing.expect_value(t,fe,kai.Error.None)
    testing.expect_value(t,len(refs.heads),0)
    _,_,fe=remote.refs_read(&stranger.l,org,repo)
    testing.expect_value(t,fe,kai.Error.Unauthorized)
    // A public repository reads for anyone; the org's members stay its own.
    testing.expect_value(t,remote.repo_set(&admin.l,org,{id=repo,name="game",public=true}),kai.Error.None)
    _,_,fe=remote.refs_read(&stranger.l,org,repo)
    testing.expect_value(t,fe,kai.Error.None)
    o,_,oe=remote.org_read(&stranger.l,org)
    testing.expect_value(t,oe,kai.Error.None)
    testing.expect_value(t,len(o.members),0)
    testing.expect_value(t,len(o.repos),1)
}

// What a machine publishes another takes: every change and folder at once,
// the files of what it checks out when it asks, and of two machines that move
// main from the same place one does and the other is told where it is.
@(test)
a_push_a_publish_and_a_pull_go_through_the_server :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-sync")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a,b:Device
    if !device_open(t,&a,&sv,folder,"a") || !device_open(t,&b,&sv,folder,"b") {return}
    defer device_close(&a)
    defer device_close(&b)
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
    secret,_:=remote.invite_make(&a.l,org,.Writer,"bo",3600)
    _,re:=remote.invite_redeem(&b.l,org,secret,"bo","laptop")
    testing.expect_value(t,re,kai.Error.None)

    big:=noise_text(3<<20,1)
    first:=change_of(t,&a.s,&a.identity,{{"big.bin",big},{"docs/readme.txt","hello"}})
    second:=change_of(t,&a.s,&a.identity,{{"big.bin",big},{"docs/readme.txt","hello again"},{"src/main.odin","package main"}},{first})
    // A bookmark never moves to what the server does not hold.
    m,me:=remote.bookmark_move(&a.l,org,repo,"main",{},second)
    testing.expect_value(t,me,kai.Error.None)
    testing.expect(t,m.lacking>0 && m.held=={},"a bookmark to a change not pushed does not move")
    progress:remote.Progress
    a.l.progress=&progress
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,second,nil),kai.Error.None)
    sent:=progress.chunks
    testing.expect(t,sent>0 && progress.bytes>3<<20,"the push counts what it sent")
    m,me=remote.bookmark_move(&a.l,org,repo,"main",{},second)
    testing.expect_value(t,me,kai.Error.None)
    testing.expect(t,m.lacking==0 && m.held==second,"main moves once its change is whole on the server")
    // What is there is not sent again.
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,second,{second}),kai.Error.None)
    testing.expect_value(t,progress.chunks,sent)

    refs,_,fe:=remote.refs_read(&b.l,org,repo)
    testing.expect_value(t,fe,kai.Error.None)
    if !testing.expect_value(t,len(refs.bookmarks),1) {return}
    main:=refs.bookmarks[0].target
    testing.expect_value(t,main,second)
    testing.expect_value(t,remote.pull_graph(&b.l,&b.s,org,repo,main,nil),kai.Error.None)
    // The history is whole without a file of it: both changes read, and the checkout lists what it lacks.
    for revision in ([]kai.Revision{first,second}) {
        _,ce:=kai.change_get(&b.s,revision,context.temp_allocator)
        testing.expect_value(t,ce,kai.Error.None)
    }
    lacking,le:=remote.files_lacking(&b.s,main)
    testing.expect_value(t,le,kai.Error.None)
    testing.expect_value(t,len(lacking),3)
    testing.expect_value(t,remote.fetch_files(&b.l,&b.s,org,main),kai.Error.None)
    lacking,_=remote.files_lacking(&b.s,main)
    testing.expect_value(t,len(lacking),0)
    // The file only the first change holds stays on the server until something reads it.
    missing:=make([dynamic]store.Hash,context.temp_allocator)
    kai.closure_walk(&b.s,{main},nil,&missing)
    testing.expect_value(t,len(missing),1)
    testing.expect_value(t,remote.fetch_files(&b.l,&b.s,org,first,{main}),kai.Error.None)
    clear(&missing)
    kai.closure_walk(&b.s,{main},nil,&missing)
    testing.expect_value(t,len(missing),0)

    // Both move main from second: the first to arrive does, the other is told where main is.
    mine:=change_of(t,&a.s,&a.identity,{{"a.txt","mine"}},{second})
    theirs:=change_of(t,&b.s,&b.identity,{{"b.txt","theirs"}},{second})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,mine,{second}),kai.Error.None)
    testing.expect_value(t,remote.push_head(&b.l,&b.s,org,repo,theirs,{second}),kai.Error.None)
    m,me=remote.bookmark_move(&a.l,org,repo,"main",second,mine)
    testing.expect(t,me==.None && m.held==mine,"the first publish moves main")
    m,me=remote.bookmark_move(&b.l,org,repo,"main",second,theirs)
    testing.expect(t,me==.None && m.lacking==0 && m.held==mine,"the second is told where main is")
    // It takes what won, merges and publishes from there.
    testing.expect_value(t,remote.pull_graph(&b.l,&b.s,org,repo,mine,{second,theirs}),kai.Error.None)
    merged:=change_of(t,&b.s,&b.identity,{{"a.txt","mine"},{"b.txt","theirs"}},{mine,theirs})
    testing.expect_value(t,remote.push_head(&b.l,&b.s,org,repo,merged,{mine,theirs}),kai.Error.None)
    m,me=remote.bookmark_move(&b.l,org,repo,"main",mine,merged)
    testing.expect(t,me==.None && m.held==merged,"the publish after the update moves main")
}

// A change nobody signed never becomes a head, and a head never names a
// history the server holds part of.
@(test)
a_server_keeps_no_head_it_cannot_stand_behind :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-whole")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a:Device
    if !device_open(t,&a,&sv,folder,"a") {return}
    defer device_close(&a)
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
    revision:=change_of(t,&a.s,&a.identity,{{"big.bin",noise_text(1<<20,2)},{"a.txt","one"}})
    // The change and its folders alone: the file's chunks stay behind.
    span:=kai.span_make()
    kai.span_history(&a.s,&span,{revision})
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    scratch:=kai.scratch_make()
    for list in ([2][]store.Hash{span.folders[:],span.changes[:]}) {
        for address in list {testing.expect_value(t,kai.object_chunks(&a.s,address,scratch,nil,&chunks),kai.Error.None)}
    }
    testing.expect_value(t,remote.put(&a.l,&a.s,org,.Repos,chunks[:]),kai.Error.None)
    m,me:=remote.head_set(&a.l,org,repo,revision)
    testing.expect_value(t,me,kai.Error.None)
    testing.expect_value(t,m.lacking,2)
    refs,_,_:=remote.refs_read(&a.l,org,repo)
    testing.expect_value(t,len(refs.heads),0)
    // The push that follows finds what is missing though the roots are there.
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,revision,nil),kai.Error.None)
    refs,_,_=remote.refs_read(&a.l,org,repo)
    testing.expect_value(t,len(refs.heads),1)
    // A change signed by another key than its author's.
    other:=kai.identity_make()
    forged:=kai.Change{id=kai.random_id(kai.Change_Id),tree=span.folders[0],author=other.key,created=1,written=1,parents={revision}}
    bytes,ee:=kai.change_encode(&forged,&other,context.temp_allocator)
    testing.expect_value(t,ee,kai.Error.None)
    bytes[len(bytes)-1]~=1
    address,pe:=kai.object_put(&a.s,.Change,bytes)
    testing.expect_value(t,pe,kai.Error.None)
    store.commit(&a.s)
    clear(&chunks)
    testing.expect_value(t,kai.object_chunks(&a.s,address,scratch,nil,&chunks),kai.Error.None)
    testing.expect_value(t,remote.put(&a.l,&a.s,org,.Repos,chunks[:]),kai.Error.None)
    _,me=remote.head_set(&a.l,org,repo,address)
    testing.expect_value(t,me,kai.Error.Unauthorized)
}

// A machine talks only to the server it names, and a connection that proves
// no key or asks nothing gives its place back.
@(test)
a_connection_is_the_servers_and_asks_or_ends :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-limits")
    sv:Server
    if !test_start(t,&sv,folder,{open=true,first_request=300*time.Millisecond}) {return}
    defer server_stop(&sv)
    identity:=kai.identity_make()
    other:=kai.identity_make()
    l:remote.Session
    wrong:=kai.server_text(fmt.tprintf("127.0.0.1:%d",sv.port),other.key)
    testing.expect_value(t,remote.session_open(&l,wrong,identity),kai.Error.Unauthorized)
    testing.expect_value(t,remote.session_open(&l,fmt.tprintf("127.0.0.1:%d",sv.port),identity),kai.Error.Invalid_Argument)
    // One address holds only so many connections that prove nothing.
    idle:[UNPROVED_PER_ADDRESS+2]net.TCP_Socket
    for &socket in idle {
        s,e:=net.dial_tcp_from_address_and_port(net.IP4_Loopback,sv.port)
        testing.expect(t,e==nil,"an idle socket connects")
        socket=s
    }
    defer for socket in idle {net.close(socket)}
    // The server takes them in its own time; once it holds the most, it holds no more.
    open,steady:=0,0
    for started:=time.tick_now();steady<5 && time.tick_since(started)<5*time.Second; {
        time.sleep(20*time.Millisecond)
        open=0
        sync.mutex_lock(&sv.lock)
        for x in sv.slots {open+=int(x.open)}
        sync.mutex_unlock(&sv.lock)
        steady=open==UNPROVED_PER_ADDRESS?steady+1:0
    }
    testing.expect_value(t,open,UNPROVED_PER_ADDRESS)
    // A proved connection that asks nothing ends at its deadline.
    for socket in idle {net.shutdown(socket,.Both)}
    quiet:remote.Session
    for _ in 0..<50 {
        if remote.session_open(&quiet,test_server(&sv),identity)==.None {break}
        time.sleep(20*time.Millisecond)
    }
    if !testing.expect(t,quiet.c!=nil,"a machine connects once the idle sockets left") {return}
    defer remote.session_close(&quiet)
    time.sleep(700*time.Millisecond)
    _,_,e:=remote.org_read(&quiet,kai.random_id(kai.Org_Id))
    testing.expect_value(t,e,kai.Error.Unreachable)
}

// After its handshake a connection is its key's: one key holds at most
// CONNECTIONS_PER_KEY of them, and one that watches nothing and asks nothing
// for the idle time ends, while a watcher stays.
@(test)
a_key_holds_few_connections_and_an_idle_one_ends :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-key")
    sv:Server
    if !test_start(t,&sv,folder,{open=true,idle=300*time.Millisecond}) {return}
    defer server_stop(&sv)
    identity:=kai.identity_make()
    sessions:[CONNECTIONS_PER_KEY]remote.Session
    defer for &l in sessions {remote.session_close(&l)}
    for &l in sessions {
        if !testing.expect_value(t,remote.session_open(&l,test_server(&sv),identity),kai.Error.None) {return}
    }
    if !connections_wait(t,&sv,identity.key,CONNECTIONS_PER_KEY) {return}
    over:remote.Session
    testing.expect_value(t,remote.session_open(&over,test_server(&sv),identity),kai.Error.None)
    _,_,e:=remote.org_read(&over,kai.random_id(kai.Org_Id))
    testing.expect_value(t,e,kai.Error.Unreachable)
    remote.session_close(&over)
    org:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&sessions[0],org,"studio","ana","desk",{}),kai.Error.None)
    for &l in sessions[1:] {
        _,_,e=remote.org_read(&l,org)
        testing.expect_value(t,e,kai.Error.None)
    }
    testing.expect_value(t,remote.watch(&sessions[1],org),kai.Error.None)
    // The idle ones end; the watcher stays and is answered.
    if !connections_wait(t,&sv,identity.key,1) {return}
    _,_,e=remote.org_read(&sessions[1],org)
    testing.expect_value(t,e,kai.Error.None)
    _,_,e=remote.org_read(&sessions[0],org)
    testing.expect_value(t,e,kai.Error.Unreachable)
}

// A frame that does not parse, a length that is not the body's, a chunk that
// is not its address and a Put_End of another org than its Puts end the
// connection, keep nothing of it and leave the server serving the rest.
@(test)
a_hostile_frame_ends_its_connection_alone :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-hostile")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a:Device
    if !device_open(t,&a,&sv,folder,"a") {return}
    defer device_close(&a)
    org:=kai.random_id(kai.Org_Id)
    other:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.org_create(&a.l,other,"lab","ana","desk",{}),kai.Error.None)
    bytes:=transmute([]u8)string("a chunk of the hostile frames")
    address:=store.address_of_bytes(bytes)
    lying:=store.address_of_bytes(transmute([]u8)string("other bytes"))
    // A request: its id, then its org and body.
    frame :: proc(org:kai.Org_Id,parts:..[]u8) -> []u8 {
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,u32le(1))
        kai.write_value(&w,org)
        for p in parts {kai.write_bytes(&w,p)}
        return w.data[:]
    }
    // A Put of one chunk: space, count, address, codec, size, frame size, frame.
    put :: proc(org:kai.Org_Id,address:store.Hash,bytes:[]u8,frame_size:int) -> []u8 {
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,u32le(1))
        kai.write_value(&w,org)
        kai.write_value(&w,u8(kai.Space.Repos))
        kai.write_value(&w,u16le(1))
        kai.write_value(&w,address)
        kai.write_value(&w,u8(store.CODEC_NONE))
        kai.write_value(&w,u32le(len(bytes)))
        kai.write_value(&w,u32le(frame_size))
        kai.write_bytes(&w,bytes)
        return w.data[:]
    }
    Frame :: struct {kind:kai.Msg,body:[]u8}
    cases:=[]struct {name:string,frames:[]Frame} {
        {"a truncated body",{{.Missing,{1,0,0,0,9,9}}}},
        {"a count past the addresses",{{.Get,frame(org,{u8(kai.Space.Repos),3,0},address[:])}}},
        {"a graph with no revision",{{.Graph,frame(org,make([]u8,size_of(kai.Repo_Id),context.temp_allocator))}}},
        {"a frame size past the body",{{.Put,put(org,address,bytes,len(bytes)+9)}}},
        {"a chunk that is not its address",{{.Put,put(org,lying,bytes,len(bytes))}}},
        {"the Puts of two orgs",{{.Put,put(org,address,bytes,len(bytes))},{.Put,put(other,address,bytes,len(bytes))}}},
        {"a Put_End of another org",{{.Put,put(org,address,bytes,len(bytes))},{.Put_End,frame(other)}}},
    }
    for c in cases {
        l:remote.Session
        if !testing.expect_value(t,remote.session_open(&l,test_server(&sv),a.identity),kai.Error.None) {return}
        for f in c.frames {testing.expectf(t,kai.conn_send(l.c,f.kind,f.body),"%s is sent",c.name)}
        _,_,e:=remote.org_read(&l,org)
        testing.expectf(t,e==.Unreachable,"%s ends the connection: %v",c.name,e)
        remote.session_close(&l)
    }
    s:=server_store(&sv,org,.Repos)
    testing.expect(t,!store.chunk_here(s,lying),"a chunk that is not its address is not kept")
    _,_,e:=remote.org_read(&a.l,org)
    testing.expect_value(t,e,kai.Error.None)
}

// A push cut anywhere starts again at what the server lacks and repeats no
// chunk, and its round trips do not grow with the depth of the tree.
@(test)
a_push_resumes_where_it_was_cut :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-resume")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a:Device
    if !device_open(t,&a,&sv,folder,"a") {return}
    defer device_close(&a)
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
    progress:remote.Progress
    a.l.progress=&progress
    for cut,k in ([]f64{0,0.3,0.7,1}) {
        revision:=change_of(t,&a.s,&a.identity,{{"big.bin",noise_text(2<<20,u8(k))},{"docs/a.txt",fmt.tprint(k)}})
        chunks:=chunks_of(t,&a.s,revision)
        sent:=int(f64(len(chunks))*cut)
        testing.expect_value(t,remote.put(&a.l,&a.s,org,.Repos,chunks[:sent]),kai.Error.None)
        before:=progress.chunks
        testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,revision,nil),kai.Error.None)
        testing.expectf(t,progress.chunks-before==i64(len(chunks)-sent),"a push cut at %v sends only what was not sent: %d of %d",cut,progress.chunks-before,len(chunks)-sent)
    }
    // The same files, one folder deep and twelve deep: the same requests.
    asked:[2]u32
    for depth,k in ([2]int{1,12}) {
        files:=make([dynamic][2]string,context.temp_allocator)
        for f in 0..<8 {
            path:=strings.repeat("d/",depth,context.temp_allocator)
            append(&files,[2]string{fmt.tprintf("%s%d-%d.txt",path,k,f),fmt.tprintf("%d %d",k,f)})
        }
        revision:=change_of(t,&a.s,&a.identity,files[:])
        before:=a.l.next
        testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,revision,nil),kai.Error.None)
        asked[k]=a.l.next-before
    }
    testing.expectf(t,asked[0]==asked[1],"a push of a deep tree asks as often as of a flat one: %v",asked)
}

// The cache keeps the first output of a key, only once it holds it, and only
// from who may write: a token gives a machine of no org what its scopes say.
@(test)
a_cache_keeps_the_first_output_of_a_key :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-cache")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a,b:Device
    if !device_open(t,&a,&sv,folder,"a") || !device_open(t,&b,&sv,folder,"b") {return}
    defer device_close(&a)
    defer device_close(&b)
    org:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    key:=store.address_of_bytes(transmute([]u8)string("key"))
    output,_:=store.put(&a.s,transmute([]u8)noise_text(600<<10,3))
    store.commit(&a.s)
    _,e:=remote.cache_put(&a.l,org,key,output)
    testing.expect_value(t,e,kai.Error.Missing)
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,kai.object_chunks(&a.s,output,kai.scratch_make(),nil,&chunks),kai.Error.None)
    testing.expect_value(t,remote.put(&a.l,&a.s,org,.Cache,chunks[:]),kai.Error.None)
    stands,pe:=remote.cache_put(&a.l,org,key,output)
    testing.expect(t,pe==.None && stands==output,"the first output of a key stands")
    second,_:=store.put(&a.s,transmute([]u8)noise_text(64<<10,4))
    store.commit(&a.s)
    clear(&chunks)
    kai.object_chunks(&a.s,second,kai.scratch_make(),nil,&chunks)
    testing.expect_value(t,remote.put(&a.l,&a.s,org,.Cache,chunks[:]),kai.Error.None)
    stands,pe=remote.cache_put(&a.l,org,key,second)
    testing.expect(t,pe==.None && stands==output,"a second output of the key does not replace it")
    // b is in no org: nothing without a token, a read with Cache_Read, no put without Cache_Write.
    outputs:[1]store.Hash
    testing.expect_value(t,remote.cache_get(&b.l,org,{key},outputs[:]),kai.Error.Unauthorized)
    secret,te:=remote.token_make(&a.l,org,{.Cache_Read},"build machine",3600)
    testing.expect_value(t,te,kai.Error.None)
    scopes,ue:=remote.token_use(&b.l,org,secret)
    testing.expect(t,ue==.None && scopes==authority.Scopes{.Cache_Read},"the token gives its scopes")
    testing.expect_value(t,remote.cache_get(&b.l,org,{key},outputs[:]),kai.Error.None)
    testing.expect_value(t,outputs[0],output)
    testing.expect_value(t,remote.fetch_objects(&b.l,&b.s,org,.Cache,{output}),kai.Error.None)
    testing.expect(t,kai.object_whole(&b.s,output,kai.scratch_make()),"the output came whole")
    _,pe=remote.cache_put(&b.l,org,store.address_of_bytes(transmute([]u8)string("other")),output)
    testing.expect_value(t,pe,kai.Error.Unauthorized)
    // A token dropped stops serving an open session within ROLE_SECONDS.
    testing.expect_value(t,remote.token_drop(&a.l,org,authority.secret_hash(secret)),kai.Error.None)
    started:=time.tick_now()
    for remote.cache_get(&b.l,org,{key},outputs[:])==.None {
        if !testing.expect(t,time.tick_since(started)<(ROLE_SECONDS+3)*time.Second,"a dropped token ends") {return}
        time.sleep(50*time.Millisecond)
    }
    testing.expect_value(t,b.l.refusal,kai.Refusal.Unauthorized)

    // Writers of one key at once: one output stands, and every writer is told it.
    Writer :: struct {l:remote.Session,output,stands:store.Hash,e:kai.Error,start:^sync.Barrier,key:store.Hash,org:kai.Org_Id}
    writers:[4]Writer
    start:sync.Barrier
    sync.barrier_init(&start,len(writers))
    raced:=store.address_of_bytes(transmute([]u8)string("raced"))
    for &w,i in writers {
        w.output,_=store.put(&a.s,transmute([]u8)noise_text(600<<10,u8(20+i)))
        store.commit(&a.s)
        clear(&chunks)
        kai.object_chunks(&a.s,w.output,kai.scratch_make(),nil,&chunks)
        testing.expect_value(t,remote.put(&a.l,&a.s,org,.Cache,chunks[:]),kai.Error.None)
        testing.expect_value(t,remote.session_open(&w.l,test_server(&sv),a.identity),kai.Error.None)
        w.start,w.key,w.org=&start,raced,org
    }
    threads:[len(writers)]^thread.Thread
    for &w,i in writers {
        threads[i]=thread.create_and_start_with_poly_data(&w,proc(w:^Writer) {
            defer kai.thread_end()
            sync.barrier_wait(w.start)
            w.stands,w.e=remote.cache_put(&w.l,w.org,w.key,w.output)
        })
    }
    for th in threads {
        thread.join(th)
        thread.destroy(th)
    }
    for &w in writers {
        testing.expect(t,w.e==.None && w.stands==writers[0].stands,"every writer of a key is told the one output that stands")
        remote.session_close(&w.l)
    }
}

// A lock is one member's until released, and who asks next learns who holds it.
@(test)
a_lock_on_a_server_says_who_holds_it :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-locks")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a,b:Device
    if !device_open(t,&a,&sv,folder,"a") || !device_open(t,&b,&sv,folder,"b") {return}
    defer device_close(&a)
    defer device_close(&b)
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
    secret,_:=remote.invite_make(&a.l,org,.Writer,"bo",3600)
    remote.invite_redeem(&b.l,org,secret,"bo","laptop")
    testing.expect_value(t,remote.lock_take(&b.l,org,repo,"art/hero.mesh",3600),kai.Error.None)
    testing.expect_value(t,remote.lock_take(&a.l,org,repo,"art/hero.mesh",3600),kai.Error.Locked)
    testing.expect_value(t,a.l.holder,b.identity.key)
    locks,le:=remote.locks_read(&a.l,org,repo)
    testing.expect(t,le==.None && len(locks.locks)==1,"the lock is listed")
    testing.expect_value(t,remote.lock_take(&a.l,org,repo,"art/hero.mesh",3600,true),kai.Error.None)
    released,re:=remote.lock_release(&a.l,org,repo,{"art/hero.mesh"})
    testing.expect(t,re==.None && released==1,"its holder releases it")
}

// A sweep keeps what a bookmark or a device's head of a listed repository
// reaches, and a push made within the grace of the store; a head that did not
// move for HEAD_DAYS ends, and what only it reached leaves the disk once its
// pack is sealed. A cache at its quota forgets the outputs asked for longest
// ago, and the server forgets when they were asked for.
@(test)
a_sweep_frees_what_no_ref_names :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-sweep")
    sv:Server
    if !test_start(t,&sv,folder,{open=true,cache_quota=7<<18}) {return}
    defer server_stop(&sv)
    a:Device
    if !device_open(t,&a,&sv,folder,"a") {return}
    defer device_close(&a)
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
    kept:=change_of(t,&a.s,&a.identity,{{"kept.bin",noise_text(1<<20,1)}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,kept,nil),kai.Error.None)
    m,me:=remote.bookmark_move(&a.l,org,repo,"main",{},kept)
    testing.expect(t,me==.None && m.held==kept,"main is published")
    loose:=change_of(t,&a.s,&a.identity,{{"loose.bin",noise_text(2<<20,2)}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,loose,{kept}),kai.Error.None)
    swept:=server_sweep(&sv)
    testing.expectf(t,swept.heads==0 && swept.bytes==0,"a fresh head and a fresh push stay: %v",swept)
    swept=server_sweep(&sv,time.time_add(time.now(),(HEAD_DAYS+1)*24*time.Hour))
    testing.expectf(t,swept.heads==1,"a head gone quiet ends: %v",swept)
    refs,_,_:=remote.refs_read(&a.l,org,repo)
    testing.expect(t,len(refs.heads)==0 && len(refs.bookmarks)==1,"main stays")
    lacking,le:=kai.history_lacking(server_store(&sv,org,.Repos),nil,kept)
    testing.expect(t,le==.None && lacking==0,"what main reaches is whole on the server")

    keys:[4]store.Hash
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    for &key,i in keys {
        key=store.address_of_bytes({u8(i)})
        output,_:=store.put(&a.s,transmute([]u8)noise_text(512<<10,u8(10+i)))
        store.commit(&a.s)
        clear(&chunks)
        kai.object_chunks(&a.s,output,kai.scratch_make(),nil,&chunks)
        testing.expect_value(t,remote.put(&a.l,&a.s,org,.Cache,chunks[:]),kai.Error.None)
        _,pe:=remote.cache_put(&a.l,org,key,output)
        testing.expect_value(t,pe,kai.Error.None)
        time.sleep(2*time.Millisecond)
    }
    outputs:[4]store.Hash
    testing.expect_value(t,remote.cache_get(&a.l,org,keys[:1],outputs[:1]),kai.Error.None)
    swept=server_sweep(&sv)
    testing.expect_value(t,swept.outputs,2)
    testing.expect_value(t,remote.cache_get(&a.l,org,keys[:],outputs[:]),kai.Error.None)
    testing.expectf(t,outputs[0]!={} && outputs[1]=={} && outputs[2]=={} && outputs[3]!={},"the outputs asked for longest ago are forgotten: %v",outputs)
    used:=server_org(&sv,org).cache_used
    testing.expect(t,len(used)==2 && keys[1] not_in used && keys[2] not_in used,"what was forgotten leaves the order of use")
}

// A sweep covers every org on the server's disk, also those no request
// opened since the server started.
@(test)
a_sweep_covers_every_org_on_disk :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-sweep-all")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    a:Device
    if !device_open(t,&a,&sv,folder,"a") {
        server_stop(&sv)
        return
    }
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
    loose:=change_of(t,&a.s,&a.identity,{{"loose.bin",noise_text(1<<20,2)}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,loose,nil),kai.Error.None)
    device_close(&a)
    server_stop(&sv)
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    swept:=server_sweep(&sv,time.time_add(time.now(),(HEAD_DAYS+1)*24*time.Hour))
    testing.expectf(t,swept.heads==1 && swept.bytes>0,"an org no request opened is swept: %v",swept)
}

// A machine of these tests that serves what it holds of a revision to the
// members its server introduces, as an open editor does.
@(private="file")
Seeder :: struct {
    w:remote.Session,
    peers:remote.Peers,
    counts:remote.Peers_Counts,
    org:kai.Org_Id,
    repo:kai.Repo_Id,
    revision:kai.Revision,
    stop:bool,
    thread:^thread.Thread,
}

@(private="file")
seeder_start :: proc(t:^testing.T,sd:^Seeder,sv:^Server,d:^Device,org:kai.Org_Id,repo:kai.Repo_Id,revision:kai.Revision,loc:=#caller_location) -> bool {
    sd.org,sd.repo,sd.revision=org,repo,revision
    if !testing.expect_value(t,remote.session_open(&sd.w,test_server(sv),d.identity),kai.Error.None,loc) {return false}
    testing.expect_value(t,remote.watch(&sd.w,org),kai.Error.None,loc)
    remote.peers_init(&sd.peers,&d.s,d.identity,&sd.counts)
    testing.expect_value(t,remote.peers_hold(&sd.peers,&sd.w,org,repo,revision),kai.Error.None,loc)
    sd.thread=thread.create_and_start_with_poly_data(sd,proc(sd:^Seeder) {
        defer kai.thread_end()
        for !sync.atomic_load(&sd.stop) {
            event,e:=remote.event_wait(&sd.w,20*time.Millisecond)
            if e!=.None {return}
            if event.kind==.Meet {
                remote.peers_meet(&sd.peers,&sd.w,sd.org,event.meet)
            }
        }
    })
    return testing.expect(t,sd.thread!=nil,"the seeder's thread starts",loc=loc)
}

@(private="file")
seeder_stop :: proc(sd:^Seeder) {
    sync.atomic_store(&sd.stop,true)
    if sd.thread!=nil {
        thread.join(sd.thread)
        thread.destroy(sd.thread)
    }
    remote.peers_stop(&sd.peers)
    remote.session_close(&sd.w)
}

// The members the server names to a download, once it names one: a seeder
// says again what it holds a moment after each meeting.
@(private="file")
sources_wait :: proc(t:^testing.T,d:^Device,org:kai.Org_Id,repo:kai.Repo_Id,revision:kai.Revision,loc:=#caller_location) -> (source:remote.Source,ok:bool) {
    found:[kai.SOURCES_MAX]remote.Source
    for _ in 0..<200 {
        n,e:=remote.sources(&d.l,org,repo,revision,&found)
        if !testing.expect_value(t,e,kai.Error.None,loc) {return}
        if n==1 {return found[0],true}
        time.sleep(10*time.Millisecond)
    }
    testing.expect(t,false,"the server names the member that holds the revision",loc=loc)
    return
}

// A download takes the files of a revision from the members that hold it and
// from the server at once, each chunk once, and is whole whatever the members
// bring: one that holds nothing of what it said costs nothing but the asking.
// A member serves the chunks of the revision it was introduced for and no
// other of its store, to the device the server named and to no other key.
@(test)
members_bring_the_files_they_hold_and_the_server_the_rest :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-peers")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a,b,c,d,e:Device
    if !device_open(t,&a,&sv,folder,"a") || !device_open(t,&b,&sv,folder,"b") || !device_open(t,&c,&sv,folder,"c") ||
       !device_open(t,&d,&sv,folder,"d") || !device_open(t,&e,&sv,folder,"e") {return}
    defer device_close(&a)
    defer device_close(&b)
    defer device_close(&c)
    defer device_close(&d)
    defer device_close(&e)
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
    for x in ([]^Device{&b,&c,&d,&e}) {
        secret,_:=remote.invite_make(&a.l,org,.Writer,"bo",3600)
        _,re:=remote.invite_redeem(&x.l,org,secret,"bo","laptop")
        testing.expect_value(t,re,kai.Error.None)
    }
    // An event that comes while a request waits for its answer is kept for
    // the watch: one connection asks and watches.
    testing.expect_value(t,remote.watch(&d.l,org),kai.Error.None)
    delivered,ne:=remote.note(&a.l,org,d.identity.key,transmute([]u8)string("hello"))
    testing.expect(t,ne==.None && delivered==1,"the note reaches the watching connection")
    _,_,rr:=remote.refs_read(&d.l,org,repo)
    testing.expect_value(t,rr,kai.Error.None)
    event,ee:=remote.event_wait(&d.l,time.Second)
    testing.expectf(t,ee==.None && event.kind==.Note && event.from==a.identity.key && string(event.note)=="hello","the note that came during a request is the next event: %v %v",event,ee)
    big:=noise_text(40<<20,1)
    main:=change_of(t,&a.s,&a.identity,{{"big.bin",big},{"docs/readme.txt","hello"}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,main,nil),kai.Error.None)
    m,me:=remote.bookmark_move(&a.l,org,repo,"main",{},main)
    testing.expect(t,me==.None && m.held==main,"main is published")
    file,_:=store.put(&a.s,transmute([]u8)big)
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,kai.object_chunks(&a.s,file,kai.scratch_make(),nil,&chunks),kai.Error.None)
    if !testing.expect(t,len(chunks)>remote.SHARE_MIN+1,"the file is large enough to share") {return}

    // A member that says it holds the files and holds none: the server brings them all.
    testing.expect_value(t,remote.pull_graph(&c.l,&c.s,org,repo,main,nil),kai.Error.None)
    liar:Seeder
    if !seeder_start(t,&liar,&sv,&c,org,repo,main) {return}
    counted:remote.Progress
    b.l.progress=&counted
    testing.expect_value(t,remote.pull_graph(&b.l,&b.s,org,repo,main,nil),kai.Error.None)
    graph:=counted.chunks
    testing.expect_value(t,remote.fetch_files(&b.l,&b.s,org,main,nil,repo),kai.Error.None)
    lacking,le:=remote.files_lacking(&b.s,main)
    testing.expect(t,le==.None && len(lacking)==0,"the download is whole with a member that brings nothing")
    testing.expect_value(t,sync.atomic_load(&liar.counts.sent),0)
    seeder_stop(&liar)

    // A member that holds them serves what it is asked of that revision, and nothing else.
    seeder:Seeder
    if !seeder_start(t,&seeder,&sv,&a,org,repo,main) {return}
    defer seeder_stop(&seeder)
    testing.expect_value(t,remote.pull_graph(&d.l,&d.s,org,repo,main,nil),kai.Error.None)
    source,named:=sources_wait(t,&d,org,repo,main)
    if !named {return}
    testing.expect_value(t,source.key,a.identity.key)
    x:remote.Session
    if !testing.expect_value(t,remote.source_open(&x,&d.l,source),kai.Error.None) {return}
    testing.expect_value(t,kai.conn_port(x.c),kai.conn_port(d.l.c))
    asked:=chunks[:100]
    none:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,remote.get(&x,&d.s,org,.Repos,asked,&none),kai.Error.None)
    testing.expect_value(t,len(none),0)
    here:=0
    for address in asked {here+=int(store.chunk_here(&d.s,address))}
    testing.expect_value(t,here,len(asked))
    testing.expect_value(t,sync.atomic_load(&seeder.counts.sent),i64(len(asked)))
    other,_:=store.put(&a.s,transmute([]u8)noise_text(1000,9))
    store.commit(&a.s)
    testing.expect_value(t,remote.get(&x,&d.s,org,.Repos,{other,chunks[100]},&none),kai.Error.None)
    testing.expect(t,len(none)==1 && none[0]==other,"a chunk of another thing in the member's store is lacked")
    testing.expect(t,!store.chunk_here(&d.s,other) && store.chunk_here(&d.s,chunks[100]),"and never sent")
    // Asked of another org, the member ends the meeting.
    testing.expect_value(t,remote.get(&x,&d.s,kai.random_id(kai.Org_Id),.Repos,chunks[101:102],&none),kai.Error.Unreachable)
    remote.session_close(&x)

    // Who meets the member proves the key the server named, or meets nobody.
    source,named=sources_wait(t,&d,org,repo,main)
    if !named {return}
    source.key[0]~=1
    testing.expect_value(t,remote.source_open(&x,&d.l,source),kai.Error.Unauthorized)

    // A whole download with the member serving: every chunk comes, each once.
    alone:remote.Progress
    e.l.progress=&alone
    testing.expect_value(t,remote.pull_graph(&e.l,&e.s,org,repo,main,nil),kai.Error.None)
    testing.expect_value(t,remote.fetch_files(&e.l,&e.s,org,main,nil,repo),kai.Error.None)
    lacking,le=remote.files_lacking(&e.s,main)
    testing.expect(t,le==.None && len(lacking)==0,"the download is whole with a member that serves")
    testing.expect_value(t,alone.chunks,counted.chunks)
    testing.expect(t,counted.chunks>graph+i64(len(chunks))-1,"the download counts every chunk it took")
}

// A watcher that reads nothing holds up no other connection: what waits for
// it fills its outbox, and then it is let go.
@(test)
a_watcher_that_reads_nothing_holds_up_nobody :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-stall")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a,b:Device
    if !device_open(t,&a,&sv,folder,"a") || !device_open(t,&b,&sv,folder,"b") {return}
    defer device_close(&a)
    defer device_close(&b)
    org:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    secret,_:=remote.invite_make(&a.l,org,.Writer,"bo",3600)
    _,re:=remote.invite_redeem(&b.l,org,secret,"bo","laptop")
    testing.expect_value(t,re,kai.Error.None)
    stalled:remote.Session
    if !testing.expect_value(t,remote.session_open(&stalled,test_server(&sv),b.identity),kai.Error.None) {return}
    defer remote.session_close(&stalled)
    testing.expect_value(t,remote.watch(&stalled,org),kai.Error.None)
    // Its end on the server sends nothing while the test holds its send:
    // a peer whose window stays full, on any OS.
    c:^kai.Conn
    sync.mutex_lock(&sv.lock)
    for x in sv.slots {
        if x.watching && x.c!=nil && x.c.peer==b.identity.key {c=x.c}
    }
    sync.mutex_unlock(&sv.lock)
    if !testing.expect(t,c!=nil,"the server holds the watcher") {return}
    sync.mutex_lock(&c.send_lock)
    let_go:=false
    note:=transmute([]u8)noise_text(kai.NOTE_MAX,1)
    for _ in 0..<2*OUTBOX_BYTES/kai.NOTE_MAX {
        delivered,e:=remote.note(&a.l,org,b.identity.key,note)
        if !testing.expect_value(t,e,kai.Error.None) {break}
        if delivered==0 {
            let_go=true
            break
        }
    }
    _,_,e:=remote.org_read(&b.l,org)
    sync.mutex_unlock(&c.send_lock)
    testing.expect(t,let_go,"the watcher that reads nothing is let go")
    testing.expect_value(t,e,kai.Error.None)
}

// A reader of a public repository is served what its refs reach and nothing
// of the org's private ones, though they share one store; a member reads all.
@(test)
a_reader_of_one_repository_is_served_only_what_its_refs_reach :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-reach")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a,x:Device
    if !device_open(t,&a,&sv,folder,"a") || !device_open(t,&x,&sv,folder,"x") {return}
    defer device_close(&a)
    defer device_close(&x)
    org:=kai.random_id(kai.Org_Id)
    private:=kai.random_id(kai.Repo_Id)
    public:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=private,name="game"}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=public,name="kit",public=true}),kai.Error.None)
    hidden:=change_of(t,&a.s,&a.identity,{{"secret.bin",noise_text(600<<10,1)}})
    shown:=change_of(t,&a.s,&a.identity,{{"kit.bin",noise_text(600<<10,2)}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,private,hidden,nil),kai.Error.None)
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,public,shown,nil),kai.Error.None)
    m,me:=remote.bookmark_move(&a.l,org,public,"main",{},shown)
    testing.expect(t,me==.None && m.held==shown,"the public repository is published")
    // What the public repository's refs reach reads whole.
    testing.expect_value(t,remote.pull_graph(&x.l,&x.s,org,public,shown,nil),kai.Error.None)
    testing.expect_value(t,remote.fetch_files(&x.l,&x.s,org,shown),kai.Error.None)
    lacking,le:=remote.files_lacking(&x.s,shown)
    testing.expect(t,le==.None && len(lacking)==0,"a reader takes the public repository whole")
    // Nothing of the private one, by its revision or by its chunks.
    testing.expect_value(t,remote.pull_graph(&x.l,&x.s,org,public,hidden,nil),kai.Error.Missing)
    chunks:=chunks_of(t,&a.s,hidden)
    none:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,remote.get(&x.l,&x.s,org,.Repos,chunks,&none),kai.Error.None)
    testing.expect_value(t,len(none),len(chunks))
    for c in chunks {testing.expect(t,!store.chunk_here(&x.s,c),"no chunk of a private repository is sent")}
    said,se:=remote.missing(&x.l,org,.Repos,chunks)
    testing.expect(t,se==.None && len(said)==len(chunks),"nor is it said to be on the server")
    // A member reads the whole space.
    clear(&none)
    testing.expect_value(t,remote.get(&a.l,&x.s,org,.Repos,chunks,&none),kai.Error.None)
    testing.expect_value(t,len(none),0)
}

// A space of an org holds what its quota lets it: what is written is counted
// as it comes, and a Put past the quota is refused Full.
@(test)
a_quota_refuses_what_passes_it :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-quota")
    sv:Server
    if !test_start(t,&sv,folder,{open=true,quota=1<<20,cache_quota=1<<20}) {return}
    defer server_stop(&sv)
    a:Device
    if !device_open(t,&a,&sv,folder,"a") {return}
    defer device_close(&a)
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
    for space in kai.Space {
        for size,k in ([2]int{256<<10,3<<20}) {
            output,_:=store.put(&a.s,transmute([]u8)noise_text(size,u8(10*int(space)+k)))
            store.commit(&a.s)
            chunks:=make([dynamic]store.Hash,context.temp_allocator)
            testing.expect_value(t,kai.object_chunks(&a.s,output,kai.scratch_make(),nil,&chunks),kai.Error.None)
            e:=remote.put(&a.l,&a.s,org,space,chunks[:])
            if k==0 {
                testing.expectf(t,e==.None,"%v under its quota takes a put: %v",space,e)
            } else {
                testing.expectf(t,e!=.None && a.l.refusal==.Full,"%v past its quota is full: %v %v",space,e,a.l.refusal)
            }
        }
    }
}

// What a watcher held of the org it watched is not said of the next one.
@(test)
a_watch_of_another_org_says_nothing_of_the_last :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-rewatch")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a,b:Device
    if !device_open(t,&a,&sv,folder,"a") || !device_open(t,&b,&sv,folder,"b") {return}
    defer device_close(&a)
    defer device_close(&b)
    orgs:=[2]kai.Org_Id{kai.random_id(kai.Org_Id),kai.random_id(kai.Org_Id)}
    repo:=kai.random_id(kai.Repo_Id)
    for org in orgs {
        testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
        testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
        secret,_:=remote.invite_make(&a.l,org,.Writer,"bo",3600)
        _,re:=remote.invite_redeem(&b.l,org,secret,"bo","laptop")
        testing.expect_value(t,re,kai.Error.None)
    }
    revision:=change_of(t,&a.s,&a.identity,{{"a.txt","one"}})
    w:remote.Session
    if !testing.expect_value(t,remote.session_open(&w,test_server(&sv),a.identity),kai.Error.None) {return}
    defer remote.session_close(&w)
    testing.expect_value(t,remote.watch(&w,orgs[0]),kai.Error.None)
    testing.expect_value(t,remote.holds(&w,orgs[0],repo,revision),kai.Error.None)
    testing.expect_value(t,remote.watch(&w,orgs[1]),kai.Error.None)
    found:[kai.SOURCES_MAX]remote.Source
    n,e:=remote.sources(&b.l,orgs[1],repo,revision,&found)
    testing.expect(t,e==.None && n==0,"the watcher holds nothing of the org it watches now")
}
