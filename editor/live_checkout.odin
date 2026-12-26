package editor

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:asset"
import "mirai:cook/build"
import "mirai:cook/install"
import ka "mirai:cook/kai"
import "mirai:cook/workspace"
import "mirai:core"
import "mirai:editor/history"
import "mirai:host"
import vcs "mirai:kai"
import "mirai:kai/remote"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/blake3"
import "mirai:store"

// The lock predates the directory and lives beside it, out of reach of the
// exported tree. A crashed editor leaves the pair with no lock holder.
@(private)
live_checkout_sweep :: proc(parent:string) {
    entries,e:=os.read_all_directory_by_path(parent,context.temp_allocator)
    if e!=nil {return}
    for entry in entries {
        id:[16]u8
        if entry.type!=.Directory || !vcs.hex_parse(entry.name,id[:]) {continue}
        path:=strings.concatenate({entry.fullpath,".lock"},context.temp_allocator)
        info,read:=os.lstat(path,context.temp_allocator)
        if read!=nil || info.type!=.Regular {continue}
        owner:=strings.concatenate({path,".owner"},context.temp_allocator)
        mark,err:=os.lstat(owner,context.temp_allocator)
        if err!=.Not_Exist && (err!=nil || mark.type!=.Regular) {continue}
        lock,taken,_,_:=workspace.lock_take(path,"live guest")
        if !taken {continue}
        live_checkout_remove(entry.fullpath,path,&lock)
    }
}

@(private)
live_checkout_new :: proc(parent:string,lock:^workspace.Lock) -> string {
    private:=os.Permissions{.Read_User,.Write_User,.Execute_User}
    if parent=="" || lock==nil || lock.held {return ""}
    if os.make_directory_all(parent,private)!=nil && !os.is_dir(parent) {return ""}
    if info,e:=os.lstat(parent,context.temp_allocator);e!=nil || info.type!=.Directory {return ""}
    live_checkout_sweep(parent)
    id:=vcs.random_id([16]u8)
    text:[32]u8
    root,err:=strings.concatenate({parent,"/",vcs.hex_text(id[:],text[:])})
    if err!=nil {return ""}
    path:=strings.concatenate({root,".lock"},context.temp_allocator)
    held,taken,_,_:=workspace.lock_take(path,"live guest")
    if !taken {delete(root);return ""}
    if base.folder_create_new(root,private)!=nil {
        workspace.lock_release(&held)
        os.remove(path)
        delete(root)
        return ""
    }
    lock^=held
    return root
}

@(private)
live_checkout_remove :: proc(root,path:string,lock:^workspace.Lock) {
    removed:=os.remove_all(root)==nil
    workspace.lock_release(lock)
    if removed {os.remove(path)}
}

@(private)
live_checkout_owned :: proc(root:string,lock:^workspace.Lock) -> bool {
    return root!="" && lock!=nil && lock.held &&
        lock.owner==strings.concatenate({root,".lock.owner"},context.temp_allocator)
}

@(private)
live_checkout_release :: proc(root:string,lock:^workspace.Lock) {
    if root=="" {return}
    defer delete(root)
    if !live_checkout_owned(root,lock) {return}
    path:=strings.concatenate({root,".lock"},context.temp_allocator)
    live_checkout_remove(root,path,lock)
}

// Called after the editor closed its chat database and before the previous
// checkout is reclaimed. Never move a chat into or out of a personal project.
@(private)
live_checkout_chats :: proc(old,next:^Live_Open) -> bool {
    if old==nil || next==nil || next.in_place || old.client!=next.client ||
       old.host!=next.host || old.link!=next.link {return true}
    if !live_checkout_owned(old.root,&old.lock) || !live_checkout_owned(next.root,&next.lock) {return false}
    folder :: proc(root:string) -> string {
        return project.path(root,project.FOLDER_NAMES[.Generated],AI_FOLDER,allocator=context.temp_allocator)
    }
    from,to:=folder(old.root),folder(next.root)
    if !os.exists(from) {return true}
    for path in ([2]string{os.dir(from),os.dir(to)}) {
        if info,e:=os.lstat(path,context.temp_allocator);e!=nil || info.type!=.Directory {return false}
    }
    return !os.exists(to) && os.rename(from,to)==nil
}

// Relative path under assets_folder when path lies inside it.
@(private)
live_asset_path :: proc(path:string,assets_folder:=ASSETS_FOLDER) -> (relative:string,ok:bool) {
    if assets_folder=="" || len(path)<=len(assets_folder)+1 {return}
    if !strings.has_prefix(path,assets_folder) || path[len(assets_folder)]!='/' {return}
    return path[len(assets_folder)+1:],true
}

// Lists the project's asset entries from a Kai revision's tree for virtual
// store-backed mounting (paths relative to assets_folder).
live_tree_asset_entries :: proc(s:^store.Store,revision:vcs.Revision,assets_folder:=ASSETS_FOLDER,allocator:=context.temp_allocator) -> (entries:[]asset.Registry_Store_Entry,error:vcs.Error) {
    if s==nil || s.root=="" || revision=={} {return nil,.Invalid_Argument}
    commit:=vcs.commit_get(s,revision,context.temp_allocator) or_return
    entry:=vcs.tree_entry(s,commit.tree,assets_folder) or_return
    if entry.kind!=.Folder || entry.address=={} {return nil,.None}
    files:=make([dynamic]vcs.File,context.temp_allocator)
    vcs.tree_files(s,entry.address,&files,context.temp_allocator) or_return
    out,alloc_err:=make([]asset.Registry_Store_Entry,len(files),allocator)
    if alloc_err!=nil {return nil,.Out_Of_Memory}
    for f,i in files {
        if f.kind==.Conflict {return nil,.Invalid_Argument}
        owned,path_err:=strings.clone(f.path,allocator)
        if path_err!=nil {return nil,.Out_Of_Memory}
        out[i]={path=owned,address=f.address,size=f.size}
    }
    return out,.None
}

// Fetches only missing asset objects of revision's tree into s without writing
// any asset file to disk. Objects already whole in s are reused with 0 fetches.
@(private)
live_assets_fetch :: proc(se:^remote.Session,s:^store.Store,team:vcs.Team_Id,repo:vcs.Repo_Id,revision:vcs.Revision,assets_folder:=ASSETS_FOLDER) -> vcs.Error {
    entries:=live_tree_asset_entries(s,revision,assets_folder,context.temp_allocator) or_return
    if len(entries)==0 {return .None}
    gone:=remote.obliterated(s,team,repo)
    empty:=vcs.empty_address()
    index:=store.read_index(s)
    scratch:=vcs.scratch_make()
    lacking:=make([dynamic]store.Hash,context.temp_allocator)
    for e in entries {
        if e.size==0 || e.address==empty {continue}
        if _,obliterated:=slice.binary_search_by(gone,e.address,proc(a,b:store.Hash) -> slice.Ordering {
            a,b:=a,b
            c:=mem.compare(a[:],b[:])
            return .Less if c<0 else (.Greater if c>0 else .Equal)
        });obliterated {return .Missing}
        if !vcs.object_whole(&index,e.address,scratch) {
            if _,alloc_err:=append(&lacking,e.address);alloc_err!=nil {return .Out_Of_Memory}
        }
    }
    if len(lacking)==0 {return .None}
    return remote.fetch_objects(se,s,team,repo,lacking[:],revision)
}

// Code edits under game/ or editor/ and virtual asset changes under assets/ can
// update a guest checkout in place. Conflicts, executables, and other project
// files (manifest, settings, shaders, plugins) require a fresh export.
@(private)
live_source_changes :: proc(s:^store.Store,from,to:vcs.Revision,scene:="") -> (changes:[]vcs.Diff,ok:bool) {
    a:=context.temp_allocator
    before,e:=vcs.commit_get(s,from,a)
    if e!=.None {return}
    after,read:=vcs.commit_get(s,to,a)
    if read!=.None {return}
    files:=make([dynamic]vcs.Diff,a)
    if vcs.tree_diff(s,before.tree,after.tree,&files,a)!=.None {return}
    total:=u64(0)
    seen:=make(map[string]bool,a)
    for file in files {
        if !live_stage_path_valid(file.path) {return}
        if file.before.address!={} && file.before.kind!=.File {return}
        if file.after.address!={} && file.after.kind!=.File {return}
        key:=strings.to_lower(file.path,a)
        if key in seen {return}
        seen[key]=true
        if file.path==scene {
            if file.before.address=={} || file.after.address=={} {return}
        } else if _,is_asset:=live_asset_path(file.path);is_asset {
            if live_has_suffix(file.path,".odin",".slang") {return}
            continue
        } else if !live_task_path(file.path) {return}
        for size in ([2]u64{file.before.size,file.after.size}) {
            if size>LIVE_STAGE_BYTES-total {return}
            total+=size
        }
    }
    return files[:],true
}

@(private)
live_scene_update :: proc(scene:^Live_Shared_Scene,before,after:[]u8) -> bool {
    h,e:=asset.header_read(before)
    if e!=.None || h.kind!=asset.KIND_SCENE || h.kind_version!=asset.SCENE_VERSION ||
       h.id!=scene.id || h.flags-{.Cooked}!={} || h.owner!={} {return false}
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    saved:asset.Scene
    if asset.scene_read(&saved,&types,after)!=.None {return false}
    defer asset.scene_destroy(&saved)
    if saved.doc.kind!=h.kind || saved.doc.id!=h.id || saved.doc.flags!=h.flags || saved.doc.owner!=h.owner {return false}
    scene.content=saved.stamp
    return scene.content!=0
}

// Read both sides in full before touching the guest. No user's checkout is
// ever patched, including the folder a guest first joined from.
@(private)
live_source_files :: proc(s:^store.Store,root:string,changes:[]vcs.Diff,scene:^Live_Shared_Scene=nil) -> ([]history.Edit_File,bool) {
    files,e:=make([]history.Edit_File,len(changes),context.temp_allocator)
    if e!=nil {return nil,false}
    if scene!=nil {scene.content=0}
    saved:=-1
    for change,i in changes {
        f:=&files[i]
        here,why:=live_target(root,change.path)
        if why!="" || here!=(change.before.address!={}) {return nil,false}
        f.path=project.path(root,change.path,allocator=context.temp_allocator)
        f.held_present=here
        f.other_present=change.after.address!={}
        // Kai never fetches a zero-byte file's object.
        if change.before.size>0 {
            original,err:=vcs.file_bytes(s,change.before.address,context.temp_allocator,i64(change.before.size))
            if err!=.None || u64(len(original))!=change.before.size {return nil,false}
            f.held=original
        }
        if !history.file_holds(nil,f.path,here,f.held) {return nil,false}
        if change.after.size>0 {
            data,err:=vcs.file_bytes(s,change.after.address,context.temp_allocator,i64(change.after.size))
            if err!=.None || u64(len(data))!=change.after.size {return nil,false}
            f.other=data
        }
        if scene!=nil && change.path==scene.path {
            if !live_scene_update(scene,f.held,f.other) {return nil,false}
            saved=i
        }
    }
    // Let the file watcher see the saved scene only after the build succeeded.
    if saved>=0 {files[saved],files[len(files)-1]=files[len(files)-1],files[saved]}
    return files,true
}

// Runs on the link thread. The editor keeps running its loaded copy while
// the compiler publishes new products. Missing metadata or a busy build
// takes the usual fresh checkout path without sharing any writable files.
@(private)
live_update_build :: proc(se:^remote.Session,job:^Collab_Link) -> (updated:bool,problem:string) {
    old,l,s:=job.previous,job.prepare,job.s
    if len(remote.obliterated(s,job.team,job.repo))>0 {return}
    if remote.pull_graph(se,s,job.team,job.repo,l.revision,{old.revision})!=.None {return}
    changes,ok:=live_source_changes(s,old.revision,l.revision,l.scene.path)
    if !ok {return}
    empty:=vcs.empty_address()
    index:=store.read_index(s)
    scratch:=vcs.scratch_make()
    objects:=make([dynamic]store.Hash,context.temp_allocator)
    for change in changes {
        if change.after.size>0 && change.after.address!=empty && !vcs.object_whole(&index,change.after.address,scratch) {
            if _,e:=append(&objects,change.after.address);e!=nil {return}
        }
        if l.scene.path!="" && change.path==l.scene.path && change.before.size>0 && change.before.address!=empty &&
           !vcs.object_whole(&index,change.before.address,scratch) {
            if _,e:=append(&objects,change.before.address);e!=nil {return}
        }
    }
    if len(objects)>0 && remote.fetch_objects(se,s,job.team,job.repo,objects[:],l.revision)!=.None {return}
    l.timing.prepare_ms=live_stage_ms(l)
    return live_update_sources(job,changes)
}

@(private)
live_update_sources :: proc(job:^Collab_Link,changes:[]vcs.Diff) -> (updated:bool,problem:string) {
    old,l,s:=job.previous,job.prepare,job.s
    root:=old.root
    if !live_checkout_owned(root,&old.lock) {return}
    turn,available:=workspace.build_borrow(root)
    if !available && !sync.atomic_load(&job.stop) {
        // A concurrent agent can be finishing its short read of these products.
        path:=project.path(root,workspace.BUILD_FOLDER_LOCK,allocator=context.temp_allocator)
        if workspace.lock_wait(path,limit=250*time.Millisecond) {turn,available=workspace.build_borrow(root)}
    }
    if !available || !turn.held {return}
    defer if !updated {workspace.lock_release(&turn)}
    if hash,valid:=live_code_hash(root);!valid || hash!=old.code {return}
    virtual_assets:=!os.is_dir(project.path(root,ASSETS_FOLDER,allocator=context.temp_allocator))
    code_changes:=changes
    asset_paths:=make([dynamic]string,context.temp_allocator)
    if virtual_assets {
        filtered:=make([dynamic]vcs.Diff,0,len(changes),context.temp_allocator)
        l.scene.content=0
        for change in changes {
            if rel,is_asset:=live_asset_path(change.path);is_asset {
                if l.scene.path!="" && change.path==l.scene.path {
                    before_bytes,be:=vcs.file_bytes(s,change.before.address,context.temp_allocator,i64(change.before.size))
                    after_bytes,ae:=vcs.file_bytes(s,change.after.address,context.temp_allocator,i64(change.after.size))
                    if be!=.None || ae!=.None || u64(len(before_bytes))!=change.before.size ||
                       u64(len(after_bytes))!=change.after.size || !live_scene_update(&l.scene,before_bytes,after_bytes) {
                        return
                    }
                }
                if _,err:=append(&asset_paths,rel);err!=nil {return}
                continue
            }
            if _,err:=append(&filtered,change);err!=nil {return}
        }
        code_changes=filtered[:]
    }
    files,ready:=live_source_files(s,root,code_changes,nil if virtual_assets else &l.scene)
    if !ready || sync.atomic_load(&job.stop) {return}
    written:=0
    defer if !updated {
        for f in files[:written] {
            if !history.file_put(nil,f.path,f.held_present,f.held) {
                if problem!="" {delete(problem)}
                problem=strings.clone("Could not restore the temporary guest sources")
                break
            }
        }
    }
    sources:=files
    if !virtual_assets && l.scene.content!=0 {sources=files[:len(files)-1]}
    for f in sources {
        if !history.file_put(nil,f.path,f.other_present,f.other) {return}
        written+=1
    }
    l.timing.reuse_ms=live_stage_ms(l)
    l.sources=code_fingerprint(root)
    if why:=live_compile(root,job.engine,job.runs,s.root,&job.stop,&l.stamp);why!="" {return false,why}
    code,valid:=live_code_hash(root)
    if !valid || l.sources!=code_fingerprint(root) {return}
    l.code=code
    if written<len(files) {
        saved:=files[written]
        if !history.file_put(nil,saved.path,true,saved.other) {return}
        written+=1
    }
    path:=project.project_library(root,"editor",context.temp_allocator)
    library,error:=host.project_library_load(path,l.allocator)
    if error!=.None {return false,strings.clone(host.library_error_text(error,path))}
    if len(asset_paths)>0 {
        l.asset_changes=make([dynamic]string,0,len(asset_paths),runtime.heap_allocator())
        for rel in asset_paths {
            append(&l.asset_changes,strings.clone(rel,runtime.heap_allocator()))
        }
    }
    l.library=library
    l.world=core.world_layout_hash(&library.info)
    l.build_turn=turn
    l.timing.build_ms=live_stage_ms(l)
    return true,""
}

@(private)
live_export_source :: proc(s:^Session) -> vcs.Tree_Export {
    if l:=s.live;l!=nil {return vcs.export_source(l.root,&l.files.index,runtime.heap_allocator())}
    if w:=kai_workspace(s);w!=nil {return vcs.export_source(w.root,&w.index,runtime.heap_allocator())}
    return {}
}

@(private)
live_checkout :: proc(se:^remote.Session,job:^Collab_Link) -> (root:string,why:string) {
    l:=job.prepare
    s,team,repo,revision:=job.s,job.team,job.repo,l.revision
    stop,lock:=&job.stop,&l.lock
    previous:=&job.seed
    held:[1]vcs.Revision
    have:[]vcs.Revision
    if job.previous!=nil {
        previous=&job.previous.files
        held[0]=job.previous.revision
        have=held[:]
    } else if job.local_rev!={} {
        held[0]=job.local_rev
        have=held[:]
    }
    data,e:=os.user_data_dir(context.temp_allocator)
    if e!=nil || !os.is_absolute_path(data) {return "",strings.clone("Cannot locate this user's data directory")}
    data,_=strings.replace_all(data,"\\","/",context.temp_allocator)
    parent:=project.path(data,"Mirai/live",allocator=context.temp_allocator)
    dir:=live_checkout_new(parent,lock)
    if dir=="" {return "",strings.clone("Cannot create a private folder for the guest project")}
    defer if root=="" {live_checkout_release(dir,lock)}
    assets_folder:=project.FOLDER_NAMES[.Assets]
    exclude:=[1]string{assets_folder}
    if err:=remote.export_revision(se,s,team,repo,revision,dir,stop,&l.files,previous,have,exclude=exclude[:]);err!=.None {
        return "",fmt.aprintf("Cannot export the host's revision: %s",remote.session_why(se,err))
    }
    if err:=live_assets_fetch(se,s,team,repo,revision,assets_folder);err!=.None {
        return "",fmt.aprintf("Cannot fetch the host's assets: %s",remote.session_why(se,err))
    }
    l.timing.prepare_ms=live_stage_ms(l)
    if problem:=live_checkout_build(dir,job.engine,job.runs,s.root,stop,job.build_root,l);problem!="" {return "",problem}
    l.timing.build_ms=live_stage_ms(l)
    vcs.export_seal(&l.files)
    return dir,""
}

// Clones the repository locally before joining when the guest does not have it
// on this machine yet, reusing any objects already present in job.s.
@(private)
live_clone_local :: proc(job:^Collab_Link,machine:^remote.Machine) -> string {
    l:=job.prepare
    if _,err:=ka.project_clone_folder(job.s,machine,job.clone_folder,job.team,job.repo,cancel=&job.stop,fallback=l.revision);err!=.None {
        why:=machine.why if machine.why!="" else vcs.error_text(err)
        return fmt.aprintf("Cannot pull the project locally into %s: %s",job.clone_folder,why)
    }
    return ""
}

@(private)
live_build_seed :: proc(source,root:string,stop:^bool) -> string {
    if stop!=nil && sync.atomic_load(stop) {return strings.clone("Project build cancelled")}
    turn:workspace.Lock
    available:bool
    if source!="" {turn,available=workspace.build_borrow(source)}
    defer workspace.lock_release(&turn)
    if why:=install.copy_installed(source,root);why!="" {return strings.clone(why)}
    // The open project is of the same repository even on first join. Only its
    // generated products are candidates; the build fingerprints the exported files.
    if available && !build.build_state_copy(source,root,stop) {
        if stop!=nil && sync.atomic_load(stop) {return strings.clone("Project build cancelled")}
        // Never build from a partial copy.
        generated:=project.folder_path(root,.Generated,context.temp_allocator)
        if os.is_dir(generated) && os.remove_all(generated)!=nil {return strings.clone("Cannot clear the incomplete guest build")}
    }
    return ""
}

@(private)
live_checkout_build :: proc(root,engine,runs,store_root:string,stop:^bool,source:string="",live:^Live_Open=nil) -> string {
    if why:=live_build_seed(source,root,stop);why!="" {return why}
    // Establish the lock before any guest workspace can borrow these products.
    path:=project.path(root,workspace.BUILD_FOLDER_LOCK,allocator=context.temp_allocator)
    turn,taken,_,_:=workspace.lock_take(path,"live build")
    if !taken {return strings.clone("Cannot reserve the guest build folder")}
    defer workspace.lock_release(&turn)
    if live!=nil {live.timing.reuse_ms=live_stage_ms(live)}
    return live_compile(root,engine,runs,store_root,stop)
}

@(private)
live_compile :: proc(root,engine,runs,store_root:string,stop:^bool,stamp:^string=nil,test_package:="") -> string {
    if stop!=nil && sync.atomic_load(stop) {return strings.clone("Project build cancelled")}
    action:=build.Action.Test if test_package!="" else build.Action.Build
    r:=build_run_spawn(root,engine,runs,store_root,"",test_package,nil,action,.Editor,120 if action==.Test else 0,sparse=true)
    if r==nil {return strings.clone("Cannot start the project build")}
    defer build_run_destroy(r)
    for !build_run_poll(r) {
        if stop!=nil && sync.atomic_load(stop) {return strings.clone("Project build cancelled")}
        time.sleep(10*time.Millisecond)
    }
    if stop!=nil && sync.atomic_load(stop) {return strings.clone("Project build cancelled")}
    if !r.opened {return fmt.aprintf("Cannot open the project: %s",r.open_error)}
    if r.job==nil {return strings.clone("Project build cancelled")}
    if result:=&r.job.result;result.status!=.Built && result.status!=.Up_To_Date {
        for d in result.diagnostics {
            if d.severity==.Error {
                path,_:=strings.replace_all(d.file,"\\","/",context.temp_allocator)
                if len(path)>len(root) && strings.has_prefix(path,root) && path[len(root)]=='/' {path=strings.trim_left(path[len(root):],"/")}
                return fmt.aprintf("%s(%d:%d) %s",path,d.line,d.column,d.message)
            }
        }
        if action==.Test {
            for failure in result.tests.failed {
                return fmt.aprintf("Test failed: %s.%s. Run build.test for details.",failure.package_name,failure.name)
            }
            return fmt.aprintf("Tests failed in %s (%v)",test_package[len(root)+1:],result.failure)
        }
        return fmt.aprintf("Project build failed (%v): %s",result.failure,result.text)
    }
    if action==.Test {return ""}
    if r.shaders==nil {return strings.clone("Cannot build the project's shaders")}
    if shaders:=&r.shaders.result;shaders.status==.Failed || shaders.status==.Cancelled {
        return fmt.aprintf("Project shaders failed: %s",shaders.message)
    }
    // The compiler can publish an unstamped binary if its inputs moved.
    stamp_alloc:=runtime.heap_allocator() if stamp!=nil else context.temp_allocator
    saved:=build.target_stamp_of(root,.Editor,stamp_alloc)
    if saved=="" {return strings.clone("The project build has no verified stamp. Build again.")}
    if stamp!=nil {stamp^=saved}
    return ""
}

// A source is identified by its project-relative name and content. The NUL
// terminates the path and a fixed-size digest delimits the file's bytes.
@(private)
live_code_hash :: proc(root:string,changes:[]Live_Change=nil,packages:^[dynamic]string=nil) -> (hash:store.Hash,ok:bool) {
    if root=="" {return}
    checkouts:ka.Checkouts
    ka.checkouts_read(&checkouts,root)
    ignore:=vcs.Ignore{checkouts=checkouts.folders[:]}
    defer delete(ignore.rules)
    if _,_,why:=vcs.ignore_read(&ignore,root);why!="" {return}
    if _,_,hit:=vcs.ignore_entry(&ignore,project.PROJECT_FILE,false);hit {return}
    paths:=make([dynamic]string,context.temp_allocator)
    if _,e:=append(&paths,project.PROJECT_FILE);e!=nil {return}
    names:=project.FOLDER_NAMES
    for folder in ([]project.Folder{.Game,.Editor,.Plugins,.Shaders}) {
        if !live_walk(root,names[folder],.Code,&paths,ignore=&ignore) {return}
    }
    // Compare the exact candidate built in a private workspace with the
    // host plus the proposed files, without first replacing host sources.
    overlay:map[string][]u8
    if len(changes)>0 {
        overlay=make(map[string][]u8,context.temp_allocator)
        for f in changes {
            if !live_task_path(f.path) {continue}
            if _,_,hit:=vcs.ignore_path(&ignore,f.path);hit {return}
            if !slice.contains(paths[:],f.path) {
                if _,e:=append(&paths,f.path);e!=nil {return}
            }
            overlay[f.path]=f.data
        }
    }
    slice.sort(paths[:])
    h:blake3.Hasher
    for path in paths {
        if packages!=nil && (strings.has_prefix(path,"game/") || strings.has_prefix(path,"editor/")) &&
           strings.has_suffix(path,"_test.odin") {
            folder:=path[:strings.last_index_byte(path,'/')]
            if !slice.contains(packages[:],folder) {
                if _,err:=append(packages,folder);err!=nil {return}
            }
        }
        data:[]u8
        if proposed,found:=overlay[path];found {
            data=slice.clone(proposed)
            if len(data)!=len(proposed) {return}
        } else {
            full:=project.path(root,path,allocator=context.temp_allocator)
            info,read:=os.lstat(full,context.temp_allocator)
            if read!=nil || info.type!=.Regular {return}
            bytes,e:=os.read_entire_file(full,context.allocator)
            if e!=nil {return}
            data=bytes
        }
        defer delete(data)
        n:=0
        for c,i in data {
            if c=='\r' && i+1<len(data) && data[i+1]=='\n' {continue}
            data[n]=c
            n+=1
        }
        digest:=store.address_of_bytes(data[:n])
        blake3.update(&h,transmute([]u8)path)
        blake3.update(&h,[]u8{0})
        blake3.update(&h,digest[:])
    }
    return store.Hash(blake3.final(&h)),true
}
