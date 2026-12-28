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
import "mirai:kai/authority"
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
        a:=&s.kai.team.account
        if a.task!=nil {account_test_wait(a.task)}
        else {
            for from:=time.tick_now();!sync.atomic_load(&a.pairing.shown) && !sync.atomic_load(&a.pairing.done) &&
                time.tick_since(from)<5*time.Second; {time.sleep(time.Millisecond)}
        }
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
    for c in ([]struct {url:string,ok:bool}{
        {"https://kai.test/pair/ABCD-EFGH",true},{"http://127.0.0.1:9000/pair/ABCD-EFGH",true},
        {"",false},{"/pair/ABCD-EFGH",false},{"https:///pair/ABCD-EFGH",false},
        {"https://kai.test/pair/ZZZZ-EFGH",false},{"https://kai.test/pair/ABCD-EFGH?next=x",false},
        {"https://kai.test/login?to=/pair/ABCD-EFGH",false},{"https://ana@kai.test/pair/ABCD-EFGH",false},
        {"file:///pair/ABCD-EFGH",false},
    }) {testing.expectf(t,account_pair_url_valid(c.url,"ABCD-EFGH")==c.ok,"%s",c.url)}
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
    if !testing.expect_value(t,test_account(m,kai_server_text(&sv),"ana","Ana","Desk"),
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
    names:=[]string{"account.register","account.approve","account.revoke"}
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
    account,e:=remote.user_read(publisher)
    if !testing.expect_value(t,e,vcs.Error.None) {return}
    kept,ke:=store.open(fmt.tprintf("%s/publisher",sv.root))
    if !testing.expect_value(t,ke,store.Error.None) {return}
    defer store.close(&kept)
    m:=online.Release_Manifest{game_id={0=id},release_id={0=2},publisher=account.user.id,created_at=1,
        engine_version={0='1'},net_version=1,visibility=.Public}
    online.release_sample(t,&kept,&m,{{"a","game"}})
    testing.expect_value(t,online.release_manifest_sign(&m,&publisher.identity),vcs.Error.None)
    if !testing.expect_value(t,online.release_publish(publisher,&kept,&m),vcs.Error.None) {return}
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

// Runs the launcher until its request to sign in ended.
@(private="file")
account_test_paired :: proc(t:^testing.T,s:^Session,loc:=#caller_location) -> bool {
    team:=s.kai.team
    for start:=time.tick_now();time.tick_since(start)<8*time.Second; {
        account_poll(s,team)
        if team.account.pairing==nil {return true}
        time.sleep(time.Millisecond)
    }
    return testing.expect(t,false,"the request to sign in ends",loc=loc)
}

// The code the launcher shows, once it does.
@(private="file")
account_test_code :: proc(t:^testing.T,s:^Session,loc:=#caller_location) -> string {
    p:=s.kai.team.account.pairing
    if !testing.expect(t,p!=nil,loc=loc) {return ""}
    for from:=time.tick_now();!sync.atomic_load(&p.shown) && !sync.atomic_load(&p.done) &&
        time.tick_since(from)<5*time.Second; {time.sleep(time.Millisecond)}
    testing.expectf(t,sync.atomic_load(&p.shown),"%s",string(p.why[:p.why_length]),loc=loc)
    return strings.clone(account_pair_code(p),context.temp_allocator)
}

@(test)
account_rpc_devices_and_friends :: proc(t:^testing.T) {
    sv:hub.Server
    v:=service.Service{config={play_port=-1}}
    if !kai_server_open(t,&sv,"account-rpc-hub",extension=service.extension(&v)) {return}
    defer hub.server_stop(&sv)
    server:=kai_server_text(&sv)
    k:=kai_fixture(t,"account-rpc")
    if k==nil {return}
    s:=&k.s
    if !test_commands_open(t,s,&k.editor.api) {return}
    defer test_commands_close(s)
    for name in ([]string{"account.recover","kai.login"}) {
        testing.expectf(t,api.method_find(&api_state(s).server,name)==nil,"%s is another way in",name)
    }
    for name in ([]string{"account.register","account.me","account.pair","account.approve",
        "account.profile","account.revoke","friends.list","friends.request",
        "friends.respond","friends.remove","friends.block","friends.invite","friends.invites"}) {
        testing.expectf(t,api.method_find(&api_state(s).server,name)!=nil,"%s",name)
    }
    if !account_test_gesture(t,s,server,"account.register",
        `"handle":"@alice","display_name":"Alice","device":"Desktop"`) {return}
    team:=s.kai.team
    user:=team.machine.user_id
    if !testing.expect(t,user!={} && team.recovery.length==remote.RECOVERY_CODE_LENGTH) {return}
    code:=strings.clone(string(team.recovery.text[:team.recovery.length]),context.temp_allocator)
    account_test_call(t,s,server,"account.me","",false)
    account_test_call(t,s,server,"account.pair","",false)
    account_recovery_confirm(team)
    testing.expect_value(t,team.recovery,Recovery_Code{})
    me:=account_test_call(t,s,server,"account.me","")
    testing.expect(t,strings.contains(me,"alice") && !strings.contains(me,code) && strings.contains(me,ka.hex(user[:])))
    account_test_call(t,s,server,"account.profile",`"presence":"on"`)
    second,bob:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&second,server),vcs.Error.None) {return}
    defer remote.session_close(&second)
    pair,pe:=remote.pair_start(&second,"Laptop")
    if !testing.expect_value(t,pe,vcs.Error.None) {return}
    key:=ka.hex(second.identity.key[:])
    if !account_test_gesture(t,s,server,"account.approve",fmt.tprintf(`"code":"%s"`,pair.code)) {return}
    linked,le:=remote.user_read(&second)
    shared,se:=online.account_me(&second)
    testing.expect(t,le==.None && se==.None && linked.user.id==user && len(linked.user.devices)==2 && shared.presence_opt_in)
    // One revocation, and the device is out of Kai and of Mirai.
    account_test_gesture(t,s,server,"account.revoke",fmt.tprintf(`"public_key":"%s"`,key))
    _,le=remote.user_read(&second)
    _,se=online.account_me(&second)
    testing.expect(t,le!=.None && se!=.None && authority.user_of(sv.backing,second.identity.key)=={})
    if !testing.expect_value(t,remote.session_open_guest(&bob,server),vcs.Error.None) {return}
    defer remote.session_close(&bob)
    made,be:=remote.user_register(&bob,"bob","Bob","PC")
    if !testing.expect_value(t,be,vcs.Error.None) {return}
    b:=made.user
    target:=fmt.tprintf(`"user_id":"%s"`,ka.hex(b[:]))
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
    text:=account_test_call(t,pc,server,"account.pair",`"device":"New PC"`)
    request:Api_Pair
    if !testing.expect(t,json.unmarshal(transmute([]u8)text,&request,
        allocator=context.temp_allocator)==nil && len(request.code)==9 && !request.signed_in &&
        request.approve_url=="" && request.expires_at>time.to_unix_seconds(time.now())) {return}
    // Asked again, the request that waits answers.
    testing.expect(t,strings.contains(account_test_call(t,pc,server,"account.pair",""),request.code))
    account_test_call(t,pc,server,"account.me","",false)
    if !account_test_gesture(t,s,server,"account.approve",fmt.tprintf(`"code":"%s"`,request.code)) ||
       !account_test_paired(t,pc) {return}
    testing.expect(t,pc.kai.team.machine.user_id==user && pc.kai.team.machine.device=="New PC")
    joined:=account_test_call(t,pc,server,"account.me","")
    testing.expect(t,strings.contains(joined,ka.hex(user[:])))
    text=account_test_call(t,pc,server,"account.pair","")
    testing.expect(t,strings.contains(text,`"signed_in":true`) || strings.contains(text,`"signed_in": true`),text)
}

@(test)
account_is_created_and_links_devices_in_the_launcher :: proc(t:^testing.T) {
    sv:hub.Server
    v:=service.Service{config={play_port=-1}}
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
    click :: proc(t:^testing.T,s:^Session,id:ui.Id,size:=[2]f32{900,900}) {
        rect,found:=ui.widget_rect(s.gui.ctx,id)
        if !testing.expect(t,found) {return}
        for phase in 0..<3 {
            input:=ui.Input{size=size,pointer=ui.rect_center(rect)}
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
    _,asks_name:=ui.widget_rect(&ctx,ui.id(&ctx,"account_username"))
    web_link,has_link:=ui.widget_rect(&ctx,ui.id(&ctx,"account_web"))
    card,has_card:=ui.widget_rect(&ctx,ui.id(&ctx,"account_form"))
    testing.expect(t,a.mode==.Pair && !asks_name && has_link && has_card &&
                   ui.rect_contains(card,ui.rect_center(web_link)))
    for save in ([2]bool{false,true}) {
        click(t,s,ui.id(&ctx,"device_edit"))
        frame(t,s,{size={900,900},pointer_absent=true})
        testing.expect(t,ctx.edit.id==ui.id(&ctx,"account_device"))
        input:=ui.Input{size={900,900},pointer_absent=true}
        input.text_count=copy(input.text[:],"Studio")
        frame(t,s,input)
        testing.expect_value(t,kai_typed(kai_team.fields.device[:],
                                         kai_team.fields.device_length),"PC")
        click(t,s,ui.id(&ctx,save?"device_save":"device_cancel"))
        testing.expect(t,!a.edit_device)
        testing.expect_value(t,kai_typed(kai_team.fields.device[:],kai_team.fields.device_length),
                             save?"Studio":"PC")
        frame(t,s,{size={900,900},pointer_absent=true})
    }
    click(t,s,ui.id(&ctx,"account_mode"))
    frame(t,s,{size={900,900},pointer_absent=true})
    _,username:=ui.widget_rect(&ctx,ui.id(&ctx,"account_username"))
    _,display:=ui.widget_rect(&ctx,ui.id(&ctx,"account_name"))
    _,web:=ui.widget_rect(&ctx,ui.id(&ctx,"account_web"))
    _,operator:=ui.widget_rect(&ctx,ui.id(&ctx,"account_operator"))
    testing.expect(t,web && username && display && operator && a.display_len==0)
    for name in ([2]string{"admin","alice"}) {
        click(t,s,ui.id(&ctx,"account_username"))
        input:=ui.Input{size={900,900},pointer_absent=true}
        input.text_count=copy(input.text[:],name)
        frame(t,s,input)
        testing.expect(t,(a.handle_problem=="")==authority.handle_valid(name))
        if name=="admin" {
            click(t,s,ui.id(&ctx,"account_submit",0))
            if !testing.expect(t,a.task==nil) {return}
        }
    }
    click(t,s,ui.id(&ctx,"account_submit",0))
    if !testing.expect(t,a.task!=nil) {return}
    account_test_wait(a.task)
    account_poll(s,kai_team)
    if !testing.expect(t,kai_team.recovery.length>0 && kai_team.machine.handle=="alice") {return}
    frame(t,s,{size={900,900},pointer_absent=true})
    api_state(s).stepping=true
    frame(t,s,{size={900,900},pointer_absent=true})
    _,exposed:=ui.widget_rect(&ctx,ui.id(&ctx,"recovery_saved"))
    testing.expect(t,!exposed && kai_team.recovery.length>0)
    api_state(s).stepping=false
    frame(t,s,{size={900,900},pointer_absent=true})
    frame(t,s,{size={900,900},pointer={2,2},pressed={.Left},down={.Left}})
    if !testing.expect(t,kai_team.recovery.length>0) {return}
    rect,found:=ui.widget_rect(&ctx,ui.id(&ctx,"recovery_saved"))
    if !testing.expect(t,found) {return}
    frame(t,s,{size={900,900},pointer=ui.rect_center(rect),released={.Left}})
    frame(t,s,{size={900,900},pointer=ui.rect_center(rect),pressed={.Left},down={.Left}})
    frame(t,s,{size={900,900},pointer=ui.rect_center(rect),released={.Left}})
    if !testing.expect(t,kai_team.recovery.length==0) {return}
    second:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&second,server),vcs.Error.None) {return}
    defer remote.session_close(&second)
    req,pe:=remote.pair_start(&second,"Laptop")
    if !testing.expect_value(t,pe,vcs.Error.None) {return}
    bob:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&bob,server),vcs.Error.None) {return}
    defer remote.session_close(&bob)
    _,be:=remote.user_register(&bob,"bob","Bob","PC")
    if !testing.expect_value(t,be,vcs.Error.None) {return}
    testing.expect_value(t,online.friend_request(&bob,"alice"),vcs.Error.None)
    projects_view_set(s,.Recent)
    testing.expect(t,a.refresh)
    account_poll(s,kai_team)
    if !testing.expect(t,a.task!=nil) {return}
    account_test_wait(a.task)
    account_poll(s,kai_team)
    if !testing.expect(t,a.view!=nil && a.view.me.user_id!="") {return}
    testing.expect_value(t,a.view.me.display_name,"alice")
    frame(t,s,{size={900,900},pointer_absent=true})
    badge_rect,badge:=ui.widget_rect(&ctx,ui.id(&ctx,"pending",int(Projects_View.Friends)))
    testing.expectf(t,badge && badge_rect.w>0 && badge_rect.x+badge_rect.w<PROJECTS_SIDEBAR,"Projects shows pending at %v",badge_rect)
    projects_view_set(s,.Account)
    frame(t,s,{size={900,900},pointer_absent=true})
    click(t,s,ui.id(&ctx,"link_device"))
    approve:=ui.id(&ctx,"link_approve")
    // A dialog is centered in the window, here the size of the launcher.
    window :: [2]f32{880,560}
    a.code_len=copy(a.code[:],"nope")
    for _ in 0..<2 {frame(t,s,{size=window,pointer_absent=true})}
    click(t,s,approve,window)
    testing.expect(t,a.task==nil && a.link_device,"what is no code is not sent")
    a.code_len=copy(a.code[:],req.code)
    for _ in 0..<2 {frame(t,s,{size=window,pointer_absent=true})}
    click(t,s,approve,window)
    if !testing.expect(t,a.task!=nil && !a.link_device && a.code_len==0) {return}
    account_test_wait(a.task)
    account_poll(s,kai_team)
    me,e:=remote.user_read(&second)
    testing.expect(t,e==.None && len(me.user.devices)==2)
    projects_view_set(s,.Friends)
    if !account_test_push(t,s,proc(q:^Account_Task) -> bool {return len(q.me.devices)==2}) {return}
    frame(t,s,{size={900,900},pointer_absent=true})
    testing.expect(t,a.view.labels.notices.friends==1)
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
    testing.expect_value(t,online.account_presence_set(&bob,true),vcs.Error.None)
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

    // The identity card and device actions stay usable at narrow and wide viewports.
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
        revoke:=ui.id(&ctx,"revoke")
        ui.id_pop(&ctx)
        dm,dm_ok:=ui.widget_rect(&ctx,revoke)
        testing.expectf(t,dm_ok && dm.w>=60 && dm.x+dm.w<=vp.x,"device action %v at %v",dm,vp)
        if vp.x==1440 {
            ui.frame_begin(&ctx,{size=vp,pointer=ui.rect_center(dm),down={.Left},pressed={.Left},clicks=1})
            if ui.box(&ctx,{width=ui.fixed(vp.x),height=ui.fixed(vp.y)}) {projects_body(s,false)}
            ui.frame_end(&ctx)
            ui.frame_begin(&ctx,{size=vp,pointer=ui.rect_center(dm),released={.Left}})
            if ui.box(&ctx,{width=ui.fixed(vp.x),height=ui.fixed(vp.y)}) {projects_body(s,false)}
            ui.frame_end(&ctx)
            testing.expect(t,string(a.revoking[:])==a.view.me.devices[0].public_key && a.task==nil,
                           "Revoke waits for confirmation on the chosen device")
        }
    }
}

@(test)
launcher_counts_only_pending_requests_and_live_invitations :: proc(t:^testing.T) {
    q:=Account_Task{
        friends={friends={{status=.Incoming},{status=.Accepted,user_id="friend",handle="alice"},
                          {status=.Outgoing},{status=.Blocked}}},
        invites={invites={{expires_at=20,from_user="friend"},{expires_at=12,from_user="unknown"}}},
    }
    for c in ([]struct{now:i64,n:Account_Notices}{
        {10,{3,12}}, {12,{2,20}}, {20,{1,0}},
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

// Signing in waits beside the rest of the launcher until a device of the account
// approves it, and is then the login of Kai and of Mirai at once.
@(test)
signing_in_waits_for_an_approval_or_a_cancel :: proc(t:^testing.T) {
    sv:hub.Server
    v:service.Service
    if !kai_server_open(t,&sv,"account-pairing-hub",extension=service.extension(&v)) {return}
    defer hub.server_stop(&sv)
    server:=kai_server_text(&sv)
    first:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&first,server),vcs.Error.None) {return}
    defer remote.session_close(&first)
    alice,ae:=remote.user_register(&first,"alice","Alice","Desktop")
    if !testing.expect_value(t,ae,vcs.Error.None) {return}
    k:=kai_fixture(t,"account-pairing")
    if k==nil {return}
    s:=&k.s
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    k.gui.ctx,k.gui.begun=&ctx,true
    if !test_commands_open(t,s,&k.editor.api) {return}
    defer test_commands_close(s)
    p:=new(Projects)
    defer free(p)
    account_test_shown(s,p)
    defer s.projects=nil
    team:=s.kai.team
    a:=&team.account
    team.fields.server_length=copy(team.fields.server[:],server)
    drawn :: proc(t:^testing.T,s:^Session,name:string) -> bool {
        ctx:=s.gui.ctx
        for _ in 0..<2 {
            ui.frame_begin(ctx,{size={900,700},pointer_absent=true})
            if ui.box(ctx,{width=ui.fixed(880),height=ui.fixed(560)}) {projects_body(s,false)}
            f:=ui.frame_end(ctx)
            testing.expect(t,!f.overflow && ctx.stats.layout_errors==0)
        }
        _,found:=ui.widget_rect(ctx,ui.id(ctx,name))
        return found
    }
    testing.expect(t,a.mode==.Pair && !drawn(t,s,"account_username"),
                   "signing in asks for no username")
    testing.expect(t,!drawn(t,s,"account_lost"))
    team.fields.server_length=copy(team.fields.server[:],vcs.OFFICIAL_SERVER)
    team.fields.device_length=0
    testing.expect(t,drawn(t,s,"account_lost") && drawn(t,s,"account_device"))
    team.fields.server_length=0
    testing.expect(t,drawn(t,s,"account_setup") && !drawn(t,s,"account_submit"))
    team.fields.server_length=copy(team.fields.server[:],server)
    browser:=Account_Pairing{shown=true,expires_at=time.to_unix_seconds(time.now())+600}
    browser.code_length=copy(browser.code[:],"ABCD-EFGH")
    browser.url_length=copy(browser.url[:],"https://kai.test/pair/ABCD-EFGH")
    a.pairing=&browser
    testing.expect(t,drawn(t,s,"account_browser") && drawn(t,s,"account_code_copy") &&
                   !drawn(t,s,"account_web"))
    a.pairing=nil

    command_execute(s,api_state(s),"account.pair",`{"device":"Laptop"}`)
    if code:=account_test_code(t,s);!testing.expect(t,len(code)==9 && drawn(t,s,"account_code")) {return}
    testing.expect(t,drawn(t,s,"account_code_copy"))
    testing.expect(t,!drawn(t,s,"account_browser"),"a server with no web opens no browser")
    ui.frame_begin(&ctx,{size={900,700},pointer_absent=true,keys_pressed={.Escape}})
    if ui.box(&ctx,{width=ui.fixed(880),height=ui.fixed(560)}) {projects_body(s,false)}
    ui.frame_end(&ctx)
    if !testing.expect(t,sync.atomic_load(&a.pairing.cancel)) {return}
    if !account_test_paired(t,s) {return}
    testing.expect(t,team.machine.user_id=={} && !drawn(t,s,"account_code"))

    command_execute(s,api_state(s),"account.pair",`{"device":"Laptop"}`)
    code:=account_test_code(t,s)
    // The launcher goes on meanwhile.
    a.refresh=true
    if !account_test_read(t,s) {return}
    testing.expect(t,a.view.error==.Unauthorized && a.view.watch==nil && a.pairing!=nil)
    label,e:=remote.pair_approve(&first,code)
    if !testing.expect(t,e==.None && label=="Laptop") || !account_test_paired(t,s) {return}
    testing.expect(t,team.machine.user_id==alice.user && team.machine.server==server && team.machine.name=="Alice")
    if !account_test_push(t,s,proc(q:^Account_Task) -> bool {return q!=nil && q.me.handle=="alice"}) {return}
    testing.expect(t,account_signed_in(team) && a.view.watch!=nil && team.recovery.length==0)
}

// A device its account knows, in a store that lost its login, is logged in to
// Kai as the launcher reads the account.
@(test)
the_account_shown_is_the_login_of_the_machine :: proc(t:^testing.T) {
    sv:hub.Server
    v:service.Service
    if !kai_server_open(t,&sv,"account-login-hub",extension=service.extension(&v)) {return}
    defer hub.server_stop(&sv)
    k:=kai_fixture(t,"account-login")
    if k==nil {return}
    s:=&k.s
    if !test_commands_open(t,s,&k.editor.api) {return}
    defer test_commands_close(s)
    p:=new(Projects)
    defer free(p)
    account_test_shown(s,p)
    defer s.projects=nil
    team:=s.kai.team
    server:=kai_server_text(&sv)
    l:remote.Session
    if !testing.expect_value(t,remote.session_open(&l,server,team.machine.identity),vcs.Error.None) {return}
    defer remote.session_close(&l)
    made,e:=remote.user_register(&l,"alice","Alice","Desktop")
    if !testing.expect(t,e==.None && team.machine.user_id=={}) {return}
    team.fields.server_length=copy(team.fields.server[:],server)
    team.account.refresh=true
    if !account_test_read(t,s) {return}
    testing.expect(t,account_signed_in(team) && team.machine.user_id==made.user && team.machine.server==server)
}

@(test)
an_account_without_a_seat_to_watch_stays_signed_in :: proc(t:^testing.T) {
    sv:hub.Server
    v:service.Service
    root:=strings.concatenate({base.test_folder(t,"account-busy-hub"),"/server"},context.temp_allocator)
    why,ok:=hub.server_start(&sv,{root=root,host="127.0.0.1",port=-1,open=true,account_seats=16,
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
    if !testing.expect(t,team.recovery.length>0) {return}
    account_recovery_confirm(team)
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
    reg,e:=remote.user_register(&l,"alice","Alice","Desktop")
    if !testing.expect(t,e==.None) ||
       !testing.expect_value(t,online.account_watch(&l),vcs.Error.None) {return}
    q:=new(Account_Task)
    q.allocator=context.allocator
    defer account_task_free(q)
    {
        context.allocator=runtime.heap_allocator() // as the worker of a request has
        if !testing.expect_value(t,account_listen(q,&l),vcs.Error.None) {return}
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
        `"handle":"alice","display_name":"Alice","device":"Desktop"`) || !testing.expect(t,team.recovery.length>0) {return}
    account_recovery_confirm(team)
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

// Makes an account and takes it; nobody needs its recovery code.
@(private)
test_account :: proc(m:^remote.Machine,server,handle,name,device:string,operator:=[32]u8{}) -> vcs.Error {
    _=remote.machine_register(m,server,handle,name,device,operator) or_return
    return remote.machine_resume(m,server)
}
