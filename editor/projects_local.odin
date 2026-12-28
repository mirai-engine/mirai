package editor

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "mirai:cook/build"
import "mirai:cook/install"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/remote"
import "mirai:platform"
import "mirai:project"
import "mirai:std/base"
import "mirai:ui"

// What the launcher does to a project of this machine without a terminal: it
// takes the team's main into its Kai workspace (Pull), removes what its
// builds left, and moves its folder to the Trash once a snapshot keeps its
// working copy in the store. The right-click menu of a row reaches each.

// Takes the team's main into the workspace at folder, as a job: a pull, which
// says what it did.
projects_pull :: proc(s:^Session,folder:string) {
    if message:=kai_job_start(s,{kind=.Pull_Folder,folder=folder});message!="" {notify(s,message)}
}

// Why the launcher may not change the folder of a project: being opened,
// open in this editor, or no folder. "" when it may.
@(private)
projects_busy_refusal :: proc(s:^Session,folder:string) -> string {
    p:=s.projects
    if folder=="" || !os.is_dir(folder) {return fmt.tprintf("%s is not a folder",folder)}
    if projects_opening(p) || p.next {return "A project is being opened: wait for it or cancel it"}
    if s.has_project && !p.launcher && project.path_same(s.project_root,folder) {return "This project is open in this editor: open another one first"}
    return ""
}

// Why the folder of a project may not be removed: busy (projects_busy_refusal),
// the engine, inside it or holding it, the home of the user, the folder of the
// store, or no project. "" when it may.
@(private)
projects_remove_refusal :: proc(s:^Session,folder:string) -> string {
    if refusal:=projects_busy_refusal(s,folder);refusal!="" {return refusal}
    within :: proc(inner,outer:string) -> bool {
        if inner=="" || outer=="" {return false}
        return project.path_same(inner,outer) || (len(inner)>len(outer) && (inner[len(outer)]=='/' || inner[len(outer)]=='\\') && project.path_same(inner[:len(outer)],outer))
    }
    engine:=s.engine_root!="" ? project.path_absolute(s.engine_root,context.temp_allocator) : ""
    if within(engine,folder) {return "This folder holds the engine: it is not removed from here"}
    if within(folder,engine) {return "This project is part of the engine's repository: it is not removed from here"}
    if home,e:=os.user_home_dir(context.temp_allocator);e==nil && within(home,folder) {return "This folder is the home of the user"}
    if s.store.root!="" && within(project.path_absolute(s.store.root,context.temp_allocator),folder) {return "This folder holds the Kai store of this machine"}
    if !os.is_file(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator)) && !ka.project_exists(folder) {return fmt.tprintf("%s is not a Mirai project: it has no %s",folder,project.PROJECT_FILE)}
    return ""
}

// Removes what the builds of the project at folder left (build.cache_clean),
// its Kai workspace and its files staying: "" or why not.
projects_cache_clean :: proc(s:^Session,folder:string) -> string {
    absolute:=project.path_absolute(folder,context.temp_allocator)
    if refusal:=projects_busy_refusal(s,absolute);refusal!="" {return refusal}
    if _,e:=build.cache_clean(absolute);e!=nil {return fmt.tprintf("The build cache of %s could not be removed: %v",absolute,e)}
    return ""
}

// The opening that failed has its errors cleared and starts again.
@(private)
projects_retry :: proc(s:^Session,folder:string,steps:[]install.Step={}) {
    projects_error_clear(s.projects)
    if message:=projects_open(s,folder,steps);message!="" {notify(s,message)}
}

// If an opening error names a file inside plugins/<name>/ of a git source
// listed in folder's project.mirai, returns that plugin name; "" otherwise.
@(private)
projects_error_plugin :: proc(folder,text:string) -> string {
    if folder=="" || text=="" {return ""}
    m,e:=project.manifest_read(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator))
    if e.code!=.None {return ""}
    normalized,_:=strings.replace_all(text,"\\","/",context.temp_allocator)
    for &source in m.sources {
        name:=base.text_get(source.name[:])
        if name=="" {continue}
        if strings.contains(normalized,fmt.tprintf("/plugins/%s/",name)) {
            return strings.clone(name,context.temp_allocator)
        }
    }
    return ""
}

// Updates the git plugin whose file failed to build and opens the project again.
projects_retry_plugin :: proc(s:^Session) {
    p:=s.projects
    folder:=strings.clone(base.text_get(p.failed_opening[:]),context.temp_allocator)
    plugin:=strings.clone(base.text_get(p.error_plugin[:]),context.temp_allocator)
    if folder=="" || plugin=="" {return}
    steps:=[1]install.Step{{kind=.Update,text=plugin}}
    projects_retry(s,folder,steps[:])
}

// Cleans the build cache of the project whose opening failed and opens it again.
projects_retry_clean :: proc(s:^Session) {
    p:=s.projects
    folder:=strings.clone(base.text_get(p.failed_opening[:]),context.temp_allocator)
    if message:=projects_cache_clean(s,folder);message!="" {
        notify(s,message)
        return
    }
    projects_retry(s,folder)
}

// Asks to confirm the removal of the local copy at folder; a Kai workspace is
// snapshotted first, so the confirmation says what no team has of it.
projects_remove_ask :: proc(s:^Session,folder:string) {
    p:=s.projects
    absolute:=project.path_absolute(folder,context.temp_allocator)
    if refusal:=projects_remove_refusal(s,absolute);refusal!="" {
        notify(s,refusal)
        return
    }
    removal:Projects_Removal
    if ka.project_exists(absolute) {
        aside,why,ok:=projects_set_aside(s,absolute)
        if !ok {
            notify(s,why)
            return
        }
        removal.kai,removal.unpushed=true,aside.unpushed
    }
    base.text_set(removal.folder[:],absolute)
    p.removing=removal
}

// Snapshots the Kai workspace at folder (ka.project_set_aside): why not when ok is false.
@(private)
projects_set_aside :: proc(s:^Session,folder:string) -> (aside:ka.Set_Aside,why:string,ok:bool) {
    if s.store.root=="" {return {},"This project is a Kai workspace and the editor has no store to snapshot it in: it stays",false}
    t,_:=kai_team_of(s)
    e:vcs.Error
    aside,e=ka.project_set_aside(&s.store,t,folder,kai_types(s))
    if e!=.None {
        reason:=vcs.error_text(e)
        if t!=nil && t.why!="" {reason=t.why}
        return aside,fmt.tprintf("Kai could not snapshot %s, so it stays: %s",folder,reason),false
    }
    return aside,"",true
}

// Moves the local copy at folder to the Trash after a snapshot keeps its
// working copy in the store, drops the link of a last workspace to its team's
// repository, so All projects offers to pull it again, and removes it from
// the recent projects: "" or why nothing was removed.
projects_remove_local :: proc(s:^Session,folder:string) -> string {
    p:=s.projects
    absolute:=project.path_absolute(folder,context.temp_allocator)
    if refusal:=projects_remove_refusal(s,absolute);refusal!="" {return refusal}
    aside:ka.Set_Aside
    kai:=ka.project_exists(absolute)
    if kai {
        why:string
        ok:bool
        if aside,why,ok=projects_set_aside(s,absolute);!ok {return why}
    }
    if !platform.trash(absolute) {return fmt.tprintf("%s could not be moved to the Trash: nothing was removed",absolute)}
    if kai && aside.linked && aside.alone {
        if t,_:=kai_team_of(s);t!=nil {
            if e:=remote.machine_unlink(t,aside.repo);e!=.None {notify(s,fmt.tprintf("Kai: %s",t.why!=""?t.why:vcs.error_text(e)))}
        }
    }
    for i:=project.recent_count(&p.recent)-1;i>=0;i-=1 {
        if project.path_same(base.text_get(p.recent.projects[i].path[:]),absolute) {project.recent_remove(&p.recent,i)}
    }
    projects_recent_save(s)
    if removal,ok:=&p.removing.?;ok && project.path_same(base.text_get(removal.folder[:]),absolute) {p.removing=nil}
    if project.path_same(base.text_get(p.failed_opening[:]),absolute) {projects_error_clear(p)}
    if s.kai!=nil && s.kai.team!=nil {kai_team_read(s)}
    projects_rows_read(s)
    return ""
}

@(private)
projects_menu_id :: proc(s:^Session) -> ui.Id {return shell_id(s.gui,"projects_row_menu")}

// Opens the right-click menu of the row of folder at the pointer.
@(private)
projects_menu_open :: proc(s:^Session,folder:string) {
    ctx:=s.gui.ctx
    base.text_set(s.projects.menu[:],folder)
    ui.popup_open(ctx,projects_menu_id(s),{ctx.pointer.x,ctx.pointer.y,0,0})
}

// The right-click menu of a row: Open, Pull main, Clean build cache and
// Remove local copy, or Remove from list for a folder that is gone.
projects_row_menu :: proc(s:^Session) {
    p:=s.projects
    ctx:=s.gui.ctx
    popup:=projects_menu_id(s)
    if !ui.popup_is_open(ctx,popup) {return}
    index:=projects_find(p,base.text_get(p.menu[:]))
    if index<0 {
        ui.popup_close(ctx,popup)
        return
    }
    busy:=projects_opening(p) || p.next
    row:=p.rows[index]
    folder:=strings.clone(base.text_get(row.path[:]),context.temp_allocator)
    if ui.popup(ctx,popup,{width=284}) {
        ui.id_push(ctx,popup)
        defer ui.id_pop(ctx)
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,padding=ui.padding_all(8),
           gap=6}) {
            ui.text(ctx,projects_path_shown(p,folder),
                    ui.prose(ctx,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_body")))
            if !row.missing && (row.kai[0]!=0 || row.has_size) {
                if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,align_y=.Center}) {
                    small,muted:=ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted")
                    if row.kai[0]!=0 {
                        ui.icon(ctx,ui.icon_user(u8(User_Icon.Branch)),muted,14)
                        branch:=base.text_get(p.rows[index].kai[:])
                        ui.label(ctx,kai_hex_id(branch)?"No branch":branch,small,muted,0,fade=true)
                    } else {ui.spacer(ctx)}
                    if row.has_size {ui.label(ctx,base.text_get(p.rows[index].size[:]),small,muted)}
                }
            }
            if text,tone,tip:=kai_sync_text(row.sync,base.text_get(row.branch[:]),row.main_here);text!="" {
                kai_chip(ctx,ui.id(ctx,"project_sync",index),text,tone,tip=tip,bare=true)
            }
        }
        ui.menu_separator(ctx)
        if !row.missing && ui.menu_item(ctx,ui.id(ctx,"open"),"Open",{icon=.Play,disabled=busy}) {
            if message:=projects_open(s,folder);message!="" {notify(s,message)}
        }
        if !row.missing && row.kai[0]!=0 && row.sync==.Unlinked &&
            ui.menu_item(ctx,ui.id(ctx,"share"),"Push to Kai…",
                {icon=ui.icon_user(u8(User_Icon.Up)),disabled=busy}) {
            base.text_set(p.sharing[:],folder)
        }
        if !row.missing && ui.menu_item(ctx,ui.id(ctx,"clean"),"Clean build cache",{icon=.Refresh,disabled=busy}) {
            if message:=projects_cache_clean(s,folder);message!="" {notify(s,message)} else {notify(s,fmt.tprintf("The build cache of %s was removed: its next opening builds it again",base.text_get(row.name[:])))}
        }
        ui.menu_separator(ctx)
        if row.missing {
            if row.recent_index>=0 && ui.menu_item(ctx,ui.id(ctx,"forget"),"Remove from list",{icon=.Cross,danger=true}) {
                project.recent_remove(&p.recent,row.recent_index)
                projects_recent_save(s)
                projects_rows_read(s)
            }
        } else if ui.menu_item(ctx,ui.id(ctx,"remove"),"Remove local copy",{icon=ui.icon_user(u8(User_Icon.Trash)),danger=true,disabled=busy}) {projects_remove_ask(s,folder)}
    }
}

// The confirmation of Remove local copy: the folder, what Kai kept of it and
// what no team has.
projects_remove_build :: proc(s:^Session) {
    p:=s.projects
    g:=s.gui
    ctx:=g.ctx
    removal,asked:=&p.removing.(Projects_Removal)
    if !asked {return}
    folder:=base.text_get(removal.folder[:])
    closed:=false
    defer if closed {p.removing=nil}
    if ui.modal(ctx,shell_id(g,"projects_remove"),{width=440,padding=16,gap=12,close=&closed}) {
        name:=filepath.base(folder)
        ui.label(ctx,fmt.tprintf("Remove the local copy of %s?",name),ui.metric(ctx,"font_heading"),ui.tone(ctx,"text"),0,font=ui.FONT_SEMIBOLD)
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=8,padding={8,6,8,6},align_y=.Center,fill=ui.tone(ctx,"well"),radius=6}) {
            ui.icon(ctx,ui.icon_user(u8(User_Icon.Folder)),ui.tone(ctx,"text_muted"),14)
            ui.text(ctx,folder,ui.prose(ctx,ui.metric(ctx,"font_small"),ui.tone(ctx,"text")))
        }
        prose:=ui.prose(ctx,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted"))
        move :: "The project folder will move to the Trash."
        what:=removal.kai?move+" Kai saved a local copy of your changes.":move
        ui.text(ctx,what,prose)
        if removal.unpushed {
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,padding={8,6,8,6},fill=ui.tone(ctx,"danger_surface"),stroke=ui.tone(ctx,"danger_stroke"),stroke_width=1,radius=6}) {
                ui.text(ctx,"Some changes are only on this device. Push them first to share "+
                        "them with your team.",ui.prose(ctx,ui.metric(ctx,"font_small"),
                        ui.tone(ctx,"text_body")))
            }
        }
        cancelled,confirmed:=launcher_modal_actions(ctx,shell_id(g,"projects_remove_cancel"),
                                                    shell_id(g,"projects_remove_confirm"),"Remove local copy")
        if cancelled {closed=true}
        if confirmed {
            there:=strings.clone(folder,context.temp_allocator)
            p.removing=nil
            if message:=projects_remove_local(s,there);message!="" {notify(s,message)} else {notify(s,fmt.tprintf("%s moved to the Trash",filepath.base(there)))}
        }
    }
}

projects_share_build :: proc(s:^Session) {
    p,ctx:=s.projects,s.gui.ctx
    folder:=base.text_get(p.sharing[:])
    if folder=="" {return}
    i:=projects_find(p,folder)
    if i<0 || p.rows[i].sync!=.Unlinked || s.kai==nil || s.kai.team==nil {
        p.sharing={}
        return
    }
    closed:=false
    defer if closed {p.sharing={}}
    if ui.modal(ctx,shell_id(s.gui,"projects_share"),{width=420,padding=16,gap=12,close=&closed}) {
        t:=s.kai.team
        name:=base.text_get(p.rows[i].name[:])
        text:[256]u8
        ui.label(ctx,fmt.bprintf(text[:],"Push %s to Kai?",name),ui.metric(ctx,"font_heading"),
            ui.tone(ctx,"text"),0,font=ui.FONT_SEMIBOLD,fade=true)
        signed:=t.machine.user_id!={}
        kai_line(ctx,signed?"Create a private personal repository and push the current branch.":
            "Sign in to Kai before sharing this project.")
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,align_x=.End}) {
            if launcher_button(ctx,shell_id(s.gui,"share_cancel"),{label="Cancel",variant="field"}).clicked {
                closed=true
            }
            label:[vcs.NAME_MAX+16]u8
            if launcher_button(ctx,shell_id(s.gui,"share_push"),{variant="accent",
                disabled=kai_job_busy(&t.job),
                label=signed?fmt.bprintf(label[:],"Push to @%s",t.machine.handle):"Sign in"}).clicked {
                if signed {kai_launcher_push(s,folder)} else {projects_view_set(s,.Account)}
                closed=true
            }
        }
    }
}
