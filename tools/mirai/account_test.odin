package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:kai"
import "mirai:kai/hub"
import "mirai:kai/remote"
import "mirai:online"
import "mirai:online/service"
import "mirai:std/base"
import "mirai:store"

@(test)
account_commands_on_independent_machines :: proc(t:^testing.T) {
    sv:hub.Server
    v:service.Service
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
        out:string,reg:online.Registration,
    ) {
        argv:=make([dynamic]string,context.temp_allocator)
        append(&argv,..args)
        append(&argv,"--server",server)
        p,valid:=account_parse(argv[:],friends)
        if !testing.expect(t,valid) {return}
        why:string
        out,reg,why=account_run(machine,p)
        testing.expectf(t,(why=="")==success,"%s: %s",p.verb,why)
        if !success {out=why}
        return
    }
    _,reg:=run(t,server,first,false,true,"register","@Alice","Alice","--confirm-saved-codes")
    if !testing.expect(t,reg.confirmation_required) {return}
    for code,i in reg.recovery_codes {
        testing.expect(t,len(code)==32)
        for earlier in reg.recovery_codes[:i] {testing.expect(t,earlier!=code)}
    }
    saved:=reg.recovery_codes[0]
    file:=fmt.tprintf("%s/codes",first)
    out,err:=os.open(file,{.Write,.Create,.Excl},{.Read_User,.Write_User})
    if !testing.expect(t,err==nil) {return}
    testing.expect(t,account_show_codes(&reg,out,true))
    testing.expect(t,account_show_codes(&reg,out,true))
    os.close(out)
    data,read:=os.read_entire_file(file,context.temp_allocator)
    testing.expect(t,read==nil && strings.count(string(data),"\n")==online.RECOVERY_COUNT &&
                   strings.count(string(data),saved)==1)
    testing.expect(t,!reg.confirmation_required && reg.recovery_codes=={})
    alice:=release_hex(reg.user[:])
    field :: proc(text,key:string) -> string {
        i:=strings.index(text,key)
        if i<0 {return ""}
        rest:=text[i+len(key):]
        if end:=strings.index_byte(rest,32);end>=0 {return rest[:end]}
        return rest
    }
    paired,_:=run(t,server,second,false,true,"pair","alice","--device","Laptop")
    me,_:=run(t,server,first,false,true,"me")
    request,key:=field(paired,"request_id="),field(paired,"public_key=")
    testing.expect(t,!strings.contains(me,saved) && strings.contains(me,"Pending Laptop") &&
                   strings.contains(me,request) && strings.contains(me,key))
    run(t,server,first,false,true,"approve",request,key,field(paired,"short_code="))
    linked,_:=run(t,server,second,false,true,"me")
    testing.expect(t,strings.contains(linked,"Approved Laptop"))
    run(t,server,first,false,true,"revoke",key)
    primary:=field(me,"public_key=")
    message,_:=run(t,server,first,false,false,"revoke",primary)
    testing.expect(t,strings.contains(message,"--force"))
    run(t,server,first,false,true,"revoke",primary,"--force")
    run(t,server,third,false,true,"recover","alice",saved)
    run(t,server,other,false,false,"recover","alice",saved)
    _,bob:=run(t,server,other,false,true,"register","bob","Bob","--confirm-saved-codes")
    target:=release_hex(bob.user[:])
    run(t,server,third,true,true,"add","@bob")
    incoming,_:=run(t,server,other,true,true,"list")
    testing.expect(t,strings.contains(incoming,"Incoming @alice"))
    run(t,server,other,true,true,"accept",alice)
    run(t,server,third,false,true,"profile","--presence","on")
    connect :: proc(t:^testing.T,server,machine:string,l:^remote.Session) -> bool {
        s,se:=store.open(machine)
        if !testing.expect_value(t,se,store.Error.None) {return false}
        defer store.close(&s)
        identity,ie:=kai.machine_identity(&s)
        if !testing.expect(t,ie==.None && remote.session_open(l,server,identity)==.None) {return false}
        // The server knows of a session by what it asks.
        _,me:=online.account_me(l)
        return testing.expect_value(t,me,kai.Error.None)
    }
    a,b:remote.Session
    if !connect(t,server,third,&a) {return}
    defer remote.session_close(&a)
    if !connect(t,server,other,&b) {return}
    defer remote.session_close(&b)
    accepted,_:=run(t,server,other,true,true,"list")
    testing.expect(t,strings.contains(accepted,"Accepted @alice Alice") &&
                   strings.contains(accepted,"Online"))
    team:=kai.random_id(kai.Team_Id)
    testing.expect_value(t,remote.team_create(&a,team,"Studio","Alice","PC",sv.operator),
                         kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a,team,{id={0=1},name="game"}),kai.Error.None)
    run(t,server,third,true,true,"invite",target,"--game",alice,"--release",target,
        "--match",request,"--token","sample","--expires","120")
    invites,_:=run(t,server,other,true,true,"invites")
    testing.expect(t,strings.contains(invites,"token=sample"))
    _,_,oe:=remote.team_read(&b,team)
    _,_,re:=remote.refs_read(&b,team,{0=1})
    testing.expect_value(t,oe,kai.Error.Missing)
    testing.expect_value(t,re,kai.Error.Unauthorized)
    run(t,server,other,true,true,"block","@alice")
    blocked,_:=run(t,server,other,true,true,"list")
    testing.expect(t,strings.contains(blocked,"Blocked @alice"))
    empty,_:=run(t,server,other,true,true,"invites")
    testing.expect(t,!strings.contains(empty,"sample"))
    run(t,server,other,true,true,"block",alice,"--unblock")
    run(t,server,third,true,true,"add","bob")
    run(t,server,other,true,true,"decline",alice)
    run(t,server,third,true,true,"add","bob")
    run(t,server,other,true,true,"remove",alice)
}
