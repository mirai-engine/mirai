package editor

import "core:fmt"
import "mirai:editor/history"
import "mirai:platform"
import "mirai:std/base"
import "mirai:std/subprocess"

// Only data owned outside an App can survive a project replacement.
Editor_Window :: struct {
    platform:^platform.Platform,
    api:^Api_State,
    live:^Live_Open,
    tabs:[]u8,
    failure:[256]u8,
    starts:bool,
    started:subprocess.Process,
}

// The original project still owns all edits until the last frame of the join.
live_flush :: proc(s:^Session) -> string {
    if s.live!=nil {return "Leave the current session before joining"}
    if playing(s) {return "Stop Play before joining"}
    if st:=api_state(s);st!=nil && st.transaction {return "Finish the edit transaction before joining"}
    if ai_working_count(s)>0 {return "Wait for the agents to finish before joining"}
    if s.build!=nil && (build_busy(s.build) || s.build.reload) {return "Wait for Build to finish before joining"}
    if why:=import_busy(s);why!="" {return why}
    if s.app.platform!=nil && platform.dialog_pending(s.app.platform) {return "Close the file dialog before joining"}
    if s.settings_project.unsaved {return "Finish editing project settings before joining"}
    if s.settings_unsaved && !settings_save(s,s.settings_layer) {
        s.settings_unsaved=true
        return "Settings could not be saved"
    }
    if why:=live_flush_tab(s,true);why!="" {return why}
    for &tab,index in s.documents {
        if index==s.active_document {continue}
        document_tab_exchange(s,&tab)
        defer document_tab_exchange(s,&tab)
        if why:=live_flush_tab(s,false);why!="" {return why}
    }
    return ""
}

@(private)
live_flush_tab :: proc(s:^Session,active:bool) -> string {
    if !history.edits_commit(s.edits,edited_world(s),s.selection) && s.edits.error!=.No_Change {
        return history.edits_error_text(s.edits.error)
    }
    d:=s.document
    if d.stale || history.edits_scene_state(s.edits)!=d.written {
        if document_file(d)=="" {return "Save the untitled document before joining"}
        if s.app.assets==nil {return document_error_text(.No_Assets)}
    }
    // The active tab writes any held assets before the scenes that refer to them.
    if active {
        if !files_flush(s,true) {return "Finish editing and save the project before joining"}
    } else if why:=document_flush(s);why!=.None {
        return fmt.tprintf("%s: %s",document_title(d),document_error_text(why))
    }
    return ""
}

// Commands or API calls in the same frame may have changed the document.
@(private)
live_replace :: proc(s:^Session,owner:^Editor_Window) -> bool {
    if s.live!=nil {return true}
    why:=live_flush(s)
    if why=="" {
        data,ok:=documents_snapshot(s,context.allocator)
        if ok {owner.tabs=data;return true}
        why="The document tabs could not be kept"
    }
    base.text_set(collab_of(s).failure[:],why)
    notify(s,why)
    live_dispose(s.live_next)
    s.live_next=nil
    return false
}

// The checkout and its connection are gone when the next collab.status arrives.
@(private)
live_return_reason :: proc(s:^Session,owner:^Editor_Window) {
    c:=collab_of(s)
    owner.failure=c.failure
    if c.failure[0]==0 && c.state!=nil && c.state.phase==.Ended {
        base.text_set(owner.failure[:],c.state.reason)
    }
}
