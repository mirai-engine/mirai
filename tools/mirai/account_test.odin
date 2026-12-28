package main

import "core:fmt"
import "core:strings"
import "core:testing"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/client"
import "mirai:kai/hub"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:online"
import "mirai:online/service"
import "mirai:std/base"
import "mirai:store"
import "mirai:transport"

@(test)
account_commands_on_independent_machines :: proc(t:^testing.T) {
    sv:hub.Server
    v:=service.Service{config={play_port=-1}}
    why,started:=hub.server_start(&sv,{host="127.0.0.1",port=-1,open=true,
        root=base.test_folder(t,"cli-account-hub"),extension=service.extension(&v)})
    if !testing.expectf(t,started,"%s",why) {return}
    defer hub.server_stop(&sv)
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    first:=base.test_folder(t,"cli-account-first")
    second:=base.test_folder(t,"cli-account-second")
    third:=base.test_folder(t,"cli-account-third")
    other:=base.test_folder(t,"cli-account-friend")
    run :: proc(t:^testing.T,server,machine:string,friends,success:bool,args:..string) -> (
        out:string,
    ) {
        argv:=make([dynamic]string,context.temp_allocator)
        append(&argv,..args)
        append(&argv,"--server",server)
        p,valid:=account_parse(argv[:],friends)
        if !testing.expect(t,valid) {return}
        why:string
        out,why=account_run(machine,p)
        testing.expectf(t,(why=="")==success,"%s: %s",p.verb,why)
        if !success {out=why}
        return
    }
    make_account :: proc(t:^testing.T,server,machine,handle,name,device:string) -> (user:kai.Principal_Id) {
        s,se:=store.open(machine)
        if !testing.expect_value(t,se,store.Error.None) {return}
        defer store.close(&s)
        m:remote.Machine
        testing.expect_value(t,remote.machine_open(&m,&s),kai.Error.None)
        defer remote.machine_close(&m)
        testing.expect_value(t,test_account(&m,server,handle,name,device),kai.Error.None)
        return m.user_id
    }
    alone:=run(t,server,first,false,false,"me")
    testing.expect(t,strings.contains(alone,"mirai kai login") && strings.contains(alone,"mirai kai signup"),alone)
    alice_id:=make_account(t,server,first,"alice","Alice","Desktop")
    bob_id:=make_account(t,server,other,"bob","Bob","PC")
    alice,target:=release_hex(alice_id[:]),release_hex(bob_id[:])
    // Two more devices ask to join, and the first lets them in.
    for machine,k in ([2]string{second,third}) {
        s,se:=store.open(machine)
        if !testing.expect_value(t,se,store.Error.None) {return}
        defer store.close(&s)
        m,owner:remote.Machine
        testing.expect_value(t,remote.machine_open(&m,&s),kai.Error.None)
        defer remote.machine_close(&m)
        fs,fe:=store.open(first)
        if !testing.expect_value(t,fe,store.Error.None) {return}
        defer store.close(&fs)
        testing.expect_value(t,remote.machine_open(&owner,&fs),kai.Error.None)
        defer remote.machine_close(&owner)
        e:=client.pair(&m,server,k==0?"Laptop":"Studio",proc(user:rawptr,x:remote.Pair_Request) {
            _,_=remote.machine_pair_approve((^remote.Machine)(user),x.code)
        },&owner)
        if !testing.expect_value(t,e,kai.Error.None) {return}
    }
    field :: proc(text,key:string) -> string {
        i:=strings.index(text,key)
        if i<0 {return ""}
        rest:=text[i+len(key):]
        if end:=strings.index_any(rest," \n");end>=0 {return rest[:end]}
        return rest
    }
    linked:=run(t,server,second,false,true,"me")
    testing.expect(t,strings.contains(linked,"@alice Alice") && strings.contains(linked,"Approved Laptop"),linked)
    key:=field(linked[strings.index(linked,"Laptop"):],"public_key=")
    run(t,server,first,false,true,"revoke",key)
    run(t,server,second,false,false,"me")
    run(t,server,first,false,true,"profile","--display-name","Alicia")
    testing.expect(t,strings.contains(run(t,server,third,false,true,"me"),"@alice Alicia"))
    // With no --server it is that of the login.
    out,why_not:=account_run(third,{verb="me"})
    testing.expect(t,why_not=="" && strings.contains(out,"@alice"),why_not)
    run(t,server,third,true,true,"add","@bob")
    incoming:=run(t,server,other,true,true,"list")
    testing.expect(t,strings.contains(incoming,"Incoming @alice"))
    run(t,server,other,true,true,"accept",alice)
    run(t,server,third,false,true,"profile","--presence","on")
    connect :: proc(t:^testing.T,server,machine:string,l:^remote.Session) -> bool {
        s,se:=store.open(machine)
        if !testing.expect_value(t,se,store.Error.None) {return false}
        defer store.close(&s)
        identity,ie:=kai.machine_identity(&s)
        if !testing.expect(t,ie==.None && remote.session_open(l,server,identity)==.None) {return false}
        // Online presence requires an active Account_Watch session.
        return testing.expect_value(t,online.account_watch(l),kai.Error.None)
    }
    a,b:remote.Session
    if !connect(t,server,third,&a) {return}
    defer remote.session_close(&a)
    if !connect(t,server,other,&b) {return}
    defer remote.session_close(&b)
    accepted:=run(t,server,other,true,true,"list")
    testing.expect(t,strings.contains(accepted,"Accepted @alice Alicia") &&
                   strings.contains(accepted,"Online"))
    team:=kai.random_id(kai.Team_Id)
    testing.expect_value(t,remote.team_create(&a,team,"studio","Studio"),
                         kai.Error.None)
    testing.expect_value(t,remote.repo_create(&a,{owner=authority.team_owner(team),id={0=1},name="game"}),kai.Error.None)
    kept,ke:=store.open(fmt.tprintf("%s/publisher",sv.root))
    if !testing.expect_value(t,ke,store.Error.None) {return}
    defer store.close(&kept)
    manifest:=online.Release_Manifest{game_id={0=1},release_id={0=2},publisher=alice_id,created_at=1,
        engine_version={0='1'},net_version=1,visibility=.Public}
    online.release_sample(t,&kept,&manifest,{{"a","game"}})
    testing.expect_value(t,online.release_manifest_sign(&manifest,&a.identity),kai.Error.None)
    if !testing.expect_value(t,online.release_publish(&a,&kept,&manifest),kai.Error.None) {return}
    play_client:=new(wire.Play_Client)
    defer free(play_client)
    if !testing.expect(t,wire.play_open(play_client,transport.address_ip4(127,0,0,1,v.play.port),
                       transport.Key(sv.identity.key),transport.Key(a.identity.seed))) {return}
    defer wire.play_close(play_client)
    match_id:=[16]u8{0=7}
    frame:=wire.Play_Frame{msg=.Announce,lease={match_id=match_id,game_id={0=1},release_id={0=2},
        host_dh={0=5},epoch=1,max_players=4,current_players=1,guests_allowed=1,joining_open=1}}
    host_id:=kai.identity_make()
    testing.expect_value(t,online.match_lease_sign(.Announce,&frame.lease,&host_id),kai.Error.None)
    if !testing.expect(t,wire.play_ask(play_client,&frame) && frame.status==.Ok) {return}
    token:=release_hex(frame.leased.invite_token[:])
    run(t,server,third,true,true,"invite",target,"--match",release_hex(match_id[:]),"--expires","120")
    invites:=run(t,server,other,true,true,"invites")
    testing.expect(t,strings.contains(invites,fmt.tprintf("token=%s",token)))
    _,_,oe:=remote.team_read(&b,team)
    _,_,re:=remote.refs_read(&b,{0=1})
    testing.expect_value(t,oe,kai.Error.Missing)
    testing.expect_value(t,re,kai.Error.Unauthorized)
    run(t,server,other,true,true,"block","@alice")
    blocked:=run(t,server,other,true,true,"list")
    testing.expect(t,strings.contains(blocked,"Blocked @alice"))
    empty:=run(t,server,other,true,true,"invites")
    testing.expect(t,!strings.contains(empty,token))
    run(t,server,other,true,true,"block",alice,"--unblock")
    run(t,server,third,true,true,"add","bob")
    run(t,server,other,true,true,"decline",alice)
    run(t,server,third,true,true,"add","bob")
    run(t,server,other,true,true,"remove",alice)
}

// Makes an account and takes it; nobody needs its recovery code.
@(private)
test_account :: proc(m:^remote.Machine,server,handle,name,device:string,operator:=[32]u8{}) -> kai.Error {
    _=remote.machine_register(m,server,handle,name,device,operator) or_return
    return remote.machine_resume(m,server)
}
