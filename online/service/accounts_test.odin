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

// Mirai knows its users by the documents of the server alone: a device of no
// account asks nothing, one its account links is of it at once, and one the
// account revokes is out of both.
@(test)
accounts_are_those_of_the_server :: proc(t:^testing.T) {
    sv:Rig
    if !rig_start(t,&sv,base.test_folder(t,"one-account")) {return}
    defer rig_stop(&sv)
    a,phone:remote.Session
    defer remote.session_close(&a)
    defer remote.session_close(&phone)
    for l in ([2]^remote.Session{&a,&phone}) {
        if !testing.expect_value(t,remote.session_open_guest(l,rig_name(&sv)),kai.Error.None) {return}
        _,me:=online.account_me(l)
        _,friends:=online.friend_list(l)
        for e in ([5]kai.Error{me,friends,online.friend_request(l,"alice"),online.account_presence_set(l,true),
                               online.account_watch(l)}) {testing.expect_value(t,e,kai.Error.Unauthorized)}
    }
    alice:=rig_join(t,&sv,&a,"alice")
    me,e:=online.account_me(&a)
    testing.expect(t,e==.None && me=={})
    testing.expect_value(t,online.account_presence_set(&a,true),kai.Error.None)
    if !rig_pair(t,&a,&phone,"Phone") {return}
    me,e=online.account_me(&phone)
    testing.expect(t,e==.None && me.presence_opt_in,"what an account chose is of all its devices")
    for text in ([]string{"","a","no spaces","nobody"}) {
        testing.expect(t,online.friend_request(&a,text)!=.None,text)
    }
    testing.expect_value(t,online.friend_request(&a,"@ALICE"),kai.Error.Invalid_Argument)
    testing.expect_value(t,online.friend_block(&a,kai.Principal_Id{0=9},true),kai.Error.Missing)
    testing.expect_value(t,remote.user_device_revoke(&a,phone.identity.key),kai.Error.None)
    _,e=online.account_me(&phone)
    testing.expect(t,e!=.None)
    testing.expect_value(t,authority.user_of(sv.backing,a.identity.key),alice)
}

@(test)
social_state_is_checkpointed_and_verified :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-accounts")
    sv:Rig
    if !rig_start(t,&sv,folder) {return}
    running:=true
    defer {if running {rig_stop(&sv)}}
    a,b:remote.Session
    defer remote.session_close(&a)
    defer remote.session_close(&b)
    for l in ([2]^remote.Session{&a,&b}) {
        if !testing.expect_value(t,remote.session_open_guest(l,rig_name(&sv)),kai.Error.None) {return}
    }
    alice:=rig_join(t,&sv,&a,"alice")
    rig_join(t,&sv,&b,"bob")
    testing.expect_value(t,online.friend_request(&a,"bob"),kai.Error.None)
    testing.expect_value(t,online.friend_respond(&b,alice,true),kai.Error.None)
    // An interrupted backup may already own the state directory without a database.
    previous:=fmt.tprintf("%s/previous.db",folder)
    state:=fmt.tprintf("%s.state",previous)
    marker:=fmt.tprintf("%s/keep",state)
    testing.expect_value(t,os.make_directory(state),nil)
    testing.expect_value(t,os.write_entire_file(marker,"previous"),nil)
    testing.expect_value(t,hub.server_checkpoint(sv.server,previous),authority.Error.Exists)
    testing.expect(t,!os.exists(previous) && os.is_file(marker))
    snapshot:=fmt.tprintf("%s/snapshot",folder)
    testing.expect_value(t,os.make_directory(snapshot),nil)
    db:=fmt.tprintf("%s/accounts.db",snapshot)
    testing.expect_value(t,hub.server_checkpoint(sv.server,db),authority.Error.None)
    checkpoint:=hub.Folder{root=fmt.tprintf("%s.state",db)}
    saved,read:=authority.user_read(hub.folder_backing(&checkpoint),alice)
    testing.expect(t,read==.None && saved.handle=="alice" && len(saved.devices)==1)
    copied:Accounts
    if testing.expect_value(t,accounts_open(&copied,snapshot),"") {
        n,e:=sql_scalar(copied.db,"SELECT count(*) FROM friendships WHERE status=1")
        testing.expect(t,e==.None && n==1)
        // Nothing of who a user is has a copy here.
        n,e=sql_scalar(copied.db,`SELECT count(*) FROM sqlite_master WHERE type='table'
            AND name NOT IN ('social_settings','friendships','blocks','friend_invites')`)
        testing.expect(t,e==.None && n==0)
    }
    accounts_close(&copied)
    rig_stop(&sv)
    running=false
    testing.expect_value(t,rig_verify(folder),0)
    path:=fmt.tprintf("%s/accounts.db",hub.rig_root(folder))
    testing.expect(t,os.remove(path)==nil)
    testing.expect(t,rig_verify(folder)>0)
    testing.expect(t,os.write_entire_file(path,"bad")==nil)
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
    // Handles keep their case and are found in any.
    alice,bob:=rig_join(t,&sv,&a,"Alice","Alex"),rig_join(t,&sv,&b,"bob","Alex")
    testing.expect_value(t,publisher_handle(&sv,alice),"Alice")
    testing.expect_value(t,online.account_watch(&a),kai.Error.None)
    testing.expect_value(t,online.account_watch(&b),kai.Error.None)
    testing.expect_value(t,online.friend_request(&a,"@BOB"),kai.Error.None)
    expect_account_event(t,&b)
    expect_account_event(t,&a)
    testing.expect_value(t,online.friend_respond(&a,bob,true),kai.Error.Unauthorized)
    friends,fe:=online.friend_list(&b)
    testing.expect(t,fe==.None && len(friends)==1 && friends[0].status==.Incoming)
    testing.expect_value(t,online.friend_respond(&b,alice,true),kai.Error.None)
    expect_account_event(t,&a)
    expect_account_event(t,&b)
    friends,fe=online.friend_list(&b)
    testing.expect(t,fe==.None && len(friends)==1 && !friends[0].online && friends[0].status==.Accepted)
    testing.expect_value(t,authority.user_profile(sv.backing,alice,a.identity.key,"Alice","Desktop"),authority.Error.None)
    testing.expect_value(t,online.account_presence_set(&a,true),kai.Error.None)
    expect_account_event(t,&a)
    expect_account_event(t,&b)
    friends,fe=online.friend_list(&b)
    testing.expect(t,fe==.None && len(friends)==1 && friends[0].online && friends[0].display_name=="Alice" &&
                   friends[0].handle=="Alice")
    team:=kai.random_id(kai.Team_Id)
    testing.expect_value(t,remote.team_create(&a,team,"studio","Studio"),kai.Error.None)
    testing.expect_value(t,remote.repo_create(&a,{owner=authority.team_owner(team),id={0=1},name="project"}),kai.Error.None)
    bytes:=transmute([]u8)string("game")
    digest:=store.address_of_bytes(bytes)
    m:=online.Release_Manifest{game_id={0=1},release_id={0=2},publisher=alice,created_at=1,
        engine_version={0='1'},net_version=1,visibility=.Private,artifact_count=1}
    m.artifacts[0]={entry={0='a'},size=i64le(len(bytes)),digest=digest,revision=digest,tree=digest}
    testing.expect_value(t,online.release_manifest_sign(&m,&a.identity),kai.Error.None)
    testing.expect_value(t,online.release_publish(&a,&m,{bytes}),kai.Error.None)
    if !rig_pair(t,&a,&second,"Other") {return}
    expect_account_event(t,&a)
    _,private:=online.release_get(&second,m.game_id)
    testing.expect_value(t,private,kai.Error.None)
    _,denied:=online.release_get(&b,m.game_id)
    testing.expect_value(t,denied,kai.Error.Unauthorized)
    m.release_id,m.visibility={0=3},.Public
    testing.expect_value(t,online.release_manifest_sign(&m,&second.identity),kai.Error.None)
    testing.expect_value(t,online.release_publish(&second,&m,{bytes}),kai.Error.None)
    testing.expect_value(t,remote.user_device_revoke(&a,second.identity.key),kai.Error.None)
    expect_account_event(t,&a)
    _,denied=online.release_get(&second,m.game_id)
    testing.expect(t,denied!=.None,"a device its account revoked is out of Mirai too")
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
                   admission.ticket.account_id==([16]u8)(bob))
    match:=online.Match_Id(l.match_id)
    me,err:=online.account_me(&a)
    testing.expect(t,err==.None && me.active_match==online.Account_Match{
        match,m.game_id,m.release_id,true})
    testing.expect_value(t,online.friend_match_invite(&b,alice,match),kai.Error.Unauthorized)
    testing.expect_value(t,online.friend_match_invite(&a,bob,match,60),kai.Error.None)
    expect_account_event(t,&a)
    expect_account_event(t,&b)
    incoming,ie:=online.friend_invites_poll(&b)
    testing.expect(t,ie==.None && len(incoming)==1 && incoming[0].from_user==alice &&
                   incoming[0].invite_token==hub.id_text(q.invite_token))
    sync.mutex_lock(&sv.accounts.lock)
    testing.expect_value(t,sql_run(sv.accounts.db,"UPDATE friend_invites SET expires_at=1"),
                         authority.Error.None)
    sync.mutex_unlock(&sv.accounts.lock)
    service_sweep(&sv,sv.server,time.to_unix_seconds(time.now()))
    n,ne:=sql_scalar(sv.accounts.db,"SELECT count(*) FROM friend_invites")
    testing.expect(t,ne==.None && n==0)
    testing.expect_value(t,online.friend_match_invite(&a,bob,match,60),kai.Error.None)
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
    testing.expect_value(t,online.friend_match_invite(&a,bob,match,60),kai.Error.Unauthorized)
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
    testing.expect_value(t,online.friend_block(&a,bob,false),kai.Error.None)
    testing.expect_value(t,online.friend_request(&b,"alice"),kai.Error.None)
    testing.expect_value(t,online.friend_remove(&a,bob),kai.Error.None)
}

// No document is read with the database held: a slow disk keeps no friend waiting.
@(test)
documents_are_read_without_the_database :: proc(t:^testing.T) {
    sv:Rig
    if !rig_start(t,&sv,base.test_folder(t,"account-io")) {return}
    defer rig_stop(&sv)
    key:=kai.Key{0=1}
    alice:=docs_user(t,sv.backing,key,"alice")
    docs_user(t,sv.backing,{0=2},"bob")
    Probe :: struct {a:^Accounts,b:authority.Backing,reads:int}
    probe:=Probe{a=&sv.accounts,b=sv.backing}
    sv.backing.data=&probe
    sv.backing.get=proc(data:rawptr,name:string,alloc:runtime.Allocator) -> ([]u8,authority.Version,authority.Error) {
        p:=(^Probe)(data)
        if !sync.mutex_try_lock(&p.a.lock) {return nil,{},.Busy}
        sync.mutex_unlock(&p.a.lock)
        p.reads+=1
        return p.b.get(p.b.data,name,alloc)
    }
    defer sv.backing=probe.b
    submit :: proc(sv:^Rig,key:kai.Key,kind:online.Msg,text:="") -> authority.Error {
        body,reply:=kai.writer_make(context.temp_allocator),kai.writer_make(context.temp_allocator)
        if text!="" {kai.write_sized(&body,text)}
        r:=kai.Reader{data=body.data[:]}
        return account_request(sv,key,kind,&r,&reply)
    }
    testing.expect_value(t,submit(&sv,key,.Friend_Request,"bob"),authority.Error.None)
    testing.expect_value(t,submit(&sv,key,.Account_Me),authority.Error.None)
    one:=probe.reads
    testing.expect_value(t,submit(&sv,key,.Friend_List),authority.Error.None)
    alone:=probe.reads-one
    for i in 0..<8 {
        other:=docs_user(t,probe.b,{0=u8(i+10)},fmt.tprintf("friend%d",i))
        testing.expect_value(t,sql_run(sv.accounts.db,"INSERT INTO blocks VALUES(?,?,1)",alice,other),authority.Error.None)
    }
    one=probe.reads
    testing.expect_value(t,submit(&sv,key,.Friend_List),authority.Error.None)
    testing.expect_value(t,probe.reads-one,alone+8) // each friend, and the catalog no more often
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
        {"older","PRAGMA user_version=3",{"version 3","reads 4"}},
        {"newer","PRAGMA user_version=5",{"version 5","newer server"}},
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

// The build cache of a team knows a device its account approved, until the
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
    rig_join(t,&sv,&a,"alice")
    team:=kai.random_id(kai.Team_Id)
    tool:=store.Hash{0=1}
    testing.expect_value(t,remote.team_create(&a,team,"studio","Studio"),kai.Error.None)
    // What asked to join watches its own approval, so it opens another connection.
    if !rig_pair(t,&a,&second,"PC") {return}
    pc:=second.identity
    remote.session_close(&second)
    if !testing.expect_value(t,remote.session_open(&second,rig_name(&sv),pc),kai.Error.None) {return}
    testing.expect_value(t,remote.watch(&second,team),kai.Error.None)
    testing.expect_value(t,remote.cache_holds(&second,team,tool),kai.Error.None)
    out:[kai.SOURCES_MAX]kai.Cache_Source
    n,_:=remote.cache_sources(&a,team,{0=2},true,&out)
    testing.expect_value(t,n,0)
    n,_=remote.cache_sources(&a,team,tool,true,&out)
    testing.expect_value(t,n,1)
    testing.expect_value(t,remote.user_device_revoke(&a,second.identity.key),kai.Error.None)
    e:kai.Error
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
                  core={connections=1,guests=1,guests_per_address=1,account_seats=3}) {return}
    defer rig_stop(&sv)
    name:=rig_name(&sv)
    a,b,extra,guest:remote.Session
    defer remote.session_close(&a)
    defer remote.session_close(&b)
    defer remote.session_close(&extra)
    defer remote.session_close(&guest)
    if !testing.expect_value(t,remote.session_open_guest(&a,name),kai.Error.None) {return}
    alice:=rig_join(t,&sv,&a,"alice")
    testing.expect_value(t,online.account_presence_set(&a,true),kai.Error.None)
    if !testing.expect_value(t,online.account_watch(&a),kai.Error.None) {return}
    if !testing.expect_value(t,remote.session_open_guest(&b,name),kai.Error.None) {return}
    bob:=rig_join(t,&sv,&b,"bob")
    testing.expect_value(t,online.account_presence_set(&b,true),kai.Error.None)
    testing.expect_value(t,online.friend_request(&b,"alice"),kai.Error.None)
    expect_account_event(t,&a)
    testing.expect_value(t,online.friend_respond(&a,bob,true),kai.Error.None)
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
    if !rig_pair(t,&a,&guest,"New") {return}
    expect_account_event(t,&guest)
    expect_account_event(t,&a)
    account,_:=remote.user_read(&guest)
    testing.expect_value(t,account.user.id,alice)
    _,read:=online.account_me(&guest)
    testing.expect_value(t,read,kai.Error.None)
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
    alice:=rig_join(t,&sv,&a,"alice")
    rig_join(t,&sv,&b,"bob")
    testing.expect_value(t,online.friend_request(&a,"bob"),kai.Error.None)
    testing.expect_value(t,online.friend_respond(&b,alice,true),kai.Error.None)
    testing.expect_value(t,online.account_watch(&a),kai.Error.None)
    testing.expect_value(t,online.account_watch(&b),kai.Error.None)
    Change :: struct {sv:^Service,user:kai.Principal_Id}
    change:=Change{&sv,alice}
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
}
