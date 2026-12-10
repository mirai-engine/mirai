package hub

import "core:crypto"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// A member that holds the files of a revision and serves them to whoever the
// server introduces, as an open editor does.
@(private="file")
Holding :: struct {
    w:remote.Session,
    peers:remote.Peers,
    counts:remote.Peers_Counts,
    org:kai.Org_Id,
    stop:bool,
    thread:^thread.Thread,
}

@(private="file")
holding_start :: proc(t:^testing.T,h:^Holding,server:string,s:^store.Store,identity:kai.Identity,org:kai.Org_Id,repo:kai.Repo_Id,revision:kai.Revision,loc:=#caller_location) -> bool {
    h.org=org
    if !testing.expect_value(t,remote.session_open(&h.w,server,identity),kai.Error.None,loc) {return false}
    testing.expect_value(t,remote.watch(&h.w,org),kai.Error.None,loc)
    remote.peers_init(&h.peers,s,identity,&h.counts)
    testing.expect_value(t,remote.peers_hold(&h.peers,&h.w,org,repo,revision),kai.Error.None,loc)
    h.thread=thread.create_and_start_with_poly_data(h,proc(h:^Holding) {
        defer kai.thread_end()
        for !sync.atomic_load(&h.stop) {
            event,e:=remote.event_wait(&h.w,20*time.Millisecond)
            if e!=.None {return}
            if event.kind==.Meet {remote.peers_meet(&h.peers,&h.w,h.org,event.meet)}
        }
    })
    return testing.expect(t,h.thread!=nil,"the member's thread starts",loc=loc)
}

@(private="file")
holding_stop :: proc(h:^Holding) {
    sync.atomic_store(&h.stop,true)
    if h.thread!=nil {
        thread.join(h.thread)
        thread.destroy(h.thread)
    }
    remote.peers_stop(&h.peers)
    remote.session_close(&h.w)
}

// The scrub of a server tombstones a chunk of a repository its disk lost, so
// it is never served, and brings it again from a member online that holds a
// revision whose files it is part of, checked against its address; a damaged
// chunk no member holds stays missing and is counted as such.
@(test)
server_scrub_tombstones_damaged_chunk_and_heals_from_peer :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-scrub")
    root:=strings.concatenate({folder,"/server"},context.temp_allocator)
    options:=Server_Options{root=root,host="127.0.0.1",port=-1,open=true,guests=SERVER_CONNECTIONS,guests_per_address=SERVER_CONNECTIONS}
    sv:Server
    if why,ok:=server_start(&sv,options);!testing.expectf(t,ok,"the server starts: %s",why) {return}
    server:=server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    s,se:=store.open(strings.concatenate({folder,"/a"},context.temp_allocator))
    if !testing.expect_value(t,se,store.Error.None) {
        server_stop(&sv)
        return
    }
    defer store.close(&s)
    identity:=kai.identity_make()
    l:remote.Session
    testing.expect_value(t,remote.session_open(&l,server,identity),kai.Error.None)
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&l,org,{id=repo,name="game"}),kai.Error.None)
    bytes:=make([]u8,3<<20,context.temp_allocator)
    crypto.rand_bytes(bytes)
    file,_:=store.put(&s,bytes)
    tree,_:=kai.tree_build(&s,{{path="big.bin",kind=.File,address=file,size=u64(len(bytes))}})
    change:=kai.Change{id=kai.random_id(kai.Change_Id),tree=tree,author=identity.key,created=1,written=1,description="work"}
    revision,ce:=kai.change_put(&s,&change,&identity)
    testing.expect_value(t,ce,kai.Error.None)
    store.commit(&s)
    testing.expect_value(t,remote.push_head(&l,&s,org,repo,revision,nil),kai.Error.None)
    m,me:=remote.bookmark_move(&l,org,repo,"main",{},revision)
    testing.expect(t,me==.None && m.held==revision,"main is published")
    remote.session_close(&l)
    // The disk of the server loses a chunk of the file and the chunk of the change.
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,kai.object_chunks(&s,file,kai.scratch_make(),nil,&chunks),kai.Error.None)
    leaf:store.Hash
    for c in chunks {
        if c!=file {leaf=c}
    }
    testing.expectf(t,leaf!={},"the file has chunks under its root: %d",len(chunks))
    port:=sv.port
    server_stop(&sv)
    repo_root:=org_store_root(&sv,org,repo)
    if !chunk_damage(t,repo_root,leaf) || !chunk_damage(t,repo_root,revision) {return}

    options.port=port
    if why,ok:=server_start(&sv,options);!testing.expectf(t,ok,"the server starts again: %s",why) {return}
    defer server_stop(&sv)
    h:Holding
    if !holding_start(t,&h,server,&s,identity,org,repo,revision) {return}
    defer holding_stop(&h)
    x:=server_scrub(&sv,1<<30)
    testing.expectf(t,x.damaged==2 && x.healed==1 && x.unhealed==1,"both damaged copies are tombstoned and the member brings the one of its files: %v",x)
    kept:=server_store(&sv,org,repo)
    testing.expect(t,store.chunk_has(kept,leaf) && kai.object_whole(kept,file,kai.scratch_make()),"the file is whole on the server again")
    testing.expect(t,!store.chunk_has(kept,revision),"the change no member serves stays missing, and is never served damaged")
    again:=server_scrub(&sv,1<<30)
    testing.expectf(t,again.damaged==0,"a second pass finds nothing more: %v",again)
    testing.expect(t,sync.atomic_load(&sv.counts.healed)==1 && sync.atomic_load(&sv.counts.damaged)==2,"the server counts what it found and healed")
}

// The store the server keeps of a repository, for a look between requests.
@(private="file")
server_store :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id) -> ^store.Store {
    k,_:=store_take(sv,org,repo)
    if k==nil {return nil}
    store_done(sv,k)
    return &k.s
}
