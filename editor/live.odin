package editor

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:time"
import "mirai:asset"
import "mirai:cook/workspace"
import "mirai:core"
import application "mirai:host"
import vcs "mirai:kai"
import "mirai:kai/remote"

import "mirai:project"
import "mirai:std/base"
import "mirai:store"
import "mirai:transport"

Live_Kind :: enum u8 {Code,Import}
Live_Change :: struct {
    path:string,
    before:store.Hash, // digest of the bytes on disk
    ancestor:store.Hash, // Kai object containing the original source
    data:[]u8,
}

// Owned by the window across project lifetimes. Nothing points into the old App.
Live_Open :: struct {
    started,stage:time.Tick,
    timing:Live_Timing,
    root:string,
    files:vcs.Tree_Export,
    outbox:Live_Outbox,
    lock:workspace.Lock,
    build_turn:workspace.Lock, // Held through the in-place switch.
    link:remote.Link,
    host:vcs.Key,
    session:transport.Key, // The last host session this guest connected to.
    revision:vcs.Revision,
    code:store.Hash,

    in_place:bool, // The build borrows the previous private checkout until the switch.
    kept:bool, // The session went on while this was prepared.
    sources:u64,
    scene:Live_Shared_Scene,
    asset_changes:[dynamic]string, // relative paths under assets/ changed in an in-place revision update
    cloned_root:string,            // local project folder pulled on join when absent locally
    library:application.Project_Library,
    world:u64, // Layout of the prepared library, hashed off the frame thread.
    allocator:runtime.Allocator,
    stamp:string,
    name:[COLLAB_NAME_BYTES]u8,
    client:u64,
    at:transport.Address,
    network:transport.Transport,
    udp:transport.Udp, // The guest keeps its bound port across builds, never its session keys.
}

// Measured on the guest, from the join request or the host's new-revision notice
// through applying the first snapshot, or through the switch of a session
// that continued. The host's build precedes that notice.
Live_Timing :: struct {
    prepare_ms,reuse_ms,build_ms,switch_ms,sync_ms,total_ms:f64,
    interrupted_ms:f64, // of total_ms, how long this guest could not edit
    reloaded:bool,
    continued:bool, // the connection and the World stayed: no new session or snapshot
}

@(private)
live_stage_ms :: proc(l:^Live_Open) -> f64 {
    before:=l.stage
    l.stage=time.tick_now()
    return time.duration_milliseconds(time.tick_diff(before,l.stage))
}

live_guest :: proc(s:^Session) -> bool {return s.live!=nil}

// A separate mirai-player reads the project's assets from disk, and a guest
// mounts them from the store: its game runs in this editor (Play, play.join).
LIVE_PLAYER_REFUSED :: "A live guest has no assets on disk for a separate player: play the session's game in this editor"

// A guest has no writable document path. The last snapshot names the scene
// by id, and the registry maps it to its path in the temporary project.
@(private)
live_document :: proc(s:^Session,r:^asset.Registry) -> (id:base.Asset_Id,relative:string) {
    d:=s.document
    if d==nil || r==nil {return}
    id=d.id
    if id=={} && d.previous!=nil {id=d.previous.doc.id}
    relative=document_path(d)
    if file,ok:=asset.registry_find(r,id);id!={} && ok {relative=file.path}
    return
}

@(private)
Live_Shared_Scene :: struct {
    path:string, // Project relative, including the assets folder.
    id:base.Asset_Id,
    content:u64, // The host's saved scene when the revision also changed its file.
}

@(private)
live_shared_scene :: proc(s:^Session) -> Live_Shared_Scene {
    r:=files_registry(s)
    id,relative:=live_document(s,r)
    if id=={} || s.document.prefab || live_assets_prefix(s)!=ASSETS_FOLDER ||
       !collab_file_path(r,relative,existing=true) {return {}}
    file,ok:=asset.registry_find_path(r,relative)
    if !ok || file.state!=.Asset || file.id!=id || file.kind!=asset.KIND_SCENE ||
       file.flags-{.Cooked}!={} || file.owner!={} {return {}}
    path:=project.path(ASSETS_FOLDER,relative,allocator=runtime.heap_allocator())
    return {path=path,id=id}
}

LIVE_WAIT_PLAY :: "Wait for the host's build and scene before starting Play"

@(private)
live_waiting :: proc(s:^Session) -> bool {
    if !live_guest(s) {return false}
    st:=collab_state(s)
    return st==nil || st.role!=.Guest || st.phase!=.Joined || st.revision!=s.live.revision
}

@(private)
live_build_release :: proc(l:^Live_Open) {
    workspace.lock_release(&l.build_turn)
    delete(l.stamp,runtime.heap_allocator())
    delete(l.scene.path,runtime.heap_allocator())
    for path in l.asset_changes {delete(path,runtime.heap_allocator())}
    delete(l.asset_changes)
    l.stamp,l.scene,l.asset_changes="",{},nil
}

live_dispose :: proc(l:^Live_Open,next:^Live_Open=nil) {
    if l==nil {return}
    context.allocator=runtime.heap_allocator()
    if l.library.handle!=nil {application.project_library_unload(&l.library,l.allocator)}
    live_build_release(l)
    delete(l.link.server)
    delete(l.cloned_root)
    l.cloned_root=""
    if next!=nil {
        next.udp=l.udp
        if next.in_place {
            next.root,next.files,next.lock=l.root,l.files,l.lock
            free(l)
            return
        }
    } else {transport.udp_close(&l.udp)}
    vcs.export_free(&l.files)
    if l.root!="" {live_checkout_release(l.root,&l.lock)}
    free(l)
}

// The original project remains an ordinary editor until its last flush succeeds.
live_prepare :: proc(
    s:^Session,link:remote.Link,who,name:string,at:transport.Address,network:transport.Transport,
    host:=vcs.Key{},revision:=vcs.Revision{},kept:=false,
    local_root:="",clone_folder:="",same_project:=true,
) -> Collab_Error {
    started:=time.tick_now()
    c:=collab_of(s)
    if c.pending!=nil || s.live_next!=nil {return .Busy}
    if !live_guest(s) {
        if s.mode!=.Edit {return .Playing}
        if ai_working_count(s)>0 {return .Agents}
        if why:=live_flush(s);why!="" {notify(s,why);return .Working}
    }
    l,e:=new(Live_Open,runtime.heap_allocator())
    if e!=nil {return .Working}
    l.started,l.stage=started,started
    l.link,l.at,l.network=link,at,network
    l.link.server=strings.clone(link.server,runtime.heap_allocator())
    l.host,l.revision,l.kept=host,revision,kept
    l.allocator=s.libraries.allocator
    l.in_place=s.live!=nil && s.live.lock.held && s.live.root==s.project_root &&
        s.live.host==host && s.live.link==link && s.live.revision!={} &&
        s.build!=nil && !build_busy(s.build) && !s.build.reload && import_busy(s)==""
    if l.in_place {l.scene=live_shared_scene(s)}

    l.client=collab_client(c)
    collab_name_set(s,name)
    l.name=c.name
    job,err:=new(Collab_Link)
    if err!=nil {live_dispose(l);return .Working}
    _,job.server_key,_=vcs.server_parse(link.server)
    job.s,job.repo,job.prepare=&s.store,link.repo,l
    job.previous=s.live
    if job.previous==nil && same_project {
        job.seed=live_export_source(s)
        if w:=kai_workspace(s);w!=nil {job.local_rev=vcs.repo_working(&w.repo)}
    }
    build_root:=local_root if local_root!="" else (s.project_root if same_project else "")
    job.engine,job.runs,job.build_root=s.engine_root,engine_folder_here(s),build_root
    if clone_folder!="" {job.clone_folder=strings.clone(clone_folder,runtime.heap_allocator())}
    job.who_length=copy(job.who[:],who)
    if !collab_link_start(job) {
        live_dispose(l)
        collab_link_free(job)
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
        if l.cloned_root!="" {projects_remember_folder(s,l.cloned_root)}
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
    live_build_release(l)
    l.timing.switch_ms=live_stage_ms(l)
    c:=collab_of(s)
    c.client=l.client
    st,error:=collab_start(s,.Guest,0,base.text_get(l.name[:]),l.link,l.network)
    if error!=.None {
        base.text_set(c.failure[:],collab_error_text(error))
        notify(s,collab_error_text(error))
        s.live_return=true
        return
    }
    st.live.outbox,l.outbox=l.outbox,{}
    st.phase,st.self,st.at=.Connecting,0xff,l.at
    st.revision,st.host_key,st.code=l.revision,l.host,l.code
    if !collab_link_begin(s,st,false) {collab_end(st,"The server connection could not start")}
}

@(private)
live_download :: proc(job:^Collab_Link,machine:^remote.Machine,se:^remote.Session) {
    l:=job.prepare
    if job.clone_folder!="" {
        if why:=live_clone_local(job,machine);why!="" {
            collab_link_say(job,.Failed,why)
            delete(why)
            return
        }
        l.cloned_root=strings.clone(job.clone_folder,runtime.heap_allocator())
    }
    if l.in_place {
        updated,problem:=live_update_build(se,job)
        if problem!="" {
            collab_link_say(job,.Failed,problem)
            delete(problem)
            return
        }
        if updated {collab_link_say(job,.Found);return}
        l.in_place=false
    }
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

// The host stands on another revision. keep: its World layout is the one
// this guest has, so the session goes on while the guest builds, and the
// switch needs no snapshot. The latest revision wins: a build under way for
// an earlier one is cancelled, which restores the sources it changed.
@(private)
live_rejoin :: proc(s:^Session,st:^Collab_State,revision:vcs.Revision,keep:=false) {
    if !live_guest(s) || st.role!=.Guest || revision==st.revision {return}
    l:=s.live
    c:=collab_of(s)
    runs_stop(s)
    player_launch_stop(s)
    // A build that just ended switches first. Its sources are already in place.
    if c.pending!=nil {live_prepare_poll(s,c)}
    live_cancel(c)
    if s.live_return {return}
    if keep && st.phase==.Joined {
        st.revision,st.kept=revision,true
        live_follow(s,st)
        return
    }
    // A build waiting for its switch reconnects there and is told this revision.
    if s.live_next==nil {
        if error:=live_prepare(s,l.link,"",base.text_get(l.name[:]),l.at,l.network,l.host,revision);error!=.None {
            collab_end(st,collab_error_text(error))
            return
        }
    }
    collab_end(st,"The host rebuilt the project. Reconnecting...")
}

// A kept guest builds the revision its host named last, behind the session.
@(private)
live_follow :: proc(s:^Session,st:^Collab_State) {
    l:=s.live
    if !st.kept || st.phase!=.Joined || st.revision==l.revision ||
       s.live_next!=nil || collab_of(s).pending!=nil {return}
    if error:=live_prepare(s,l.link,"",base.text_get(l.name[:]),l.at,l.network,l.host,st.revision,true);error!=.None {
        collab_end(st,collab_error_text(error))
    }
}

// The library of the host's revision runs on the World this guest has. It
// says so on the connection it kept, and its edits never stopped.
@(private)
live_switched :: proc(s:^Session,st:^Collab_State,next:^Live_Open,began:time.Tick) {
    l:=s.live
    l.revision,l.code,l.session=next.revision,next.code,next.session
    l.started,l.stage,l.timing=next.started,next.stage,next.timing
    live_dispose(next)
    st.code=l.code
    collab_hello_send(s,st,l.revision)
    t:=&l.timing
    t.switch_ms=live_stage_ms(l)
    t.total_ms=time.duration_milliseconds(time.tick_diff(l.started,l.stage))
    t.interrupted_ms=time.duration_milliseconds(time.tick_diff(began,l.stage))
    t.continued=true
    live_follow(s,st)
}

// Publish a new base only after the host has loaded a successful build.
live_built :: proc(s:^Session) {
    st:=collab_state(s)
    if st==nil || st.role!=.Host {return}
    // A revision is going up. This build is compared once it is there.
    if st.phase!=.Joined {st.built_late=st.phase==.Updating;return}
    st.built_late=!kai_files_settled(s) || kai_job_holds_project(s)
    if st.built_late {return}
    hash,ok:=live_code_hash(s.project_root)
    if !ok || code_changed(s) {
        collab_end(st,"The sources changed during the build. Build again before sharing.")
        return
    }
    layout,world:=collab_layout_hash(s.info),core.world_layout_hash(s.info)
    if st.code==hash && st.layout==layout && !st.build_pending {return}
    rev,error:=live_build_revision(s,st)
    if error!=.None {
        collab_end(st,fmt.tprintf("The new build could not be shared: %s",collab_error_text(error)))
        return
    }
    if st.code==hash && st.layout==layout {
        live_activation_end(s,st,"")
        return
    }
    if rev=={} || rev==st.revision {
        collab_end(st,"The new build has no matching Kai revision")
        return
    }
    if st.build_pending {live_activation_end(s,st,"")}
    // Guests of an unchanged World keep their connection and build behind
    // it. What they were told of the journal and the files still stands.
    kept:=st.layout==layout && st.world==world
    if kept {
        for path in st.changed_files {delete(path)}
        clear(&st.changed_files)
    } else {
        collab_files_free(st)
        collab_tables_free(st)
        collab_tables_build(s,st)
        st.epoch=s.edits.epoch
    }
    st.code,st.layout,st.world=hash,layout,world
    st.phase,st.publish_at=.Updating,time.tick_now()
    for &p,i in st.peers {
        if i==0 {continue}
        if kept && p.joined && !p.obsolete {p.behind=true} else {p.joined,p.obsolete,p.behind=false,true,false}
    }
    collab_publish(st,rev)
}
