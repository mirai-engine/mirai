package editor

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:cook/build"
import "mirai:cook/install"
import "mirai:cook/workspace"
import vcs "mirai:kai"
import "mirai:kai/remote"
import "mirai:project"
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
    if os.make_directory(root,private)!=nil {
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
live_checkout_release :: proc(root:string,lock:^workspace.Lock) {
    if root=="" {return}
    defer delete(root)
    path:=strings.concatenate({root,".lock"},context.temp_allocator)
    if lock==nil || !lock.held || lock.owner!=strings.concatenate({path,".owner"},context.temp_allocator) {return}
    live_checkout_remove(root,path,lock)
}

@(private)
live_checkout :: proc(se:^remote.Session,job:^Collab_Link) -> (root:string,why:string) {
    l:=job.prepare
    s,org,repo,revision:=job.s,job.org,job.repo,l.revision
    stop,lock:=&job.stop,&l.lock
    previous:^vcs.Tree_Export
    held:[1]vcs.Revision
    have:[]vcs.Revision
    if job.previous!=nil {
        previous=&job.previous.files
        held[0]=job.previous.revision
        have=held[:]
    }
    if e:=remote.pull_graph(se,s,org,repo,revision,have);e!=.None {
        return "",fmt.aprintf("Cannot fetch the host's revision: %s",remote.session_why(se,e))
    }
    change,read:=vcs.change_get(s,revision,context.temp_allocator)
    if read!=.None {return "",strings.clone(vcs.error_text(read))}
    if e:=remote.fetch_files(se,s,org,repo,revision);e!=.None {
        return "",fmt.aprintf("Cannot fetch the host's files: %s",remote.session_why(se,e))
    }
    data,e:=os.user_data_dir(context.temp_allocator)
    if e!=nil || !os.is_absolute_path(data) {return "",strings.clone("Cannot locate this user's data directory")}
    data,_=strings.replace_all(data,"\\","/",context.temp_allocator)
    parent:=project.path(data,"Mirai/live",allocator=context.temp_allocator)
    dir:=live_checkout_new(parent,lock)
    if dir=="" {return "",strings.clone("Cannot create a private folder for the guest project")}
    defer if root=="" {live_checkout_release(dir,lock)}
    gone:=remote.obliterated(s,org,repo)
    if err:=vcs.tree_export(s,change.tree,dir,gone,stop,previous,&l.files);err!=.None {
        return "",fmt.aprintf("Cannot export the host's revision: %s",vcs.error_text(err))
    }
    if problem:=live_checkout_build(dir,job.engine,job.runs,s.root,stop,job.previous);problem!="" {return "",problem}
    vcs.export_seal(&l.files)
    return dir,""
}

@(private)
live_checkout_build :: proc(root,engine,runs,store_root:string,stop:^bool,previous:^Live_Open=nil) -> string {
    // Git can bring links and local paths that a Kai tree cannot contain.
    if stop!=nil && sync.atomic_load(stop) {return strings.clone("Guest build cancelled")}
    if install.sync_needed(root) {
        return strings.clone("The host's project requires Git plugins outside its Kai revision")
    }
    if previous!=nil && !build.build_state_copy(previous.root,root,stop) {
        if stop!=nil && sync.atomic_load(stop) {return strings.clone("Guest build cancelled")}
        return strings.clone("Cannot copy the previous guest build")
    }
    r:=build_run_spawn(root,engine,runs,store_root,"","",nil,.Build,.Editor,0)
    if r==nil {return strings.clone("Cannot start the guest project's build")}
    defer build_run_destroy(r)
    for !build_run_poll(r) {
        if stop!=nil && sync.atomic_load(stop) {return strings.clone("Guest build cancelled")}
        time.sleep(10*time.Millisecond)
    }
    if stop!=nil && sync.atomic_load(stop) {return strings.clone("Guest build cancelled")}
    if !r.opened {return fmt.aprintf("Cannot open the guest project: %s",r.open_error)}
    if r.job==nil {return strings.clone("Guest build cancelled")}
    if result:=&r.job.result;result.status!=.Built && result.status!=.Up_To_Date {
        for d in result.diagnostics {
            if d.severity==.Error {return fmt.aprintf("%s(%d:%d) %s",d.file,d.line,d.column,d.message)}
        }
        return fmt.aprintf("Guest build failed (%v): %s",result.failure,result.text)
    }
    if r.shaders==nil {return strings.clone("Cannot build the guest project's shaders")}
    if shaders:=&r.shaders.result;shaders.status==.Failed || shaders.status==.Cancelled {
        return fmt.aprintf("Guest shaders failed: %s",shaders.message)
    }
    return ""
}

// A source is identified by its project-relative name and content. The NUL
// terminates the path and a fixed-size digest delimits the file's bytes.
@(private)
live_code_hash :: proc(root:string) -> (hash:store.Hash,ok:bool) {
    if root=="" {return}
    paths:=make([dynamic]string,context.temp_allocator)
    if _,e:=append(&paths,project.PROJECT_FILE);e!=nil {return}
    names:=project.FOLDER_NAMES
    for folder in ([]project.Folder{.Game,.Editor,.Plugins,.Shaders}) {
        if !live_code_paths(root,names[folder],0,&paths) {return}
    }
    slice.sort(paths[:])
    h:blake3.Hasher
    for path in paths {
        full:=project.path(root,path,allocator=context.temp_allocator)
        info,read:=os.lstat(full,context.temp_allocator)
        if read!=nil || info.type!=.Regular {return}
        data,e:=os.read_entire_file(full,context.allocator)
        if e!=nil {return}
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

@(private)
live_code_paths :: proc(root,relative:string,depth:int,paths:^[dynamic]string) -> bool {
    if depth>vcs.DEPTH_MAX {return false}
    full:=project.path(root,relative,allocator=context.temp_allocator)
    info,read:=os.lstat(full,context.temp_allocator)
    if read==.Not_Exist && depth==0 {return true}
    if read!=nil || info.type!=.Directory {return false}
    entries,e:=os.read_all_directory_by_path(full,context.temp_allocator)
    if e!=nil {return false}
    for entry in entries {
        name:=entry.name
        if strings.has_prefix(name,".") || name=="testdata" {continue}
        if entry.type==.Symlink {return false}
        path:=project.path(relative,name,allocator=context.temp_allocator)
        if entry.type==.Directory {
            if !live_code_paths(root,path,depth+1,paths) {return false}
        } else if name==project.PLUGIN_FILE || strings.has_suffix(name,".slang") ||
                  strings.has_suffix(name,".odin") && !strings.has_suffix(name,"_test.odin") {
            if _,err:=append(paths,path);err!=nil {return false}
        }
    }
    return true
}
