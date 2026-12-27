package editor

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import ka "mirai:cook/kai"
import "mirai:editor/api"
import vcs "mirai:kai"
import "mirai:kai/hub"
import "mirai:online/service"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:online"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:transport"
import "mirai:store"
import "mirai:ui"

@(private="file")
account_test_wait :: proc(q:^Account_Task) {
    thread.join(q.worker)
    thread.destroy(q.worker)
    q.worker=nil
}

@(private="file")
account_test_call :: proc(t:^testing.T,s:^Session,server,name,fields:string,
                          success:=true) -> string {
    st:=api_state(s)
    st.poll_temp=context.temp_allocator
    sv:=&st.server
    method:=api.method_find(sv,name)
    if !testing.expectf(t,method!=nil,"%s is registered",name) {return ""}
    params:=fmt.tprintf(`{{"server":%s%s%s}}`,kai_quote(server),fields==""?"":",",fields)
    w:serial.Writer
    serial.writer_init_fixed(&w,make([]u8,8192,context.temp_allocator))
    sv.running.kept=0
    sv.wait={}
    failure,ok:=api.method_execute(sv,method,params,&w,true)
    if !ok && sv.running.kept!=0 {
        account_test_wait(s.kai.team.account.task)
        sv.wait.retry=true
        failure,ok=api.method_execute(sv,method,params,&w,true)
    }
    testing.expectf(t,ok==success,"%s: %s",name,failure.message)
    if !ok {return ""}
    text:=string(serial.writer_bytes(&w))
    testing.expect_value(t,api.result_mismatch(method.result_id,text),"")
    return text
}

@(test)
account_web_urls_keep_tokens_on_their_server :: proc(t:^testing.T) {
    for c in ([]struct {server,origin,token,want:string}{
        {"","","","https://kai.mirai.net.ar/"},
        {vcs.OFFICIAL_SERVER,"","abc","https://kai.mirai.net.ar/#token=abc"},
        {"custom","https://kai.test:8443/","abc","https://kai.test:8443/#token=abc"},
        {"custom","http://127.0.0.1:9000","abc","http://127.0.0.1:9000/#token=abc"},
        {"custom","","abc",""},
        {"custom","file:///tmp","abc",""},
        {"custom","https://kai.test/?next=","abc",""},
        {"custom","https://kai.test","",""},
    }) {
        testing.expect_value(t,account_web_url(c.server,c.origin,c.token),c.want)
    }
}

@(test)
account_web_worker_uses_the_machine_login :: proc(t:^testing.T) {
    sv:hub.Server
    why,ok:=hub.server_start(&sv,{root=base.test_folder(t,"account-web"),host="127.0.0.1",
        port=-1,open=true,http_public="https://kai.test"})
    if !testing.expect(t,ok,why) {return}
    defer hub.server_stop(&sv)
    k:=kai_fixture(t,"account-web-machine")
    if k==nil {return}
    kai_team_open(&k.s)
    team:=k.s.kai.team
    m:=&team.machine
    if !testing.expect_value(t,remote.machine_login(m,kai_server_text(&sv),"ana","Ana","Desk"),
                             vcs.Error.None) {return}
    if !testing.expect_value(t,account_start(team,"account.web",{server=m.server},0),"") {return}
    q:=team.account.task
    account_test_wait(q)
    // Inspect the result before account_poll hands it to the system browser.
    defer account_task_free(q)
    team.account.task=nil
    prefix :: "https://kai.test/#token="
    testing.expect(t,q.error==.None && q.why=="" && strings.has_prefix(q.web_url,prefix) &&
                     len(q.web_url)==len(prefix)+64)
}

@(test)
account_sensitive_methods_require_ui :: proc(t:^testing.T) {
    k:=kai_fixture(t,"account-ui-only")
    if k==nil {return}
    s:=&k.s
    if !test_commands_open(t,s,&k.editor.api) {return}
    defer test_commands_close(s)
    st:=api_state(s)
    st.poll_temp=context.temp_allocator
    sv:=&st.server
    names:=[]string{"account.register","account.recover","account.approve","account.revoke"}
    for name in names {
        method:=api.method_find(sv,name)
        if !testing.expect(t,method!=nil) {return}
        for simulated in ([]bool{false,true}) {
            st.person,st.stepping=simulated,simulated
            w:serial.Writer
            serial.writer_init_fixed(&w,make([]u8,1024,context.temp_allocator))
            failure,ok:=api.method_execute(sv,method,"{}",&w,!simulated)
            testing.expectf(t,!ok && failure.code==api.INVALID_REQUEST && w.count==0 &&
                            sv.running.kept==0,"%s: %v",name,failure)
            st.person,st.stepping=false,false
        }
    }
}

@(private="file")
account_test_gesture :: proc(t:^testing.T,s:^Session,server,name,fields:string) -> bool {
    kai_team_open(s)
    kai_team:=s.kai.team
    kai_team.fields.server_length=copy(kai_team.fields.server[:],server)
    command_execute(s,api_state(s),name,fmt.tprintf(`{{%s}}`,fields))
    q:=kai_team.account.task
    if !testing.expectf(t,q!=nil && q.ticket==0,"%s",name) {return false}
    account_test_wait(q)
    ok:=testing.expectf(t,q.error==.None,"%s: %s",name,q.why)
    account_poll(s,kai_team)
    return ok
}

@(private="file")
account_test_host :: proc(t:^testing.T,sv:^hub.Server,v:^service.Service,publisher:^remote.Session,
                          owner:vcs.Identity,id:u8) -> (token:string) {
    bytes:=transmute([]u8)string("game")
    digest:=store.address_of_bytes(bytes)
    m:=online.Release_Manifest{game_id={0=id},release_id={0=2},created_at=1,
        engine_version={0='1'},net_version=1,visibility=.Public,artifact_count=1}
    m.artifacts[0]={entry={0='a'},size=i64le(len(bytes)),digest=digest,revision=digest,tree=digest}
    testing.expect_value(t,online.release_manifest_sign(&m,&publisher.identity),vcs.Error.None)
    if !testing.expect_value(t,online.release_publish(publisher,&m,{bytes}),vcs.Error.None) {return}
    c:=new(wire.Play_Client)
    defer free(c)
    if !testing.expect(t,wire.play_open(c,transport.address_ip4(127,0,0,1,v.play.port),
                       transport.Key(sv.identity.key),transport.Key(owner.seed))) {return}
    defer wire.play_close(c)
    f:=wire.Play_Frame{msg=.Announce,lease={match_id={0=id},game_id={0=id},release_id={0=2},
        host_dh={0=5},epoch=1,max_players=4,current_players=1,guests_allowed=1,joining_open=1}}
    host:=vcs.identity_make()
    testing.expect_value(t,online.match_lease_sign(.Announce,&f.lease,&host),vcs.Error.None)
    if !testing.expect(t,wire.play_ask(c,&f) && f.status==.Ok) {return}
    return ka.hex(f.leased.invite_token[:])
}

@(private="file")
account_test_push :: proc(t:^testing.T,s:^Session,ready:proc(q:^Account_Task) -> bool,
                          loc:=#caller_location) -> bool {
    team:=s.kai.team
    for start:=time.tick_now();time.tick_since(start)<3*time.Second; {
        account_poll(s,team)
        if ready(team.account.view) {return true}
        time.sleep(time.Millisecond)
    }
    return testing.expect(t,false,"the watch updates the launcher without a manual refresh",loc=loc)
}

@(test)
account_rpc_devices_and_friends :: proc(t:^testing.T) {
    sv:hub.Server
    v:=service.Service{config={release_open=true,play_port=-1}}
    if !kai_server_open(t,&sv,"account-rpc-hub",extension=service.extension(&v)) {return}
    defer hub.server_stop(&sv)
    server:=kai_server_text(&sv)
    k:=kai_fixture(t,"account-rpc")
    if k==nil {return}
    s:=&k.s
    if !test_commands_open(t,s,&k.editor.api) {return}
    defer test_commands_close(s)
    for name in ([]string{"account.register","account.me","account.pair","account.approve",
        "account.profile","account.recover","account.revoke","friends.list","friends.request",
        "friends.respond","friends.remove","friends.block","friends.invite","friends.invites"}) {
        testing.expectf(t,api.method_find(&api_state(s).server,name)!=nil,"%s",name)
    }
    if !account_test_gesture(t,s,server,"account.register",
        `"handle":"@alice","display_name":"Alice","device":"Desktop"`) {return}
    a:=&s.kai.team.account
    if !testing.expect(t,a.codes!=nil && a.codes.registration.confirmation_required) {return}
    user:=a.codes.registration.user
    code:=strings.clone(a.codes.registration.recovery_codes[0],context.temp_allocator)
    account_test_call(t,s,server,"account.me","",false)
    account_codes_confirm(a)
    me:=account_test_call(t,s,server,"account.me","")
    testing.expect(t,strings.contains(me,"alice") && !strings.contains(me,code))
    account_test_call(t,s,server,"account.profile",`"presence":"on"`)
    second,bob:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&second,server),vcs.Error.None) {return}
    defer remote.session_close(&second)
    pair,pe:=online.account_pair_request(&second,"alice","Laptop")
    if !testing.expect_value(t,pe,vcs.Error.None) {return}
    key:=ka.hex(second.identity.key[:])
    pending:=account_test_call(t,s,server,"account.me","")
    testing.expect(t,strings.contains(pending,key) && strings.contains(pending,"Laptop"))
    account_test_gesture(t,s,server,"account.approve",
        fmt.tprintf(`"request_id":"%s","public_key":"%s","short_code":"%s"`,
                    ka.hex(pair.request_id[:]),key,pair.short_code))
    linked,le:=online.account_me(&second)
    testing.expect(t,le==.None && linked.presence_opt_in && len(linked.devices)==2)
    account_test_gesture(t,s,server,"account.revoke",fmt.tprintf(`"public_key":"%s"`,key))
    if !testing.expect_value(t,remote.session_open_guest(&bob,server),vcs.Error.None) {return}
    defer remote.session_close(&bob)
    b,be:=online.account_register(&bob,"bob","Bob","PC")
    if !testing.expect_value(t,be,vcs.Error.None) {return}
    target:=fmt.tprintf(`"user_id":"%s"`,ka.hex(b.user[:]))
    testing.expect_value(t,online.friend_request(&bob,"alice"),vcs.Error.None)
    account_test_call(t,s,server,"friends.respond",fmt.tprintf(`%s,"accept":true`,target))
    friends:=account_test_call(t,s,server,"friends.list","")
    testing.expect(t,strings.contains(friends,"bob") && strings.contains(friends,"Accepted"))
    token:=account_test_host(t,&sv,&v,&bob,s.kai.team.machine.identity,3)
    if token=="" {return}
    hosted:=account_test_call(t,s,server,"account.me","")
    id:=hub.id_text(online.Match_Id{0=3})
    testing.expect(t,strings.contains(hosted,id) && !strings.contains(hosted,token))
    account_test_call(t,s,server,"friends.invite",fmt.tprintf(`%s,"match_id":"%s"`,target,id))
    invites,ie:=online.friend_invites_poll(&bob)
    testing.expect(t,ie==.None && len(invites)==1 && invites[0].invite_token==token)
    reply:=account_test_host(t,&sv,&v,&bob,bob.identity,4)
    if reply=="" {return}
    testing.expect_value(t,online.friend_match_invite(&bob,user,{0=4},120),vcs.Error.None)
    received:=account_test_call(t,s,server,"friends.invites","")
    testing.expect(t,strings.contains(received,reply))
    account_test_call(t,s,server,"friends.block",target)
    testing.expect(t,strings.contains(account_test_call(t,s,server,"friends.list",""),"Blocked"))
    account_test_call(t,s,server,"friends.block",fmt.tprintf(`%s,"unblock":true`,target))
    account_test_call(t,s,server,"friends.request",`"handle":"bob"`)
    account_test_call(t,s,server,"friends.remove",target)
    testing.expect(t,!strings.contains(account_test_call(t,s,server,"friends.invites",""),reply))

    other:=kai_fixture(t,"account-rpc-new")
    if other==nil {return}
    pc:=&other.s
    if !test_commands_open(t,pc,&other.editor.api) {return}
    defer test_commands_close(pc)
    text:=account_test_call(t,pc,server,"account.pair",`"handle":"alice","device":"New PC"`)
    request:Api_Pair
    if !testing.expect(t,json.unmarshal(transmute([]u8)text,&request,
        allocator=context.temp_allocator)==nil && len(request.short_code)==8) {return}
    account_test_gesture(t,s,server,"account.approve",fmt.tprintf(
        `"request_id":"%s","public_key":"%s","deny":true`,request.request_id,request.public_key))
    account_test_call(t,pc,server,"account.me","",false)
    account_test_gesture(t,pc,server,"account.recover",fmt.tprintf(
        `"handle":"alice","device":"New PC","recovery_code":"%s"`,code))
    recovered:=account_test_call(t,pc,server,"account.me","")
    testing.expect(t,strings.contains(recovered,ka.hex(user[:])))
}

@(test)
account_registration_codes_and_pending :: proc(t:^testing.T) {
    sv:hub.Server
    v:=service.Service{config={release_open=true,play_port=-1}}
    if !kai_server_open(t,&sv,"account-view-hub",extension=service.extension(&v)) {return}
    defer hub.server_stop(&sv)
    server:=kai_server_text(&sv)
    k:=kai_fixture(t,"account-view")
    if k==nil {return}
    s:=&k.s
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    k.gui.ctx,k.gui.begun=&ctx,true
    if !test_commands_open(t,s,&k.editor.api) {return}
    defer test_commands_close(s)
    kai_team_open(s)
    kai_team:=s.kai.team
    kai_team.fields.server_length=copy(kai_team.fields.server[:],server)
    a:=&kai_team.account
    frame :: proc(t:^testing.T,s:^Session,input:ui.Input) {
        ctx:=s.gui.ctx
        ui.frame_begin(ctx,input)
        if ui.box(ctx,{width=ui.fixed(880),height=ui.fixed(560)}) {projects_body(s,false)}
        f:=ui.frame_end(ctx)
        testing.expect(t,!f.overflow && ctx.stats.layout_errors==0)
    }
    click :: proc(t:^testing.T,s:^Session,id:ui.Id) {
        rect,found:=ui.widget_rect(s.gui.ctx,id)
        if !testing.expect(t,found) {return}
        for phase in 0..<3 {
            input:=ui.Input{size={900,900},pointer=ui.rect_center(rect)}
            if phase==1 {input.down,input.pressed,input.clicks={.Left},{.Left},1}
            if phase==2 {input.released={.Left}}
            frame(t,s,input)
        }
        commands_run(s)
    }
    p:=new(Projects)
    defer free(p)
    s.projects=p
    defer s.projects=nil
    p.shown,p.view=true,.Team
    kai_team.view.default_server=server
    a.handle_len=copy(a.handle[:],"alice")
    kai_team.fields.name_length=copy(kai_team.fields.name[:],"Alice")
    kai_team.fields.device_length=copy(kai_team.fields.device[:],"PC")
    frame(t,s,{size={900,900},pointer_absent=true})
    _,manual_server:=ui.widget_rect(&ctx,ui.id(&ctx,"account_server"))
    _,create:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_team_new_open"))
    _,join:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_join_open"))
    testing.expect(t,!manual_server && create && join)
    _,registration:=ui.widget_rect(&ctx,ui.id(&ctx,"account_submit",0))
    testing.expect(t,!registration)
    projects_view_set(s,.Settings)
    frame(t,s,{size={900,900},pointer_absent=true})
    _,manual_server=ui.widget_rect(&ctx,ui.id(&ctx,"account_server"))
    testing.expect(t,!manual_server,"server addresses are in Advanced")
    click(t,s,ui.id(&ctx,"projects_advanced"))
    frame(t,s,{size={900,900},pointer_absent=true})
    _,manual_server=ui.widget_rect(&ctx,ui.id(&ctx,"account_server"))
    testing.expect(t,manual_server && account_server(kai_team)==server)
    projects_view_set(s,.Friends)
    frame(t,s,{size={900,900},pointer_absent=true})
    _,guest:=ui.widget_rect(&ctx,ui.id(&ctx,"matches_action",0))
    testing.expect(t,guest,"Guests can join by code from Friends")
    testing.expect(t,!p.advanced)
    preview:=Account_Task{params={server=server},match_game={title="Pilot"},match_details="Publisher"}
    a.match=&preview
    frame(t,s,{size={900,900},pointer_absent=true})
    _,join_match:=ui.widget_rect(&ctx,ui.id(&ctx,"match_open"))
    testing.expect(t,join_match)
    click(t,s,ui.id(&ctx,"match_close"))
    testing.expect(t,a.match==nil)
    a.match,a.reply=nil,nil // the test preview lives on the stack
    projects_view_set(s,.Account)
    frame(t,s,{size={900,900},pointer_absent=true})
    _,username:=ui.widget_rect(&ctx,ui.id(&ctx,"account_username"))
    _,display:=ui.widget_rect(&ctx,ui.id(&ctx,"account_name"))
    _,web:=ui.widget_rect(&ctx,ui.id(&ctx,"account_web"))
    testing.expect(t,web && username && display && a.display_len==0)
    click(t,s,ui.id(&ctx,"account_submit",0))
    if !testing.expect(t,a.task!=nil) {return}
    account_test_wait(a.task)
    account_poll(s,kai_team)
    if !testing.expect(t,a.codes!=nil && a.codes.registration.confirmation_required) {return}
    frame(t,s,{size={900,900},pointer_absent=true})
    api_state(s).stepping=true
    frame(t,s,{size={900,900},pointer_absent=true})
    _,exposed:=ui.widget_rect(&ctx,ui.id(&ctx,"account_codes_saved",0))
    testing.expect(t,!exposed && a.codes!=nil)
    api_state(s).stepping=false
    frame(t,s,{size={900,900},pointer_absent=true})
    frame(t,s,{size={900,900},pointer={2,2},pressed={.Left},down={.Left}})
    if !testing.expect(t,a.codes!=nil) {return}
    rect,found:=ui.widget_rect(&ctx,ui.id(&ctx,"account_codes_saved",0))
    if !testing.expect(t,found) {return}
    frame(t,s,{size={900,900},pointer=ui.rect_center(rect),released={.Left}})
    frame(t,s,{size={900,900},pointer=ui.rect_center(rect),pressed={.Left},down={.Left}})
    frame(t,s,{size={900,900},pointer=ui.rect_center(rect),released={.Left}})
    if !testing.expect(t,a.codes==nil) {return}
    second:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&second,server),vcs.Error.None) {return}
    defer remote.session_close(&second)
    req,pe:=online.account_pair_request(&second,"alice","Laptop")
    if !testing.expect_value(t,pe,vcs.Error.None) {return}
    bob:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&bob,server),vcs.Error.None) {return}
    defer remote.session_close(&bob)
    _,be:=online.account_register(&bob,"bob","Bob","PC")
    if !testing.expect_value(t,be,vcs.Error.None) {return}
    testing.expect_value(t,online.friend_request(&bob,"alice"),vcs.Error.None)
    projects_view_set(s,.Recent)
    testing.expect(t,a.refresh)
    account_poll(s,kai_team)
    if !testing.expect(t,a.task!=nil) {return}
    account_test_wait(a.task)
    account_poll(s,kai_team)
    if !testing.expect(t,a.view!=nil && len(a.view.me.pending)==1) {return}
    testing.expect_value(t,a.view.me.display_name,"alice")
    testing.expect_value(t,a.view.me.pending[0].request_id,ka.hex(req.request_id[:]))
    frame(t,s,{size={900,900},pointer_absent=true})
    for view in ([]Projects_View{.Friends,.Account}) {
        rect,badge:=ui.widget_rect(&ctx,ui.id(&ctx,"pending",int(view)))
        testing.expectf(t,badge && rect.w>0 && rect.x+rect.w<PROJECTS_SIDEBAR,
                        "Projects shows pending %v at %v",view,rect)
    }
    projects_view_set(s,.Account)
    frame(t,s,{size={900,900},pointer_absent=true})
    ui.id_push(&ctx,ui.id(&ctx,ka.hex(req.request_id[:])))
    _,review:=ui.widget_rect(&ctx,ui.id(&ctx,"pair_code"))
    approve:=ui.id(&ctx,"pair_decide",0)
    ui.id_pop(&ctx)
    testing.expect(t,review)
    a.code_len=copy(a.code[:],req.short_code)
    click(t,s,approve)
    if !testing.expect(t,a.task!=nil) {return}
    account_test_wait(a.task)
    account_poll(s,kai_team)
    me,e:=online.account_me(&second)
    testing.expect(t,e==.None && len(me.pending)==0 && len(me.devices)==2)
    projects_view_set(s,.Friends)
    if !account_test_push(t,s,proc(q:^Account_Task) -> bool {return len(q.me.pending)==0}) {return}
    frame(t,s,{size={900,900},pointer_absent=true})
    _,device_badge:=ui.widget_rect(&ctx,ui.id(&ctx,"pending",int(Projects_View.Account)))
    testing.expect(t,!device_badge && a.view.labels.notices.friends==1)
    _,paste:=ui.widget_rect(&ctx,ui.id(&ctx,"matches_action",0))
    testing.expect(t,paste)
    if !testing.expect_value(t,len(a.view.friends.friends),1) {return}
    ui.id_push(&ctx,ui.id(&ctx,a.view.friends.friends[0].user_id))
    accept,decline:=ui.id(&ctx,"accept"),ui.id(&ctx,"decline")
    more,menu:=ui.id(&ctx,"friend_options"),ui.id(&ctx,"friend_menu")
    ui.id_pop(&ctx)
    for action in ([3]ui.Id{accept,decline,more}) {
        button,ok:=ui.widget_rect(&ctx,action)
        testing.expect(t,ok && button.h==32 && (action==more?button.w==32:button.w>=60))
    }
    click(t,s,more)
    frame(t,s,{size={900,900},pointer_absent=true})
    testing.expect(t,ui.popup_is_open(&ctx,menu) && a.task==nil)
    frame(t,s,{size={900,900},keys_pressed={.Escape}})
    frame(t,s,{size={900,900},pointer_absent=true})
    click(t,s,accept)
    if !testing.expect(t,a.task!=nil) {return}
    account_test_wait(a.task)
    account_poll(s,kai_team)
    if !account_test_push(t,s,proc(q:^Account_Task) -> bool {
        return q.labels.notices.friends==0 && q.friends.friends[0].status==.Accepted
    }) {return}
    testing.expect_value(t,online.account_profile_set(&bob,"Bob",true),vcs.Error.None)
    testing.expect_value(t,online.account_watch(&bob),vcs.Error.None)
    if !account_test_push(t,s,proc(q:^Account_Task) -> bool {return q.friends.friends[0].online}) {return}
    ui.id_push(&ctx,ui.id(&ctx,a.view.friends.friends[0].user_id))
    send:=ui.id(&ctx,"send")
    ui.id_pop(&ctx)
    joined:=Account_Task{params={server=server,match_id=hub.id_text(online.Match_Id{0=9})},match_game={title="Pilot"}}
    a.match=&joined
    frame(t,s,{size={900,900},pointer_absent=true})
    _,offered:=ui.widget_rect(&ctx,send)
    testing.expect(t,!offered,"only the host invites to a match")
    a.match=nil
    token:=account_test_host(t,&sv,&v,&bob,kai_team.machine.identity,5)
    if token=="" || !account_test_push(t,s,proc(q:^Account_Task) -> bool {
        return q.friends.friends[0].online && q.me.active_match.joinable
    }) {return}
    frame(t,s,{size={900,900},pointer_absent=true})
    click(t,s,send)
    if !testing.expect(t,a.match==nil && a.task!=nil && a.task.method=="friends.invite") {return}
    account_test_wait(a.task)
    account_poll(s,kai_team)
    received,ie:=online.friend_invites_poll(&bob)
    testing.expect(t,ie==.None && len(received)==1 && received[0].invite_token==token)
    if account_test_host(t,&sv,&v,&bob,bob.identity,6)=="" {return}
    alice:vcs.Principal_Id
    testing.expect(t,vcs.hex_parse(a.view.me.user_id,alice[:]))
    testing.expect_value(t,online.friend_match_invite(&bob,alice,{0=6}),vcs.Error.None)
    if !account_test_push(t,s,proc(q:^Account_Task) -> bool {
        return q.labels.notices.friends==1 && len(q.invites.invites)==1
    }) {return}

    // Account device overflow menu and constrained forms at narrow (640px) and wide (1440px) viewports.
    projects_view_set(s,.Account)
    a.edit_name=true
    for vp in ([2][2]f32{{640,480},{1440,900}}) {
        for _ in 0..<2 {
            ui.frame_begin(&ctx,{size=vp,pointer_absent=true})
            if ui.box(&ctx,{width=ui.fixed(vp.x),height=ui.fixed(vp.y)}) {projects_body(s,false)}
            fr:=ui.frame_end(&ctx)
            testing.expect(t,!fr.overflow && ctx.stats.layout_errors==0)
        }
        link,link_ok:=ui.widget_rect(&ctx,ui.id(&ctx,"account_web"))
        testing.expect(t,link_ok && link.w>0 && link.x+link.w<=vp.x)
        disp,disp_ok:=ui.widget_rect(&ctx,ui.id(&ctx,"account_display"))
        testing.expectf(t,disp_ok && disp.w<=LAUNCHER_FIELD_SHORT && disp.x+disp.w<=vp.x,"display %v at %v",disp,vp)
        ui.id_push(&ctx,ui.id(&ctx,a.view.me.devices[0].public_key))
        dev_more,dev_menu:=ui.id(&ctx,"device_options"),ui.id(&ctx,"device_menu")
        ui.id_pop(&ctx)
        dm,dm_ok:=ui.widget_rect(&ctx,dev_more)
        testing.expectf(t,dm_ok && dm.w==LAUNCHER_ICON_BUTTON && dm.h==LAUNCHER_ICON_BUTTON && dm.x+dm.w<=vp.x,"device overflow %v at %v",dm,vp)
        if vp.x==1440 {
            ui.frame_begin(&ctx,{size=vp,pointer=ui.rect_center(dm),down={.Left},pressed={.Left},clicks=1})
            if ui.box(&ctx,{width=ui.fixed(vp.x),height=ui.fixed(vp.y)}) {projects_body(s,false)}
            ui.frame_end(&ctx)
            ui.frame_begin(&ctx,{size=vp,pointer=ui.rect_center(dm),released={.Left}})
            if ui.box(&ctx,{width=ui.fixed(vp.x),height=ui.fixed(vp.y)}) {projects_body(s,false)}
            ui.frame_end(&ctx)
            testing.expect(t,ui.popup_is_open(&ctx,dev_menu),"device overflow menu opens")
        }
    }
}

@(test)
launcher_counts_only_pending_requests_and_live_invitations :: proc(t:^testing.T) {
    q:=Account_Task{
        friends={friends={{status=.Incoming},{status=.Accepted,user_id="friend",handle="alice"},
                          {status=.Outgoing},{status=.Blocked}}},
        invites={invites={{expires_at=20,from_user="friend"},{expires_at=12,from_user="unknown"}}},
        me={pending={{expires_at=14}}},
    }
    for c in ([]struct{now:i64,n:Account_Notices}{
        {10,{3,1,12}}, {12,{2,1,14}}, {14,{2,0,20}}, {20,{1,0,0}},
    }) {testing.expect_value(t,account_notices(&q,c.now),c.n)}
    account_labels(&q)
    if !testing.expect_value(t,len(q.labels.matches),2) {return}
    testing.expect_value(t,q.labels.friends[1],"@alice · Offline")
    testing.expect_value(t,q.labels.matches[0],"Match invitation from @alice")
    testing.expect_value(t,q.labels.matches[1],"Match invitation")
}

@(test)
launcher_attention_only_for_new_live_invites_on_the_same_account :: proc(t:^testing.T) {
    old:=Account_Task{params={server="hub"},me={user_id="alice"},
                      invites={invites={{invite_id="first",expires_at=20}}}}
    next:=Account_Task{params=old.params,me=old.me,
                       invites={invites={{invite_id="replacement",expires_at=20}}}}
    testing.expect(t,!account_new_invitation(nil,&old,10))
    testing.expect(t,!account_new_invitation(&old,&old,10))
    testing.expect(t,account_new_invitation(&old,&next,10))
    testing.expect(t,!account_new_invitation(&old,&next,20))
    next.me.user_id="bob"
    testing.expect(t,!account_new_invitation(&old,&next,10))
}

@(test)
friend_tokens_copy_as_play_codes :: proc(t:^testing.T) {
    hub:=vcs.Key{0=7}
    token:=[32]u8{0=9}
    server:=vcs.server_text("127.0.0.1:7350",hub,context.temp_allocator)
    text:=match_code(server,ka.hex(token[:]))
    code,ok:=wire.play_code_decode(text)
    testing.expect(t,ok && code.token==token && code.hub_key==transport.Key(hub))
    alias:=code
    base.text_set(alias.service[:],"example.org:9000")
    pinned,problem:=match_endpoint(server,wire.play_code_encode(alias,context.temp_allocator))
    testing.expect(t,problem=="" && pinned==code)
    hub[0]+=1
    other:=vcs.server_text("127.0.0.1:7350",hub,context.temp_allocator)
    _,why:=match_resolve(other,text)
    testing.expect(t,strings.contains(why,"another Play service"))
    testing.expect_value(t,match_code(server,"bad"),"")
}

@(test)
explore_runs_guest_requests_without_a_machine_store :: proc(t:^testing.T) {
    p:=new(Projects);defer free(p)
    k:Kai
    s:=Session{projects=p,kai=&k,store_error=.Unsupported_Layout}
    defer kai_team_close(&s)
    p.shown=true
    projects_view_set(&s,.Explore)
    kai_team:=k.team
    if !testing.expect(t,kai_team!=nil && kai_team.status==.Closed) {return}
    testing.expect_value(t,account_server(kai_team),vcs.default_server())
    _,why:=kai_team_of(&s)
    testing.expect(t,strings.contains(why,"Incompatible store version"))
    // An invalid address completes locally, through the same worker as a real refresh.
    if !testing.expect_value(t,account_start(kai_team,"explore.list",{server="invalid"},0),"") {return}
    account_test_wait(kai_team.account.task)
    kai_team_poll(&s)
    testing.expect(t,kai_team.account.task==nil && kai_team.account.catalog!=nil &&
                     kai_team.account.catalog.why!="")
    projects_view_set(&s,.Team)
    kai_team_poll(&s)
    testing.expect(t,kai_team.account.task==nil)
}

// Runs the account.me the launcher asks for next, to its end.
@(private="file")
account_test_read :: proc(t:^testing.T,s:^Session,loc:=#caller_location) -> bool {
    team:=s.kai.team
    a:=&team.account
    account_poll(s,team)
    if !testing.expect(t,a.task!=nil && a.task.method=="account.me","the account is read again",loc=loc) {return false}
    account_test_wait(a.task)
    account_poll(s,team)
    return testing.expect(t,a.view!=nil && a.view.method=="account.me",loc=loc)
}

@(private="file")
account_test_shown :: proc(s:^Session,p:^Projects) {
    kai_team_open(s)
    s.projects=p
    p.shown,p.view=true,.Account
    s.kai.team.account.visible=true // so that nothing but the test asks for a read
}

@(test)
a_pending_pairing_outlives_refreshes_and_outages :: proc(t:^testing.T) {
    root:=strings.concatenate({base.test_folder(t,"account-pairing-hub"),"/server"},context.temp_allocator)
    start :: proc(t:^testing.T,sv:^hub.Server,v:^service.Service,root:string,port:int) -> bool {
        why,ok:=hub.server_start(sv,{root=root,host="127.0.0.1",port=port,open=true,extension=service.extension(v)})
        return testing.expectf(t,ok,"%s",why)
    }
    sv:hub.Server
    v:service.Service
    if !start(t,&sv,&v,root,-1) {return}
    running:=true
    defer if running {hub.server_stop(&sv)}
    port:=sv.port
    server:=kai_server_text(&sv)
    first:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&first,server),vcs.Error.None) {return}
    defer remote.session_close(&first)
    _,ae:=online.account_register(&first,"alice","Alice","Desktop")
    if !testing.expect_value(t,ae,vcs.Error.None) {return}
    k:=kai_fixture(t,"account-pairing")
    if k==nil {return}
    s:=&k.s
    if !test_commands_open(t,s,&k.editor.api) {return}
    defer test_commands_close(s)
    p:=new(Projects)
    defer free(p)
    account_test_shown(s,p)
    defer s.projects=nil
    if !account_test_gesture(t,s,server,"account.pair",`"handle":"alice","device":"Laptop"`) {return}
    a:=&s.kai.team.account
    waiting :: proc(a:^Account_View) -> bool {
        return a.view.watch!=nil && a.view.watch.pairing && a.pair_expires!=0 && a.pair_code!={}
    }
    testing.expect(t,waiting(a))
    code:=a.pair_code

    a.refresh=true
    if !account_test_read(t,s) {return}
    testing.expect(t,waiting(a) && a.pair_code==code,"a refresh keeps the request")

    // The watch gives up while the server is away.
    hub.server_stop(&sv)
    running=false
    sync.atomic_store(&a.view.watch.cancel,true)
    for from:=time.tick_now();!sync.atomic_load(&a.view.watch.ended) && time.tick_since(from)<5*time.Second; {
        time.sleep(time.Millisecond)
    }
    if !account_test_read(t,s) {return}
    testing.expect_value(t,a.view.error,vcs.Error.Unreachable)
    testing.expect(t,a.pair_code==code && a.pair_expires!=0 && a.retry!={},"an outage keeps the code")
    sv,v={},{}
    if !start(t,&sv,&v,root,port) {return}
    running=true
    a.retry=time.tick_now()
    if !account_test_read(t,s) {return}
    testing.expect(t,waiting(a) && a.pair_code==code,"the request is watched again")

    owner:remote.Session
    if !testing.expect_value(t,remote.session_open(&owner,server,first.identity),vcs.Error.None) {return}
    defer remote.session_close(&owner)
    me,e:=online.account_me(&owner)
    if !testing.expect(t,e==.None && len(me.pending)==1) {return}
    pending:=me.pending[0]
    testing.expect_value(t,online.account_pair_approve(&owner,pending.request_id,pending.public_key,
                                                       string(code[:]),true),vcs.Error.None)
    if !account_test_push(t,s,proc(q:^Account_Task) -> bool {return q.me.handle=="alice"}) {return}
    testing.expect(t,a.pair_expires==0 && !a.view.watch.pairing)
}

@(test)
registering_or_a_denial_ends_a_pending_pairing :: proc(t:^testing.T) {
    sv:hub.Server
    v:service.Service
    if !kai_server_open(t,&sv,"account-pair-end-hub",extension=service.extension(&v)) {return}
    defer hub.server_stop(&sv)
    server:=kai_server_text(&sv)
    first:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&first,server),vcs.Error.None) {return}
    defer remote.session_close(&first)
    _,ae:=online.account_register(&first,"alice","Alice","Desktop")
    if !testing.expect_value(t,ae,vcs.Error.None) {return}
    k:=kai_fixture(t,"account-pair-end")
    if k==nil {return}
    s:=&k.s
    if !test_commands_open(t,s,&k.editor.api) {return}
    defer test_commands_close(s)
    p:=new(Projects)
    defer free(p)
    account_test_shown(s,p)
    defer s.projects=nil
    PAIR :: `"handle":"alice","device":"Laptop"`
    if !account_test_gesture(t,s,server,"account.pair",PAIR) {return}
    a:=&s.kai.team.account
    me,e:=online.account_me(&first)
    if !testing.expect(t,e==.None && len(me.pending)==1) {return}
    testing.expect_value(t,online.account_pair_approve(&first,me.pending[0].request_id,
        me.pending[0].public_key,"",false),vcs.Error.None)
    if !account_test_push(t,s,proc(q:^Account_Task) -> bool {return q.method=="account.me"}) {return}
    testing.expect(t,a.view.error==.Unauthorized && a.view.watch==nil && a.pair_expires==0 && a.retry=={})

    if !account_test_gesture(t,s,server,"account.pair",PAIR) {return}
    testing.expect(t,a.view.watch!=nil && a.view.watch.pairing)
    if !account_test_gesture(t,s,server,"account.register",
        `"handle":"bob","display_name":"Bob","device":"Laptop"`) || !testing.expect(t,a.codes!=nil) {return}
    account_codes_confirm(a)
    if !account_test_read(t,s) {return}
    testing.expect(t,account_signed_in(s.kai.team) && a.view.me.handle=="bob" && a.pair_expires==0 &&
                     a.view.watch!=nil && !a.view.watch.pairing)
}

@(test)
an_account_without_a_seat_to_watch_stays_signed_in :: proc(t:^testing.T) {
    sv:hub.Server
    v:service.Service
    root:=strings.concatenate({base.test_folder(t,"account-busy-hub"),"/server"},context.temp_allocator)
    why,ok:=hub.server_start(&sv,{root=root,host="127.0.0.1",port=-1,open=true,accounts=16,
                                  accounts_per_user=8,extension=service.extension(&v)})
    if !testing.expectf(t,ok,"%s",why) {return}
    defer hub.server_stop(&sv)
    server:=kai_server_text(&sv)
    k:=kai_fixture(t,"account-busy")
    if k==nil {return}
    s:=&k.s
    if !test_commands_open(t,s,&k.editor.api) {return}
    defer test_commands_close(s)
    if !account_test_gesture(t,s,server,"account.register",
        `"handle":"alice","display_name":"Alice","device":"Desktop"`) {return}
    team:=s.kai.team
    a:=&team.account
    if !testing.expect(t,a.codes!=nil) {return}
    account_codes_confirm(a)
    others:[7]remote.Session // all this account may watch with
    defer for &l in others {remote.session_close(&l)}
    for &l in others {
        if !testing.expect_value(t,remote.session_open(&l,server,team.machine.identity),vcs.Error.None) ||
           !testing.expect_value(t,online.account_watch(&l),vcs.Error.None) {return}
    }
    p:=new(Projects)
    defer free(p)
    account_test_shown(s,p)
    defer s.projects=nil
    if !account_test_read(t,s) {return}
    testing.expect(t,account_signed_in(team) && a.view.watch==nil && a.view.error==.None)
    testing.expect(t,a.retry!={} && a.backoff==ACCOUNT_RETRY)
    // What the account changes shows without the watch.
    if !account_test_gesture(t,s,server,"account.profile",`"display_name":"Alicia"`) ||
       !account_test_read(t,s) {return}
    testing.expect_value(t,a.view.me.display_name,"Alicia")
    testing.expect(t,a.view.watch==nil && a.backoff==2*ACCOUNT_RETRY)
    for &l in others {remote.session_close(&l)}
    // The server frees the seats as it sees the connections end.
    for from:=time.tick_now();a.view.watch==nil && time.tick_since(from)<5*time.Second; {
        a.retry=time.tick_now()
        if !account_test_read(t,s) {return}
    }
    testing.expect(t,a.view.watch!=nil && a.backoff==0 && a.retry=={})
}

@(test)
a_burst_of_account_events_is_read_once :: proc(t:^testing.T) {
    sv:hub.Server
    v:service.Service
    if !kai_server_open(t,&sv,"account-burst-hub",extension=service.extension(&v)) {return}
    defer hub.server_stop(&sv)
    l:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&l,kai_server_text(&sv)),vcs.Error.None) {return}
    defer remote.session_close(&l)
    reg,e:=online.account_register(&l,"alice","Alice","Desktop")
    if !testing.expect(t,e==.None) ||
       !testing.expect_value(t,online.account_watch(&l),vcs.Error.None) {return}
    q:=new(Account_Task)
    q.allocator=context.allocator
    defer account_task_free(q)
    {
        context.allocator=runtime.heap_allocator() // as the worker of a request has
        if !testing.expect_value(t,account_listen(q,&l,false),vcs.Error.None) {return}
    }
    soonest:=max(time.Duration)
    for _ in 0..<3 {
        sync.mutex_lock(&sv.lock)
        for _ in 0..<40 {hub.account_event(&sv,reg.user)}
        sync.mutex_unlock(&sv.lock)
        reads:=0
        for from:=time.tick_now();time.tick_since(from)<600*time.Millisecond; {
            if next:=sync.atomic_exchange(&q.watch.pending,nil);next!=nil {
                reads+=1
                soonest=min(soonest,time.tick_since(from))
                testing.expect_value(t,next.me.handle,"alice")
                account_task_free(next)
            }
            time.sleep(100*time.Microsecond)
        }
        testing.expect_value(t,reads,1)
    }
    // An invitation shows as soon as the burst is over.
    testing.expectf(t,soonest<remote.RECEIVE_SLICE,"read %v after the burst",soonest)
}

// With the launcher closed, an account that was open outlives an outage of its server: it is
// watched again without showing the launcher.
@(test)
a_hidden_launcher_watches_its_account_again_after_an_outage :: proc(t:^testing.T) {
    root:=strings.concatenate({base.test_folder(t,"account-hidden-hub"),"/server"},context.temp_allocator)
    start :: proc(t:^testing.T,sv:^hub.Server,v:^service.Service,root:string,port:int) -> bool {
        why,ok:=hub.server_start(sv,{root=root,host="127.0.0.1",port=port,open=true,extension=service.extension(v)})
        return testing.expectf(t,ok,"%s",why)
    }
    sv:hub.Server
    v:service.Service
    if !start(t,&sv,&v,root,-1) {return}
    running:=true
    defer if running {hub.server_stop(&sv)}
    port:=sv.port
    server:=kai_server_text(&sv)
    k:=kai_fixture(t,"account-hidden")
    if k==nil {return}
    s:=&k.s
    if !test_commands_open(t,s,&k.editor.api) {return}
    defer test_commands_close(s)
    p:=new(Projects)
    defer free(p)
    account_test_shown(s,p)
    defer s.projects=nil
    team:=s.kai.team
    a:=&team.account
    // Without an account, a hidden launcher asks its server nothing.
    p.shown=false
    a.refresh=true
    account_poll(s,team)
    testing.expect(t,a.task==nil)
    p.shown,a.visible,a.refresh=true,true,false
    if !account_test_gesture(t,s,server,"account.register",
        `"handle":"alice","display_name":"Alice","device":"Desktop"`) || !testing.expect(t,a.codes!=nil) {return}
    account_codes_confirm(a)
    if !account_test_read(t,s) || !testing.expect(t,account_signed_in(team) && a.view.watch!=nil) {return}

    p.shown=false
    hub.server_stop(&sv)
    running=false
    sync.atomic_store(&a.view.watch.cancel,true)
    for from:=time.tick_now();!sync.atomic_load(&a.view.watch.ended) && time.tick_since(from)<5*time.Second; {
        time.sleep(time.Millisecond)
    }
    if !account_test_read(t,s) {return}
    testing.expect(t,account_signed_in(team) && a.view.watch==nil,"an outage keeps the account it had")
    testing.expect(t,a.retry!={} && a.backoff==ACCOUNT_RETRY)
    account_poll(s,team)
    testing.expect(t,a.task==nil,"it waits before it asks again")
    sv,v={},{}
    if !start(t,&sv,&v,root,port) {return}
    running=true
    a.retry=time.tick_now()
    if !account_test_read(t,s) {return}
    testing.expect(t,account_signed_in(team) && a.view.watch!=nil && a.backoff==0 && a.retry=={})
}
