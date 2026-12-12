package editor

import "base:runtime"
import "core:fmt"
import "mirai:cook/workspace"
import vcs "mirai:kai"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:std/base"
import "mirai:store"

Live_Kind :: enum u8 {Code,Import}
Live_Change :: struct {path:string,before:store.Hash,data:[]u8}

// Owned by the window across project lifetimes. Nothing points into the old App.
Live_Open :: struct {
    root:string,
    files:vcs.Tree_Export,
    lock:workspace.Lock,
    link:remote.Link,
    host:vcs.Key,
    revision:vcs.Revision,
    code:store.Hash,
    name:[COLLAB_NAME_BYTES]u8,
    client:u64,
    at:wire.Address,
    transport:wire.Transport,
}

live_guest :: proc(s:^Session) -> bool {return s.live!=nil}

live_dispose :: proc(l:^Live_Open) {
    if l==nil {return}
    context.allocator=runtime.heap_allocator()
    vcs.export_free(&l.files)
    if l.root!="" {live_checkout_release(l.root,&l.lock)}
    free(l)
}

// The original project remains an ordinary editor until its last flush succeeds.
live_prepare :: proc(s:^Session,link:remote.Link,who,name:string,at:wire.Address,transport:wire.Transport,host:=vcs.Key{},revision:=vcs.Revision{}) -> Collab_Error {
    c:=collab_of(s)
    if c.pending!=nil || s.live_next!=nil {return .Busy}
    if !live_guest(s) {
        if s.mode!=.Edit {return .Playing}
        if why:=live_flush(s);why!="" {notify(s,why);return .Working}
    }
    l,e:=new(Live_Open,runtime.heap_allocator())
    if e!=nil {return .Working}
    l.link,l.at,l.transport=link,at,transport
    l.host,l.revision=host,revision
    l.client=collab_client(c)
    collab_name_set(c,name)
    l.name=c.name
    job,err:=new(Collab_Link)
    if err!=nil {live_dispose(l);return .Working}
    job.s,job.org,job.repo,job.prepare=&s.store,link.org,link.repo,l
    job.previous=s.live
    job.engine,job.runs=s.engine_root,engine_folder_here(s)
    job.who_length=copy(job.who[:],who)
    if !collab_link_start(job) {
        live_dispose(l)
        free(job)
        return .Transport
    }
    c.pending=job
    c.failure={}
    return .None
}

@(private)
live_prepare_poll :: proc(s:^Session,c:^Collab) {
    job:=c.pending
    step,why:=collab_link_step(job)
    if step==.Working {return}
    l:=job.prepare
    c.pending=nil
    collab_link_free(job)
    if step==.Found && why=="" {
        s.live_next=l
        return
    }
    live_dispose(l)
    base.text_set(c.failure[:],why)
    notify(s,why)
    if live_guest(s) {s.live_return=true}
}

live_cancel :: proc(c:^Collab) {
    if c.pending==nil {return}
    l:=c.pending.prepare
    collab_link_free(c.pending)
    c.pending=nil
    live_dispose(l)
}

// The second connection asks only for the pinned host, never a new name lookup.
live_opened :: proc(s:^Session) {
    l:=s.live
    c:=collab_of(s)
    c.client=l.client
    st,error:=collab_start(s,.Guest,0,base.text_get(l.name[:]),l.link,l.transport)
    if error!=.None {
        base.text_set(c.failure[:],collab_error_text(error))
        notify(s,collab_error_text(error))
        s.live_return=true
        return
    }
    st.phase,st.self,st.at=.Connecting,0xff,l.at
    st.revision,st.host_key,st.code=l.revision,l.host,l.code
    if !collab_link_begin(s,st,false) {collab_end(st,"The server connection could not start")}
}

@(private)
live_download :: proc(job:^Collab_Link,se:^remote.Session) {
    l:=job.prepare
    root,why:=live_checkout(se,job)
    l.root=root
    if why!="" {
        collab_link_say(job,.Failed,why)
        delete(why)
        return
    }
    code,ok:=live_code_hash(root)
    if !ok {collab_link_say(job,.Failed,"The session sources could not be read");return}
    l.code=code
    collab_link_say(job,.Found)
}

@(private)
live_rejoin :: proc(s:^Session,st:^Collab_State,revision:vcs.Revision) {
    if !live_guest(s) || st.role!=.Guest || revision=={} || revision==st.revision {return}
    l:=s.live
    if collab_in_game(s) {play_plugin_stop(s)}
    if error:=live_prepare(s,l.link,"",base.text_get(l.name[:]),l.at,l.transport,l.host,revision);error!=.None {
        collab_end(st,collab_error_text(error))
        return
    }
    // Give the outgoing adapters their shutdown interval during the build.
    ai_workers_stop(s,AI_CODEX,all=true)
    collab_end(st,"The host rebuilt the project. Reconnecting...")
}

// Publish a new base only after the host has loaded a successful build.
live_built :: proc(s:^Session) {
    st:=collab_state(s)
    if st==nil || st.role!=.Host || st.phase!=.Joined {return}
    hash,ok:=live_code_hash(s.project_root)
    if !ok || code_changed(s) {
        collab_end(st,"The sources changed during the build. Build again before sharing.")
        return
    }
    st.build_pending=false
    if st.code==hash && st.layout==collab_layout_hash(s.info) {return}
    w,why:=kai_prepare(s)
    if w==nil {
        collab_end(st,fmt.tprintf("The new build could not be shared: %s",why))
        return
    }
    rev:=vcs.repo_working(&w.repo)
    if rev=={} || rev==st.revision {
        collab_end(st,"The new build has no matching Kai revision")
        return
    }
    collab_files_free(st)
    collab_tables_free(st)
    collab_tables_build(s,st)
    st.code,st.layout=hash,collab_layout_hash(s.info)
    st.phase=.Updating
    st.epoch=s.edits.epoch
    for &p,i in st.peers {if i!=0 {p.joined,p.obsolete=false,true}}
    collab_publish(st,rev)
}
