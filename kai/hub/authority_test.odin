package hub

import "core:fmt"
import "core:strings"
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
    testing.expect_value(t,test_account(a,server,"ana","Ana","pc"),kai.Error.Unauthorized)
    if !testing.expect_value(t,test_account(a,server,"ana","Ana","pc",sv.operator),kai.Error.None) {return}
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
    if !testing.expect_value(t,test_pair(a,b,server,"laptop"),kai.Error.None) {return}
    testing.expect(t,b.user_id==user && b.device=="laptop" && len(remote.machine_repo_ids(b))==1)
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
    // The key and state persist even if the OS assigns a fresh UDP port.
    key:=sv.identity.key
    server_stop(&sv)
    running=false
    if why,ok:=server_start(&sv,options);!testing.expectf(t,ok,"%s",why) {return}
    running=true
    testing.expect_value(t,sv.identity.key,key)
    server=rig_name(&sv)
    if !testing.expect_value(t,remote.machine_resume(a,server),kai.Error.None) {return}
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

// Joins b to the account of a: what a person does between the code and its approval happens as it is shown.
@(private="file")
test_pair :: proc(a,b:^remote.Machine,server,device:string) -> kai.Error {
    return remote.machine_pair(b,server,device,proc(user:rawptr,x:remote.Pair_Request) {
        _,_=remote.machine_pair_approve((^remote.Machine)(user),x.code)
    },a)
}

@(private="file")
test_guest :: proc(t:^testing.T,l:^remote.Session,sv:^Server,loc:=#caller_location) -> bool {
    return testing.expect_value(t,remote.session_open_guest(l,rig_name(sv)),kai.Error.None,loc=loc)
}

// The request is the device's: it hears of its approval on the connection that
// asked, and learns it on any other, however often, and of a server started since.
@(test)
a_device_joins_the_account_that_approves_it :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-pair")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    running:=true
    defer if running {server_stop(&sv)}
    owner,device,other,again:remote.Session
    if !test_guest(t,&owner,&sv) || !test_guest(t,&device,&sv) || !test_guest(t,&other,&sv) {return}
    defer {
        for l in ([]^remote.Session{&owner,&device,&other,&again}) {remote.session_close(l)}
    }
    made,re:=remote.user_register(&owner,"ana","Ana","pc")
    testing.expect_value(t,re,kai.Error.None)
    x,e:=remote.pair_start(&device,"laptop")
    if !testing.expectf(t,e==.None && len(x.code)==9 && x.approve_url=="" && x.expires_ms>time.now()._nsec/1_000_000,"%v %v",e,x) {return}
    a,pe:=remote.pair_poll(&device,x.code)
    testing.expect(t,pe==.None && a=={state=.Pending})
    // The code is nobody else's to ask after, and nobody without an account approves it.
    a,pe=remote.pair_poll(&other,x.code)
    testing.expect(t,pe==.None && a=={state=.Expired})
    _,e=remote.pair_approve(&other,x.code)
    testing.expect_value(t,e,kai.Error.Unauthorized)
    _,e=remote.pair_approve(&owner,"AAAA-BBBB")
    testing.expect_value(t,e,kai.Error.Missing)
    // One request a device: another start leaves the first code worth nothing.
    old:=x.code
    x,e=remote.pair_start(&device,"laptop")
    testing.expect(t,e==.None && x.code!=old)
    _,e=remote.pair_approve(&owner,old)
    testing.expect_value(t,e,kai.Error.Missing)
    for _ in 0..<2 {
        label,ae:=remote.pair_approve(&owner,strings.to_lower(x.code,context.temp_allocator))
        testing.expect(t,ae==.None && label=="laptop")
    }
    event,ee:=remote.event_wait(&device,3*time.Second)
    testing.expect(t,ee==.None && event.kind==.Account && event.team=={})
    if !testing.expect_value(t,remote.session_open(&again,rig_name(&sv),device.identity),kai.Error.None) {return}
    for l in ([]^remote.Session{&device,&again,&device}) {
        a,pe=remote.pair_poll(l,x.code)
        testing.expect(t,pe==.None && a.state==.Approved && a.user==made.user && a.handle=="ana" && a.name=="Ana")
    }
    _,e=remote.pair_start(&device,"laptop")
    testing.expect(t,e==.Invalid_Argument && device.refusal==.Exists)
    _,re=remote.user_register(&other,"ben","Ben","pc")
    testing.expect_value(t,re,kai.Error.None)
    _,e=remote.pair_approve(&other,x.code)
    testing.expect(t,e==.Invalid_Argument && other.refusal==.Exists)
    u,ue:=remote.user_read(&owner)
    testing.expect(t,ue==.None && len(u.user.devices)==2 && u.user.devices[1].name=="laptop" && u.user.devices[1].key==device.identity.key)
    identity:=device.identity
    server_stop(&sv)
    running=false
    if !rig_start(t,&sv,folder) {return}
    running=true
    remote.session_close(&again)
    if !testing.expect_value(t,remote.session_open(&again,rig_name(&sv),identity),kai.Error.None) {return}
    a,pe=remote.pair_poll(&again,x.code)
    testing.expect(t,pe==.None && a.state==.Approved && a.handle=="ana")
}

@(test)
pairing_expires_and_is_bounded :: proc(t:^testing.T) {
    sv:Server
    if !rig_start(t,&sv,base.test_folder(t,"kai-pair-bounds"),{guests=64,guests_per_address=64}) {return}
    defer server_stop(&sv)
    owner:remote.Session
    if !test_guest(t,&owner,&sv) {return}
    defer remote.session_close(&owner)
    _,re:=remote.user_register(&owner,"ana","Ana","pc")
    testing.expect_value(t,re,kai.Error.None)
    waiting:[PAIR_PER_ADDRESS+1]remote.Session
    defer for &l in waiting {remote.session_close(&l)}
    code:string
    for &l,i in waiting {
        if !test_guest(t,&l,&sv) {return}
        x,e:=remote.pair_start(&l,"pc")
        testing.expect_value(t,e,i<PAIR_PER_ADDRESS?kai.Error.None:.Unreachable)
        if i==0 {code=x.code}
    }
    last:=&waiting[PAIR_PER_ADDRESS]
    testing.expect_value(t,last.refusal,kai.Refusal.Busy)
    // One that starts again takes no other place, and one approved gives its own back.
    x,e:=remote.pair_start(&waiting[1],"pc")
    testing.expect_value(t,e,kai.Error.None)
    _,e=remote.pair_approve(&owner,x.code)
    testing.expect_value(t,e,kai.Error.None)
    _,e=remote.pair_start(last,"pc")
    testing.expect_value(t,e,kai.Error.None)
    sync.mutex_lock(&sv.membership_lock)
    for &p in sv.pairs.entries {p.expires=1}
    sync.mutex_unlock(&sv.membership_lock)
    a,pe:=remote.pair_poll(&waiting[0],code)
    testing.expect(t,pe==.None && a.state==.Expired)
    _,e=remote.pair_approve(&owner,code)
    testing.expect_value(t,e,kai.Error.Missing)
    sync.mutex_lock(&sv.membership_lock)
    testing.expect_value(t,len(sv.pairs.entries),0)
    for i in 0..=PAIR_MAX {
        _,oe:=pair_open(&sv,{0=u8(i),1=u8(i>>8),2=1},{0=u8(i),1=u8(i>>8)},"pc",5)
        testing.expect_value(t,oe,i<PAIR_MAX?authority.Error.None:.Busy)
    }
    _,le:=pair_open(&sv,{0=1},{},"",5)
    testing.expect_value(t,le,authority.Error.Invalid_Argument)
    sync.mutex_unlock(&sv.membership_lock)
    // Starts from one address have a budget of their own.
    refused:=false
    for _ in 0..<31 {
        _,e=remote.pair_start(last,"pc")
        refused||=e!=.None
    }
    testing.expect(t,refused && last.refusal==.Busy)
}

// The network of the device, or its server, goes while it waits.
@(test)
a_pairing_outlives_its_connection :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-pair-drop")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    owner:remote.Session
    if !test_guest(t,&owner,&sv) {return}
    defer remote.session_close(&owner)
    _,re:=remote.user_register(&owner,"ana","Ana","pc")
    testing.expect_value(t,re,kai.Error.None)
    s,se:=store.open(fmt.tprintf("%s/device",folder))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&s)
    m:remote.Machine
    if !testing.expect_value(t,remote.machine_open(&m,&s),kai.Error.None) {return}
    defer remote.machine_close(&m)
    Wait :: struct {sv:^Server,owner:^remote.Session,key:kai.Key}
    w:=Wait{&sv,&owner,m.identity.key}
    e:=remote.machine_pair(&m,rig_name(&sv),"laptop",proc(user:rawptr,x:remote.Pair_Request) {
        w:=(^Wait)(user)
        sync.mutex_lock(&w.sv.lock)
        for &slot in w.sv.slots {if slot.c!=nil && slot.c.peer==w.key {kai.conn_close(slot.c)}}
        sync.mutex_unlock(&w.sv.lock)
        _,_=remote.pair_approve(w.owner,x.code)
    },&w)
    testing.expectf(t,e==.None && m.handle=="ana" && m.device=="laptop","%v %s",e,m.why)
    // Of an account already, it asks for nothing.
    e=remote.machine_pair(&m,rig_name(&sv),"laptop",proc(user:rawptr,x:remote.Pair_Request) {(^Wait)(user).key={}},&w)
    testing.expect(t,e==.None && w.key!={})
    // And one told to stop does.
    other,oe:=store.open(fmt.tprintf("%s/other",folder))
    if !testing.expect_value(t,oe,store.Error.None) {return}
    defer store.close(&other)
    n:remote.Machine
    if !testing.expect_value(t,remote.machine_open(&n,&other),kai.Error.None) {return}
    defer remote.machine_close(&n)
    cancel:=false
    e=remote.machine_pair(&n,rig_name(&sv),"laptop",proc(user:rawptr,x:remote.Pair_Request) {sync.atomic_store((^bool)(user),true)},&cancel,&cancel)
    testing.expect_value(t,e,kai.Error.Unreachable)
}

// The code a registration answers recovers the account, and only its hash stays.
@(test)
registration_answers_a_recovery_code_once :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-register-code")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    s,se:=store.open(fmt.tprintf("%s/device",folder))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&s)
    m:remote.Machine
    if !testing.expect_value(t,remote.machine_open(&m,&s),kai.Error.None) {return}
    defer remote.machine_close(&m)
    server:=rig_name(&sv)
    testing.expect_value(t,remote.machine_resume(&m,server),kai.Error.Unauthorized)
    code,e:=remote.machine_register(&m,server,"root","Root","pc")
    testing.expect(t,e==.Invalid_Argument && code=="")
    testing.expect_value(t,m.why,authority.HANDLE_RULE)
    testing.expect(t,authority.user_of(sv.backing,m.identity.key)=={})
    code,e=remote.machine_register(&m,server,"ana","Ana","pc")
    if !testing.expect_value(t,e,kai.Error.None) {return}
    // Whoever calls has the code before the machine is told of the account.
    testing.expect(t,len(code)==remote.RECOVERY_CODE_LENGTH && m.user_id=={} && m.server=="")
    testing.expect_value(t,remote.machine_resume(&m,server),kai.Error.None)
    u,ue:=authority.user_read(sv.backing,m.user_id)
    testing.expect(t,ue==.None && u.recovery_hash!={} && u.recovery_hash==recovery_hash(code))
    // Asked again, it says whose the device is and makes nothing.
    code,e=remote.machine_register(&m,server,"ben","Ben","pc")
    testing.expect(t,e==.Invalid_Argument && code=="" && strings.contains(m.why,"@ana"),m.why)
}

@(test)
device_and_invite_codes_share_an_address_budget :: proc(t:^testing.T) {
    sv:Server
    if !rig_start(t,&sv,base.test_folder(t,"kai-code-rate")) {return}
    defer server_stop(&sv)
    a,b:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&a,rig_name(&sv)),kai.Error.None) {return}
    defer remote.session_close(&a)
    if !testing.expect_value(t,remote.session_open_guest(&b,rig_name(&sv)),kai.Error.None) {return}
    defer remote.session_close(&b)
    _,re:=remote.user_register(&a,"ana","Ana","pc")
    testing.expect_value(t,re,kai.Error.None)
    for _ in 0..<30 {
        _,e:=remote.pair_approve(&a,"AAAA-BBBB")
        testing.expect_value(t,e,kai.Error.Missing)
    }
    _,blocked:=remote.invite_redeem(&b,"AAAA-BBBB-CCCC")
    testing.expect(t,blocked!=.None && b.refusal==.Busy)
}
