package editor

import "core:fmt"
import "core:net"
import "core:strings"
import "mirai:cook/build"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:platform"
import "mirai:std/base"
import "mirai:ui"

// A friend supplies only a token. The configured Kai server owns the endpoint and pin.
match_code :: proc(server,token:string) -> string {
    service,key,ok:=build.release_play_endpoint(server)
    if !ok {return ""}
    c:=wire.Play_Join_Code{hub_key=wire.Key(key)}
    if !base.text_set(c.service[:],service) || !vcs.hex_parse(token,c.token[:]) {return ""}
    return wire.play_code_encode(c,context.temp_allocator)
}

match_endpoint :: proc(server,text:string) -> (wire.Play_Join_Code,string) {
    code,valid:=wire.play_code_decode(text)
    if !valid {return {},"Invalid join code. Copy it from the host again."}
    service,key,ok:=build.release_play_endpoint(server)
    if !ok || code.hub_key!=wire.Key(key) || !base.text_set(code.service[:],service) {
        return {},"Code belongs to another Play service. Check the server in Settings."
    }
    return code,""
}

match_resolve :: proc(server,text:string) -> (p:wire.Play_Preview,why:string) {
    code,problem:=match_endpoint(server,text)
    if problem!="" {return {},problem}
    a,b,_:=net.resolve(base.text_get(code.service[:]))
    for ep in ([2]net.Endpoint{a,b}) {
        if ep.address==nil {continue}
        c:wire.Play_Conn
        if !wire.play_dial(&c,wire.address_from_endpoint(ep),code.hub_key) {continue}
        defer wire.play_close(&c)
        req:=wire.Play_Frame{msg=.Inspect,invite_token=code.token}
        reply:wire.Play_Frame
        if !wire.play_send(&c,&req) || !wire.play_recv(&c,&reply) || reply.msg!=.Inspect {
            continue
        }
        if reply.status!=.Ok {return {},wire.play_problem(reply.status)}
        return reply.preview,""
    }
    return {},wire.play_problem(.Failed)
}

match_worker :: proc(q:^Account_Task,l:^remote.Session) -> string {
    p:=&q.params
    preview,why:=match_resolve(p.server,p.invite_token)
    if why!="" {return why}
    game,release:=vcs.Game_Id(preview.game_id),vcs.Release_Id(preview.release_id)
    if p.game_id!="" && (p.game_id!=ka.hex(game[:]) || p.release_id!=ka.hex(release[:]) ||
                         p.match_id!=ka.hex(preview.match_id[:])) {
        return "Invitation does not match this game or version."
    }
    p.game_id,p.release_id,p.match_id=ka.hex(game[:]),ka.hex(release[:]),ka.hex(preview.match_id[:])
    m,e:=remote.release_get(l,game,release)
    if e!=.None {return vcs.error_text(e)}
    if m.visibility!=.Public {return "This build is private."}
    for &item in m.artifacts[:m.artifact_count] {
        if item.target!=build.release_target() {continue}
        name:=launcher_game_title(base.text_get(item.entry[:]))
        q.match_title=fmt.tprintf("%s   ·   %.1f MB",name,f64(item.size)/1e6)
        q.match_details=fmt.tprintf("Publisher  %s\nVersion  %s",ka.hex(m.publisher[:]),p.release_id)
        if q.method=="match.inspect" {
            q.match_installed,_=game_installed(build.release_default_root(),p.game_id,p.release_id)
            return ""
        }
        _,problem:=build.release_install(l,&m,"",&q.transfer,launch=true,invite=p.invite_token)
        q.match_installed=problem==""
        if problem=="" {match_cover(p^)}
        return problem
    }
    return "This version isn't available on this device."
}

match_start :: proc(s:^Session,method:string,p:Api_Account_Params) {
    t:=s.kai.team
    if why:=account_start(t,method,p,0);why!="" {notify(s,why);return}
    if method=="match.inspect" {match_dismiss(&t.account)}
}

@(private)
match_dismiss :: proc(a:^Account_View) {
    a.show_match_details=false
    if a.match==nil {return}
    // A new invitation can replace a preview already drawn in this frame.
    account_task_free(a.reply)
    a.reply,a.match=a.match,nil
}

match_invitation :: proc(s:^Session,server:string,x:Api_Match_Invite,join:bool) {
    code:=match_code(server,x.invite_token)
    if code=="" {notify(s,"Invalid invitation");return}
    if !join {
        if !platform.clipboard_set(s.app.platform,code) {notify(s,"Cannot copy code")}
        else {notify(s,"Join code copied")}
        return
    }
    s.projects.scroll={}
    match_start(s,"match.inspect",{server=server,game_id=x.game_id,release_id=x.release_id,
                                  match_id=x.match_id,invite_token=code})
}

match_paste :: proc(s:^Session,t:^Kai_Team) {
    ctx,a:=s.gui.ctx,&t.account
    server:=account_server(t)
    busy:=a.task!=nil
    paste:=ui.button(ctx,ui.id(ctx,"matches_action",0),{label="Paste join code",
        icon=ui.icon_user(u8(User_Icon.Gamepad)),variant="field",height=34,disabled=busy,
        tip="Join a match with a code from the clipboard"})
    shortcut:=.Primary in ctx.input.modifiers && .V in ctx.input.keys_pressed &&
              ctx.edit.id==0 && ctx.popup.count==0 && a.codes==nil
    if paste.clicked || !busy && shortcut {
        if _,_,ok:=vcs.server_parse(server);!ok {
            notify(s,"Set up the Kai server in Settings > Advanced to join a match.")
            return
        }
        text,ok:=platform.clipboard_get(s.app.platform)
        text=strings.trim_space(text)
        if !ok || len(text)==0 || len(text)>427 {notify(s,"Copy a join code first");return}
        s.projects.scroll={}
        match_start(s,"match.inspect",{server=server,invite_token=text})
    }
}

match_preview :: proc(s:^Session,t:^Kai_Team) {
    ctx,a:=s.gui.ctx,&t.account
    if a.task!=nil && a.task.method=="match.inspect" {kai_line(ctx,"Checking match...")}
    q:=a.match
    if q==nil || q.params.server!=account_server(t) {return}
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=6,
       padding=ui.padding_all(12),fill=ui.tone(ctx,"well"),radius=8}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(28),align_y=.Center}) {
            ui.label(ctx,q.why==""?q.match_title:"Cannot join match",ui.metric(ctx,"font_heading"),
                     ui.tone(ctx,"text"),0,font=ui.FONT_SEMIBOLD,fade=true)
            if ui.icon_button(ctx,ui.id(ctx,"match_close"),.Cross,26,"ghost","Dismiss").clicked {
                match_dismiss(a)
                return
            }
        }
        if q.why!="" {kai_line(ctx,q.why,"danger");return}
        if ui.button(ctx,ui.id(ctx,"match_details"),{label="Publisher & version",
           variant="ghost",height=28,icon=a.show_match_details?.Chevron_Down:.Chevron_Right}).clicked {
            a.show_match_details=!a.show_match_details
        }
        if a.show_match_details {kai_line(ctx,q.match_details)}
        kai_line(ctx,"Only run games from publishers you trust. Direct peers see your network address.")
        action:=q.match_installed?"Join match":"Install & join"
        if ui.button(ctx,ui.id(ctx,"match_open"),{label=action,variant="accent",
           height=36,disabled=a.task!=nil}).clicked {match_start(s,"match.play",q.params)}
    }
}

match_invite_friend :: proc(s:^Session,f:Api_Friend) {
    t:=s.kai.team
    a:=&t.account
    q:=a.match
    if q==nil || q.why!="" || q.params.server!=account_server(t) {return}
    if ui.icon_button(s.gui.ctx,ui.id(s.gui.ctx,"send"),ui.icon_user(u8(User_Icon.Gamepad)),
       32,"field","Invite to match",disabled=a.task!=nil).clicked {
        p:=q.params
        code,_:=wire.play_code_decode(p.invite_token)
        p.user_id,p.invite_token=f.user_id,ka.hex(code.token[:])
        match_start(s,"friends.invite",p)
    }
}
