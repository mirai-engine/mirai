package editor

import "core:fmt"
import "core:strings"
import vcs "mirai:kai"
import "mirai:ui"

// The Kai tab of the left panel, in two views. Changes: the working change
// with its description, what it changed, each file with a check of whether
// Commit takes it, a file in conflict unfolded into its fields with the side
// each takes, the bookmarks (the workspace's, the org's and the newest commit
// of each other machine) and the log. Commit closes the working change and
// shares it with the org's machines without moving main (kai.commit). Undo
// takes back the newest operation; a click on a change of the log shows the
// files it changed, each of which opens what the change did to it
// (kai_detail.odin), and its button, or a click on a shared bookmark or a
// commit, starts a new change on it; a change whose files stay on the org's
// server says so. A file another device locked in the org says who holds it.
// Publish to main commits, uploads to the org's server and moves the
// repository's main for its org (kai.publish), as a job whose line shows how
// far it is. Team is the machine's
// (kai_team_panel.odin). It draws what kai_read and kai_team_read left: a
// frame reads nothing of the repository. A project with no workspace uses no
// version control, and the tab offers Enable Kai (kai.init).

KAI_HEAD :: 22
KAI_ROW_PAD :: 4

kai_panel_build :: proc(s:^Session,width,room:f32) {
    ctx:=s.gui.ctx
    w:=kai_workspace(s)
    if w==nil {
        if kai_job_holds_project(s) {
            kai_job_build(s,true)
            return
        }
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
    st.width=width
    kai_tabs_build(s)
    t:=s.kai.team
    if st.tab==.Team {
        if t==nil {return}
        if ui.scroll_area(ctx,ui.id(ctx,"kai_team_scroll"),&t.scroll,{width=ui.GROW,height=ui.GROW,direction=.Column,gap=4}) {kai_team_build(s,false)}
        return
    }
    if st.detail.open {
        kai_detail_build(s)
        return
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(ui.metric(ctx,"control")),gap=6,align_y=.Center}) {
        ui.icon(ctx,ui.icon_user(u8(User_Icon.Branch)),ui.tone(ctx,"text_muted"),14)
        // The id takes the room the button leaves: a spacer beside it would halve that room.
        ui.label(ctx,v.title,ui.metric(ctx,"font"),ui.tone(ctx,"text"),0,fade=true)
        label:=v.redo?"Redo":"Undo"
        if ui.button(ctx,ui.id(ctx,"kai_undo"),{label=label,icon=.Revert,icon_size=12,variant="field",disabled=v.operation==""}).clicked {
            if _,message:=kai_undo(s);message!="" {notify(s,message)}
        }
    }
    ui.text_field(ctx,ui.id(ctx,"kai_description"),st.description[:],&st.description_length,{placeholder=v.description!=""?v.description:"Describe the change",multiline=true,rows=3,live=true})
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6}) {
        typed:=strings.trim_space(string(st.description[:st.description_length]))
        if ui.button(ctx,ui.id(ctx,"kai_describe"),{label="Describe",variant="field",width=-1,center=true,disabled=typed==""}).clicked {
            if message:=kai_describe(s,vcs.repo_working(&w.repo),typed);message!="" {notify(s,message)} else {st.description_length=0}
        }
        if ui.button(ctx,ui.id(ctx,"kai_commit"),{label="Commit",variant="accent",width=-1,center=true}).clicked {
            message,ok:=kai_commit_checked(s,typed)
            notify(s,message)
            if ok {st.description_length=0}
        }
    }
    kai_publish_build(s)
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
            kai_file_row(s,&file)
            if file.mark=='C' && file.path==st.unfolded {kai_fields_build(s)}
            ui.id_pop(ctx)
        }
        shared:=t!=nil && t.view.org>=0
        mark_count:=len(v.bookmarks)+(shared?len(t.view.shared):0)
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(KAI_HEAD),gap=6,align_y=.Center,padding={0,0,KAI_ROW_PAD,0}}) {
            ui.label(ctx,"BOOKMARKS",ui.metric(ctx,"font_caption"),ui.tone(ctx,"text_caption"))
            if mark_count>0 {
                text:[16]u8
                ui.label(ctx,fmt.bprintf(text[:],"%d",mark_count),ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))
            }
            ui.spacer(ctx)
            if ui.button(ctx,ui.id(ctx,"kai_branch_new"),{label="New branch",variant="ghost",height=KAI_HEAD-2,size=ui.metric(ctx,"font_small"),tip="Create a bookmark on the current change"}).clicked {
                st.branch_adding=!st.branch_adding
                if !st.branch_adding {st.branch_name_length=0}
            }
        }
        if st.branch_adding {
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,align_y=.Center,padding={KAI_ROW_PAD,2,KAI_ROW_PAD,4}}) {
                ui.text_field(ctx,ui.id(ctx,"kai_branch_name"),st.branch_name[:],&st.branch_name_length,{placeholder="Branch name",live=true})
                name:=strings.trim_space(string(st.branch_name[:st.branch_name_length]))
                if ui.button(ctx,ui.id(ctx,"kai_branch_create"),{label="Create",variant="accent",height=ui.metric(ctx,"control")-2,size=ui.metric(ctx,"font_small"),disabled=name==""}).clicked {
                    if message:=kai_bookmark(s,name,vcs.repo_working(&w.repo));message!="" {
                        notify(s,message)
                    } else {
                        st.branch_name_length=0
                        st.branch_adding=false
                    }
                }
            }
        }
        for b in v.bookmarks {
            if ui.box(ctx,{width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),gap=8,align_y=.Center,padding={KAI_ROW_PAD,0,KAI_ROW_PAD,0}}) {
                ui.label(ctx,b,ui.metric(ctx,"font_small"),ui.tone(ctx,"text"),0,fade=true)
            }
        }
        if shared {kai_shared_build(s)}
        kai_head(ctx,"LOG",len(v.rows))
        for &row,i in v.rows {
            ui.id_push(ctx,ui.id(ctx,"change",i))
            reloaded:=kai_log_row(s,&row)
            ui.id_pop(ctx)
            if reloaded {break}
        }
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

// A changed file: its check, name and folder, and its mark; one in conflict
// unfolds into its fields. A conflict of the parents the change did not touch
// has no check: no new change closes it.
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
        rest:=slash>0?file.path[:slash]:""
        if file.locked_by!="" {rest=fmt.tprintf("locked by %s",file.locked_by)}
        kai_row_names(ctx,file.path[slash+1:],rest,ui.tone(ctx,file.locked_by!=""?"danger":"text"))
        tone:="text_muted"
        switch file.mark {
        case 'A': tone="success"
        case 'D','C': tone="danger"
        }
        letter:=[1]u8{file.mark}
        ui.label(ctx,string(letter[:]),ui.metric(ctx,"font_small"),ui.tone(ctx,tone))
        if it.clicked && conflict {kai_unfold(s,s.kai.state.unfolded==file.path?"":file.path)}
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
                if ui.button(ctx,ui.id(ctx,"ours"),{label=ours,variant=st.picks[i]?"ghost":"field",width=-1,height=ui.metric(ctx,"control")-6,size=ui.metric(ctx,"font_small")}).clicked {st.picks[i]=false}
                if ui.button(ctx,ui.id(ctx,"theirs"),{label=theirs,variant=st.picks[i]?"field":"ghost",width=-1,height=ui.metric(ctx,"control")-6,size=ui.metric(ctx,"font_small")}).clicked {st.picks[i]=true}
            }
        }
        ui.id_pop(ctx)
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,padding={22,0,KAI_ROW_PAD,6}}) {
        if !v.whole && ui.button(ctx,ui.id(ctx,"kai_resolve"),{label="Resolve",variant="accent",width=-1,center=true}).clicked {
            theirs:=make([dynamic]string,context.temp_allocator)
            for field,i in v.fields {if st.picks[i] {append(&theirs,field.path)}}
            if message:=kai_resolve(s,path,.Fields,theirs[:]);message!="" {notify(s,message)}
            return
        }
        if ui.button(ctx,ui.id(ctx,"kai_ours"),{label="Take ours",variant="field",width=-1,center=true}).clicked {
            if message:=kai_resolve(s,path,.Ours,nil);message!="" {notify(s,message)}
            return
        }
        if ui.button(ctx,ui.id(ctx,"kai_theirs"),{label="Take theirs",variant="field",width=-1,center=true}).clicked {
            if message:=kai_resolve(s,path,.Theirs,nil);message!="" {notify(s,message)}
        }
    }
}

// A change of the log: its id, description and bookmarks; a click unfolds
// Checkout (for older commits) and the files it changed. Returns true when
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
        ui.label(ctx,row.change[:min(len(row.change),8)],ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))
        text:=row.description!="" ? row.description : "(no description)"
        if cut:=strings.index_byte(text,'\n');cut>=0 {text=text[:cut]}
        rest:=row.bookmarks
        if !row.here {rest=rest!=""?fmt.tprintf("%s · files on the server",rest):"files on the server"}
        kai_row_names(ctx,text,rest,row.conflicts>0?ui.tone(ctx,"danger"):ui.tone(ctx,"text"))
    }
    if it.clicked {
        st.picked=picked?{}:row.revision
        kai_read(s)
        return true
    }
    if !picked {return false}
    if !row.working {
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,padding={KAI_ROW_PAD+12,2,KAI_ROW_PAD,4}}) {
            if !row.here {
                if ui.button(ctx,ui.id(ctx,"fetch"),{label="Fetch files",variant="field",height=ui.metric(ctx,"control")-4,size=ui.metric(ctx,"font_small"),tip="Bring the files of this change from the org's server"}).clicked {
                    kai_ask(s,"kai.fetch",`{{"change":%s}}`,kai_quote(row.change))
                }
            } else if ui.button(ctx,ui.id(ctx,"checkout"),{label="Checkout",variant="field",height=ui.metric(ctx,"control")-4,size=ui.metric(ctx,"font_small"),tip="Check out this change as a new working copy"}).clicked {
                parents:=[1]vcs.Revision{row.revision}
                st.picked={}
                if message:=kai_new(s,parents[:],"");message!="" {notify(s,message)}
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

// A file a change changed, indented under it: its name, folder and mark; true when it is clicked.
@(private)
kai_file_open_row :: proc(ctx:^ui.Context,file:^Kai_File,picked:=false) -> bool {
    row:=ui.id(ctx,"row")
    it:=ui.interact(ctx,row,{.Focusable})
    on:=ai_pointer_on(ctx,row)
    if ui.box(ctx,{id=row,width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),gap=8,align_y=.Center,padding={KAI_ROW_PAD+12,0,KAI_ROW_PAD,0},fill=picked?ui.tone(ctx,"chip_active"):on?ui.tone(ctx,"chip"):{},radius=ui.metric(ctx,"radius_control")}) {
        slash:=strings.last_index_byte(file.path,'/')
        kai_row_names(ctx,file.path[slash+1:],slash>0?file.path[:slash]:"",ui.tone(ctx,"text"))
        letter:=[1]u8{file.mark}
        ui.label(ctx,string(letter[:]),ui.metric(ctx,"font_small"),ui.tone(ctx,file.mark=='A'?"success":file.mark=='M'?"text_muted":"danger"))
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
