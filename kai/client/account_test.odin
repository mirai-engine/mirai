package client

import "core:sync"
import "core:thread"
import "core:time"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:store"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:kai/remote"

@(private)
personal_open :: proc(t:^testing.T,a:^Solo,sv:^hub.Server,label:string) -> bool {
    if !solo_open(t,a,label) {return false}
    why,ok:=hub.server_start(sv,{root=fmt.tprintf("%s-hub",a.root),host="127.0.0.1",port=-1,open=true})
    if !testing.expect(t,ok,why) {return false}
    server:=hub.server_name(sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    if !testing.expect_value(t,test_account(&a.m,server,"ana","Ana","macpro"),vcs.Error.None) {return false}
    _,_,e:=push(&a.p,&a.m,{},nil)
    return testing.expectf(t,e==.None,"%v %s",e,a.m.why)
}

@(private)
personal_copy :: proc(t:^testing.T,a,b:^Solo,device:string) -> bool {
    b.root=fmt.tprintf("%s-%s",a.root,device)
    s,e:=store.open(fmt.tprintf("%s-store",b.root))
    if !testing.expect_value(t,e,store.Error.None) {return false}
    b.s=s
    if !testing.expect_value(t,remote.machine_open(&b.m,&b.s),vcs.Error.None) {return false}
    approve :: proc(user:rawptr,x:remote.Pair_Request) {_,_=remote.machine_pair_approve(&(^Solo)(user).m,x.code)}
    if !testing.expect_value(t,pair(&b.m,a.m.server,device,approve,a),vcs.Error.None) {return false}
    x,re:=repo_find(&b.m,"","game")
    if !testing.expect_value(t,re,vcs.Error.None) {return false}
    _,pe:=project_clone_folder(&b.s,&b.m,b.root,x.id)
    if !testing.expect_value(t,pe,vcs.Error.None) {return false}
    return testing.expect_value(t,project_open(&b.p,b.root,&b.s),vcs.Error.None)
}

@(test)
an_account_is_resumed_or_made_never_both :: proc(t:^testing.T) {
    a,b:Solo
    sv:hub.Server
    if !personal_open(t,&a,&sv,"kai-resume") {return}
    defer hub.server_stop(&sv)
    defer solo_close(&a)
    if !solo_open(t,&b,"kai-resume-other") {return}
    defer solo_close(&b)
    server:=strings.clone(a.m.server,context.temp_allocator)
    testing.expect_value(t,resume(&b.m,server),vcs.Error.Unauthorized)
    testing.expect(t,strings.contains(b.m.why,"kai login") && b.m.user_id=={} && b.m.server=="",b.m.why)
    testing.expect_value(t,resume(&a.m),vcs.Error.None)
    // A new store of the same device knows of no login, and takes that of the server.
    id:=a.m.user_id
    a.m.user_id={}
    testing.expect_value(t,resume(&a.m,server),vcs.Error.None)
    testing.expect_value(t,a.m.user_id,id)
    testing.expect(t,a.m.server==server && b.m.user_id=={})
    // Nor does it need a name to redeem an invitation, and no account is made.
    team,te:=remote.machine_team_create(&a.m,"studio","Studio")
    if !testing.expect_value(t,te,vcs.Error.None) {return}
    code,ie:=remote.machine_invite_make(&a.m,team_scope(team),.Writer,label="")
    if !testing.expect_value(t,ie,vcs.Error.None) {return}
    a.m.user_id={}
    _,made,je:=join(&a.m,server,code,"","","")
    testing.expect(t,!made && je!=.Unauthorized && a.m.user_id==id,a.m.why)
    for handle in ([]string{"","@"}) {
        _,made,je=join(&b.m,server,code,handle,"","")
        testing.expect(t,!made && je==.Unauthorized && strings.contains(b.m.why,"--handle"),b.m.why)
    }
}

@(test)
paired_devices_select_commits_and_wip_by_key :: proc(t:^testing.T) {
    a,b,c:Solo
    sv:hub.Server
    if !personal_open(t,&a,&sv,"kai-devices") {return}
    defer hub.server_stop(&sv)
    defer solo_close(&a)
    if !personal_copy(t,&a,&b,"asus") {return}
    defer solo_close(&b)
    if !personal_copy(t,&a,&c,"desk") {return}
    defer solo_close(&c)
    for x,i in ([]^Solo{&a,&b}) {
        for k in 0..=i {
            write(t,x.root,fmt.tprintf("from-%d",i),fmt.tprintf("change %d",k))
            solo_commit(t,x,"a change")
        }
        l,line,pending:=backup_pending(&x.s,&x.m,x.root)
        testing.expect(t,pending)
        _,e:=backup(&x.s,&x.m,l,line)
        testing.expect_value(t,e,vcs.Error.None)
    }
    _,pe:=pull(&c.p,&c.m,"",nil)
    testing.expectf(t,pe==.Invalid_Argument && strings.contains(c.m.why,"pull macpro") && strings.contains(c.m.why,"pull asus"),"%v %s",pe,c.m.why)
    testing.expect(t,!os.exists(path_join(c.root,"from-0")))
    report,_:=status_report(&c.p,&c.m)
    if !testing.expect_value(t,len(report.other_devices),2) {return}
    for d in report.other_devices {testing.expect_value(t,d.commits,d.device=="macpro"?1:2)}
    _,pe=pull(&c.p,&c.m,"macpro",nil)
    testing.expect_value(t,pe,vcs.Error.None)
    _,pe=pull(&c.p,&c.m,"",nil)
    testing.expect_value(t,pe,vcs.Error.None)
    testing.expect_value(t,read_text(c.root,"from-0"),"change 0")
    testing.expect_value(t,read_text(c.root,"from-1"),"change 1")
    write(t,a.root,"draft","only a draft")
    _,_,pe=wip_push(&a.p,&a.m)
    testing.expect_value(t,pe,vcs.Error.None)
    testing.expect_value(t,refresh(&c.p,&c.m),vcs.Error.None)
    view,_:=branch_report(&c.p,&c.m)
    if !testing.expect_value(t,len(view.other_devices),1) {return}
    testing.expect(t,view.other_devices[0].wip && view.other_devices[0].commits==0)
    _,pe=wip_pull(&c.p,&c.m,"macpro",nil)
    testing.expect_value(t,pe,vcs.Error.None)
    testing.expect_value(t,read_text(c.root,"draft"),"only a draft")
}

@(test)
repository_invites_isolate_accounts_and_transfer_preserves_identity :: proc(t:^testing.T) {
    a,b,guest:Solo
    sv:hub.Server
    if !personal_open(t,&a,&sv,"kai-repo-invite") {return}
    defer hub.server_stop(&sv)
    defer solo_close(&a)
    if !personal_copy(t,&a,&b,"asus") {return}
    defer solo_close(&b)
    if !solo_open(t,&guest,"kai-guest") {return}
    defer solo_close(&guest)
    l,_:=project_of(&a.p,&a.m)
    other,e:=remote.machine_repo_create(&a.m,"private")
    testing.expect_value(t,e,vcs.Error.None)
    scope:=repo_scope(l.repo)
    code,ie:=remote.machine_invite_make(&a.m,scope,.Writer,86400,2,"review")
    if !testing.expect(t,ie==.None && len(code)==14) {return}
    x,je:=remote.machine_invite_redeem(&guest.m,a.m.server,code,"gus","Ana","macpro")
    if !testing.expect(t,je==.None && x.scope==scope) {return}
    testing.expect_value(t,len(remote.machine_repo_ids(&guest.m)),1)
    se:remote.Session
    if !testing.expect_value(t,remote.machine_connect(&guest.m,&se),vcs.Error.None) {return}
    defer remote.session_close(&se)
    _,_,e=remote.repo_read(&se,other)
    testing.expect(t,e!=.None)
    _,_,e=remote.refs_read(&se,other)
    testing.expect(t,e!=.None)
    testing.expect_value(t,repo_member_remove(&a.m,l.repo,"@gus"),vcs.Error.None)
    _,_,e=remote.repo_read(&se,l.repo)
    testing.expect(t,e!=.None)
    testing.expect_value(t,repo_member_set(&a.m,l.repo,"@gus",.Writer),vcs.Error.None)
    repo,_:=remote.machine_repo(&a.m,l.repo)
    testing.expect_value(t,len(repo_members(&a.m,&repo)),2)
    if !testing.expect_value(t,len(repo.invites),1) {return}
    testing.expect_value(t,repo.invites[0].uses,u16(1))
    testing.expect_value(t,remote.machine_invite_drop(&a.m,scope,repo.invites[0].id),vcs.Error.None)
    _,e=remote.machine_invite_redeem(&b.m,b.m.server,code)
    testing.expect(t,e!=.None)
    copy_root:=fmt.tprintf("%s-copy",guest.root)
    _,e=project_clone_folder(&guest.s,&guest.m,copy_root,l.repo)
    testing.expect_value(t,e,vcs.Error.None)
    p:Project
    if !testing.expect_value(t,project_open(&p,copy_root,&guest.s),vcs.Error.None) {return}
    defer project_close(&p)
    write(t,copy_root,"guest","different user with identical names")
    head,ce:=commit(&p,&guest.m,"guest",nil,nil)
    testing.expect_value(t,ce,vcs.Error.None)
    link,_:=project_of(&p,&guest.m)
    _,e=backup(&guest.s,&guest.m,link,head)
    testing.expect_value(t,e,vcs.Error.None)
    testing.expect_value(t,refresh(&b.p,&b.m),vcs.Error.None)
    testing.expect_value(t,len(own_device_work(&b.p,&b.m)),0)
    testing.expect_value(t,repo_visibility_set(&a.m,l.repo,.Public),vcs.Error.None)
    testing.expect_value(t,repo_visibility_set(&a.m,l.repo,.Private),vcs.Error.None)
    team,te:=remote.machine_team_create(&a.m,"studio","The Studio")
    testing.expect_value(t,te,vcs.Error.None)
    for personal in ([2]bool{false,true}) {
        owner:=personal?authority.user_owner(a.m.user_id):authority.team_owner(team)
        testing.expect_value(t,repo_transfer(&a.m,l.repo,owner),vcs.Error.None)
        testing.expect_value(t,refresh(&b.p,&b.m),vcs.Error.None)
        for machine in ([]^Solo{&a,&b}) {
            status,_:=status_report(&machine.p,&machine.m)
            branch,_:=branch_report(&machine.p,&machine.m)
            testing.expect(t,status.repo_id==hex(l.repo[:]) && status.repo_id==branch.repo_id && status.server==branch.server && status.server==remote.server_host(l.server))
            testing.expect(t,status.owner==branch.owner && status.owner==(personal?"ana":"studio") && status.personal==personal && status.team==(personal?"":"studio") && status.team_id==(personal?"":hex(team[:])))
            testing.expect(t,status.can_push && branch.can_push)
        }
        current,_:=project_of(&a.p,&a.m)
        testing.expect_value(t,current,l)
    }
}

@(test)
watch_reconnects_and_backs_up_without_touching_files :: proc(t:^testing.T) {
    a,b:Solo
    sv:hub.Server
    if !personal_open(t,&a,&sv,"kai-watch-offline") {return}
    running:=true
    defer if running {hub.server_stop(&sv)}
    defer solo_close(&a)
    if !personal_copy(t,&a,&b,"asus") {return}
    defer solo_close(&b)

    Observer :: struct {
        m:remote.Machine,
        link:remote.Link,
        root:string,
        reconnected,cancel:bool,
        sent:int,
        error:vcs.Error,
    }
    w:=Observer{root=a.root}
    w.link,_=project_of(&a.p,&a.m)
    if !testing.expect_value(t,remote.machine_open(&w.m,&a.s),vcs.Error.None) {return}
    defer remote.machine_close(&w.m)
    worker:=thread.create_and_start_with_poly_data(&w,proc(w:^Observer) {
        defer vcs.thread_end()
        w.error=watch(&w.m,w.link,false,proc(user:rawptr,x:Watch_Report) {
            w:=(^Observer)(user)
            if x.event=="reconnected" {sync.atomic_store(&w.reconnected,true)}
            if x.event=="backed_up" {sync.atomic_add(&w.sent,1)}
        },w,&w.cancel,w.root)
    },context)
    if !testing.expect(t,worker!=nil) {return}
    defer {
        sync.atomic_store(&w.cancel,true)
        thread.join(worker)
        thread.destroy(worker)
        testing.expect_value(t,w.error,vcs.Error.None)
    }
    start:=time.tick_now()
    for sync.atomic_load(&w.m.generation)<2 && time.tick_since(start)<5*time.Second {time.sleep(10*time.Millisecond)}
    if !testing.expect(t,sync.atomic_load(&w.m.generation)>=2) {return}
    port:=sv.port
    hub.server_stop(&sv)
    running=false
    write(t,a.root,"offline.txt","committed offline")
    at:=solo_commit(t,&a,"offline")
    write(t,a.root,"offline.txt","local edits after the commit")
    why,ok:=hub.server_start(&sv,{root=fmt.tprintf("%s-hub",a.root),host="127.0.0.1",port=port,open=true})
    if !testing.expect(t,ok,why) {return}
    running=true
    start=time.tick_now()
    for sync.atomic_load(&w.sent)<1 && time.tick_since(start)<12*time.Second {time.sleep(20*time.Millisecond)}
    if !testing.expect(t,sync.atomic_load(&w.sent)==1 && sync.atomic_load(&w.reconnected)) {return}
    refs,_:=authority.refs_kept(sv.backing,w.link.repo)
    testing.expect(t,len(refs.heads)==1 && refs.heads[0].target==at)
    write(t,b.root,"foreign.txt","another machine")
    _,_,e:=push(&b.p,&b.m,{closing="remote"},nil)
    testing.expect_value(t,e,vcs.Error.None)
    write(t,a.root,"second.txt","committed during idle")
    solo_commit(t,&a,"second")
    start=time.tick_now()
    for sync.atomic_load(&w.sent)<2 && time.tick_since(start)<6*time.Second {time.sleep(20*time.Millisecond)}
    testing.expect_value(t,sync.atomic_load(&w.sent),2)
    testing.expect_value(t,read_text(a.root,"offline.txt"),"local edits after the commit")
    testing.expect(t,!os.exists(path_join(a.root,"foreign.txt")))
}

// Makes an account and takes it; nobody needs its recovery code.
@(private)
test_account :: proc(m:^remote.Machine,server,handle,name,device:string,operator:=[32]u8{}) -> vcs.Error {
    _=remote.machine_register(m,server,handle,name,device,operator) or_return
    return remote.machine_resume(m,server)
}
