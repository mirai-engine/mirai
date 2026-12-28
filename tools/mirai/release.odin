package main

import "base:runtime"
import "core:crypto"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:thread"
import "core:time"
import "mirai:cook/build"
import ka "mirai:cook/kai"
import "mirai:cook/workspace"
import "mirai:editor/api"
import "mirai:kai"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:online"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:std/subprocess"
import "mirai:store"

RELEASE_USAGE :: "release status | publish [--target all|TARGET[,TARGET]] [--visibility public|private] [--dev|--release] [--shipped [TARGET=]DIR]... [--play-service host:port] [--drop-targets] [--allow-duplicate-name] | play [--release ID] [--install-root DIR] [--no-launch] | rollback ID | remove GAME_ID [--operator SECRET [--allow]] | list [--project P] [--server host:port#key]"+"\n    "+GAME_TARGET_USAGE

RELEASE_NET_VERSION :: wire.LAYOUT_VERSION

Release_Options :: struct {
    server,visibility,mode,shipped,release,install_root:string,
    additional:[online.Release_Target]string,
    play_service,target,operator:string,
    allow,no_launch,drop_targets,allow_duplicate_name:bool,
}

Release_State :: struct {
    game_id,last_release_id,last_inputs_digest,server,visibility,mode:string,
    sources:[3]struct {folder,digest:string,windows:bool},
    play:string,
    published:[3]bool,
}

Release_Result :: struct {
    game_id,release_id,visibility,mode,action,server:string,
    can_play,update_needed:bool,
    releases:[]string,
    installed_dir,saves_dir,publisher:string,
    download_bytes:[4]i64,
    published:[3]bool,
}

release_hex :: proc(bytes:[]u8) -> string {
    return string(hex.encode(bytes,context.temp_allocator))
}

release_parse :: proc(args:[]string) -> (verb,owner,machine:string,p:Release_Options,ok:bool) {
    if len(args)==0 {return}
    verb=args[0]
    i:=1
    switch verb {
    case "status","publish","play","list":
    case "rollback","remove":
        if i==len(args) {return}
        p.release=args[i]
        i+=1
    case: return
    }
    folder:="."
    for ;i<len(args);i+=1 {
        flag:=args[i]
        if flag=="--drop-targets" && verb=="publish" {p.drop_targets=true;continue}
        if flag=="--allow-duplicate-name" && verb=="publish" {p.allow_duplicate_name=true;continue}
        if (flag=="--dev" || flag=="--release") && verb=="publish" {
            if p.mode!="" {return}
            p.mode=flag=="--release"?"release":"dev"
            continue
        }
        if flag=="--no-launch" && verb=="play" {p.no_launch=true;continue}
        if flag=="--allow" && verb=="remove" {p.allow=true;continue}
        i+=1
        if i>=len(args) || args[i]=="" || strings.has_prefix(args[i],"--") {return}
        value:=args[i]
        switch {
        case flag=="--project": folder=value
        case flag=="--store": machine=project.path_absolute(value,context.temp_allocator)
        case flag=="--server": p.server=value
        case flag=="--visibility" && verb=="publish" && (value=="private" || value=="public"):
            p.visibility=value
        case flag=="--target" && verb=="publish":
            if p.target!="" || game_targets(value)=={} {return}
            p.target=value
        case flag=="--shipped" && verb=="publish":
            dest:=&p.shipped
            path:=value
            if name,sep,dir:=strings.partition(value,"=");sep!="" {
                targets:=online.RELEASE_TARGETS
                dest=nil
                for target_name,target in targets {
                    if name!=target_name {continue}
                    dest=target==build.release_target()?&p.shipped:&p.additional[target]
                    break
                }
                if dest==nil || dir=="" {return}
                path=dir
            }
            if dest^!="" {return}
            dest^=project.path_absolute(path,context.temp_allocator)
            if dest^=="" {return}
        case flag=="--play-service" && verb=="publish":
            if p.play_service!="" || !wire.play_service_valid(value) {return}
            p.play_service=value
        case flag=="--release" && verb=="play": p.release=value
        case flag=="--operator" && verb=="remove": p.operator=value
        case flag=="--install-root" && verb=="play":
            p.install_root=project.path_absolute(value,context.temp_allocator)
            if p.install_root=="" {return}
        case: return
        }
    }
    if (p.target!="" || p.mode!="") && (p.shipped!="" || p.additional!={}) {return}
    if p.allow && p.operator=="" {return}
    owner=project_of(folder,context.temp_allocator)
    ok=true
    return
}

cmd_release :: proc(root:string,args:[]string) -> int {
    verb,owner,machine,p,ok:=release_parse(args)
    if !ok {
        fmt.eprintfln("Usage: mirai %s",RELEASE_USAGE)
        fmt.eprintln("Publish keeps omitted platforms unless --drop-targets is set.")
        return 2
    }
    if verb=="remove" {
        if why:=release_take_out(machine,p);why!="" {fmt.eprintfln("mirai release remove: %s",why);return 1}
        fmt.println(p.allow?"The game may be published again.":"The game is out of the server. What people installed stays with them.")
        return 0
    }
    if owner=="" {fmt.eprintln("Pass --project with a folder containing project.mirai");return 1}
    writer:workspace.Lock
    defer workspace.lock_release(&writer)
    if verb=="publish" || verb=="rollback" {
        if file,open:=session_find(owner);open {
            if !project.path_same(owner,file.project) {fmt.eprintln("Stale editor port file");return 1}
            // Only the editor's own child may work under its existing writer lock.
            lineage:=workspace.process_lineage()
            if !slice.contains(lineage,file.pid) {
                c:=Connection{root=root,near=owner,port=file.port,timeout_ms=3600000,
                              agent=agent_environment(),client=client_environment()}
                current,e,called:=rpc_call_waiting(c,"author.revision","{}",1)
                if !called {return rpc_fail(e)}
                revision:api.Author_Revision
                if serial.text_decode(current,&revision,context.temp_allocator)!="" ||
                   !session_matches(owner,file,revision) {
                    fmt.eprintln("Editor no longer owns this project")
                    return 1
                }
                params,encoded:=serial.text_encode(p,.Line,context.temp_allocator)
                if !encoded {fmt.eprintln("Cannot encode release options");return 1}
                out,failure,done:=rpc_call_waiting(c,fmt.tprintf("release.%s",verb),string(params),2)
                if !done {return rpc_fail(failure)}
                return rpc_print(out,false)
            }
        } else {
            taken:bool
            writer,taken,_,_=workspace.lock_take(workspace.writer_path(owner),"mirai release")
            if !taken {fmt.eprintln("Project busy. Retry after the other writer finishes.");return 1}
        }
    }
    r,why:=release_run(root,owner,machine,verb,p)
    if why!="" {fmt.eprintfln("mirai release %s: %s",verb,why);return 1}
    data,e:=json.marshal(r,allocator=context.temp_allocator)
    if e!=nil {fmt.eprintln("Could not encode release result");return 1}
    fmt.println(string(data))
    return 0
}

// The editor can own the workspace lock. Neither a snapshot nor a store is
// required for a local project, and checking its status must not initialize one.
game_snapshot :: proc(owner,machine:string) -> kai.Snapshot_Index {
    if _,ok:=kai.workspace_repo_of(owner);!ok {return {}}
    folder:=machine if machine!="" else store.default_root(context.temp_allocator)
    if folder=="" || !os.is_file(join(folder,"LAYOUT")) {return {}}
    s,e:=store.open(folder)
    if e!=.None {return {}}
    defer store.close(&s)
    return kai.workspace_index_of(&s,owner)
}

release_status :: proc(root,owner:string,state:Release_State,machine:="",s:^store.Store=nil) -> Release_Result {
    r:=Release_Result{game_id=state.game_id,release_id=state.last_release_id,
        server=state.server,visibility=state.visibility,mode=state.mode,action="Publish Game"}
    r.download_bytes=game_downloads(root)
    r.published=state.published
    if r.release_id=="" {return r}
    r.can_play=state.published[build.release_target()]
    r.update_needed=state.last_inputs_digest==""
    if !r.update_needed {
        snapshot:=kai.workspace_index_of(s,owner) if s!=nil else game_snapshot(owner,machine)
        r.update_needed=build.release_sources(owner,root,snapshot=snapshot)!=state.last_inputs_digest
    }
    for src in state.sources {
        if r.update_needed {break}
        if src.folder=="" {continue}
        digest,ok:=build.release_inputs_fingerprint(src.folder,play=state.play,windows=src.windows)
        r.update_needed=!ok || release_hex(digest[:])!=src.digest
    }
    r.action=(r.update_needed || !r.can_play)?"Update Game":"Play Build"
    return r
}

// Takes a game out of the server by its id, which says which: the project may be gone.
release_take_out :: proc(machine:string,p:Release_Options) -> (why:string) {
    game:online.Game_Id
    secret:[32]u8
    if !kai.hex_parse(p.release,game[:]) || game=={} {return "Expected the game_id of the game, 32 hex digits"}
    if p.operator!="" && (!kai.hex_parse(p.operator,secret[:]) || secret=={}) {return "Expected the operator secret, 64 hex digits"}
    root:=machine!=""?machine:store.default_root(context.temp_allocator)
    s,se:=store.open(root)
    if se!=.None {return fmt.tprintf("Cannot open machine store: %v",se)}
    defer store.close(&s)
    identity,ie:=kai.machine_identity(&s)
    if ie!=.None {return kai.error_text(ie)}
    l:remote.Session
    defer remote.session_close(&l)
    if e:=remote.session_open(&l,p.server!=""?p.server:kai.default_server(),identity);e!=.None {return kai.error_text(e)}
    #partial switch e:=online.release_remove(&l,game,secret,p.allow);e {
    case .None: return ""
    case .Missing: return "No such game there"
    case .Unauthorized: return p.operator!=""?"That is not the operator secret of the server":"Another account publishes that game"
    case: return fmt.tprintf("%s %s",kai.error_text(e),l.why)
    }
}

release_save :: proc(path:string,state:Release_State) -> bool {
    data,e:=json.marshal(state,allocator=context.temp_allocator)
    return e==nil && serial.file_write_atomic(path,data)==.None
}

release_run :: proc(root,owner,machine,verb:string,p:Release_Options) -> (r:Release_Result,why:string) {
    a:=context.temp_allocator
    file:=project.path(owner,project.PROJECT_FILE,allocator=a)
    manifest,me:=project.manifest_read(file)
    if me.code!=.None {return {},project_error_text(owner,me)}
    scratch:=project.path(owner,".mirai",allocator=a)
    path:=project.path(scratch,"release_state.json",allocator=a)
    game_id:=strings.clone(base.text_get(manifest.game_id[:]),a)
    if game_id=="" && verb!="status" {
        return {},"project.mirai has no game_id. Reuse the published game's ID to update it, "+
                  "or generate 32 random lowercase hex digits for a new game."
    }
    state:Release_State
    if data,e:=os.read_entire_file(path,a);e==nil {
        if json.unmarshal(data,&state,allocator=a)!=nil {
            return {},"Invalid .mirai/release_state.json. Restore it or move it aside."
        }
    } else if e!=.Not_Exist {return {},"Cannot read .mirai/release_state.json"}
    if state.game_id!=game_id || game_id=="" {state={game_id=game_id}}
    if state.visibility=="" {state.visibility="private"}
    if state.server=="" {state.server=kai.default_server()}
    if p.server!="" {state.server=p.server}
    if verb=="status" {return release_status(root,owner,state,machine),""}
    if (verb=="publish" || verb=="play") &&
       (workspace.TARGET==.Unsupported || workspace.TARGET==.Linux_Arm64) {
        return {},"No release platform for this machine"
    }
    game:online.Game_Id
    id:online.Release_Id
    if p.release!="" || verb=="rollback" {
        if !kai.hex_parse(p.release,id[:]) || id=={} {return {},"Expected a 32-hex release ID"}
    }
    if !kai.hex_parse(game_id,game[:]) || game=={} {
        return {},"project.mirai needs a nonzero game_id of 32 lowercase hex digits."
    }
    if _,_,ok:=kai.server_parse(state.server);!ok {
        return {},"Pass --server host:port#key or set MIRAI_KAI_SERVER"
    }
    store_root:=machine!=""?machine:store.default_root(a)
    if store_root=="" {return {},"No machine store directory"}
    s,se:=store.open(store_root)
    if se!=.None {return {},fmt.tprintf("Cannot open machine store: %v",se)}
    defer store.close(&s)
    identity,ie:=kai.machine_identity(&s)
    if ie!=.None {return {},kai.error_text(ie)}
    session:remote.Session
    l:=&session
    if verb=="publish" {
        if p.visibility!="" {state.visibility=p.visibility}
        native:=build.release_target()
        if e:=release_publish_game(root,owner,scratch,game,identity,p,&state,native,&s);e!="" {
            return {},e
        }
    } else {
        if e:=remote.session_open(l,state.server,identity);e!=.None {return {},kai.error_text(e)}
        defer remote.session_close(l)
        if verb=="list" {
            head,ids,e:=online.release_list(l,game)
            if e!=.None {return {},kai.error_text(e)}
            r.game_id,r.release_id,r.server=game_id,release_hex(head[:]),state.server
            r.releases=make([]string,len(ids),a)
            for &x,i in ids {r.releases[i]=release_hex(x[:])}
            return r,""
        }
        m,ge:=online.release_get(l,game,id)
        if ge!=.None {return {},kai.error_text(ge)}
        if verb=="play" {return release_install(l,&m,p)}
        if verb!="rollback" {return {},"Unknown release action"}
        if e:=online.release_rollback(l,game,id);e!=.None {return {},kai.error_text(e)}
        state.last_release_id=release_hex(id[:])
        state.last_inputs_digest,state.sources,state.play,state.mode="",{},"",""
        state.published={}
        for item in m.artifacts[:m.artifact_count] {
            state.published[item.target]=true
        }
        if m.visibility==.Private {state.visibility="private"}
        previous:Release_State
        stamp:=project.path(scratch,fmt.tprintf("release-%s.json",state.last_release_id),allocator=a)
        if data,e:=os.read_entire_file(stamp,a);e==nil &&
           json.unmarshal(data,&previous,allocator=a)==nil && previous.game_id==game_id &&
           previous.server==state.server && previous.last_release_id==state.last_release_id {
            state.last_inputs_digest=previous.last_inputs_digest
            state.sources,state.play,state.mode=previous.sources,previous.play,previous.mode
        }
    }
    if !release_save(path,state) {
        return {},"Server updated. Could not save release_state.json. Check permissions and list releases."
    }
    return release_status(root,owner,state,s=&s),""
}

release_build_args :: proc(tool,owner,shipped:string,optimized:bool,target:="",machine:="") -> (args:[11]string,n:int) {
    args={tool,"build","game",owner,"--out",shipped,"--target",target,"","",""}
    n=target==""?6:8
    if machine!="" {args[n],args[n+1]="--store",machine;n+=2}
    if optimized {args[n]="--release";n+=1}
    return
}

release_check_kai :: proc(s:^store.Store,owner:string,verified:^kai.Stat_Index=nil,
                          index_out:^kai.Snapshot_Index=nil) -> string {
    checkouts:ka.Checkouts
    ka.checkouts_read(&checkouts,owner)
    path,e:=kai.workspace_pending(s,owner,checkouts.folders[:],verified,index_out)
    if e!=.None {return fmt.tprintf("Cannot verify the Kai workspace. Check Kai status: %s",kai.error_text(e))}
    if path=="@" {return "Commit or discard your changes in Kai before publishing."}
    if path!="" {return fmt.tprintf("Commit or discard pending changes in Kai before publishing (%s).",path)}
    return ""
}

// What the packages in .mirai/release_build were made of.
release_build_stamp :: proc(inputs,play:string,optimized:bool,targets:Game_Targets) -> string {
    return fmt.tprintf("%s %t %v %s",inputs,optimized,targets,play)
}

// A package that was made and not published, as the next try reads it.
Release_Package :: struct {entry,digest,tree:string,size:i64,optimized:bool}

// Connects as the account that publishes. why also when size bytes of the game do not fit in it.
release_publisher :: proc(l:^remote.Session,server:string,identity:kai.Identity,
                          game:online.Game_Id,size:i64) -> (publisher:kai.Principal_Id,why:string) {
    if e:=remote.session_open(l,server,identity);e!=.None {return {},kai.error_text(e)}
    account,e:=remote.user_read(l)
    if e==.Unauthorized {return {},fmt.tprintf("Publishing a game takes an account. %s",ACCOUNT_NONE)}
    if e!=.None {return {},fmt.tprintf("Cannot identify publisher: %s %s",kai.error_text(e),l.why)}
    return account.user.id,release_fits(l,game,size)
}

release_fits :: proc(l:^remote.Session,game:online.Game_Id,size:i64) -> string {
    e:=online.release_room(l,game,size)
    if e==.No_Space {return fmt.tprintf("No room to publish: %s.",l.why)}
    if e!=.None {return fmt.tprintf("Cannot publish: %s %s",kai.error_text(e),l.why)}
    return ""
}

release_revision :: proc(inputs:string,optimized:bool) -> store.Hash {
    return store.address_of_bytes(transmute([]u8)fmt.tprintf("%s %t",inputs,optimized))
}

// What is known before a build of it that keeps it from being published:
// platforms that would stay from another revision, or a name in use.
release_foreseen :: proc(l:^remote.Session,server,name:string,game:online.Game_Id,publisher:kai.Principal_Id,
                         p:Release_Options,public:bool,targets:Game_Targets,revision:store.Hash) -> string {
    head,e:=online.release_get(l,game)
    all:=targets==~Game_Targets{}
    #partial switch e {
    case .None:
        if p.drop_targets || all {return ""}
        engine:string=project.ENGINE_VERSION
        for &item in head.artifacts[:head.artifact_count] {
            if item.target in targets {continue}
            if head.net_version!=RELEASE_NET_VERSION || base.text_get(head.engine_version[:])!=engine || item.revision!=revision {
                return fmt.tprintf("Cannot keep %v from another revision or mode. Publish with --target all.",item.target)
            }
        }
        return ""
    case .Version: return p.drop_targets || all?"":"The previous release uses an older manifest. Publish with --target all or explicitly --drop-targets."
    case .Missing: return public && !p.allow_duplicate_name?release_name_free(server,{name},game,publisher):""
    }
    return fmt.tprintf("Cannot check current release: %s %s",kai.error_text(e),l.why)
}

// Packs the folder of each platform into dir, all at once, and checks that what it
// holds is a build of the project.
release_pack :: proc(folders:[online.Release_Target]string,dir:string,state:^Release_State,inputs:string,
                     archives:^[online.Release_Target]string,packages:^[online.Release_Target]Release_Package) -> string {
    Job :: struct {folder,archive,play,why:string,windows:bool,info:build.Release_Pack_Info,error:build.Release_Pack_Error,worker:^thread.Thread}
    jobs:[online.Release_Target]Job
    run :: proc(j:^Job) {
        j.info,j.error=build.release_pack_dir(j.folder,j.archive,allocator=runtime.heap_allocator(),play=j.play,windows=j.windows)
    }
    labels:=online.RELEASE_TARGETS
    for folder,target in folders {
        if folder=="" {continue}
        j:=&jobs[target]
        j^={folder=folder,play=state.play,windows=target==.Windows_X86_64,
            archive=project.path(dir,fmt.tprintf("%s.mrel",labels[target]),allocator=context.temp_allocator)}
        j.worker=thread.create_and_start_with_poly_data(j,run)
        if j.worker==nil {run(j)}
    }
    for &j in jobs {
        if j.worker!=nil {thread.join(j.worker);thread.destroy(j.worker)}
    }
    defer for &j in jobs {delete(j.info.entry_path,runtime.heap_allocator())}
    for &j,target in jobs {
        if j.folder=="" {continue}
        if j.error!=.None {return fmt.tprintf("Check %v shipped files and executable: %v",target,j.error)}
        optimized:bool
        if why:=build.game_archive_check(j.archive,j.info.tree,j.info.entry_path,
            state.game_id,inputs,target,&optimized);why!="" {return fmt.tprintf("%v: %s",target,why)}
        if j.info.archive_bytes>online.RELEASE_BYTES_MAX {return "Game archive exceeds the release limit"}
        archives[target]=j.archive
        packages[target]={strings.clone(j.info.entry_path,context.temp_allocator),
                          release_hex(j.info.digest[:]),release_hex(j.info.tree[:]),j.info.archive_bytes,optimized}
    }
    return ""
}

// The packages of an earlier try, when they were made of the same.
release_packages_read :: proc(dir,made:string,targets:Game_Targets,archives:^[online.Release_Target]string,
                              packages:^[online.Release_Target]Release_Package) -> bool {
    a:=context.temp_allocator
    held,e:=os.read_entire_file(project.path(dir,"inputs",allocator=a),a)
    if e!=nil || string(held)!=made {return false}
    labels:=online.RELEASE_TARGETS
    for target in targets {
        path:=project.path(dir,fmt.tprintf("%s.mrel",labels[target]),allocator=a)
        text,te:=os.read_entire_file(project.path(dir,fmt.tprintf("%s.json",labels[target]),allocator=a),a)
        info,ie:=os.lstat(path,a)
        if te!=nil || ie!=nil || json.unmarshal(text,&packages[target],allocator=a)!=nil ||
           info.size!=packages[target].size {return false}
        archives[target]=path
    }
    return true
}

// Written last, what they were made of says that they are whole.
release_packages_write :: proc(dir,made:string,targets:Game_Targets,packages:^[online.Release_Target]Release_Package) -> bool {
    a:=context.temp_allocator
    labels:=online.RELEASE_TARGETS
    for target in targets {
        text,e:=json.marshal(packages[target],allocator=a)
        if e!=nil || serial.file_write_atomic(project.path(dir,fmt.tprintf("%s.json",labels[target]),allocator=a),text)!=.None {return false}
    }
    return serial.file_write_atomic(project.path(dir,"inputs",allocator=a),transmute([]u8)made)==.None
}

release_weigh_file :: proc(seen:^map[store.Hash]struct{},path:string) -> (bytes:i64,ok:bool) {
    f,fe:=os.open(path)
    if fe!=nil {return}
    defer os.close(f)
    size,se:=os.file_size(f)
    head:[size_of(online.Release_Header)]u8
    if se!=nil || size<size_of(head) {return}
    if n,_:=os.read_at(f,head[:],0);n!=len(head) {return}
    tree,table,le:=online.release_layout(head[:],size)
    if le!=.None {return}
    ends:=make([]u8,int(tree+table))
    defer delete(ends)
    if n,_:=os.read_at(f,ends[:tree],0);n!=int(tree) {return}
    if n,_:=os.read_at(f,ends[tree:],size-table);n!=int(table) {return}
    weight,e:=online.release_weigh(seen,ends[:tree],ends[tree:],size)
    return weight,e==.None
}

release_publish_game :: proc(root,owner,scratch:string,game:online.Game_Id,identity:kai.Identity,
                             p:Release_Options,state:^Release_State,
                             native:online.Release_Target,s:^store.Store=nil) -> string {
    a:=context.temp_allocator
    if os.make_directory_all(scratch)!=nil {return "Cannot create .mirai"}
    stage,e:=os.make_directory_temp(scratch,"release-*",a)
    if e!=nil {return "Cannot create a staging folder in .mirai"}
    defer os.remove_all(stage)
    shipped:=p.shipped
    snapshot:kai.Snapshot_Index
    machine:=""
    versioned:=ka.project_exists(owner)
    if versioned {
        if why:=release_check_kai(s,owner,index_out=&snapshot);why!="" {return why}
    }
    if s!=nil {machine=s.root}
    // Metadata can survive an in-place edit. Hash every source before the long build so stale
    // cache rows are refreshed, then again before contacting the hub to catch edits made meanwhile.
    checked:kai.Stat_Index
    inputs:=build.release_sources(owner,root,snapshot=snapshot,verified=&checked)
    if inputs=="" {return "Cannot fingerprint the project's game files"}
    if versioned {
        if why:=release_check_kai(s,owner,&checked);why!="" {return why}
    }
    public:=state.visibility=="public"
    if p.mode!="" && p.mode!="dev" && p.mode!="release" {return "Mode must be dev or release"}
    optimized_build:=p.mode=="release" if p.mode!="" else (state.mode=="release" if state.mode!="" else public)
    folders:=p.additional
    folders[native]=shipped
    selection:=p.target
    if selection=="" && folders=={} {selection="all"}
    targets:=game_targets(selection)
    if targets=={} || p.target!="" && folders!={} {return "Invalid release target selection"}
    service,key,valid:=build.release_play_endpoint(state.server,p.play_service)
    if !valid {return "Invalid Play endpoint"}
    state.play=fmt.tprintf("%s\n\n%s#%s\n",state.game_id,service,release_hex(key[:]))
    archives:[online.Release_Target]string
    packages:[online.Release_Target]Release_Package
    // What was packed and could not be published is what the next try publishes.
    kept:=project.path(scratch,"release_build",allocator=a)
    if built:=shipped=="";built {
        {
            // Hear before the long build of what would end it.
            l:remote.Session
            defer remote.session_close(&l)
            manifest,me:=project.manifest_read(project.path(owner,project.PROJECT_FILE,allocator=a))
            if me.code!=.None {return project_error_text(owner,me)}
            name:[256]u8
            publisher,why:=release_publisher(&l,state.server,identity,game,1)
            if why=="" {
                why=release_foreseen(&l,state.server,project.executable_name(&manifest,name[:]),game,publisher,p,public,targets,
                                     release_revision(inputs,optimized_build))
            }
            if why!="" {return why}
        }
        made:=release_build_stamp(inputs,state.play,optimized_build,targets)
        if !release_packages_read(kept,made,targets,&archives,&packages) {
            if os.exists(kept) && os.remove_all(kept)!=nil {return "Cannot clear .mirai/release_build"}
            if os.make_directory_all(kept)!=nil {return "Cannot create .mirai/release_build"}
            shipped=project.path(kept,"ship",allocator=a)
            tool:=project.path(root,"bin","mirai"+project.EXECUTABLE_SUFFIX,allocator=a)
            args,n:=release_build_args(tool,owner,shipped,optimized_build,selection,machine)
            result,out,err,failed:=subprocess.exec({command=args[:n]},a)
            if failed!=nil || result.exit_code!=0 {
                return fmt.tprintf("Game build failed: %v %s %s",failed,string(out),string(err))
            }
            for target in targets {folders[target]=game_folder(shipped,targets,target)}
            if why:=release_pack(folders,kept,state,inputs,&archives,&packages);why!="" {return why}
            os.remove_all(shipped)
            if !release_packages_write(kept,made,targets,&packages) {return "Cannot write .mirai/release_build"}
        }
    } else if why:=release_pack(folders,stage,state,inputs,&archives,&packages);why!="" {return why}
    m:=online.Release_Manifest{game_id=game,created_at=i64le(time.to_unix_nanoseconds(time.now())/1e9),
        visibility=public?.Public:.Private,net_version=RELEASE_NET_VERSION}
    crypto.rand_bytes(m.release_id[:])
    base.text_set(m.engine_version[:],project.ENGINE_VERSION)
    state.last_release_id=release_hex(m.release_id[:])
    state.sources={}
    for x,target in packages {
        if archives[target]=="" {continue}
        i:=int(m.artifact_count)
        item:=&m.artifacts[i]
        item.target,item.size=target,i64le(x.size)
        if len(x.entry)>=len(item.entry) || !kai.hex_parse(x.digest,item.digest[:]) ||
           !kai.hex_parse(x.tree,item.tree[:]) {return "Invalid game package"}
        base.text_set(item.entry[:],x.entry)
        item.revision=release_revision(inputs,x.optimized)
        if i>0 && item.revision!=m.artifacts[0].revision {
            return "All platforms must use the same build mode. Rebuild with --target all."
        }
        state.mode=x.optimized?"release":"dev"
        if p.additional[target]!="" || target==native && p.shipped!="" {
            state.sources[i]={folders[target],x.tree,target==.Windows_X86_64}
        }
        m.artifact_count+=1
    }
    verified:=build.release_sources(owner,root,snapshot=snapshot,verified=&checked)
    if verified=="" {return "Cannot read the project's game files or verify the engine revision"}
    if versioned || ka.project_exists(owner) {
        if why:=release_check_kai(s,owner,&checked);why!="" {return why}
    }
    if verified!=inputs {return "Game files changed. Rebuild the game before publishing."}
    l:remote.Session
    defer remote.session_close(&l)
    publisher,refused:=release_publisher(&l,state.server,identity,game,1)
    if refused!="" {return refused}
    m.publisher=publisher
    if why:=release_publish_prepare(&l,state.server,&m,p,&archives);why!="" {return why}
    // What the packages share counts once, as the server keeps it.
    size:=i64(1)
    seen:=make(map[store.Hash]struct{},a)
    parts:=make([]string,int(m.artifact_count),a)
    labels:=online.RELEASE_TARGETS
    for &item,i in m.artifacts[:m.artifact_count] {
        if archives[item.target]!="" {
            added,ok:=release_weigh_file(&seen,archives[item.target])
            if !ok {return "Cannot read a package back from .mirai"}
            size+=added
        }
        parts[i]=fmt.tprintf("%s %s",labels[item.target],base.bytes_text(i64(item.size)))
    }
    if why:=release_fits(&l,game,size);why!="" {
        return fmt.tprintf("%s Whole packages: %s.",why,strings.join(parts,", ",a))
    }
    state.published={}
    for &item in m.artifacts[:m.artifact_count] {
        state.published[item.target]=true
    }
    if e:=online.release_manifest_sign(&m,&l.identity);e!=.None {return kai.error_text(e)}
    state.last_inputs_digest=inputs
    stamp:=project.path(scratch,fmt.tprintf("release-%s.json",state.last_release_id),allocator=a)
    if !release_save(stamp,state^) {return "Cannot save release inputs in .mirai"}
    paths:[len(m.artifacts)]string
    for &item,i in m.artifacts[:m.artifact_count] {paths[i]=archives[item.target]}
    if err:=online.release_publish_file(&l,&m,paths[:m.artifact_count]);err!=.None {
        os.remove(stamp)
        return fmt.tprintf("Publish failed: %s %s",kai.error_text(err),l.why)
    }
    os.remove_all(kept)
    return ""
}

release_duplicate :: proc(names:[]string,own:online.Game_Id,account:kai.Principal_Id,server:string) -> (online.Game_Id,string) {
    service,_:=os.lookup_env("MIRAI_CATALOG_SERVICE",context.temp_allocator)
    url:=build.release_catalog_url(server,service)
    if url=="" {return {},"Check the server and MIRAI_CATALOG_SERVICE."}
    cursor:[48]u8
    for {
        // Each page can include up to 100 full thumbnails.
        runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
        after:=base.text_get(cursor[:])
        page:=url
        if after!="" {page=fmt.tprintf("%s?after=%s",url,after)}
        data:=build.release_catalog_fetch(page)
        if len(data)==0 {return {},"Cannot load the public catalog. Check MIRAI_CATALOG_SERVICE."}
        catalog,why:=build.release_catalog_read(data,server,after)
        if why!="" {return {},why}
        for game in catalog.games {
            id:online.Game_Id
            publisher:kai.Principal_Id
            if !kai.hex_parse(game.game_id,id[:]) || id=={} ||
               !kai.hex_parse(game.publisher,publisher[:]) || publisher=={} ||
               len(game.artifacts)==0 || len(game.artifacts)>len(online.Release_Target) {
                return {},"Invalid public game in catalog."
            }
            if publisher!=account || id==own {continue}
            for item in game.artifacts {
                name:=build.release_entry_name(item.entry)
                if name=="" {return {},"Invalid public game entry in catalog."}
                for other in names {if strings.equal_fold(name,other) {return id,""}}
            }
        }
        if catalog.next=="" {return {},""}
        copy(cursor[:],catalog.next)
    }
}

release_name_free :: proc(server:string,names:[]string,game:online.Game_Id,publisher:kai.Principal_Id) -> string {
    other,why:=release_duplicate(names,game,publisher,server)
    if why!="" {return fmt.tprintf("Cannot check public game names. %s",why)}
    if other=={} {return ""}
    return fmt.tprintf("You already publish a public game with this name. "+
        "Reuse game_id %s in project.mirai to update it, or pass "+
        "--allow-duplicate-name for a separate game.",release_hex(other[:]))
}

release_publish_prepare :: proc(l:^remote.Session,server:string,m:^online.Release_Manifest,
    p:Release_Options,archives:^[online.Release_Target]string) -> string {
    // A complete replacement can advance a channel whose previous manifest is obsolete.
    head,e:=online.release_get(l,m.game_id)
    if e==.Version {
        if p.drop_targets || int(m.artifact_count)==len(m.artifacts) {return ""}
        return "The previous release uses an older manifest. Rebuild with --target all or explicitly --drop-targets."
    }
    if e==.Missing {
        if m.visibility!=.Public || p.allow_duplicate_name {return ""}
        names:=make([dynamic]string,context.temp_allocator)
        for &x in m.artifacts[:m.artifact_count] {append(&names,build.release_entry_name(base.text_get(x.entry[:])))}
        return release_name_free(server,names[:],m.game_id,m.publisher)
    }
    if e!=.None {return fmt.tprintf("Cannot check current release: %s %s",kai.error_text(e),l.why)}
    for &item in head.artifacts[:head.artifact_count] {
        i:=0
        for i<int(m.artifact_count) && m.artifacts[i].target<item.target {i+=1}
        if i<int(m.artifact_count) && m.artifacts[i].target==item.target {
            if m.artifacts[i]==item {archives[item.target]=""}
            continue
        }
        if p.drop_targets {continue}
        if head.net_version!=m.net_version || head.engine_version!=m.engine_version ||
           item.revision!=m.artifacts[0].revision {
            return fmt.tprintf("Cannot keep %v from another revision or mode. Rebuild with --target all.",item.target)
        }
        // Each verified list has at most one entry per target.
        copy(m.artifacts[i+1:],m.artifacts[i:int(m.artifact_count)])
        m.artifacts[i]=item
        m.artifact_count+=1
    }
    return ""
}

release_install :: proc(l:^remote.Session,m:^online.Release_Manifest,p:Release_Options) -> (
    r:Release_Result,why:string,
) {
    game,err:=build.release_install(l,m,p.install_root,current=p.release=="",launch=!p.no_launch)
    if err!="" {return {},err}
    r.game_id,r.release_id,r.server=game.game_id,game.release_id,game.server
    r.publisher,r.visibility=game.publisher,game.visibility
    r.installed_dir,r.saves_dir=game.installed_dir,game.saves_dir
    r.can_play,r.action=true,"Play Build"
    return r,""
}
