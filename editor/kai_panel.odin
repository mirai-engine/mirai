package editor

import "core:fmt"
import "core:mem"
import "core:strings"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:std/base"
import "mirai:ui"

// The three views share one status strip. Only actions read the workspace.
KAI_HEAD :: 22
KAI_ROW_PAD :: 4
KAI_LOCK_SIDE :: 18 // of the lock of a file's row

kai_panel_build :: proc(s:^Session) {
    ctx:=s.gui.ctx
    w:=kai_workspace(s)
    held:=w==nil && kai_job_holds_project(s)
    if w==nil && !held {
        release_panel(s)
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
    kai_status_build(s)
    if held {kai_job_build(s,true);return}
    if st.detail.open {kai_detail_build(s);return}
    switch st.tab {
    case .Access:
        if t==nil {return}
        if ui.scroll_area(ctx,ui.id(ctx,"kai_team_scroll"),&t.scroll,
            {width=ui.GROW,height=ui.GROW,direction=.Column,gap=6}) {kai_team_build(s,false)}
        return
    case .History:
        kai_history_build(s)
        return
    case .Changes:
    }
    typed:=kai_typed(st.description[:],st.description_length)
    if kai_branch_menu(s) {return}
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

        for &file in v.files {
            ui.id_push(ctx,ui.id(ctx,file.path))
            refreshed:=kai_file_row(s,&file)
            ui.id_pop(ctx)
            if refreshed {return}
        }
        if len(v.files)==0 {kai_line(ctx,"No file changed since the last commit.","text_faint")}
        kai_locks_build(s)
        ui.spacer(ctx,0,8)
        if ui.button(ctx,ui.id(ctx,"kai_release"),{label="Game Release",variant="ghost",
            icon=st.show_release?.Chevron_Down:.Chevron_Right,icon_size=11}).clicked {
            st.show_release=!st.show_release
        }
        if st.show_release {release_panel(s)}
    }
}

@(private)
kai_branch_menu :: proc(s:^Session) -> bool {
    ctx,st,t:=s.gui.ctx,s.kai.state,s.kai.team
    v:=&st.view
    id,menu:=ui.id(ctx,"kai_branch_select"),ui.id(ctx,"kai_branches")
    more,actions:=ui.id(ctx,"kai_more"),ui.id(ctx,"kai_actions")
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(30),gap=4,align_y=.Center}) {
        ui.icon(ctx,ui.icon_user(u8(User_Icon.Branch)),ui.tone(ctx,"focus"),16)
        if ui.button(ctx,id,{label=v.branch!=""?v.branch:"No branch",variant="ghost",
            icon=.Chevron_Down,icon_after=true,icon_size=11}).clicked {
            rect,_:=ui.widget_rect(ctx,id)
            ui.popup_open(ctx,menu,rect)
        }
        ui.spacer(ctx)
        if ui.icon_button(ctx,more,ui.icon_user(u8(User_Icon.More)),26,"ghost","More Kai actions").clicked {
            rect,_:=ui.widget_rect(ctx,more)
            ui.popup_open(ctx,actions,rect)
        }
    }
    if ui.popup(ctx,menu,{width=270}) {
        shared:=t!=nil && t.view.link.repo!={}
        count:=len(v.branches)+(shared?len(t.view.shared):0)
        if ui.scroll_area(ctx,ui.id(ctx,"kai_branch_scroll"),&st.branch_scroll,
            {width=ui.GROW,height=ui.fixed(min(320,max(1,f32(count))*ui.metric(ctx,"row"))),direction=.Column}) {
            for &b,i in v.branches {
                ui.id_push(ctx,ui.id(ctx,"branch",i))
                moved:=kai_branch_row(s,&b)
                ui.id_pop(ctx)
                if moved {ui.popup_close(ctx,menu);return true}
            }
            if shared {kai_shared_build(s)}
        }
    }
    if ui.popup(ctx,actions,{min_width=208,align_right=true}) {
        if ui.menu_item(ctx,ui.id(ctx,"kai_undo"),"Undo Kai action",
            {icon=.Revert,disabled=v.operation==""}) {kai_undo_click(s,false);return true}
        if ui.menu_item(ctx,ui.id(ctx,"kai_redo"),"Redo Kai action",
            {icon=ui.icon_user(u8(User_Icon.Redo)),disabled=!v.redo}) {kai_undo_click(s,true);return true}
        ui.menu_separator(ctx)
        if ui.menu_item(ctx,ui.id(ctx,"kai_new"),"New branch…",{icon=.Plus}) {
            kai_tab_set(s,.History)
            st.branch_adding=true
            return true
        }
        if ui.menu_item(ctx,ui.id(ctx,"kai_refresh"),"Fetch / Refresh",{icon=.Refresh}) {
            kai_team_refresh(s)
            return true
        }
        ui.menu_separator(ctx)
        if ui.menu_item(ctx,ui.id(ctx,"kai_discard_all"),"Discard all changes",
            {danger=true,disabled=len(v.files)==0 || v.parent_revision=={}}) {st.discard_all=true}
    }
    if st.discard_all {
        kai_line(ctx,"Discard all changes since the last commit?","danger")
        switch kai_buttons(s,"discard_choice",{"Cancel","Discard all"}) {
        case 0: st.discard_all=false
        case 1:
            st.discard_all=false
            kai_discard(s,nil)
            return true
        }
    }
    return false
}

@(private)
kai_history_build :: proc(s:^Session) {
    ctx,st:=s.gui.ctx,s.kai.state
    v:=&st.view
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(28),gap=6,align_y=.Center}) {
        ui.label(ctx,"HISTORY",ui.metric(ctx,"font_caption"),ui.tone(ctx,"text_caption"),font=ui.FONT_SEMIBOLD)
        count:[16]u8
        ui.label(ctx,fmt.bprintf(count[:],"%d",len(v.rows)),ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))
        ui.spacer(ctx)
        if ui.button(ctx,ui.id(ctx,"kai_branch_new"),{label="New branch",variant="ghost",
            icon=.Plus,height=26,size=ui.metric(ctx,"font_small")}).clicked {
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
    if ui.scroll_area(ctx,ui.id(ctx,"kai_history"),&st.history_scroll,
        {width=ui.GROW,height=ui.GROW,direction=.Column}) {
        for &row,i in v.rows {
            ui.id_push(ctx,ui.id(ctx,"commit",i))
            reloaded:=kai_log_row(s,&row,&st.rails[i])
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
        note:=b.current?"Current":""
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
    message,_,_:=kai_switch(s,strings.clone(b.name,context.temp_allocator))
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

@(private)
kai_status_build :: proc(s:^Session) {
    ctx,t,v:=s.gui.ctx,s.kai.team,&s.kai.state.view
    linked:=t!=nil && t.view.link.repo!={}
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(30),gap=7,align_y=.Center,padding={4,0,0,0}}) {
        if linked {
            x:=&t.view
            online:=x.server.state==.Connected
            pending:=x.server.state==.Unknown
            kai_chip(ctx,ui.id(ctx,"kai_server"),online?"Online":pending?"Connecting":"Offline",
                online?"success":pending?"text_faint":"danger",bare=true,
                tip=string(x.server.why[:x.server.why_length]))
            ui.label(ctx,x.repository,ui.metric(ctx,"font_small"),ui.tone(ctx,"text"),0,
                font=ui.FONT_SEMIBOLD,fade=true)
            if v.sync_text!="" {kai_chip(ctx,ui.id(ctx,"kai_sync"),v.sync_text,v.sync_tone,tip=v.sync_tip)}
        } else {
            ui.icon(ctx,ui.icon_user(u8(User_Icon.Laptop)),ui.tone(ctx,"text_muted"),14)
            ui.label(ctx,"Local only",ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted"))
            ui.spacer(ctx)
        }
        if t!=nil {account_web_button(s,t,icon_only=true)}
    }
    if v.waiting!="" {kai_chip(ctx,ui.id(ctx,"kai_waiting"),"Files not written","danger",tip=v.waiting)}
    if v.skipped!="" {kai_chip(ctx,ui.id(ctx,"kai_skipped"),"Not all versioned","text_faint",tip=v.skipped)}
    if linked {
        #partial switch state,bytes,why:=kai_watch_backup(&t.watch);state {
        case .Running: kai_chip(ctx,ui.id(ctx,"kai_backup"),"Backing up","accent",tip=base.bytes_text(bytes))
        case .Waiting: kai_chip(ctx,ui.id(ctx,"kai_backup"),"Not backed up","danger",tip=why)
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
    changed,selected,conflicts:bool
    for f in v.files {
        changed||=f.changed
        selected||=f.changed && kai_checked(st,f.path)
        conflicts||=f.mark=='C'
    }
    commit_why:=""
    if !changed && typed=="" && v.description=="" {commit_why="Nothing to commit"}
    if changed && !selected {commit_why="Select files to commit"}
    if t==nil || t.view.link.repo=={} {
        if kai_action(ctx,"kai_commit","Commit","accent",commit_why,"Commits your changes on this machine; it needs no server") {kai_commit_click(s,typed)}
        kai_push_first_build(s,typed)
        return
    }
    j:=&t.job
    busy:=kai_job_busy(j)
    server_why:=busy?"Wait for the transfer or cancel it":t.view.server.state==.Offline?"Server offline":""
    target:vcs.Revision
    for b in t.view.shared {
        if b.by=={} && b.name==v.shared {target=b.target;break}
    }
    up_to_date:=!changed && typed=="" && v.description=="" && v.parent_revision!={} && target==v.parent_revision
    push_why:=server_why
    role:=kai_role(t)
    switch {
    case v.branch=="": push_why="The workspace is on no branch: New branch makes one here"
    case up_to_date: push_why="This branch is up to date"
    case role<.Writer: push_why="You need write access to push changes"
    case conflicts: push_why="Resolve the files in conflict first"
    }
    pull_why:=server_why
    if !busy && ka.sync_behind(v.sync) && v.main_here {pull_why=""}
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6}) {
        if kai_action(ctx,"kai_commit","Commit","accent",commit_why,"Commit selected files locally and back them up when online") {kai_commit_click(s,typed)}
        if kai_action(ctx,"kai_push","Push","field",push_why,"Commit and push the current branch") {
            kai_ask(s,"kai.push",`{{"description":%s}}`,kai_quote(typed))
        }
        if kai_action(ctx,"kai_pull","Pull","field",pull_why,"Pull changes and keep local edits") {kai_ask(s,"kai.pull","{{}}")}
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
    ui.box_begin(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,padding=ui.padding_all(10),
        gap=6,fill=ui.tone(ctx,"card"),radius=6})
    defer ui.box_end(ctx,{})
    ui.label(ctx,"Share to Kai",ui.metric(ctx,"font"),ui.tone(ctx,"text"),font=ui.FONT_SEMIBOLD)
    if t.machine.user_id=={} {
        // A repository is of an account.
        if kai_action(ctx,"kai_push_sign_in","Sign in","accent","","Join or create a Kai account first") {kai_sign_in(s)}
        return
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,align_y=.Center}) {
        ui.dropdown(ctx,ui.id(ctx,"kai_push_team"),{list=v.team_names},&t.push_team,{width=-1,height=ui.metric(ctx,"control")})
    }

    if pick:=kai_buttons(s,"kai_visibility",{"Private","Public"},active=f.public?1:0);pick>=0 {f.public=pick==1}
    why:=""
    if kai_job_busy(&t.job) {why="Wait for the transfer or cancel it"}
    st:=s.kai.state
    if st.view.branch=="" {why="The workspace is on no branch: New branch makes one here"}
    if kai_action(ctx,"kai_push","Push to Kai","accent",why,f.public?"Anyone can read the project source and history":"Only people with access can read the source") {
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
    kai_locks_stale_build(s)
    kai_head(ctx,"LOCKS",len(t.view.locks))
    for &l,i in t.view.locks {
        ui.id_push(ctx,ui.id(ctx,"lock",i))
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),gap=8,align_y=.Center,padding={14,0,KAI_ROW_PAD,0}}) {
            ui.icon(ctx,ui.icon_user(u8(User_Icon.Lock)),ui.tone(ctx,l.mine?"accent":"danger"),12)
            slash:=strings.last_index_byte(l.path,'/')
            kai_row_names(ctx,l.path[slash+1:],slash>0?l.path[:slash]:"",ui.tone(ctx,"text"))
            if ui.box(ctx,{width=ui.fixed(68),height=ui.FIT,align_x=.End}) {
                owner:=t.view.owners[l.holder]
                if owner=="" {owner=kai_hex_id(l.holder)?"Member":l.holder}
                ui.text(ctx,l.mine?"you":owner,{size=ui.metric(ctx,"font_small"),ellipsis=true,
                    color=ui.tone(ctx,l.mine?"text_muted":"danger"),align_x=.End},ui.GROW,ui.fixed(16))
            }
            if l.mine {
                if ui.icon_button(ctx,ui.id(ctx,"release"),ui.icon_user(u8(User_Icon.Unlock)),24,"ghost","Release the lock").clicked {kai_ask(s,"kai.lock",`{{"files":[%s],"release":true}}`,kai_quote(l.path))}
            } else {ui.spacer(ctx,24,24)}
        }
        ui.id_pop(ctx)
    }
}

// A discard goes through the usual snapshot and restore, so Kai Undo can recover it.
kai_discard :: proc(s:^Session,file:^Kai_File) {
    if file==nil {kai_ask(s,"kai.restore",`{{"from":"@-"}}`);return}
    if file.from!="" {
        kai_ask(s,"kai.restore",`{{"from":"@-","files":[%s,%s]}}`,kai_quote(file.path),kai_quote(file.from))
    } else {
        kai_ask(s,"kai.restore",`{{"from":"@-","files":[%s]}}`,kai_quote(file.path))
    }
}

kai_guard_build :: proc(s:^Session) {
    if kai_workspace(s)==nil || s.kai.team==nil || len(s.kai.team.view.locks)==0 {return}
    ctx,st:=s.gui.ctx,s.kai.state
    for &f in st.view.files {
        if f.locked_by=="" || f.mark=='C' {continue}
        m,ok:=&st.merges[f.path]
        if !ok || !m.edited || m.keep || kai_locked_by(s,f.path)=="" {continue}
        if ui.modal(ctx,shell_id(s.gui,"kai_guard"),{width=380,padding=16,gap=10}) {
            title:[2*KAI_TEXT]u8
            ui.label(ctx,fmt.bprintf(title[:],"Locked by %s",f.locked_by),ui.metric(ctx,"font_title"),
                ui.tone(ctx,"text"),0,font=ui.FONT_SEMIBOLD,fade=true)
            kai_line(ctx,f.path)
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6}) {
                if kai_action(ctx,"kai_keep","Keep local copy","field","") {m.keep=true}
                if kai_action(ctx,"kai_guard_discard","Discard","accent","") {kai_discard(s,&f)}
            }
        }
        return
    }
}

@(private)
kai_file_row :: proc(s:^Session,file:^Kai_File) -> bool {
    ctx,st:=s.gui.ctx,s.kai.state
    row:=ui.id(ctx,"row")
    it:=ui.interact(ctx,row,{.Focusable})
    on:=ai_pointer_on(ctx,row)
    conflict:=file.mark=='C'
    open:=conflict && st.unfolded==file.path
    if ui.box(ctx,{id=row,width=ui.GROW,height=ui.fixed(29),gap=6,align_y=.Center,
        padding={14,0,4,0},fill=on?ui.tone(ctx,"chip"):{},radius=ui.metric(ctx,"radius_control")}) {
        if file.changed {
            checked:=kai_checked(st,file.path)
            if ui.checkbox(ctx,ui.id(ctx,"check"),&checked) {kai_check(st,file.path,checked)}
        } else {ui.spacer(ctx,ui.CHECKBOX_SIDE,ui.CHECKBOX_SIDE)}
        if conflict {ui.icon(ctx,open?.Chevron_Down:.Chevron_Right,ui.tone(ctx,"text_muted"),10)}
        slash:=strings.last_index_byte(file.path,'/')
        kai_row_names(ctx,file.path[slash+1:],slash>0?file.path[:slash]:"",ui.tone(ctx,"text"))
        if !conflict && file.locked_by=="" && st.merges[file.path].state!=.Retry {
            if ui.icon_button(ctx,ui.id(ctx,"discard"),.Revert,22,"ghost","Discard changes").clicked {
                kai_discard(s,file)
            }
        }
        tone:=file.mark=='A'?"success":conflict || file.mark=='D'?"danger":"text_muted"
        ui.label(ctx,string(mem.ptr_to_bytes(&file.mark)),ui.metric(ctx,"font_small"),ui.tone(ctx,tone))
    }
    if it.clicked && conflict {kai_unfold(s,open?"":file.path);return true}
    if open {
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,padding={34,1,4,5}}) {
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=4,
                fill=ui.tone(ctx,"danger_surface"),padding=ui.padding_all(7),radius=5}) {
                return kai_fields_build(s)
            }
        }
    }
    m:=st.merges[file.path]
    if !conflict && (file.locked_by!="" || m.state==.Stale || m.state==.Retry) {
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,align_y=.Center,gap=4,padding={20,0,4,4}}) {
            buf:[2*KAI_TEXT]u8
            stale:=m.state==.Stale
            text:=stale?"Newer on main":file.locked_by==""?"Waiting to lock":
                fmt.bprintf(buf[:],"Locked by %s · local only",file.locked_by)
            ui.text(ctx,text,ui.prose(ctx,ui.metric(ctx,"font_small"),ui.tone(ctx,"danger")),ui.GROW)
            if ui.button(ctx,ui.id(ctx,"lock_action"),{variant="field",height=24,
                size=ui.metric(ctx,"font_small"),label=stale?"Update from main":"Discard"}).clicked {
                if stale {kai_ask(s,"kai.pull",`{{"target":"main"}}`)} else {kai_discard(s,file)}
            }
        }
    }
    return false
}

// The fields in conflict of the file unfolded: ours and theirs, the one picked
// lit; or, for a file that is not an asset, its sides whole.
@(private)
kai_fields_build :: proc(s:^Session) -> bool {
    ctx:=s.gui.ctx
    st:=s.kai.state
    v:=&st.view
    path:=st.unfolded
    for &field,i in v.fields {
        ui.id_push(ctx,ui.id(ctx,"field",i))
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=2,padding={0,0,0,4}}) {
            kai_row_names(ctx,field.name!=""?field.name:field.path,field.name!=""?field.path:"",ui.tone(ctx,"text"))
            ours,theirs:=field.ours,field.theirs
            if field.kind==.Removed {
                ours=field.ours_has?"kept":"removed"
                theirs=field.theirs_has?"kept":"removed"
            } else if field.kind==.Table {
                ours,theirs="ours whole","theirs whole"
            }
            left,right:[256]u8
            ours=fmt.bprintf(left[:],"Ours: %s",ours)
            theirs=fmt.bprintf(right[:],"Theirs: %s",theirs)
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=4}) {
                if ui.button(ctx,ui.id(ctx,"ours"),{label=ours,variant="toggle",active=!st.picks[i],width=-1,height=ui.metric(ctx,"control")-6,size=ui.metric(ctx,"font_small"),tip="Ours: what this copy's parent has"}).clicked {st.picks[i]=false}
                if ui.button(ctx,ui.id(ctx,"theirs"),{label=theirs,variant="toggle",active=st.picks[i],width=-1,height=ui.metric(ctx,"control")-6,size=ui.metric(ctx,"font_small"),tip="Theirs: what the other side has"}).clicked {st.picks[i]=true}
            }
        }
        ui.id_pop(ctx)
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=3,direction=.Wrap}) {
        if !v.whole && ui.button(ctx,ui.id(ctx,"kai_resolve"),{label="Resolve",variant="accent",width=-1,center=true}).clicked {
            theirs:=make([dynamic]string,context.temp_allocator)
            for field,i in v.fields {if st.picks[i] {append(&theirs,field.path)}}
            if _,message,_:=kai_resolve(s,{file=path,fields=true,theirs=theirs[:]});message!="" {notify(s,message)}
            return true
        }
        if ui.button(ctx,ui.id(ctx,"kai_ours"),{label="Take ours",variant="field",width=-1,center=true}).clicked {
            if _,message,_:=kai_resolve(s,{file=path,whole=.Ours});message!="" {notify(s,message)}
            return true
        }
        if ui.button(ctx,ui.id(ctx,"kai_theirs"),{label="Take theirs",variant="field",width=-1,center=true}).clicked {
            if _,message,_:=kai_resolve(s,{file=path,whole=.Theirs});message!="" {notify(s,message)}
            return true
        }
    }
    return false
}

// Each occupied lane waits for one parent. A second child can join an
// existing lane. Only the graph gutter is compressed when many branches coexist.
Kai_Rail :: struct {
    lane:int,
    incoming,through,outgoing:u64,
    working:bool,
    center:f32,
    step:f32,
}

kai_graph :: proc(rows:[]Kai_Row,rails:[]Kai_Rail) -> (width:int) {
    pending:[KAI_LOG_ROWS]vcs.Revision
    for row,i in rows {
        g:=&rails[i]
        g^={working=row.working}
        for target,lane in pending {
            if target!={} {g.incoming|=u64(1)<<uint(lane)}
            if target==row.revision {g.lane=lane}
        }
        if pending[g.lane]!=row.revision {
            for target,lane in pending {if target=={} {g.lane=lane;break}}
        }
        pending[g.lane]={}
        g.through=g.incoming &~ (u64(1)<<uint(g.lane))
        width=max(width,g.lane+1)
        for parent,k in row.parents {
            visible:=false
            for next in rows[i+1:] {if next.revision==parent {visible=true;break}}
            if !visible {continue}
            dest:=-1
            for target,lane in pending {if target==parent {dest=lane;break}}
            if dest<0 && k==0 {dest=g.lane}
            if dest<0 {for target,lane in pending {if target=={} {dest=lane;break}}}
            if dest<0 {continue}
            pending[dest]=parent
            g.outgoing|=u64(1)<<uint(dest)
            width=max(width,dest+1)
        }
    }
    return
}

kai_lane_color :: proc(ctx:^ui.Context,lane:int) -> ui.Color {
    colors:=[4]ui.Color{ui.tone(ctx,"focus"),ui.tone(ctx,"success"),{235,176,100,255},{91,175,242,255}}
    return colors[lane%len(colors)]
}

kai_graph_draw :: proc(ctx:^ui.Context,r:ui.Rect,g:^Kai_Rail) {
    cy:=r.y+g.center
    cx:=r.x+11+f32(g.lane)*g.step
    if g.working {ui.draw_rect(ctx,{r.x,r.y,2,r.h},ui.tone(ctx,"accent"))}
    for lane:=0;lane<64 && (g.incoming|g.outgoing)>>uint(lane)!=0;lane+=1 {
        bit:=u64(1)<<uint(lane)
        x:=r.x+11+f32(lane)*g.step
        color:=kai_lane_color(ctx,lane)
        if g.incoming & bit!=0 {
            ui.draw_line(ctx,{x,r.y},{x,g.through & bit!=0?r.y+r.h:cy},1.8,color)
        }
        if g.outgoing & bit==0 {continue}
        bend:=min(17,r.h-g.center)
        points:=[5][2]f32{{cx,cy},{cx,cy+bend*0.22},{x,cy+bend*0.72},
            {x,cy+bend*0.92},{x,r.y+r.h}}
        ui.draw_polyline(ctx,points[:],1.8,kai_lane_color(ctx,max(lane,g.lane)))
    }
    color:=kai_lane_color(ctx,g.lane)
    ui.draw_circle(ctx,{cx,cy},5,ui.tone(ctx,"card"))
    if g.working {ui.draw_ring(ctx,{cx,cy},4.5,2,color)}
    else {ui.draw_circle(ctx,{cx,cy},4,color)}
}

@(private)
kai_log_row :: proc(s:^Session,row:^Kai_Row,g:^Kai_Rail) -> bool {
    ctx,st:=s.gui.ctx,s.kai.state
    id:=ui.id(ctx,"row")
    it:=ui.interact(ctx,id,{.Focusable})
    on:=ai_pointer_on(ctx,id)
    picked:=st.picked==row.revision
    height:=max(40,f32(len(row.tags))*18+4)
    g.center,g.step=height/2,min(18,48/f32(max(1,st.lanes-1)))
    fill:=row.working?ui.tone(ctx,"accent_soft"):picked?ui.tone(ctx,"chip_active"):on?ui.tone(ctx,"chip"):ui.Color{}
    ui.box_begin(ctx,{width=ui.GROW,height=ui.FIT,fill=fill,radius=5})
    defer ui.box_end(ctx,{})
    ui.canvas(ctx,ui.id(ctx,"rail"),ui.fixed(24+g.step*f32(st.lanes-1)),ui.GROW,
        {name=u64(User_Icon.Kai_Graph),data=mem.ptr_to_bytes(g)},{.Passive})
    ui.box_begin(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column})
    defer ui.box_end(ctx,{})
    if ui.box(ctx,{id=id,width=ui.GROW,height=ui.fixed(height),gap=5,align_y=.Center,padding={0,0,5,0}}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column}) {
            tone:=row.working?"focus":row.conflicts>0?"danger":"text"
            ui.label(ctx,row.title,ui.metric(ctx,"font_small"),ui.tone(ctx,tone),0,fade=true)
            ui.label(ctx,row.note,ui.metric(ctx,"font_caption"),ui.tone(ctx,"text_faint"),0,fade=true)
        }
        if row.working || len(row.tags)>0 {
            if ui.box(ctx,{width=ui.FIT,height=ui.FIT,direction=.Column,align_x=.End}) {
                if row.working {kai_tag(ctx,"Here",true,true,g.lane)}
                for tag in row.tags {kai_tag(ctx,tag,tag==st.view.branch,false,g.lane)}
            }
        }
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
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=4,direction=.Wrap,padding={0,2,KAI_ROW_PAD,4}}) {
            if ui.button(ctx,ui.id(ctx,"switch"),{label="Switch",variant="field",height=ui.metric(ctx,"control")-4,size=ui.metric(ctx,"font_small"),tip=row.here?"Puts the working copy on this commit":"Puts the working copy on this commit; download its files first"}).clicked {
                st.picked={}
                if message,_,_:=kai_switch(s,whole(row.revision));message!="" {notify(s,kai_display_message(st,message))}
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
                if _,message:=kai_amend(s,kai_typed(st.description[:],st.description_length));message!="" {notify(s,kai_display_message(st,message))} else {st.description_length=0}
                return true
            }
            if ui.button(ctx,ui.id(ctx,"drop"),{label="Drop",variant="field",height=ui.metric(ctx,"control")-4,size=ui.metric(ctx,"font_small"),tip="Takes this commit out of the log, if nobody has it yet"}).clicked {
                st.picked={}
                title:=strings.clone(row.title,context.temp_allocator)
                _,message:=kai_drop(s,whole(row.revision))
                notify(s,message!=""?kai_display_message(st,message):fmt.tprintf("Dropped %s",title))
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

@(private)
kai_tag :: proc(ctx:^ui.Context,name:string,active,here:bool,lane:int) {
    color:=kai_lane_color(ctx,active?0:lane)
    if ui.box(ctx,{width=ui.FIT,height=ui.fixed(18),gap=3,align_y=.Center,padding={5,0,5,0},
        fill=active?ui.color_alpha(color,36):{},radius=9}) {
        if !here {ui.icon(ctx,ui.icon_user(u8(User_Icon.Branch)),color,12)}
        ui.text(ctx,name,{size=ui.metric(ctx,"font_caption"),color=color,ellipsis=true,
            align_y=.Center},ui.fit(max=85),ui.fixed(16))
    }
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

kai_asset_badge :: proc(s:^Session,path:string,float:ui.Float={}) {
    if s.kai==nil || s.kai.team==nil {return}
    mine,locked:=s.kai.team.view.asset_locks[path]
    if !locked {return}
    ctx:=s.gui.ctx
    if ui.box(ctx,{width=ui.fixed(17),height=ui.fixed(17),float=float,radius=4,
        fill=ui.tone(ctx,"card"),align_x=.Center,align_y=.Center}) {
        ui.icon(ctx,ui.icon_user(u8(User_Icon.Lock)),ui.tone(ctx,mine?"focus":"text_muted"),12)
    }
}

// Who has an asset locked, as its tooltip says it; "" when nobody does.
kai_asset_holder :: proc(s:^Session,path:string) -> string {
    if s.kai==nil || s.kai.team==nil {return ""}
    mine,locked:=s.kai.team.view.asset_locks[path]
    if !locked {return ""}
    if mine {return "you"}
    holder,_:=kai_lock_of(s,kai_asset_path(s,path))
    return holder if holder!="" else "the team"
}

kai_asset_menu :: proc(s:^Session,path:string) {
    if kai_workspace(s)==nil || s.kai.team==nil {return}
    ctx:=s.gui.ctx
    mine,locked:=s.kai.team.view.asset_locks[path]
    if ui.menu_item(ctx,ui.id(ctx,"kai_asset_lock"),mine?"Release lock":"Lock file",
        {icon=ui.icon_user(u8(mine?User_Icon.Unlock:User_Icon.Lock)),
        disabled=locked && !mine || kai_request_busy(s)}) {
        kai_ask(s,"kai.lock",`{{"files":[%s],"release":%s}}`,
            kai_quote(kai_asset_path(s,path)),mine?"true":"false")
    }
}
