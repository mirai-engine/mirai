package hub

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:store"
import wire "mirai:net"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"

@(test)
account_registration_has_one_owner :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-unique")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    Job :: struct {l:remote.Session,handle:string,e:kai.Error}
    jobs:=[2]Job{{handle="alice"},{handle="ALICE"}}
    defer {for &j in jobs {remote.session_close(&j.l)}}
    for &j in jobs {
        if !testing.expect_value(t,remote.session_open_guest(&j.l,rig_name(&sv)),kai.Error.None) {return}
    }
    threads:[2]^thread.Thread
    for &j,i in jobs {
        threads[i]=thread.create_and_start_with_poly_data(&j,proc(j:^Job) {
            defer kai.thread_end()
            _,j.e=remote.account_register(&j.l,j.handle,"Alice","First")
        },server_context(&sv))
    }
    for job in threads {thread.join(job);thread.destroy(job)}
    winners:=0
    for &j in jobs {
        if j.e==.None {winners+=1}
        else {testing.expect_value(t,j.l.refusal,kai.Refusal.Exists)}
    }
    testing.expect_value(t,winners,1)
}

@(test)
account_devices_and_checkpoint :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-accounts")
    sv:Server
    if !rig_start(t,&sv,folder,{guests_per_address=10}) {return}
    running:=true
    defer {if running {server_stop(&sv)}}
    sessions:[4]remote.Session
    defer {for &l in sessions {remote.session_close(&l)}}
    for &l in sessions {
        if !testing.expect_value(t,remote.session_open_guest(&l,rig_name(&sv)),kai.Error.None) {return}
    }
    first,new_pc,recovered,other:=&sessions[0],&sessions[1],&sessions[2],&sessions[3]
    // The second machine was already an admin before linking to Alice.
    prior:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(new_pc,prior,"Old","Ana","New",sv.operator),
                         kai.Error.None)
    reg,e:=remote.account_register(first,"ALice","Alice","First")
    if !testing.expect_value(t,e,kai.Error.None) {return}
    testing.expect(t,reg.confirmation_required)
    testing.expect_value(t,remote.account_device_revoke(first,first.identity.key),kai.Error.Unauthorized)
    key:=new_pc.identity.key
    req,pe:=remote.account_pair_request(new_pc,"@Alice","Second")
    if !testing.expect_value(t,pe,kai.Error.None) {return}
    me,me_error:=remote.account_me(first)
    testing.expect(t,me_error==.None && len(me.pending)==1 && me.pending[0].public_key==key &&
                   me.pending[0].request_id==req.request_id && me.handle=="alice")
    for _ in 0..<kai.PAIR_ATTEMPTS {
        testing.expect_value(t,remote.account_pair_approve(first,req.request_id,key,"bad",true),
                             kai.Error.Unauthorized)
    }
    approve :: proc(l:^remote.Session,q:kai.Pair_Request,k:kai.Key) -> kai.Error {
        return remote.account_pair_approve(l,q.request_id,k,q.short_code,true)
    }
    testing.expect_value(t,approve(first,req,key),kai.Error.Unauthorized)
    req,pe=remote.account_pair_request(new_pc,"alice","Second")
    testing.expect_value(t,pe,kai.Error.None)
    sync.mutex_lock(&sv.accounts.lock)
    testing.expect_value(t,sql_run(sv.accounts.db,"UPDATE device_requests SET expires_at=1"),
                         authority.Error.None)
    sync.mutex_unlock(&sv.accounts.lock)
    testing.expect_value(t,approve(first,req,key),kai.Error.Expired)
    req,pe=remote.account_pair_request(new_pc,"alice","Second")
    testing.expect_value(t,pe,kai.Error.None)
    testing.expect_value(t,approve(first,req,other.identity.key),kai.Error.Unauthorized)
    testing.expect_value(t,approve(other,req,key),kai.Error.Unauthorized)
    testing.expect_value(t,approve(first,req,key),kai.Error.None)
    testing.expect_value(t,approve(first,req,key),kai.Error.Unauthorized)
    code:=reg.recovery_codes[0]
    testing.expect_value(t,remote.account_recover(recovered,"alice",code,""),kai.Error.Invalid_Argument)
    testing.expect_value(t,remote.account_recover(recovered,"alice",code,"Third"),kai.Error.None)
    testing.expect_value(t,remote.account_recover(other,"alice",code,"Fourth"),kai.Error.Unauthorized)
    remote.account_codes_saved(&reg)
    testing.expect(t,!reg.confirmation_required && reg.recovery_codes[0]=="")
    me,me_error=remote.account_me(new_pc)
    testing.expect(t,me_error==.None && me.user==reg.user && len(me.devices)==3 && len(me.pending)==0)
    org:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(first,org,"Studio","Ana","First",sv.operator),kai.Error.None)
    testing.expect_value(t,remote.repo_set(new_pc,org,{id={0=1},name="project"}),kai.Error.None)
    cached,_,ce:=remote.org_read(new_pc,org)
    testing.expect(t,ce==.None && authority.org_repo_role(&cached,{0=1},key)==.Admin)
    testing.expect_value(t,remote.member_remove(new_pc,org,key),kai.Error.Unauthorized)
    testing.expect_value(t,remote.watch(new_pc,org),kai.Error.None)
    testing.expect_value(t,remote.live_open(new_pc,org,{0=1},{0=2},{0=3},nil),kai.Error.None)
    // A long-running request sharing the sweep fence must not delay revocation.
    sync.rw_mutex_shared_lock(&sv.fence)
    revoke_error:=remote.account_device_revoke(first,key)
    sync.rw_mutex_shared_unlock(&sv.fence)
    testing.expect_value(t,revoke_error,kai.Error.None)
    live,le:=remote.live_list(first,org,{0=1})
    testing.expect(t,le==.None && len(live)==0)
    old,old_error:=authority.org_read(sv.backing,prior)
    role,found:=authority.org_role(&old,first.identity.key)
    testing.expect(t,old_error==.None && found && role==.Admin)
    _,disconnected:=remote.account_me(new_pc)
    testing.expect(t,disconnected!=.None)
    o,oe:=authority.org_read(sv.backing,org)
    _,active:=authority.org_role(&o,key)
    testing.expect(t,oe==.None && !active && o.members[0].user==reg.user)
    snapshot:=fmt.tprintf("%s/accounts.db",folder)
    testing.expect_value(t,server_checkpoint(&sv,snapshot),authority.Error.None)
    checkpoint:=Folder{root=fmt.tprintf("%s.state",snapshot)}
    saved,read:=authority.org_read(folder_backing(&checkpoint),org)
    testing.expect(t,read==.None && saved.members[0].user==reg.user && len(saved.repos)==1)
    testing.expect_value(t,remote.watch(first,org),kai.Error.None)
    testing.expect_value(t,remote.live_open(first,org,{0=1},{0=2},{0=3},nil),kai.Error.None)
    testing.expect_value(t,remote.watch(recovered,org),kai.Error.None)
    _,joined:=remote.live_join(recovered,org,{0=1},first.identity.key,{0=7},nil)
    testing.expect_value(t,joined,kai.Error.None)
    testing.expect_value(t,remote.account_device_revoke(first,recovered.identity.key),kai.Error.None)
    live,le=remote.live_list(first,org,{0=1})
    testing.expect(t,le==.None && len(live)==0)
    testing.expect_value(t,remote.account_device_revoke(first,first.identity.key,true),
                         kai.Error.Unauthorized)
    server_stop(&sv)
    running=false
    a:Accounts
    if testing.expect(t,accounts_open(&a,folder)) {
        n,err:=sql_scalar(a.db,"SELECT count(*) FROM devices WHERE revoked_at IS NULL")
        testing.expect(t,err==.None && n==2)
    }
    accounts_close(&a)
    testing.expect_value(t,server_verify(rig_root(folder),{}),0)
    db:=fmt.tprintf("%s/accounts.db",rig_root(folder))
    testing.expect(t,os.remove(db)==nil)
    testing.expect(t,server_verify(rig_root(folder),{})>0)
    testing.expect(t,os.remove(fmt.tprintf("%s/accounts.required",rig_root(folder)))==nil)
    testing.expect(t,server_verify(rig_root(folder),{})>0)
    testing.expect(t,os.write_entire_file(db,"bad")==nil)
    testing.expect(t,server_verify(rig_root(folder),{})>0)
}

@(test)
friends_share_presence_and_matches_without_team_access :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-social")
    sv:Server
    if !rig_start(t,&sv,folder,{release_open=true}) {return}
    defer server_stop(&sv)
    a,b,second:remote.Session
    for l in ([3]^remote.Session{&a,&b,&second}) {
        if !testing.expect_value(t,remote.session_open_guest(l,rig_name(&sv)),kai.Error.None) {return}
    }
    defer remote.session_close(&a)
    defer remote.session_close(&b)
    defer remote.session_close(&second)
    alice,ae:=remote.account_register(&a,"alice","Alex","Desktop")
    bob,be:=remote.account_register(&b,"bob","Alex","Laptop")
    if !testing.expect(t,ae==.None && be==.None) {return}
    testing.expect_value(t,publisher_handle(&sv,alice.user),"alice")
    testing.expect_value(t,remote.friend_request(&a,"@BOB"),kai.Error.None)
    testing.expect_value(t,remote.friend_respond(&a,bob.user,true),kai.Error.Unauthorized)
    friends,fe:=remote.friend_list(&b)
    testing.expect(t,fe==.None && len(friends)==1 && friends[0].status==.Incoming)
    testing.expect_value(t,remote.friend_respond(&b,alice.user,true),kai.Error.None)
    friends,fe=remote.friend_list(&b)
    testing.expect(t,fe==.None && len(friends)==1 && !friends[0].online && friends[0].status==.Accepted)
    testing.expect_value(t,remote.account_profile_set(&a,"Alice",true),kai.Error.None)
    friends,fe=remote.friend_list(&b)
    testing.expect(t,fe==.None && len(friends)==1 && friends[0].online && friends[0].display_name=="Alice")
    org:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&a,org,"Studio","Alice","A",sv.operator),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a,org,{id={0=1},name="project"}),kai.Error.None)
    bytes:=transmute([]u8)string("game")
    digest:=store.address_of_bytes(bytes)
    m:=kai.Release_Manifest{game_id={0=1},release_id={0=2},created_at=1,
        engine_version={0='1'},net_version=1,visibility=.Private,artifact_count=1}
    m.artifacts[0]={entry={0='a'},size=i64le(len(bytes)),digest=digest,revision=digest,tree=digest}
    testing.expect_value(t,kai.release_manifest_sign(&m,&a.identity),kai.Error.None)
    testing.expect_value(t,remote.release_publish(&a,&m,{bytes}),kai.Error.None)
    testing.expect_value(t,remote.account_recover(&second,"alice",alice.recovery_codes[1],"Other"),
                         kai.Error.None)
    _,private:=remote.release_get(&second,m.game_id)
    testing.expect_value(t,private,kai.Error.None)
    _,denied:=remote.release_get(&b,m.game_id)
    testing.expect_value(t,denied,kai.Error.Unauthorized)
    m.release_id,m.visibility={0=3},.Public
    testing.expect_value(t,kai.release_manifest_sign(&m,&second.identity),kai.Error.None)
    testing.expect_value(t,remote.release_publish(&second,&m,{bytes}),kai.Error.None)
    testing.expect_value(t,remote.account_device_revoke(&a,second.identity.key),kai.Error.None)
    _,denied=remote.release_get(&second,m.game_id)
    testing.expect(t,denied!=.None)
    l:=kai.Match_Lease{match_id={0=4},game_id=([16]u8)(m.game_id),
        release_id=([16]u8)(m.release_id),host_dh={0=5},
        epoch=1,max_players=4,current_players=1,joining_open=1}
    host:=kai.identity_make()
    kai.match_lease_sign(.Announce,&l,&host)
    ip:=kai.ip_of(net.IP4_Loopback)
    reply,he:=match_host(&sv,.Announce,&l,a.identity.key,ip)
    if !testing.expect_value(t,he,authority.Error.None) {return}
    q:=wire.Play_Join{invite_token=reply.invite_token,guest_dh={0=6}}
    admission:wire.Play_Admission
    _,je:=match_play(&sv,q,ip,&admission,b.identity.key)
    testing.expect(t,je==.None && admission.ticket.is_guest==0 &&
                   admission.ticket.account_id==([16]u8)(bob.user))
    invite :: proc(l:^remote.Session,user:kai.Principal_Id,m:kai.Match_Lease,token:[32]u8) -> kai.Error {
        return remote.friend_match_invite(l,user,kai.Game_Id(m.game_id),
            kai.Release_Id(m.release_id),kai.Match_Id(m.match_id),id_text(token),
            time.to_unix_seconds(time.now())+60)
    }
    testing.expect_value(t,invite(&a,bob.user,l,q.invite_token),kai.Error.None)
    incoming,ie:=remote.friend_invites_poll(&b)
    testing.expect(t,ie==.None && len(incoming)==1 && incoming[0].from_user==alice.user &&
                   incoming[0].invite_token==id_text(q.invite_token))
    sweep_online(&sv,time.to_unix_seconds(time.now())+61)
    n,ne:=sql_scalar(sv.accounts.db,"SELECT count(*) FROM friend_invites")
    testing.expect(t,ne==.None && n==0)
    testing.expect_value(t,invite(&a,bob.user,l,q.invite_token),kai.Error.None)
    _,_,org_error:=remote.org_read(&b,org)
    testing.expect_value(t,org_error,kai.Error.Missing)
    _,_,repo_error:=remote.refs_read(&b,org,{0=1})
    testing.expect_value(t,repo_error,kai.Error.Unauthorized)
    testing.expect_value(t,remote.friend_block(&a,"@bob",true),kai.Error.None)
    friends,fe=remote.friend_list(&a)
    testing.expect(t,fe==.None && len(friends)==1 && friends[0].status==.Blocked && !friends[0].online)
    incoming,ie=remote.friend_invites_poll(&b)
    testing.expect(t,ie==.None && len(incoming)==0)
    testing.expect_value(t,remote.friend_request(&b,"alice"),kai.Error.Unauthorized)
    testing.expect_value(t,invite(&a,bob.user,l,q.invite_token),kai.Error.Unauthorized)
    _,join_error:=match_play(&sv,q,ip,&admission,b.identity.key)
    testing.expect_value(t,join_error,authority.Error.Unauthorized)
    testing.expect_value(t,remote.friend_block(&a,bob.user,false),kai.Error.None)
    testing.expect_value(t,remote.friend_request(&b,"alice"),kai.Error.None)
    testing.expect_value(t,remote.friend_remove(&a,bob.user),kai.Error.None)
}

@(test)
account_abuse_limits :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-account-budget")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    request :: proc(sv:^Server,kind:kai.Msg,ip:kai.Ip,key:kai.Key,handle:string) -> authority.Error {
        body:=kai.writer_make(context.temp_allocator)
        kai.write_sized(&body,handle)
        if kind==.Account_Register {kai.write_sized(&body,"Name")}
        kai.write_sized(&body,"Device")
        r:=kai.Reader{data=body.data[:]}
        reply:=kai.writer_make(context.temp_allocator)
        revoke:kai.Key
        return account_transaction(sv,key,ip,kind,&r,&reply,nil,&revoke)
    }
    ip:=kai.ip_of(net.IP4_Loopback)
    for i in 0..<6 {
        e:=request(&sv,.Account_Register,ip,{0=u8(i+1)},fmt.tprintf("name%d",i))
        testing.expect_value(t,e,i==5?authority.Error.Busy:authority.Error.None)
    }
    for i in 0..<9 {
        e:=request(&sv,.Account_Pair_Request,ip,{0=u8(i+10)},"@Name0")
        testing.expect_value(t,e,i==8?authority.Error.Busy:authority.Error.None)
    }
    for i in 0..<5 {
        other:=kai.ip_of(net.IP4_Address{192,0,2,u8(i+1)})
        e:=request(&sv,.Account_Pair_Request,other,{0=u8(i+30)},"name0")
        testing.expect_value(t,e,i==4?authority.Error.Busy:authority.Error.None)
    }
    for i in 0..<53 {
        // Simulate the next minute without expiring any live requests.
        sv.accounts.pair_ips,sv.accounts.pair_users={},{}
        e:=request(&sv,.Account_Pair_Request,ip,{0=u8(i+50)},"name0")
        testing.expect_value(t,e,authority.Error.None)
    }
    n,e:=sql_scalar(sv.accounts.db,"SELECT count(*) FROM device_requests")
    testing.expect(t,e==.None && n==64)
    old,oe:=sql_scalar(sv.accounts.db,"SELECT count(*) FROM device_requests WHERE public_key=?",
                       kai.Key{0=10})
    testing.expect(t,oe==.None && old==0)
}

@(test)
account_org_io_leaves_sqlite_available :: proc(t:^testing.T) {
    sv:Server
    if !rig_start(t,&sv,base.test_folder(t,"account-org-io")) {return}
    defer server_stop(&sv)
    key:=kai.Key{0=1}
    admin:=authority.Member{key=key,name="Alice",device="Desktop"}
    if !testing.expect_value(t,authority.org_create(sv.backing,{0=1},"Studio",admin,1),
                             authority.Error.None) {return}
    Probe :: struct {a:^Accounts,b:authority.Backing,reads:int}
    probe:=Probe{a=&sv.accounts,b=sv.backing}
    sv.backing.data=&probe
    sv.backing.list=proc(data:rawptr,prefix:string,alloc:runtime.Allocator) -> (
        []string,authority.Error,
    ) {
        b:=(^Probe)(data).b
        return b.list(b.data,prefix,alloc)
    }
    sv.backing.get=proc(data:rawptr,name:string,alloc:runtime.Allocator) -> (
        []u8,authority.Version,authority.Error,
    ) {
        p:=(^Probe)(data)
        if !sync.mutex_try_lock(&p.a.lock) {return nil,{},.Busy}
        begin:=sql_run(p.a.db,"BEGIN IMMEDIATE")
        if begin==.None {sql_run(p.a.db,"ROLLBACK")}
        sync.mutex_unlock(&p.a.lock)
        if begin!=.None {return nil,{},begin}
        p.reads+=1
        return p.b.get(p.b.data,name,alloc)
    }
    defer sv.backing=probe.b
    submit :: proc(sv:^Server,key:kai.Key,kind:kai.Msg,body:kai.Writer) -> authority.Error {
        r:=kai.Reader{data=body.data[:]}
        reply:=kai.writer_make(context.temp_allocator)
        revoke:kai.Key
        return account_transaction(sv,key,{},kind,&r,&reply,nil,&revoke)
    }
    body:=kai.writer_make(context.temp_allocator)
    for value in ([3]string{"alice","Alice","Desktop"}) {kai.write_sized(&body,value)}
    testing.expect_value(t,submit(&sv,key,.Account_Register,body),authority.Error.None)
    body=kai.writer_make(context.temp_allocator)
    kai.write_value(&body,key)
    kai.write_value(&body,u8(1))
    testing.expect_value(t,submit(&sv,key,.Account_Device_Revoke,body),authority.Error.Last_Admin)
    testing.expect_value(t,probe.reads,2)
}

@(test)
accounts_require_billing_schema :: proc(t:^testing.T) {
    root:=base.test_folder(t,"accounts-schema")
    a:Accounts
    if !testing.expect(t,accounts_open(&a,root)) {return}
    version,e:=sql_scalar(a.db,"PRAGMA user_version")
    testing.expect(t,e==.None && version==2)
    count,err:=sql_scalar(a.db,"SELECT count(*) FROM org_subscriptions")
    testing.expect(t,err==.None && count==0)
    testing.expect_value(t,sql_run(a.db,"PRAGMA user_version=1"),authority.Error.None)
    accounts_close(&a)
    for verify in ([2]bool{true,false}) {
        testing.expect(t,!accounts_open(&a,root,verify))
        accounts_close(&a)
    }
}
