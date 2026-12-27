package service

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:store"
import wire "mirai:net"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:kai/remote"
import "mirai:online"
import "mirai:std/base"
import "mirai:third_party/sqlite"

@(test)
account_registration_has_one_owner :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-unique")
    sv:Rig
    if !rig_start(t,&sv,folder) {return}
    defer rig_stop(&sv)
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
            _,j.e=online.account_register(&j.l,j.handle,"Alice","First")
        },hub.server_context(sv.server))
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
    sv:Rig
    if !rig_start(t,&sv,folder,core={guests_per_address=10,cache_quota=hub.CACHE_QUOTA}) {return}
    running:=true
    defer {if running {rig_stop(&sv)}}
    sessions:[4]remote.Session
    defer {for &l in sessions {remote.session_close(&l)}}
    for &l in sessions {
        if !testing.expect_value(t,remote.session_open_guest(&l,rig_name(&sv)),kai.Error.None) {return}
    }
    first,new_pc,recovered,other:=&sessions[0],&sessions[1],&sessions[2],&sessions[3]
    reg,e:=online.account_register(first,"ALice","Alice","First")
    if !testing.expect_value(t,e,kai.Error.None) {return}
    testing.expect(t,reg.confirmation_required)
    testing.expect_value(t,online.account_device_revoke(first,first.identity.key),kai.Error.Unauthorized)
    key:=new_pc.identity.key
    req,pe:=online.account_pair_request(new_pc,"@Alice","Second")
    if !testing.expect_value(t,pe,kai.Error.None) {return}
    me,me_error:=online.account_me(first)
    testing.expect(t,me_error==.None && len(me.pending)==1 && me.pending[0].public_key==key &&
                   me.pending[0].request_id==req.request_id && me.handle=="alice")
    for _ in 0..<online.PAIR_ATTEMPTS {
        testing.expect_value(t,online.account_pair_approve(first,req.request_id,key,"bad",true),
                             kai.Error.Unauthorized)
    }
    approve :: proc(l:^remote.Session,q:online.Pair_Request,k:kai.Key) -> kai.Error {
        return online.account_pair_approve(l,q.request_id,k,q.short_code,true)
    }
    testing.expect_value(t,approve(first,req,key),kai.Error.Unauthorized)
    req,pe=online.account_pair_request(new_pc,"alice","Second")
    testing.expect_value(t,pe,kai.Error.None)
    sync.mutex_lock(&sv.accounts.lock)
    testing.expect_value(t,sql_run(sv.accounts.db,"UPDATE device_requests SET expires_at=1"),
                         authority.Error.None)
    sync.mutex_unlock(&sv.accounts.lock)
    testing.expect_value(t,approve(first,req,key),kai.Error.Expired)
    req,pe=online.account_pair_request(new_pc,"alice","Second")
    testing.expect_value(t,pe,kai.Error.None)
    testing.expect_value(t,approve(first,req,other.identity.key),kai.Error.Unauthorized)
    testing.expect_value(t,approve(other,req,key),kai.Error.Unauthorized)
    testing.expect_value(t,approve(first,req,key),kai.Error.None)
    testing.expect_value(t,approve(first,req,key),kai.Error.Unauthorized)
    code:=reg.recovery_codes[0]
    testing.expect_value(t,online.account_recover(recovered,"alice",code,""),kai.Error.Invalid_Argument)
    testing.expect_value(t,online.account_recover(recovered,"alice",code,"Third"),kai.Error.None)
    testing.expect_value(t,online.account_recover(other,"alice",code,"Fourth"),kai.Error.Unauthorized)
    online.account_codes_saved(&reg)
    testing.expect(t,!reg.confirmation_required && reg.recovery_codes[0]=="")
    me,me_error=online.account_me(new_pc)
    testing.expect(t,me_error==.None && me.user==reg.user && len(me.devices)==3 && len(me.pending)==0)
    team:=kai.random_id(kai.Team_Id)
    testing.expect_value(t,remote.team_create(first,team,"studio","Studio"),kai.Error.None)
    testing.expect_value(t,remote.repo_create(new_pc,{owner=authority.team_owner(team),id={0=1},name="project"}),kai.Error.None)
    cached,_,ce:=remote.team_read(new_pc,team)
    testing.expect(t,ce==.None && authority.team_role(&cached,reg.user)==.Admin)
    testing.expect_value(t,remote.team_member_remove(new_pc,team,reg.user),kai.Error.Unauthorized)
    testing.expect_value(t,remote.watch(new_pc,team),kai.Error.None)
    testing.expect_value(t,remote.live_open(new_pc,{0=1},{0=2},{0=3}),kai.Error.None)
    // A long-running request sharing the sweep fence must not delay revocation.
    sync.rw_mutex_shared_lock(&sv.fence)
    revoke_error:=online.account_device_revoke(first,key)
    sync.rw_mutex_shared_unlock(&sv.fence)
    testing.expect_value(t,revoke_error,kai.Error.None)
    live,le:=remote.live_list(first,{0=1})
    testing.expect(t,le==.None && len(live)==0)
    _,disconnected:=online.account_me(new_pc)
    testing.expect(t,disconnected!=.None)
    o,oe:=authority.team_read(sv.backing,team)
    _,active:=authority.device_lookup(sv.backing,key)
    testing.expect(t,oe==.None && active && o.members[0].user==reg.user)
    snapshot:=fmt.tprintf("%s/accounts.db",folder)
    // An interrupted backup may already own the state directory without a database.
    previous:=fmt.tprintf("%s/previous.db",folder)
    state:=fmt.tprintf("%s.state",previous)
    marker:=fmt.tprintf("%s/keep",state)
    testing.expect_value(t,os.make_directory(state),nil)
    testing.expect_value(t,os.write_entire_file(marker,"previous"),nil)
    testing.expect_value(t,hub.server_checkpoint(sv.server,previous),authority.Error.Exists)
    testing.expect(t,!os.exists(previous) && os.is_file(marker))
    testing.expect_value(t,hub.server_checkpoint(sv.server,snapshot),authority.Error.None)
    checkpoint:=hub.Folder{root=fmt.tprintf("%s.state",snapshot)}
    saved,read:=authority.team_read(hub.folder_backing(&checkpoint),team)
    repo,re:=authority.repo_read(hub.folder_backing(&checkpoint),{0=1})
    testing.expect(t,read==.None && saved.members[0].user==reg.user && re==.None && repo.owner==authority.team_owner(team))
    testing.expect_value(t,remote.watch(first,team),kai.Error.None)
    testing.expect_value(t,remote.live_open(first,{0=1},{0=2},{0=3}),kai.Error.None)
    testing.expect_value(t,remote.watch(recovered,team),kai.Error.None)
    _,joined:=remote.live_join(recovered,{0=1},first.identity.key,{0=7})
    testing.expect_value(t,joined,kai.Error.None)
    testing.expect_value(t,online.account_device_revoke(first,recovered.identity.key),kai.Error.None)
    live,le=remote.live_list(first,{0=1})
    testing.expect(t,le==.None && len(live)==0)
    testing.expect_value(t,online.account_device_revoke(first,first.identity.key,true),
                         kai.Error.Unauthorized)
    rig_stop(&sv)
    running=false
    a:Accounts
    if testing.expect(t,accounts_open(&a,folder)=="") {
        n,err:=sql_scalar(a.db,"SELECT count(*) FROM devices WHERE revoked_at IS NULL")
        testing.expect(t,err==.None && n==2)
    }
    accounts_close(&a)
    testing.expect_value(t,rig_verify(folder),0)
    db:=fmt.tprintf("%s/accounts.db",hub.rig_root(folder))
    testing.expect(t,os.remove(db)==nil)
    testing.expect(t,rig_verify(folder)>0)
    testing.expect(t,os.remove(fmt.tprintf("%s/accounts.required",hub.rig_root(folder)))==nil)
    testing.expect(t,rig_verify(folder)>0)
    testing.expect(t,os.write_entire_file(db,"bad")==nil)
    testing.expect(t,rig_verify(folder)>0)
}

@(test)
friends_share_presence_and_matches_without_team_access :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-social")
    sv:Rig
    if !rig_start(t,&sv,folder,{release_open=true}) {return}
    defer rig_stop(&sv)
    a,b,second:remote.Session
    for l in ([3]^remote.Session{&a,&b,&second}) {
        if !testing.expect_value(t,remote.session_open_guest(l,rig_name(&sv)),kai.Error.None) {return}
    }
    defer remote.session_close(&a)
    defer remote.session_close(&b)
    defer remote.session_close(&second)
    alice,ae:=online.account_register(&a,"alice","Alex","Desktop")
    bob,be:=online.account_register(&b,"bob","Alex","Laptop")
    if !testing.expect(t,ae==.None && be==.None) {return}
    testing.expect_value(t,publisher_handle(&sv,alice.user),"alice")
    testing.expect_value(t,online.account_watch(&a),kai.Error.None)
    testing.expect_value(t,online.account_watch(&b),kai.Error.None)
    testing.expect_value(t,online.friend_request(&a,"@BOB"),kai.Error.None)
    expect_account_event(t,&b)
    expect_account_event(t,&a)
    testing.expect_value(t,online.friend_respond(&a,bob.user,true),kai.Error.Unauthorized)
    friends,fe:=online.friend_list(&b)
    testing.expect(t,fe==.None && len(friends)==1 && friends[0].status==.Incoming)
    testing.expect_value(t,online.friend_respond(&b,alice.user,true),kai.Error.None)
    expect_account_event(t,&a)
    expect_account_event(t,&b)
    friends,fe=online.friend_list(&b)
    testing.expect(t,fe==.None && len(friends)==1 && !friends[0].online && friends[0].status==.Accepted)
    testing.expect_value(t,online.account_profile_set(&a,"Alice",true),kai.Error.None)
    expect_account_event(t,&a)
    expect_account_event(t,&b)
    friends,fe=online.friend_list(&b)
    testing.expect(t,fe==.None && len(friends)==1 && friends[0].online && friends[0].display_name=="Alice")
    team:=kai.random_id(kai.Team_Id)
    testing.expect_value(t,remote.team_create(&a,team,"studio","Studio"),kai.Error.None)
    testing.expect_value(t,remote.repo_create(&a,{owner=authority.team_owner(team),id={0=1},name="project"}),kai.Error.None)
    bytes:=transmute([]u8)string("game")
    digest:=store.address_of_bytes(bytes)
    m:=online.Release_Manifest{game_id={0=1},release_id={0=2},created_at=1,
        engine_version={0='1'},net_version=1,visibility=.Private,artifact_count=1}
    m.artifacts[0]={entry={0='a'},size=i64le(len(bytes)),digest=digest,revision=digest,tree=digest}
    testing.expect_value(t,online.release_manifest_sign(&m,&a.identity),kai.Error.None)
    testing.expect_value(t,online.release_publish(&a,&m,{bytes}),kai.Error.None)
    testing.expect_value(t,online.account_recover(&second,"alice",alice.recovery_codes[1],"Other"),
                         kai.Error.None)
    expect_account_event(t,&a)
    _,private:=online.release_get(&second,m.game_id)
    testing.expect_value(t,private,kai.Error.None)
    _,denied:=online.release_get(&b,m.game_id)
    testing.expect_value(t,denied,kai.Error.Unauthorized)
    m.release_id,m.visibility={0=3},.Public
    testing.expect_value(t,online.release_manifest_sign(&m,&second.identity),kai.Error.None)
    testing.expect_value(t,online.release_publish(&second,&m,{bytes}),kai.Error.None)
    testing.expect_value(t,online.account_device_revoke(&a,second.identity.key),kai.Error.None)
    expect_account_event(t,&a)
    _,denied=online.release_get(&second,m.game_id)
    testing.expect(t,denied!=.None)
    l:=online.Match_Lease{match_id={0=4},game_id=([16]u8)(m.game_id),
        release_id=([16]u8)(m.release_id),host_dh={0=5},
        epoch=1,max_players=4,current_players=1,joining_open=1}
    host:=kai.identity_make()
    online.match_lease_sign(.Announce,&l,&host)
    ip:=kai.ip_of(net.IP4_Loopback)
    reply,he:=match_host(&sv,.Announce,&l,a.identity.key,ip)
    if !testing.expect_value(t,he,authority.Error.None) {return}
    expect_account_event(t,&a)
    q:=wire.Play_Join{invite_token=reply.invite_token,guest_dh={0=6}}
    admission:wire.Play_Admission
    _,je:=match_play(&sv,q,ip,&admission,b.identity.key)
    testing.expect(t,je==.None && admission.ticket.is_guest==0 &&
                   admission.ticket.account_id==([16]u8)(bob.user))
    match:=online.Match_Id(l.match_id)
    me,err:=online.account_me(&a)
    testing.expect(t,err==.None && me.active_match==online.Account_Match{
        match,m.game_id,m.release_id,true})
    testing.expect_value(t,online.friend_match_invite(&b,alice.user,match),kai.Error.Unauthorized)
    testing.expect_value(t,online.friend_match_invite(&a,bob.user,match,60),kai.Error.None)
    expect_account_event(t,&a)
    expect_account_event(t,&b)
    incoming,ie:=online.friend_invites_poll(&b)
    testing.expect(t,ie==.None && len(incoming)==1 && incoming[0].from_user==alice.user &&
                   incoming[0].invite_token==hub.id_text(q.invite_token))
    sync.mutex_lock(&sv.accounts.lock)
    testing.expect_value(t,sql_run(sv.accounts.db,"UPDATE friend_invites SET expires_at=1"),
                         authority.Error.None)
    sync.mutex_unlock(&sv.accounts.lock)
    service_sweep(&sv,sv.server,time.to_unix_seconds(time.now()))
    n,ne:=sql_scalar(sv.accounts.db,"SELECT count(*) FROM friend_invites")
    testing.expect(t,ne==.None && n==0)
    testing.expect_value(t,online.friend_match_invite(&a,bob.user,match,60),kai.Error.None)
    expect_account_event(t,&a)
    expect_account_event(t,&b)
    _,_,team_error:=remote.team_read(&b,team)
    testing.expect_value(t,team_error,kai.Error.Missing)
    _,_,repo_error:=remote.refs_read(&b,{0=1})
    testing.expect_value(t,repo_error,kai.Error.Unauthorized)
    testing.expect_value(t,online.friend_block(&a,"@bob",true),kai.Error.None)
    expect_account_event(t,&a)
    expect_account_event(t,&b)
    friends,fe=online.friend_list(&a)
    testing.expect(t,fe==.None && len(friends)==1 && friends[0].status==.Blocked && !friends[0].online)
    incoming,ie=online.friend_invites_poll(&b)
    testing.expect(t,ie==.None && len(incoming)==0)
    testing.expect_value(t,online.friend_request(&b,"alice"),kai.Error.Unauthorized)
    testing.expect_value(t,online.friend_match_invite(&a,bob.user,match,60),kai.Error.Unauthorized)
    _,join_error:=match_play(&sv,q,ip,&admission,b.identity.key)
    testing.expect_value(t,join_error,authority.Error.Unauthorized)
    l.current_players=l.max_players
    online.match_lease_sign(.Renew,&l,&host)
    _,renewed:=match_host(&sv,.Renew,&l,a.identity.key,ip)
    testing.expect_value(t,renewed,authority.Error.None)
    expect_account_event(t,&a)
    me,err=online.account_me(&a)
    testing.expect(t,err==.None && me.active_match.match_id==match && !me.active_match.joinable)
    online.match_lease_sign(.Close,&l,&host)
    _,closed:=match_host(&sv,.Close,&l,a.identity.key,ip)
    testing.expect_value(t,closed,authority.Error.None)
    expect_account_event(t,&a)
    me,err=online.account_me(&a)
    testing.expect(t,err==.None && me.active_match=={})
    testing.expect_value(t,online.friend_block(&a,bob.user,false),kai.Error.None)
    testing.expect_value(t,online.friend_request(&b,"alice"),kai.Error.None)
    testing.expect_value(t,online.friend_remove(&a,bob.user),kai.Error.None)
}

@(test)
account_abuse_limits :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-account-budget")
    sv:Rig
    if !rig_start(t,&sv,folder) {return}
    defer rig_stop(&sv)
    request :: proc(sv:^Rig,kind:online.Msg,ip:kai.Ip,key:kai.Key,handle:string) -> authority.Error {
        body:=kai.writer_make(context.temp_allocator)
        kai.write_sized(&body,handle)
        if kind==.Account_Register {kai.write_sized(&body,"Name")}
        kai.write_sized(&body,"Device")
        r:=kai.Reader{data=body.data[:]}
        reply:=kai.writer_make(context.temp_allocator)
        change:Account_Change
        return account_transaction(sv,key,ip,kind,&r,&reply,nil,&change)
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
account_team_io_leaves_sqlite_available :: proc(t:^testing.T) {
    sv:Rig
    if !rig_start(t,&sv,base.test_folder(t,"account-team-io")) {return}
    defer rig_stop(&sv)
    key:=kai.Key{0=1}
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
    submit :: proc(sv:^Rig,key:kai.Key,kind:online.Msg,body:kai.Writer) -> authority.Error {
        r:=kai.Reader{data=body.data[:]}
        reply:=kai.writer_make(context.temp_allocator)
        change:Account_Change
        return account_transaction(sv,key,{},kind,&r,&reply,nil,&change)
    }
    body:=kai.writer_make(context.temp_allocator)
    for value in ([3]string{"alice","Alice","Desktop"}) {kai.write_sized(&body,value)}
    testing.expect_value(t,submit(&sv,key,.Account_Register,body),authority.Error.None)
    testing.expect_value(t,authority.team_create(probe.b,{0=1},"studio","Studio",key,1),authority.Error.None)
    body=kai.writer_make(context.temp_allocator)
    kai.write_value(&body,key)
    kai.write_value(&body,u8(1))
    testing.expect_value(t,submit(&sv,key,.Account_Device_Revoke,body),authority.Error.Last_Admin)
    testing.expect(t,probe.reads>=2)
}

// What is wrong with accounts.db is said as it is: an incompatible schema names both versions.
@(test)
accounts_say_why_they_do_not_open :: proc(t:^testing.T) {
    root:=base.test_folder(t,"accounts-schema")
    a:Accounts
    if !testing.expect_value(t,accounts_open(&a,root),"") {return}
    version,e:=sql_scalar(a.db,"PRAGMA user_version")
    testing.expect(t,e==.None && version==ACCOUNT_VERSION)
    accounts_close(&a)
    path:=fmt.tprintf("%s/accounts.db",root)
    whole,re:=os.read_entire_file(path,context.temp_allocator)
    testing.expect(t,re==nil)
    for x in ([]struct{what,sql:string,said:[2]string}{
        {"older","PRAGMA user_version=2",{"version 2","reads 3"}},
        {"newer","PRAGMA user_version=4",{"version 4","newer server"}},
        {"damaged","",{"damaged","backup"}},
        {"a folder","",{"does not open","access"}},
        {"gone","",{"is gone","backup"}},
    }) {
        switch {
        case x.sql!="":
            db:^sqlite.Db
            testing.expect_value(t,sqlite.open_v2(fmt.ctprint(path),&db,sqlite.OPEN_READWRITE,nil),sqlite.OK)
            testing.expect_value(t,sql_run(db,x.sql),authority.Error.None)
            sqlite.close_v2(db)
        case:
            for end in ([3]string{"","-wal","-shm"}) {os.remove(fmt.tprintf("%s%s",path,end))}
            if x.what=="damaged" {testing.expect(t,os.write_entire_file(path,strings.repeat("no database ",100,context.temp_allocator))==nil)}
            if x.what=="a folder" {testing.expect(t,os.make_directory(path)==nil)}
        }
        for verify in ([2]bool{true,false}) {
            why:=accounts_open(&a,root,verify)
            accounts_close(&a)
            for said in x.said {testing.expectf(t,strings.contains(why,said),"%s: %s",x.what,why)}
            testing.expectf(t,!strings.contains(why,"--migrate"),"%s: %s",x.what,why)
        }
    }
    testing.expect(t,os.write_entire_file(path,whole)==nil)
    testing.expect_value(t,accounts_open(&a,root),"")
    accounts_close(&a)
}

// The build cache of a team knows a device its account recovered, until the
// account revokes it.
@(test)
ddc_producers_follow_their_account :: proc(t:^testing.T) {
    sv:Rig
    if !rig_start(t,&sv,base.test_folder(t,"account-ddc")) {return}
    defer rig_stop(&sv)
    a,second:remote.Session
    for l in ([2]^remote.Session{&a,&second}) {
        if !testing.expect_value(t,remote.session_open_guest(l,rig_name(&sv)),kai.Error.None) {return}
    }
    defer remote.session_close(&a)
    defer remote.session_close(&second)
    reg,e:=online.account_register(&a,"alice","Alice","Desktop")
    if !testing.expect_value(t,e,kai.Error.None) {return}
    team:=kai.random_id(kai.Team_Id)
    tool:=store.Hash{0=1}
    testing.expect_value(t,remote.team_create(&a,team,"studio","Studio"),kai.Error.None)
    testing.expect_value(t,online.account_recover(&second,"alice",reg.recovery_codes[0],"PC"),kai.Error.None)
    testing.expect_value(t,remote.watch(&second,team),kai.Error.None)
    testing.expect_value(t,remote.cache_holds(&second,team,tool),kai.Error.None)
    out:[kai.SOURCES_MAX]kai.Cache_Source
    n,_:=remote.cache_sources(&a,team,{0=2},true,&out)
    testing.expect_value(t,n,0)
    n,_=remote.cache_sources(&a,team,tool,true,&out)
    testing.expect_value(t,n,1)
    testing.expect_value(t,online.account_device_revoke(&a,second.identity.key),kai.Error.None)
    n,e=remote.cache_sources(&a,team,tool,true,&out)
    testing.expect(t,e==.None && n==0)
    sync.mutex_lock(&sv.lock)
    testing.expect_value(t,len(sv.ddc_peers),0)
    sync.mutex_unlock(&sv.lock)
}

@(private)
expect_account_event :: proc(t:^testing.T,l:^remote.Session,loc:=#caller_location) {
    event,e:=remote.event_wait(l,2*time.Second)
    testing.expect(t,e==.None && event.kind==.Account && !event.lost && event.team=={},loc=loc)
}

@(test)
account_watches_hold_separate_seats_and_report_first_and_last_device :: proc(t:^testing.T) {
    sv:Rig
    if !rig_start(t,&sv,base.test_folder(t,"watch-seats"),
                  core={connections=1,guests=1,guests_per_address=1,accounts=3}) {return}
    defer rig_stop(&sv)
    name:=rig_name(&sv)
    a,b,extra,guest:remote.Session
    defer remote.session_close(&a)
    defer remote.session_close(&b)
    defer remote.session_close(&extra)
    defer remote.session_close(&guest)
    if !testing.expect_value(t,remote.session_open_guest(&a,name),kai.Error.None) {return}
    alice,ae:=online.account_register(&a,"alice","Alice","Desktop")
    if !testing.expect_value(t,ae,kai.Error.None) {return}
    testing.expect_value(t,online.account_profile_set(&a,"Alice",true),kai.Error.None)
    if !testing.expect_value(t,online.account_watch(&a),kai.Error.None) {return}
    if !testing.expect_value(t,remote.session_open_guest(&b,name),kai.Error.None) {return}
    bob,be:=online.account_register(&b,"bob","Bob","PC")
    if !testing.expect_value(t,be,kai.Error.None) {return}
    testing.expect_value(t,online.account_profile_set(&b,"Bob",true),kai.Error.None)
    testing.expect_value(t,online.friend_request(&b,"alice"),kai.Error.None)
    expect_account_event(t,&a)
    testing.expect_value(t,online.friend_respond(&a,bob.user,true),kai.Error.None)
    expect_account_event(t,&a)
    check :: proc(t:^testing.T,l:^remote.Session,on:bool,loc:=#caller_location) {
        rows,e:=online.friend_list(l)
        testing.expect(t,e==.None && len(rows)==1 && rows[0].online==on,loc=loc)
    }
    check(t,&a,false)
    if !testing.expect_value(t,online.account_watch(&b),kai.Error.None) {return}
    expect_account_event(t,&a)
    check(t,&a,true)
    check(t,&b,true)
    if !testing.expect_value(t,remote.session_open_guest(&guest,name),kai.Error.None) {return}
    testing.expect_value(t,online.account_watch(&guest),kai.Error.Unauthorized)
    if !testing.expect_value(t,remote.session_open(&extra,name,b.identity),kai.Error.None) {return}
    testing.expect_value(t,online.account_watch(&extra),kai.Error.None)
    remote.session_close(&b)
    check(t,&a,true)
    remote.session_close(&extra)
    expect_account_event(t,&a)
    check(t,&a,false)
    kai.conn_close(a.c)
    lost,reconnected:=remote.event_wait(&a,time.Second,3*time.Second)
    testing.expect(t,reconnected==.None && lost.lost && lost.team=={})
    request,e:=online.account_pair_request(&guest,"alice","New")
    if !testing.expect_value(t,e,kai.Error.None) {return}
    expect_account_event(t,&a)
    testing.expect_value(t,online.account_pair_watch(&guest),kai.Error.None)
    testing.expect_value(t,online.account_pair_approve(&a,request.request_id,guest.identity.key,
                         request.short_code,true),kai.Error.None)
    expect_account_event(t,&guest)
    expect_account_event(t,&a)
    me,read:=online.account_me(&guest)
    testing.expect(t,read==.None && me.user==alice.user)
}

// The hub goes on while the database of accounts is busy: an event of the account itself arrives,
// and its friends hear once their list can be read.
@(test)
friends_are_read_without_the_lock_of_the_hub :: proc(t:^testing.T) {
    sv:Rig
    if !rig_start(t,&sv,base.test_folder(t,"friends-lock")) {return}
    defer rig_stop(&sv)
    a,b:remote.Session
    defer remote.session_close(&a)
    defer remote.session_close(&b)
    for l in ([2]^remote.Session{&a,&b}) {
        if !testing.expect_value(t,remote.session_open_guest(l,rig_name(&sv)),kai.Error.None) {return}
    }
    alice,ae:=online.account_register(&a,"alice","Alice","Desktop")
    bob,be:=online.account_register(&b,"bob","Bob","PC")
    if !testing.expect(t,ae==.None && be==.None) {return}
    testing.expect_value(t,online.friend_request(&a,"bob"),kai.Error.None)
    testing.expect_value(t,online.friend_respond(&b,alice.user,true),kai.Error.None)
    testing.expect_value(t,online.account_watch(&a),kai.Error.None)
    testing.expect_value(t,online.account_watch(&b),kai.Error.None)
    Change :: struct {sv:^Service,user:kai.Principal_Id}
    change:=Change{&sv,alice.user}
    sync.mutex_lock(&sv.accounts.lock)
    worker:=thread.create_and_start_with_poly_data(&change,proc(c:^Change) {
        account_changed(c.sv,{user=c.user,profile=true})
        free_all(context.temp_allocator)
    })
    // The outbox needs the lock of the hub to send this.
    expect_account_event(t,&a)
    sync.mutex_unlock(&sv.accounts.lock)
    expect_account_event(t,&b)
    thread.join(worker)
    thread.destroy(worker)
    testing.expect(t,bob.user!=alice.user)
}

@(test)
account_registration_keeps_the_kai_project_owner :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-existing-user")
    sv:Rig
    if !rig_start(t,&sv,folder,core={open=true}) {return}
    defer rig_stop(&sv)
    l:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&l,rig_name(&sv)),kai.Error.None) {return}
    defer remote.session_close(&l)
    user,e:=remote.user_register(&l,"ana","Ana","Mac")
    if !testing.expect_value(t,e,kai.Error.None) {return}
    repo:=authority.Repo{id={0=1},owner=authority.user_owner(user),name="game"}
    testing.expect_value(t,remote.repo_create(&l,repo),kai.Error.None)
    registration,re:=online.account_register(&l,"ana","Ana","Mac")
    if !testing.expect_value(t,re,kai.Error.None) {return}
    testing.expect_value(t,registration.user,user)
    testing.expect_value(t,authority.user_of(sv.backing,l.identity.key),user)
    testing.expect_value(t,authority.repo_role(sv.backing,&repo,registration.user),kai.Role.Admin)
}
