package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import ka "mirai:cook/kai"
import "mirai:platform"
import "mirai:project"
import "mirai:std/base"
import "mirai:ui"

// The org side of the projects screen. All projects lists, after the projects
// of this machine, the repositories of its orgs it has not pulled, one section
// per org with its server's status; each is pulled into a folder of the
// location with one click (kai.clone, a job), its row showing how
// far the pull is, how fast and what is left; once pulled it joins Local
// without opening automatically. Team shows the Kai tab's Team
// view in place of the list, so a machine with no project names itself, joins
// its org with an invite or makes one.

// Team replaces the project list.
projects_team_build :: proc(s:^Session,width:f32) {
    p:=s.projects
    ctx:=s.gui.ctx
    if s.kai==nil {return}
    kai_team_open(s)
    t:=s.kai.team
    if t==nil {return}
    t.width=width
    if ui.scroll_area(ctx,ui.id(ctx,"projects_team_view"),&p.scroll,{width=ui.GROW,height=ui.GROW,direction=.Column,gap=2}) {kai_team_build(s,true)}
}

// Where pulls go, with Change.
@(private)
projects_location_build :: proc(s:^Session) {
    p:=s.projects
    ctx:=s.gui.ctx
    busy:=projects_opening(p) || p.next
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(52),gap=12,align_y=.Center}) {
        location:=strings.trim_space(string(p.location[:p.location_length]))
        ui.icon(ctx,ui.icon_user(u8(User_Icon.Folder)),ui.tone(ctx,"text_muted"),16)
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=2}) {
            ui.label(ctx,"Team project folder",ui.metric(ctx,"font"))
            ui.label(ctx,projects_path_shown(p,location),ui.metric(ctx,"font_small"),
                     ui.tone(ctx,"text_muted"),0,fade=true)
        }
        if ui.button(ctx,ui.id(ctx,"projects_location"),{label="Change",variant="field",
           height=30,disabled=busy,tip=location}).clicked {
            if !platform.dialog_show(s.app.platform,{kind=.Open_Folder,tag=DIALOG_PROJECT_LOCATION}) {notify(s,"A file dialog is already open")}
        }
    }
}

// Publishes a local org-linked project to main from the Launcher, as a job.
kai_launcher_publish :: proc(s:^Session,folder:string) {
    if message:=kai_job_start(s,{kind=.Publish_Folder,folder=folder});message!="" {notify(s,message)}
}

// Launcher notifications omit addresses, change IDs and paths. Keep the full job reply for RPC.
@(private)
projects_transfer_notice :: proc(s:^Session,j:^Kai_Job) -> string {
    if s.projects==nil || !s.projects.shown {return ""}
    if j.kind!=.Clone && j.kind!=.Publish_Folder && j.kind!=.Pull_Folder {return ""}
    switch sync.atomic_load(&j.state) {
    case .Done:
        if j.kind==.Clone {return fmt.tprintf("%s is ready to open",string(j.name[:j.name_length]))}
        if j.kind==.Publish_Folder {return "Changes published to the team"}
        if j.conflicts>0 {
            return j.offline?"Offline. Open the project to resolve conflicts in your local copy.":
                             "Open the project to resolve conflicts in the downloaded changes."
        }
        if j.offline {return "Offline. Only previously downloaded changes are available."}
        return "Project is up to date"
    case .Failed:
        switch j.reason {
        case .Stale: return "Pull the latest team changes before publishing."
        case .Offline: return "Can't reach the team. Check your connection and try again."
        case .Unauthorized: return "This device needs access. Contact a team administrator."
        case .Conflicts: return "Open the project to resolve conflicts before publishing."
        case .None,.Locked,.Other:
        }
    case .Idle,.Running,.Ended,.Cancelled:
    }
    return ""
}

// The repositories of each org this machine has not pulled, grouped into one
// section per org with its server's status under LOCAL in All projects; one
// pulling stays while it pulls.
projects_org_rows :: proc(s:^Session,busy:bool,needle:string) -> (shown:bool) {
    if s.kai==nil || s.kai.team==nil {return}
    ctx:=s.gui.ctx
    t:=s.kai.team
    for &o,oi in t.view.orgs {
        head:=false
        for &x,ri in o.repos {
            if !projects_unpulled(t,&o,&x) {continue}
            if needle!="" && !base.contains_fold(x.name,needle) &&
               !base.contains_fold(o.name,needle) {continue}
            if !head {
                head,shown=true,true
                if ui.box(ctx,{width=ui.GROW,height=ui.fixed(30),gap=8,align_y=.End,padding={4,0,4,2}}) {
                    ui.label(ctx,o.name,ui.metric(ctx,"font_heading"),ui.tone(ctx,"text"),
                             0,font=ui.FONT_SEMIBOLD,fade=true)
                    if t.view.servers[oi].state==.Offline {
                        kai_chip(ctx,ui.id(ctx,"org_server",oi),"Offline","danger",
                                 tip=t.view.lines[oi].offline,bare=true)
                    }
                }
            }
            ui.id_push(ctx,ui.id(ctx,"org_repo",oi*1024+ri))
            projects_repository_row(s,&o,&x,busy)
            ui.id_pop(ctx)
        }
    }
    return
}

// Whether a repository of an org is not on this machine: no workspace of it, or one being pulled.
@(private="file")
projects_unpulled :: proc(t:^Kai_Team,o:^ka.Org_View,x:^ka.Repo_View) -> bool {
    return !x.linked || projects_pulling(t,o,x)
}

// Whether the job pulls a repository into a folder, or failed or was cancelled at it.
@(private="file")
projects_pulling :: proc(t:^Kai_Team,o:^ka.Org_View,x:^ka.Repo_View) -> bool {
    j:=&t.job
    return j.kind==.Clone && sync.atomic_load(&j.state)!=.Done && j.org==o.id && j.repo==x.id
}

// How many repositories of the orgs this machine has not pulled.
projects_unpulled_count :: proc(s:^Session) -> int {
    if s.kai==nil || s.kai.team==nil {return 0}
    t:=s.kai.team
    n:=0
    for r in t.view.repositories {
        o:=&t.view.orgs[r.org]
        if projects_unpulled(t,o,&o.repos[r.repo]) {n+=1}
    }
    return n
}

// Pull of a repository into the folder of the location, or Open once it is
// pulled there; disabled, it says why on hover.
kai_repo_pull_button :: proc(s:^Session,o:^ka.Org_View,x:^ka.Repo_View,id:ui.Id,height:f32) {
    ctx:=s.gui.ctx
    folder:=kai_clone_folder(s,o.id,x.id,x.name)
    pulled:=folder!="" && x.linked && os.is_file(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator))
    why:=""
    switch {
    case pulled:
    case x.main_state==.Unpublished: why="This project hasn't been published yet"
    case folder=="": why="Choose a team project folder in Settings"
    case kai_job_busy(&s.kai.team.job): why="Wait for the current transfer or cancel it"
    case s.projects!=nil && (projects_opening(s.projects) || s.projects.next): why="A project is opening"
    }
    tip:=why
    if why=="" {tip=fmt.tprintf("%s %s",pulled?"Open":"Download to",folder)}
    if ui.button(ctx,id,{label=pulled?"Open":"Download",variant="field",
       width=90,height=height,center=true,disabled=why!="",tip=tip}).clicked {
        if pulled {
            if message:=projects_open(s,folder);message!="" {notify(s,message)}
        } else {
            kai_ask(s,"kai.clone",`{{"org":%s,"repository":%s,"folder":%s}}`,kai_quote(org_hex(o.id)),kai_quote(x.name),kai_quote(folder))
        }
    }
}

// One team project with its download progress and recovery actions.
@(private="file")
projects_repository_row :: proc(s:^Session,o:^ka.Org_View,x:^ka.Repo_View,busy:bool) {
    ctx:=s.gui.ctx
    t:=s.kai.team
    j:=&t.job
    pulling:=projects_pulling(t,o,x)
    running:=pulling && kai_job_busy(j)
    failed:=pulling && !running
    fill,stroke:ui.Color
    if pulling {fill,stroke=ui.tone(ctx,"accent_soft"),ui.tone(ctx,"accent")}
    size:=ui.metric(ctx,"font_small")
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(PROJECTS_ROW),gap=12,padding={10,0,10,0},align_y=.Center,fill=fill,stroke=stroke,stroke_width=1,radius=8}) {
        projects_tile(ctx,x.name,PROJECTS_TILE,false)
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=3}) {
            ui.label(ctx,x.name,ui.metric(ctx,"font_heading"),ui.tone(ctx,"text"),
                     0,font=ui.FONT_SEMIBOLD,fade=true)
            what:="Team project"
            if x.main_state==.Unpublished {what="Not published yet"}
            tone:="text_muted"
            if failed {
                what,tone=projects_transfer_notice(s,j),j.state==.Failed?"danger":"text_muted"
                if what=="" {what=kai_job_text(j)}
            }
            ui.text(ctx,what,{size=size,color=ui.tone(ctx,tone),align_y=.Center,ellipsis=true},ui.GROW,ui.fixed(size+6))
        }
        switch {
        case running:
            kai_progress_build(ctx,j,ui.fixed(240))
            if ui.button(ctx,ui.id(ctx,"repository_cancel"),{label="Cancel",variant="field",
               height=28,size=size,tip="Keep the download so you can resume later"}).clicked {
                kai_ask(s,"kai.cancel","{{}}")
            }
        case failed:
            if ui.button(ctx,ui.id(ctx,"repository_dismiss"),{label="Dismiss",variant="ghost",height=28,size=size}).clicked {kai_ask(s,"kai.cancel","{{}}")}
            kai_repo_pull_button(s,o,x,ui.id(ctx,"repository_pull"),30)
        case:
            if bytes,sized:=x.size.?;sized {
                if ui.box(ctx,{width=ui.fixed(64),height=ui.FIT,align_x=.End}) {ui.label(ctx,base.bytes_text(bytes),size,ui.tone(ctx,"text_faint"))}
            }
            kai_repo_pull_button(s,o,x,ui.id(ctx,"repository_pull"),30)
        }
    }
}

// Whether the job publishes or pulls the project of folder, no editor holding it.
kai_job_on_folder :: proc(s:^Session,folder:string) -> bool {
    if s.kai==nil || s.kai.team==nil {return false}
    j:=&s.kai.team.job
    return (j.kind==.Publish_Folder || j.kind==.Pull_Folder) && kai_job_busy(j) && project.path_same(string(j.folder[:j.folder_length]),folder)
}
