package editor

import "core:fmt"
import "core:net"
import "core:strings"
import "mirai:cook/build"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:online"
import "mirai:platform"
import "mirai:std/base"
import "mirai:transport"
import "mirai:ui"

// A friend supplies only a token. The configured Kai server owns the endpoint and pin.
match_code :: proc(server,token:string) -> string {
    service,key,ok:=build.release_play_endpoint(server)
    if !ok {return ""}
    c:=wire.Play_Join_Code{hub_key=transport.Key(key)}
    if !base.text_set(c.service[:],service) || !vcs.hex_parse(token,c.token[:]) {return ""}
    return wire.play_code_encode(c,context.temp_allocator)
}

match_endpoint :: proc(server,text:string) -> (wire.Play_Join_Code,string) {
    code,valid:=wire.play_code_decode(text)
    if !valid {return {},"Invalid join code. Copy it from the host again."}
    service,key,ok:=build.release_play_endpoint(server)
    if !ok || code.hub_key!=transport.Key(key) || !base.text_set(code.service[:],service) {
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
        // Anybody with the code may look: a device made for the question asks it.
        c:wire.Play_Client
        if !wire.play_open(&c,transport.address_from_endpoint(ep),code.hub_key,transport.key_pair().private) {continue}
        defer wire.play_close(&c)
        f:=wire.Play_Frame{msg=.Inspect,join={invite_token=code.token}}
        if !wire.play_ask(&c,&f) {continue}
        if f.status!=.Ok {return {},wire.play_problem(f.status)}
        return f.preview,""
    }
    return {},wire.play_problem(.Failed)
}

match_worker :: proc(q:^Account_Task,l:^remote.Session) -> string {
    p:=&q.params
    preview,why:=match_resolve(p.server,p.invite_token)
    if why!="" {return why}
    game,release:=online.Game_Id(preview.game_id),online.Release_Id(preview.release_id)
    if p.game_id!="" && (p.game_id!=ka.hex(game[:]) || p.release_id!=ka.hex(release[:]) ||
                         p.match_id!=ka.hex(preview.match_id[:])) {
        return "Invitation does not match this game or version."
    }
    p.game_id,p.release_id,p.match_id=ka.hex(game[:]),ka.hex(release[:]),ka.hex(preview.match_id[:])
    m,e:=online.release_get(l,game,release)
    if e!=.None {return vcs.error_text(e)}
    if m.visibility!=.Public {return "This build is private."}
    for &item in m.artifacts[:m.artifact_count] {
        if item.target!=build.release_target() {continue}
        row:=&q.match_game
        row.params=p^
        row.params.user_id=ka.hex(m.publisher[:])
        row.title=launcher_game_title(base.text_get(item.entry[:]))
        row.author=fmt.tprintf("Publisher %.10s",row.params.user_id)
        row.download_size=fmt.tprintf("%.1f MB",f64(item.size)/1e6)
        q.match_details=fmt.tprintf("Publisher  %s\nVersion  %s",row.params.user_id,p.release_id)
        if q.method=="match.inspect" {
            q.match_installed,_=game_installed(build.release_default_root(),p.game_id,p.release_id)
            match_cover(row,false)
            return ""
        }
        _,problem:=build.release_install(l,&m,"",&q.transfer,launch=true,invite=p.invite_token)
        q.match_installed=problem==""
        if problem=="" {match_cover(row,true)}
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
    if a.match==nil {return}
    // A new invitation can replace a preview already drawn in this frame.
    account_task_free(a.reply)
    a.reply,a.match=a.match,nil
}

match_invitation :: proc(s:^Session,server:string,x:Api_Match_Invite) {
    code:=match_code(server,x.invite_token)
    if code=="" {notify(s,"Invalid invitation");return}
    s.projects.scroll={}
    match_start(s,"match.inspect",{server=server,game_id=x.game_id,release_id=x.release_id,
                                  match_id=x.match_id,invite_token=code})
}

match_paste :: proc(s:^Session,t:^Kai_Team) {
    ctx,a:=s.gui.ctx,&t.account
    server:=account_server(t)
    busy:=a.task!=nil
    paste:=launcher_button(ctx,ui.id(ctx,"matches_action",0),{label="Paste join code",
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
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=11}) {
        heading:="Match preview"
        if v:=a.view;v!=nil && v.params.server==q.params.server {
            for x,i in v.invites.invites {
                if x.match_id==q.params.match_id && i<len(v.labels.matches) {
                    heading=v.labels.matches[i]
                    break
                }
            }
        }
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(32),align_y=.Center}) {
            ui.label(ctx,heading,14,ui.tone(ctx,"text"),0,font=ui.FONT_SEMIBOLD,fade=true)
            if launcher_icon_button(ctx,ui.id(ctx,"match_close"),.Cross,"Dismiss").clicked {
                match_dismiss(a)
                return
            }
        }
        if q.why!="" {kai_line(ctx,q.why,"danger");return}
        row:=&q.match_game
        card:=ui.id(ctx,"match_preview")
        if ui.box(ctx,{id=card,track=true,width=ui.GROW,height=ui.fixed(68),align_y=.Center,gap=14}) {
            launcher_cover(ctx,123,68,explore_art(s,card,row),ui.icon_user(u8(User_Icon.Gamepad)))
            detail:=fmt.tprintf("%s · Version %.10s · %s",row.author,q.params.release_id,row.download_size)
            launcher_identity(ctx,row.title,detail,title_size=17,subtitle_size=13,gap=5)
            if ai_pointer_on(ctx,card) {ui.tooltip(ctx,q.match_details)}
            action:=q.match_installed?"Join":"Install & join"
            if launcher_button(ctx,ui.id(ctx,"match_open"),{label=action,variant="accent",
               icon=q.match_installed?.Play:.Import,disabled=a.task!=nil}).clicked {
                match_start(s,"match.play",q.params)
            }
        }
        ui.text(ctx,"Only run games from publishers you trust. Direct peers see your network address.",
                ui.prose(ctx,12,LAUNCHER_DIM))
        launcher_divider(ctx)
    }
}

match_invite_friend :: proc(s:^Session,f:Api_Friend) {
    t:=s.kai.team
    a:=&t.account
    if !f.online || !account_signed_in(t) {return}
    id:string
    if active:=a.view.me.active_match;active.joinable {id=active.match_id}
    else if q:=a.match;q!=nil && q.why=="" && q.params.server==account_server(t) {
        id=q.params.match_id
    }
    if id=="" {return}
    if launcher_button(s.gui.ctx,ui.id(s.gui.ctx,"send"),{label="Invite",variant="field",
       icon=ui.icon_user(u8(User_Icon.Gamepad)),disabled=a.task!=nil}).clicked {
        match_start(s,"friends.invite",{server=account_server(t),match_id=id,user_id=f.user_id})
    }
}
