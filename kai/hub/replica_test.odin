package hub

import "core:crypto"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

@(private="file")
replica_start :: proc(t:^testing.T,sv:^Server,root:string,options:=Server_Options{}) -> bool {
    o:=options
    o.root,o.host,o.port,o.open=root,"127.0.0.1",-1,true
    o.guests,o.guests_per_address=SERVER_CONNECTIONS,SERVER_CONNECTIONS
    why,ok:=server_start(sv,o)
    return testing.expectf(t,ok,"the server starts: %s",why)
}

@(private="file")
replica_name :: proc(sv:^Server) -> string {
    return server_name(sv,fmt.tprintf("127.0.0.1:%d",sv.port))
}

// A change of files on parents in s, signed by identity.
@(private="file")
replica_change :: proc(t:^testing.T,s:^store.Store,identity:^kai.Identity,files:[][2]string,parents:[]kai.Revision={}) -> kai.Revision {
    list:=make([dynamic]kai.File,context.temp_allocator)
    for f in files {
        address,_:=store.put(s,transmute([]u8)f[1])
        append(&list,kai.File{path=f[0],kind=.File,address=address,size=u64(len(f[1]))})
    }
    slice.sort_by(list[:],proc(a,b:kai.File) -> bool {return a.path<b.path})
    tree,_:=kai.tree_build(s,list[:])
    c:=kai.Change{id=kai.random_id(kai.Change_Id),tree=tree,author=identity.key,created=1,written=1,description="work",parents=parents}
    revision,e:=kai.change_put(s,&c,identity)
    testing.expect_value(t,e,kai.Error.None)
    store.commit(s)
    return revision
}

// Waits up to 30 s for what a replica keeps to pass check.
@(private="file")
replica_until :: proc(sv:^Server,check:proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id) -> bool,org:kai.Org_Id,repo:kai.Repo_Id) -> bool {
    began:=time.tick_now()
    for time.tick_since(began)<30*time.Second {
        if check(sv,org,repo) {return true}
        time.sleep(20*time.Millisecond)
    }
    return false
}

@(private="file")
replica_main :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id) -> kai.Revision {
    refs,e:=authority.refs_kept(sv.backing,org,repo)
    if e!=.None {return {}}
    return authority.refs_bookmark(&refs,"main")
}

// A replica follows its server live: an org, its repositories, their refs and
// all they reach, an invite made and a repository removed. It serves reads
// and refuses every write with Read_Only, naming the server that takes them;
// its folder checks clean, and started again without --replica-of it takes
// writes as a server of its own.
@(test)
a_replica_mirrors_writes_passes_verify_and_promotes_cleanly :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-replica")
    primary:Server
    if !replica_start(t,&primary,strings.concatenate({folder,"/primary"},context.temp_allocator)) {return}
    defer server_stop(&primary)
    s,se:=store.open(strings.concatenate({folder,"/machine"},context.temp_allocator))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&s)
    identity:=kai.identity_make()
    l:remote.Session
    if !testing.expect_value(t,remote.session_open(&l,replica_name(&primary),identity),kai.Error.None) {return}
    defer remote.session_close(&l)
    org:=kai.random_id(kai.Org_Id)
    repo,tools:=kai.random_id(kai.Repo_Id),kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&l,org,{id=repo,name="game"}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&l,org,{id=tools,name="tools"}),kai.Error.None)
    // Enough files that the replica brings them over more than one connection.
    files:=make([dynamic][2]string,context.temp_allocator)
    for k in 0..<300 {append(&files,[2]string{fmt.tprintf("level/%03d.txt",k),fmt.tprintf("room %d",k)})}
    first:=replica_change(t,&s,&identity,files[:])
    publish :: proc(t:^testing.T,l:^remote.Session,s:^store.Store,org:kai.Org_Id,repo:kai.Repo_Id,from,to:kai.Revision) -> kai.Error {
        remote.push_head(l,s,org,repo,to,{from}) or_return
        m:=remote.bookmark_move(l,org,repo,"main",from,to) or_return
        return m.held==to?.None:.Stale
    }
    testing.expect_value(t,publish(t,&l,&s,org,repo,{},first),kai.Error.None)
    testing.expect_value(t,publish(t,&l,&s,org,tools,{},first),kai.Error.None)

    replica:Server
    root:=strings.concatenate({folder,"/replica"},context.temp_allocator)
    if !replica_start(t,&replica,root,{replica_of=replica_name(&primary),replica_operator=primary.operator}) {return}
    stopped:=false
    defer if !stopped {server_stop(&replica)}
    testing.expect(t,replica_until(&replica,proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id) -> bool {
        return sync.atomic_load(&sv.replica_rounds)>0
    },org,repo),"a whole round ends")
    testing.expect(t,replica_main(&replica,org,repo)!={},"the replica takes what was there")
    testing.expect(t,store_exists(&replica,org,tools),"each repository is followed")

    // What moves on the server is followed as it moves.
    second:=replica_change(t,&s,&identity,{{"level/000.txt","a lighthouse"},{"notes.txt","keep"}},{first})
    testing.expect_value(t,publish(t,&l,&s,org,repo,first,second),kai.Error.None)
    _,ie:=remote.invite_make(&l,org,.Writer,"bo",3600)
    testing.expect_value(t,ie,kai.Error.None)
    testing.expect_value(t,remote.repo_remove(&l,org,tools),kai.Error.None)
    testing.expect(t,replica_until(&replica,proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id) -> bool {
        o,e:=authority.org_read(sv.backing,org)
        return replica_main(sv,org,repo)!={} && refs_main_is_second(sv,org,repo) && e==.None && len(o.invites)==1 && len(o.repos)==1
    },org,repo),"the replica follows a publish, an invite and a repository removed")
    testing.expect(t,replica_until(&replica,proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id) -> bool {return !store_exists(sv,org,repo)},org,tools),"a repository removed leaves the replica")

    // Reads are served; every write is refused, naming the server that takes it.
    r:remote.Session
    if !testing.expect_value(t,remote.session_open(&r,replica_name(&replica),identity),kai.Error.None) {return}
    o,_,oe:=remote.org_read(&r,org)
    testing.expect(t,oe==.None && len(o.repos)==1 && o.repos[0].id==repo,"the replica serves the org")
    refs,_,re:=remote.refs_read(&r,org,repo)
    testing.expect(t,re==.None && authority.refs_bookmark(&refs,"main")==second,"the replica serves the refs")
    if other,ose:=store.open(strings.concatenate({folder,"/other"},context.temp_allocator));testing.expect_value(t,ose,store.Error.None) {
        testing.expect_value(t,remote.pull_graph(&r,&other,org,repo,second,nil),kai.Error.None)
        testing.expect_value(t,remote.fetch_files(&r,&other,org,repo,second),kai.Error.None)
        store.close(&other)
    }
    primary_name:=replica_name(&primary)
    third:=replica_change(t,&s,&identity,{{"notes.txt","keep it"}},{second})
    writes:=[]struct {name:string,e:kai.Error} {
        {"a publish",publish(t,&r,&s,org,repo,second,third)},
        {"a move of main",bookmark_error(&r,org,repo,second,third)},
        {"a member",remote.member_set(&r,org,{key=kai.random_id(kai.Key),role=.Reader,name="cy",device="pc"})},
        {"a lock",remote.lock_set(&r,org,repo,"notes.txt",{})},
    }
    for w in writes {
        testing.expectf(t,w.e==.Unauthorized && r.refusal==.Read_Only && strings.contains(r.why,primary_name),"%s is refused: %v %v %q",w.name,w.e,r.refusal,r.why)
    }
    remote.session_close(&r)

    // Stopped, it holds whole what its refs name; started on its own, it takes writes.
    server_stop(&replica)
    stopped=true
    b:strings.Builder
    defer strings.builder_destroy(&b)
    testing.expectf(t,server_verify(root,strings.to_writer(&b))==0,"the replica's folder checks clean: %s",strings.to_string(b))
    promoted:Server
    if !replica_start(t,&promoted,root) {return}
    p:remote.Session
    if testing.expect_value(t,remote.session_open(&p,replica_name(&promoted),identity),kai.Error.None) {
        testing.expect_value(t,publish(t,&p,&s,org,repo,second,third),kai.Error.None)
        remote.session_close(&p)
    }
    server_stop(&promoted)
    strings.builder_reset(&b)
    testing.expectf(t,server_verify(root,strings.to_writer(&b))==0,"the promoted server's folder checks clean: %s",strings.to_string(b))
    crypto.zero_explicit(&identity,size_of(identity))
}

@(private="file")
refs_main_is_second :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id) -> bool {
    refs,e:=authority.refs_kept(sv.backing,org,repo)
    // The second publish is the one whose main has a parent.
    if e!=.None {return false}
    main:=authority.refs_bookmark(&refs,"main")
    k,_:=store_take(sv,org,repo)
    if k==nil {return false}
    defer store_done(sv,k)
    c,ce:=kai.change_get(&k.s,main,context.temp_allocator)
    return ce==.None && len(c.parents)==1
}

@(private="file")
bookmark_error :: proc(l:^remote.Session,org:kai.Org_Id,repo:kai.Repo_Id,from,to:kai.Revision) -> kai.Error {
    _,e:=remote.bookmark_move(l,org,repo,"main",from,to)
    return e
}
