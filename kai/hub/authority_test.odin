package hub

import "core:fmt"
import "core:sync"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

@(test)
personal_repo_pair_invite_and_transfer_across_restarts :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-accounts")
    options:=Server_Options{root=rig_root(folder),host="127.0.0.1",port=-1}
    sv:Server
    if why,ok:=server_start(&sv,options);!testing.expectf(t,ok,"%s",why) {return}
    running:=true
    defer if running {server_stop(&sv)}
    server:=rig_name(&sv)
    machines:[3]remote.Machine
    stores:[3]store.Store
    defer for &m in machines {
        if m.store!=nil {s:=m.store;remote.machine_close(&m);store.close(s)}
    }
    for &m,i in machines {
        e:store.Error
        stores[i],e=store.open(fmt.tprintf("%s/local%d",folder,i))
        if !testing.expect_value(t,e,store.Error.None) {return}
        if !testing.expect_value(t,remote.machine_open(&m,&stores[i]),kai.Error.None) {return}
    }
    a,b,c:=&machines[0],&machines[1],&machines[2]
    testing.expect_value(t,remote.machine_login(a,server,"ana","Ana","pc"),kai.Error.Unauthorized)
    if !testing.expect_value(t,remote.machine_login(a,server,"ana","Ana","pc",sv.operator),kai.Error.None) {return}
    repo,e:=remote.machine_repo_create(a,"game")
    if !testing.expect_value(t,e,kai.Error.None) {return}
    link:=remote.Link{local=kai.random_id(kai.Repo_Id),repo=repo,server=server}
    testing.expect_value(t,remote.machine_link(a,link),kai.Error.None)
    user:=a.user_id
    remote.machine_close(a)
    testing.expect_value(t,remote.machine_open(a,&stores[0]),kai.Error.None)
    held,found:=remote.machine_link_of(a,link.local)
    testing.expect(t,found && held==link && a.user_id==user && a.handle=="ana" && a.server==server && a.device=="pc")
    role,member:=remote.machine_role(a,repo)
    testing.expect(t,role==.Admin && member && len(remote.machine_team_ids(a))==0)
    code,pe:=remote.machine_pair_make(a)
    testing.expect(t,pe==.None && len(code)==9 && code[4]=='-')
    if !testing.expect_value(t,remote.machine_pair_redeem(b,server,code,"laptop"),kai.Error.None) {return}
    testing.expect(t,b.user_id==user && b.device=="laptop" && len(remote.machine_repo_ids(b))==1)
    testing.expect_value(t,remote.machine_pair_redeem(c,server,code,"other"),kai.Error.Missing)
    expired,_:=remote.machine_pair_make(a)
    sync.mutex_lock(&sv.membership_lock)
    for &p in sv.pairs.entries {p.expires=time.now()._nsec-1}
    sync.mutex_unlock(&sv.membership_lock)
    testing.expect_value(t,remote.machine_pair_redeem(c,server,expired,"other"),kai.Error.Missing)
    l:remote.Session
    if !testing.expect_value(t,remote.machine_connect(b,&l),kai.Error.None) {return}
    defer remote.session_close(&l)
    testing.expect_value(t,remote.watch_repo(&l,repo),kai.Error.None)
    main:=rig_commit(t,a.store,&a.identity,{{"game.txt","first"}})
    {
        push:remote.Session
        if !testing.expect_value(t,remote.machine_connect(a,&push),kai.Error.None) {return}
        defer remote.session_close(&push)
        testing.expect_value(t,remote.push_head(&push,a.store,repo,main,nil),kai.Error.None)
    }
    event,ee:=remote.event_wait(&l,2*time.Second)
    testing.expect(t,ee==.None && event.kind==.Refs && event.repo==repo && event.team=={})
    testing.expect_value(t,remote.machine_user_device_revoke(a,b.identity.key),kai.Error.None)
    testing.expect_value(t,remote.machine_user_device_revoke(a,a.identity.key),kai.Error.Unauthorized)
    _,denied:=remote.user_read(&l)
    testing.expect(t,denied!=.None)
    remote.session_close(&l)
    u,ue:=remote.machine_user(a)
    testing.expect(t,ue==.None && len(u.devices)==2 && u.devices[1].revoked)
    scope:=authority.Invite_Scope{.Repo,([16]u8)(repo)}
    invite,ie:=remote.machine_invite_make(a,scope,.Writer)
    testing.expect(t,ie==.None && len(invite)==14)
    transient,_:=remote.machine_pair_make(a)
    // The key and state persist even if the OS assigns a fresh UDP port.
    key:=sv.identity.key
    server_stop(&sv)
    running=false
    if why,ok:=server_start(&sv,options);!testing.expectf(t,ok,"%s",why) {return}
    running=true
    testing.expect_value(t,sv.identity.key,key)
    server=rig_name(&sv)
    if !testing.expect_value(t,remote.machine_login(a,server,"ana","Ana","pc"),kai.Error.None) {return}
    testing.expect_value(t,remote.machine_pair_redeem(c,server,transient,"other"),kai.Error.Missing)
    x,xe:=remote.machine_invite_redeem(c,server,invite,"ben","Ben","other")
    if !testing.expect_value(t,xe,kai.Error.None) {return}
    testing.expect(t,x.scope==scope && x.role==.Writer && c.user_id!=user)
    _,replay:=remote.machine_invite_redeem(c,server,invite)
    testing.expect_value(t,replay,kai.Error.Missing)
    team,te:=remote.machine_team_create(a,"studio","Studio")
    testing.expect_value(t,te,kai.Error.None)
    testing.expect_value(t,remote.machine_repo_transfer(a,repo,test_owner(team)),kai.Error.None)
    doc,de:=remote.machine_repo(a,repo)
    testing.expect(t,de==.None && doc.owner==test_owner(team))
    testing.expect_value(t,remote.machine_connect(c,&l),kai.Error.None)
    refs,re:=remote.machine_refs_sync(c,&l,repo)
    testing.expect(t,re==.None && len(refs.heads)==1 && refs.heads[0].target==main)
    testing.expect_value(t,remote.machine_repo_member_remove(a,repo,c.user_id),kai.Error.None)
    testing.expect_value(t,remote.machine_refresh(c,&l),kai.Error.None)
    testing.expect_value(t,len(remote.machine_repo_ids(c)),0)
    _,gone:=remote.machine_refs(c,repo)
    testing.expect_value(t,gone,kai.Error.Missing)
    doc.visibility,doc.name=.Public,"new-game"
    testing.expect_value(t,remote.machine_repo_update(a,doc),kai.Error.None)
    ids,le:=remote.repo_list(&l,"@Studio")
    testing.expect(t,le==.None && len(ids)==1 && ids[0]==repo)
    testing.expect_value(t,remote.machine_repo_delete(a,repo),kai.Error.None)
    testing.expect_value(t,len(remote.machine_repo_ids(a)),0)
    _,still_linked:=remote.machine_link_of(a,link.local)
    testing.expect(t,still_linked)
}

@(test)
pair_and_invite_redemption_share_an_address_budget :: proc(t:^testing.T) {
    sv:Server
    if !rig_start(t,&sv,base.test_folder(t,"kai-code-rate")) {return}
    defer server_stop(&sv)
    a,b:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&a,rig_name(&sv)),kai.Error.None) {return}
    defer remote.session_close(&a)
    if !testing.expect_value(t,remote.session_open_guest(&b,rig_name(&sv)),kai.Error.None) {return}
    defer remote.session_close(&b)
    for _ in 0..<30 {
        _,e:=remote.pair_redeem(&a,"AAAA-BBBB","PC")
        testing.expect_value(t,e,kai.Error.Missing)
    }
    _,blocked:=remote.invite_redeem(&b,"AAAA-BBBB-CCCC")
    testing.expect(t,blocked!=.None && b.refusal==.Busy)
}
