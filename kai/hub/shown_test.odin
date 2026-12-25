package hub

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// Of chunks, how many of a repository come to a new store, and how many the server says it lacks.
@(private="file")
taken :: proc(t:^testing.T,m:^Machine,folder,name:string,team:kai.Team_Id,repo:kai.Repo_Id,chunks:[]store.Hash,loc:=#caller_location) -> (came,lacked:int) {
    into,e:=store.open(fmt.tprintf("%s/%s",folder,name))
    if !testing.expect_value(t,e,store.Error.None,loc) {return -1,-1}
    defer store.close(&into)
    none:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,remote.get(&m.l,&into,team,repo,chunks,&none),kai.Error.None,loc)
    for c in chunks {came+=int(store.chunk_here(&into,c))}
    testing.expect_value(t,came+len(none),len(chunks),loc)
    lacking,me:=remote.missing(&m.l,team,repo,chunks)
    testing.expect_value(t,me,kai.Error.None,loc)
    return came,len(lacking)
}

// Who reads a repository and writes nothing there is given what its branches
// reach, whatever chunk it asks first, and learns nothing of a device's
// backup, nor that the server has it; a member who reads is given what a live
// session shows too, and who writes there all of it.
@(test)
who_only_reads_is_shown_what_was_published :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-shown")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    a,w,r,s:Machine // an admin, a writer, a reader and who is in no team
    for x in ([]struct {m:^Machine,name:string}{{&a,"a"},{&w,"w"},{&r,"r"},{&s,"s"}}) {
        if !machine_open(t,x.m,rig_name(&sv),folder,x.name) {return}
    }
    defer for m in ([]^Machine{&a,&w,&r,&s}) {machine_close(m)}
    team,repo,_:=rig_team(t,&a)
    testing.expect_value(t,remote.repo_set(&a.l,team,{id=repo,name="game",access=.Public}),kai.Error.None)
    testing.expect_value(t,remote.member_set(&a.l,team,{key=w.identity.key,role=.Writer,name="wes",device="pc"}),kai.Error.None)
    testing.expect_value(t,remote.member_set(&a.l,team,{key=r.identity.key,role=.Reader,name="ro",device="pc"}),kai.Error.None)
    kept:=rig_noise(700<<10)
    first:=rig_commit(t,&a.s,&a.identity,{{"a.txt","one"},{"kept.bin",kept}})
    second:=rig_commit(t,&a.s,&a.identity,{{"a.txt","two"},{"d/new.bin",rig_noise(700<<10)},{"kept.bin",kept}},{first})
    _,pe:=remote.publish(&a.l,&a.s,team,repo,"main",{},first,nil)
    testing.expect_value(t,pe,kai.Error.None)
    testing.expect_value(t,remote.push_head(&a.l,&a.s,team,repo,second,{first}),kai.Error.None)
    published,all:=rig_chunks(t,&a.s,first),rig_chunks(t,&a.s,second)
    backup:=make([dynamic]store.Hash,context.temp_allocator)
    for c in all {
        if !slice.contains(published,c) {append(&backup,c)}
    }
    nowhere:=[1]store.Hash{store.address_of_bytes({1,2,3})}
    shows :: proc(t:^testing.T,m:^Machine,folder,name:string,team:kai.Team_Id,repo:kai.Repo_Id,chunks:[]store.Hash,shown:bool,loc:=#caller_location) {
        came,lacked:=taken(t,m,folder,name,team,repo,chunks,loc)
        testing.expectf(t,came==(shown?len(chunks):0) && lacked==len(chunks)-came,"%s: %d of %d came, %d lacked",name,came,len(chunks),lacked,loc=loc)
    }
    for x in ([]struct {m:^Machine,name:string,writes:bool}{{&r,"reader",false},{&s,"stranger",false},{&w,"writer",true}}) {
        shows(t,x.m,folder,fmt.tprintf("%s-backup",x.name),team,repo,backup[:],x.writes)
        shows(t,x.m,folder,fmt.tprintf("%s-nowhere",x.name),team,repo,nowhere[:],false)
        // From the leaves up: a chunk asked before what names it.
        shows(t,x.m,folder,fmt.tprintf("%s-published",x.name),team,repo,published,true)
        refs,_,re:=remote.refs_read(&x.m.l,team,repo)
        testing.expectf(t,re==.None && len(refs.heads)==int(x.writes) && authority.refs_branch(&refs,"main")==first,"%s: %d heads",x.name,len(refs.heads))
        ge:=remote.pull_graph(&x.m.l,&x.m.s,team,repo,second,nil)
        testing.expectf(t,ge==(x.writes?kai.Error.None:kai.Error.Missing),"%s takes the history of a backup: %v",x.name,ge)
    }

    // A session its host opened shows its commit to the members who read, while it lasts.
    testing.expect_value(t,remote.watch(&a.l,team),kai.Error.None)
    testing.expect_value(t,remote.live_open(&a.l,team,repo,second,{0=3}),kai.Error.None)
    shows(t,&r,folder,"reader-live",team,repo,backup[:],true)
    testing.expect_value(t,remote.pull_graph(&r.l,&r.s,team,repo,second,nil),kai.Error.None)
    shows(t,&s,folder,"stranger-live",team,repo,backup[:],false)
    testing.expect_value(t,remote.live_close(&a.l,team),kai.Error.None)
    shows(t,&r,folder,"reader-closed",team,repo,backup[:],false)

    // What a branch reaches is shown as it moves there, and no more once the branch went.
    _,me:=remote.branch_move(&a.l,team,repo,"side",{},second)
    testing.expect_value(t,me,kai.Error.None)
    shows(t,&s,folder,"stranger-side",team,repo,backup[:],true)
    _,me=remote.branch_move(&a.l,team,repo,"side",second,{},force=true)
    testing.expect_value(t,me,kai.Error.None)
    shows(t,&s,folder,"stranger-none",team,repo,backup[:],false)
    _,me=remote.branch_move(&a.l,team,repo,"main",first,second)
    testing.expect_value(t,me,kai.Error.None)
    shows(t,&s,folder,"stranger-main",team,repo,all,true)
}

// The server itself looks for files named like secrets in the history of a
// repository before anyone may read it, whatever its client looked at: one a
// later commit removed is there still, until it is removed for good.
@(test)
a_history_with_secrets_is_not_made_public :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-public-look")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    a,s:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer machine_close(&a)
    if !machine_open(t,&s,rig_name(&sv),folder,"s") {return}
    defer machine_close(&s)
    team,_,_:=rig_team(t,&a)
    for c,i in ([]struct {name:string,first,second:[][2]string,secret:string}{
        {"plain",{{"a.txt","one"},{"docs/env.md","two"}},{{"a.txt","two"}},""},
        {"in the tree",{{"a.txt","one"}},{{".env","TOKEN=1"},{"a.txt","one"}},".env"},
        {"removed since",{{"a.txt","one"},{"deploy/.ENV.local","TOKEN=1"}},{{"a.txt","two"}},"deploy/.ENV.local"},
        {"under a folder named so",{{"a.txt","one"},{"id_rsa/x","TOKEN=1"}},{{"a.txt","two"}},"id_rsa/x"},
    }) {
        repo:=authority.Repo{id=kai.random_id(kai.Repo_Id),name=fmt.tprintf("r%d",i)}
        testing.expect_value(t,remote.repo_set(&a.l,team,repo),kai.Error.None)
        first:=rig_commit(t,&a.s,&a.identity,c.first)
        second:=rig_commit(t,&a.s,&a.identity,c.second,{first})
        _,pe:=remote.publish(&a.l,&a.s,team,repo.id,"main",{},second,nil)
        testing.expect_value(t,pe,kai.Error.None)
        // A backup is shown to nobody who reads, so its names stop nothing.
        testing.expect_value(t,remote.push_head(&a.l,&a.s,team,repo.id,rig_commit(t,&a.s,&a.identity,{{"b.pem","key"}},{second}),{second}),kai.Error.None)
        public:=repo
        public.access=.Public
        e:=remote.repo_set(&a.l,team,public)
        _,_,re:=remote.refs_read(&s.l,team,repo.id)
        if c.secret=="" {
            testing.expectf(t,e==.None && re==.None,"%s: %v %v",c.name,e,re)
            continue
        }
        testing.expectf(t,e==.Invalid_Argument && strings.contains(a.l.why,c.secret) && re!=.None,"%s: %v %s",c.name,e,a.l.why)
        address:store.Hash
        for revision in ([2]kai.Revision{first,second}) {
            commit,_:=kai.commit_get(&a.s,revision,context.temp_allocator)
            if entry,_:=kai.tree_entry(&a.s,commit.tree,c.secret);entry.address!={} {address=entry.address}
        }
        _,oe:=remote.obliterate(&a.l,team,repo.id,{address})
        testing.expect_value(t,oe,kai.Error.None)
        e=remote.repo_set(&a.l,team,public)
        testing.expectf(t,e==.None,"%s, removed for good: %v %s",c.name,e,a.l.why)
    }
}
