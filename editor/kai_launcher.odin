package editor

import "core:fmt"
import "core:strings"
import "core:sync"
import ka "mirai:cook/kai"
import "mirai:platform"
import "mirai:project"
import "mirai:std/base"
import "mirai:ui"

// Team detail owns its scroll area so the header and actions stay in view.
projects_team_build :: proc(s:^Session,width:f32) {
    p:=s.projects
    ctx:=s.gui.ctx
    if s.kai==nil {return}
    kai_team_open(s)
    t:=s.kai.team
    if t==nil {return}
    t.width=width
    if _,detail:=t.screen.(Kai_Team_Entry);detail {
        kai_team_build(s,true)
        return
    }
    if ui.scroll_area(ctx,ui.id(ctx,"projects_team_view"),&p.scroll,
       {width=ui.GROW,height=ui.GROW,direction=.Column,gap=2}) {
        kai_team_build(s,true)
    }
}

// Where pulls go, with Change.
@(private)
projects_location_build :: proc(s:^Session) {
    p,ctx:=s.projects,s.gui.ctx
    busy:=projects_opening(p) || p.next
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(LAUNCHER_ROW_HEIGHT),gap=12,align_y=.Center}) {
        location:=strings.trim_space(string(p.location[:p.location_length]))
        ui.icon(ctx,ui.icon_user(u8(User_Icon.Folder)),ui.tone(ctx,"text_muted"),16)
        launcher_identity(ctx,"Project download folder",projects_path_shown(p,location),
                          title_size=ui.metric(ctx,"font"))
        if launcher_button(ctx,ui.id(ctx,"projects_location"),{label="Change",variant="field",
           height=30,disabled=busy,tip=location}).clicked {
            if !platform.dialog_show(s.app.platform,{kind=.Open_Folder,tag=DIALOG_PROJECT_LOCATION}) {notify(s,"A file dialog is already open")}
        }
    }
}

// Pushes a local team-linked project to main from the Launcher, as a job.
kai_launcher_push :: proc(s:^Session,folder:string) {
    if message:=kai_job_start(s,{kind=.Push_Folder,folder=folder});message!="" {notify(s,message)}
}

KAI_SIGN_IN :: "Sign in to share and download projects."

// Where this device signs in: Account in the launcher, over an open project too.
kai_sign_in :: proc(s:^Session) {
    p:=s.projects
    if p==nil {return}
    if s.kai!=nil && s.kai.team!=nil {s.kai.team.account.mode=.Pair}
    projects_view_set(s,.Account)
    if !p.shown {projects_show(s)}
}

// Launcher notifications omit addresses, commit IDs and paths. Keep the full job reply for RPC.
@(private)
projects_transfer_notice :: proc(s:^Session,j:^Kai_Job) -> string {
    if s.projects==nil || !s.projects.shown {return ""}
    if j.kind!=.Clone && j.kind!=.Push_Folder && j.kind!=.Pull_Folder {return ""}
    switch sync.atomic_load(&j.state) {
    case .Done:
        if j.kind==.Clone {return fmt.tprintf("%s is ready to open",string(j.name[:j.name_length]))}
        if j.kind==.Push_Folder {
            p:=s.projects
            if i:=projects_find(p,string(j.folder[:j.folder_length]));i>=0 {
                owner:=base.text_get(p.rows[i].team_name[:])
                if owner!="" {return fmt.tprintf("Changes pushed to %s",owner)}
            }
            return "Changes pushed to Kai"
        }
        if j.conflicts>0 {
            return j.offline?"Offline. Open the project to resolve conflicts in your local copy.":
                             "Open the project to resolve conflicts in the downloaded changes."
        }
        if j.offline {return "Offline. Only previously downloaded changes are available."}
        return "Project is up to date"
    case .Failed:
        switch j.reason {
        case .Stale: return "Pull the latest changes before pushing."
        case .Offline: return "Can't reach Kai. Check your connection and try again."
        case .Signed_Out: return KAI_SIGN_IN
        case .Unauthorized: return "This device needs access. Contact the repository owner."
        case .Conflicts: return "Open the project to resolve conflicts before pushing."
        case .None,.Locked,.Other:
        }
    case .Idle,.Running,.Ended,.Cancelled:
    }
    return ""
}

// A local workspace can be outside the default download folder or have another name.
projects_repository_local :: proc(s:^Session,x:^ka.Repo_View) -> ^Projects_Row {
    p:=s.projects
    if p==nil || !x.linked {return nil}
    for &row in p.rows[:p.local_count] {
        if row.link.repo==x.id && !row.missing {return &row}
    }
    return nil
}

projects_team_rows :: proc(s:^Session,needle:string) -> (shown:bool) {
    if s.kai==nil || s.kai.team==nil {return}
    ctx,t:=s.gui.ctx,s.kai.team
    for &r,i in t.view.repositories {
        if !projects_unpulled(s,&r.repo) {continue}
        if needle!="" && !base.contains_fold(r.repo.name,needle) &&
           !base.contains_fold(r.owner,needle) {continue}
        shown=true
        ui.id_push(ctx,ui.id(ctx,"remote_repo",i))
        projects_repository_card(s,r.owner,&r.repo,r.offline)
        ui.id_pop(ctx)
    }
    return
}

@(private="file")
projects_unpulled :: proc(s:^Session,x:^ka.Repo_View) -> bool {
    return projects_repository_local(s,x)==nil || projects_pulling(s.kai.team,x)
}

// Whether the job pulls a repository into a folder, or failed or was cancelled at it.
@(private="file")
projects_pulling :: proc(t:^Kai_Team,x:^ka.Repo_View) -> bool {
    j:=&t.job
    return j.kind==.Clone && sync.atomic_load(&j.state)!=.Done && j.repo==x.id
}

// How many repositories this machine has not pulled.
projects_unpulled_count :: proc(s:^Session) -> int {
    if s.kai==nil || s.kai.team==nil {return 0}
    t:=s.kai.team
    n:=0
    for &r in t.view.repositories {
        if projects_unpulled(s,&r.repo) {n+=1}
    }
    return n
}

// Pull of a repository into the folder of the location, or Open once it is
// pulled there; disabled, it says why on hover.
kai_repo_pull_button :: proc(s:^Session,x:^ka.Repo_View,id:ui.Id,height:f32,cover:=false) {
    ctx:=s.gui.ctx
    if row:=projects_repository_local(s,x);row!=nil {
        folder:=base.text_get(row.path[:])
        if launcher_button(ctx,id,{label="Open",variant="field",height=height,
           tip=fmt.tprintf("Open %s",folder)}).clicked {
            if message:=projects_open(s,folder);message!="" {notify(s,message)}
        }
        return
    }
    folder:=kai_clone_folder(s,x.id,x.name)
    why:=""
    switch {
    case x.main_state==.Unpushed: why="This project hasn't been pushed yet"
    case folder=="": why="Choose a project folder in Settings"
    case kai_job_busy(&s.kai.team.job): why="Wait for the current transfer or cancel it"
    case s.projects!=nil && (projects_opening(s.projects) || s.projects.next): why="A project is opening"
    }
    tip:=why if why!="" else fmt.tprintf("Download to %s",folder)
    clicked:=false
    if cover {
        clicked=launcher_button(ctx,id,{label="Download",icon=.Import,height=height,variant="field",
            tip=tip,disabled=why!=""}).clicked
    } else {
        clicked=launcher_icon_button(ctx,id,.Import,"Download",size=height,tip=tip,disabled=why!="").clicked
    }
    if clicked {
        kai_ask(s,"kai.clone",`{{"repository":%s,"folder":%s}}`,kai_quote(ka.hex(x.id[:])),kai_quote(folder))
    }
}

// One remote project with its download progress and recovery actions.
@(private="file")
projects_repository_card :: proc(s:^Session,owner:string,x:^ka.Repo_View,offline:bool) {
    ctx,t:=s.gui.ctx,s.kai.team
    j:=&t.job
    pulling:=projects_pulling(t,x)
    running,failed:=pulling && kai_job_busy(j),pulling && !kai_job_busy(j)
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,padding={0,0,0,5}}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,aspect=1.7,radius=8,fill=LAUNCHER_CARD,
            stroke=LAUNCHER_LINE,stroke_width=1,align_x=.Center,align_y=.Center}) {
            if running {ui.icon(ctx,.Import,LAUNCHER_DIM,28)}
            else {kai_repo_pull_button(s,x,ui.id(ctx,"repository_pull"),32,cover=true)}
        }
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(29),align_y=.Center,padding={0,9,0,0}}) {
            projects_card_title(ctx,x.name)
        }
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(pulling?28:23),align_y=.Center,gap=7}) {
            if running {
                kai_progress_build(ctx,j,ui.grow(0,220))
                if launcher_button(ctx,ui.id(ctx,"repository_cancel"),{label="Cancel",variant="field",
                   height=28,size=12,tip="Keep the download so you can resume later"}).clicked {
                    kai_ask(s,"kai.cancel","{{}}")
                }
                return
            }
            if failed {
                what:=projects_transfer_notice(s,j)
                if what=="" {what=kai_job_text(j)}
                ui.label(ctx,what,12,ui.tone(ctx,"danger"),0,fade=true)
                if launcher_icon_button(ctx,ui.id(ctx,"repository_dismiss"),.Cross,what,size=26).clicked {
                    kai_ask(s,"kai.cancel","{{}}")
                }
            } else {
                if ui.box(ctx,{width=ui.FIT,height=ui.fixed(22),padding={3,0,3,0},gap=4,align_y=.Center}) {
                    projects_team_label(ctx,owner,LAUNCHER_BODY)
                }
                detail:=""
                if offline {detail="Offline"}
                else if x.main_state==.Unpushed {detail="Not pushed yet"}
                else if bytes,sized:=x.size.?;sized {detail=base.bytes_text(bytes)}
                projects_card_detail(ctx,detail,true)
            }
        }
    }
}

// Whether the job pushes or pulls the project of folder, no editor holding it.
kai_job_on_folder :: proc(s:^Session,folder:string) -> bool {
    if s.kai==nil || s.kai.team==nil {return false}
    j:=&s.kai.team.job
    return (j.kind==.Push_Folder || j.kind==.Pull_Folder) && kai_job_busy(j) && project.path_same(string(j.folder[:j.folder_length]),folder)
}
