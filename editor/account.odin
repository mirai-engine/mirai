package editor

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:cook/build"
import "mirai:editor/api"
import vcs "mirai:kai"
import "mirai:kai/remote"
import "mirai:platform"
import "mirai:ui"
import sdl "vendor:sdl3"

ACCOUNT_LOSS :: "If you lose every approved device and all recovery codes, you lose access to your account."

Account_View :: struct {
    task,view,reply,codes,match,catalog:^Account_Task,
    catalog_problem:string,
    visible,refresh,custom,edit_name:bool,
    mode:enum {Create,Pair,Recover},
    display:[vcs.NAME_MAX]u8,
    display_len:int,
    edit_device,add_friend,show_blocked,show_key,show_match_details:bool,
    handle,friend:[vcs.HANDLE_MAX+1]u8,
    handle_len,friend_len:int,
    recover:[32]u8,
    recover_len:int,
    code:[8]u8,
    code_len:int,
    approving:[32]u8,
    pair_code:[8]u8,
    pair_expires:i64,
    revoking:[64]u8,
    scroll:f32,
    checked:time.Tick,
}

Account_Labels :: struct {
    handle:string,
    notices:Account_Notices,
    friends,matches:[]string,
    blocked:int,
}

Account_Notices :: struct {
    friends,devices:int,
    expires:i64, // earliest pending invitation or approval, Unix seconds
}

account_notices :: proc(q:^Account_Task,now:i64) -> (n:Account_Notices) {
    for f in q.friends.friends {if f.status==.Incoming {n.friends+=1}}
    for x in q.invites.invites {
        if x.expires_at<=now {continue}
        n.friends+=1
        if n.expires==0 || x.expires_at<n.expires {n.expires=x.expires_at}
    }
    for d in q.me.pending {
        if d.expires_at<=now {continue}
        n.devices+=1
        if n.expires==0 || d.expires_at<n.expires {n.expires=d.expires_at}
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
        state:=[vcs.Friend_Status]string{.Incoming="Friend request",.Outgoing="Request sent",
            .Accepted=f.online?"Online":"",.Blocked="Blocked"}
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

account_codes_confirm :: proc(a:^Account_View) {
    remote.account_codes_saved(&a.codes.registration)
    // Labels still reference the arena until the confirmation frame is painted.
    account_task_free(a.reply)
    a.reply,a.codes=a.codes,nil
    a.refresh=true
}

account_poll :: proc(s:^Session,t:^Kai_Team) {
    a:=&t.account
    if a.reply!=nil {account_task_free(a.reply);a.reply=nil}
    shown:=t.status==.Open && s.projects!=nil && s.projects.shown
    if v:=a.view;shown && v!=nil && v.labels.notices.expires!=0 {
        if now:=time.to_unix_seconds(time.now());now>=v.labels.notices.expires {
            v.labels.notices=account_notices(v,now)
            editor_ui_wake(s)
        }
    }
    if shown && !a.visible {a.refresh=true}
    a.visible=shown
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
        case q.registration.confirmation_required:
            a.codes=q
            if s.projects!=nil {projects_view_set(s,.Account)}
        case q.method=="account.me" || q.method=="account.pair" && q.error==.None:
            account_task_free(a.view)
            a.view=q
            if q.method=="account.pair" {
                copy(a.pair_code[:],q.pair.short_code)
                a.pair_expires=q.pair.expires_at
            }
            if q.me.user_id!="" {
                a.pair_code,a.pair_expires={},0
                if len(q.me.pending)>0 && a.approving=={} {
                    copy(a.approving[:],q.me.pending[0].request_id)
                }
            }
            if q.me.user_id!="" && t.team.name=="" {
                for d in q.me.devices {
                    if d.current {
                        if remote.team_profile_set(&t.team,q.me.display_name,d.device_name)==.None {
                            t.reread=true
                        }
                        break
                    }
                }
            }
        case:
            if q.error!=.None {notify(s,q.why)}
            else if q.method=="friends.invite" {notify(s,"Invitation sent")}
            a.refresh=true
            account_task_free(q)
        }
    }
    if a.codes!=nil {return}
    server:=account_server(t)
    if a.view!=nil && a.view.params.server!=server {
        account_task_free(a.view)
        a.view=nil
        a.pair_code,a.pair_expires={},0
        a.approving,a.revoking={},{}
        a.show_key,a.show_blocked=false,false
        a.refresh=true
    }
    if !shown || s.projects.view==.Settings && s.projects.advanced {return}
    if a.pair_expires>time.to_unix_seconds(time.now()) && time.tick_since(a.checked)>5*time.Second {
        a.refresh=true
    }
    if a.view!=nil && (a.view.me.user_id!="" || a.view.error!=.Unauthorized) &&
       time.tick_since(a.checked)>15*time.Second {
        a.refresh=true
    }
    if a.refresh {
        if _,_,ok:=vcs.server_parse(server);!ok {return}
        a.refresh=false
        a.checked=time.tick_now()
        if why:=account_start(t,"account.me",{server=server},0);why!="" {notify(s,why)}
    }
}

account_codes_build :: proc(s:^Session,a:^Account_View) {
    ctx:=s.gui.ctx
    // Never reuse the frame showing the codes for an API capture or simulated input.
    editor_ui_wake(s)
    if st:=api_state(s);st!=nil && (st.stepping || st.in_call>0) {return}
    if ui.modal(ctx,ui.id(ctx,"account_codes"),{width=430,gap=8,scroll=&a.scroll}) {
        kai_head(ctx,"SAVE YOUR RECOVERY CODES",-1)
        kai_line(ctx,ACCOUNT_LOSS,"danger")
        kai_line(ctx,"Each code works once. Store these privately. You cannot see them again.")
        for code in a.codes.registration.recovery_codes {
            ui.label(ctx,code,ui.metric(ctx,"font"),ui.tone(ctx,"text"))
        }
        if kai_action(ctx,"account_codes_saved","I saved these recovery codes","accent","") {
            account_codes_confirm(a)
        }
    }
}

account_signed_in :: proc(t:^Kai_Team) -> bool {
    v:=t.account.view
    return v!=nil && v.params.server==account_server(t) && v.me.user_id!=""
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
        if ui.box(ctx,{width=ui.GROW,height=ui.GROW,align_x=.Center,align_y=.Center}) {
            if ui.scroll_area(ctx,ui.id(ctx,"account_form"),&s.projects.scroll,
               {width=ui.fixed(LAUNCHER_FIELD_SHORT),height=ui.FIT,max_height=max(180,min(ctx.size.y,
                f32(PROJECTS_WINDOW.y))-110),direction=.Column,gap=10}) {
                account_form(s,t)
            }
        }
        return
    }
    if ui.scroll_area(ctx,ui.id(ctx,"account_page"),&s.projects.scroll,
       {width=ui.GROW,height=ui.GROW,direction=.Column,gap=10}) {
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
account_form :: proc(s:^Session,t:^Kai_Team) {
    ctx,a,f:=s.gui.ctx,&t.account,&t.fields
    if a.codes!=nil {return}
    if a.task!=nil && a.task.method=="account.me" && a.view==nil {kai_line(ctx,"Connecting..."); return}
    if v:=a.view;v!=nil && v.error!=.None && v.error!=.Unauthorized {kai_line(ctx,v.why,"danger")}
    if left:=a.pair_expires-time.to_unix_seconds(time.now());left>0 {
        kai_line(ctx,fmt.tprintf("Enter %s on an approved device · expires in %ds",string(a.pair_code[:]),left),"text")
    }
    title,action:="Create account","Create account"
    if a.mode==.Pair {title,action="Sign in","Pair this device"}
    if a.mode==.Recover {title,action="Recover account","Recover account"}
    ui.label(ctx,title,25,ui.tone(ctx,"text"),font=ui.FONT_SEMIBOLD)
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(26),align_y=.Center}) {
        create:=a.mode==.Create
        if a.mode!=.Recover {ui.label(ctx,create?"Already have an account?":"New to Mirai?",ui.metric(ctx,"font"),ui.tone(ctx,"text_muted"))}
        link:=a.mode==.Recover?"Back to sign in":create?"Sign in":"Create account"
        if ui.button(ctx,ui.id(ctx,"account_mode"),{label=link,variant="ghost",height=26}).clicked {
            a.mode=a.mode==.Pair?.Create:.Pair
            a.recover,a.recover_len={},0
            return
        }
    }
    launcher_field(ctx,"account_username",a.handle[:],&a.handle_len,"Username")
    username:=kai_typed(a.handle[:],a.handle_len)
    if strings.has_prefix(username,"@") {username=username[1:]}
    if a.mode==.Create {launcher_field(ctx,"account_name",a.display[:],&a.display_len,"Display name (optional)",hint=username)}
    else if a.mode==.Recover {launcher_field(ctx,"account_recover",a.recover[:],&a.recover_len,"Recovery code",password=true)}
    if f.device_length==0 {a.edit_device=true}
    if a.edit_device {launcher_field(ctx,"account_device",f.device[:],&f.device_length,"Device name")}
    else if ui.button(ctx,ui.id(ctx,"device_edit"),{label="Customize device name",icon=.Edit,variant="ghost",height=26,padding=1,size=ui.metric(ctx,"font_small")}).clicked {a.edit_device=true}
    device:=kai_typed(f.device[:],f.device_length)
    if _,_,ok:=vcs.server_parse(account_server(t));!ok {
        if kai_action(ctx,"account_setup","Set up Kai server in Settings","field","") {
            projects_view_set(s,.Settings)
            s.projects.advanced=true
        }
    } else if ui.button(ctx,ui.id(ctx,"account_submit",0),{label=action,variant="accent",width=-1,height=40,center=true,disabled=a.task!=nil || username=="" || device=="" || a.mode==.Recover && a.recover_len!=32}).clicked {
        handle,valid:=vcs.account_handle(kai_typed(a.handle[:],a.handle_len),true)
        if !valid {notify(s,"Choose an available username of 3-24 letters, digits, _ or -. Start with a letter."); return}
        common:=fmt.tprintf(`"handle":%s,"device":%s`,kai_quote(handle),kai_quote(device))
        switch a.mode {
        case .Create:
            name:=kai_typed(a.display[:],a.display_len)
            kai_ask(s,"account.register",`{{%s,"display_name":%s}}`,common,kai_quote(name!=""?name:username))
        case .Pair: kai_ask(s,"account.pair",`{{%s}}`,common)
        case .Recover:
            kai_ask(s,"account.recover",`{{%s,"recovery_code":%s}}`,common,kai_quote(string(a.recover[:a.recover_len])))
            a.recover,a.recover_len={},0
        }
    }
    if a.mode==.Pair && kai_action(ctx,"account_recovery","Use a recovery code","ghost","") {a.mode=.Recover}
}

@(private)
account_profile :: proc(s:^Session,t:^Kai_Team) {
    ctx,a,v:=s.gui.ctx,&t.account,t.account.view
    m:=&v.me
    if launcher_tile_row(ctx,m.display_name,v.labels.handle,38,{height=ui.fixed(44)}) {
        if launcher_icon_button(ctx,ui.id(ctx,"account_edit"),.Edit,"Edit display name",size=30).clicked {
            a.display_len=copy(a.display[:],m.display_name)
            a.edit_name=true
        }
    }
    now:=time.to_unix_seconds(time.now())
    for d in m.pending {
        if d.expires_at<=now {continue}
        ui.id_push(ctx,ui.id(ctx,d.request_id))
        defer ui.id_pop(ctx)
        if launcher_form(ctx,LAUNCHER_FIELD_SHORT,6) {
            kai_line(ctx,fmt.tprintf("Pair %s · expires in %ds",d.device_name,d.expires_at-now),"text")
            if string(a.approving[:])!=d.request_id {
                if kai_action(ctx,"review_pair","Review device","field","") {
                    copy(a.approving[:],d.request_id)
                    a.code,a.code_len={},0
                    a.show_key=false
                }
                continue
            }
            if ui.button(ctx,ui.id(ctx,"pair_key"),{label="Device key",variant="ghost",
               icon=a.show_key?.Chevron_Down:.Chevron_Right,height=28}).clicked {a.show_key=!a.show_key}
            if a.show_key {kai_line(ctx,d.public_key)}
            launcher_field(ctx,"pair_code",a.code[:],&a.code_len,"Pairing code",width=140)
            if i:=kai_buttons(s,"pair_decide",{"Approve","Deny"},disabled=a.task!=nil);i>=0 {
                if i==0 && a.code_len!=8 {notify(s,"Enter the eight-digit code");continue}
                kai_ask(s,"account.approve",
                    `{{"request_id":%s,"public_key":%s,"short_code":%s,"deny":%t}}`,
                    kai_quote(d.request_id),kai_quote(d.public_key),
                    kai_quote(string(a.code[:a.code_len])),i==1)
                a.approving,a.code,a.code_len={},{},0
                a.show_key=false
            }
        }
    }
    if st:=api_state(s);st==nil || !st.stepping && st.in_call==0 {
        if ui.button(ctx,ui.id(ctx,"billing_code",0),{label="Copy Kai Pro code",icon=.Copy,
           height=28,variant="ghost"}).clicked {
            _,key,ok:=vcs.server_parse(v.params.server)
            buf:[vcs.BILLING_CODE_SIZE]u8
            if ok && platform.clipboard_set(s.app.platform,
               vcs.billing_code(&t.team.identity,key,time.now(),&buf)) {
                notify(s,"Paste only on your Kai site. This billing code expires in 2 minutes.")
            } else {notify(s,"Could not copy a Kai Pro code")}
        }
    }
    if a.edit_name {
        if launcher_form(ctx,LAUNCHER_FIELD_SHORT) {
            launcher_field(ctx,"account_display",a.display[:],&a.display_len,"Display name")
            if i:=kai_buttons(s,"account_save",{"Save name","Cancel"});i>=0 {
                if i==0 {
                    kai_ask(s,"account.profile",`{{"display_name":%s}}`,
                            kai_quote(kai_typed(a.display[:],a.display_len)))
                }
                a.edit_name=false
            }
        }
    }
    active:=0
    for d in m.devices {if d.revoked_at==0 {active+=1}}
    launcher_section_head(ctx,"Devices")
    for d in m.devices {
        ui.id_push(ctx,ui.id(ctx,d.public_key))
        defer ui.id_pop(ctx)
        what:=d.current?"This device":d.revoked_at!=0?"Revoked":"Approved"
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(44),gap=8,align_y=.Center}) {
            launcher_identity(ctx,d.device_name,what,title_size=ui.metric(ctx,"font"))
            if d.revoked_at==0 {
                popup:=ui.id(ctx,"device_menu")
                launcher_overflow_button(ctx,ui.id(ctx,"device_options"),popup,"Device options",disabled=a.task!=nil)
                if ui.popup(ctx,popup,{min_width=156,align_right=true}) {
                    if ui.menu_item(ctx,ui.id(ctx,"revoke"),"Revoke device",
                       {icon=ui.icon_user(u8(User_Icon.Trash)),danger=true,disabled=a.task!=nil}) {
                        copy(a.revoking[:],d.public_key)
                    }
                }
            }
        }
        if d.revoked_at!=0 || string(a.revoking[:])!=d.public_key {continue}
        if launcher_form(ctx,LAUNCHER_FIELD_SHORT,6) {
            if active==1 {kai_line(ctx,"Last active device. "+ACCOUNT_LOSS,"danger")}
            if i:=kai_buttons(s,"revoke_confirm",{"Confirm revoke","Cancel"});i>=0 {
                if i==0 {
                    kai_ask(s,"account.revoke",`{{"public_key":%s,"force":%t}}`,
                            kai_quote(d.public_key),active==1)
                }
                a.revoking={}
            }
        }
    }
}

account_match_url :: proc(server,token:string) -> string {
    address,_,valid:=vcs.server_parse(server)
    bytes:[32]u8
    if !valid || !vcs.hex_parse(token,bytes[:]) {return ""}
    port:=strings.last_index_byte(address,':')
    if port<=0 {return ""}
    host:=address[:port]
    for c in host {
        if !(c>='a' && c<='z' || c>='A' && c<='Z' || c>='0' && c<='9' ||
             c=='.' || c=='-' || c=='[' || c==']' || c==':') {return ""}
    }
    return fmt.tprintf("https://%s/play/%s",host,token)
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
    for section in ([3]vcs.Friend_Status{.Incoming,.Accepted,.Blocked}) {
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
            if launcher_tile_row(ctx,f.display_name,v.labels.friends[index],38,
                                 {height=ui.fixed(LAUNCHER_ROW_HEIGHT),gap=10}) {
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
        if launcher_icon_button(ctx,ui.id(ctx,"accept"),.Check,"Accept friend request",
                                variant="accent",disabled=busy).clicked {
            kai_ask(s,"friends.respond",`{{"user_id":"%s","accept":true}}`,f.user_id)
        }
    case .Outgoing:
    }
    if f.status==.Incoming || f.status==.Outgoing {
        tip:=f.status==.Incoming?"Decline friend request":"Cancel friend request"
        if launcher_icon_button(ctx,ui.id(ctx,"decline"),.Cross,tip,danger=true,disabled=busy).clicked {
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
    ctx:=s.gui.ctx
    for x,index in v.invites.invites {
        if x.expires_at<=now {continue}
        ui.id_push(ctx,ui.id(ctx,x.invite_id))
        defer ui.id_pop(ctx)
        launcher_section_head(ctx,v.labels.matches[index])
        if launcher_form(ctx,LAUNCHER_FIELD_PATH) {
            switch kai_buttons(s,"match",{"View match","Copy code","Web page"}) {
            case 0: match_invitation(s,v.params.server,x,true)
            case 1: match_invitation(s,v.params.server,x,false)
            case 2:
                url:=account_match_url(v.params.server,x.invite_token)
                if url=="" || !sdl.OpenURL(strings.clone_to_cstring(url,context.temp_allocator)) {
                    notify(s,"Could not open the match page. Copy the code and join in game.")
                }
            }
        }
    }
}
