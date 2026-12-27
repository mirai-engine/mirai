package editor

import "core:fmt"
import "core:mem"
import "core:strings"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:ui"

// The Kai tab of the left panel, in two views. Changes: how the team's server
// and the working copy stand against main, the working commit with its
// description, the actions in the order of the flow (Commit on this machine,
// which the editor then backs up on the server by itself, Push,
// Pull), the job with the server, what the commit changed with each file's check of
// whether Commit takes it and its lock in the team, a file in conflict
// unfolded into its fields with the side each takes, the branches (the
// workspace's, the team's and the newest commit of each other machine) and the
// log. Undo takes back the newest operation and Redo does it again; a click
// on a commit of the log shows the files it changed, each of which opens what
// the commit did to it (kai_detail.odin), and its button, or a click on a
// shared branch or a commit, switches to a new commit on it; a commit whose
// files stay on the team's server is marked on demand, and a switch to it
// brings them first. Team is the machine's
// (kai_team_panel.odin). It draws what kai_read and kai_team_read left: a
// frame reads nothing of the repository. A project with no workspace uses no
// version control, and the tab offers Enable Kai (kai.init).

KAI_HEAD :: 22
KAI_ROW_PAD :: 4
KAI_LOCK_SIDE :: 18 // of the lock of a file's row

kai_panel_build :: proc(s:^Session) {
    ctx:=s.gui.ctx
    w:=kai_workspace(s)
    held:=w==nil && kai_job_holds_project(s)
    if !held && (w==nil || s.kai.state.tab!=.Team && !s.kai.state.detail.open) {release_panel(s)}
    if w==nil && !held {
        if s.kai!=nil && s.kai.error==.Missing {
            kai_line(ctx,"This project does not use version control.")
            if ui.button(ctx,ui.id(ctx,"kai_enable"),{label="Enable Kai",variant="accent",width=-1,center=true}).clicked {kai_ask(s,"kai.init","{{}}")}
            return
        }
        if s.kai!=nil && s.kai.error==.Other_Store {
            kai_line(ctx,"This project's Kai workspace belongs to another store.")
            if ui.button(ctx,ui.id(ctx,"kai_reset"),{label="Start fresh history",variant="accent",width=-1,center=true}).clicked {kai_ask(s,"kai.init",`{{"reset":true}}`)}
            return
        }
        kai_line(ctx,kai_missing(s))
        return
    }
    st:=s.kai.state
    v:=&st.view
    kai_tabs_build(s)
    t:=s.kai.team
    if st.tab==.Team {
        if t==nil {return}
        if ui.scroll_area(ctx,ui.id(ctx,"kai_team_scroll"),&t.scroll,{width=ui.GROW,height=ui.GROW,direction=.Column,gap=4}) {kai_team_build(s,false)}
        return
    }
    // The job writes the workspace until it ends: the view comes back with it.
    if held {
        kai_job_build(s,true)
        return
    }
    if st.detail.open {
        kai_detail_build(s)
        return
    }
    kai_status_build(s)
    typed:=kai_typed(st.description[:],st.description_length)
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(ui.metric(ctx,"control")),gap=6,align_y=.Center}) {
        ui.icon(ctx,ui.icon_user(u8(User_Icon.Branch)),ui.tone(ctx,"text_muted"),14)
        // The id takes the room the buttons leave: a spacer beside it would halve that room.
        ui.label(ctx,v.title,ui.metric(ctx,"font"),ui.tone(ctx,"text"),0,fade=true)
        if ui.icon_button(ctx,ui.id(ctx,"kai_describe"),.Edit,ui.metric(ctx,"control")-4,"ghost",typed!=""?"Describe your changes with the text typed":"Type a description of your changes",disabled=typed=="").clicked {
            if _,message:=kai_describe(s,"@",typed);message!="" {notify(s,message)} else {st.description_length=0}
        }
        if ui.button(ctx,ui.id(ctx,"kai_undo"),{label="Undo",icon=.Revert,icon_size=12,variant="field",disabled=v.operation=="",tip=v.operation!=""?"Takes back the newest operation of the repository":"Nothing to take back"}).clicked {
            kai_undo_click(s,false)
        }
        if ui.button(ctx,ui.id(ctx,"kai_redo"),{label="Redo",variant="field",disabled=!v.redo,tip=v.redo?"Does again the operation the last undo took back":"Nothing to do again"}).clicked {
            kai_undo_click(s,true)
        }
    }
    ui.text_field(ctx,ui.id(ctx,"kai_description"),st.description[:],&st.description_length,{placeholder=v.description!=""?v.description:"Describe your changes",multiline=true,rows=3,live=true})
    kai_actions_build(s,typed)
    kai_job_build(s,true)
    if ui.scroll_area(ctx,ui.id(ctx,"kai_scroll"),&st.scroll,{width=ui.GROW,height=ui.GROW,direction=.Column,gap=2}) {
        // Checked while any file is: a click then unchecks them all, and with none checks them all.
        some:=false
        for f in v.files {
            if f.changed && kai_checked(st,f.path) {some=true;break}
        }
        if kai_head(ctx,"CHANGES",len(v.files),&some) {kai_checks_reset(st,!some)}
        kai_locks_stale_build(s)
        for &file in v.files {
            ui.id_push(ctx,ui.id(ctx,file.path))
            kai_file_row(s,&file)
            if file.mark=='C' && file.path==st.unfolded {kai_fields_build(s)}
            ui.id_pop(ctx)
        }
        if len(v.files)==0 {kai_line(ctx,"No file changed since the last commit.","text_faint")}
        kai_locks_build(s)
        shared:=t!=nil && t.view.link.repo!={}
        mark_count:=len(v.branches)+(shared?len(t.view.shared):0)
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(KAI_HEAD),gap=6,align_y=.Center,padding={0,0,KAI_ROW_PAD,0}}) {
            ui.label(ctx,"BRANCHES",ui.metric(ctx,"font_caption"),ui.tone(ctx,"text_caption"))
            if mark_count>0 {
                text:[16]u8
                ui.label(ctx,fmt.bprintf(text[:],"%d",mark_count),ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))
            }
            ui.spacer(ctx)
            if ui.button(ctx,ui.id(ctx,"kai_branch_new"),{label="New branch",variant="ghost",height=KAI_HEAD-2,size=ui.metric(ctx,"font_small"),tip="Make a branch at the current commit and go onto it with your changes"}).clicked {
                st.branch_adding=!st.branch_adding
                if !st.branch_adding {st.branch_name_length=0}
            }
        }
        if st.branch_adding {
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,align_y=.Center,padding={KAI_ROW_PAD,2,KAI_ROW_PAD,4}}) {
                ui.text_field(ctx,ui.id(ctx,"kai_branch_name"),st.branch_name[:],&st.branch_name_length,{placeholder="Branch name",live=true})
                name:=strings.trim_space(string(st.branch_name[:st.branch_name_length]))
                if ui.button(ctx,ui.id(ctx,"kai_branch_create"),{label="Create",variant="accent",height=ui.metric(ctx,"control")-2,size=ui.metric(ctx,"font_small"),disabled=name==""}).clicked {
                    if message,_:=kai_branch(s,name);message!="" {
                        notify(s,message)
                    } else {
                        st.branch_name_length=0
                        st.branch_adding=false
                    }
                }
            }
        }
        for &b,i in v.branches {
            ui.id_push(ctx,ui.id(ctx,"branch",i))
            moved:=kai_branch_row(s,&b)
            ui.id_pop(ctx)
            if moved {return}
        }
        if shared {kai_shared_build(s)}
        kai_head(ctx,"LOG",len(v.rows))
        for &row,i in v.rows {
            ui.id_push(ctx,ui.id(ctx,"commit",i))
            reloaded:=kai_log_row(s,&row)
            ui.id_pop(ctx)
            if reloaded {break}
        }
    }
}

// A branch of the repository: its name and commit, the one the workspace is on
// with the accent; a click on another switches to it, unless it is open in
// another folder. On hover, but for main, it is protected, removed, or closed
// where another folder has it. True when it moved, and the rows of the view are others.
@(private)
kai_branch_row :: proc(s:^Session,b:^ka.Branch_View) -> bool {
    ctx:=s.gui.ctx
    row:=ui.id(ctx,"row")
    it:=ui.interact(ctx,row,{.Focusable})
    on:=ai_pointer_on(ctx,row)
    if ui.box(ctx,{id=row,width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),gap=8,align_y=.Center,padding={KAI_ROW_PAD,0,KAI_ROW_PAD,0},fill=on?ui.tone(ctx,"chip"):{},radius=ui.metric(ctx,"radius_control")}) {
        if ui.box(ctx,{width=ui.fixed(7),height=ui.fixed(7),fill=b.current?ui.tone(ctx,"accent"):ui.tone(ctx,"text_faint"),radius=3.5}) {}
        note:=b.commit
        switch {
        case b.sides>1: note="moved apart: switch to it to merge"
        case b.folder!="": note=b.folder
        case b.commit=="": note="no commit yet"
        }
        kai_row_names(ctx,b.name,note,ui.tone(ctx,"text"))
        if b.name!=vcs.BRANCH_DEFAULT {
            tip:=b.folder!=""?"Close that folder: the branch stays, with what is not committed there as a commit of it":"Remove the branch: its commits stay in the log, and Undo brings it back"
            switch kai_branch_buttons(ctx,on,b.protected,true,!b.current && (b.folder!="" || !b.protected),tip) {
            case .None:
            case .Protect: kai_ask(s,"kai.branch",`{{"%s":%s}}`,b.protected?"unprotect":"protect",kai_quote(b.name));return false
            case .End: kai_ask(s,"kai.branch",`{{"%s":%s}}`,b.folder!=""?"close":"remove",kai_quote(b.name));return false
            }
        }
    }
    if on && b.folder!="" {ui.tooltip(ctx,"Open in the workspace of that folder: a branch is open in one at a time")}
    if !it.clicked || b.current {return false}
    message,_,_:=kai_switch(s,b.name)
    if message!="" {notify(s,message)}
    return message==""
}

Kai_Branch_Button :: enum u8 {
    None,
    Protect, // or no longer
    End,     // removes it, or closes its folder
}

// The buttons a branch's row shows on hover, and its lock while it is
// protected: the one clicked. They keep their room, so nothing moves.
@(private)
kai_branch_buttons :: proc(ctx:^ui.Context,on,protected,protects,ends:bool,end_tip:string) -> (clicked:Kai_Branch_Button) {
    lock:=ui.icon_user(u8(User_Icon.Lock))
    switch {
    case protects && (on || protected):
        if ui.icon_button(ctx,ui.id(ctx,"protect"),lock,KAI_LOCK_SIDE,"ghost",protected?"Protected: it stays when main takes it in; click to end that":"Protect it: it stays when main takes it in",ui.tone(ctx,protected?"accent":"text_faint")).clicked {clicked=.Protect}
    case protected:
        if ui.box(ctx,{width=ui.fixed(KAI_LOCK_SIDE),height=ui.fixed(KAI_LOCK_SIDE),align_x=.Center,align_y=.Center}) {ui.icon(ctx,lock,ui.tone(ctx,"text_faint"),12)}
    case: ui.spacer(ctx,KAI_LOCK_SIDE,KAI_LOCK_SIDE)
    }
    if on && ends {
        if ui.icon_button(ctx,ui.id(ctx,"end"),.Cross,KAI_LOCK_SIDE,"ghost",end_tip).clicked {clicked=.End}
    } else {
        ui.spacer(ctx,KAI_LOCK_SIDE,KAI_LOCK_SIDE)
    }
    return
}

// The head of Changes: the team's server, connected, offline (why on hover) or
// none yet, and where the working copy is against the team's branch.
@(private)
kai_status_build :: proc(s:^Session) {
    ctx:=s.gui.ctx
    t:=s.kai.team
    v:=&s.kai.state.view
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(24),gap=8,align_y=.Center,padding={KAI_ROW_PAD,0,0,0}}) {
        if t!=nil && t.view.link.repo!={} {
            if t.view.team>=0 {kai_server_chip(ctx,&t.view,t.view.team,ui.id(ctx,"kai_server"))}
            else {kai_chip(ctx,ui.id(ctx,"kai_server"),remote.server_host(t.machine.server),"text_faint",grow=true,bare=true)}
        } else {
            kai_chip(ctx,ui.id(ctx,"kai_server"),"Local only: in no team yet","text_faint",tip="Commits stay on this machine until a push puts the project in a team",grow=true,bare=true)
        }
        if v.sync_text!="" {kai_chip(ctx,ui.id(ctx,"kai_sync"),v.sync_text,v.sync_tone,tip=v.sync_tip)}
        if v.waiting!="" {kai_chip(ctx,ui.id(ctx,"kai_waiting"),"Files not written","danger",tip=v.waiting)}
        if v.skipped!="" {kai_chip(ctx,ui.id(ctx,"kai_skipped"),"Not all versioned","text_faint",tip=v.skipped)}
        if t!=nil && t.view.link.repo!={} {
            #partial switch state,bytes,why:=kai_watch_backup(&t.watch);state {
            case .Running: kai_chip(ctx,ui.id(ctx,"kai_backup"),"Backing up","accent",tip=fmt.tprintf("The newest commit goes up to the team's server: %s so far",base.bytes_text(bytes)))
            case .Waiting: kai_chip(ctx,ui.id(ctx,"kai_backup"),"Not backed up","danger",tip=fmt.tprintf("The newest commit is on this machine alone: %s",why))
            }
        }
    }
}

// The actions in the order of the flow: Commit, then Push to the branch and
// Pull; each disabled one says why on hover. A push refused because
// the branch moved meanwhile offers to pull and push again. A project in no team
// yet pushes into one of this machine's teams, Public or Private.
@(private)
kai_actions_build :: proc(s:^Session,typed:string) {
    ctx:=s.gui.ctx
    st:=s.kai.state
    v:=&st.view
    t:=s.kai.team
    changed:=false
    conflicts:=false
    for f in v.files {
        changed||=f.changed
        conflicts||=f.mark=='C'
    }
    commit_why:=""
    if !changed && typed=="" && v.description=="" {commit_why="Nothing to commit: no file changed and nothing describes the commit"}
    if t==nil || t.view.link.repo=={} {
        if kai_action(ctx,"kai_commit","Commit","accent",commit_why,"Commits your changes on this machine; it needs no server") {kai_commit_click(s,typed)}
        kai_push_first_build(s,typed)
        return
    }
    j:=&t.job
    busy:=kai_job_busy(j)
    server_why:=busy?"A job with the team's server runs: wait for it, or cancel it":t.view.team>=0?t.view.lines[t.view.team].offline:""
    target:vcs.Revision
    for b in t.view.shared {
        if b.by=={} && b.name==v.shared {target=b.target;break}
    }
    up_to_date:=!changed && typed=="" && v.description=="" && v.parent_revision!={} && target==v.parent_revision
    push_why:=server_why
    role:=kai_role(t)
    switch {
    case v.branch=="": push_why="The workspace is on no branch: New branch makes one here"
    case up_to_date: push_why="The team's branch is this copy already"
    case role<.Writer: push_why="Only a writer of the repository pushes; your changes stay on this machine: an admin of the team can make you one"
    case conflicts: push_why="Resolve the files in conflict first"
    }
    pull_why:=server_why
    if !busy && ka.sync_behind(v.sync) && v.main_here {pull_why=""}
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6}) {
        if kai_action(ctx,"kai_commit","Commit","accent",commit_why,"Commits your changes on this machine and backs them up on the team's server when it answers; what the team shares does not move") {kai_commit_click(s,typed)}
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6}) {
        if kai_action(ctx,"kai_push",up_to_date?"Up to date":v.push,"accent",push_why,"Commits and moves the branch for the whole team") {
            kai_ask(s,"kai.push",`{{"description":%s}}`,kai_quote(typed))
        }
        if kai_action(ctx,"kai_pull","Pull","field",pull_why,"Takes the team's branch into this copy, main while it is not pushed: local edits and commits stay") {kai_ask(s,"kai.pull","{{}}")}
    }
    if j.state==.Failed && j.reason==.Stale && j.kind==.Push {kai_stale_build(s,typed)}
}

// One step of undo or redo, as the buttons ask it.
@(private)
kai_undo_click :: proc(s:^Session,redo:bool) {
    done,message:=kai_undo(s,1,"",redo)
    if message=="" && done.pushed {message="A commit this took back is pushed: the team's server still holds it, and Pull brings it again"}
    if message!="" {notify(s,message)}
}

@(private)
kai_commit_click :: proc(s:^Session,typed:string) {
    message,ok:=kai_commit_checked(s,typed)
    notify(s,message)
    if ok {s.kai.state.description_length=0}
}

// A push refused because someone pushed the branch meanwhile: Pull and
// push again does both in one job, Pull takes it alone.
@(private)
kai_stale_build :: proc(s:^Session,typed:string) {
    ctx:=s.gui.ctx
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=6,padding={10,6,6,10},fill=ui.tone(ctx,"accent_soft"),stroke=ui.tone(ctx,"accent"),stroke_width=1,radius=ui.metric(ctx,"radius_control")}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(22),gap=6,align_y=.Center}) {
            ui.label(ctx,"Someone pushed meanwhile",ui.metric(ctx,"font_small"),ui.tone(ctx,"text"),0,font=ui.FONT_SEMIBOLD,fade=true)
            if ui.icon_button(ctx,ui.id(ctx,"kai_stale_dismiss"),.Cross,22,"ghost","Dismiss").clicked {kai_ask(s,"kai.cancel","{{}}")}
        }
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,padding={0,0,4,0}}) {
            ui.text(ctx,"The branch moved on the server since this copy saw it. A pull takes it in; what you changed stays.",ui.prose(ctx,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted")),ui.GROW)
        }
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,padding={0,0,4,0}}) {
            if kai_action(ctx,"kai_push_retry","Pull and push again","accent","") {kai_ask(s,"kai.push",`{{"description":%s,"retry":true}}`,kai_quote(typed))}
            if ui.button(ctx,ui.id(ctx,"kai_stale_pull"),{label="Pull",variant="field",height=ui.metric(ctx,"control"),tip="Takes it into this copy without pushing"}).clicked {kai_ask(s,"kai.pull","{{}}")}
        }
    }
}

// The first push of a project in no team: the team it goes into, Private or
// Public, and Push. With no team, where one is made.
@(private)
kai_push_first_build :: proc(s:^Session,typed:string) {
    ctx:=s.gui.ctx
    t:=s.kai.team
    if t==nil {
        if ui.button(ctx,ui.id(ctx,"kai_share_open"),{label="Share project",variant="ghost",width=-1,center=true}).clicked {kai_team_open(s)}
        return
    }
    v:=&t.view
    f:=&t.fields
    t.push_team=clamp(t.push_team,0,len(v.teams))
    ui.spacer(ctx,0,2)
    kai_head(ctx,"PUSH TO",-1)
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,align_y=.Center}) {
        ui.dropdown(ctx,ui.id(ctx,"kai_push_team"),{list=v.team_names},&t.push_team,{width=-1,height=ui.metric(ctx,"control")})
    }
    kai_head(ctx,"SOURCE CODE ACCESS",-1)
    if pick:=kai_buttons(s,"kai_visibility",{"Private","Public"},active=f.public?1:0);pick>=0 {f.public=pick==1}
    why:=""
    if kai_job_busy(&t.job) {why="A job with the team's server runs: wait for it, or cancel it"}
    st:=s.kai.state
    if st.view.branch=="" {why="The workspace is on no branch: New branch makes one here"}
    if kai_action(ctx,"kai_push",st.view.push,"accent",why,f.public?"Anyone can read the project source and history":"Only people with access can read the source") {
        kai_ask(s,"kai.push",`{{"description":%s,"team":%s,"access":%s}}`,kai_quote(typed),kai_quote(t.push_team==0?"":team_hex(v.teams[t.push_team-1].id)),kai_quote(f.public?"public":"private"))
    }
}

// A head of a list, with its count (count<0 shows none); with check, a checkbox before it.
@(private)
kai_head :: proc(ctx:^ui.Context,title:string,count:int,check:^bool=nil) -> (changed:bool) {
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(KAI_HEAD),gap=check!=nil?8:4,align_y=.Center,padding={check!=nil?KAI_ROW_PAD:0,0,KAI_ROW_PAD,0}}) {
        if check!=nil {changed=ui.checkbox(ctx,ui.id(ctx,"kai_check_all"),check)}
        ui.label(ctx,title,ui.metric(ctx,"font_caption"),ui.tone(ctx,"text_caption"))
        ui.spacer(ctx)
        if count>=0 {
            text:[16]u8
            ui.label(ctx,fmt.bprintf(text[:],"%d",count),ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))
        }
    }
    return
}

// While the team's server does not answer, the locks are as it said last.
@(private)
kai_locks_stale_build :: proc(s:^Session) {
    t:=s.kai.team
    if t==nil || !t.view.locks_stale || len(t.view.locks)==0 {return}
    ctx:=s.gui.ctx
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=8,align_y=.Center,padding={8,6,8,6},fill=ui.tone(ctx,"danger_surface"),stroke=ui.tone(ctx,"danger_stroke"),stroke_width=1,radius=ui.metric(ctx,"radius_control")}) {
        ui.icon(ctx,ui.icon_user(u8(User_Icon.Lock)),ui.tone(ctx,"danger"),12)
        ui.text(ctx,"The server does not answer: the locks are as it said last and may be out of date.",ui.prose(ctx,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_body")),ui.GROW)
    }
}

// The locks of the repository's files, also of files this copy did not
// change: who holds each, and Release for this device's.
@(private)
kai_locks_build :: proc(s:^Session) {
    t:=s.kai.team
    if t==nil || len(t.view.locks)==0 {return}
    ctx:=s.gui.ctx
    kai_head(ctx,"LOCKS",len(t.view.locks))
    for &l,i in t.view.locks {
        ui.id_push(ctx,ui.id(ctx,"lock",i))
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),gap=8,align_y=.Center,padding={KAI_ROW_PAD,0,KAI_ROW_PAD,0}}) {
            ui.icon(ctx,ui.icon_user(u8(User_Icon.Lock)),ui.tone(ctx,l.mine?"accent":"danger"),12)
            slash:=strings.last_index_byte(l.path,'/')
            kai_row_names(ctx,l.path[slash+1:],slash>0?l.path[:slash]:"",ui.tone(ctx,"text"))
            ui.label(ctx,l.mine?"you":l.holder,ui.metric(ctx,"font_small"),ui.tone(ctx,l.mine?"text_muted":"danger"))
            if l.mine {
                if ui.icon_button(ctx,ui.id(ctx,"release"),.Cross,KAI_LOCK_SIDE,"ghost","Release the lock").clicked {kai_ask(s,"kai.lock",`{{"files":[%s],"release":true}}`,kai_quote(l.path))}
            }
        }
        ui.id_pop(ctx)
    }
}

// A changed file: its check, name and folder, its lock in the team and its
// mark; one in conflict unfolds into its fields. A conflict of the parents the
// commit did not touch has no check: no new commit closes it.
@(private)
kai_file_row :: proc(s:^Session,file:^Kai_File) {
    ctx:=s.gui.ctx
    row:=ui.id(ctx,"row")
    it:=ui.interact(ctx,row,{.Focusable})
    on:=ai_pointer_on(ctx,row)
    if ui.box(ctx,{id=row,width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),gap=8,align_y=.Center,padding={KAI_ROW_PAD,0,KAI_ROW_PAD,0},fill=on?ui.tone(ctx,"chip"):{},radius=ui.metric(ctx,"radius_control")}) {
        st:=s.kai.state
        if file.changed {
            checked:=kai_checked(st,file.path)
            if ui.checkbox(ctx,ui.id(ctx,"check"),&checked) {kai_check(st,file.path,checked)}
        } else {
            ui.spacer(ctx,ui.CHECKBOX_SIDE,ui.CHECKBOX_SIDE)
        }
        conflict:=file.mark=='C'
        if conflict {
            open:=s.kai.state.unfolded==file.path
            ui.icon(ctx,open?.Chevron_Down:.Chevron_Right,ui.tone(ctx,"text_muted"),10)
        }
        slash:=strings.last_index_byte(file.path,'/')
        kai_row_names(ctx,file.path[slash+1:],slash>0?file.path[:slash]:"",ui.tone(ctx,"text"))
        if file.locked_by!="" {ui.label(ctx,file.locked_by,ui.metric(ctx,"font_small"),ui.tone(ctx,"danger"))}
        kai_lock_button(s,file,on)
        tone:="text_muted"
        switch file.mark {
        case 'A': tone="success"
        case 'D','C': tone="danger"
        }
        ui.label(ctx,string(mem.ptr_to_bytes(&file.mark)),ui.metric(ctx,"font_small"),ui.tone(ctx,tone))
        if it.clicked && conflict {kai_unfold(s,s.kai.state.unfolded==file.path?"":file.path)}
    }
}

// The lock of a changed file: this device's releases it, another device's
// says who holds it, and with none a row the pointer is on offers to take it.
// It keeps its room either way, so nothing moves.
@(private)
kai_lock_button :: proc(s:^Session,file:^Kai_File,on:bool) {
    ctx:=s.gui.ctx
    t:=s.kai.team
    lock:=ui.icon_user(u8(User_Icon.Lock))
    id:=ui.id(ctx,"lock")
    switch {
    case file.locked:
        if ui.icon_button(ctx,id,lock,KAI_LOCK_SIDE,"ghost","Locked by you: release it",ui.tone(ctx,"accent")).clicked {kai_ask(s,"kai.lock",`{{"files":[%s],"release":true}}`,kai_quote(file.path))}
    case file.locked_by!="":
        if ui.box(ctx,{width=ui.fixed(KAI_LOCK_SIDE),height=ui.fixed(KAI_LOCK_SIDE),align_x=.Center,align_y=.Center}) {ui.icon(ctx,lock,ui.tone(ctx,"danger"),12)}
    case on && t!=nil && t.view.link.repo!={} && file.mark!='D':
        if ui.icon_button(ctx,id,lock,KAI_LOCK_SIDE,"ghost","Lock it: the team sees you edit this file",ui.tone(ctx,"text_faint")).clicked {kai_ask(s,"kai.lock",`{{"files":[%s]}}`,kai_quote(file.path))}
    case: ui.spacer(ctx,KAI_LOCK_SIDE,KAI_LOCK_SIDE)
    }
}

// The fields in conflict of the file unfolded: ours and theirs, the one picked
// lit; or, for a file that is not an asset, its sides whole.
@(private)
kai_fields_build :: proc(s:^Session) {
    ctx:=s.gui.ctx
    st:=s.kai.state
    v:=&st.view
    path:=st.unfolded
    for &field,i in v.fields {
        ui.id_push(ctx,ui.id(ctx,"field",i))
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=2,padding={22,0,KAI_ROW_PAD,4}}) {
            kai_row_names(ctx,field.name!=""?field.name:field.path,field.name!=""?field.path:"",ui.tone(ctx,"text"))
            ours,theirs:=field.ours,field.theirs
            if field.kind==.Removed {
                ours=field.ours_has?"kept":"removed"
                theirs=field.theirs_has?"kept":"removed"
            } else if field.kind==.Table {
                ours,theirs="ours whole","theirs whole"
            }
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=4}) {
                if ui.button(ctx,ui.id(ctx,"ours"),{label=ours,variant="toggle",active=!st.picks[i],width=-1,height=ui.metric(ctx,"control")-6,size=ui.metric(ctx,"font_small"),tip="Ours: what this copy's parent has"}).clicked {st.picks[i]=false}
                if ui.button(ctx,ui.id(ctx,"theirs"),{label=theirs,variant="toggle",active=st.picks[i],width=-1,height=ui.metric(ctx,"control")-6,size=ui.metric(ctx,"font_small"),tip="Theirs: what the other side has"}).clicked {st.picks[i]=true}
            }
        }
        ui.id_pop(ctx)
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,padding={22,0,KAI_ROW_PAD,6}}) {
        if !v.whole && ui.button(ctx,ui.id(ctx,"kai_resolve"),{label="Resolve",variant="accent",width=-1,center=true}).clicked {
            theirs:=make([dynamic]string,context.temp_allocator)
            for field,i in v.fields {if st.picks[i] {append(&theirs,field.path)}}
            if _,message,_:=kai_resolve(s,{file=path,fields=true,theirs=theirs[:]});message!="" {notify(s,message)}
            return
        }
        if ui.button(ctx,ui.id(ctx,"kai_ours"),{label="Take ours",variant="field",width=-1,center=true}).clicked {
            if _,message,_:=kai_resolve(s,{file=path,whole=.Ours});message!="" {notify(s,message)}
            return
        }
        if ui.button(ctx,ui.id(ctx,"kai_theirs"),{label="Take theirs",variant="field",width=-1,center=true}).clicked {
            if _,message,_:=kai_resolve(s,{file=path,whole=.Theirs});message!="" {notify(s,message)}
        }
    }
}

// A commit of the log: its id, description and branches, and on demand when
// its files stay on the team's server; a click unfolds what can be done
// with it (for older commits) and the files it changed. Returns true when
// st.arena was rebuilt so the caller stops iterating v.rows.
@(private)
kai_log_row :: proc(s:^Session,row:^Kai_Row) -> bool {
    ctx:=s.gui.ctx
    st:=s.kai.state
    id:=ui.id(ctx,"row")
    it:=ui.interact(ctx,id,{.Focusable})
    on:=ai_pointer_on(ctx,id)
    picked:=st.picked==row.revision
    if ui.box(ctx,{id=id,width=ui.GROW,height=ui.fixed(ui.metric(ctx,"control")-4),gap=8,align_y=.Center,padding={KAI_ROW_PAD,0,KAI_ROW_PAD,0},fill=picked?ui.tone(ctx,"chip_active"):on?ui.tone(ctx,"chip"):{},radius=ui.metric(ctx,"radius_control")}) {
        if ui.box(ctx,{width=ui.fixed(7),height=ui.fixed(7),fill=row.working?ui.tone(ctx,"accent"):ui.tone(ctx,"text_faint"),radius=3.5}) {}
        ui.label(ctx,row.commit[:min(len(row.commit),8)],ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))
        text:=row.description!="" ? row.description : "(no description)"
        if cut:=strings.index_byte(text,'\n');cut>=0 {text=text[:cut]}
        kai_row_names(ctx,text,row.branches,row.conflicts>0?ui.tone(ctx,"danger"):ui.tone(ctx,"text"))
        if !row.here {ui.label(ctx,"on demand",ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))}
    }
    if it.clicked {
        st.picked=picked?{}:row.revision
        kai_read(s)
        return true
    }
    if !picked {return false}
    if !row.working {
        // By its whole revision: a commit's id is shared by its rewrites.
        whole:=proc(revision:vcs.Revision) -> string {
            revision:=revision
            return ka.hex(revision[:])
        }
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=4,direction=.Wrap,padding={KAI_ROW_PAD+12,2,KAI_ROW_PAD,4}}) {
            if ui.button(ctx,ui.id(ctx,"switch"),{label="Switch",variant="field",height=ui.metric(ctx,"control")-4,size=ui.metric(ctx,"font_small"),tip=row.here?"Puts the working copy on this commit":"Puts the working copy on this commit; its files come from the team's server first"}).clicked {
                st.picked={}
                if message,_,_:=kai_switch(s,whole(row.revision));message!="" {notify(s,message)}
                return true
            }
            if ui.button(ctx,ui.id(ctx,"merge"),{label="Merge",variant="field",height=ui.metric(ctx,"control")-4,size=ui.metric(ctx,"font_small"),tip="Merges this commit into the branch the project is on"}).clicked {
                kai_ask(s,"kai.merge",`{{"from":%s}}`,kai_quote(whole(row.revision)))
            }
            if ui.button(ctx,ui.id(ctx,"revert"),{label="Revert",variant="field",height=ui.metric(ctx,"control")-4,size=ui.metric(ctx,"font_small"),tip="Takes back what this commit did, in a new commit"}).clicked {
                kai_ask(s,"kai.revert",`{{"commit":%s}}`,kai_quote(whole(row.revision)))
            }
            if row.revision==st.view.parent_revision && ui.button(ctx,ui.id(ctx,"amend"),{label="Amend",variant="field",height=ui.metric(ctx,"control")-4,size=ui.metric(ctx,"font_small"),tip="Adds your changes to this commit, if nobody has it yet"}).clicked {
                st.picked={}
                if _,message:=kai_amend(s,kai_typed(st.description[:],st.description_length));message!="" {notify(s,message)} else {st.description_length=0}
                return true
            }
            if ui.button(ctx,ui.id(ctx,"drop"),{label="Drop",variant="field",height=ui.metric(ctx,"control")-4,size=ui.metric(ctx,"font_small"),tip="Takes this commit out of the log, if nobody has it yet"}).clicked {
                st.picked={}
                said,message:=kai_drop(s,whole(row.revision))
                notify(s,message!=""?message:said)
                return true
            }
        }
    }
    for &file,k in st.view.picked {
        ui.id_push(ctx,ui.id(ctx,"file",k))
        if kai_file_open_row(ctx,&file) {
            if message:=kai_detail_open(s,row.revision,file.path);message!="" {notify(s,message)}
        }
        ui.id_pop(ctx)
    }
    return false
}

// A file a commit changed, indented under it: its name, folder and mark; true when it is clicked.
@(private)
kai_file_open_row :: proc(ctx:^ui.Context,file:^Kai_File,picked:=false) -> bool {
    row:=ui.id(ctx,"row")
    it:=ui.interact(ctx,row,{.Focusable})
    on:=ai_pointer_on(ctx,row)
    if ui.box(ctx,{id=row,width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),gap=8,align_y=.Center,padding={KAI_ROW_PAD+12,0,KAI_ROW_PAD,0},fill=picked?ui.tone(ctx,"chip_active"):on?ui.tone(ctx,"chip"):{},radius=ui.metric(ctx,"radius_control")}) {
        slash:=strings.last_index_byte(file.path,'/')
        kai_row_names(ctx,file.path[slash+1:],slash>0?file.path[:slash]:"",ui.tone(ctx,"text"))
        ui.label(ctx,string(mem.ptr_to_bytes(&file.mark)),ui.metric(ctx,"font_small"),ui.tone(ctx,file.mark=='A'?"success":file.mark=='M'?"text_muted":"danger"))
    }
    return it.clicked
}

// A name and what follows it, faint, cut with an ellipsis where the row ends.
@(private)
kai_row_names :: proc(ctx:^ui.Context,name,rest:string,color:ui.Color) {
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=8,align_y=.Center}) {
        size:=ui.metric(ctx,"font_small")
        ui.text(ctx,name,{size=size,color=color,align_y=.Center,ellipsis=true},height=ui.fixed(size+6))
        if rest!="" {ui.text(ctx,rest,{size=size,color=ui.tone(ctx,"text_faint"),align_y=.Center,ellipsis=true},ui.GROW,ui.fixed(size+6))}
    }
}
