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
// of this machine, the repositories of its orgs it has not pulled, each pulled
// into a folder of the location with one click (kai.clone, a job) and opened,
// with how far its pull is and its speed. Team and pairing shows the Kai
// tab's Team view in place of the list, so a machine with no project names
// itself, joins its org with an invite or makes one.

// Team, in place of the list: where pulls go, then the Team view.
projects_team_build :: proc(s:^Session,width:f32) {
    p:=s.projects
    ctx:=s.gui.ctx
    if s.kai==nil {return}
    kai_team_open(s)
    t:=s.kai.team
    if t==nil {return}
    t.width=width
    busy:=projects_opening(p) || p.next
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(28),gap=8,align_y=.Center}) {
        location:=strings.trim_space(string(p.location[:p.location_length]))
        ui.icon(ctx,ui.icon_user(u8(User_Icon.Folder)),ui.tone(ctx,"text_faint"),13)
        text:=fmt.tprintf("Pulls go to %s",projects_path_shown(p,location))
        size:=ui.metric(ctx,"font_small")
        ui.label(ctx,text,size,ui.tone(ctx,"text_muted"),min(ui.text_width(&ctx.font,text,size)+2,max(width-120,40)),fade=true)
        if ui.button(ctx,ui.id(ctx,"projects_location"),{label="Change",variant="ghost",height=24,size=ui.metric(ctx,"font_small"),disabled=busy}).clicked {
            if !platform.dialog_show(s.app.platform,{kind=.Open_Folder,tag=DIALOG_PROJECT_LOCATION}) {notify(s,"A file dialog is already open")}
        }
    }
    if ui.scroll_area(ctx,ui.id(ctx,"projects_team_view"),&p.scroll,{width=ui.GROW,height=ui.GROW,direction=.Column,gap=2}) {kai_team_build(s,true)}
}

// Publishes a local org-linked project to main from the Launcher, as a job.
kai_launcher_publish :: proc(s:^Session,folder:string) {
    if message:=kai_job_start(s,{kind=.Publish_Folder,folder=folder});message!="" {notify(s,message)}
}

// The repositories of each org this machine has not pulled, grouped into one
// section per org under LOCAL in All projects; one pulling stays while it pulls.
projects_org_rows :: proc(s:^Session,busy:bool,needle:string) {
    if s.kai==nil || s.kai.team==nil {return}
    ctx:=s.gui.ctx
    t:=s.kai.team
    for &o,oi in t.view.orgs {
        head:=false
        for &x,ri in o.repos {
            if !projects_unpulled(t,&o,&x) {continue}
            if needle!="" && !strings.contains(strings.to_lower(x.name,context.temp_allocator),needle) && !strings.contains(strings.to_lower(o.name,context.temp_allocator),needle) {continue}
            if !head {
                head=true
                title:=t.view.lines[oi].title if oi<len(t.view.lines) && t.view.lines[oi].title!="" else o.name
                projects_section_head(ctx,title)
            }
            ui.id_push(ctx,ui.id(ctx,"org_repo",oi*1024+ri))
            r:=Kai_Repository{org=oi,repo=ri}
            projects_repository_row(s,&r,busy)
            ui.id_pop(ctx)
        }
    }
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

// A repository: its tile, name and org, what main is, and Pull, or how its
// pull goes.
@(private="file")
projects_repository_row :: proc(s:^Session,r:^Kai_Repository,busy:bool) {
    ctx:=s.gui.ctx
    t:=s.kai.team
    o:=&t.view.orgs[r.org]
    x:=&o.repos[r.repo]
    j:=&t.job
    pulling:=projects_pulling(t,o,x)
    running:=pulling && kai_job_busy(j)
    failed:=pulling && !running
    folder:=kai_clone_folder(s,o.id,x.id,x.name)
    pulled:=folder!="" && x.linked && os.is_file(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator))
    fill,stroke:ui.Color
    if pulling {fill,stroke=ui.tone(ctx,"accent_soft"),ui.tone(ctx,"accent")}
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(PROJECTS_ROW),gap=12,padding={10,0,10,0},align_y=.Center,fill=fill,stroke=stroke,stroke_width=1,radius=8}) {
        projects_tile(ctx,x.name,PROJECTS_TILE,false)
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=3}) {
            ui.label(ctx,x.name,ui.metric(ctx,"font"),ui.tone(ctx,"text"),0,font=ui.FONT_SEMIBOLD)
            kind:=x.public?"public":"org only"
            what:=""
            size,sized:=x.size.?
            switch {
            case failed: what=fmt.tprintf("%s · %s",kind,kai_job_text(j))
            case running:
                rate:=kai_job_rate(j)
                if sized && size>0 {
                    what=fmt.tprintf("%s · %s / %s pulled",kind,base.bytes_text(rate.bytes),base.bytes_text(size))
                } else {
                    what=fmt.tprintf("%s · %s pulled",kind,base.bytes_text(rate.bytes))
                }
                if rate.bytes_per_second>0 {what=fmt.tprintf("%s · %s/s",what,base.bytes_text(i64(rate.bytes_per_second)))}
                if rate.eta_seconds>0 {what=fmt.tprintf("%s · %ds left",what,int(rate.eta_seconds+0.5))}
            case x.main_state==.Unpublished: what=fmt.tprintf("%s · not published yet",kind)
            case x.main=="": what=fmt.tprintf("%s · main is on the server, Pull takes it",kind)
            case: what=fmt.tprintf("%s · main %s",kind,x.main[:min(len(x.main),8)])
            }
            ui.label(ctx,what,ui.metric(ctx,"font_small"),failed && j.state==.Failed?ui.tone(ctx,"danger"):ui.tone(ctx,"text_faint"),0,fade=true)
        }
        if running {
            pulse_dot(ctx,MARK_ARM,true)
            ui.label(ctx,"Pulling",ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted"))
            if ui.button(ctx,ui.id(ctx,"repository_cancel"),{label="Cancel",variant="field",height=28,size=ui.metric(ctx,"font_small")}).clicked {kai_ask(s,"kai.cancel","{{}}")}
            return
        }
        if failed && ui.button(ctx,ui.id(ctx,"repository_dismiss"),{label="Dismiss",variant="ghost",height=28,size=ui.metric(ctx,"font_small")}).clicked {kai_ask(s,"kai.cancel","{{}}")}
        if size,sized:=x.size.?;sized {
            if ui.box(ctx,{width=ui.fixed(64),height=ui.FIT,align_x=.End}) {
                ui.label(ctx,base.bytes_text(size),ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))
            }
        }
        another:=kai_job_busy(j) // one job at a time
        if ui.button(ctx,ui.id(ctx,"repository_pull"),{label=pulled?"Open":"Pull",variant="accent",width=72,height=30,center=true,disabled=busy || another || x.main_state==.Unpublished}).clicked {
            if pulled {
                if message:=projects_open(s,folder);message!="" {notify(s,message)}
            } else {
                kai_ask(s,"kai.clone",`{{"org":%s,"repository":%s,"folder":%s}}`,kai_quote(org_hex(o.id)),kai_quote(x.name),kai_quote(folder))
            }
        }
    }
}
