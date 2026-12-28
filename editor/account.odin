package editor

import "core:crypto"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import sdl "vendor:sdl3"
import "mirai:cook/build"
import "mirai:editor/api"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:online"
import "mirai:platform"
import "mirai:std/base"
import "mirai:ui"

ACCOUNT_RETRY :: 3*time.Second
ACCOUNT_RETRY_MAX :: 60*time.Second // while the server has no seat for the watch

// Of the account this device made, shown until the person says it is saved:
// the server keeps its hash alone.
Recovery_Code :: struct {
    text:[64]u8,
    length:int,
    copied:time.Tick, // zero until it is on the clipboard
}

Account_View :: struct {
    task,view,reply,match,catalog:^Account_Task,
    pairing:^Account_Pairing,
    catalog_problem:string,
    visible,refresh,edit_name:bool,
    mode:enum {Pair,Create},
    display:[vcs.NAME_MAX]u8,
    display_len:int,
    edit_device,link_device,add_friend,show_blocked:bool,
    device:[vcs.NAME_MAX]u8,
    device_len:int,
    pair_copied:time.Tick,
    handle_problem:string,
    handle,friend:[authority.HANDLE_MAX+1]u8,
    handle_len,friend_len:int,
    code:[16]u8,
    code_len:int,
    revoking:[64]u8,
    scroll:f32,
    retry:time.Tick,
    backoff:time.Duration, // last wait for a seat to watch from, or for the server while hidden; zero once it watches
    inspected:[65]u8, // last invitation previewed automatically
}

Account_Labels :: struct {
    handle:string,
    notices:Account_Notices,
    friends,matches:[]string,
    blocked:int,
}

Account_Notices :: struct {
    friends:int,
    expires:i64, // earliest pending invitation, Unix seconds
}

account_notices :: proc(q:^Account_Task,now:i64) -> (n:Account_Notices) {
    for f in q.friends.friends {if f.status==.Incoming {n.friends+=1}}
    for x in q.invites.invites {
        if x.expires_at<=now {continue}
        n.friends+=1
        if n.expires==0 || x.expires_at<n.expires {n.expires=x.expires_at}
    }
    return
}

// Form row text once per snapshot, including the sender lookup for each invitation.
account_labels :: proc(q:^Account_Task) {
    a:=context.temp_allocator
    r:=&q.labels
    r.notices=account_notices(q,time.to_unix_seconds(time.now()))
    r.handle=fmt.tprintf("@%s",q.me.handle)
    friends,fe:=make([]string,len(q.friends.friends),a)
    matches,me:=make([]string,len(q.invites.invites),a)
    if fe!=nil || me!=nil {q.error=.Out_Of_Memory;q.me={};return}
    r.blocked=0
    for f,i in q.friends.friends {
        if f.status==.Blocked {r.blocked+=1}
        state:=[online.Friend_Status]string{.Incoming="Friend request",.Outgoing="Request sent",
            .Accepted=f.online?"Online":"Offline",.Blocked="Blocked"}
        friends[i]=fmt.tprintf("@%s",f.handle)
        if status:=state[f.status];status!="" {
            friends[i]=fmt.tprintf("%s · %s",friends[i],status)
        }
    }
    for x,i in q.invites.invites {
        matches[i]="Match invitation"
        for f in q.friends.friends {
            if f.user_id==x.from_user && f.handle!="" {
                matches[i]=fmt.tprintf("Match invitation from @%s",f.handle)
                break
            }
        }
    }
    r.friends,r.matches=friends,matches
}

account_server :: proc(t:^Kai_Team) -> string {
    return kai_typed(t.fields.server[:],t.fields.server_length)
}

// Only once the person said it is saved.
account_recovery_confirm :: proc(t:^Kai_Team) {
    crypto.zero_explicit(&t.recovery,size_of(t.recovery))
    t.account.refresh=true
}

@(private)
account_new_invitation :: proc(previous,next:^Account_Task,now:i64) -> bool {
    if previous==nil || previous.me.user_id=="" || previous.me.user_id!=next.me.user_id ||
       previous.params.server!=next.params.server {return false}
    for invite in next.invites.invites {
        if invite.expires_at<=now {continue}
        seen:=false
        for old in previous.invites.invites {
            if old.invite_id==invite.invite_id {seen=true;break}
        }
        if !seen {return true}
    }
    return false
}

@(private)
account_backoff :: proc(a:^Account_View) -> time.Tick {
    a.backoff=clamp(2*a.backoff,ACCOUNT_RETRY,ACCOUNT_RETRY_MAX)
    return time.tick_add(time.tick_now(),a.backoff)
}

@(private)
account_view_set :: proc(s:^Session,t:^Kai_Team,q:^Account_Task) {
    a:=&t.account
    // Hidden, an outage keeps the last account read: the watch comes back to it, and an invitation
    // that came meanwhile is told from those it had.
    if !a.visible && q.error==.Unreachable && account_signed_in(t) && q.params.server==account_server(t) {
        account_task_free(q)
        a.retry=account_backoff(a)
        return
    }
    if s.app!=nil && s.app.platform!=nil && q.params.server==account_server(t) &&
       !platform.input_frame(s.app.platform).window.focused &&
       account_new_invitation(a.view,q,time.to_unix_seconds(time.now())) {
        platform.window_flash(s.app.platform,.Until_Focused)
    }
    account_task_free(a.view)
    a.view=q
    if q.me.user_id!="" {a.mode=.Pair}
    a.retry={}
    if q.watch!=nil {a.backoff=0}
    else if q.error==.Unreachable {a.retry=time.tick_add(time.tick_now(),ACCOUNT_RETRY)}
    else if q.me.user_id!="" {a.retry=account_backoff(a)}
    if q.logged {kai_team_wrote(s)}
    editor_ui_wake(s)
}

account_poll :: proc(s:^Session,t:^Kai_Team) {
    a:=&t.account
    if a.reply!=nil {account_task_free(a.reply);a.reply=nil}
    account_pair_poll(s,t)
    shown:=t.status==.Open && s.projects!=nil && s.projects.shown
    if v:=a.view;shown && v!=nil && v.labels.notices.expires!=0 {
        if now:=time.to_unix_seconds(time.now());now>=v.labels.notices.expires {
            v.labels.notices=account_notices(v,now)
            editor_ui_wake(s)
        }
    }
    if shown && !a.visible && (a.view==nil || a.view.watch==nil) {a.refresh=true}
    a.visible=shown
    if v:=a.view;v!=nil && v.watch!=nil && v.params.server==account_server(t) {
        w:=v.watch
        if next:=sync.atomic_exchange(&w.pending,nil);next!=nil {
            next.watch,v.watch=w,nil
            account_view_set(s,t,next)
        }
        if sync.atomic_load(&w.ended) {
            if a.task==nil {
                account_watch_free(w)
                a.view.watch=nil
                a.refresh=true
            }
        } else if a.refresh {
            sync.atomic_store(&w.refresh,true)
            a.refresh=false
        }
    }
    if q:=a.task;q!=nil {
        if !sync.atomic_load(&q.done) {return}
        if q.ticket!=0 {
            st:=api_state(s)
            if st!=nil && api.kept_waits(&st.server,q.ticket) {return}
            account_task_free(q)
            a.task=nil
            return
        }
        a.task=nil
        editor_ui_wake(s)
        switch {
        case q.method=="account.web":
            if q.why!="" {notify(s,q.why)}
            else {account_web_open(s,q.web_url)}
            account_task_free(q)
        case q.method=="explore.list":
            account_task_free(a.catalog)
            a.catalog=q
        case q.method=="explore.more":
            if !explore_append_page(a.catalog,q) {account_task_free(q)}
        case game_transfer_active(q) && sync.atomic_load(&q.cancel):
            notify(s,"Download cancelled")
            account_task_free(q)
        case q.method=="explore.play" || q.method=="explore.install" ||
             q.method=="explore.uninstall":
            root:=build.release_default_root()
            explore_refresh_game(a.catalog,root,q.params.game_id)
            if match:=a.match;match!=nil && match.params.game_id==q.params.game_id {
                match.match_installed,_=game_installed(root,match.params.game_id,
                                                       match.params.release_id)
            }
            done:="Opening game"
            if q.method=="explore.install" {done="Game installed"}
            else if q.method=="explore.uninstall" {done="Game uninstalled"}
            notify(s,q.why!=""?q.why:done)
            account_task_free(q)
        case q.method=="match.inspect" || q.method=="match.play":
            account_task_free(a.match)
            a.match=q
            if q.method=="match.play" {
                explore_refresh_game(a.catalog,build.release_default_root(),q.params.game_id)
                if q.why=="" {notify(s,"Opening game")}
            }
        case q.method=="account.me": account_view_set(s,t,q)
        case:
            if q.recovery.length>0 {
                t.recovery=q.recovery
                if s.projects!=nil {projects_view_set(s,.Account)}
            }
            if q.logged {kai_team_wrote(s)}
            if q.error!=.None {notify(s,q.why)}
            else if q.method=="friends.invite" {notify(s,"Invitation sent")}
            else if q.method=="account.approve" {notify(s,fmt.tprintf("%s joined your account",q.joined))}
            account_changed_here(t)
            account_task_free(q)
        }
    }
    if t.recovery.length>0 {return}
    server:=account_server(t)
    if a.view!=nil && a.view.params.server!=server {
        account_task_free(a.view)
        a.view=nil
        if a.pairing!=nil {sync.atomic_store(&a.pairing.cancel,true)}
        a.revoking={}
        a.show_blocked=false
        a.refresh=true
    }
    // Hidden, only the watch of an account already open comes back.
    if shown?s.projects.view==.Settings && s.projects.advanced:!account_signed_in(t) {return}
    if a.retry!={} && time.tick_since(a.retry)>=0 {a.refresh=true}
    if a.refresh {
        if _,_,ok:=vcs.server_parse(server);!ok {return}
        a.refresh=false
        a.retry={}
        if why:=account_start(t,"account.me",{server=server},0);why!="" {notify(s,why)}
    }
}

@(private)
account_copy :: proc(s:^Session,id:ui.Id,code:string,at:^time.Tick) {
    ctx:=s.gui.ctx
    left:=KAI_COPIED_SHOW-time.tick_since(at^)
    copied:=at^!={} && left>0
    if copied {ui.redraw_at(ctx,ctx.time+time.duration_seconds(left))}
    if launcher_button(ctx,id,{icon=copied?.Check:.Copy,width=32,height=32,
       icon_color=copied?LAUNCHER_ONLINE:LAUNCHER_DIM,tip=copied?"Copied":"Copy code"}).clicked &&
       s.app!=nil && s.app.platform!=nil && platform.clipboard_set(s.app.platform,code) {
        at^=time.tick_now()
    }
}

@(private)
account_intro :: proc(ctx:^ui.Context,text:string) {
    style:=ui.prose(ctx,13,LAUNCHER_BODY)
    style.align_x=.Center
    ui.text(ctx,text,style,ui.GROW)
}

account_recovery_build :: proc(s:^Session,t:^Kai_Team) {
    ctx,a,r:=s.gui.ctx,&t.account,&t.recovery
    // Never reuse the frame showing the code for an API capture or simulated input.
    editor_ui_wake(s)
    if st:=api_state(s);st!=nil && (st.stepping || st.in_call>0) {return}
    if ui.modal(ctx,ui.id(ctx,"account_recovery"),{width=438,padding=26,gap=16,
       scroll=&a.scroll,fill=LAUNCHER_CARD}) {
        ui.label(ctx,"Save your recovery code",22,width=0,center=true,font=ui.FONT_SEMIBOLD)
        account_intro(ctx,"If you lose every device, this code gives you the account back "+
                          "in Kai Web. You cannot see it again.")
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(56),align_y=.Center,fill=LAUNCHER_WELL,
           radius=8,stroke=LAUNCHER_RING,stroke_width=1,padding={4,0,8,0}}) {
            ui.text_field(ctx,ui.id(ctx,"recovery_text"),r.text[:],&r.length,{read_only=true,
                          bare=true,height=40,width=ui.GROW,text={font=ui.FONT_MONO,size=14}})
            account_copy(s,ui.id(ctx,"recovery_copy"),string(r.text[:r.length]),&r.copied)
        }
        if launcher_primary(ctx,ui.id(ctx,"recovery_saved"),"I saved this code") {
            account_recovery_confirm(t)
        }
    }
}

@(private)
account_web_url :: proc(server,origin,token:string) -> string {
    official :: "https://"+vcs.OFFICIAL_HOST
    if server=="" && token=="" {return official+"/"}
    if token=="" {return ""}
    site:=strings.trim_suffix(origin,"/")
    if origin=="" && server==vcs.OFFICIAL_SERVER {site=official}
    if !account_web_origin(site) {return ""}
    return fmt.tprintf("%s/#token=%s",site,token)
}

// Only hand the OS a web origin, never an arbitrary URI from a custom server.
@(private)
account_web_origin :: proc(site:string) -> bool {
    host:=strings.trim_prefix(site,"https://")
    if host==site {host=strings.trim_prefix(site,"http://")}
    if host==site || host=="" || len(site)>2048 {return false}
    for c in host {
        switch c {
        case 'a'..='z','0'..='9','-','.',':','[',']':
        case: return false
        }
    }
    return true
}

@(private)
account_web_open :: proc(s:^Session,url:string) {
    link,e:=strings.clone_to_cstring(url,context.temp_allocator)
    if e!=nil || !sdl.OpenURL(link) {notify(s,"Could not open Kai Web in your browser")}
}

@(private)
account_web_button :: proc(s:^Session,t:^Kai_Team,shortcut:=false,icon_only:=false) {
    ctx:=s.gui.ctx
    // Offline, the machine still knows its login.
    signed:=t.machine.user_id!={} && !(t.account.view!=nil && t.account.view.error==.Unauthorized)
    if icon_only {
        if !ui.icon_button(ctx,ui.id(ctx,"account_web"),ui.icon_user(u8(User_Icon.Arrow_Up_Right)),
            24,"ghost","Open in Kai Web",disabled=signed && t.account.task!=nil).clicked {return}
    } else if !launcher_button(ctx,ui.id(ctx,"account_web"),{label="Open Kai Web",icon_after=true,
       icon=ui.icon_user(u8(User_Icon.Arrow_Up_Right)),icon_size=15,size=shortcut?12:13,
       padding=shortcut?2:13,variant=shortcut?"ghost":"field",height=shortcut?30:34,
       disabled=signed && t.account.task!=nil},ui.FONT_MEDIUM,
       shortcut?LAUNCHER_BODY:ui.tone(ctx,"text")).clicked {return}
    if st:=api_state(s);st!=nil && (st.stepping || st.in_call>0) {return}
    if !signed {account_web_open(s,account_web_url("","",""));return}
    if why:=account_start(t,"account.web",{server=t.machine.server},0);why!="" {notify(s,why)}
}

account_signed_in :: proc(t:^Kai_Team) -> bool {
    v:=t.account.view
    return v!=nil && v.params.server==account_server(t) && v.me.user_id!=""
}

// The watch reports what this account changes. Without one, read the account again.
account_changed_here :: proc(t:^Kai_Team) {
    if !account_signed_in(t) || t.account.view.watch==nil {t.account.refresh=true}
}

account_page :: proc(s:^Session) {
    ctx:=s.gui.ctx
    if s.kai==nil || s.kai.team==nil || s.kai.team.status==.Closed {
        kai_line(ctx,"Account features are unavailable on this device.","danger")
        return
    }
    t:=s.kai.team
    signed:=account_signed_in(t)
    if s.projects.view==.Account && !signed {
        if t.recovery.length>0 {return}
        if ui.box(ctx,{width=ui.GROW,height=ui.GROW,align_x=.Center,align_y=.Center}) {
            pairing:=t.account.pairing!=nil && !sync.atomic_load(&t.account.pairing.cancel)
            if ui.scroll_area(ctx,ui.id(ctx,"account_form"),&s.projects.scroll,
               {width=ui.grow(0,pairing?414:392),height=ui.FIT,max_height=max(180,min(ctx.size.y,
                f32(PROJECTS_WINDOW.y))-60),direction=.Column}) {
                border :: ui.Color{0x2b,0x2e,0x3c,255}
                create:=!pairing && t.account.mode==.Create
                if ui.box(ctx,{width=ui.GROW,height=ui.FIT,
                   direction=.Column,align_x=.Center,fill=LAUNCHER_CARD,stroke=border,
                   stroke_width=1,radius=12,padding={28,create?24:28,28,pairing||create?18:0}}) {
                    account_form(s,t)
                }
            }
        }
        return
    }
    if ui.scroll_area(ctx,ui.id(ctx,"account_page"),&s.projects.scroll,
       {width=ui.GROW,height=ui.GROW,direction=.Column}) {
        if s.projects.view==.Account {account_profile(s,t);return}
        match_preview(s,t)
        if signed {account_friends_build(s,t.account.view,time.to_unix_seconds(time.now()))}
        else if launcher_empty_box(ctx,ui.icon_user(u8(User_Icon.Users)),
                "Sign in to add friends and receive match invitations.",height=230,icon_size=36) {
            if ui.button(ctx,ui.id(ctx,"friends_sign_in"),{label="Sign in",
               variant="accent",height=36,width=100,center=true}).clicked {
                t.account.mode=.Pair
                projects_view_set(s,.Account)
            }
        }
    }
}

@(private)
account_switch :: proc(s:^Session,t:^Kai_Team) {
    ctx,a:=s.gui.ctx,&t.account
    create:=a.mode==.Create
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(26),align_x=.Center,align_y=.Center,gap=3}) {
        ui.label(ctx,create?"Already have an account?":"New to Mirai?",13,LAUNCHER_DIM)
        if launcher_button(ctx,ui.id(ctx,"account_mode"),{label=create?"Sign in":"Create account",
           padding=3,height=26},ui.FONT_MEDIUM,LAUNCHER_LINK).clicked {
            if a.edit_device {
                if kai_typed(a.device[:],a.device_len)!="" {account_device_save(t)}
                else {a.edit_device=false}
            }
            a.mode=create?.Pair:.Create
            s.projects.scroll={}
        }
    }
}

@(private)
account_handle_problem :: proc(name:string) -> string {
    if name=="" || authority.handle_valid(name) {return ""}
    if len(name)<authority.HANDLE_MIN || len(name)>authority.HANDLE_MAX {
        return "3 to 24 characters."
    }
    if !authority.handle_formed(name) {return "Start with a letter. Use A-Z, 0-9, _ or -."}
    return "Name reserved."
}

@(private)
account_username :: proc(ctx:^ui.Context,a:^Account_View) -> string {
    id:=ui.id(ctx,"account_username")
    name:=strings.trim_prefix(kai_typed(a.handle[:],a.handle_len),"@")
    // Validation folds case into temporary storage. Only do it on entry and edits.
    if _,shown:=ui.widget_rect(ctx,id);!shown {a.handle_problem=account_handle_problem(name)}
    problem:=a.handle_problem
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(19),align_y=.Center}) {
        ui.label(ctx,"Username",13,width=0,font=ui.FONT_MEDIUM)
        if problem!="" {ui.label(ctx,problem,12,ui.tone(ctx,"danger"))}
    }
    ui.spacer(ctx,0,6)
    stroke:=problem!=""?ui.tone(ctx,"danger"):ctx.edit.id==id?ui.tone(ctx,"focus"):LAUNCHER_RING
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(36),fill=LAUNCHER_WELL,radius=6,
       stroke=stroke,stroke_width=1,padding={10,0,10,0},align_y=.Center}) {
        if a.handle_len==0 || a.handle[0]!='@' {ui.label(ctx,"@",14,LAUNCHER_DIM)}
        if ui.text_field(ctx,id,a.handle[:],&a.handle_len,
           {live=true,height=36,bare=true,padding=4,text={size=14}}).changed {
            name=strings.trim_prefix(kai_typed(a.handle[:],a.handle_len),"@")
            a.handle_problem=account_handle_problem(name)
            if problem!=a.handle_problem {ui.redraw_at(ctx,ctx.time)}
        }
        if name!="" && a.handle_problem=="" {ui.icon(ctx,.Check,LAUNCHER_ONLINE,16)}
    }
    return name
}

@(private)
account_device_save :: proc(t:^Kai_Team) {
    a,f:=&t.account,&t.fields
    f.device_length=copy(f.device[:],kai_typed(a.device[:],a.device_len))
    a.edit_device=false
}

@(private)
account_device :: proc(ctx:^ui.Context,t:^Kai_Team) -> string {
    a,f:=&t.account,&t.fields
    name:=kai_typed(f.device[:],f.device_length)
    id:=ui.id(ctx,"account_device")
    laptop:=ui.icon_user(u8(User_Icon.Laptop))
    if name=="" && !a.edit_device {a.edit_device,a.device_len=true,0}
    if !a.edit_device {
        edit:=ui.id(ctx,"device_edit")
        look:=ui.sheet_look(ctx,"button","field",ui.widget_states(ctx,edit))
        look.fill,look.radius=ctx.hot==edit?LAUNCHER_HOVER:LAUNCHER_FIELD,ui.padding_all(7)
        layout:=ui.Layout{width=ui.GROW,height=ui.fixed(42),align_y=.Center,
                          gap=10,padding={13,0,13,0}}
        it:=ui.button_begin(ctx,edit,{holds=true,layout=&layout,look=&look,tip="Edit device name"})
        ui.icon(ctx,laptop,LAUNCHER_DIM,18)
        ui.label(ctx,name,13,width=0,font=ui.FONT_MEDIUM,fade=true)
        ui.icon(ctx,.Edit,LAUNCHER_DIM,15)
        ui.button_end(ctx)
        if it.clicked {
            a.device_len=copy(a.device[:],name)
            a.edit_device=true
            ui.edit_request(ctx,id)
        }
        return name
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(42),align_y=.Center,padding={10,0,4,0},
       fill=LAUNCHER_WELL,radius=7,stroke=ctx.edit.id==id?ui.tone(ctx,"focus"):LAUNCHER_RING,
       stroke_width=1}) {
        ui.icon(ctx,laptop,LAUNCHER_DIM,18)
        result:=ui.text_field(ctx,id,a.device[:],&a.device_len,
                              {placeholder="Device name",live=true,bare=true,height=40,padding=8})
        draft:=kai_typed(a.device[:],a.device_len)
        save:=launcher_icon_button(ctx,ui.id(ctx,"device_save"),.Check,"Save device name",
                                   disabled=draft=="",size=30).clicked
        cancel:=launcher_icon_button(ctx,ui.id(ctx,"device_cancel"),.Cross,"Cancel",size=30).clicked
        if cancel || result.cancelled {a.edit_device=false;return name}
        if draft!="" && (save || result.committed && .Enter in ctx.input.keys_pressed) {
            account_device_save(t)
        }
        return draft
    }
    return name
}

@(private)
account_form :: proc(s:^Session,t:^Kai_Team) {
    ctx,a,f:=s.gui.ctx,&t.account,&t.fields
    if p:=a.pairing;p!=nil && !sync.atomic_load(&p.cancel) {account_pairing_build(s,p);return}
    a.pair_copied={}
    if v:=a.view;v!=nil && v.error!=.None && v.error!=.Unauthorized {
        kai_line(ctx,v.why,"danger")
        ui.spacer(ctx,0,12)
    }
    create:=a.mode==.Create
    server:=account_server(t)
    username:string
    if create {
        ui.label(ctx,"Create account",22,font=ui.FONT_SEMIBOLD,spacing=-0.03)
        ui.spacer(ctx,0,4)
        account_switch(s,t)
        ui.spacer(ctx,0,14)
        username=account_username(ctx,a)
        ui.spacer(ctx,0,11)
        launcher_field(ctx,"account_name",a.display[:],&a.display_len,"Display name (optional)",
                       hint=username,width=336)
        if server!=vcs.OFFICIAL_SERVER {
            ui.spacer(ctx,0,7)
            launcher_field(ctx,"account_operator",f.operator[:],&f.operator_length,
                           "Operator secret (closed servers)",password=true,width=336)
        }
        ui.spacer(ctx,0,11)
    } else {
        badge :: ui.Color{0x24,0x20,0x38,255}
        ring :: ui.Color{0x35,0x2d,0x54,255}
        if ui.box(ctx,{width=ui.fixed(42),height=ui.fixed(42),radius=11,align_x=.Center,
           align_y=.Center,fill=badge,stroke=ring,stroke_width=1}) {
            ui.icon(ctx,ui.icon_user(u8(User_Icon.Mirai)),MARK_ARM,24)
        }
        ui.spacer(ctx,0,14)
        ui.label(ctx,"Sign in to Mirai",25,font=ui.FONT_SEMIBOLD,spacing=-0.03)
        ui.spacer(ctx,0,8)
        account_intro(ctx,"Opens Kai Web in your browser. If you're already "+
                          "signed in there, one click connects this device.")
        ui.spacer(ctx,0,20)
    }
    device:=account_device(ctx,t)
    ui.spacer(ctx,0,12)
    disabled:=a.task!=nil || a.pairing!=nil || device=="" ||
              create && (username=="" || a.handle_problem!="")
    if _,_,ok:=vcs.server_parse(server);!ok {
        if kai_action(ctx,"account_setup","Set up Kai server in Settings","field","") {
            projects_view_set(s,.Settings)
            s.projects.advanced=true
        }
    } else if launcher_primary(ctx,ui.id(ctx,"account_submit",0),
              create?"Create account":"Continue in browser",
              create?.None:ui.icon_user(u8(User_Icon.Arrow_Up_Right)),disabled) {
        if a.edit_device {account_device_save(t)}
        if create {
            name:=kai_typed(a.display[:],a.display_len)
            kai_ask(s,"account.register",
                    `{{"handle":%s,"display_name":%s,"device":%s,"operator":%s}}`,
                    kai_quote(username),kai_quote(name!=""?name:username),kai_quote(device),
                    kai_quote(kai_typed(f.operator[:],f.operator_length)))
            f.operator,f.operator_length={},0
        } else {kai_ask(s,"account.pair",`{{"device":%s}}`,kai_quote(device))}
    }
    if create {
        ui.spacer(ctx,0,8)
        account_web_button(s,t,true)
        return
    }
    ui.spacer(ctx,0,14)
    account_switch(s,t)
    ui.spacer(ctx,0,18)
    launcher_divider(ctx)
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(48),align_y=.Center,align_x=.Center}) {
        if server==vcs.OFFICIAL_SERVER {
            if launcher_button(ctx,ui.id(ctx,"account_lost",0),{label="Recover account",
               icon=ui.icon_user(u8(User_Icon.Lock)),icon_size=15,padding=2,size=12,height=30},
               color=LAUNCHER_BODY).clicked {
                if st:=api_state(s);st==nil || !st.stepping && st.in_call==0 {
                    account_web_open(s,account_web_url("","",""))
                }
            }
            ui.spacer(ctx)
        }
        account_web_button(s,t,true)
    }
}

@(private)
account_pairing_build :: proc(s:^Session,p:^Account_Pairing) {
    ctx:=s.gui.ctx
    if !sync.atomic_load(&p.shown) {kai_line(ctx,"Connecting...");return}
    link:=p.url_length>0
    chip :: ui.Color{0x28,0x20,0x3e,255}
    if ui.box(ctx,{width=ui.FIT,height=ui.fixed(26),padding={10,0,10,0},gap=8,align_y=.Center,
       fill=chip,radius=13}) {
        pulse_dot(ctx,ui.tone(ctx,"focus"),true,7)
        ui.label(ctx,link?"Waiting for browser":"Waiting for approval",12,LAUNCHER_LINK,
                 font=ui.FONT_MEDIUM)
    }
    ui.spacer(ctx,0,14)
    ui.label(ctx,link?"Continue in Kai Web":"Approve this device",25,font=ui.FONT_SEMIBOLD,
             spacing=-0.03)
    ui.spacer(ctx,0,10)
    account_intro(ctx,link?"Approve in the tab that opened to sign in automatically.":
                           "On a signed-in device, enter this code in Account → Link device.")
    ui.spacer(ctx,0,20)
    if ui.box(ctx,{id=ui.id(ctx,"account_code"),track=true,width=ui.GROW,height=ui.fixed(56),
       align_y=.Center,fill=LAUNCHER_WELL,radius=8,stroke=LAUNCHER_LINE,stroke_width=1,
       padding={13,0,8,0}}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column}) {
            ui.label(ctx,"Verification code",11,LAUNCHER_DIM)
            ui.label(ctx,account_pair_code(p),16,font=ui.FONT_MONO,spacing=1.4/16)
        }
        account_copy(s,ui.id(ctx,"account_code_copy"),account_pair_code(p),
                     &s.kai.team.account.pair_copied)
    }
    ui.spacer(ctx,0,6)
    left:=max(p.expires_at-time.to_unix_seconds(time.now()),0)
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,align_y=.Center}) {
        if link {ui.label(ctx,"Account → Link device",12,LAUNCHER_DIM)}
        ui.spacer(ctx)
        buf:[40]u8
        ui.label(ctx,fmt.bprintf(buf[:],"Expires in %d:%02d",left/60,left%60),12,LAUNCHER_DIM)
    }
    ui.spacer(ctx,0,18)
    if link {
        if launcher_button(ctx,ui.id(ctx,"account_browser"),{label="Reopen browser",
           icon=ui.icon_user(u8(User_Icon.Arrow_Up_Right)),variant="field",width=-1,
           height=40,size=14,center=true},ui.FONT_MEDIUM).clicked {
            account_web_open(s,string(p.url[:p.url_length]))
        }
        ui.spacer(ctx,0,10)
    }
    if launcher_button(ctx,ui.id(ctx,"account_pair_cancel",0),{label="Cancel"}).clicked ||
       ui.escape(ctx) {
        sync.atomic_store(&p.cancel,true)
    }
}

@(private)
account_profile :: proc(s:^Session,t:^Kai_Team) {
    ctx,a,v:=s.gui.ctx,&t.account,t.account.view
    m:=&v.me
    avatar :: ui.Color{0xd3,0xc7,0xff,255}
    initials :: ui.Color{0x40,0x26,0x7c,255}
    ui.spacer(ctx,0,8)
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(86),gap=14,align_y=.Center,
       padding={19,0,19,0},fill=LAUNCHER_CARD,radius=10}) {
        launcher_tile(ctx,m.display_name,48,fill=avatar,ink=initials)
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=2}) {
            if a.edit_name {
                if ui.box(ctx,{width=ui.GROW,height=ui.fixed(32),gap=4,align_y=.Center}) {
                    result:=ui.text_field(ctx,ui.id(ctx,"account_display"),a.display[:],
                        &a.display_len,{live=true,height=32,width=ui.grow(0,240),
                                       placeholder="Display name"})
                    name:=kai_typed(a.display[:],a.display_len)
                    disabled:=a.task!=nil || name==""
                    save:=launcher_icon_button(ctx,ui.id(ctx,"account_save",0),.Check,
                        "Save name",size=28,disabled=disabled).clicked
                    cancel:=launcher_icon_button(ctx,ui.id(ctx,"account_save",1),.Cross,
                        "Cancel",size=28).clicked
                    if !disabled && (save || result.committed && .Enter in ctx.input.keys_pressed) {
                        kai_ask(s,"account.profile",`{{"display_name":%s}}`,kai_quote(name))
                        a.edit_name=false
                    }
                    if cancel || result.cancelled {a.edit_name=false}
                }
            } else if ui.box(ctx,{width=ui.GROW,height=ui.fixed(28),align_y=.Center,gap=4}) {
                ui.text(ctx,m.display_name,{size=18,font=ui.FONT_SEMIBOLD,letter_spacing=-0.02,
                    color=ui.tone(ctx,"text"),ellipsis=true,align_y=.Center},ui.FIT,ui.fixed(26))
                if launcher_icon_button(ctx,ui.id(ctx,"account_edit"),.Edit,
                   "Edit display name",size=26).clicked {
                    a.display_len=copy(a.display[:],m.display_name)
                    a.edit_name=true
                    ui.edit_request(ctx,ui.id(ctx,"account_display"))
                }
            }
            ui.label(ctx,v.labels.handle,13,LAUNCHER_DIM,0,fade=true)
        }
        account_web_button(s,t)
    }
    ui.spacer(ctx,0,24)
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(34),align_y=.Center}) {
        ui.label(ctx,"Devices",15,ui.tone(ctx,"text"),0,font=ui.FONT_SEMIBOLD)
        if launcher_button(ctx,ui.id(ctx,"link_device"),{label="Link device",icon=.Plus,
           variant="field",height=34},ui.FONT_MEDIUM).clicked {a.link_device=true}
    }
    ui.spacer(ctx,0,10)
    if a.link_device {
        closed:=false
        if ui.modal(ctx,ui.id(ctx,"device_link"),{width=378,padding=20,gap=15,close=&closed,fill=LAUNCHER_CARD}) {
            ui.label(ctx,"Link device",17,ui.tone(ctx,"text"),font=ui.FONT_SEMIBOLD)
            ui.text(ctx,"On the new device, open Account and choose Sign in. Enter the code it shows. It joins your account with full access.",
                    ui.prose(ctx,13,ui.tone(ctx,"text_muted")))
            launcher_field(ctx,"link_code",a.code[:],&a.code_len,"Code",hint="XXXX-XXXX",width=160)
            _,ok:=authority.code_hash(kai_typed(a.code[:],a.code_len),2)
            if launcher_button(ctx,ui.id(ctx,"link_approve"),{label="Approve",variant="accent",disabled=!ok || a.task!=nil}).clicked {
                kai_ask(s,"account.approve",`{{"code":%s}}`,kai_quote(kai_typed(a.code[:],a.code_len)))
                closed=true
            }
        }
        if closed {a.link_device,a.code,a.code_len=false,{},0}
    }
    for d,i in m.devices {
        if i>0 {launcher_divider(ctx)}
        ui.id_push(ctx,ui.id(ctx,d.public_key))
        defer ui.id_pop(ctx)
        row,revoke:=ui.id(ctx,"device_row"),ui.id(ctx,"revoke")
        if ui.box(ctx,{id=row,track=true,width=ui.GROW,height=ui.fixed(58),gap=14,
           padding={7,0,7,0},align_y=.Center}) {
            ui.icon(ctx,ui.icon_user(u8(User_Icon.Laptop)),LAUNCHER_DIM,21)
            ui.label(ctx,d.device_name,14,width=0,font=ui.FONT_SEMIBOLD,fade=true)
            if ui.box(ctx,{width=ui.FIT,height=ui.FIT,align_y=.Center,gap=5}) {
                if !d.current && !d.revoked {ui.icon(ctx,.Check,LAUNCHER_ONLINE,14)}
                ui.label(ctx,d.revoked?"Revoked":d.current?"This device":"Approved",12,LAUNCHER_DIM)
            }
            if d.revoked {ui.spacer(ctx,62,0)}
            else {
                rect,shown:=ui.widget_rect(ctx,row)
                reveal:=ctx.focus==revoke || ctx.active==revoke ||
                        shown && ui.rect_contains(rect,ctx.pointer)
                if launcher_button(ctx,revoke,{label=reveal?"Revoke":"",size=12,width=62,
                   height=30,center=true,disabled=a.task!=nil},
                   color=ctx.hot==revoke?ui.tone(ctx,"danger"):LAUNCHER_DIM).clicked {
                    copy(a.revoking[:],d.public_key)
                }
            }
        }
        if d.revoked || string(a.revoking[:])!=d.public_key {continue}
        closed:=false
        if ui.modal(ctx,ui.id(ctx,"revoke_device"),{width=390,padding=22,gap=16,
           close=&closed,fill=LAUNCHER_CARD}) {
            ui.label(ctx,"Revoke device?",18,font=ui.FONT_SEMIBOLD)
            ui.text(ctx,d.device_name,ui.prose(ctx,14,LAUNCHER_BODY,ui.FONT_MEDIUM),ui.GROW)
            ui.text(ctx,d.current?"You sign out here. This device cannot join an account again.":
                                  "It signs out everywhere and cannot join an account again.",
                    ui.prose(ctx,13,LAUNCHER_BODY),ui.GROW)
            cancel,confirm:=launcher_modal_actions(ctx,ui.id(ctx,"revoke_confirm",1),
                ui.id(ctx,"revoke_confirm",0),"Revoke device",disabled=a.task!=nil)
            if confirm {kai_ask(s,"account.revoke",`{{"public_key":%s}}`,kai_quote(d.public_key))}
            closed|=cancel || confirm || ui.escape(ctx)
        }
        if closed {a.revoking={}}
    }
}

account_friends_build :: proc(s:^Session,v:^Account_Task,now:i64) {
    ctx,a:=s.gui.ctx,&s.kai.team.account
    if a.add_friend {
        if launcher_form(ctx,LAUNCHER_FIELD_SHORT) {
            launcher_field(ctx,"friend_username",a.friend[:],&a.friend_len,"Username",hint="@username")
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6}) {
                disabled:=a.task!=nil || a.friend_len==0
                send:=ui.button(ctx,ui.id(ctx,"friend_add"),{label="Send request",height=32,
                                variant="accent",disabled=disabled}).clicked
                block:=launcher_icon_button(ctx,ui.id(ctx,"friend_block"),ui.icon_user(u8(User_Icon.Block)),
                                            "Block user",danger=true,disabled=disabled).clicked
                cancel:=launcher_icon_button(ctx,ui.id(ctx,"friend_cancel"),.Cross,"Cancel").clicked
                if send || block {
                    kai_ask(s,send?"friends.request":"friends.block",`{{"handle":%s}}`,
                            kai_quote(kai_typed(a.friend[:],a.friend_len)))
                }
                if send || block || cancel {a.friend_len,a.add_friend=0,false}
            }
        }
    }
    account_invitations(s,v,now)
    if len(v.friends.friends)==v.labels.blocked && v.labels.notices.friends==0 &&
       a.match==nil && !a.add_friend {
        launcher_empty(ctx,ui.icon_user(u8(User_Icon.Users)),"No friends yet")
    }
    shown:=false
    for section in ([3]online.Friend_Status{.Incoming,.Accepted,.Blocked}) {
        if section==.Blocked {
            if v.labels.blocked==0 {break}
            if ui.button(ctx,ui.id(ctx,"show_blocked"),{label="Blocked",
               icon=a.show_blocked?.Chevron_Down:.Chevron_Right,icon_size=13,
               detail=launcher_count_text(v.labels.blocked),padding=1,height=32}).clicked {
                a.show_blocked=!a.show_blocked
            }
            if !a.show_blocked {break}
        }
        for f,index in v.friends.friends {
            if (f.status==.Outgoing?.Accepted:f.status)!=section {continue}
            ui.id_push(ctx,ui.id(ctx,f.user_id))
            defer ui.id_pop(ctx)
            if shown {launcher_divider(ctx)}
            shown=true
            if ui.box(ctx,{width=ui.GROW,height=ui.fixed(57),align_y=.Center,gap=12}) {
                launcher_tile(ctx,f.display_name,35,online=f.status==.Accepted && f.online)
                launcher_identity(ctx,f.display_name,v.labels.friends[index])
                if ui.box(ctx,{width=ui.FIT,height=ui.fixed(LAUNCHER_ICON_BUTTON),align_y=.Center,gap=5}) {
                    friend_actions(s,f)
                }
            }
        }
    }
}

@(private)
friend_actions :: proc(s:^Session,f:Api_Friend) {
    ctx,busy:=s.gui.ctx,s.kai.team.account.task!=nil
    switch f.status {
    case .Blocked:
        if launcher_icon_button(ctx,ui.id(ctx,"unblock"),.Revert,"Unblock",disabled=busy).clicked {
            kai_ask(s,"friends.block",`{{"user_id":"%s","unblock":true}}`,f.user_id)
        }
        return
    case .Accepted: match_invite_friend(s,f)
    case .Incoming:
        if launcher_button(ctx,ui.id(ctx,"accept"),{label="Accept",variant="field",disabled=busy}).clicked {
            kai_ask(s,"friends.respond",`{{"user_id":"%s","accept":true}}`,f.user_id)
        }
    case .Outgoing:
    }
    if f.status==.Incoming || f.status==.Outgoing {
        tip:=f.status==.Incoming?"Decline friend request":"Cancel friend request"
        if launcher_button(ctx,ui.id(ctx,"decline"),{label=f.status==.Incoming?"Decline":"Cancel",tip=tip,disabled=busy}).clicked {
            if f.status==.Incoming {kai_ask(s,"friends.respond",`{{"user_id":"%s","accept":false}}`,f.user_id)}
            else {kai_ask(s,"friends.remove",`{{"user_id":"%s"}}`,f.user_id)}
        }
    }
    popup:=ui.id(ctx,"friend_menu")
    launcher_overflow_button(ctx,ui.id(ctx,"friend_options"),popup,"More options",disabled=busy)
    if ui.popup(ctx,popup,{min_width=168,align_right=true}) {
        if f.status==.Accepted && ui.menu_item(ctx,ui.id(ctx,"remove"),"Remove friend",
           {icon=.Cross,disabled=busy}) {
            kai_ask(s,"friends.remove",`{{"user_id":"%s"}}`,f.user_id)
        }
        if ui.menu_item(ctx,ui.id(ctx,"block"),"Block",
           {icon=ui.icon_user(u8(User_Icon.Block)),danger=true,disabled=busy}) {
            kai_ask(s,"friends.block",`{{"user_id":"%s"}}`,f.user_id)
        }
    }
}

account_invitations :: proc(s:^Session,v:^Account_Task,now:i64) {
    ctx,a:=s.gui.ctx,&s.kai.team.account
    first:=true
    for x,index in v.invites.invites {
        if x.expires_at<=now {continue}
        ui.id_push(ctx,ui.id(ctx,x.invite_id))
        defer ui.id_pop(ctx)
        if first && a.match==nil && a.task==nil && s.kai.team.recovery.length==0 && x.invite_id!="" &&
           base.text_get(a.inspected[:])!=x.invite_id {
            // Resolve the pinned release only. Downloading and launching require a click.
            base.text_set(a.inspected[:],x.invite_id)
            match_invitation(s,v.params.server,x)
        }
        first=false
        if a.match!=nil && a.match.params.match_id==x.match_id {continue}
        if a.task!=nil && a.task.method=="match.inspect" {return}
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(42),align_y=.Center,gap=10}) {
            ui.icon(ctx,ui.icon_user(u8(User_Icon.Gamepad)),ui.tone(ctx,"text_muted"),22)
            ui.label(ctx,v.labels.matches[index],ui.metric(ctx,"font"),ui.tone(ctx,"text"),0,fade=true)
            if ui.button(ctx,ui.id(ctx,"match",0),{label="View match",variant="field",
               height=32,disabled=s.kai.team.account.task!=nil}).clicked {
                match_invitation(s,v.params.server,x)
            }
        }
    }
}
