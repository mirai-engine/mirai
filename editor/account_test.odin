package editor

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import ka "mirai:cook/kai"
import "mirai:editor/api"
import vcs "mirai:kai"
import "mirai:kai/hub"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:std/base"
import "mirai:std/serial"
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
    team:=s.kai.team
    team.fields.server_length=copy(team.fields.server[:],server)
    command_execute(s,api_state(s),name,fmt.tprintf(`{{%s}}`,fields))
    q:=team.account.task
    if !testing.expectf(t,q!=nil && q.ticket==0,"%s",name) {return false}
    account_test_wait(q)
    ok:=testing.expectf(t,q.error==.None,"%s: %s",name,q.why)
    account_poll(s,team)
    return ok
}

@(test)
account_rpc_devices_and_friends :: proc(t:^testing.T) {
    sv:hub.Server
    if !kai_server_open(t,&sv,"account-rpc-hub") {return}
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
    pair,pe:=remote.account_pair_request(&second,"alice","Laptop")
    if !testing.expect_value(t,pe,vcs.Error.None) {return}
    key:=ka.hex(second.identity.key[:])
    pending:=account_test_call(t,s,server,"account.me","")
    testing.expect(t,strings.contains(pending,key) && strings.contains(pending,"Laptop"))
    account_test_gesture(t,s,server,"account.approve",
        fmt.tprintf(`"request_id":"%s","public_key":"%s","short_code":"%s"`,
                    ka.hex(pair.request_id[:]),key,pair.short_code))
    linked,le:=remote.account_me(&second)
    testing.expect(t,le==.None && linked.presence_opt_in && len(linked.devices)==2)
    account_test_gesture(t,s,server,"account.revoke",fmt.tprintf(`"public_key":"%s"`,key))
    if !testing.expect_value(t,remote.session_open_guest(&bob,server),vcs.Error.None) {return}
    defer remote.session_close(&bob)
    b,be:=remote.account_register(&bob,"bob","Bob","PC")
    if !testing.expect_value(t,be,vcs.Error.None) {return}
    target:=fmt.tprintf(`"user_id":"%s"`,ka.hex(b.user[:]))
    testing.expect_value(t,remote.friend_request(&bob,"alice"),vcs.Error.None)
    account_test_call(t,s,server,"friends.respond",fmt.tprintf(`%s,"accept":true`,target))
    friends:=account_test_call(t,s,server,"friends.list","")
    testing.expect(t,strings.contains(friends,"bob") && strings.contains(friends,"Accepted"))
    id:=ka.hex(pair.request_id[:])
    account_test_call(t,s,server,"friends.invite",fmt.tprintf(
        `%s,"game_id":"%s","release_id":"%s","match_id":"%s","invite_token":"test"`,
        target,id,id,id))
    invites,ie:=remote.friend_invites_poll(&bob)
    testing.expect(t,ie==.None && len(invites)==1)
    testing.expect_value(t,remote.friend_match_invite(&bob,user,{0=1},{0=2},{0=3},"reply",
        time.to_unix_seconds(time.now())+120),vcs.Error.None)
    received:=account_test_call(t,s,server,"friends.invites","")
    testing.expect(t,strings.contains(received,"reply"))
    account_test_call(t,s,server,"friends.block",target)
    testing.expect(t,strings.contains(account_test_call(t,s,server,"friends.list",""),"Blocked"))
    account_test_call(t,s,server,"friends.block",fmt.tprintf(`%s,"unblock":true`,target))
    account_test_call(t,s,server,"friends.request",`"handle":"bob"`)
    account_test_call(t,s,server,"friends.remove",target)
    testing.expect(t,!strings.contains(account_test_call(t,s,server,"friends.invites",""),"reply"))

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
    if !kai_server_open(t,&sv,"account-view-hub") {return}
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
    team:=s.kai.team
    team.fields.server_length=copy(team.fields.server[:],server)
    a:=&team.account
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
    team.view.default_server=server
    a.handle_len=copy(a.handle[:],"alice")
    team.fields.name_length=copy(team.fields.name[:],"Alice")
    team.fields.device_length=copy(team.fields.device[:],"PC")
    frame(t,s,{size={900,900},pointer_absent=true})
    _,manual_server:=ui.widget_rect(&ctx,ui.id(&ctx,"account_server"))
    _,create:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_org_new_open"))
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
    testing.expect(t,manual_server && account_server(team)==server)
    projects_view_set(s,.Friends)
    frame(t,s,{size={900,900},pointer_absent=true})
    _,guest:=ui.widget_rect(&ctx,ui.id(&ctx,"matches_action",0))
    testing.expect(t,guest,"Guests can join by code from Friends")
    testing.expect(t,!p.advanced)
    preview:=Account_Task{params={server=server},match_title="Pilot",match_details="Publisher"}
    a.match=&preview
    frame(t,s,{size={900,900},pointer_absent=true})
    _,join_match:=ui.widget_rect(&ctx,ui.id(&ctx,"match_open"))
    testing.expect(t,join_match && !a.show_match_details)
    click(t,s,ui.id(&ctx,"match_details"))
    testing.expect(t,a.show_match_details)
    click(t,s,ui.id(&ctx,"match_close"))
    testing.expect(t,!a.show_match_details && a.match==nil)
    a.match,a.reply=nil,nil // the test preview lives on the stack
    projects_view_set(s,.Account)
    frame(t,s,{size={900,900},pointer_absent=true})
    _,username:=ui.widget_rect(&ctx,ui.id(&ctx,"account_username"))
    _,display:=ui.widget_rect(&ctx,ui.id(&ctx,"account_name"))
    testing.expect(t,username && display && a.display_len==0)
    click(t,s,ui.id(&ctx,"account_submit",0))
    if !testing.expect(t,a.task!=nil) {return}
    account_test_wait(a.task)
    account_poll(s,team)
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
    req,pe:=remote.account_pair_request(&second,"alice","Laptop")
    if !testing.expect_value(t,pe,vcs.Error.None) {return}
    bob:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&bob,server),vcs.Error.None) {return}
    defer remote.session_close(&bob)
    _,be:=remote.account_register(&bob,"bob","Bob","PC")
    if !testing.expect_value(t,be,vcs.Error.None) {return}
    testing.expect_value(t,remote.friend_request(&bob,"alice"),vcs.Error.None)
    projects_view_set(s,.Recent)
    testing.expect(t,a.refresh)
    account_poll(s,team)
    if !testing.expect(t,a.task!=nil) {return}
    account_test_wait(a.task)
    account_poll(s,team)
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
    _,billing:=ui.widget_rect(&ctx,ui.id(&ctx,"billing_code",0))
    api_state(s).stepping=true
    frame(t,s,{size={900,900},pointer_absent=true})
    _,automated:=ui.widget_rect(&ctx,ui.id(&ctx,"billing_code",0))
    testing.expect(t,billing && !automated)
    api_state(s).stepping=false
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
    account_poll(s,team)
    me,e:=remote.account_me(&second)
    testing.expect(t,e==.None && len(me.pending)==0 && len(me.devices)==2)
    token:=strings.repeat("a",64,context.temp_allocator)
    testing.expect_value(t,account_match_url(server,token),
                         fmt.tprintf("https://127.0.0.1/play/%s",token))
    testing.expect_value(t,account_match_url(server,"../other"),"")
    projects_view_set(s,.Friends)
    if !testing.expect(t,a.task!=nil) {return}
    account_test_wait(a.task)
    account_poll(s,team)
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
        testing.expect(t,ok && button.w==32 && button.h==32)
    }
    click(t,s,more)
    frame(t,s,{size={900,900},pointer_absent=true})
    testing.expect(t,ui.popup_is_open(&ctx,menu) && a.task==nil)
    frame(t,s,{size={900,900},keys_pressed={.Escape}})
    frame(t,s,{size={900,900},pointer_absent=true})
    click(t,s,accept)
    if !testing.expect(t,a.task!=nil) {return}
    account_test_wait(a.task)
    account_poll(s,team)
    if a.task!=nil {account_test_wait(a.task);account_poll(s,team)}
    testing.expect(t,a.view.labels.notices.friends==0 &&
                   a.view.friends.friends[0].status==.Accepted)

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
    testing.expect_value(t,q.labels.matches[0],"Match invitation from @alice")
    testing.expect_value(t,q.labels.matches[1],"Match invitation")
}

@(test)
friend_tokens_copy_as_play_codes :: proc(t:^testing.T) {
    hub:=vcs.Key{0=7}
    token:=[32]u8{0=9}
    server:=vcs.server_text("127.0.0.1:7350",hub,context.temp_allocator)
    text:=match_code(server,ka.hex(token[:]))
    code,ok:=wire.play_code_decode(text)
    testing.expect(t,ok && code.token==token && code.hub_key==wire.Key(hub))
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
    team:=k.team
    if !testing.expect(t,team!=nil && team.status==.Closed) {return}
    testing.expect_value(t,account_server(team),vcs.default_server())
    _,why:=kai_team_of(&s)
    testing.expect(t,strings.contains(why,"Incompatible store version"))
    // An invalid address completes locally, through the same worker as a real refresh.
    if !testing.expect_value(t,account_start(team,"explore.list",{server="invalid"},0),"") {return}
    account_test_wait(team.account.task)
    kai_team_poll(&s)
    testing.expect(t,team.account.task==nil && team.account.catalog!=nil &&
                     team.account.catalog.why!="")
    projects_view_set(&s,.Team)
    kai_team_poll(&s)
    testing.expect(t,team.account.task==nil)
}
