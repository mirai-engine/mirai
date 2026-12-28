package build

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import ka "mirai:cook/kai"
import "mirai:cook/shaders"
import "mirai:cook/workspace"
import "mirai:kai"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:online"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/blake3"
import "mirai:std/subprocess"
import "mirai:store"

release_target :: proc() -> online.Release_Target {
    when ODIN_OS==.Windows {return .Windows_X86_64}
    else when ODIN_OS==.Darwin {return .Darwin_Arm64}
    else {return .Linux_X86_64}
}

// Publishing and joining use the same endpoint unless the publisher supplies one.
release_play_endpoint :: proc(server:string,service:="") -> (string,kai.Key,bool) {
    address,key,ok:=kai.server_parse(server)
    port:=strings.last_index_byte(address,':')
    if !ok || port<=0 || key=={} {return "",{},false}
    endpoint:=service
    if endpoint=="" {endpoint,_=os.lookup_env("MIRAI_PLAY_SERVICE",context.temp_allocator)}
    if endpoint=="" {endpoint=fmt.tprintf("%s:7351",address[:port])}
    return endpoint,key,wire.play_service_valid(endpoint)
}

release_entry_name :: proc(entry:string) -> string {
    rest:=entry
    for part in strings.split_iterator(&rest,"/") {
        if len(part)>4 {
            suffix:=part[len(part)-4:]
            if strings.equal_fold(suffix,".app") ||
               rest=="" && strings.equal_fold(suffix,".exe") {return part[:len(part)-4]}
        }
        if rest=="" {return part}
    }
    return ""
}

release_catalog_url :: proc(server,service:string) -> string {
    return hub_url(server,service,"/api/v1/games")
}

hub_url :: proc(server,service,path:string) -> string {
    address,_,ok:=kai.server_parse(server)
    if !ok || !wire.play_service_valid(address) {return ""}
    if service=="" {
        host:=address[:strings.last_index_byte(address,':')]
        if host==kai.OFFICIAL_HOST {host="mirai.net.ar"}
        return fmt.tprintf("https://%s%s",host,path)
    }
    if !wire.play_service_valid(service) {return ""}
    host:=service[:strings.last_index_byte(service,':')]
    local:=host=="127.0.0.1" || host=="[::1]" || host=="localhost"
    return fmt.tprintf("%s://%s%s",local?"http":"https",service,path)
}

release_catalog_fetch :: proc(url:string,detail:=false) -> []u8 {
    if url=="" {return nil}
    r,data,_,e:=subprocess.exec({command={shaders.system_tool("curl"),"-q","--fail",
        "--silent","--globoff","--max-time",detail?"3":"15",
        "--max-filesize",detail?"131072":"12582912",url}},context.temp_allocator)
    if e!=nil || r.exit_code!=0 {return nil}
    return data
}

release_catalog_read :: proc(data:[]u8,server,after:string) -> (online.Public_Catalog,string) {
    bad :: "Invalid public catalog."
    a:=context.temp_allocator
    catalog:online.Public_Catalog
    key:kai.Key
    if json.unmarshal(data,&catalog,allocator=a)!=nil ||
       !kai.hex_parse(catalog.key,key[:]) || key=={} {return {},bad}
    if _,pinned,ok:=kai.server_parse(server);!ok || pinned!=key {
        return {},"Catalog key does not match the configured server."
    }
    if len(catalog.games)>online.CATALOG_PAGE_SIZE || catalog.next!="" &&
       (!online.catalog_cursor_valid(catalog.next) || after!="" && catalog.next>=after) {return {},bad}
    return catalog,""
}

Release_Install :: struct {
    game_id,release_id,visibility,server,publisher,installed_dir,saves_dir,exe:string,
}

release_default_root :: proc() -> string {
    root,_:=project.user_data_folder(project.USER_ORGANIZATION,"Games",context.temp_allocator)
    return root
}

Release_Transfer :: struct {
    progress:remote.Progress,
    size:i64,
    phase:enum u32 {Active,Cancelled,Finishing},
}

// Cancellation and committing a verified directory must have a single winner.
release_cancel :: proc(transfer:^Release_Transfer,cancel:^bool) {
    if _,ok:=sync.atomic_compare_exchange_strong(&transfer.phase,.Active,.Cancelled);ok {
        sync.atomic_store(cancel,true)
    }
}

@(private)
release_finish_transfer :: proc(l:^remote.Session,transfer:^Release_Transfer) -> bool {
    if l.cancel!=nil && sync.atomic_load(l.cancel) {return false}
    if transfer==nil {return true}
    _,ok:=sync.atomic_compare_exchange_strong(&transfer.phase,.Active,.Finishing)
    return ok
}

@(private)
PLAY_SOURCE :: "mirai.play.source"

// Preserve the signed template for fingerprinting, including the original version line
// of an already published build. Only the selected manifest determines the installed ID.
@(private)
release_installed :: proc(dir:string,m:^online.Release_Manifest,item:^online.Release_Artifact,
                          fresh:bool) -> bool {
    a:=context.temp_allocator
    p:Release_Plan
    defer release_plan_destroy(&p)
    te:os.Error
    if p.tree,te=os.read_entire_file(project.path(dir,INSTALL_TREE,allocator=a),context.allocator);te!=nil {return false}
    if blake3.hash(p.tree)!=blake3.Hash(item.tree) || release_plan_tree(&p,max(i64),max(int))!=.None ||
       p.files[p.entry].path!=base.text_get(item.entry[:]) {return false}
    play:=project.path(dir,"mirai.play",allocator=a)
    source:=project.path(dir,PLAY_SOURCE,allocator=a)
    if fresh {
        if _,e:=os.lstat(source,a);e!=.Not_Exist || os.rename(play,source)!=nil {return false}
    }
    read :: proc(path:string) -> string {
        info,e:=os.lstat(path,context.temp_allocator)
        if e!=nil || info.type!=.Regular || info.size<=0 || info.size>=512 {return ""}
        when ODIN_OS!=.Windows {if .Execute_User in info.mode {return ""}}
        data,err:=os.read_entire_file(path,context.temp_allocator)
        return err==nil?string(data):""
    }
    template:=read(source)
    rest:=template
    game:=strings.split_iterator(&rest,"\n") or_return
    _=strings.split_iterator(&rest,"\n") or_return
    if game!=ka.hex(m.game_id[:]) || rest=="" {return false}
    meta:=fmt.tprintf("%s\n%s\n%s",game,ka.hex(m.release_id[:]),rest)
    if fresh && os.write_entire_file(play,meta)!=nil {return false}
    if read(play)!=meta {return false}
    return release_tree_holds(&p,dir,template,item.target==.Windows_X86_64)
}

// The launcher and CLI verify the same immutable files on every launch.
release_install :: proc(l:^remote.Session,m:^online.Release_Manifest,install_root:string,
                 transfer:^Release_Transfer=nil,current:=false,
                 launch:=false,invite:="") -> (
    r:Release_Install,why:string,
) {
    a:=context.temp_allocator
    if l==nil || m==nil || online.release_manifest_verify(m)!=.None {return {},"Invalid signed manifest"}
    target:=release_target()
    item:^online.Release_Artifact
    for &x in m.artifacts[:m.artifact_count] {if x.target==target {item=&x}}
    if item==nil {return {},fmt.tprintf("This release has no build for %v",target)}
    r.game_id,r.release_id=ka.hex(m.game_id[:]),ka.hex(m.release_id[:])
    r.publisher=ka.hex(m.publisher[:])
    r.server=strings.clone(l.server,a)
    r.visibility=m.visibility==.Public?"public":"private"
    root:=install_root
    if root=="" {
        root=release_default_root()
        if root=="" {return {},"Pass --install-root with a writable folder"}
    }
    dir:=release_install_dir(root,r.game_id,r.release_id,a)
    saves:=release_saves_dir(root,r.game_id,a)
    if dir=="" || saves=="" {return {},"Invalid installation path"}
    lock,problem:=release_game_lock(root,r.game_id)
    if problem!="" {return {},problem}
    defer workspace.lock_release(&lock)
    entry:=base.text_get(item.entry[:])
    info,stat:=os.lstat(dir,a)
    if stat!=.Not_Exist && (stat!=nil || info.type!=.Directory) {
        return {},"Cannot access the installed game directory."
    }
    if !os.is_dir(saves) && os.make_directory_all(saves)!=nil {return {},"Cannot create saves folder"}
    repair:=stat==nil
    if !repair || !release_installed(dir,m,item,false) {
        parent:=os.dir(dir)
        if os.make_directory_all(parent)!=nil {return {},"Cannot create install root"}
        stage,se:=os.make_directory_temp(parent,".download-*",a)
        if se!=nil {return {},"Cannot stage game archive"}
        defer os.remove_all(stage)
        previous:=l.progress
        defer l.progress=previous
        if transfer!=nil {
            l.progress=&transfer.progress
            sync.atomic_store(&transfer.size,i64(item.size))
        }
        copies,_:=release_copies(root,r.game_id)
        fresh:=project.path(stage,"verified",allocator=a)
        if why:=release_fetch(l,m,item,copies,stage,fresh,transfer);why!="" {return {},why}
        if l.cancel!=nil && sync.atomic_load(l.cancel) {return {},"Cancelled"}
        if !release_installed(fresh,m,item,true) {
            return {},"Downloaded files failed verification."
        }
        if !release_finish_transfer(l,transfer) {return {},"Cancelled"}
        // Keep unexpected local files outside the executable tree, even if the swap fails.
        backup:=""
        if repair {
            folder,e:=os.make_directory_temp(parent,"recovered-*",a)
            if e!=nil {return {},"Cannot preserve the previous installation."}
            backup=project.path(folder,r.release_id,allocator=a)
            if os.rename(dir,backup)!=nil {
                os.remove(folder)
                return {},"Cannot move the previous installation. Close the game and retry."
            }
        }
        if os.rename(fresh,dir)!=nil {
            if repair && os.rename(backup,dir)!=nil {
                return {},fmt.tprintf("Cannot replace the game. Original files saved at %s.",backup)
            }
            return {},"Cannot finish the installation. Try again."
        }
    } else if !release_finish_transfer(l,transfer) {return {},"Cancelled"}
    if current {release_prune(l,m,root,r.game_id)}
    r.installed_dir,r.saves_dir=dir,saves
    r.exe=project.path(dir,entry,allocator=a)
    if launch {
        args:=[?]string{r.exe,"--saves-dir",saves,"--game-id",r.game_id,
                        "--release-id",r.release_id,"--match-stdin"}
        desc:=os.Process_Desc{command=args[:3],working_dir=dir}
        defer if desc.stdin!=nil {os.close(desc.stdin)}
        if invite!="" {
            // The invitation must never appear in the process list or on disk.
            input,output,e:=os.pipe()
            if e!=nil {return {},"Cannot open a private pipe to the game."}
            desc.stdin=input
            n,we:=os.write_string(output,invite)
            os.close(output)
            if we!=nil || n!=len(invite) {return {},"Cannot send the code to the game."}
            desc.command=args[:]
        }
        if _,why:=release_start(&lock,desc);why!="" {return {},why}
    }
    return r,""
}

@(private)
Release_Remote :: struct {l:^remote.Session,m:^online.Release_Manifest,a:^online.Release_Artifact}

@(private)
release_remote_read :: proc(data:rawptr,offset:i64,out:[]u8) -> bool {
    r:=(^Release_Remote)(data)
    return online.release_read(r.l,r.m,r.a,offset,out)==.None
}

// The ranges of an archive fetched into file, each {offset, size, where file holds it}.
@(private)
Release_Fetched :: struct {file:^os.File,ranges:[dynamic][3]i64}

@(private)
release_fetched_read :: proc(data:rawptr,offset:i64,out:[]u8) -> bool {
    f:=(^Release_Fetched)(data)
    at,held:=release_fetched_at(f,offset,i64(len(out)))
    if !held {return false}
    n,e:=os.read_at(f.file,out,at)
    return e==nil && n==len(out)
}

// Where the file holds a range of the archive.
@(private)
release_fetched_at :: proc(f:^Release_Fetched,offset,size:i64) -> (at:i64,held:bool) {
    lo,hi:=0,len(f.ranges)
    for lo<hi {
        mid:=(lo+hi)/2
        if f.ranges[mid][0]<=offset {lo=mid+1} else {hi=mid}
    }
    if lo==0 {return}
    r:=f.ranges[lo-1]
    return r[2]+offset-r[0],offset+size<=r[0]+r[1]
}

// A gap of frames already held that a download reads through rather than asking again.
@(private) RELEASE_FETCH_SLACK :: 64<<10

// Downloads the tree, then only the frames no installed copy of the game holds, and rebuilds
// the files into fresh. Every chunk is checked against the signed tree.
@(private)
release_fetch :: proc(l:^remote.Session,m:^online.Release_Manifest,item:^online.Release_Artifact,
                      copies:[]string,stage,fresh:string,transfer:^Release_Transfer) -> string {
    a:=context.temp_allocator
    rr:=Release_Remote{l,m,item}
    p,pe:=release_plan({&rr,release_remote_read,i64(item.size)},blake3.Hash(item.tree),
                       online.RELEASE_BYTES_MAX,1000000)
    if pe!=.None {
        if l.cancel!=nil && sync.atomic_load(l.cancel) {return "Cancelled"}
        return fmt.tprintf("Cannot install game: %v",pe)
    }
    defer release_plan_destroy(&p)
    local:=make(map[store.Hash]Release_Local,len(p.frames),a)
    for frame in p.frames {local[frame.address]={}}
    release_local_index(copies,&local)
    spans:=make([dynamic][2]i64,0,len(p.frames),a)
    for frame in p.frames {
        if local[frame.address].path=="" {append(&spans,[2]i64{frame.offset,i64(frame.stored)})}
    }
    // What is asked of the server at once. The bucket gives the frames alone.
    reads:=make([dynamic]kai.Span_Read,a)
    if kai.reads_merge(spans[:],RELEASE_FETCH_SLACK,kai.FRAME_FILL,&reads)!=.None {return "Invalid game archive"}
    needed:i64
    for r in reads {needed+=r.size}
    for f in p.files {needed+=i64(f.record.size)}
    if free,known:=base.disk_free(stage);known && free<needed {
        return fmt.tprintf("The disk has %s free and the game needs %s to install.",base.bytes_text(free),base.bytes_text(needed))
    }
    if transfer!=nil {
        planned:=i64(len(p.tree)+len(p.frames)*size_of(online.Release_Frame))
        for r in reads {planned+=r.size}
        sync.atomic_store(&transfer.size,planned)
    }
    file,e:=os.open(project.path(stage,"fetched",allocator=a),{.Read,.Write,.Create,.Excl},
                    {.Read_User,.Write_User})
    if e!=nil {return "Cannot stage game archive"}
    defer os.close(file)
    fetched:=Release_Fetched{file=file,ranges=make([dynamic][3]i64,0,len(reads),a)}
    at:i64
    for r in reads {
        append(&fetched.ranges,[3]i64{r.offset,r.size,at})
        at+=r.size
    }
    Direct :: struct {fetched:^Release_Fetched,spans:[][2]i64,done:[]bool}
    direct:=Direct{&fetched,spans[:],make([]bool,len(spans),a)}
    err:=online.release_read_direct(l,m,item,spans[:],&direct,proc(data:rawptr,offset:i64,bytes:[]u8) -> bool {
        d:=(^Direct)(data)
        i,found:=slice.binary_search_by(d.spans,offset,proc(span:[2]i64,offset:i64) -> slice.Ordering {return slice.cmp(span[0],offset)})
        if !found || d.spans[i][1]!=i64(len(bytes)) {return false}
        place,held:=release_fetched_at(d.fetched,offset,i64(len(bytes)))
        if !held {return false}
        n,we:=os.write_at(d.fetched.file,bytes,place)
        d.done[i]=we==nil && n==len(bytes)
        return d.done[i]
    })
    if err!=.None {return kai.error_text(err)}
    buffer:=make([]u8,kai.FRAME_FILL,a)
    for r,i in reads {
        whole:=true
        for done in direct.done[r.first:][:r.count] {whole&&=done}
        if whole {continue}
        piece:=buffer[:r.size]
        if re:=online.release_read(l,m,item,r.offset,piece);re!=.None {return kai.error_text(re)}
        if n,we:=os.write_at(file,piece,fetched.ranges[i][2]);we!=nil || n!=len(piece) {return "Cannot stage game archive"}
    }
    if ue:=release_unpack(&p,{&fetched,release_fetched_read,i64(item.size)},&local,fresh);ue!=.None {
        return fmt.tprintf("Cannot install game: %v",ue)
    }
    if os.write_entire_file(project.path(fresh,INSTALL_TREE,allocator=a),p.tree)!=nil {return "Cannot stage game archive"}
    return ""
}

// All versions share saves. Hold the lock through verification and hand it to the
// player so even a different launcher cannot replace or run the game until exit.
release_game_lock :: proc(root,game:string) -> (workspace.Lock,string) {
    id:online.Game_Id
    if root=="" || !kai.hex_parse(game,id[:]) || id=={} {return {},"Invalid game ID"}
    path:=project.path(root,game,"play.lock",allocator=context.temp_allocator)
    lock,taken,_,failed:=workspace.lock_take(path,"Mirai Player")
    if failed {return {},"Cannot lock the game folder."}
    if !taken {return {},"Game already running or being installed."}
    return lock,""
}

@(private)
release_start :: proc(lock:^workspace.Lock,desc:os.Process_Desc) -> (subprocess.Process,string) {
    child,e:=subprocess.detached(desc,{lock.handle})
    if e!=nil {return {},fmt.tprintf("Cannot start game (%v)",e)}
    workspace.lock_hand_over(lock)
    return child,""
}

// Only immediate release ID directories are managed. Saves and recovered copies stay put.
release_copies :: proc(root,game:string) -> (paths:[]string,ok:bool) {
    id:online.Game_Id
    if root=="" || !kai.hex_parse(game,id[:]) || id=={} {return nil,false}
    a:=context.temp_allocator
    folder:=root
    for part in ([2]string{game,"releases"}) {
        folder=project.path(folder,part,allocator=a)
        info,e:=os.lstat(folder,a)
        if e==.Not_Exist {return nil,true}
        if e!=nil || info.type!=.Directory {return nil,false}
    }
    entries,e:=os.read_all_directory_by_path(folder,a)
    if e!=nil {return nil,false}
    versions:=make([dynamic]string,a)
    for entry in entries {
        release:online.Release_Id
        if entry.type!=.Directory || !kai.hex_parse(entry.name,release[:]) || release=={} {continue}
        dir:=release_install_dir(root,game,entry.name,a)
        info,err:=os.lstat(dir,a)
        if err!=nil || info.type!=.Directory {return nil,false}
        if _,err:=append(&versions,dir);err!=nil {return nil,false}
    }
    return versions[:],true
}

// An invitation or an explicit version can install an older build alongside the current one.
// Only delete a previous release whose entire contents still match its signed manifest.
@(private)
release_prune :: proc(l:^remote.Session,m:^online.Release_Manifest,root,game:string) {
    copies,ok:=release_copies(root,game)
    if !ok {return}
    for dir in copies {
        id:online.Release_Id
        if !kai.hex_parse(os.base(dir),id[:]) || id==m.release_id {continue}
        previous,e:=online.release_get(l,m.game_id,id)
        if e!=.None || previous.publisher!=m.publisher || previous.created_at>m.created_at {continue}
        for &item in previous.artifacts[:previous.artifact_count] {
            if item.target!=release_target() {continue}
            if release_installed(dir,&previous,&item,false) {os.remove_all(dir)}
        }
    }
}
