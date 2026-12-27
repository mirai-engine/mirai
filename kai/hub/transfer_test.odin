package hub

import "core:fmt"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// How many threads of the server wait at point, once they are n or five seconds pass.
@(private="file")
paused :: proc(p:^Pauses,point:Pause_Point,n:int) -> (waiting:int) {
    for began:=time.tick_now();time.tick_since(began)<5*time.Second; {
        sync.mutex_lock(&p.lock)
        waiting=p.waiting[point]
        sync.mutex_unlock(&p.lock)
        if waiting>=n {return}
        time.sleep(2*time.Millisecond)
    }
    return
}

// A Get whose chunks the disk is slow to give holds up neither another request
// of its connection nor the Gets after it, and every answer has its own id;
// more of them than a connection may have waiting are read as it answers.
@(test)
a_slow_read_holds_up_no_other_answer :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-readers")
    pauses:Pauses
    sv:Server
    if !rig_start(t,&sv,folder,{open=true,pauses=&pauses}) {return}
    defer server_stop(&sv)
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer machine_close(&a)
    team,repo,_:=rig_team(t,&a)
    revision:=rig_commit(t,&a.s,&a.identity,{{"a.txt","one"}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,repo,revision,nil),kai.Error.None)
    pause_arm(&pauses,.Read_Serve)
    send :: proc(l:^remote.Session,kind:kai.Msg,id:u32,parts:..[]u8) -> bool {
        head:=transmute([4]u8)u32le(id)
        body:=make([dynamic]u8,context.temp_allocator)
        append(&body,..head[:])
        for p in parts {append(&body,..p)}
        return kai.conn_send(l.c,kind,body[:])
    }
    next :: proc(l:^remote.Session) -> (kind:kai.Msg,id:u32) {
        for {
            got,body,ok:=kai.conn_receive(l.c,l.buffer,nil,5*time.Second)
            if !ok || len(body)<4 {return}
            if got==.Ok || got==.Fail {return got,u32((^u32le)(raw_data(body))^)}
        }
    }
    team_bytes,repo_bytes:=team,repo
    w:=kai.writer_make(context.temp_allocator)
    kai.addresses_write(&w,{store.Hash(revision),store.address_of_bytes({9})})
    COUNT :: READS_MAX+8
    for k in 0..<COUNT {
        testing.expect(t,send(&a.l,.Get,u32(1000+k),repo_bytes[:],w.data[:]))
        if k>0 {continue}
        testing.expect(t,pause_reached(&pauses,.Read_Serve),"the first Get is being read")
        testing.expect(t,send(&a.l,.Team_Read,7,team_bytes[:]))
        kind,id:=next(&a.l)
        testing.expectf(t,kind==.Ok && id==7,"what came after the Get is answered before it: %v of %d",kind,id)
    }
    testing.expect_value(t,paused(&pauses,.Read_Serve,READERS),READERS)
    pause_release(&pauses,.Read_Serve)
    answered:[COUNT]bool
    for _ in 0..<COUNT {
        kind,id:=next(&a.l)
        if !testing.expectf(t,kind==.Ok && id>=1000 && id<1000+COUNT && !answered[id-1000],"%v of %d",kind,id) {return}
        answered[id-1000]=true
    }
}

// A large push goes over several connections at once and is whole when it
// ends; one whose connections fail goes again on the caller's own.
@(test)
a_large_push_goes_over_several_connections :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-put-shared")
    pauses:Pauses
    sv:Server
    if !rig_start(t,&sv,folder,{open=true,pauses=&pauses}) {return}
    running:=true
    defer if running {server_stop(&sv)}
    a,b:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer machine_close(&a)
    if !machine_open(t,&b,rig_name(&sv),folder,"b") {return}
    defer machine_close(&b)
    team,repo,_:=rig_team(t,&a)
    testing.expect_value(t,test_grant(&a.l,team,&b.l,.Reader),kai.Error.None)
    // Its own connection, three more, and with seats for none of those itself alone.
    expect:kai.Revision
    for connections,round in ([]int{4,1}) {
        files:=make([][2]string,600,context.temp_allocator)
        for &f,i in files {f={fmt.tprintf("d/%03d.txt",i),fmt.tprintf("round %d file %d",round,i)}}
        revision:=rig_commit(t,&a.s,&a.identity,files,expect=={}?nil:[]kai.Revision{expect})
        others:[CONNECTIONS_PER_KEY]remote.Session
        opened:=0
        defer for &l in others[:opened] {remote.session_close(&l)}
        if connections==1 {
            for &l in others[:CONNECTIONS_PER_KEY-1] {
                if remote.session_open(&l,rig_name(&sv),a.identity)!=.None {break}
                // An admitted connection answers.
                _,_,e:=remote.team_read(&l,team)
                opened+=1
                if e!=.None {break}
            }
        }
        progress:remote.Progress
        a.l.progress=&progress
        Push :: struct {a:^Machine,team:kai.Team_Id,repo:kai.Repo_Id,expect,next:kai.Revision,moved:remote.Moved,error:kai.Error}
        x:=Push{a=&a,team=team,repo=repo,expect=expect,next=revision}
        pause_arm(&pauses,.Put_End)
        worker:=thread.create_and_start_with_poly_data(&x,proc(x:^Push) {
            defer kai.thread_end()
            x.moved,x.error=remote.publish(&x.a.l,&x.a.s,x.repo,"main",x.expect,x.next,x.expect=={}?nil:[]kai.Revision{x.expect})
        })
        testing.expect_value(t,paused(&pauses,.Put_End,connections),connections)
        pause_release(&pauses,.Put_End)
        thread.destroy(worker)
        a.l.progress=nil
        testing.expectf(t,x.error==.None && x.moved.held==revision,"round %d: %v %v",round,x.error,x.moved)
        testing.expectf(t,progress.chunks>=600 && progress.chunks<=progress.total,"it counts what it sent: %v",progress)
        expect=revision
    }
    testing.expect_value(t,remote.pull_graph(&b.l,&b.s,repo,expect,nil),kai.Error.None)
    testing.expect_value(t,remote.fetch_files(&b.l,&b.s,repo,expect),kai.Error.None)
    lacking,e:=remote.files_lacking(&b.s,expect)
    testing.expect(t,e==.None && len(lacking)==0,"another machine reads all of it")
    server_stop(&sv)
    running=false
    verify_clean(t,folder)
}

// A machine that is no member and bears a token that reads finds the
// repository, clones it and pulls what comes after, over one connection or
// several; every request that writes, or tells of the members, is refused.
@(test)
a_token_that_reads_clones_and_pulls_and_no_more :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-token-reads")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    a,b:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer machine_close(&a)
    if !machine_open(t,&b,rig_name(&sv),folder,"b") {return}
    defer machine_close(&b)
    team,repo,_:=rig_team(t,&a)
    files:=make([][2]string,400,context.temp_allocator)
    for &f,i in files {f={fmt.tprintf("d/%03d.txt",i),fmt.tprintf("file %d",i)}}
    first:=rig_commit(t,&a.s,&a.identity,files)
    files[0][1]="changed"
    second:=rig_commit(t,&a.s,&a.identity,files,{first})
    _,pe:=remote.publish(&a.l,&a.s,repo,"main",{},first,nil)
    testing.expect_value(t,pe,kai.Error.None)
    secret,te:=remote.token_make(&a.l,team,{.Read},"deploy",3600)
    testing.expect_value(t,te,kai.Error.None)
    _,_,none:=remote.team_read(&b.l,team)
    testing.expect_value(t,none,kai.Error.Missing)
    scopes,ue:=remote.token_use(&b.l,team,secret)
    testing.expect(t,ue==.None && scopes==authority.Scopes{.Read})

    held:kai.Revision
    for want in ([]kai.Revision{first,second}) {
        if want==second {
            m,e:=remote.publish(&a.l,&a.s,repo,"main",first,second,{first})
            testing.expect(t,e==.None && m.held==second)
        }
        o,_,oe:=remote.repo_read(&b.l,repo)
        testing.expect(t,oe==.None && o.id==repo,"it finds the repository")
        testing.expect(t,len(o.members)==0 && len(o.invites)==0,"and nobody of the team")
        refs,_,re:=remote.refs_read(&b.l,repo)
        at:=authority.refs_branch(&refs,"main")
        testing.expect(t,re==.None && at==want,"it reads the branch")
        testing.expect_value(t,remote.pull_graph(&b.l,&b.s,repo,at,held=={}?nil:[]kai.Revision{held}),kai.Error.None)
        testing.expect_value(t,remote.fetch_files(&b.l,&b.s,repo,at),kai.Error.None)
        lacking,le:=remote.files_lacking(&b.s,at)
        testing.expect(t,le==.None && len(lacking)==0,"and all of its files")
        held=want
    }

    x:=Bearer{&b,&a,team,repo,rig_commit(t,&b.s,&b.identity,{{"b.txt","work"}},{second}),second}
    for c in ([]struct {name:string,call:proc(x:^Bearer) -> kai.Error}{
        {"a push",proc(x:^Bearer) -> kai.Error {return remote.push(&x.b.l,&x.b.s,x.repo,x.work,{x.main})}},
        {"a Put",proc(x:^Bearer) -> kai.Error {return remote.put(&x.b.l,&x.b.s,x.repo,{store.Hash(x.work)})}},
        {"an output of the cache",proc(x:^Bearer) -> kai.Error {_,e:=remote.cache_put(&x.b.l,x.team,{0=1},store.Hash(x.work));return e}},
        {"a publish",proc(x:^Bearer) -> kai.Error {_,e:=remote.branch_move(&x.b.l,x.repo,"main",x.main,x.work);return e}},
        {"a new branch",proc(x:^Bearer) -> kai.Error {_,e:=remote.branch_move(&x.b.l,x.repo,"mine",{},x.main);return e}},
        {"the end of a branch",proc(x:^Bearer) -> kai.Error {_,e:=remote.branch_move(&x.b.l,x.repo,"main",x.main,{},true);return e}},
        {"a protection",proc(x:^Bearer) -> kai.Error {return remote.branch_protect(&x.b.l,x.repo,"main")}},
        {"a head",proc(x:^Bearer) -> kai.Error {_,e:=remote.head_set(&x.b.l,x.repo,x.main);return e}},
        {"the end of a head",proc(x:^Bearer) -> kai.Error {_,e:=remote.head_retire(&x.b.l,x.repo,{x.main});return e}},
        {"a lock",proc(x:^Bearer) -> kai.Error {return remote.lock_set(&x.b.l,x.repo,"b.txt",{})}},
        {"the end of a lock",proc(x:^Bearer) -> kai.Error {_,e:=remote.lock_drop(&x.b.l,x.repo,{"b.txt"});return e}},
        {"a member",proc(x:^Bearer) -> kai.Error {return remote.team_member_set(&x.b.l,x.team,{kai.random_id(kai.Principal_Id),.Admin})}},
        {"the end of a member",proc(x:^Bearer) -> kai.Error {return remote.team_member_remove(&x.b.l,x.team,test_user(&x.a.l))}},
        {"a repository",proc(x:^Bearer) -> kai.Error {return remote.repo_create(&x.b.l,{owner=test_owner(x.team),id=kai.random_id(kai.Repo_Id),name="mine"})}},
        {"the end of a repository",proc(x:^Bearer) -> kai.Error {return remote.repo_delete(&x.b.l,x.repo)}},
        {"an invite",proc(x:^Bearer) -> kai.Error {_,e:=remote.invite_make(&x.b.l,test_scope(x.team),.Reader,60,1,"c");return e}},
        {"a token",proc(x:^Bearer) -> kai.Error {_,e:=remote.token_make(&x.b.l,x.team,{.Read},"more",60);return e}},
        {"a build",proc(x:^Bearer) -> kai.Error {return remote.artifact_set(&x.b.l,x.repo,{commit=x.main,platform="mac",digest={0=1}})}},
        {"the end of a build",proc(x:^Bearer) -> kai.Error {_,e:=remote.artifact_drop(&x.b.l,x.repo,x.main);return e}},
        {"the sweeps",proc(x:^Bearer) -> kai.Error {_,e:=remote.sweep_stats(&x.b.l,x.team);return e}},
        {"an obliteration",proc(x:^Bearer) -> kai.Error {_,e:=remote.obliterate(&x.b.l,x.repo,{store.Hash(x.main)});return e}},
        {"the usage",proc(x:^Bearer) -> kai.Error {_,e:=remote.team_usage(&x.b.l,x.team);return e}},
        {"a watch",proc(x:^Bearer) -> kai.Error {return remote.watch(&x.b.l,x.team)}},
    }) {
        e:=c.call(&x)
        testing.expectf(t,e==.Unauthorized,"%s: %v %s",c.name,e,b.l.why)
    }
    refs,_,re:=remote.refs_read(&a.l,repo)
    testing.expect(t,re==.None && len(refs.branches)==1 && authority.refs_branch(&refs,"main")==second && len(refs.heads)==0,"nothing moved")
    o,_,oe:=remote.team_read(&a.l,team)
    testing.expect(t,oe==.None && len(o.members)==1 && len(o.tokens)==1 && len(o.invites)==0)
}

@(private="file")
Bearer :: struct {b,a:^Machine,team:kai.Team_Id,repo:kai.Repo_Id,work,main:kai.Revision}
