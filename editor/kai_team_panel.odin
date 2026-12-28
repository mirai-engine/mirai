package editor

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/client"
import "mirai:platform"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:ui"

// The Team view of the Kai tab (which shows only this project's team), the
// launcher's Team view (which manages all teams and joins), the strip of the
// job with the team's server and the chips that say how a server or a copy
// stands. They draw what kai_team_read left in the arena of Kai_Team; a button asks
// for its kai.* method, which runs between frames as any call does.

KAI_COPIED_SHOW :: 2500*time.Millisecond

// Asks for a kai.* method with params, between frames.
@(private)
kai_ask :: proc(s:^Session,method:string,format:string,args:..any) {
    command_call(s,method,fmt.tprintf(format,..args))
}

@(private)
kai_quote :: proc(text:string) -> string {return serial.text_quote(text)}

@(private)
kai_typed :: proc(buffer:[]u8,length:int) -> string {return strings.trim_space(string(buffer[:length]))}

// A line of text of the tab: wrapped, in a tone.
@(private)
kai_line :: proc(ctx:^ui.Context,text:string,tone:string="text_muted") {
    if text=="" {return}
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,padding={KAI_ROW_PAD,2,KAI_ROW_PAD,2}}) {
        ui.text(ctx,text,ui.prose(ctx,ui.metric(ctx,"font_small"),ui.tone(ctx,tone)))
    }
}

// Each line shares its spare width between buttons that fit their labels.
@(private)
kai_buttons :: proc(s:^Session,name:string,labels:[]string,accent:=-1,disabled:=false,active:=-1) -> (clicked:int) {
    ctx:=s.gui.ctx
    clicked=-1
    layout:=ui.Layout{width=ui.GROW,height=ui.fixed(ui.metric(ctx,"control")),
        padding={10,0,10,0},align_x=.Center,align_y=.Center}
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,direction=.Wrap}) {
        for label,i in labels {
            variant:=i==accent?"accent":active>=0?"toggle":"field"
            if ui.button(ctx,ui.id(ctx,name,i),{label=label,variant=variant,active=i==active,
                disabled=disabled,layout=&layout,holds=true}).clicked {clicked=i}
        }
    }
    return
}

// An action of the tab that grows with its row; disabled, why shows on hover.
@(private)
kai_action :: proc(ctx:^ui.Context,name,label,variant,why:string,tip:="") -> bool {
    return ui.button(ctx,ui.id(ctx,name,0),{label=label,variant=variant,width=-1,center=true,height=ui.metric(ctx,"control"),disabled=why!="",tip=why!=""?why:tip}).clicked
}

// A status: a dot in tone and its text, as a pill on the card fill or bare;
// grow cuts the text where the row ends. tip shows on hover.
kai_chip :: proc(ctx:^ui.Context,id:ui.Id,text,tone:string,tip:="",grow:=false,bare:=false) {
    if tip!="" && ai_pointer_on(ctx,id) {ui.tooltip(ctx,tip)}
    box:=ui.Box{id=id,width=grow?ui.GROW:ui.FIT,height=ui.fixed(22),gap=6,align_y=.Center,padding={bare?0:8,0,bare?0:9,0}}
    if !bare {box.fill,box.radius=ui.tone(ctx,"card"),11}
    if ui.box(ctx,box) {
        if ui.box(ctx,{width=ui.fixed(6),height=ui.fixed(6),fill=ui.tone(ctx,tone),radius=3}) {}
        size:=ui.metric(ctx,"font_small")
        if grow {
            ui.text(ctx,text,{size=size,color=ui.tone(ctx,"text_muted"),align_y=.Center,ellipsis=true},ui.GROW,ui.fixed(size+6))
        } else {
            ui.label(ctx,text,size,ui.tone(ctx,"text_muted"))
        }
    }
}

// The server of team i of the view as a status: connected, offline with why on
// hover, or not asked yet.
@(private)
kai_server_chip :: proc(ctx:^ui.Context,v:^Kai_Team_View,i:int,id:ui.Id,launcher:=false) {
    tone:="text_faint"
    status:="Connecting"
    switch v.servers[i].state {
    case .Unknown:
    case .Connected: tone,status="success","Online"
    case .Offline: tone,status="danger","Offline"
    }
    line:=&v.lines[i]
    tip:=line.offline
    if launcher && tip=="" {tip=line.server}
    kai_chip(ctx,id,launcher?status:line.server,tone,tip=tip,grow=!launcher,bare=true)
}

// The branch of a personal repository has the same sync states as a team's.
kai_sync_text :: proc(sync:ka.Workspace_Sync,branch:string,main_here:bool) -> (text,tone,tip:string) {
    switch sync {
    case .Unlinked:
    case .Unpushed: return "Unpushed","text_faint",fmt.tprintf("No one has pushed %s yet",branch)
    case .Synced: return "Synced","success",fmt.tprintf("Up to date with %s",branch)
    case .Ahead: return "Ahead","accent",fmt.tprintf("Push changes to %s",branch)
    case .Behind,.Diverged:
        action:=sync==.Behind?"Pull changes from":"Pull and merge"
        return sync==.Behind?"Behind":"Diverged","accent",
            fmt.tprintf("%s %s%s",action,branch,main_here?" · available offline":"")
    }
    return
}

// Leaving a tab closes its detail and any pending discard.
kai_tab_set :: proc(s:^Session,tab:Kai_Tab) {
    st:=s.kai.state
    if st==nil || st.tab==tab {return}
    st.tab=tab
    kai_detail_close(st)
    st.discard_all=false
    if tab==.Access {kai_team_open(s)}
}

// The switch of the views of the tab.
@(private)
kai_tabs_build :: proc(s:^Session) {
    ctx:=s.gui.ctx
    st:=s.kai.state
    labels:=[Kai_Tab]string{.Changes="Changes",.History="History",.Access="Access"}
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=4}) {
        for tab in Kai_Tab {
            if ui.button(ctx,ui.id(ctx,"kai_tab",int(tab)),{label=labels[tab],variant=st.tab==tab?"field":"ghost",width=-1,center=true,height=ui.metric(ctx,"control")-6,size=ui.metric(ctx,"font_small")}).clicked {
                kai_tab_set(s,tab)
            }
        }
    }
}

// The shared branches in BRANCHES, then the newest commit of each other
// machine of the team: a click starts a commit on one. On hover an admin
// protects a shared branch and a writer removes it, which the server refuses
// while main lacks commits of it.
@(private)
kai_shared_build :: proc(s:^Session) {
    ctx:=s.gui.ctx
    t:=s.kai.team
    if t==nil || t.view.link.repo=={} {return}
    role:=kai_role(t)
    for &b,i in t.view.shared {
        ui.id_push(ctx,ui.id(ctx,"shared",i))
        row:=ui.id(ctx,"row")
        it:=ui.interact(ctx,row,{.Focusable})
        on:=ai_pointer_on(ctx,row)
        picked:=false // a button of the row, not the row
        if ui.box(ctx,{id=row,width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),gap=6,align_y=.Center,padding={KAI_ROW_PAD,0,KAI_ROW_PAD,0},fill=on?ui.tone(ctx,"chip"):{},radius=ui.metric(ctx,"radius_control")}) {
            ui.icon(ctx,ui.icon_user(u8(User_Icon.Users)),ui.tone(ctx,"text_faint"),12)
            shown:[vcs.BRANCH_NAME_MAX+len(ka.REMOTE_SUFFIX)]u8
            label:=kai_shared_name(s,&b,shown[:])
            if b.by!={} {
                if cut:=strings.index_byte(label,'/');cut>0 {label=label[:cut]}
                if kai_hex_id(label) {label="Device backup"}
            }
            kai_row_names(ctx,label,!b.here?"on the server":b.by!={}?"commit":"shared",ui.tone(ctx,"text"))
            if b.by=={} && b.name!=vcs.BRANCH_DEFAULT && role>=.Writer {
                switch kai_branch_buttons(ctx,on,b.protected,role>=.Admin,!b.protected,"Remove it from the team, once main holds all of it") {
                case .None:
                case .Protect: kai_ask(s,"kai.branch",`{{"%s":%s,"remote":true}}`,b.protected?"unprotect":"protect",kai_quote(b.name));picked=true
                case .End: kai_ask(s,"kai.branch",`{{"remove":%s,"remote":true}}`,kai_quote(b.name));picked=true
                }
            }
        }
        if it.clicked && !picked {
            shown:[vcs.BRANCH_NAME_MAX+len(ka.REMOTE_SUFFIX)]u8
            ui.popup_close(ctx)
            kai_ask(s,"kai.switch",`{{"to":%s}}`,kai_quote(kai_shared_name(s,&b,shown[:])))
        }
        ui.id_pop(ctx)
    }
}

// The Team view. In the launcher (launcher=true): team cards with New
// team and Join, drilling into a team. Inside a project's Kai tab:
// this machine and only this project's team.
kai_team_build :: proc(s:^Session,launcher:=false) {
    ctx:=s.gui.ctx
    t:=s.kai.team
    if t==nil || t.status==.Closed {
        if launcher {kai_line(ctx,"Teams are unavailable on this device.","danger")}
        else if t!=nil && t.why_length>0 {kai_line(ctx,string(t.why[:t.why_length]),"danger")}
        else {kai_line(ctx,"Start Mirai with a writable store using --store <folder>.","danger")}
        return
    }
    v:=&t.view
    if launcher {
        kai_team_launcher_build(s)
        return
    }
    kai_job_build(s,false)
    if v.team>=0 && v.team<len(v.teams) {
        kai_team_entry_build(s,v.team,false)
    } else if v.link.repo!={} {
        kai_personal_build(s)
    } else {
        st:=s.kai.state
        kai_push_first_build(s,kai_typed(st.description[:],st.description_length))
        if t.machine.name=="" {
            kai_head(ctx,"THIS MACHINE",-1)
            kai_profile_fields(s)
        }
    }
}

@(private)
kai_owner_line :: proc(ctx:^ui.Context,team:bool,owner:string) {
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(34),gap=6,align_y=.Center}) {
        ui.label(ctx,team?"Team":"Owner",ui.metric(ctx,"font"),ui.tone(ctx,"text_muted"))
        ui.spacer(ctx)
        ui.icon(ctx,ui.icon_user(u8(team?User_Icon.Teams:User_Icon.Account)),ui.tone(ctx,"text_muted"),15)
        ui.label(ctx,owner,ui.metric(ctx,"font"),ui.tone(ctx,"text"),font=ui.FONT_SEMIBOLD)
    }
}

@(private)
kai_personal_build :: proc(s:^Session) {
    ctx,t:=s.gui.ctx,s.kai.team
    v,f:=&t.view,&t.fields
    kai_owner_line(ctx,false,v.owner)
    admin:=v.role==.Admin
    disabled:=!admin || v.server.state==.Offline || kai_request_busy(s)
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=8,align_y=.Center}) {
        ui.label(ctx,"Visibility",ui.metric(ctx,"font"),ui.tone(ctx,"text_muted"))
        index:=v.visibility==.Private?0:1
        if pick:=kai_buttons(s,"kai_access",{"Private","Public"},active=index,disabled=disabled);
            pick>=0 && pick!=index {
            kai_ask(s,"kai.repo",`{{"repository":%s,"access":"%s"}}`,kai_quote(ka.hex(v.link.repo[:])),
                pick==0?"private":"public")
        }
    }
    ui.spacer(ctx,0,5)
    kai_head(ctx,"COLLABORATORS",len(v.collaborators))
    for &m,i in v.collaborators {kai_member_row(s,nil,nil,&m,i,!disabled && !m.you)}
    if !admin {return}
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=5,align_y=.Center}) {
        ui.text_field(ctx,ui.id(ctx,"kai_handle"),f.handle[:],&f.handle_length,
            {placeholder="+ Add @handle",live=true})
        name:=kai_typed(f.handle[:],f.handle_length)
        if ui.button(ctx,ui.id(ctx,"kai_add"),{label="Add",variant="field",
            disabled=disabled || !authority.handle_formed(strings.trim_prefix(name,"@"))}).clicked {
            kai_ask(s,"kai.repo",`{{"repository":%s,"member":%s,"role":"writer"}}`,
                kai_quote(ka.hex(v.link.repo[:])),kai_quote(fmt.tprintf("@%s",strings.trim_prefix(name,"@"))))
            f.handle_length=0
        }
    }
    if ui.button(ctx,ui.id(ctx,"kai_repo_invite"),{icon=.Link,variant="ghost",disabled=disabled,
        label=t.machine.server==vcs.OFFICIAL_SERVER?"Create invite link":"Create invite code"}).clicked {
        params,_:=kai_invite_params({},.Writer,"",0)
        params.repo,params.copy=v.link.repo,true
        if why:=kai_request_start(s,params,0);why!="" {notify(s,why)}
    }
    kai_secret_build(s,nil,false)
}

// The fields of the profile and Save.
@(private)
kai_profile_fields :: proc(s:^Session) {
    t,ctx:=s.kai.team,s.gui.ctx
    f:=&t.fields
    if launcher_form(ctx,LAUNCHER_FIELD_SHORT,4) {
        launcher_field(ctx,"kai_name",f.name[:],&f.name_length,"Your name")
        launcher_field(ctx,"kai_device",f.device[:],&f.device_length,"Device name",hint="Studio PC")
        name,device:=kai_typed(f.name[:],f.name_length),kai_typed(f.device[:],f.device_length)
        if kai_buttons(s,"kai_profile",{"Save"},accent=0,disabled=name=="" || device=="")==0 {
            kai_ask(s,"kai.team",`{{"name":%s,"device":%s}}`,kai_quote(name),kai_quote(device))
        }
    }
}

// The job with the team's server: what it is, and while it runs how far it is
// with Cancel, or how it ended with Dismiss. Nothing with no job, nor for a
// push the Changes view offers the way on from: one refused as stale, or with
// no account. strip: the Changes view's, in a well.
kai_job_build :: proc(s:^Session,strip:bool) {
    t:=s.kai.team
    if t==nil {return}
    j:=&t.job
    state:=sync.atomic_load(&j.state)
    if state==.Idle || strip && state==.Failed && j.kind==.Push &&
       (j.reason==.Stale || j.reason==.Signed_Out && t.view.link.repo=={}) {return}
    ctx:=s.gui.ctx
    busy:=kai_job_busy(j)
    list:=ui.Box{width=ui.GROW,height=ui.FIT,direction=.Column,gap=6,padding={KAI_ROW_PAD,2,KAI_ROW_PAD,2}}
    if strip {list.padding,list.fill,list.stroke,list.stroke_width,list.radius=ui.padding_all(10),ui.tone(ctx,"well"),ui.tone(ctx,"border"),1,ui.metric(ctx,"radius_control")}
    if ui.box(ctx,list) {kai_job_lines(s,j,state,busy)}
}

// What the strip of a job holds: its title and button, its progress or how it
// ended, and while it runs the server its bytes move with.
@(private)
kai_job_lines :: proc(s:^Session,j:^Kai_Job,state:Kai_Job_State,busy:bool) {
    ctx:=s.gui.ctx
    size:=ui.metric(ctx,"font_small")
    notice:=projects_transfer_notice(s,j)
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(22),gap=7,align_y=.Center}) {
        switch {
        case busy: pulse_dot(ctx,MARK_ARM,true)
        case state==.Done: ui.icon(ctx,.Check,ui.tone(ctx,"success"),12)
        case state==.Failed: ui.icon(ctx,.Cross,ui.tone(ctx,"danger"),11)
        case: ui.icon(ctx,.Stop,ui.tone(ctx,"text_faint"),11)
        }
        title:[96]u8
        caption:=state==.Done && notice!=""?notice:kai_job_title(j,state,title[:])
        ui.text(ctx,caption,{size=size,color=ui.tone(ctx,"text"),font=ui.FONT_SEMIBOLD,
                align_y=.Center,ellipsis=true},ui.GROW,ui.fixed(size+6))
        if busy {
            if ui.button(ctx,ui.id(ctx,"kai_job_cancel"),{label="Cancel",variant="field",height=22,size=size,tip="Stops it: what moved stays, and the next one goes on from there"}).clicked {kai_ask(s,"kai.cancel","{{}}")}
        } else if launcher_icon_button(ctx,ui.id(ctx,"kai_job_cancel"),.Cross,"Dismiss",size=22).clicked {
            kai_ask(s,"kai.cancel","{{}}")
        }
    }
    switch state {
    case .Idle:
    case .Running,.Ended: kai_progress_build(ctx,j,ui.GROW)
    case .Done:
        if notice=="" {
            ui.text(ctx,kai_job_notice(j),ui.prose(ctx,size,ui.tone(ctx,"text_muted")),ui.GROW)
        }
    case .Failed:
        if notice=="" {notice=kai_job_notice(j)}
        ui.text(ctx,notice,ui.prose(ctx,size,ui.tone(ctx,"danger")),ui.GROW)
        if j.reason==.Signed_Out && ui.button(ctx,ui.id(ctx,"kai_job_sign_in"),{label="Sign in",variant="accent",height=ui.metric(ctx,"control")}).clicked {
            kai_ask(s,"kai.cancel","{{}}")
            kai_sign_in(s)
        }
    case .Cancelled: ui.text(ctx,"What moved stays, and the next one goes on from there.",ui.prose(ctx,size,ui.tone(ctx,"text_muted")),ui.GROW)
    }
    if busy && j.host_length>0 && (s.projects==nil || !s.projects.shown) {
        source:[KAI_HOST+8]u8
        ui.text(ctx,fmt.bprintf(source[:],"Server %s",string(j.host[:j.host_length])),{size=ui.metric(ctx,"font_caption"),color=ui.tone(ctx,"text_faint"),ellipsis=true},ui.GROW,ui.fixed(ui.metric(ctx,"font_caption")+4))
    }
}

// What the strip of a job heads with, into buffer.
@(private)
kai_job_title :: proc(j:^Kai_Job,state:Kai_Job_State,buffer:[]u8) -> string {
    WHAT :: [Kai_Job_Kind]string{.None="",.Push="Push",.Pull="Pull",.Switch="Switch",.Merge="Merge",.Revert="Revert",.Restore="Restore",.Clone="Pull",.Push_Folder="Push",.Pull_Folder="Pull",.Branch_Open="Opening the branch",.Branch_Close="Closing the branch",.Branch_Remove="Removing the branch"}
    doing,what:=KAI_JOB_DOING,WHAT
    name:=string(j.name[:j.name_length])
    switch state {
    case .Running,.Ended:
        if j.kind==.Clone {return fmt.bprintf(buffer,"Pulling %s",name)}
        return doing[j.kind]
    case .Done:
        if j.kind==.Clone {return fmt.bprintf(buffer,"Pulled %s",name)}
        return fmt.bprintf(buffer,"%s done",what[j.kind])
    case .Failed: return fmt.bprintf(buffer,"%s failed",what[j.kind])
    case .Cancelled: return fmt.bprintf(buffer,"%s cancelled",what[j.kind])
    case .Idle:
    }
    return ""
}

// How far a job that runs is: a bar, and what moved of how much, how fast and
// what is left. The total in bytes is the team's when known, else what the
// chunks moved so far promise.
kai_progress_build :: proc(ctx:^ui.Context,j:^Kai_Job,width:ui.Size) {
    r:=kai_job_rate(j)
    ratio:=f32(0)
    total:=j.size
    if r.total>0 && r.chunks>0 {
        ratio=f32(f64(r.chunks)/f64(r.total))
        if total<=0 {total=i64(f64(r.bytes)*f64(r.total)/f64(r.chunks))}
    } else if total>0 {
        ratio=f32(f64(r.bytes)/f64(total))
    }
    ratio=clamp(ratio,0,1)
    size:=ui.metric(ctx,"font_small")
    if ui.box(ctx,{width=width,height=ui.FIT,direction=.Column,gap=5}) {
        ui.progress(ctx,{width=ui.GROW,height=ui.fixed(4),value=ratio,radius=2,
            fill=ui.tone(ctx,"accent"),track=ui.tone(ctx,"divider")})
        text:="Asking the server"
        if r.bytes>0 {
            text=base.bytes_text(r.bytes)
            if total>r.bytes {text=fmt.tprintf("%s of %s%s",text,j.size>0?"":"~",base.bytes_text(total))}
            if r.bytes_per_second>0 {text=fmt.tprintf("%s · %s/s",text,base.bytes_text(i64(r.bytes_per_second)))}
            if left:=int(r.eta_seconds+0.5);left>0 {
                switch {
                case left<60: text=fmt.tprintf("%s · %d s left",text,left)
                case left<3600: text=fmt.tprintf("%s · %d min left",text,(left+30)/60)
                case: text=fmt.tprintf("%s · %.1f h left",text,f64(left)/3600)
                }
            }
        }
        ui.text(ctx,text,{size=size,color=ui.tone(ctx,"text_muted"),align_y=.Center,ellipsis=true},ui.GROW,ui.fixed(size+6))
    }
}

// A new machine supplies its names as part of the first join.
@(private)
kai_onboard :: proc(s:^Session) -> bool {
    t:=s.kai.team
    if t.machine.name!="" {return true}
    f:=&t.fields
    name:=kai_typed(f.name[:],f.name_length)
    device:=kai_typed(f.device[:],f.device_length)
    if !vcs.name_valid(name) || !vcs.name_valid(device) {
        notify(s,"Enter your name and device name")
        return false
    }
    return command_call(s,"kai.team",fmt.tprintf(`{{"name":%s,"device":%s}}`,
                                               kai_quote(name),kai_quote(device)))
}

// The header keeps these actions in reach while scrolling a populated list.
@(private)
kai_team_launcher_actions :: proc(s:^Session) {
    if s.kai==nil || s.kai.team==nil || s.kai.team.status==.Closed {return}
    cards,ok:=&s.kai.team.screen.(Kai_Team_Cards)
    if !ok {return}
    ctx:=s.gui.ctx
    if launcher_button(ctx,ui.id(ctx,"kai_join_open"),{label="Join by code",variant=cards.open==.Join_Team?"toggle":"field",active=cards.open==.Join_Team,height=34,padding=13}).clicked {
        cards.open=cards.open==.Join_Team?.None:.Join_Team
        if s.projects!=nil {s.projects.scroll={}}
    }
    if launcher_button(ctx,ui.id(ctx,"kai_team_new_open"),{label="New team",icon=.Plus,variant=cards.open==.New_Team?"toggle":"accent",active=cards.open==.New_Team,height=34,padding=13}).clicked {
        if s.kai.team.machine.user_id=={} {
            // A team is of an account.
            kai_sign_in(s)
            return
        }
        cards.open=cards.open==.New_Team?.None:.New_Team
        if s.projects!=nil {s.projects.scroll={}}
    }
}

// Launcher Team view: the team cards or the detail of one team.
@(private)
kai_team_launcher_build :: proc(s:^Session) {
    ctx,t:=s.gui.ctx,s.kai.team
    v,f:=&t.view,&t.fields
    if team,ok:=&t.screen.(Kai_Team_Entry);ok {
        selected:=-1
        for o,i in v.teams {if o.id==team.team {selected=i; break}}
        if selected>=0 {
            if ui.box(ctx,{width=ui.GROW,height=ui.fixed(30),gap=8,align_y=.Center}) {
                if launcher_button(ctx,ui.id(ctx,"kai_team_back"),{label="All teams",icon=ui.icon_user(u8(User_Icon.Back)),variant="ghost",size=13,padding=1,height=27}).clicked {kai_team_screen_set(s,Kai_Team_Cards{})}
            }
            if _,ok:=t.screen.(Kai_Team_Entry);!ok {return}
            kai_job_build(s,false)
            kai_team_entry_build(s,selected,true)
            return
        }
        t.screen=Kai_Team_Cards{} // the team is gone
    }
    cards:=&t.screen.(Kai_Team_Cards)
    kai_job_build(s,false)
    if cards.open==.Join_Team && t.machine.name=="" {
        launcher_field(ctx,"kai_name",f.name[:],&f.name_length,"Your name")
        launcher_field(ctx,"kai_device",f.device[:],&f.device_length,"Device name")
    }
    if cards.open==.New_Team {
        if launcher_form(ctx,LAUNCHER_FIELD_PATH) {
            launcher_field(ctx,"kai_team_name",f.team[:],&f.team_length,"Team handle")
            team:=kai_typed(f.team[:],f.team_length)
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,align_y=.Center}) {
                if ui.button(ctx,ui.id(ctx,"kai_team_new",0),{label="Create team",variant="accent",height=32,center=true,disabled=team=="",tip=team==""?"Enter a team name":""}).clicked {
                    kai_ask(s,"kai.team",`{{"new":%s}}`,kai_quote(team))
                    f.team_length,cards.open=0,.None
                }
                if ui.button(ctx,ui.id(ctx,"kai_team_new_cancel"),{label="Cancel",variant="ghost",height=28}).clicked {f.team_length,cards.open=0,.None}
            }
        }
    } else if cards.open==.Join_Team {
        if launcher_form(ctx,LAUNCHER_FIELD_PATH) {
            launcher_field(ctx,"kai_join_server",f.server[:],&f.server_length,"Kai server",hint="host:port#key",width=LAUNCHER_FIELD_PATH)
            launcher_field(ctx,"kai_invite_in",f.invite[:],&f.invite_length,"Invitation code",width=LAUNCHER_FIELD_PATH)
            invite:=kai_typed(f.invite[:],f.invite_length)
            // A device with no account there makes one with the invitation.
            handle:=""
            new_account:=t.machine.user_id=={} || t.machine.server!=account_server(t)
            if new_account {
                if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,padding={0,4,0,4}}) {handle=account_username(ctx,&t.account)}
            }
            blocked:=invite=="" || new_account && (handle=="" || t.account.handle_problem!="")
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,align_y=.Center}) {
                if ui.button(ctx,ui.id(ctx,"kai_join",0),{label="Join",variant="accent",height=28,center=true,disabled=blocked}).clicked {
                    if kai_onboard(s) {kai_ask(s,"kai.join",`{{"invite":%s,"server":%s,"handle":%s}}`,kai_quote(invite),kai_quote(kai_typed(f.server[:],f.server_length)),kai_quote(handle))}
                }
                if ui.button(ctx,ui.id(ctx,"kai_join_cancel"),{label="Cancel",variant="ghost",height=28}).clicked {f.invite_length,cards.open=0,.None}
            }
        }
    }
    needle:=strings.trim_space(string(s.projects.search[:s.projects.search_length])) if s.projects!=nil else ""
    shown:=false
    for o,i in v.teams {
        if needle!="" && !base.contains_fold(o.name,needle) {continue}
        if shown {launcher_divider(ctx)}
        kai_team_card_build(s,i)
        shown=true
    }
    if !shown && cards.open==.None {
        icon:=ui.icon_user(u8(User_Icon.Teams))
        if len(v.teams)>0 {launcher_empty(ctx,icon,"No matching teams"); return}
        if launcher_empty_box(ctx,icon,"Share projects with your team",height=230,icon_size=36,muted=false) {
            if ui.box(ctx,{width=ui.FIT,height=ui.fixed(36),gap=8}) {kai_team_launcher_actions(s)}
        }
    }
}

@(private)
kai_team_card_build :: proc(s:^Session,i:int) {
    ctx,v:=s.gui.ctx,&s.kai.team.view
    o,x:=&v.teams[i],&v.lines[i]
    id:=ui.id(ctx,"kai_team_card",i)
    it:=ui.interact(ctx,id,{.Focusable})
    if ui.box(ctx,{id=id,width=ui.GROW,height=ui.fixed(64),gap=12,align_y=.Center}) {
        launcher_team_icon(ctx)
        launcher_identity(ctx,o.name,x.summary)
        kai_server_chip(ctx,v,i,ui.id(ctx,"kai_team_server",i),launcher=true)
        if launcher_button(ctx,ui.id(ctx,"open_team",i),{label="Open team",variant="field",height=32}).clicked || it.clicked {
            kai_team_screen_set(s,Kai_Team_Entry{team=o.id})
        }
    }
}

// Shows screen in the launcher's Team view, from its top.
kai_team_screen_set :: proc(s:^Session,screen:Kai_Team_Screen) {
    if s.kai==nil || s.kai.team==nil {return}
    s.kai.team.screen=screen
    if s.projects!=nil {s.projects.scroll=0}
}

// One team: its server and whether it answers, its members (an admin changes
// their roles and removes them), its repositories (in the launcher with Pull
// or Open), and for an admin its invites and tokens.
@(private)
kai_team_entry_build :: proc(s:^Session,i:int,launcher:bool) {
    ctx:=s.gui.ctx
    t:=s.kai.team
    v:=&t.view
    o:=&v.teams[i]
    x:=&v.lines[i]
    ui.id_push(ctx,ui.id(ctx,"team",i))
    defer ui.id_pop(ctx)
    is_admin:=o.role=="admin"
    detail,_:=&t.screen.(Kai_Team_Entry)
    if launcher {
        if detail==nil {return}
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(53),gap=13,align_y=.Center}) {
            launcher_team_icon(ctx)
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=4}) {
                ui.label(ctx,o.name,21,ui.tone(ctx,"text"),0,
                         font=ui.FONT_SEMIBOLD,fade=true)
                if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=8,align_y=.Center}) {
                    kai_server_chip(ctx,v,i,ui.id(ctx,"kai_server"),true)
                    ui.label(ctx,x.role_line,12,LAUNCHER_DIM)
                }
            }
            if o.usage.repo_limit>0 {
                ui.box_begin(ctx,{width=ui.fixed(153),height=ui.FIT,direction=.Column,gap=5})
                ui.label(ctx,strings.trim_prefix(x.storage,"Storage  "),13,ui.tone(ctx,x.storage_tone),0,fade=true)
                ratio:=clamp(f32(o.usage.repo_bytes)/f32(o.usage.repo_limit),0,1)
                ui.progress(ctx,{width=ui.GROW,height=ui.fixed(4),value=ratio,radius=2,
                    fill=ratio>=1?ui.tone(ctx,"danger"):ui.tone(ctx,"accent"),track=LAUNCHER_FIELD})
                ui.box_end(ctx,{})
            }
            if is_admin {
                popup:=ui.id(ctx,"team_menu")
                launcher_overflow_button(ctx,ui.id(ctx,"team_options"),popup,"Team options")
                if ui.popup(ctx,popup,{min_width=200,align_right=true}) {
                    if ui.menu_item(ctx,ui.id(ctx,"team_tokens"),"Automation tokens",{}) {detail.tab=.Tokens}
                }
            }
        }
    } else {
        kai_owner_line(ctx,true,o.name)
        if x.storage!="" {
            kai_line(ctx,x.storage,x.storage_tone)
            ui.progress(ctx,{width=ui.GROW,height=ui.fixed(4),radius=2,
                value=clamp(f32(o.usage.repo_bytes)/f32(o.usage.repo_limit),0,1),
                fill=ui.tone(ctx,"accent"),track=ui.tone(ctx,"field")})
        } else {kai_line(ctx,"Storage · No quota reported","text_faint")}
    }
    if launcher {
        if !is_admin && detail.tab==.Tokens {detail.tab=.Projects}
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column}) {
            if ui.box(ctx,{width=ui.GROW,height=ui.fixed(40),align_y=.End,gap=21}) {
                if launcher_tab(ctx,ui.id(ctx,"team_projects"),"Projects",detail.tab==.Projects,len(x.repos),height=40) {
                    detail.tab,detail.scroll=.Projects,{}
                }
                if launcher_tab(ctx,ui.id(ctx,"team_members"),"Members",detail.tab==.Members,len(x.members),height=40) {
                    detail.tab,detail.scroll=.Members,{}
                }
                ui.spacer(ctx)
                if ui.box(ctx,{width=ui.FIT,height=ui.fixed(40),align_y=.Center}) {
                    if detail.tab==.Members && is_admin && launcher_button(ctx,ui.id(ctx,"team_invite"),{label="Invite",
                       icon=ui.icon_user(u8(User_Icon.Users)),variant="accent",height=30}).clicked {
                        detail.inviting=true
                    }
                }
            }
            launcher_divider(ctx)
        }
        if is_admin && detail.inviting {kai_invite_dialog(s,o,detail)}
        if ui.scroll_area(ctx,ui.id(ctx,"team_content"),&detail.scroll,
           {width=ui.GROW,height=ui.GROW,direction=.Column}) {
            switch detail.tab {
            case .Tokens: kai_token_build(s,o,x,true)
            case .Members:
                for &m,k in x.members {
                    if k>0 {launcher_divider(ctx)}
                    kai_member_row(s,o,x,&m,k,is_admin,true)
                }
                if is_admin && len(x.invites)>0 {kai_invite_build(s,o,x,true)}
            case .Projects: kai_repos_build(s,o,x,true)
            }
        }
        return
    } else {
        ui.spacer(ctx,0,4)
        kai_head(ctx,"MEMBERS",len(o.members))
        for &m,k in x.members {kai_member_row(s,o,x,&m,k,is_admin)}
        ui.spacer(ctx,0,4)
        if is_admin {
            kai_invite_build(s,o,x,false)
            kai_invite_form(s,o)
        }
    }
}

@(private)
kai_repos_build :: proc(s:^Session,o:^ka.Team_View,x:^Kai_Team_Lines,launcher:bool) {
    ctx:=s.gui.ctx
    for &r,k in x.repos {
        ui.id_push(ctx,ui.id(ctx,"repo",k))
        if launcher && k>0 {launcher_divider(ctx)}
        repo:=&o.repos[k]
        id:=ui.id(ctx,"team_repo")
        if launcher {
            if ui.box(ctx,{id=id,track=true,width=ui.GROW,height=ui.fixed(63),gap=12,align_y=.Center}) {
                row:=projects_repository_local(s,repo)
                art:ui.Quad
                if row!=nil {art=projects_thumbnail(s,id,row,base.text_get(row.path[:]))}
                launcher_cover(ctx,78,47,art,.Cube,radius=5)
                subtitle:="Not pushed yet" if row==nil && repo.main_state==.Unpushed else ""
                launcher_identity(ctx,r.name,subtitle)
                kai_repo_pull_button(s,repo,ui.id(ctx,"pull"),30)
            }
        } else if ui.box(ctx,{width=ui.GROW,height=ui.fixed(max(ui.metric(ctx,"row"),26)),
                             align_y=.Center,padding={KAI_ROW_PAD,0,KAI_ROW_PAD,0}}) {
            kai_row_names(ctx,r.name,r.rest,ui.tone(ctx,"text"))
        }
        ui.id_pop(ctx)
    }
    if len(x.repos)==0 {
        kai_line(ctx,launcher?"No projects pushed yet.":"Nothing pushed to this team yet.","text_faint")
    }
}

// One member row: static role text for non-admins or protected rows; role
// selector and remove button for admins managing other devices.
@(private)
kai_member_row :: proc(s:^Session,o:^ka.Team_View,x:^Kai_Team_Lines,m:^Kai_Member_Line,k:int,is_admin:bool,launcher:=false) {
    ctx:=s.gui.ctx
    // The roles an admin gives in the dropdown.
    ROLES :: [3]vcs.Role{.Reader,.Writer,.Admin}
    labels:=[3]string{"Reader","Writer","Admin"}
    roles:=ROLES
    index:=-1
    for r,i in roles {if r==m.role {index=i}}
    can_role:=is_admin && index>=0 && !(m.you && (x==nil || x.admins<=1))
    can_remove:=is_admin && !m.you
    ui.id_push(ctx,ui.id(ctx,"member",k))
    defer ui.id_pop(ctx)
    row_h:=launcher?f32(48):max(ui.metric(ctx,"row"),f32(26))
    pad:=launcher?f32(0):f32(KAI_ROW_PAD)
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(row_h),gap=launcher?11:6,align_y=.Center,padding={pad,0,pad,0}}) {
        if launcher {
            person:=&o.members[k]
            launcher_tile(ctx,person.name,32)
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,align_y=.Center,gap=9}) {
                name:=m.you?fmt.tprintf("%s (you)",person.name):person.name
                ui.label(ctx,name,15,ui.tone(ctx,"text"),font=ui.FONT_SEMIBOLD)
                ui.label(ctx,person.handle,12,LAUNCHER_DIM,0,fade=true)
            }
        } else if !can_role && !can_remove {
            kai_row_names(ctx,m.name,m.rest,ui.tone(ctx,"text"))
            return
        }
        size:=ui.metric(ctx,"font_small")
        if !launcher {ui.text(ctx,m.name,{size=size,color=ui.tone(ctx,"text"),align_y=.Center,ellipsis=true},ui.GROW,ui.fixed(size+6))}
        if can_role {
            selected:=index
            if ui.dropdown(ctx,ui.id(ctx,"role"),{list=labels[:]},&selected,{width=launcher?95:78,height=launcher?29:24}) && selected>=0 && selected<len(roles) && selected!=index {
                role:=kai_quote(ka.role_text(roles[selected]))
                if o==nil {
                    kai_ask(s,"kai.repo",`{{"repository":%s,"member":%s,"role":%s}}`,
                        kai_quote(ka.hex(s.kai.team.view.link.repo[:])),kai_quote(m.name),role)
                } else {
                    kai_ask(s,"kai.member",`{{"team":%s,"member":%s,"role":%s}}`,
                        kai_quote(team_hex(o.id)),kai_quote(m.key_hex),role)
                }
            }
        } else if launcher {
            if ui.box(ctx,{width=ui.fixed(95),height=ui.FIT,padding={9,0,0,0}}) {
                ui.label(ctx,index>=0?labels[index]:"",13,LAUNCHER_DIM)
            }
        } else {
            ui.label(ctx,m.rest,size,ui.tone(ctx,"text_faint"))
        }
        if can_remove {
            if launcher_icon_button(ctx,ui.id(ctx,"remove"),ui.icon_user(u8(User_Icon.Trash)),
                                    "Remove member",size=24,danger=true).clicked {
                if o==nil {
                    kai_ask(s,"kai.repo",`{{"repository":%s,"member":%s,"remove":true}}`,
                        kai_quote(ka.hex(s.kai.team.view.link.repo[:])),kai_quote(m.name))
                } else {
                    kai_ask(s,"kai.member",`{{"team":%s,"member":%s,"remove":true}}`,
                        kai_quote(team_hex(o.id)),kai_quote(m.key_hex))
                }
            }
        } else {
            ui.spacer(ctx,24,24)
        }
    }
}

// A pending invite or token: what it is and Drop.
@(private)
kai_pending_row :: proc(s:^Session,line:^Kai_Pending_Line,k:int,method:string,o:^ka.Team_View,launcher:=false) {
    ctx:=s.gui.ctx
    ui.id_push(ctx,ui.id(ctx,method,k))
    defer ui.id_pop(ctx)
    if launcher {
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(48),align_y=.Center,gap=11}) {
            if ui.box(ctx,{width=ui.fixed(32),height=ui.fixed(32),radius=16,stroke_width=1,
               stroke=ui.tone(ctx,"border"),align_x=.Center,align_y=.Center}) {
                ui.icon(ctx,ui.icon_user(u8(User_Icon.Mail)),LAUNCHER_DIM,16)
            }
            launcher_identity(ctx,line.name,line.rest)
            if launcher_button(ctx,ui.id(ctx,"drop"),{label="Cancel invite",variant="ghost",height=30}).clicked {
                kai_ask(s,method,`{{"team":%s,"remove":%s}}`,kai_quote(team_hex(o.id)),kai_quote(line.hex))
            }
        }
        return
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(max(ui.metric(ctx,"row"),26)),gap=6,align_y=.Center,padding={KAI_ROW_PAD,0,KAI_ROW_PAD,0}}) {
        kai_row_names(ctx,line.name,line.rest,ui.tone(ctx,"text"))
        if launcher_icon_button(ctx,ui.id(ctx,"drop"),ui.icon_user(u8(User_Icon.Trash)),
                                "Remove",tip="Remove: it no longer works",size=24,danger=true).clicked {
            kai_ask(s,method,`{{"team":%s,"remove":%s}}`,kai_quote(team_hex(o.id)),kai_quote(line.hex))
        }
    }
}

@(private)
kai_invite_build :: proc(s:^Session,o:^ka.Team_View,x:^Kai_Team_Lines,launcher:bool) {
    ctx:=s.gui.ctx
    ui.spacer(ctx,0,4)
    if launcher {launcher_section_head(ctx,"Pending invitations",len(x.invites))} else {kai_head(ctx,"INVITES",len(x.invites))}
    for &line,k in x.invites {
        if launcher && k>0 {launcher_divider(ctx)}
        kai_pending_row(s,&line,k,"kai.invite",o,launcher)
    }
}

@(private)
kai_invite_create :: proc(s:^Session,o:^ka.Team_View,role:vcs.Role) {
    params,message:=kai_invite_params(o.id,role,"",0)
    params.copy=true
    if message=="" {message=kai_request_start(s,params,0)}
    if message!="" {notify(s,fmt.tprintf("Kai: %s",message))}
}

@(private)
kai_invite_dialog :: proc(s:^Session,o:^ka.Team_View,detail:^Kai_Team_Entry) {
    ctx,t:=s.gui.ctx,s.kai.team
    f:=&t.fields
    closed:=false
    if ui.modal(ctx,ui.id(ctx,"invite_dialog"),{width=378,padding=20,gap=15,
       close=&closed,own_cross=true,fill=LAUNCHER_CARD}) {
        ui.label(ctx,fmt.tprintf("Invite code for %s",o.name),17,ui.tone(ctx,"text"),0,
                 font=ui.FONT_SEMIBOLD,fade=true)
        ready:=t.secret_length>0 && !t.secret_token && t.secret_team==o.id
        if ready {
            kai_secret_build(s,o,false)
        } else {
            roles:=[3]vcs.Role{.Writer,.Reader,.Admin}
            selected:=0
            for r,i in roles {if f.role==r {selected=i}}
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,align_y=.Center}) {
                ui.label(ctx,"Role",14)
                ui.spacer(ctx)
                if ui.dropdown(ctx,ui.id(ctx,"kai_invite_role"),{list={"Writer","Reader","Admin"}},
                               &selected,{width=128,height=32}) {f.role=roles[selected]}
            }
            ui.text(ctx,"The first person to use this code joins the team.",
                    ui.prose(ctx,13,LAUNCHER_BODY))
        }
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,align_x=.End,gap=8}) {
            if launcher_button(ctx,ui.id(ctx,"invite_cancel"),{label=ready?"Done":"Cancel",
               variant=ready?"field":"ghost"}).clicked {closed=true}
            if !ready && launcher_button(ctx,ui.id(ctx,"kai_invite",0),{label="Create code",
               variant="accent",disabled=kai_request_busy(s)}).clicked {
                kai_invite_create(s,o,f.role)
            }
        }
    }
    if closed {
        detail.inviting=false
        f.role=.Writer
        if !t.secret_token && t.secret_team==o.id {t.secret,t.secret_length={},0}
    }
}

@(private)
kai_invite_form :: proc(s:^Session,o:^ka.Team_View) {
    ctx,f:=s.gui.ctx,&s.kai.team.fields
    if launcher_form(ctx,LAUNCHER_FIELD_PATH,6) {
        labels:=[]string{"Writer","Reader","Admin"}
        roles:=[]vcs.Role{.Writer,.Reader,.Admin}
        active:=0
        for r,i in roles {if f.role==r {active=i}}
        if pick:=kai_buttons(s,"kai_invite_role",labels,active=active);pick>=0 {f.role=roles[pick]}
        if kai_buttons(s,"kai_invite",{s.kai.team.machine.server==vcs.OFFICIAL_SERVER?"Create invite link":"Create invite code"},accent=0)==0 {
            kai_invite_create(s,o,roles[active])
        }
        kai_secret_build(s,o,false)
    }
}

// An admin's tokens, which a build machine or a tool gives the server with no
// device: those that hold, then what the next gives, what it is for and how
// long it holds; the token made shows once.
@(private)
kai_token_build :: proc(s:^Session,o:^ka.Team_View,x:^Kai_Team_Lines,launcher:bool) {
    ctx,f:=s.gui.ctx,&s.kai.team.fields
    ui.spacer(ctx,0,4)
    if launcher {launcher_section_head(ctx,"Automation tokens",len(x.tokens))} else {kai_head(ctx,"TOKENS",len(x.tokens))}
    for &line,k in x.tokens {kai_pending_row(s,&line,k,"kai.token",o)}
    if launcher_form(ctx,LAUNCHER_FIELD_PATH,6) {
        names:=KAI_SCOPE_NAMES
        some:=false
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6}) {
            for name,i in names {
                if ui.button(ctx,ui.id(ctx,"kai_token_scope",i),{label=name,variant="toggle",active=f.token_scopes[i],width=-1,center=true,height=ui.metric(ctx,"control"),size=ui.metric(ctx,"font_small")}).clicked {f.token_scopes[i]=!f.token_scopes[i]}
                some||=f.token_scopes[i]
            }
        }
        launcher_field(ctx,"kai_token_label",f.token_label[:],&f.token_label_length,"What it is for (optional)")
        days:=KAI_TOKEN_DAYS
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,align_y=.Center}) {
            f.token_days=clamp(f.token_days,0,len(days)-1)
            ui.dropdown(ctx,ui.id(ctx,"kai_token_days"),{list={"7 days","30 days","90 days","365 days"}},&f.token_days,{width=96,height=ui.metric(ctx,"control")})
            if kai_action(ctx,"kai_token","Make token","accent",some?"":"Pick what the token gives") {
                scopes:=make([dynamic]string,0,KAI_SCOPES,context.temp_allocator)
                for name,i in names {if f.token_scopes[i] {append(&scopes,kai_quote(name))}}
                kai_ask(s,"kai.token",`{{"team":%s,"scopes":[%s],"label":%s,"days":%d}}`,kai_quote(team_hex(o.id)),strings.join(scopes[:],",",context.temp_allocator),kai_quote(kai_typed(f.token_label[:],f.token_label_length)),days[f.token_days])
                f.token_label_length=0
            }
        }
        kai_secret_build(s,o,true)
    }
}

// The invite or token made last, when it is of team o and of that kind: a
// read-only field that selects it whole, and a clipboard button that turns
// into a check when it copied.
@(private)
kai_secret_build :: proc(s:^Session,o:^ka.Team_View,token:bool) {
    ctx,t:=s.gui.ctx,s.kai.team
    if t.secret_length==0 || t.secret_team!=(o!=nil?o.id:vcs.Team_Id{}) || t.secret_token!=token {return}
    control:=ui.metric(ctx,"control")
    left:=KAI_COPIED_SHOW-time.tick_since(t.secret_copied_at)
    copied:=t.secret_copied && left>0
    if copied {ui.redraw_at(ctx,ctx.time+time.duration_seconds(left))}
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,align_y=.Center}) {
        ui.text_field(ctx,ui.id(ctx,token?"kai_token_text":"kai_invite_text"),t.secret[:],
                      &t.secret_length,{read_only=true,height=control,width=ui.grow(0,LAUNCHER_FIELD_PATH)})
        if ui.icon_button(ctx,ui.id(ctx,token?"kai_token_copy":"kai_invite_copy"),copied?.Check:ui.icon_user(u8(User_Icon.Paste)),control,"field",copied?"Copied":"Copy",copied?ui.tone(ctx,"success"):{}).clicked {
            kai_invite_copy(s)
        }
    }
    if t.secret_meta_length>0 {kai_line(ctx,string(t.secret_meta[:t.secret_meta_length]),"text_faint")}
}

// Puts the invite or token made last on the clipboard: whether it went there.
kai_invite_copy :: proc(s:^Session) -> bool {
    t:=s.kai.team
    if t==nil || t.secret_length==0 || s.app==nil || s.app.platform==nil {return false}
    t.secret_copied=platform.clipboard_set(s.app.platform,string(t.secret[:t.secret_length]))
    if t.secret_copied {t.secret_copied_at=time.tick_now()}
    return t.secret_copied
}

// A team's id as the kai.* methods take it.
@(private)
team_hex :: proc(id:vcs.Team_Id) -> string {
    buffer:=make([]u8,32,context.temp_allocator)
    hex:[32]u8
    copy(buffer,vcs.team_ref_name(id,&hex))
    return string(buffer)
}
