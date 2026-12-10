package hub

import "core:bytes"
import "core:crypto"
import "core:fmt"
import "core:net"
import "core:os"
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
    // Every machine of a test comes from one address, a member of an org or
    // not yet: what bounds those that are of none has a test of its own.
    if o.guests==0 {o.guests,o.guests_per_address=SERVER_CONNECTIONS,SERVER_CONNECTIONS}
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

// The address of the file path in revision of s: what a lock stands on.
@(private="file")
address_in :: proc(s:^store.Store,revision:kai.Revision,path:string) -> store.Hash {
    c,_:=kai.change_get(s,revision,context.temp_allocator)
    entry,_:=kai.tree_entry(s,c.tree,path)
    return entry.address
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

// The store the server keeps of a repository of org, or of its cache, for a
// look between requests.
@(private="file")
server_store :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id) -> ^store.Store {
    k,_:=store_take(sv,org,repo)
    if k==nil {return nil}
    store_done(sv,k)
    return &k.s
}

// Sends one request as the bytes of its body, after its org when it names
// one, and gives what the server answered it with: Ok and its body, or Fail,
// its refusal and why. ok false when the connection ended instead.
@(private="file")
raw_ask :: proc(l:^remote.Session,kind:kai.Msg,body:[]u8) -> (answer:[]u8,refusal:kai.Refusal,ok:bool) {
    id:=transmute([4]u8)u32le(77)
    if !kai.conn_send(l.c,kind,id[:],body) {return}
    for {
        got,rest,received:=kai.conn_receive(l.c,l.buffer,nil,5*time.Second)
        if !received || len(rest)<4 {return}
        #partial switch got {
        case .Ok: return rest[4:],.None,true
        case .Fail:
            if len(rest)<5 {return}
            return rest[5:],kai.Refusal(rest[4]),true
        }
    }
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
    // A writer lists a repository of its own; one that is listed changes only by an admin.
    tools:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.repo_set(&writer.l,org,{id=tools,name="tools"}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&writer.l,org,{id=tools,name="kit"}),kai.Error.Unauthorized)
    testing.expect_value(t,remote.repo_set(&writer.l,org,{id=kai.random_id(kai.Repo_Id),name="tools"}),kai.Error.Invalid_Argument)
    testing.expect_value(t,remote.repo_set(&reader.l,org,{id=kai.random_id(kai.Repo_Id),name="mine"}),kai.Error.Unauthorized)
    testing.expect_value(t,remote.repo_remove(&writer.l,org,tools),kai.Error.Unauthorized)
    testing.expect_value(t,remote.repo_remove(&admin.l,org,tools),kai.Error.None)
    // A reader's push is refused where it starts, and its head never moves.
    revision:=change_of(t,&reader.s,&reader.identity,{{"a.txt","one"}})
    testing.expect_value(t,remote.push_head(&reader.l,&reader.s,org,repo,revision,nil),kai.Error.Unauthorized)
    refs,_,fe:=remote.refs_read(&reader.l,org,repo)
    testing.expect_value(t,fe,kai.Error.None)
    testing.expect_value(t,len(refs.heads),0)
    _,_,fe=remote.refs_read(&stranger.l,org,repo)
    testing.expect_value(t,fe,kai.Error.Unauthorized)
    // A public repository reads for anyone; the org's members stay its own.
    testing.expect_value(t,remote.repo_set(&admin.l,org,{id=repo,name="game",access=.Public}),kai.Error.None)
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
    testing.expect_value(t,remote.fetch_files(&b.l,&b.s,org,repo,main),kai.Error.None)
    lacking,_=remote.files_lacking(&b.s,main)
    testing.expect_value(t,len(lacking),0)
    // The file only the first change holds stays on the server until something reads it.
    missing:=make([dynamic]store.Hash,context.temp_allocator)
    kai.closure_walk(&b.s,{main},nil,&missing)
    testing.expect_value(t,len(missing),1)
    testing.expect_value(t,remote.fetch_files(&b.l,&b.s,org,repo,first,{main}),kai.Error.None)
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
    testing.expect(t,me==.None && m.held==merged,"the publish after the pull moves main")
}

// A role its holder gave up ends with the request that gave it up, on the
// connection that asked: nothing it was given before is taken for its role.
@(test)
a_role_given_up_ends_at_once :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-given-up")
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
    secret,_:=remote.invite_make(&a.l,org,.Admin,"bo",3600)
    _,re:=remote.invite_redeem(&b.l,org,secret,"bo","laptop")
    testing.expect_value(t,re,kai.Error.None)
    address,pe:=store.put(&a.s,transmute([]u8)string("a chunk of who was a writer"))
    testing.expect(t,pe==.None && store.commit(&a.s)==.None)
    for d in ([]^Device{&a,&b}) {
        lacking,me:=remote.missing(&d.l,org,repo,{address})
        testing.expect(t,me==.None && len(lacking)==1)
    }
    testing.expect_value(t,remote.member_set(&a.l,org,{key=a.identity.key,role=.Reader,name="ana",device="desk"}),kai.Error.None)
    testing.expect_value(t,remote.put(&a.l,&a.s,org,repo,{address}),kai.Error.Unauthorized)
    testing.expect_value(t,remote.member_remove(&a.l,org,a.identity.key),kai.Error.None)
    _,me:=remote.missing(&a.l,org,repo,{address})
    testing.expect_value(t,me,kai.Error.Unauthorized)
    lacking,be:=remote.missing(&b.l,org,repo,{address})
    testing.expect(t,be==.None && len(lacking)==1,"nothing of it was kept")
}

// A shared bookmark moves only to a change that comes from where it is: to a
// descendant it moves and to where it is it stays; to an ancestor, a sibling
// or a change of another history it is refused as Diverged, an admin as a
// writer, with what to do instead. A device's own head has no such rule.
// Going back is a revert: a new change over where the bookmark is with the
// files of a place its journal keeps, which another takes forward again; the
// journal says who moved it where and why, and the org's log has each move.
@(test)
a_bookmark_moves_only_forward_on_the_server :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-forward")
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

    first:=change_of(t,&a.s,&a.identity,{{"a.txt","one"}})
    tip:=change_of(t,&a.s,&a.identity,{{"a.txt","two"}},{first})
    child:=change_of(t,&a.s,&a.identity,{{"a.txt","three"}},{tip})
    sibling:=change_of(t,&a.s,&a.identity,{{"a.txt","other"}},{first})
    merged:=change_of(t,&a.s,&a.identity,{{"a.txt","both"}},{sibling,child})
    unknown:=change_of(t,&a.s,&a.identity,{{"z.txt","elsewhere"}})
    for revision in ([]kai.Revision{merged,unknown}) {testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,revision,nil),kai.Error.None)}
    m,me:=remote.bookmark_move(&a.l,org,repo,"main",{},tip)
    testing.expect(t,me==.None && m.held==tip)

    Case :: struct {name:string,by:^Device,to:kai.Revision,moves:bool}
    cases:=[]Case{
        {"where it is",&b,tip,true},
        {"an ancestor",&b,first,false},{"an ancestor, an admin's",&a,first,false},
        {"a sibling",&b,sibling,false},{"a sibling, an admin's",&a,sibling,false},
        {"a change of another history",&b,unknown,false},
        {"a descendant",&b,child,true},
        {"a descendant by its second parent",&a,merged,true},
        {"an ancestor again",&a,child,false},
    }
    at:=tip
    for c in cases {
        m,me=remote.bookmark_move(&c.by.l,org,repo,"main",at,c.to)
        if c.moves {
            testing.expectf(t,me==.None && m.lacking==0 && m.held==c.to,"%s: %v",c.name,me)
            at=c.to
        } else {
            testing.expectf(t,me==.Stale && c.by.l.refusal==.Diverged && strings.contains(c.by.l.why,"only moves forward: mirai kai pull") && strings.contains(c.by.l.why,"--revert"),"%s: %v %v %q",c.name,me,c.by.l.refusal,c.by.l.why)
        }
        refs,_,fe:=remote.refs_read(&a.l,org,repo)
        testing.expectf(t,fe==.None && authority.refs_bookmark(&refs,"main")==at,"%s: main is elsewhere",c.name)
    }
    // Who saw it elsewhere is told where it is, whatever it asked for.
    m,me=remote.bookmark_move(&b.l,org,repo,"main",tip,first)
    testing.expect(t,me==.None && m.held==merged)
    // Another bookmark is made anywhere, and a device's head goes where its device says.
    m,me=remote.bookmark_move(&b.l,org,repo,"old",{},first)
    testing.expect(t,me==.None && m.held==first)
    m,me=remote.head_set(&a.l,org,repo,first)
    testing.expect(t,me==.None && m.held==first)

    // A revert: the files of a place main was at, in a new change over where it is.
    back:=change_of(t,&a.s,&a.identity,{{"a.txt","two"}},{merged})
    never:=change_of(t,&a.s,&a.identity,{{"a.txt","never published"}},{merged})
    forth:=change_of(t,&a.s,&a.identity,{{"a.txt","both"}},{back})
    for revision in ([]kai.Revision{forth,never}) {testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,revision,{merged}),kai.Error.None)}
    _,me=remote.bookmark_move(&a.l,org,repo,"main",merged,never,.Revert)
    testing.expect(t,me==.Invalid_Argument && strings.contains(a.l.why,"mirai kai log --moves"),a.l.why)
    _,me=remote.bookmark_move(&a.l,org,repo,"main",merged,tip,.Revert)
    testing.expect(t,me==.Stale && a.l.refusal==.Diverged)
    _,me=remote.bookmark_move(&a.l,org,repo,"new",{},back,.Revert)
    testing.expect_value(t,me,kai.Error.Invalid_Argument)
    m,me=remote.bookmark_move(&b.l,org,repo,"main",merged,back,.Revert)
    testing.expect(t,me==.None && m.held==back)
    m,me=remote.bookmark_move(&a.l,org,repo,"main",back,forth,.Revert)
    testing.expect(t,me==.None && m.held==forth)

    refs,_,fe:=remote.refs_read(&b.l,org,repo)
    testing.expect_value(t,fe,kai.Error.None)
    Step :: struct {name:string,from,to:kai.Revision,by:kai.Key,why:authority.Move_Why}
    steps:=[]Step{
        {"main",{},tip,a.identity.key,.Create},{"main",tip,child,b.identity.key,.Publish},{"main",child,merged,a.identity.key,.Publish},
        {"old",{},first,b.identity.key,.Create},{"main",merged,back,b.identity.key,.Revert},{"main",back,forth,a.identity.key,.Revert},
    }
    if testing.expect_value(t,len(refs.moves),len(steps)) {
        for s,i in steps {
            x:=refs.moves[i]
            testing.expectf(t,x.name==s.name && x.from==s.from && x.to==s.to && x.by==s.by && x.why==s.why && x.at>0,"move %d: %v",i,x)
        }
    }
    // The org's log has each move, which only an admin reads.
    entries,ae:=remote.audit_read(&a.l,org,len(steps))
    testing.expect_value(t,ae,kai.Error.None)
    if testing.expect_value(t,len(entries),len(steps)) {
        for s,i in steps {
            // A change is named in the log as everywhere: by the start of its change id.
            c,_:=kai.change_get(&a.s,s.to,context.temp_allocator)
            id:[12]u8
            to:=kai.hex_text(c.id[:6],id[:])
            whats:=[authority.Move_Why]string{.Publish=fmt.tprintf("to %s: publish",to),.Create=fmt.tprintf("bookmark %s made at %s",s.name,to),.Revert=fmt.tprintf("to %s: revert",to),.Obliterate=""}
            testing.expectf(t,entries[i].by==s.by && entries[i].repo==repo && strings.has_prefix(entries[i].what,fmt.tprintf("bookmark %s ",s.name)) && strings.has_suffix(entries[i].what,whats[s.why]),"line %d: %v",i,entries[i])
        }
    }
    all,_:=remote.audit_read(&a.l,org,1000)
    testing.expect(t,len(all)==len(steps)+4 && all[0].what=="made the org studio" && all[0].repo=={},"the log begins with the org")
    _,ae=remote.audit_read(&b.l,org,10)
    testing.expect_value(t,ae,kai.Error.Unauthorized)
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
    testing.expect_value(t,remote.put(&a.l,&a.s,org,repo,chunks[:]),kai.Error.None)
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
    testing.expect_value(t,remote.put(&a.l,&a.s,org,repo,chunks[:]),kai.Error.None)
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
    // The connection that was refused leaves the server in its own time, and
    // until then counts among those of its address that proved nothing.
    for started:=time.tick_now();time.tick_since(started)<5*time.Second; {
        held:=0
        sync.mutex_lock(&sv.lock)
        for x in sv.slots {held+=int(x.open)}
        sync.mutex_unlock(&sv.lock)
        if held==0 {break}
        time.sleep(5*time.Millisecond)
    }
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

// A frame that does not parse, a length that is not the body's, a value out
// of its range, a chunk that is not its address and a Put_End of another
// store than its Puts end the connection, keep nothing of it and leave the
// server serving the rest.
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
    repo,second,unlisted:=kai.random_id(kai.Repo_Id),kai.random_id(kai.Repo_Id),kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.org_create(&a.l,other,"lab","ana","desk",{}),kai.Error.None)
    for o in ([]kai.Org_Id{org,other}) {
        testing.expect_value(t,remote.repo_set(&a.l,o,{id=repo,name="game"}),kai.Error.None)
        testing.expect_value(t,remote.repo_set(&a.l,o,{id=second,name="kit"}),kai.Error.None)
    }
    key:=a.identity.key
    none:[size_of(kai.Repo_Id)]u8
    game:=transmute([]u8)string("game")
    bytes:=transmute([]u8)string("a chunk of the hostile frames")
    address:=store.address_of_bytes(bytes)
    lying:=store.address_of_bytes(transmute([]u8)string("other bytes"))
    zero:store.Hash
    // A request: its id, then its org and body.
    frame :: proc(org:kai.Org_Id,parts:..[]u8) -> []u8 {
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,u32le(1))
        kai.write_value(&w,org)
        for p in parts {kai.write_bytes(&w,p)}
        return w.data[:]
    }
    // A Put of one chunk: repository, count, address, codec, size, frame size, frame.
    put :: proc(org:kai.Org_Id,repo:kai.Repo_Id,address:store.Hash,bytes:[]u8,frame_size:int) -> []u8 {
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,u32le(1))
        kai.write_value(&w,org)
        kai.write_value(&w,repo)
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
        {"a count past the addresses",{{.Get,frame(org,repo[:],{3,0},address[:])}}},
        {"a Get with no repository",{{.Get,frame(org,{1,0},address[:])}}},
        {"a graph with no revision",{{.Graph,frame(org,repo[:])}}},
        {"a frame size past the body",{{.Put,put(org,repo,address,bytes,len(bytes)+9)}}},
        {"a chunk that is not its address",{{.Put,put(org,repo,lying,bytes,len(bytes))}}},
        {"the Puts of two orgs",{{.Put,put(org,repo,address,bytes,len(bytes))},{.Put,put(other,repo,address,bytes,len(bytes))}}},
        {"the Puts of two repositories",{{.Put,put(org,repo,address,bytes,len(bytes))},{.Put,put(org,second,address,bytes,len(bytes))}}},
        {"the Puts of a repository and of the cache",{{.Put,put(org,repo,address,bytes,len(bytes))},{.Put,put(org,kai.CACHE,address,bytes,len(bytes))}}},
        {"a Put_End of another org",{{.Put,put(org,repo,address,bytes,len(bytes))},{.Put_End,frame(other,repo[:])}}},
        {"a Put_End of another repository",{{.Put,put(org,repo,address,bytes,len(bytes))},{.Put_End,frame(org,second[:])}}},
        {"a Put_End with no repository",{{.Put_End,frame(org)}}},
        {"a Put that is no chunks after one refused",{{.Put,put(org,unlisted,address,bytes,len(bytes))},{.Put,put(org,unlisted,address,bytes,len(bytes)+9)}}},
        {"a removal with no repository",{{.Repo_Remove,frame(org)}}},
        {"a removal with bytes after its force",{{.Repo_Remove,frame(org,second[:],{0,0})}}},
        {"a removal of a force it does not know",{{.Repo_Remove,frame(org,second[:],{2})}}},
        // A repository: its id, access, least role, owner, name and roles.
        {"a repository of an access it does not know",{{.Repo_Set,frame(org,repo[:],{3,0},none[:],{4,0},game,{0,0})}}},
        {"a repository of a least role it does not know",{{.Repo_Set,frame(org,repo[:],{0,4},none[:],{4,0},game,{0,0})}}},
        {"a repository with a count past its roles",{{.Repo_Set,frame(org,repo[:],{0,0},none[:],{4,0},game,{2,0},key[:],{1})}}},
        {"a repository with a role it does not know",{{.Repo_Set,frame(org,repo[:],{0,0},none[:],{4,0},game,{1,0},key[:],{4})}}},
        {"a repository with bytes after it",{{.Repo_Set,frame(org,repo[:],{0,0},none[:],{4,0},game,{0,0},{0})}}},
        // A hold: its repository, kind, least role, force, base, path and holders.
        {"a hold of a kind it does not know",{{.Hold_Set,frame(org,repo[:],{2,0,0},zero[:],{1,0},{'a'},{1,0},key[:])}}},
        {"a hold of a role it does not know",{{.Hold_Set,frame(org,repo[:],{0,4,0},zero[:],{1,0},{'a'},{1,0},key[:])}}},
        {"a hold forced by more than a yes",{{.Hold_Set,frame(org,repo[:],{0,0,2},zero[:],{1,0},{'a'},{1,0},key[:])}}},
        {"a hold with a count past its holders",{{.Hold_Set,frame(org,repo[:],{0,0,0},zero[:],{1,0},{'a'},{2,0},key[:])}}},
        {"a hold with a path cut short",{{.Hold_Set,frame(org,repo[:],{0,0,0},zero[:],{9,0},{'a'})}}},
        {"a hold with its base cut short",{{.Hold_Set,frame(org,repo[:],{0,0,0},zero[:7])}}},
        {"a hold with no base",{{.Hold_Set,frame(org,repo[:],{0,0,0},{1,0},{'a'},{1,0},key[:])}}},
        {"a drop with a count past its paths",{{.Hold_Drop,frame(org,repo[:],{0},{2,0},{1,0},{'a'})}}},
        {"a drop forced by more than a yes",{{.Hold_Drop,frame(org,repo[:],{2},{0,0})}}},
        // A move of a bookmark: its repository, where it was, where it goes, why and its name.
        {"a move of a bookmark for a reason it does not know",{{.Bookmark_Move,frame(org,repo[:],lying[:],address[:],{4},{4,0},game)}}},
        {"a move of a bookmark with no reason",{{.Bookmark_Move,frame(org,repo[:],lying[:],address[:],{4,0},game)}}},
        {"a move of a bookmark with bytes after it",{{.Bookmark_Move,frame(org,repo[:],lying[:],address[:],{0},{4,0},game,{0})}}},
        {"an audit with no limit",{{.Audit_Read,frame(org)}}},
        {"an audit with bytes after it",{{.Audit_Read,frame(org,{9,0,0})}}},
        // What no server does yet is read whole all the same.
        {"an obliterate with a count past its objects",{{.Obliterate,frame(org,repo[:],{2,0},address[:])}}},
        {"a cache policy it does not know",{{.Org_Policy,frame(org,{2})}}},
        {"a cache purge cut short",{{.Cache_Purge,frame(org,key[:],{1,2,3})}}},
        {"cache stats with a body",{{.Cache_Stats,frame(org,{0})}}},
        {"a list of orgs with a body",{{.Orgs_List,{1,0,0,0,9}}}},
        {"a message that is none",{{kai.Msg(200),frame(org)}}},
    }
    for c in cases {
        l:remote.Session
        if !testing.expect_value(t,remote.session_open(&l,test_server(&sv),a.identity),kai.Error.None) {return}
        for f in c.frames {testing.expectf(t,kai.conn_send(l.c,f.kind,f.body),"%s is sent",c.name)}
        _,_,e:=remote.org_read(&l,org)
        testing.expectf(t,e==.Unreachable,"%s ends the connection: %v",c.name,e)
        remote.session_close(&l)
    }
    s:=server_store(&sv,org,repo)
    testing.expect(t,s!=nil && !store.chunk_here(s,lying),"a chunk that is not its address is not kept")
    o,_,oe:=remote.org_read(&a.l,org)
    testing.expect(t,oe==.None && len(o.repos)==2,"and a removal that does not parse removes nothing")
    _,_,e:=remote.org_read(&a.l,org)
    testing.expect_value(t,e,kai.Error.None)
}

// The server's key and its operator's secret are the one file its options
// name, <root>/key with none: two roots that share the file are one server to
// who dials it, and a root with a file of its own is another.
@(test)
a_server_reads_its_secrets_from_one_file :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-key")
    file:=fmt.tprintf("%s/secrets/server.key",folder)
    os.make_directory_all(fmt.tprintf("%s/secrets",folder))
    keys:[3]kai.Key
    operators:[3][32]u8
    for name,k in ([3]string{"one","two","three"}) {
        sv:Server
        options:=Server_Options{root=fmt.tprintf("%s/%s",folder,name),host="127.0.0.1",port=-1}
        if k<2 {options.key=file}
        why,ok:=server_start(&sv,options)
        if !testing.expectf(t,ok,"the server starts: %s",why) {return}
        keys[k],operators[k]=sv.identity.key,sv.operator
        server_stop(&sv)
        testing.expect_value(t,os.is_file(fmt.tprintf("%s/%s",options.root,KEY_FILE)),k==2)
    }
    testing.expect(t,keys[0]==keys[1] && operators[0]==operators[1] && keys[0]!={} && operators[0]!={},"the file named is the server's key, whatever its root")
    testing.expect(t,keys[2]!=keys[0] && operators[2]!=operators[0] && operators[0]!=([32]u8)(keys[0]),"a root with no file named makes its own")
    // A file named in a folder that is not there is said so, and nothing is made.
    sv:Server
    why,ok:=server_start(&sv,{root=fmt.tprintf("%s/four",folder),host="127.0.0.1",port=-1,key=fmt.tprintf("%s/nowhere/server.key",folder)})
    testing.expectf(t,!ok && strings.contains(why,"nowhere is no folder"),"a key in a folder that is not there: %s",why)
    if ok {server_stop(&sv)}
    bytes,e:=os.read_entire_file(file,context.temp_allocator)
    testing.expect(t,e==nil && len(bytes)==64)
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
        testing.expect_value(t,remote.put(&a.l,&a.s,org,repo,chunks[:sent]),kai.Error.None)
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
    testing.expect_value(t,remote.put(&a.l,&a.s,org,kai.CACHE,chunks[:]),kai.Error.None)
    stands,pe:=remote.cache_put(&a.l,org,key,output)
    testing.expect(t,pe==.None && stands==output,"the first output of a key stands")
    second,_:=store.put(&a.s,transmute([]u8)noise_text(64<<10,4))
    store.commit(&a.s)
    clear(&chunks)
    kai.object_chunks(&a.s,second,kai.scratch_make(),nil,&chunks)
    testing.expect_value(t,remote.put(&a.l,&a.s,org,kai.CACHE,chunks[:]),kai.Error.None)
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
    testing.expect_value(t,remote.fetch_objects(&b.l,&b.s,org,kai.CACHE,{output}),kai.Error.None)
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
        testing.expect_value(t,remote.put(&a.l,&a.s,org,kai.CACHE,chunks[:]),kai.Error.None)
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

// A lock is one member's, taken on the version main has of its file, until
// its holder publishes that path or drops it, or an admin drops it: no time
// ends it. Who asks next learns who holds it, and who watches the org that
// its refs moved. Another's publish that changes the path is refused, named
// with its holder and path; the holder's goes, and lets go of what it
// published alone. A rule is an admin's and outlives every publish.
@(test)
a_lock_stops_another_publish_on_the_server :: proc(t:^testing.T) {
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
    w:remote.Session
    if !testing.expect_value(t,remote.session_open(&w,test_server(&sv),a.identity),kai.Error.None) {return}
    defer remote.session_close(&w)
    testing.expect_value(t,remote.watch(&w,org),kai.Error.None)
    publish :: proc(t:^testing.T,d:^Device,org:kai.Org_Id,repo:kai.Repo_Id,from:kai.Revision,files:[][2]string,loc:=#caller_location) -> (to:kai.Revision,e:kai.Error) {
        to=change_of(t,&d.s,&d.identity,files,from!={}?{from}:{},loc)
        if e=remote.push_head(&d.l,&d.s,org,repo,to,from!={}?{from}:{});e!=.None {return}
        m:remote.Moved
        if m,e=remote.bookmark_move(&d.l,org,repo,"main",from,to);e==.None && m.held!=to {e=.Stale}
        return
    }
    main,me:=publish(t,&a,org,repo,{},{{"art/hero.mesh","v1"},{"art/tree.mesh","t1"},{"readme.txt","hi"}})
    if !testing.expect_value(t,me,kai.Error.None) {return}
    testing.expect_value(t,remote.pull_graph(&b.l,&b.s,org,repo,main,nil),kai.Error.None)

    // A lock stands on the version main has of the file: another is Stale.
    testing.expect_value(t,remote.lock_set(&b.l,org,repo,"art/hero.mesh",{}),kai.Error.Stale)
    testing.expect_value(t,remote.lock_set(&b.l,org,repo,"art/hero.mesh",address_in(&b.s,main,"art/tree.mesh")),kai.Error.Stale)
    testing.expect_value(t,remote.lock_set(&b.l,org,repo,"art/hero.mesh",address_in(&b.s,main,"art/hero.mesh")),kai.Error.None)
    event,ee:=remote.event_wait(&w,5*time.Second)
    testing.expect(t,ee==.None && event.kind==.Refs && event.repo==repo,"a lock taken is told as the repository's refs moving")
    testing.expect_value(t,remote.lock_set(&b.l,org,repo,"art/hero.mesh",address_in(&b.s,main,"art/hero.mesh")),kai.Error.None)
    testing.expect_value(t,remote.lock_set(&b.l,org,repo,"art/tree.mesh",address_in(&b.s,main,"art/tree.mesh")),kai.Error.None)
    testing.expect_value(t,remote.lock_set(&b.l,org,repo,"art/new.mesh",{}),kai.Error.None)
    testing.expect_value(t,remote.lock_set(&a.l,org,repo,"art/hero.mesh",address_in(&a.s,main,"art/hero.mesh")),kai.Error.Locked)
    testing.expect(t,a.l.holder==b.identity.key && a.l.holder_path=="art/hero.mesh")
    refs,_,re:=remote.refs_read(&a.l,org,repo)
    if !testing.expect(t,re==.None && len(refs.holds)==3,"the locks are listed with the repository's refs") {return}
    held:=refs.holds[0]
    testing.expect(t,held.path=="art/hero.mesh" && held.kind==.Lock && len(held.holders)==1 && held.holders[0]==b.identity.key && held.at>0)

    // Another's publish that changes a held file is refused, naming who holds it, and moves nothing.
    _,me=publish(t,&a,org,repo,main,{{"art/hero.mesh","v2"},{"art/tree.mesh","t1"},{"readme.txt","hi"}})
    testing.expectf(t,me==.Locked && a.l.holder==b.identity.key && a.l.holder_path=="art/hero.mesh","%v",me)
    _,me=publish(t,&a,org,repo,main,{{"art/hero.mesh","v1"},{"readme.txt","hi"}})
    testing.expect(t,me==.Locked && a.l.holder_path=="art/tree.mesh","a removal changes the file too")
    refs,_,_=remote.refs_read(&a.l,org,repo)
    testing.expect(t,authority.refs_bookmark(&refs,"main")==main && len(refs.holds)==3,"a refused publish changes nothing")
    // What nobody holds is published.
    other:kai.Revision
    other,me=publish(t,&a,org,repo,main,{{"art/hero.mesh","v1"},{"art/tree.mesh","t1"},{"readme.txt","hello"}})
    testing.expect_value(t,me,kai.Error.None)
    // The holder publishes, and lets go of what it published alone.
    testing.expect_value(t,remote.pull_graph(&b.l,&b.s,org,repo,other,{main}),kai.Error.None)
    _,me=publish(t,&b,org,repo,other,{{"art/hero.mesh","v2"},{"art/tree.mesh","t1"},{"readme.txt","hello"}})
    testing.expect_value(t,me,kai.Error.None)
    refs,_,_=remote.refs_read(&a.l,org,repo)
    if !testing.expect_value(t,len(refs.holds),2) {return}
    testing.expect(t,refs.holds[0].path=="art/new.mesh" && refs.holds[1].path=="art/tree.mesh","only the published path is let go")

    // An admin drops another's lock with force alone; who lost it drops nothing.
    dropped,de:=remote.hold_drop(&a.l,org,repo,{"art/tree.mesh"})
    testing.expect(t,de==.None && dropped==0)
    dropped,de=remote.hold_drop(&b.l,org,repo,{"art/tree.mesh"},true)
    testing.expect_value(t,de,kai.Error.Unauthorized)
    dropped,de=remote.hold_drop(&a.l,org,repo,{"art/tree.mesh","art/new.mesh"},true)
    testing.expect(t,de==.None && dropped==2,"an admin drops it")

    // A rule is an admin's, and stays through every publish of who it lets.
    testing.expect_value(t,remote.rule_set(&b.l,org,repo,"art",.Admin,nil),kai.Error.Unauthorized)
    testing.expect_value(t,remote.rule_set(&a.l,org,repo,"art",.Admin,nil),kai.Error.None)
    refs,_,_=remote.refs_read(&b.l,org,repo)
    at:=authority.refs_bookmark(&refs,"main")
    testing.expect_value(t,remote.pull_graph(&b.l,&b.s,org,repo,at,{other}),kai.Error.None)
    _,me=publish(t,&b,org,repo,at,{{"art/hero.mesh","v3"},{"art/tree.mesh","t1"},{"readme.txt","hello"}})
    testing.expect(t,me==.Locked && b.l.holder==a.identity.key && b.l.holder_path=="art","a rule keeps its path from who it does not let")
    for n in 0..<2 {
        testing.expect_value(t,remote.pull_graph(&a.l,&a.s,org,repo,at,nil),kai.Error.None)
        at,me=publish(t,&a,org,repo,at,{{"art/hero.mesh",n==0?"a1":"a2"},{"art/tree.mesh","t1"},{"readme.txt","hello"}})
        testing.expect_value(t,me,kai.Error.None)
    }
    refs,_,_=remote.refs_read(&b.l,org,repo)
    testing.expect(t,len(refs.holds)==1 && refs.holds[0].kind==.Rule && refs.holds[0].path=="art" && refs.holds[0].min_role==.Admin,"no publish drops a rule")
    testing.expect_value(t,remote.lock_set(&a.l,org,kai.random_id(kai.Repo_Id),"art/hero.mesh",{}),kai.Error.Missing)

    // A lock names its taker and no role: another's key, two keys, none or a
    // role are refused, as is a rule that names a base; nothing of them is kept.
    hold :: proc(org:kai.Org_Id,repo:kai.Repo_Id,kind:authority.Hold_Kind,min_role:kai.Role,base:store.Hash,holders:..kai.Key) -> []u8 {
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,org)
        kai.write_value(&w,repo)
        kai.write_value(&w,kind)
        kai.write_value(&w,min_role)
        kai.write_value(&w,u8(0))
        kai.write_value(&w,base)
        kai.write_sized(&w,"art2/other.mesh")
        kai.write_value(&w,u16le(len(holders)))
        for k in holders {kai.write_value(&w,k)}
        return w.data[:]
    }
    some:=store.address_of_bytes({1})
    for body in ([][]u8{hold(org,repo,.Lock,.None,{},b.identity.key),hold(org,repo,.Lock,.None,{},a.identity.key,b.identity.key),hold(org,repo,.Lock,.None,{}),hold(org,repo,.Lock,.Writer,{},a.identity.key),hold(org,repo,.Rule,.Admin,some)}) {
        _,refusal,answered:=raw_ask(&a.l,.Hold_Set,body)
        testing.expect(t,answered && refusal==.Invalid,"a lock that is not its taker's alone is refused")
    }
    refs,_,re=remote.refs_read(&a.l,org,repo)
    testing.expect(t,re==.None && len(refs.holds)==1)
}

// What no server does yet is read whole and answered with one refusal that
// says so, and changes nothing: a request of it ends no connection, and none
// is taken for done.
@(test)
what_no_server_does_yet_is_refused :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-pending")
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
    body :: proc(parts:..[]u8) -> []u8 {
        w:=kai.writer_make(context.temp_allocator)
        for p in parts {kai.write_bytes(&w,p)}
        return w.data[:]
    }
    object:=store.address_of_bytes({1})
    key:=a.identity.key
    cases:=[]struct {name:string,kind:kai.Msg,body:[]u8} {
        {"an obliterate",.Obliterate,body(org[:],repo[:],{1,0},object[:])},
        {"a cache policy",.Org_Policy,body(org[:],{u8(authority.Cache_Policy.Tokens_Only)})},
        {"a cache purge",.Cache_Purge,body(org[:],key[:],{0,0,0,0,0,0,0,0})},
        {"cache stats",.Cache_Stats,body(org[:])},
        {"a list of orgs",.Orgs_List,nil},
        {"a token that follows the server",.Token_Make,body(org[:],{transmute(u8)authority.Scopes{.Read,.Replica}},{60,0,0,0},{0,0})},
    }
    for c in cases {
        why,refusal,answered:=raw_ask(&a.l,c.kind,c.body)
        testing.expectf(t,answered && refusal==.Invalid && strings.has_prefix(string(why),"this server does not ") && strings.has_suffix(string(why)," yet"),"%s: %v %q",c.name,refusal,string(why))
    }
    o,_,oe:=remote.org_read(&a.l,org)
    testing.expect(t,oe==.None && len(o.tokens)==0 && len(o.repos)==1 && o.repos[0].access==.Org && o.repos[0].min_role==.None && len(o.repos[0].roles)==0 && o.cache_policy==.Writers,"nothing of them is kept")
    refs,_,re:=remote.refs_read(&a.l,org,repo)
    testing.expect(t,re==.None && len(refs.holds)==0 && len(refs.obliterated)==0)
}

// A sweep keeps what a bookmark or a device's head of a listed repository
// reaches, and a push made within the grace of the store. The head of a
// member stays however long it does not move; one that names what main
// reaches already ends, and what no ref reaches then leaves the disk. A cache
// at its quota forgets the outputs asked for longest ago, and the server
// forgets when they were asked for.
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
    year:=time.time_add(time.now(),365*24*time.Hour)
    swept=server_sweep(&sv,year)
    testing.expectf(t,swept.heads==0,"the head of a member stays however old: %v",swept)
    lacking,le:=kai.history_lacking(server_store(&sv,org,repo),nil,loose)
    testing.expect(t,le==.None && lacking==0,"what the head reaches is whole on the server")
    m,me=remote.head_set(&a.l,org,repo,kept)
    testing.expect(t,me==.None && m.held==kept,"the head moves back to what main names")
    swept=server_sweep(&sv,year)
    testing.expectf(t,swept.heads==1,"a head main reaches already ends: %v",swept)
    refs,_,_:=remote.refs_read(&a.l,org,repo)
    testing.expect(t,len(refs.heads)==0 && len(refs.bookmarks)==1,"main stays")
    lacking,le=kai.history_lacking(server_store(&sv,org,repo),nil,loose)
    testing.expectf(t,le==.None && lacking>0,"what no ref reaches left the disk: %v, %d objects lacking",swept,lacking)
    lacking,le=kai.history_lacking(server_store(&sv,org,repo),nil,kept)
    testing.expect(t,le==.None && lacking==0,"what main reaches is whole on the server")

    keys:[4]store.Hash
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    for &key,i in keys {
        key=store.address_of_bytes({u8(i)})
        output,_:=store.put(&a.s,transmute([]u8)noise_text(512<<10,u8(10+i)))
        store.commit(&a.s)
        clear(&chunks)
        kai.object_chunks(&a.s,output,kai.scratch_make(),nil,&chunks)
        testing.expect_value(t,remote.put(&a.l,&a.s,org,kai.CACHE,chunks[:]),kai.Error.None)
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
    // Its head ends once the device left the org long enough ago.
    secret,_:=remote.invite_make(&a.l,org,.Admin,"bo",3600)
    other:remote.Session
    if testing.expect_value(t,remote.session_open(&other,test_server(&sv),kai.identity_make()),kai.Error.None) {
        _,re:=remote.invite_redeem(&other,org,secret,"bo","laptop")
        testing.expect_value(t,re,kai.Error.None)
        testing.expect_value(t,remote.member_remove(&other,org,a.identity.key),kai.Error.None)
        remote.session_close(&other)
    }
    device_close(&a)
    server_stop(&sv)
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    later:=time.time_add(time.now(),(DEPARTED_DAYS+1)*24*time.Hour)
    swept:=server_sweep(&sv,later)
    testing.expectf(t,swept.stores==1 && swept.heads==1,"an org no request opened is swept and retires the departed head: %v",swept)
    swept=server_sweep(&sv,later)
    lacking,le:=kai.history_lacking(server_store(&sv,org,repo),nil,loose)
    testing.expectf(t,le==.None && lacking>0,"what only the ended head reached leaves at the next sweep: %v, %d objects lacking",swept,lacking)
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
    testing.expect_value(t,remote.fetch_files(&b.l,&b.s,org,repo,main),kai.Error.None)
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
    testing.expect_value(t,remote.get(&x,&d.s,org,repo,asked,&none),kai.Error.None)
    testing.expect_value(t,len(none),0)
    here:=0
    for address in asked {here+=int(store.chunk_here(&d.s,address))}
    testing.expect_value(t,here,len(asked))
    testing.expect_value(t,sync.atomic_load(&seeder.counts.sent),i64(len(asked)))
    other,_:=store.put(&a.s,transmute([]u8)noise_text(1000,9))
    store.commit(&a.s)
    testing.expect_value(t,remote.get(&x,&d.s,org,repo,{other,chunks[100]},&none),kai.Error.None)
    testing.expect(t,len(none)==1 && none[0]==other,"a chunk of another thing in the member's store is lacked")
    testing.expect(t,!store.chunk_here(&d.s,other) && store.chunk_here(&d.s,chunks[100]),"and never sent")
    // Asked of another org, or of another repository, the member ends the meeting.
    testing.expect_value(t,remote.get(&x,&d.s,kai.random_id(kai.Org_Id),repo,chunks[101:102],&none),kai.Error.Unreachable)
    remote.session_close(&x)
    source,named=sources_wait(t,&d,org,repo,main)
    if !named || !testing.expect_value(t,remote.source_open(&x,&d.l,source),kai.Error.None) {return}
    testing.expect_value(t,remote.get(&x,&d.s,org,kai.random_id(kai.Repo_Id),chunks[101:102],&none),kai.Error.Unreachable)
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
    testing.expect_value(t,remote.fetch_files(&e.l,&e.s,org,repo,main),kai.Error.None)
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

// Each repository of an org has its own store: who reads one is served
// nothing of another, by its revisions or by its chunks, through the one it
// reads or by naming the other; a member reads each from its own.
@(test)
a_chunk_of_one_repository_is_not_served_through_another :: proc(t:^testing.T) {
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
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=public,name="kit",access=.Public}),kai.Error.None)
    hidden:=change_of(t,&a.s,&a.identity,{{"secret.bin",noise_text(600<<10,1)}})
    shown:=change_of(t,&a.s,&a.identity,{{"kit.bin",noise_text(600<<10,2)}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,private,hidden,nil),kai.Error.None)
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,public,shown,nil),kai.Error.None)
    m,me:=remote.bookmark_move(&a.l,org,public,"main",{},shown)
    testing.expect(t,me==.None && m.held==shown,"the public repository is published")
    testing.expect(t,store_exists(&sv,org,private) && store_exists(&sv,org,public) && org_store_root(&sv,org,private)!=org_store_root(&sv,org,public),"each is a store of its own")
    // The public repository reads whole.
    testing.expect_value(t,remote.pull_graph(&x.l,&x.s,org,public,shown,nil),kai.Error.None)
    testing.expect_value(t,remote.fetch_files(&x.l,&x.s,org,public,shown),kai.Error.None)
    lacking,le:=remote.files_lacking(&x.s,shown)
    testing.expect(t,le==.None && len(lacking)==0,"a reader takes the public repository whole")
    // Nothing of the private one through it, by its revision or by its chunks.
    testing.expect_value(t,remote.pull_graph(&x.l,&x.s,org,public,hidden,nil),kai.Error.Missing)
    chunks:=chunks_of(t,&a.s,hidden)
    none:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,remote.get(&x.l,&x.s,org,public,chunks,&none),kai.Error.None)
    testing.expect_value(t,len(none),len(chunks))
    said,se:=remote.missing(&x.l,org,public,chunks)
    testing.expect(t,se==.None && len(said)==len(chunks),"nor is it said to be on the server")
    // Nor by naming it, a repository the org does not list, or the org's cache.
    for repo in ([]kai.Repo_Id{private,kai.random_id(kai.Repo_Id),kai.CACHE}) {
        testing.expect(t,remote.pull_graph(&x.l,&x.s,org,repo,hidden,nil)!=.None)
        testing.expect_value(t,remote.get(&x.l,&x.s,org,repo,chunks,&none),kai.Error.Unauthorized)
        _,se=remote.missing(&x.l,org,repo,chunks)
        testing.expect_value(t,se,kai.Error.Unauthorized)
        testing.expect_value(t,remote.put(&x.l,&a.s,org,repo,chunks[:1]),kai.Error.Unauthorized)
    }
    for c in chunks {testing.expect(t,!store.chunk_here(&x.s,c),"no chunk of a private repository is sent")}
    // A member reads each repository from its own store, not from another's.
    clear(&none)
    testing.expect_value(t,remote.get(&a.l,&x.s,org,public,chunks,&none),kai.Error.None)
    testing.expect_value(t,len(none),len(chunks))
    clear(&none)
    testing.expect_value(t,remote.get(&a.l,&x.s,org,private,chunks,&none),kai.Error.None)
    testing.expect_value(t,len(none),0)
}

// A member of role None, as a device of no org, has no repository by
// default: it reads, writes, holds and hears of nothing but what is public,
// and learns of no other member.
@(test)
a_member_of_no_role_reads_nothing_it_was_not_given :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-none")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a,n:Device
    if !device_open(t,&a,&sv,folder,"a") || !device_open(t,&n,&sv,folder,"n") {return}
    defer device_close(&a)
    defer device_close(&n)
    org:=kai.random_id(kai.Org_Id)
    private:=kai.random_id(kai.Repo_Id)
    public:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=private,name="game"}),kai.Error.None)
    secret,ie:=remote.invite_make(&a.l,org,.None,"guest",3600)
    testing.expect_value(t,ie,kai.Error.None)
    role,re:=remote.invite_redeem(&n.l,org,secret,"guest","laptop")
    testing.expect(t,re==.None && role==.None,"an invite of no role admits a member of none")
    work:=change_of(t,&a.s,&a.identity,{{"secret.bin",noise_text(600<<10,1)}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,private,work,nil),kai.Error.None)
    m,me:=remote.bookmark_move(&a.l,org,private,"main",{},work)
    testing.expect(t,me==.None && m.held==work)
    chunks:=chunks_of(t,&a.s,work)
    none:=make([dynamic]store.Hash,context.temp_allocator)
    own:=change_of(t,&n.s,&n.identity,{{"a.txt","mine"}})
    found:[kai.SOURCES_MAX]remote.Source
    key:=store.address_of_bytes(transmute([]u8)string("key"))
    outputs:[1]store.Hash

    // The org shows it itself and no repository.
    o,_,oe:=remote.org_read(&n.l,org)
    testing.expect(t,oe==.None && len(o.repos)==0 && len(o.members)==1 && o.members[0].key==n.identity.key && o.members[0].role==.None,"a member of no role learns of itself alone")
    testing.expect_value(t,remote.watch(&n.l,org),kai.Error.None)
    _,_,refs_e:=remote.refs_read(&n.l,org,private)
    _,missing_e:=remote.missing(&n.l,org,private,chunks)
    _,head_e:=remote.head_set(&n.l,org,private,own)
    _,move_e:=remote.bookmark_move(&n.l,org,private,"main",work,own)
    _,drop_e:=remote.hold_drop(&n.l,org,private,{"a.txt"})
    _,sources_e:=remote.sources(&n.l,org,private,work,&found)
    _,cache_put_e:=remote.cache_put(&n.l,org,key,chunks[0])
    _,invite_e:=remote.invite_make(&n.l,org,.Reader,"friend",3600)
    tries:=[]struct {name:string,e:kai.Error} {
        {"reads its refs",refs_e},
        {"takes its history",remote.pull_graph(&n.l,&n.s,org,private,work,nil)},
        {"takes its chunks",remote.get(&n.l,&n.s,org,private,chunks,&none)},
        {"asks what the server holds",missing_e},
        {"sends it chunks",remote.put(&n.l,&n.s,org,private,chunks_of(t,&n.s,own))},
        {"pushes to it",remote.push_head(&n.l,&n.s,org,private,own,nil)},
        {"moves its head",head_e},
        {"moves its bookmark",move_e},
        {"takes a lock",remote.lock_set(&n.l,org,private,"a.txt",{})},
        {"drops a lock",drop_e},
        {"says it holds its files",remote.holds(&n.l,org,private,work)},
        {"asks who holds its files",sources_e},
        {"lists a repository",remote.repo_set(&n.l,org,{id=kai.random_id(kai.Repo_Id),name="mine"})},
        {"reads the cache",remote.cache_get(&n.l,org,{key},outputs[:])},
        {"fills the cache",remote.put(&n.l,&n.s,org,kai.CACHE,chunks_of(t,&n.s,own))},
        {"names an output",cache_put_e},
        {"invites",invite_e},
    }
    for x in tries {testing.expectf(t,x.e==.Unauthorized,"a member of no role %s: %v",x.name,x.e)}
    for c in chunks {testing.expect(t,!store.chunk_here(&n.s,c),"no chunk of the repository came")}
    refs,_,_:=remote.refs_read(&a.l,org,private)
    testing.expect(t,len(refs.heads)==1 && len(refs.holds)==0 && authority.refs_bookmark(&refs,"main")==work,"and it changed nothing")

    // It hears of the refs of what it reads alone: a public repository's, not the private one's.
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=public,name="kit",access=.Public}),kai.Error.None)
    event,ee:=remote.event_wait(&n.l,5*time.Second)
    testing.expect(t,ee==.None && event.kind==.Org,"it hears that the org changed")
    next:=change_of(t,&a.s,&a.identity,{{"secret.bin","two"}},{work})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,private,next,{work}),kai.Error.None)
    shown:=change_of(t,&a.s,&a.identity,{{"kit.txt","kit"}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,public,shown,nil),kai.Error.None)
    _,pe:=remote.bookmark_move(&a.l,org,public,"main",{},shown)
    testing.expect_value(t,pe,kai.Error.None)
    event,ee=remote.event_wait(&n.l,5*time.Second)
    testing.expectf(t,ee==.None && event.kind==.Refs && event.repo==public,"the first refs it hears of are the public repository's: %v %v",ee,event.kind)
    o,_,oe=remote.org_read(&n.l,org)
    testing.expect(t,oe==.None && len(o.repos)==1 && o.repos[0].id==public && len(o.members)==1)
    testing.expect_value(t,remote.pull_graph(&n.l,&n.s,org,public,shown,nil),kai.Error.None)
    testing.expect_value(t,remote.push_head(&n.l,&n.s,org,public,own,nil),kai.Error.Unauthorized)
    // Given the reader's role, it reads the org's repositories within ROLE_SECONDS.
    testing.expect_value(t,remote.member_set(&a.l,org,{key=n.identity.key,role=.Reader,name="guest",device="laptop"}),kai.Error.None)
    started:=time.tick_now()
    for {
        clear(&none)
        if remote.get(&n.l,&n.s,org,private,chunks,&none)==.None {break}
        if !testing.expect(t,time.tick_since(started)<(ROLE_SECONDS+3)*time.Second,"a role given holds within ROLE_SECONDS") {return}
        time.sleep(50*time.Millisecond)
    }
    testing.expect_value(t,len(none),0)
}

// A repository taken out of its org leaves nothing on the server, at once or
// at the next sweep, and one of its id listed again begins empty; what an org
// lists is never swept away.
@(test)
a_repository_removed_leaves_nothing_behind :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-remove")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a:Device
    if !device_open(t,&a,&sv,folder,"a") {return}
    defer device_close(&a)
    org:=kai.random_id(kai.Org_Id)
    repo,other,ghost:=kai.random_id(kai.Repo_Id),kai.random_id(kai.Repo_Id),kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    work:=change_of(t,&a.s,&a.identity,{{"a.bin",noise_text(600<<10,1)}})
    for id,k in ([]kai.Repo_Id{repo,other,ghost}) {
        testing.expect_value(t,remote.repo_set(&a.l,org,{id=id,name=fmt.tprintf("game %d",k)}),kai.Error.None)
        testing.expect_value(t,remote.push_head(&a.l,&a.s,org,id,work,nil),kai.Error.None)
        m,me:=remote.bookmark_move(&a.l,org,id,"main",{},work)
        testing.expect(t,me==.None && m.held==work)
    }
    testing.expect_value(t,remote.lock_set(&a.l,org,repo,"a.bin",address_in(&a.s,work,"a.bin")),kai.Error.None)
    chunks:=chunks_of(t,&a.s,work)
    kept,_:=authority.repos_kept(sv.backing,org)
    testing.expect_value(t,len(kept),3)

    testing.expect_value(t,remote.repo_remove(&a.l,org,repo),kai.Error.None)
    kept,_=authority.repos_kept(sv.backing,org)
    testing.expect(t,!store_exists(&sv,org,repo) && len(kept)==2 && !slice.contains(kept,repo),"its store and its documents left the server")
    _,me:=remote.missing(&a.l,org,repo,chunks)
    testing.expect_value(t,me,kai.Error.Unauthorized)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
    said,se:=remote.missing(&a.l,org,repo,chunks)
    testing.expect(t,se==.None && len(said)==len(chunks),"listed again, it holds no chunk")
    refs,_,re:=remote.refs_read(&a.l,org,repo)
    testing.expect(t,re==.None && len(refs.bookmarks)==0 && len(refs.heads)==0 && len(refs.holds)==0,"and no ref or hold")

    // A removal the server did not finish, a sweep does, with documents of
    // it left or only its store; what the org lists stays.
    testing.expect_value(t,authority.repo_remove(sv.backing,org,a.identity.key,ghost,time.time_to_unix_nano(time.now())),authority.Error.None)
    testing.expect(t,store_exists(&sv,org,ghost))
    bare:=kai.random_id(kai.Repo_Id)
    os.make_directory_all(fmt.tprintf("%s/packs",org_store_root(&sv,org,bare)))
    testing.expect(t,store_exists(&sv,org,bare) && !slice.contains(kept,bare))
    server_sweep(&sv)
    kept,_=authority.repos_kept(sv.backing,org)
    testing.expect(t,!store_exists(&sv,org,ghost) && !slice.contains(kept,ghost),"a sweep removes what is left of a repository no org lists")
    testing.expect(t,!store_exists(&sv,org,bare),"and a store no document is left of")
    lacking,he:=kai.history_lacking(server_store(&sv,org,other),nil,work)
    testing.expect(t,he==.None && lacking==0 && slice.contains(kept,other),"and a repository the org lists keeps all it has")
}

// The repositories of an org together, and its cache, hold what their quota
// lets them: what is written is counted as it comes, and a Put past the quota
// is refused Full, in whichever repository of the org it lands.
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
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    for target,space in ([2]kai.Repo_Id{repo,kai.CACHE}) {
        for size,k in ([2]int{256<<10,3<<20}) {
            output,_:=store.put(&a.s,transmute([]u8)noise_text(size,u8(10*space+k)))
            store.commit(&a.s)
            clear(&chunks)
            testing.expect_value(t,kai.object_chunks(&a.s,output,kai.scratch_make(),nil,&chunks),kai.Error.None)
            e:=remote.put(&a.l,&a.s,org,target,chunks[:])
            if k==0 {
                testing.expectf(t,e==.None,"space %d under its quota takes a put: %v",space,e)
            } else {
                testing.expectf(t,e!=.None && a.l.refusal==.Full,"space %d past its quota is full: %v %v",space,e,a.l.refusal)
            }
        }
    }
    // The quota is of the org's repositories together: two that each hold
    // less than it fill it, counted as it came and measured again.
    lab:=kai.random_id(kai.Org_Id)
    halves:=[2]kai.Repo_Id{kai.random_id(kai.Repo_Id),kai.random_id(kai.Repo_Id)}
    testing.expect_value(t,remote.org_create(&a.l,lab,"lab","ana","desk",{}),kai.Error.None)
    for half,k in halves {
        testing.expect_value(t,remote.repo_set(&a.l,lab,{id=half,name=fmt.tprintf("half %d",k)}),kai.Error.None)
        output,_:=store.put(&a.s,transmute([]u8)noise_text(700<<10,u8(40+k)))
        store.commit(&a.s)
        clear(&chunks)
        testing.expect_value(t,kai.object_chunks(&a.s,output,kai.scratch_make(),nil,&chunks),kai.Error.None)
        testing.expect_value(t,remote.put(&a.l,&a.s,lab,half,chunks[:]),kai.Error.None)
    }
    // Measured again with a repository of the org on its way out, and with
    // one whose packs do not read: neither makes room.
    unread:=kai.random_id(kai.Repo_Id)
    for measure in 0..<4 {
        sync.mutex_lock(&sv.lock)
        if measure>0 {sv.orgs[lab].measured={}}
        // What does not read leaves the last measure standing, however old.
        if measure==3 {sv.orgs[lab].measured[.Repos]=time.tick_add(time.tick_now(),-2*time.Minute)}
        if measure==2 {sv.orgs[lab].repos[halves[1]].closing=true}
        sync.mutex_unlock(&sv.lock)
        if measure==3 {
            testing.expect_value(t,remote.repo_set(&a.l,lab,{id=unread,name="unread"}),kai.Error.None)
            os.make_directory_all(org_store_root(&sv,lab,unread))
            testing.expect(t,os.write_entire_file(fmt.tprintf("%s/packs",org_store_root(&sv,lab,unread)),{1})==nil)
        }
        e:=remote.put(&a.l,&a.s,lab,halves[0],chunks[:1])
        testing.expectf(t,e!=.None && a.l.refusal==.Full,"measure %d: a repository of an org whose repositories fill its quota is full: %v %v",measure,e,a.l.refusal)
        sync.mutex_lock(&sv.lock)
        if measure==2 {sv.orgs[lab].repos[halves[1]].closing=false}
        sync.mutex_unlock(&sv.lock)
    }
    // An org never measured whose packs do not read takes nothing either.
    blind:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&a.l,blind,"blind","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,blind,{id=unread,name="unread"}),kai.Error.None)
    os.make_directory_all(org_store_root(&sv,blind,unread))
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/packs",org_store_root(&sv,blind,unread)),{1})==nil)
    e:=remote.put(&a.l,&a.s,blind,unread,chunks[:1])
    testing.expectf(t,e!=.None && a.l.refusal==.Failed,"what an org holds is not known: %v %v",e,a.l.refusal)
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

// One removal of a repository at a time: of those that ask at once while a
// request holds it, one removes it when the request ends and the others leave
// at once; nothing takes it meanwhile.
@(test)
a_repository_is_removed_by_one_of_those_that_ask :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-drop-twice")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a:Device
    if !device_open(t,&a,&sv,folder,"a") {return}
    defer device_close(&a)
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    work:=change_of(t,&a.s,&a.identity,{{"a.txt","one"}})
    Drop :: struct {sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id,go:^bool,ended,removed:bool}
    ended :: proc(drops:[]Drop) -> (n:int) {
        for &d in drops {n+=int(sync.atomic_load(&d.ended))}
        return
    }
    for round in 0..<25 {
        testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
        testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,work,nil),kai.Error.None)
        // A request in flight, and the org lists the repository no more.
        k,_:=store_take(&sv,org,repo)
        if !testing.expect(t,k!=nil) {return}
        testing.expect_value(t,authority.repo_remove(sv.backing,org,a.identity.key,repo,time.time_to_unix_nano(time.now())),authority.Error.None)
        go:bool
        drops:[6]Drop
        threads:[6]^thread.Thread
        for &d,i in drops {
            d={sv=&sv,org=org,repo=repo,go=&go}
            threads[i]=thread.create_and_start_with_poly_data(&d,proc(d:^Drop) {
                defer kai.thread_end()
                for !sync.atomic_load(d.go) {}
                d.removed=repo_drop(d.sv,d.org,d.repo)
                sync.atomic_store(&d.ended,true)
            })
        }
        sync.atomic_store(&go,true)
        started:=time.tick_now()
        for ended(drops[:])<len(drops)-1 && time.tick_since(started)<5*time.Second {time.sleep(time.Millisecond)}
        if !testing.expectf(t,ended(drops[:])==len(drops)-1,"round %d: all but one left at once, %d did",round,ended(drops[:])) {
            // Let go of nothing: those that wait hold what the others freed.
            return
        }
        _,refusal:=store_take(&sv,org,repo)
        testing.expect_value(t,refusal,kai.Refusal.Busy)
        testing.expect(t,store_exists(&sv,org,repo),"what a request holds is not removed under it")
        store_done(&sv,k)
        removed:=0
        for th,i in threads {
            thread.join(th)
            thread.destroy(th)
            removed+=int(drops[i].removed)
        }
        testing.expect_value(t,removed,1)
        testing.expect(t,!store_exists(&sv,org,repo),"its store left the server")
        sync.mutex_lock(&sv.lock)
        testing.expect_value(t,len(sv.orgs[org].repos),0)
        sync.mutex_unlock(&sv.lock)
    }
}

// A repository removed and listed again while requests of it come: each is
// answered or refused, none ends its connection, and what the server held of
// the repository between two listings is let go.
@(test)
a_removal_races_requests_and_each_is_answered :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-drop-race")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a:Device
    if !device_open(t,&a,&sv,folder,"a") {return}
    defer device_close(&a)
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    work:=change_of(t,&a.s,&a.identity,{{"a.bin",noise_text(200<<10,1)}})
    Asker :: struct {l:remote.Session,s:store.Store,org:kai.Org_Id,repo:kai.Repo_Id,chunks:[]store.Hash,stop:bool,asked:int}
    askers:[3]Asker
    threads:[3]^thread.Thread
    chunks:=chunks_of(t,&a.s,work)
    for &x,i in askers {
        x.org,x.repo,x.chunks=org,repo,chunks
        e:store.Error
        x.s,e=store.open(fmt.tprintf("%s/asker%d",folder,i))
        if !testing.expect_value(t,e,store.Error.None) || !testing.expect_value(t,remote.session_open(&x.l,test_server(&sv),a.identity),kai.Error.None) {return}
        threads[i]=thread.create_and_start_with_poly_data(&x,proc(x:^Asker) {
            defer kai.thread_end()
            got:=make([dynamic]store.Hash)
            defer delete(got)
            for !sync.atomic_load(&x.stop) {
                clear(&got)
                remote.missing(&x.l,x.org,x.repo,x.chunks)
                remote.get(&x.l,&x.s,x.org,x.repo,x.chunks[:1],&got)
                x.asked+=1
                free_all(context.temp_allocator)
            }
        })
    }
    for round in 0..<12 {
        testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
        testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,work,nil),kai.Error.None)
        testing.expect_value(t,remote.repo_remove(&a.l,org,repo),kai.Error.None)
        testing.expectf(t,!store_exists(&sv,org,repo),"round %d: its store left the server",round)
    }
    for &x,i in askers {
        sync.atomic_store(&x.stop,true)
        thread.join(threads[i])
        thread.destroy(threads[i])
        _,_,oe:=remote.org_read(&x.l,org)
        testing.expectf(t,oe==.None && x.asked>0,"asker %d was answered every time, and its connection stands: %d asked, %v",i,x.asked,oe)
        remote.session_close(&x.l)
        store.close(&x.s)
    }
    sync.mutex_lock(&sv.lock)
    testing.expect_value(t,len(sv.orgs[org].repos),0)
    sync.mutex_unlock(&sv.lock)
}

// A change to a repository that the org refuses disturbs nothing of it: a
// request of it in flight goes on, others are served meanwhile, and what was
// held of a repository that came to be listed nowhere, or whose store does
// not open, is let go.
@(test)
a_refused_change_to_a_repository_disturbs_none_of_it :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-refused-set")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a,b:Device
    if !device_open(t,&a,&sv,folder,"a") || !device_open(t,&b,&sv,folder,"b") {return}
    defer device_close(&a)
    defer device_close(&b)
    org:=kai.random_id(kai.Org_Id)
    repo,kit,stray,broken:=kai.random_id(kai.Repo_Id),kai.random_id(kai.Repo_Id),kai.random_id(kai.Repo_Id),kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=kit,name="kit"}),kai.Error.None)
    secret,_:=remote.invite_make(&a.l,org,.Writer,"bo",3600)
    _,re:=remote.invite_redeem(&b.l,org,secret,"bo","laptop")
    testing.expect_value(t,re,kai.Error.None)
    work:=change_of(t,&a.s,&a.identity,{{"a.txt","one"}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,work,nil),kai.Error.None)
    chunks:=chunks_of(t,&a.s,work)
    // A request of the repository in flight while the name of another is asked for it.
    k,_:=store_take(&sv,org,repo)
    if !testing.expect(t,k!=nil) {return}
    Ask :: struct {l:^remote.Session,org:kai.Org_Id,repo:kai.Repo_Id,e:kai.Error,ended:bool}
    ask:=Ask{l=&a.l,org=org,repo=repo}
    run:=thread.create_and_start_with_poly_data(&ask,proc(x:^Ask) {
        defer kai.thread_end()
        x.e=remote.repo_set(x.l,x.org,{id=x.repo,name="kit"})
        sync.atomic_store(&x.ended,true)
    })
    started:=time.tick_now()
    for !sync.atomic_load(&ask.ended) && time.tick_since(started)<3*time.Second {time.sleep(5*time.Millisecond)}
    testing.expect(t,sync.atomic_load(&ask.ended),"it is refused while a request holds the repository")
    lacking,me:=remote.missing(&b.l,org,repo,chunks)
    testing.expectf(t,me==.None && len(lacking)==0,"another request of it is served meanwhile: %v %v",me,b.l.refusal)
    store_done(&sv,k)
    thread.join(run)
    thread.destroy(run)
    testing.expect(t,ask.e==.Invalid_Argument && a.l.refusal==.Exists,"the name is another repository's")
    testing.expect(t,store_exists(&sv,org,repo),"and the repository keeps all it has")
    // A repository that came to be listed nowhere, and one whose store does not open.
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=stray,name="KIT"}),kai.Error.Invalid_Argument)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=broken,name="broken"}),kai.Error.None)
    root:=org_store_root(&sv,org,broken)
    os.make_directory_all(root[:strings.last_index_byte(root,'/')])
    testing.expect(t,os.write_entire_file(root,transmute([]u8)string("no folder"))==nil)
    _,refusal:=store_take(&sv,org,broken)
    testing.expect_value(t,refusal,kai.Refusal.Failed)
    sync.mutex_lock(&sv.lock)
    _,held_stray:=sv.orgs[org].repos[stray]
    _,held_broken:=sv.orgs[org].repos[broken]
    sync.mutex_unlock(&sv.lock)
    testing.expect(t,!held_stray && !held_broken,"nothing is held of either")
    os.remove(root)
}

// Who was removed from an org hears no more of it on the connection that
// watched it, and a member of no role, who is shown no other member, sends
// none a note and is sent none.
@(test)
an_org_tells_its_members_alone :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-told")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a,b,n:Device
    if !device_open(t,&a,&sv,folder,"a") || !device_open(t,&b,&sv,folder,"b") || !device_open(t,&n,&sv,folder,"n") {return}
    defer device_close(&a)
    defer device_close(&b)
    defer device_close(&n)
    org:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    for x in ([]struct {d:^Device,role:kai.Role} {{&b,.Writer},{&n,.None}}) {
        secret,_:=remote.invite_make(&a.l,org,x.role,"guest",3600)
        _,re:=remote.invite_redeem(&x.d.l,org,secret,"guest","laptop")
        testing.expect_value(t,re,kai.Error.None)
    }
    w:remote.Session
    if !testing.expect_value(t,remote.session_open(&w,test_server(&sv),b.identity),kai.Error.None) {return}
    defer remote.session_close(&w)
    testing.expect_value(t,remote.watch(&w,org),kai.Error.None)
    testing.expect_value(t,remote.watch(&n.l,org),kai.Error.None)
    hello:=transmute([]u8)string("hello")
    delivered,ne:=remote.note(&a.l,org,b.identity.key,hello)
    testing.expect(t,ne==.None && delivered==1,"a member sends another a note")
    event,ee:=remote.event_wait(&w,5*time.Second)
    testing.expect(t,ee==.None && event.kind==.Note && event.from==a.identity.key)
    _,ne=remote.note(&n.l,org,a.identity.key,hello)
    testing.expect_value(t,ne,kai.Error.Unauthorized)
    _,ne=remote.note(&a.l,org,n.identity.key,hello)
    testing.expect_value(t,ne,kai.Error.Unauthorized)
    // Removed, it is told neither that it was nor what moves after.
    testing.expect_value(t,remote.member_remove(&a.l,org,b.identity.key),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=kai.random_id(kai.Repo_Id),name="game"}),kai.Error.None)
    event,ee=remote.event_wait(&w,300*time.Millisecond)
    testing.expectf(t,ee==.None && event.kind==.None,"who was removed hears nothing more: %v %v",ee,event.kind)
    for _ in 0..<2 {
        event,ee=remote.event_wait(&n.l,5*time.Second)
        testing.expectf(t,ee==.None && event.kind==.Org,"a member is told the org moved: %v %v",ee,event.kind)
    }
}

// The devices that are members of no org hold few seats together and fewer
// from one address, whatever they ask, and members connect all the same; one
// that joins an org or bears a token of one holds a member's seat from then
// on, and leaves a guest's to the next.
@(test)
a_stranger_cannot_take_the_seats_of_members :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-guests")
    // What the server answers a device of no org that it admitted: the org is none it may see.
    admitted :: proc(l:^remote.Session,org:kai.Org_Id) -> bool {
        _,_,e:=remote.org_read(l,org)
        return e==.Missing
    }
    guests_held :: proc(sv:^Server) -> (n:int) {
        sync.mutex_lock(&sv.lock)
        defer sync.mutex_unlock(&sv.lock)
        for x in sv.slots {n+=int(x.open && x.guest)}
        return
    }
    for cs in ([]struct {guests,near,seats:int} {{8,3,3},{2,8,2}}) {
        sv:Server
        if !test_start(t,&sv,folder,{guests=cs.guests,guests_per_address=cs.near}) {return}
        defer server_stop(&sv)
        a:Device
        if !device_open(t,&a,&sv,fmt.tprintf("%s/%d",folder,cs.guests),"a") {return}
        defer device_close(&a)
        org:=kai.random_id(kai.Org_Id)
        repo:=kai.random_id(kai.Repo_Id)
        testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",sv.operator),kai.Error.None)
        testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
        strangers:[12]remote.Session
        defer for &l in strangers {remote.session_close(&l)}
        seated:=0
        for &l in strangers[:8] {
            if remote.session_open(&l,test_server(&sv),kai.identity_make())==.None && admitted(&l,org) {seated+=1}
        }
        testing.expectf(t,seated==cs.seats && guests_held(&sv)==cs.seats,"%d strangers hold a seat, of %d: %d do",seated,cs.seats,guests_held(&sv))
        // Members take theirs as if no stranger had come.
        mine:[CONNECTIONS_PER_KEY-1]remote.Session
        for &l,i in mine {
            testing.expect_value(t,remote.session_open(&l,test_server(&sv),a.identity),kai.Error.None)
            _,_,e:=remote.org_read(&l,org)
            testing.expectf(t,e==.None,"connection %d of a member is served: %v",i,e)
        }
        for &l in mine {remote.session_close(&l)}
        if cs.near>cs.seats {continue}
        // One that redeems an invite, and one that bears a token, are guests no more.
        secret,_:=remote.invite_make(&a.l,org,.Reader,"guest",3600)
        _,re:=remote.invite_redeem(&strangers[0],org,secret,"guest","laptop")
        testing.expect_value(t,re,kai.Error.None)
        token,te:=remote.token_make(&a.l,org,{.Read},"ci",3600)
        testing.expect_value(t,te,kai.Error.None)
        _,ue:=remote.token_use(&strangers[1],org,token)
        testing.expect_value(t,ue,kai.Error.None)
        testing.expect_value(t,guests_held(&sv),cs.seats-2)
        _,_,oe:=remote.org_read(&strangers[0],org)
        testing.expect_value(t,oe,kai.Error.None)
        _,_,fe:=remote.refs_read(&strangers[1],org,repo)
        testing.expect_value(t,fe,kai.Error.None)
        for &l,i in strangers[8:] {
            testing.expect_value(t,remote.session_open(&l,test_server(&sv),kai.identity_make()),kai.Error.None)
            testing.expectf(t,admitted(&l,org)==(i<2),"stranger %d after two left their seats",i)
        }
    }
}

// What the server keeps for a guest is small until it is asked for more: the
// bytes a connection sends from and takes chunks with are made when it does.
@(test)
a_connection_keeps_what_it_uses :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-lazy")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a:Device
    if !device_open(t,&a,&sv,folder,"a") {return}
    defer device_close(&a)
    held :: proc(sv:^Server,key:kai.Key) -> (bytes:int) {
        sync.mutex_lock(&sv.lock)
        defer sync.mutex_unlock(&sv.lock)
        for x in sv.slots {
            if x.open && x.c!=nil && x.c.peer==key {bytes+=len(x.c.plain)+len(x.c.out)}
        }
        return
    }
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    _,_,e:=remote.org_read(&a.l,org)
    testing.expect_value(t,e,kai.Error.Missing)
    testing.expect(t,held(&sv,a.identity.key)<=2*kai.SEND_MIN+64,"a guest that asked little is kept little for")
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
    // A member's frames are as long as the wire lets them: a push goes whole, and comes back.
    work:=change_of(t,&a.s,&a.identity,{{"a.bin",noise_text(3<<20,1)}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,work,nil),kai.Error.None)
    b:Device
    if !device_open(t,&b,&sv,folder,"b") {return}
    defer device_close(&b)
    secret,_:=remote.invite_make(&a.l,org,.Reader,"bo",3600)
    _,re:=remote.invite_redeem(&b.l,org,secret,"bo","laptop")
    testing.expect_value(t,re,kai.Error.None)
    testing.expect_value(t,remote.pull_graph(&b.l,&b.s,org,repo,work,nil),kai.Error.None)
    lacking:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,remote.get(&b.l,&b.s,org,repo,chunks_of(t,&a.s,work),&lacking),kai.Error.None)
    testing.expect_value(t,len(lacking),0)
    // A guest that sends what only a member may is let go.
    stranger:remote.Session
    if !testing.expect_value(t,remote.session_open(&stranger,test_server(&sv),kai.identity_make()),kai.Error.None) {return}
    defer remote.session_close(&stranger)
    long:=make([]u8,GUEST_FRAME+1,context.temp_allocator)
    testing.expect(t,kai.conn_send(stranger.c,.Put,long))
    _,_,se:=remote.org_read(&stranger,org)
    testing.expect_value(t,se,kai.Error.Unreachable)
}

// A push that does not fit what the org's quota leaves is refused on the
// machine, with nothing sent; one that fits goes, and the server refuses at
// its Put_End what came all the same.
@(test)
a_push_over_the_quota_is_refused_before_it_uploads :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-quota-early")
    sv:Server
    if !test_start(t,&sv,folder,{open=true,quota=1<<20}) {return}
    defer server_stop(&sv)
    a,r:Device
    if !device_open(t,&a,&sv,folder,"a") || !device_open(t,&r,&sv,folder,"r") {return}
    defer device_close(&a)
    defer device_close(&r)
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
    secret,_:=remote.invite_make(&a.l,org,.Reader,"ro",3600)
    _,re:=remote.invite_redeem(&r.l,org,secret,"ro","laptop")
    testing.expect_value(t,re,kai.Error.None)
    small:=change_of(t,&a.s,&a.identity,{{"small.bin",noise_text(200<<10,1)}})
    large:=change_of(t,&a.s,&a.identity,{{"large.bin",noise_text(3<<20,2)}})
    counted:remote.Progress
    a.l.progress=&counted
    e:=remote.push_head(&a.l,&a.s,org,repo,large,nil)
    testing.expectf(t,e==.No_Space && a.l.refusal==.Full && strings.contains(a.l.why,"left on the server"),"a push past the quota is refused: %v %v %s",e,a.l.refusal,a.l.why)
    testing.expect_value(t,counted.total,0)
    testing.expect_value(t,counted.chunks,0)
    chunks:=chunks_of(t,&a.s,large)
    kept:=0
    if s:=server_store(&sv,org,repo);s!=nil {
        for c in chunks {kept+=int(store.chunk_here(s,c))}
    }
    testing.expect_value(t,kept,0)
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,small,nil),kai.Error.None)
    // Who asks is told what is left; whether it may write is its Put's to say.
    _,me:=remote.missing(&a.l,org,repo,chunks[:1])
    testing.expectf(t,me==.None && a.l.room>0 && a.l.room<1<<20,"what is left is said: %d",a.l.room)
    own:=change_of(t,&r.s,&r.identity,{{"r.txt","mine"}})
    testing.expect_value(t,remote.push_head(&r.l,&r.s,org,repo,own,nil),kai.Error.Unauthorized)
    // The server stands behind it: the same chunks, sent all the same, are refused at their end.
    e=remote.put(&a.l,&a.s,org,repo,chunks)
    testing.expectf(t,e==.No_Space && a.l.refusal==.Full,"what came all the same is refused: %v %v",e,a.l.refusal)
}

// What a machine is told a store lacks is the room it has, then addresses:
// an answer that is not is the end of its session.
@(test)
a_hostile_answer_to_what_is_missing_ends_the_session :: proc(t:^testing.T) {
    Fake :: struct {listener:net.TCP_Socket,identity:kai.Identity,answers:[][]u8}
    address:=store.address_of_bytes({1})
    room:[8]u8={0,0,16,0,0,0,0,0}
    answers:=[][]u8{
        {},
        room[:7],
        slice.concatenate([][]u8{room[:],{2,0},address[:]},context.temp_allocator),
        slice.concatenate([][]u8{room[:],{1,0},address[:],{9}},context.temp_allocator),
        slice.concatenate([][]u8{{1,0},address[:]},context.temp_allocator),
    }
    listener,le:=net.listen_tcp({net.IP4_Loopback,0})
    if !testing.expect(t,le==nil,"listens") {return}
    defer net.close(listener)
    bound,_:=net.bound_endpoint(listener)
    fake:=Fake{listener,kai.identity_make(),answers}
    run:=thread.create_and_start_with_poly_data(&fake,proc(f:^Fake) {
        defer kai.thread_end()
        buffer:=make([]u8,kai.FRAME_MAX+kai.NOISE_TAG)
        defer delete(buffer)
        for answer in f.answers {
            socket,remote,e:=net.accept_tcp(f.listener)
            if e!=nil {return}
            c,ce:=kai.conn_accept(socket,remote,f.identity)
            if ce!=.None {
                net.close(socket)
                continue
            }
            if _,body,ok:=kai.conn_receive(c,buffer);ok && len(body)>=4 {kai.conn_send(c,.Ok,body[:4],answer)}
            // Until the machine hung up, so what was sent is read.
            kai.conn_receive(c,buffer)
            kai.conn_free(c)
        }
    })
    for answer,i in answers {
        l:remote.Session
        if !testing.expect_value(t,remote.session_open(&l,kai.server_text(fmt.tprintf("127.0.0.1:%d",bound.port),fake.identity.key),kai.identity_make()),kai.Error.None) {break}
        _,e:=remote.missing(&l,kai.random_id(kai.Org_Id),kai.random_id(kai.Repo_Id),{address})
        testing.expectf(t,e==.Corrupt,"answer %d (%d bytes): %v",i,len(answer),e)
        remote.session_close(&l)
    }
    thread.join(run)
    thread.destroy(run)
}

// The heads of a device that left its org stay for DEPARTED_DAYS, so what
// only they reach is kept that long; a member's stay whatever their age, and
// a device that is a member again is none that left.
@(test)
departed_member_heads_survive_30_days :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-departed")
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
    mine:=change_of(t,&a.s,&a.identity,{{"mine.bin",noise_text(300<<10,1)}})
    theirs:=change_of(t,&b.s,&b.identity,{{"theirs.bin",noise_text(300<<10,2)}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,mine,nil),kai.Error.None)
    testing.expect_value(t,remote.push_head(&b.l,&b.s,org,repo,theirs,nil),kai.Error.None)
    testing.expect_value(t,remote.member_remove(&a.l,org,b.identity.key),kai.Error.None)
    o,oe:=authority.org_read(sv.backing,org)
    testing.expect(t,oe==.None && len(o.departed)==1 && o.departed[0].key==b.identity.key && o.departed[0].left_at>0,"the org records who left and when")
    day:=24*time.Hour
    heads :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id) -> int {
        refs,_:=authority.refs_read(sv.backing,org,repo,{},true)
        return len(refs.heads)
    }
    for days in ([]time.Duration{0,DEPARTED_DAYS-1}) {
        swept:=server_sweep(&sv,time.time_add(time.now(),days*day))
        testing.expectf(t,swept.heads==0 && heads(&sv,org,repo)==2,"%d days after it left, its head stays: %v",days,swept)
        lacking,le:=kai.history_lacking(server_store(&sv,org,repo),nil,theirs)
        testing.expect(t,le==.None && lacking==0,"and what it reaches is whole on the server")
    }
    swept:=server_sweep(&sv,time.time_add(time.now(),(DEPARTED_DAYS+1)*day))
    testing.expectf(t,swept.heads==1 && heads(&sv,org,repo)==1,"past its days the head of who left ends: %v",swept)
    swept=server_sweep(&sv,time.time_add(time.now(),4000*day))
    testing.expectf(t,swept.heads==0 && heads(&sv,org,repo)==1,"a member's head stays whatever its age: %v",swept)
    // Back in the org, it is none that left.
    secret,_=remote.invite_make(&a.l,org,.Writer,"bo",3600)
    _,re=remote.invite_redeem(&b.l,org,secret,"bo","laptop")
    testing.expect_value(t,re,kai.Error.None)
    o,oe=authority.org_read(sv.backing,org)
    testing.expect(t,oe==.None && len(o.departed)==0 && len(o.members)==2)
    testing.expect_value(t,remote.push_head(&b.l,&b.s,org,repo,theirs,nil),kai.Error.None)
    swept=server_sweep(&sv,time.time_add(time.now(),4000*day))
    testing.expectf(t,swept.heads==0 && heads(&sv,org,repo)==2,"and its head is a member's again: %v",swept)
}

// A server that stops lets an upload under way reach its Put_End and keeps
// what it answered for, ends what asks nothing at once and admits nobody
// more; an upload that does not end is cut when its time is up.
@(test)
a_stop_during_an_upload_loses_nothing_it_answered_for :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-stop")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    a,idle:Device
    if !device_open(t,&a,&sv,folder,"a") || !device_open(t,&idle,&sv,folder,"idle") {
        server_stop(&sv)
        return
    }
    defer device_close(&a)
    defer device_close(&idle)
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="game"}),kai.Error.None)
    // A Put of one chunk: its id, org and repository, then the chunk as it is.
    put :: proc(org:kai.Org_Id,repo:kai.Repo_Id,bytes:[]u8) -> []u8 {
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,u32le(1))
        kai.write_value(&w,org)
        kai.write_value(&w,repo)
        kai.write_value(&w,u16le(1))
        kai.write_value(&w,store.address_of_bytes(bytes))
        kai.write_value(&w,u8(store.CODEC_NONE))
        kai.write_value(&w,u32le(len(bytes)))
        kai.write_value(&w,u32le(len(bytes)))
        kai.write_bytes(&w,bytes)
        return w.data[:]
    }
    taken :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id,address:store.Hash) -> bool {
        for started:=time.tick_now();time.tick_since(started)<5*time.Second; {
            if s:=server_store(sv,org,repo);s!=nil && store.chunk_here(s,address) {return true}
            time.sleep(5*time.Millisecond)
        }
        return false
    }
    Stopper :: struct {sv:^Server,ended:bool}
    stopping :: proc(st:^Stopper) -> ^thread.Thread {
        return thread.create_and_start_with_poly_data(st,proc(st:^Stopper) {
            defer kai.thread_end()
            server_stop(st.sv)
            sync.atomic_store(&st.ended,true)
        })
    }
    first:=transmute([]u8)string("the first chunk of an upload the server is stopped under")
    second:=transmute([]u8)string("the chunk that follows it")
    where_:=kai.writer_make(context.temp_allocator)
    kai.write_value(&where_,org)
    kai.write_value(&where_,repo)
    testing.expect(t,kai.conn_send(a.l.c,.Put,put(org,repo,first)))
    testing.expect(t,taken(&sv,org,repo,store.address_of_bytes(first)),"the server took the first chunk")
    st:=Stopper{sv=&sv}
    began:=time.tick_now()
    run:=stopping(&st)
    // Longer than a connection takes to look at the stop.
    time.sleep(3*RECEIVE_SLICE)
    testing.expect(t,!sync.atomic_load(&st.ended),"the stop waits for the upload")
    _,_,ie:=remote.org_read(&idle.l,org)
    testing.expect_value(t,ie,kai.Error.Unreachable)
    late:remote.Session
    testing.expect(t,remote.session_open(&late,test_server(&sv),kai.identity_make(),within=300*time.Millisecond)!=.None,"nobody more is admitted")
    testing.expect(t,kai.conn_send(a.l.c,.Put,put(org,repo,second)))
    _,refusal,answered:=raw_ask(&a.l,.Put_End,where_.data[:])
    testing.expect(t,answered && refusal==.None,"the upload is answered for")
    thread.join(run)
    thread.destroy(run)
    testing.expectf(t,time.tick_since(began)<STOP_SECONDS*time.Second/2,"and the stop ends with it: %v",time.tick_since(began))
    // What was answered for is there when the server starts again.
    if !test_start(t,&sv,folder,{open=true,stop=300*time.Millisecond}) {return}
    s:=server_store(&sv,org,repo)
    testing.expect(t,s!=nil && store.chunk_has(s,store.address_of_bytes(first)) && store.chunk_has(s,store.address_of_bytes(second)),"both chunks are kept")
    // An upload that never ends is cut when the stop's time is up.
    b:Device
    if !device_open(t,&b,&sv,folder,"b") {
        server_stop(&sv)
        return
    }
    defer device_close(&b)
    third:=transmute([]u8)string("a chunk of an upload that never ends")
    other:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&b.l,other,"lab","bo","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&b.l,other,{id=repo,name="game"}),kai.Error.None)
    testing.expect(t,kai.conn_send(b.l.c,.Put,put(other,repo,third)))
    testing.expect(t,taken(&sv,other,repo,store.address_of_bytes(third)))
    began=time.tick_now()
    server_stop(&sv)
    waited:=time.tick_since(began)
    testing.expectf(t,waited>=300*time.Millisecond && waited<3*time.Second,"it is cut at its time: %v",waited)
}

// The roles a repository lists, as a document keeps them: sorted by key.
@(private="file")
roles_of :: proc(roles:..authority.Repo_Role) -> [dynamic]authority.Repo_Role {
    out:=make([dynamic]authority.Repo_Role,context.temp_allocator)
    append(&out,..roles)
    slice.sort_by(out[:],proc(a,b:authority.Repo_Role) -> bool {
        a,b:=a,b
        return bytes.compare(a.key[:],b.key[:])<0
    })
    return out
}

// A repository is for the org, for anyone to read, or for the members it
// lists, and a member has in it the role it lists whatever its role in the
// org: the server shows each device the repositories it reads and no other,
// with a refusal that does not tell one it does not read from one the org
// does not list; the org's cache is of who has a role in the org; and the
// server introduces to one another those that work in a repository, never
// who reads a public one as anyone does.
@(test)
a_member_reads_only_the_repositories_it_may :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-access")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a,w,n,s:Device
    if !device_open(t,&a,&sv,folder,"a") || !device_open(t,&w,&sv,folder,"w") || !device_open(t,&n,&sv,folder,"n") || !device_open(t,&s,&sv,folder,"s") {return}
    defer device_close(&a)
    defer device_close(&w)
    defer device_close(&n)
    defer device_close(&s)
    org:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    for x in ([]struct {d:^Device,role:kai.Role,name:string}{{&w,.Writer,"wes"},{&n,.None,"nia"}}) {
        secret,_:=remote.invite_make(&a.l,org,x.role,x.name,3600)
        _,re:=remote.invite_redeem(&x.d.l,org,secret,x.name,"laptop")
        testing.expect_value(t,re,kai.Error.None)
    }
    Repo :: enum {Game,Art,Kit,Vault}
    ids:[Repo]kai.Repo_Id
    heads:[Repo]kai.Revision
    for &id in ids {id=kai.random_id(kai.Repo_Id)}
    listed:=[Repo]authority.Repo{
        .Game={name="game",roles=roles_of({w.identity.key,.Reader})},
        .Art={name="art",access=.Listed,roles=roles_of({n.identity.key,.Writer})},
        .Kit={name="kit",access=.Public},
        .Vault={name="vault",access=.Listed},
    }
    for x,repo in listed {
        x:=x
        x.id=ids[repo]
        testing.expect_value(t,remote.repo_set(&a.l,org,x),kai.Error.None)
        heads[repo]=change_of(t,&a.s,&a.identity,{{"a.bin",noise_text(300<<10,u8(repo)+1)}})
        testing.expect_value(t,remote.push_head(&a.l,&a.s,org,ids[repo],heads[repo],nil),kai.Error.None)
    }
    // What each device is in each repository, and what the server says of
    // one it does not read: a member with a role in the org is told the same
    // of one the org lists and of one it does not, and so is any other.
    devices:=[]struct {name:string,d:^Device,roles:[Repo]kai.Role,hidden:kai.Error,members:int} {
        {"an admin",&a,{.Game=.Admin,.Art=.Admin,.Kit=.Admin,.Vault=.Admin},.None,3},
        {"a writer of the org",&w,{.Game=.Reader,.Art=.None,.Kit=.Writer,.Vault=.None},.Missing,3},
        {"a member of no role",&n,{.Game=.None,.Art=.Writer,.Kit=.Reader,.Vault=.None},.Unauthorized,2},
        {"a device of no org",&s,{.Game=.None,.Art=.None,.Kit=.Reader,.Vault=.None},.Unauthorized,0},
    }
    unlisted:=kai.random_id(kai.Repo_Id)
    for x in devices {
        d:=x.d
        o,_,oe:=remote.org_read(&d.l,org)
        testing.expectf(t,oe==.None && len(o.members)==x.members,"%s learns of %d members: %v %d",x.name,x.members,oe,len(o.members))
        own:=change_of(t,&d.s,&d.identity,{{"mine.txt",x.name}})
        _,_,ue:=remote.refs_read(&d.l,org,unlisted)
        for role,repo in x.roles {
            _,seen:=authority.org_repo(&o,ids[repo])
            testing.expectf(t,seen==(role>=.Reader),"%s sees %v in the org: %v",x.name,repo,seen)
            _,_,re:=remote.refs_read(&d.l,org,ids[repo])
            chunks:=chunks_of(t,&a.s,heads[repo])
            none:=make([dynamic]store.Hash,context.temp_allocator)
            ge:=remote.get(&d.l,&d.s,org,ids[repo],chunks,&none)
            pe:=remote.push_head(&d.l,&d.s,org,ids[repo],own,nil)
            if role>=.Reader {
                testing.expectf(t,re==.None && ge==.None && len(none)==0,"%s reads %v: %v %v",x.name,repo,re,ge)
            } else {
                testing.expectf(t,re==x.hidden && re==ue && ge!=.None,"%s is told of %v what it is told of a repository nobody listed: %v %v %v",x.name,repo,re,ue,ge)
                if d!=&a {testing.expectf(t,!store.chunk_here(&d.s,chunks[0]),"no chunk of %v came to %s",repo,x.name)}
            }
            testing.expectf(t,(pe==.None)==(role>=.Writer),"%s pushes to %v only as a writer of it: %v",x.name,repo,pe)
        }
    }
    // The cache is of who has a role in the org.
    key:=store.address_of_bytes(transmute([]u8)string("key"))
    outputs:[1]store.Hash
    testing.expect_value(t,remote.cache_get(&w.l,org,{key},outputs[:]),kai.Error.None)
    testing.expect_value(t,remote.cache_get(&n.l,org,{key},outputs[:]),kai.Error.Unauthorized)
    // Those that work in a repository meet: the member of no role the admin
    // in the repository that lists it, and nobody through one it reads as
    // anyone does.
    found:[kai.SOURCES_MAX]remote.Source
    for x in ([]^Device{&a,&w,&n}) {testing.expect_value(t,remote.watch(&x.l,org),kai.Error.None)}
    testing.expect_value(t,remote.holds(&a.l,org,ids[.Art],heads[.Art]),kai.Error.None)
    testing.expect_value(t,remote.holds(&n.l,org,ids[.Art],heads[.Art]),kai.Error.None)
    count,se:=remote.sources(&n.l,org,ids[.Art],heads[.Art],&found)
    testing.expectf(t,se==.None && count==1 && found[0].key==a.identity.key,"a member a repository lists meets who works in it: %v %d",se,count)
    testing.expect_value(t,remote.holds(&w.l,org,ids[.Kit],heads[.Kit]),kai.Error.None)
    testing.expect_value(t,remote.holds(&n.l,org,ids[.Kit],heads[.Kit]),kai.Error.Unauthorized)
    _,se=remote.sources(&n.l,org,ids[.Kit],heads[.Kit],&found)
    testing.expect_value(t,se,kai.Error.Unauthorized)
    _,se=remote.sources(&s.l,org,ids[.Kit],heads[.Kit],&found)
    testing.expect_value(t,se,kai.Error.Unauthorized)
    _,se=remote.sources(&w.l,org,ids[.Art],heads[.Art],&found)
    testing.expect_value(t,se,kai.Error.Missing)
    // A role taken back ends with the next thing asked.
    art:=listed[.Art]
    art.id,art.roles=ids[.Art],nil
    testing.expect_value(t,remote.repo_set(&a.l,org,art),kai.Error.None)
    _,_,re:=remote.refs_read(&n.l,org,ids[.Art])
    testing.expect_value(t,re,kai.Error.Unauthorized)
    _,se=remote.sources(&n.l,org,ids[.Art],heads[.Art],&found)
    testing.expect_value(t,se,kai.Error.Unauthorized)
    // Only an admin changes who a repository is for, and a role it lists is a member's.
    art.access=.Public
    testing.expect_value(t,remote.repo_set(&w.l,org,art),kai.Error.Unauthorized)
    art.access,art.roles=.Listed,roles_of({s.identity.key,.Reader})
    testing.expect_value(t,remote.repo_set(&a.l,org,art),kai.Error.Invalid_Argument)
}

// A watcher hears that the refs of a repository moved only when it reads
// that repository, by the roles as they stand when they move.
@(test)
watch_delivers_events_only_for_readable_repos :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-watch-access")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a,w,n:Device
    if !device_open(t,&a,&sv,folder,"a") || !device_open(t,&w,&sv,folder,"w") || !device_open(t,&n,&sv,folder,"n") {return}
    defer device_close(&a)
    defer device_close(&w)
    defer device_close(&n)
    org:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    for x in ([]struct {d:^Device,role:kai.Role,name:string}{{&w,.Writer,"wes"},{&n,.None,"nia"}}) {
        secret,_:=remote.invite_make(&a.l,org,x.role,x.name,3600)
        _,re:=remote.invite_redeem(&x.d.l,org,secret,x.name,"laptop")
        testing.expect_value(t,re,kai.Error.None)
    }
    game,art,vault:=kai.random_id(kai.Repo_Id),kai.random_id(kai.Repo_Id),kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=game,name="game"}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=art,name="art",access=.Listed,roles=roles_of({n.identity.key,.Reader})}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=vault,name="vault",access=.Listed}),kai.Error.None)
    testing.expect_value(t,remote.watch(&w.l,org),kai.Error.None)
    testing.expect_value(t,remote.watch(&n.l,org),kai.Error.None)
    moved:=0
    move :: proc(t:^testing.T,a:^Device,org:kai.Org_Id,repo:kai.Repo_Id,moved:^int) {
        moved^+=1
        head:=change_of(t,&a.s,&a.identity,{{"a.txt",fmt.tprintf("%d",moved^)}})
        testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,head,nil),kai.Error.None)
    }
    // The refs of each repository move once, the one nobody but an admin reads first.
    for repo in ([]kai.Repo_Id{vault,game,art}) {move(t,&a,org,repo,&moved)}
    event,e:=remote.event_wait(&w.l,5*time.Second)
    testing.expectf(t,e==.None && event.kind==.Refs && event.repo==game,"a writer of the org hears of the org's repository: %v %v",e,event.kind)
    event,e=remote.event_wait(&n.l,5*time.Second)
    testing.expectf(t,e==.None && event.kind==.Refs && event.repo==art,"a member of no role hears of the repository that lists it: %v %v",e,event.kind)
    for d in ([]^Device{&w,&n}) {
        event,e=remote.event_wait(&d.l,300*time.Millisecond)
        testing.expectf(t,e==.None && event.kind==.None,"and of no other: %v %v",e,event.kind)
    }
    // Listed there, the writer hears of it from then on; taken out, the other no longer does.
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=art,name="art",access=.Listed,roles=roles_of({w.identity.key,.Reader})}),kai.Error.None)
    for d in ([]^Device{&w,&n}) {
        event,e=remote.event_wait(&d.l,5*time.Second)
        testing.expectf(t,e==.None && event.kind==.Org,"each hears that the org changed: %v %v",e,event.kind)
    }
    move(t,&a,org,art,&moved)
    event,e=remote.event_wait(&w.l,5*time.Second)
    testing.expectf(t,e==.None && event.kind==.Refs && event.repo==art,"who a repository lists hears of it: %v %v",e,event.kind)
    event,e=remote.event_wait(&n.l,300*time.Millisecond)
    testing.expectf(t,e==.None && event.kind==.None,"who it lists no longer hears nothing of it: %v %v",e,event.kind)
}

// Who reads a public repository as anyone does (a device of no org, a member
// with no role in it) is given what was published and no more: its
// bookmarks and the history they reach. A device's head is its owner's
// backup of every commit, published or not: it is not shown, nor a hold or
// the journal, which name members, and no history is served but what a
// bookmark reaches, a change of a member's backup being to them one the
// server does not hold.
@(test)
a_public_repository_shows_what_was_published_and_no_more :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-published")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a,w,n,s:Device
    if !device_open(t,&a,&sv,folder,"a") || !device_open(t,&w,&sv,folder,"w") || !device_open(t,&n,&sv,folder,"n") || !device_open(t,&s,&sv,folder,"s") {return}
    defer device_close(&a)
    defer device_close(&w)
    defer device_close(&n)
    defer device_close(&s)
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    for x in ([]struct {d:^Device,role:kai.Role,name:string}{{&w,.Writer,"wes"},{&n,.None,"nia"}}) {
        secret,_:=remote.invite_make(&a.l,org,x.role,x.name,3600)
        _,re:=remote.invite_redeem(&x.d.l,org,secret,x.name,"laptop")
        testing.expect_value(t,re,kai.Error.None)
    }
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="kit",access=.Public}),kai.Error.None)
    main:=change_of(t,&a.s,&a.identity,{{"kit.txt","kit"}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,main,nil),kai.Error.None)
    m,me:=remote.bookmark_move(&a.l,org,repo,"main",{},main)
    testing.expect(t,me==.None && m.held==main)
    // A writer's backup is ahead of main, with a file nobody published, and it holds a lock.
    testing.expect_value(t,remote.pull_graph(&w.l,&w.s,org,repo,main,nil),kai.Error.None)
    work:=change_of(t,&w.s,&w.identity,{{"kit.txt","kit"},{"deploy.key",noise_text(200<<10,7)}},{main})
    testing.expect_value(t,remote.push_head(&w.l,&w.s,org,repo,work,{main}),kai.Error.None)
    testing.expect_value(t,remote.lock_set(&w.l,org,repo,"kit.txt",address_in(&w.s,main,"kit.txt")),kai.Error.None)
    unpublished:=chunks_of(t,&w.s,work)
    nowhere:=change_of(t,&a.s,&a.identity,{{"x.txt","never sent"}})
    for x in ([]struct {name:string,d:^Device}{{"a device of no org",&s},{"a member of no role",&n}}) {
        d:=x.d
        refs,_,re:=remote.refs_read(&d.l,org,repo)
        testing.expectf(t,re==.None && len(refs.bookmarks)==1 && refs.bookmarks[0].target==main,"%s reads the bookmarks: %v",x.name,re)
        testing.expectf(t,len(refs.heads)==0 && len(refs.holds)==0 && len(refs.moves)==0,"%s is shown no head, hold or move: %d %d %d",x.name,len(refs.heads),len(refs.holds),len(refs.moves))
        // What a bookmark reaches comes whole, and a walk from it reaches nothing of the backup.
        testing.expect_value(t,remote.pull_graph(&d.l,&d.s,org,repo,main,nil),kai.Error.None)
        _,ce:=kai.change_get(&d.s,main,context.temp_allocator)
        testing.expect_value(t,ce,kai.Error.None)
        // The backup's change is to it what a change the server never had is.
        hidden:=remote.pull_graph(&d.l,&d.s,org,repo,work,{main})
        testing.expectf(t,hidden==.Missing && hidden==remote.pull_graph(&d.l,&d.s,org,repo,nowhere,{main}),"%s takes no history a bookmark does not reach: %v",x.name,hidden)
        for c in unpublished {
            if !store.chunk_here(&a.s,c) {testing.expectf(t,!store.chunk_here(&d.s,c),"no chunk of the backup came to %s",x.name)}
        }
    }
    // Who works in the repository reads it whole, the backup too.
    refs,_,re:=remote.refs_read(&a.l,org,repo)
    testing.expect(t,re==.None && len(refs.heads)==2 && len(refs.holds)==1 && len(refs.moves)==1,"a member with a role reads heads, holds and the journal")
    testing.expect_value(t,remote.pull_graph(&a.l,&a.s,org,repo,work,{main}),kai.Error.None)
    // Published, it is anyone's.
    _,me=remote.bookmark_move(&w.l,org,repo,"main",main,work)
    testing.expect_value(t,me,kai.Error.None)
    testing.expect_value(t,remote.pull_graph(&s.l,&s.s,org,repo,work,{main}),kai.Error.None)
}

// A change of game whose tree mounts lib at old, pushed and published.
@(private="file")
mounting_of :: proc(t:^testing.T,d:^Device,org:kai.Org_Id,game,lib:kai.Repo_Id,old:kai.Revision,loc:=#caller_location) -> kai.Revision {
    entry,me:=kai.mount_put(&d.s,{lib,old})
    testing.expect_value(t,me,kai.Error.None,loc)
    address,_:=store.put(&d.s,transmute([]u8)string("the game\n"))
    files:=[]kai.File{{path="lib",kind=.Mount,address=entry.address},{path="main.txt",kind=.File,address=address,size=9}}
    tree,te:=kai.tree_build(&d.s,files)
    testing.expect_value(t,te,kai.Error.None,loc)
    c:=kai.Change{id=kai.random_id(kai.Change_Id),tree=tree,author=d.identity.key,created=1,written=1,description="mounts lib"}
    revision,ce:=kai.change_put(&d.s,&c,&d.identity)
    testing.expect_value(t,ce,kai.Error.None,loc)
    testing.expect_value(t,store.commit(&d.s),store.Error.None,loc)
    testing.expect_value(t,remote.push_head(&d.l,&d.s,org,game,revision,nil),kai.Error.None,loc)
    m,e:=remote.bookmark_move(&d.l,org,game,"main",{},revision)
    testing.expect(t,e==.None && m.held==revision,"main of game mounts lib",loc=loc)
    return revision
}

// What the history of a bookmark of one repository mounts of another stays
// whole in that other's store, however long no ref of its own reaches it;
// once no history of a bookmark mounts it, a sweep frees it like anything no ref
// names.
@(test)
sweep_keeps_mounted_pins_alive :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-sweep-mounts")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a:Device
    if !device_open(t,&a,&sv,folder,"a") {return}
    defer device_close(&a)
    org:=kai.random_id(kai.Org_Id)
    game,lib:=kai.random_id(kai.Repo_Id),kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=game,name="game"}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=lib,name="lib"}),kai.Error.None)
    // old is most of the pack it shares with fresh: the store compacts a pack mostly dead.
    old:=change_of(t,&a.s,&a.identity,{{"old.bin",noise_text(4<<20,1)}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,lib,old,nil),kai.Error.None)
    fresh:=change_of(t,&a.s,&a.identity,{{"fresh.bin",noise_text(64<<10,2)}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,lib,fresh,nil),kai.Error.None)
    m,me:=remote.bookmark_move(&a.l,org,lib,"main",{},fresh)
    testing.expect(t,me==.None && m.held==fresh,"main of lib is published")
    mounting:=mounting_of(t,&a,org,game,lib,old)
    year:=time.time_add(time.now(),365*24*time.Hour)
    swept:=server_sweep(&sv,year)
    testing.expectf(t,swept.heads==2,"the heads the mains reach end: %v",swept)
    lacking,le:=kai.history_lacking(server_store(&sv,org,lib),nil,old)
    testing.expectf(t,le==.None && lacking==0,"what main of game mounts stays whole in lib, which no ref of lib names: %v %d",le,lacking)
    lacking,le=kai.history_lacking(server_store(&sv,org,lib),nil,fresh)
    testing.expect(t,le==.None && lacking==0,"what main of lib reaches stays")

    plain:=change_of(t,&a.s,&a.identity,{{"main.txt","the game\n"}},{mounting})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,game,plain,nil),kai.Error.None)
    head,_,_:=remote.refs_read(&a.l,org,game)
    m,me=remote.bookmark_move(&a.l,org,game,"main",authority.refs_bookmark(&head,"main"),plain)
    testing.expect(t,me==.None && m.held==plain,"main of game mounts nothing now")
    server_sweep(&sv,year)
    lacking,le=kai.history_lacking(server_store(&sv,org,lib),nil,old)
    testing.expectf(t,le==.None && lacking==0,"an old change of game still mounts it, and checks out as it was: %v %d",le,lacking)
    testing.expect_value(t,remote.repo_remove(&a.l,org,game),kai.Error.None)
    server_sweep(&sv,year)
    lacking,le=kai.history_lacking(server_store(&sv,org,lib),nil,old)
    testing.expectf(t,le==.None && lacking>0,"what nothing mounts any more leaves the disk: %v %d",le,lacking)
}

// A repository another one mounts where its bookmarks stand is not removed
// unless the removal says force: the mounts would name what is gone.
@(test)
repo_remove_refuses_mounted_repo_without_force :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-remove-mounted")
    sv:Server
    if !test_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a:Device
    if !device_open(t,&a,&sv,folder,"a") {return}
    defer device_close(&a)
    org:=kai.random_id(kai.Org_Id)
    game,lib:=kai.random_id(kai.Repo_Id),kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=game,name="game"}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=lib,name="lib"}),kai.Error.None)
    work:=change_of(t,&a.s,&a.identity,{{"engine.txt","v1\n"}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,lib,work,nil),kai.Error.None)
    m,me:=remote.bookmark_move(&a.l,org,lib,"main",{},work)
    testing.expect(t,me==.None && m.held==work)
    mounting_of(t,&a,org,game,lib,work)
    testing.expect_value(t,remote.repo_remove(&a.l,org,lib),kai.Error.Locked)
    o,_,oe:=remote.org_read(&a.l,org)
    testing.expect(t,oe==.None && len(o.repos)==2,"a refused removal keeps the repository")
    testing.expect(t,store_exists(&sv,org,lib),"and its store")
    testing.expect_value(t,remote.repo_remove(&a.l,org,game),kai.Error.None)
    testing.expect_value(t,remote.repo_remove(&a.l,org,lib),kai.Error.None)
    o,_,oe=remote.org_read(&a.l,org)
    testing.expect(t,oe==.None && len(o.repos)==0,"what mounted it gone, it goes")

    // Mounted again, force removes it.
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=game,name="game"}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=lib,name="lib"}),kai.Error.None)
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,lib,work,nil),kai.Error.None)
    mounting_of(t,&a,org,game,lib,work)
    testing.expect_value(t,remote.repo_remove(&a.l,org,lib,force=true),kai.Error.None)
    o,_,oe=remote.org_read(&a.l,org)
    testing.expect(t,oe==.None && len(o.repos)==1 && o.repos[0].id==game,"force removes what is mounted")
}
