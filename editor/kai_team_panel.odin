package editor

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:platform"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:ui"

// The Team view of the Kai tab (which shows only this project's org), the
// launcher's Team view (which manages all orgs and joins), the strip of the
// job with the org's server and the chips that say how a server or a copy
// stands. They draw what kai_team_read left in the team's arena; a button asks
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

// A field of the team views.
@(private)
kai_field :: proc(ctx:^ui.Context,name:string,buffer:[]u8,length:^int,label:string,
                  hint:="",password:=false,width:=f32(288)) {
    if ui.box(ctx,{width=ui.grow(0,width),height=ui.FIT,direction=.Column,gap=6,
       padding={0,4,0,4}}) {
        ui.label(ctx,label,ui.metric(ctx,"font"),ui.tone(ctx,"text"),font=ui.FONT_SEMIBOLD)
        ui.text_field(ctx,ui.id(ctx,name),buffer,length,{placeholder=hint,live=true,height=34,
                      password=password,text={size=ui.metric(ctx,"font")}})
    }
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

// The server of org i of the view as a status: connected, offline with why on
// hover, or not asked yet.
@(private)
kai_server_chip :: proc(ctx:^ui.Context,v:^Kai_Team_View,i:int,id:ui.Id,launcher:=false) {
    tone:="text_faint"
    status:="Connecting"
    switch v.servers[i].state {
    case .Unknown:
    case .Connected: tone,status="success","Connected"
    case .Offline: tone,status="danger","Offline"
    }
    line:=&v.lines[i]
    tip:=line.offline
    if launcher && tip=="" {tip=line.server}
    kai_chip(ctx,id,launcher?status:line.server,tone,tip=tip,grow=true,bare=true)
}

// Where the working copy is against main, as its chip says it.
kai_sync_text :: proc(sync:ka.Workspace_Sync,main_here:bool) -> (text,tone,tip:string) {
    switch sync {
    case .Unlinked:
    case .Unpublished: return "Unpublished","text_faint","Nobody published main of this repository yet"
    case .Synced: return "Synced","success","The working copy is main"
    case .Ahead: return "Ahead","accent","This copy has what main lacks: Publish to main shares it"
    case .Behind:
        if main_here {return "Behind","accent","main has what this copy lacks and its files are here: Pull takes them with no server"}
        return "Behind · on server","accent","main has what this copy lacks and its files are on the org's server: Pull brings them"
    case .Diverged:
        if main_here {return "Diverged","accent","main and this copy each have what the other lacks: Pull merges main, then Publish shares the rest"}
        return "Diverged · on server","accent","main and this copy each have what the other lacks, and main's files are on the org's server: Pull brings and merges them"
    }
    return
}

// Shows a view of the tab. The detail of a file belongs to Changes: leaving
// it closes the detail.
kai_tab_set :: proc(s:^Session,tab:Kai_Tab) {
    st:=s.kai.state
    if st==nil || st.tab==tab {return}
    st.tab=tab
    if tab!=.Changes {kai_detail_close(st)}
    if tab==.Team {kai_team_open(s)}
}

// The switch of the views of the tab.
@(private)
kai_tabs_build :: proc(s:^Session) {
    ctx:=s.gui.ctx
    st:=s.kai.state
    labels:=[Kai_Tab]string{.Changes="Changes",.Team="Team"}
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=4}) {
        for tab in Kai_Tab {
            if ui.button(ctx,ui.id(ctx,"kai_tab",int(tab)),{label=labels[tab],variant=st.tab==tab?"field":"ghost",width=-1,center=true,height=ui.metric(ctx,"control")-6,size=ui.metric(ctx,"font_small")}).clicked {
                kai_tab_set(s,tab)
            }
        }
    }
}

// The shared bookmarks in BOOKMARKS, then the newest commit of each other
// machine of the org: a click starts a change on one.
@(private)
kai_shared_build :: proc(s:^Session) {
    ctx:=s.gui.ctx
    t:=s.kai.team
    if t==nil || t.view.org<0 {return}
    for &b,i in t.view.shared {
        ui.id_push(ctx,ui.id(ctx,"shared",i))
        row:=ui.id(ctx,"row")
        it:=ui.interact(ctx,row,{.Focusable})
        on:=ai_pointer_on(ctx,row)
        if ui.box(ctx,{id=row,width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),gap=6,align_y=.Center,padding={KAI_ROW_PAD,0,KAI_ROW_PAD,0},fill=on?ui.tone(ctx,"chip"):{},radius=ui.metric(ctx,"radius_control")}) {
            ui.icon(ctx,ui.icon_user(u8(User_Icon.Users)),ui.tone(ctx,"text_faint"),12)
            kai_row_names(ctx,b.name,!b.here?"on the server":b.by!={}?"commit":"shared",ui.tone(ctx,"text"))
        }
        if it.clicked {kai_ask(s,"kai.switch",`{{"parents":[%s]}}`,kai_quote(b.name))}
        ui.id_pop(ctx)
    }
}

// The Team view. In the launcher (launcher=true): org cards with New
// organization and Join, drilling into an org. Inside a project's Kai tab:
// this machine and only this project's org.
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
    if !launcher && t.team.name=="" {
        kai_head(ctx,"THIS MACHINE",-1)
        kai_profile_fields(s)
        return
    }
    if launcher {
        kai_team_launcher_build(s)
        return
    }
    kai_profile_build(s)
    kai_job_build(s,false)
    ui.spacer(ctx,0,4)
    if v.org>=0 && v.org<len(v.orgs) {
        kai_org_build(s,v.org,false)
    } else {
        kai_line(ctx,"This project is in no org yet. Publish it from Changes, or make or join an org in Projects -> Teams.")
    }
}

// This machine as its orgs name it, with Edit, or the fields that name it.
@(private)
kai_profile_build :: proc(s:^Session) {
    ctx:=s.gui.ctx
    t:=s.kai.team
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(KAI_HEAD),gap=6,align_y=.Center,padding={0,0,KAI_ROW_PAD,0}}) {
        ui.label(ctx,"THIS MACHINE",ui.metric(ctx,"font_caption"),ui.tone(ctx,"text_caption"))
        ui.spacer(ctx)
        if !t.profile_open && ui.button(ctx,ui.id(ctx,"kai_profile_edit"),{label="Edit",variant="ghost",height=KAI_HEAD-2,size=ui.metric(ctx,"font_small"),tip="Name yourself and this machine again"}).clicked {
            f:=&t.fields
            f.name_length=copy(f.name[:],t.team.name)
            f.device_length=copy(f.device[:],t.team.device)
            t.profile_open=true
        }
    }
    if t.profile_open {
        kai_profile_fields(s)
        return
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),gap=8,align_y=.Center,padding={KAI_ROW_PAD,0,KAI_ROW_PAD,0}}) {
        ui.icon(ctx,ui.icon_user(u8(User_Icon.Users)),ui.tone(ctx,"text_faint"),12)
        kai_row_names(ctx,t.view.machine,"",ui.tone(ctx,"text"))
    }
}

// The fields of the profile and Save.
@(private)
kai_profile_fields :: proc(s:^Session) {
    t:=s.kai.team
    f:=&t.fields
    ctx:=s.gui.ctx
    kai_field(ctx,"kai_name",f.name[:],&f.name_length,"Your name")
    kai_field(ctx,"kai_device",f.device[:],&f.device_length,"Device name",hint="Studio PC")
    name,device:=kai_typed(f.name[:],f.name_length),kai_typed(f.device[:],f.device_length)
    labels:=[]string{"Save","Cancel"}
    switch kai_buttons(s,"kai_profile",labels[:t.team.name!=""?2:1],accent=0,disabled=name=="" || device=="") {
    case 0:
        kai_ask(s,"kai.org",`{{"name":%s,"device":%s}}`,kai_quote(name),kai_quote(device))
        t.profile_open=false
    case 1: t.profile_open=false
    }
}

// The job with the org's server: what it is, and while it runs how far it is
// with Cancel, or how it ended with Dismiss. Nothing with no job, nor for a
// publish refused as stale in the Changes view, whose notice offers the way
// on. strip: the Changes view's, in a well.
kai_job_build :: proc(s:^Session,strip:bool) {
    t:=s.kai.team
    if t==nil {return}
    j:=&t.job
    state:=sync.atomic_load(&j.state)
    if state==.Idle || strip && state==.Failed && j.reason==.Stale && j.kind==.Publish {return}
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
        } else if ui.icon_button(ctx,ui.id(ctx,"kai_job_cancel"),.Cross,22,"ghost","Dismiss").clicked {
            kai_ask(s,"kai.cancel","{{}}")
        }
    }
    switch state {
    case .Idle:
    case .Running,.Ended: kai_progress_build(ctx,j,ui.GROW)
    case .Done:
        if notice=="" {
            ui.text(ctx,string(j.said[:j.said_length]),ui.prose(ctx,size,ui.tone(ctx,"text_muted")),ui.GROW)
        }
    case .Failed:
        if notice=="" {notice=string(j.why[:j.why_length])}
        ui.text(ctx,notice,ui.prose(ctx,size,ui.tone(ctx,"danger")),ui.GROW)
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
    DOING :: [Kai_Job_Kind]string{.None="",.Publish="Publishing to main",.Pull="Pulling",.Switch="Switching",.Restore="Restoring",.Clone="Pulling",.Publish_Folder="Publishing to main",.Pull_Folder="Pulling main"}
    WHAT :: [Kai_Job_Kind]string{.None="",.Publish="Publish to main",.Pull="Pull",.Switch="Switch",.Restore="Restore",.Clone="Pull",.Publish_Folder="Publish to main",.Pull_Folder="Pull of main"}
    doing,what:=DOING,WHAT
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
// what is left. The total in bytes is the org's when known, else what the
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
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(4),fill=ui.tone(ctx,"divider"),radius=2}) {
            if ratio>0 {
                if ui.box(ctx,{width=ui.percent(ratio),height=ui.GROW,fill=ui.tone(ctx,"accent"),radius=2}) {}
            }
        }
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

// A new machine supplies its names as part of the first create or join.
@(private)
kai_onboard :: proc(s:^Session) -> bool {
    t:=s.kai.team
    if t.team.name!="" {return true}
    f:=&t.fields
    name:=kai_typed(f.name[:],f.name_length)
    device:=kai_typed(f.device[:],f.device_length)
    if !vcs.name_valid(name) || !vcs.name_valid(device) {
        notify(s,"Enter your name and device name")
        return false
    }
    return command_call(s,"kai.org",fmt.tprintf(`{{"name":%s,"device":%s}}`,
                                               kai_quote(name),kai_quote(device)))
}

// The header keeps these actions in reach while scrolling a populated list.
@(private)
kai_team_launcher_actions :: proc(s:^Session) {
    if s.kai==nil || s.kai.team==nil || s.kai.team.status==.Closed {return}
    cards,ok:=&s.kai.team.screen.(Kai_Team_Cards)
    if !ok {return}
    ctx:=s.gui.ctx
    if ui.button(ctx,ui.id(ctx,"kai_join_open"),{label="Join team",icon=.Link,
       variant=cards.open==.Join_Org?"toggle":"field",active=cards.open==.Join_Org,
       height=36,padding=14}).clicked {
        cards.open=cards.open==.Join_Org?.None:.Join_Org
        if s.projects!=nil {s.projects.scroll={}}
    }
    if ui.button(ctx,ui.id(ctx,"kai_org_new_open"),{label="New team",icon=.Plus,
       variant=cards.open==.New_Org?"toggle":"accent",active=cards.open==.New_Org,
       height=36,padding=14}).clicked {
        cards.open=cards.open==.New_Org?.None:.New_Org
        if s.projects!=nil {s.projects.scroll={}}
    }
}

// Launcher Team view: the team cards or the detail of one team.
@(private)
kai_team_launcher_build :: proc(s:^Session) {
    ctx:=s.gui.ctx
    t:=s.kai.team
    v:=&t.view
    f:=&t.fields
    if org,ok:=&t.screen.(Kai_Team_Org);ok {
        selected:=-1
        for o,i in v.orgs {
            if o.id==org.org {selected=i;break}
        }
        if selected>=0 {
            if ui.box(ctx,{width=ui.GROW,height=ui.fixed(30),gap=8,align_y=.Center}) {
                if ui.button(ctx,ui.id(ctx,"kai_org_back"),{label="All teams",
                   icon=ui.icon_user(u8(User_Icon.Back)),variant="ghost",height=30}).clicked {
                    kai_team_screen_set(s,Kai_Team_Cards{})
                }
            }
            kai_profile_build(s)
            kai_org_build(s,selected,true)
            return
        }
        t.screen=Kai_Team_Cards{} // the org is gone
    }
    cards:=&t.screen.(Kai_Team_Cards)

    kai_job_build(s,false)
    if cards.open!=.None && t.team.name=="" {
        kai_field(ctx,"kai_name",f.name[:],&f.name_length,"Your name")
        kai_field(ctx,"kai_device",f.device[:],&f.device_length,"Device name")
    }
    if cards.open==.New_Org {
        if ui.box(ctx,{width=ui.grow(0,336),height=ui.FIT,direction=.Column,gap=8}) {
            kai_field(ctx,"kai_org_name",f.org[:],&f.org_length,"Team name")
            if v.default_server!="" && kai_action(ctx,"custom_server","Server options","ghost","") {
                t.account.custom=!t.account.custom
                if !t.account.custom {
                    f.server_length=copy(f.server[:],v.default_server)
                    f.operator,f.operator_length={},0
                    t.account.refresh=true
                }
            }
            if t.account.custom || v.default_server=="" {
                kai_field(ctx,"kai_org_server",f.server[:],&f.server_length,
                          "Kai server",hint="host:port#key")
                kai_field(ctx,"kai_org_operator",f.operator[:],&f.operator_length,
                          "Operator secret (optional)",password=true)
            }
            org,server,operator:=kai_typed(f.org[:],f.org_length),kai_typed(f.server[:],f.server_length),kai_typed(f.operator[:],f.operator_length)
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,align_y=.Center}) {
                if ui.button(ctx,ui.id(ctx,"kai_org_new",0),{label="Create team",variant="accent",
                   height=32,center=true,disabled=org=="" || server=="",
                   tip=org==""?"Enter a team name":server==""?"Choose a server":""}).clicked {
                    if !kai_onboard(s) {return}
                    kai_ask(s,"kai.org",`{{"new":%s,"server":%s,"operator":%s}}`,kai_quote(org),kai_quote(server),kai_quote(operator))
                    f.operator,f.operator_length={},0
                    f.org_length=0
                    cards.open=.None
                }
                if ui.button(ctx,ui.id(ctx,"kai_org_new_cancel"),{label="Cancel",variant="ghost",height=28}).clicked {
                    f.org_length=0
                    cards.open=.None
                }
            }
        }
    } else if cards.open==.Join_Org {
        if ui.box(ctx,{width=ui.grow(0,336),height=ui.FIT,direction=.Column,gap=8}) {
            kai_field(ctx,"kai_invite_in",f.invite[:],&f.invite_length,"Invitation code")
            invite:=kai_typed(f.invite[:],f.invite_length)
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,align_y=.Center}) {
                if ui.button(ctx,ui.id(ctx,"kai_join",0),{label="Join",variant="accent",height=28,center=true,disabled=invite==""}).clicked {
                    // Joined, the view opens its org (kai_request_poll).
                    if kai_onboard(s) {kai_ask(s,"kai.join",`{{"invite":%s}}`,kai_quote(invite))}
                }
                if ui.button(ctx,ui.id(ctx,"kai_join_cancel"),{label="Cancel",variant="ghost",height=28}).clicked {
                    f.invite_length=0
                    cards.open=.None
                }
            }
        }
    }

    needle:=""
    if p:=s.projects;p!=nil {needle=strings.trim_space(string(p.search[:p.search_length]))}
    cols:=2 if t.width>=440 || t.width<=0 else 1
    shown:=false
    for i:=0;i<len(v.orgs); {
        row:[2]int
        count:=0
        for i<len(v.orgs) && count<cols {
            if needle=="" || base.contains_fold(v.orgs[i].name,needle) {
                row[count]=i
                count+=1
            }
            i+=1
        }
        if count==0 {break}
        if shown {ui.spacer(ctx,0,6)}
        shown=true
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=10}) {
            for index in row[:count] {kai_org_card_build(s,index)}
            if count<cols {ui.spacer(ctx)}
        }
    }
    if !shown && cards.open==.None {
        icon:=ui.icon_user(u8(User_Icon.Teams))
        if len(v.orgs)>0 {projects_empty(ctx,icon,"No matching teams");return}
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(230),direction=.Column,
           gap=14,align_x=.Center,align_y=.Center}) {
            ui.icon(ctx,icon,ui.tone(ctx,"text_faint"),36)
            ui.label(ctx,"Share projects with your team",ui.metric(ctx,"font_heading"),
                     ui.tone(ctx,"text"),font=ui.FONT_SEMIBOLD)
            if ui.box(ctx,{width=ui.FIT,height=ui.fixed(36),gap=8}) {kai_team_launcher_actions(s)}
        }
    }
}

// One clickable organization card in the launcher's Team overview.
@(private)
kai_org_card_build :: proc(s:^Session,i:int) {
    ctx:=s.gui.ctx
    t:=s.kai.team
    v:=&t.view
    o:=&v.orgs[i]
    x:=&v.lines[i]
    card_id:=ui.id(ctx,"kai_org_card",i)
    it:=ui.interact(ctx,card_id,{.Focusable})
    on:=ai_pointer_on(ctx,card_id)
    fill:=ui.tone(ctx,"chip") if on else ui.tone(ctx,"raised")
    stroke:=ui.tone(ctx,"accent") if on else ui.tone(ctx,"border")
    if ui.box(ctx,{id=card_id,width=ui.GROW,height=ui.fixed(86),gap=12,padding=ui.padding_all(12),align_y=.Center,fill=fill,stroke=stroke,stroke_width=1,radius=8}) {
        projects_tile(ctx,o.name,42,false)
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=2}) {
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,align_y=.Center}) {
                ui.label(ctx,o.name,ui.metric(ctx,"font"),ui.tone(ctx,"text"),0,font=ui.FONT_SEMIBOLD,fade=true)
                ui.label(ctx,o.role,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))
            }
            ui.label(ctx,x.summary,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted"),0,fade=true)
            kai_server_chip(ctx,v,i,ui.id(ctx,"kai_org_server",i),launcher=true)
        }
        ui.icon(ctx,.Chevron_Right,ui.tone(ctx,"text_faint"),12)
    }
    if it.clicked {kai_team_screen_set(s,Kai_Team_Org{org=o.id})}
}

// Shows screen in the launcher's Team view, from its top.
kai_team_screen_set :: proc(s:^Session,screen:Kai_Team_Screen) {
    if s.kai==nil || s.kai.team==nil {return}
    s.kai.team.screen=screen
    if s.projects!=nil {s.projects.scroll=0}
}

// One org: its server and whether it answers, its members (an admin changes
// their roles and removes them), its repositories (in the launcher with Pull
// or Open), and for an admin its invites and tokens; Forget leaves it on this
// machine only.
@(private)
kai_org_build :: proc(s:^Session,i:int,launcher:bool) {
    ctx:=s.gui.ctx
    t:=s.kai.team
    v:=&t.view
    o:=&v.orgs[i]
    x:=&v.lines[i]
    ui.id_push(ctx,ui.id(ctx,"org",i))
    defer ui.id_pop(ctx)
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(KAI_HEAD+4),gap=6,align_y=.Center,padding={0,0,KAI_ROW_PAD,0}}) {
        ui.label(ctx,x.title,ui.metric(ctx,"font_caption"),ui.tone(ctx,"text_caption"),font=ui.FONT_SEMIBOLD)
        ui.spacer(ctx)
        pro:=o.plan.plan==u8(authority.Plan.Pro)
        kai_chip(ctx,ui.id(ctx,"kai_plan"),pro?"Pro":"Free",pro?"accent":"text_faint")
        ui.label(ctx,x.role,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,padding={KAI_ROW_PAD,0,KAI_ROW_PAD,0}}) {
        kai_server_chip(ctx,v,i,ui.id(ctx,"kai_server"),launcher)
    }
    if x.storage!="" {kai_line(ctx,x.storage,x.storage_tone)}
    is_admin:=o.role=="admin"
    ui.spacer(ctx,0,4)
    kai_head(ctx,"MEMBERS",len(o.members))
    for &m,k in x.members {kai_member_row(s,o,x,&m,k,is_admin)}
    ui.spacer(ctx,0,4)
    kai_head(ctx,launcher?"PROJECTS":"REPOSITORIES",len(x.repos))
    for &r,k in x.repos {
        ui.id_push(ctx,ui.id(ctx,"repo",k))
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(max(ui.metric(ctx,"row"),26)),gap=6,align_y=.Center,padding={KAI_ROW_PAD,0,KAI_ROW_PAD,0}}) {
            kai_row_names(ctx,r.name,r.rest,ui.tone(ctx,"text"))
            if launcher {kai_repo_pull_button(s,o,&o.repos[k],ui.id(ctx,"pull"),24)}
        }
        ui.id_pop(ctx)
    }
    if len(x.repos)==0 {
        kai_line(ctx,launcher?"No projects published yet.":"Nothing published to this org yet.",
                 "text_faint")
    }
    if is_admin {
        kai_invite_build(s,o,x)
        kai_token_build(s,o,x)
    }
    ui.spacer(ctx,0,6)
    if t.forget==o.id {
        kai_line(ctx,"Forget this org on this machine? It stays on its server, and an invite joins it again.")
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6}) {
            if ui.button(ctx,ui.id(ctx,"kai_forget_confirm"),{label="Forget",variant="danger",width=-1,center=true,height=ui.metric(ctx,"control")}).clicked {
                kai_ask(s,"kai.org",`{{"org":%s,"forget":true}}`,kai_quote(org_hex(o.id)))
                t.forget={}
                if launcher {kai_team_screen_set(s,Kai_Team_Cards{})}
            }
            if ui.button(ctx,ui.id(ctx,"kai_forget_cancel"),{label="Cancel",variant="ghost",width=-1,center=true,height=ui.metric(ctx,"control")}).clicked {t.forget={}}
        }
    } else if ui.button(ctx,ui.id(ctx,"kai_forget"),{label="Forget on this machine",variant="ghost",size=ui.metric(ctx,"font_small"),height=24,tip="The org stays on its server; this machine leaves its list"}).clicked {
        t.forget=o.id
    }
}

// One member row: static role text for non-admins or protected rows; role
// selector and remove button for admins managing other devices.
@(private)
kai_member_row :: proc(s:^Session,o:^ka.Org_View,x:^Kai_Org_Lines,m:^Kai_Member_Line,k:int,is_admin:bool) {
    ctx:=s.gui.ctx
    // The roles an admin gives in the dropdown.
    ROLES :: [4]vcs.Role{.None,.Reader,.Writer,.Admin}
    roles:=ROLES
    index:=-1
    for r,i in roles {if r==m.role {index=i}}
    can_role:=is_admin && index>=0 && !(m.you && x.admins<=1)
    can_remove:=is_admin && !m.you
    ui.id_push(ctx,ui.id(ctx,"member",k))
    defer ui.id_pop(ctx)
    row_h:=max(ui.metric(ctx,"row"),f32(26))
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(row_h),gap=6,align_y=.Center,padding={KAI_ROW_PAD,0,KAI_ROW_PAD,0}}) {
        if !can_role && !can_remove {
            kai_row_names(ctx,m.name,m.rest,ui.tone(ctx,"text"))
            return
        }
        size:=ui.metric(ctx,"font_small")
        ui.text(ctx,m.name,{size=size,color=ui.tone(ctx,"text"),align_y=.Center,ellipsis=true},ui.GROW,ui.fixed(size+6))
        if can_role {
            selected:=index
            if ui.dropdown(ctx,ui.id(ctx,"role"),{list={"None","Reader","Writer","Admin"}},&selected,{width=78,height=24}) && selected>=0 && selected<len(roles) && selected!=index {
                kai_ask(s,"kai.member",`{{"org":%s,"member":%s,"role":%s}}`,kai_quote(org_hex(o.id)),kai_quote(m.key_hex),kai_quote(ka.role_text(roles[selected])))
            }
        } else {
            ui.label(ctx,m.rest,size,ui.tone(ctx,"text_faint"))
        }
        if can_remove {
            if ui.icon_button(ctx,ui.id(ctx,"remove"),ui.icon_user(u8(User_Icon.Trash)),24,"ghost","Remove member").clicked {
                kai_ask(s,"kai.member",`{{"org":%s,"member":%s,"remove":true}}`,kai_quote(org_hex(o.id)),kai_quote(m.key_hex))
            }
        } else {
            ui.spacer(ctx,24,24)
        }
    }
}

// A pending invite or token: what it is and Drop.
@(private)
kai_pending_row :: proc(s:^Session,line:^Kai_Pending_Line,k:int,method:string,o:^ka.Org_View) {
    ctx:=s.gui.ctx
    ui.id_push(ctx,ui.id(ctx,method,k))
    defer ui.id_pop(ctx)
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(max(ui.metric(ctx,"row"),26)),gap=6,align_y=.Center,padding={KAI_ROW_PAD,0,KAI_ROW_PAD,0}}) {
        kai_row_names(ctx,line.name,line.rest,ui.tone(ctx,"text"))
        if ui.icon_button(ctx,ui.id(ctx,"drop"),ui.icon_user(u8(User_Icon.Trash)),24,"ghost","Remove: it no longer works").clicked {
            kai_ask(s,method,`{{"org":%s,"remove":%s}}`,kai_quote(org_hex(o.id)),kai_quote(line.hex))
        }
    }
}

// An admin's invites: those nobody used yet, then the role, who it is for and
// Make invite; the invite made shows once with its clipboard button.
@(private)
kai_invite_build :: proc(s:^Session,o:^ka.Org_View,x:^Kai_Org_Lines) {
    ctx:=s.gui.ctx
    t:=s.kai.team
    f:=&t.fields
    ui.spacer(ctx,0,4)
    kai_head(ctx,"INVITES",len(x.invites))
    for &line,k in x.invites {kai_pending_row(s,&line,k,"kai.invite",o)}
    labels:=[]string{"Writer","Reader","Admin"}
    roles:=[]vcs.Role{.Writer,.Reader,.Admin}
    active:=0
    for r,i in roles {if f.role==r {active=i}}
    if pick:=kai_buttons(s,"kai_invite_role",labels,active=active);pick>=0 {f.role=roles[pick]}
    kai_field(ctx,"kai_invite_person",f.person[:],&f.person_length,"Who it is for (optional)")
    person:=kai_typed(f.person[:],f.person_length)
    role:=roles[active]
    if kai_buttons(s,"kai_invite",{"Make invite"},accent=0)==0 {
        // Asked here, not through kai.invite: only the invite this button asked goes to the clipboard.
        params,message:=kai_invite_params(o.id,role,person,0)
        params.copy=true
        if message=="" {message=kai_request_start(s,params,0)}
        if message!="" {notify(s,fmt.tprintf("Kai: %s",message))}
    }
    kai_secret_build(s,o,false)
}

// An admin's tokens, which a build machine or a tool gives the server with no
// device: those that hold, then what the next gives, what it is for and how
// long it holds; the token made shows once.
@(private)
kai_token_build :: proc(s:^Session,o:^ka.Org_View,x:^Kai_Org_Lines) {
    ctx:=s.gui.ctx
    t:=s.kai.team
    f:=&t.fields
    ui.spacer(ctx,0,4)
    kai_head(ctx,"TOKENS",len(x.tokens))
    for &line,k in x.tokens {kai_pending_row(s,&line,k,"kai.token",o)}
    names:=KAI_SCOPE_NAMES
    some:=false
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6}) {
        for name,i in names {
            if ui.button(ctx,ui.id(ctx,"kai_token_scope",i),{label=name,variant="toggle",active=f.token_scopes[i],width=-1,center=true,height=ui.metric(ctx,"control"),size=ui.metric(ctx,"font_small")}).clicked {f.token_scopes[i]=!f.token_scopes[i]}
            some||=f.token_scopes[i]
        }
    }
    kai_field(ctx,"kai_token_label",f.token_label[:],&f.token_label_length,"What it is for (optional)")
    days:=KAI_TOKEN_DAYS
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,align_y=.Center}) {
        f.token_days=clamp(f.token_days,0,len(days)-1)
        ui.dropdown(ctx,ui.id(ctx,"kai_token_days"),{list={"7 days","30 days","90 days","365 days"}},&f.token_days,{width=96,height=ui.metric(ctx,"control")})
        if kai_action(ctx,"kai_token","Make token","accent",some?"":"Pick what the token gives") {
            scopes:=make([dynamic]string,0,KAI_SCOPES,context.temp_allocator)
            for name,i in names {if f.token_scopes[i] {append(&scopes,kai_quote(name))}}
            kai_ask(s,"kai.token",`{{"org":%s,"scopes":[%s],"label":%s,"days":%d}}`,kai_quote(org_hex(o.id)),strings.join(scopes[:],",",context.temp_allocator),kai_quote(kai_typed(f.token_label[:],f.token_label_length)),days[f.token_days])
            f.token_label_length=0
        }
    }
    kai_secret_build(s,o,true)
}

// The invite or token made last, when it is of org o and of that kind: a
// read-only field that selects it whole, and a clipboard button that turns
// into a check when it copied.
@(private)
kai_secret_build :: proc(s:^Session,o:^ka.Org_View,token:bool) {
    ctx:=s.gui.ctx
    t:=s.kai.team
    if t.secret_length==0 || t.secret_org!=o.id || t.secret_token!=token {return}
    control:=ui.metric(ctx,"control")
    left:=KAI_COPIED_SHOW-time.tick_since(t.secret_copied_at)
    copied:=t.secret_copied && left>0
    if copied {ui.redraw_at(ctx,ctx.time+time.duration_seconds(left))}
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,align_y=.Center}) {
        ui.text_field(ctx,ui.id(ctx,token?"kai_token_text":"kai_invite_text"),t.secret[:],
                      &t.secret_length,{read_only=true,height=control,width=ui.grow(0,288)})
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

// An org's id as the kai.* methods take it.
@(private)
org_hex :: proc(id:vcs.Org_Id) -> string {
    buffer:=make([]u8,32,context.temp_allocator)
    hex:[32]u8
    copy(buffer,vcs.org_ref_name(id,&hex))
    return string(buffer)
}
