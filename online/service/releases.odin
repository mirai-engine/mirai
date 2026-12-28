package service

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:online"
import "mirai:std/base"
import "mirai:store"

// A file the catalog shows of a release; nil when it has none that is valid.
@(private)
release_catalog_file :: proc(s:^store.Store,m:^online.Release_Manifest,path:string) -> []u8 {
    for &a in m.artifacts[:m.artifact_count] {
        entry,e:=kai.tree_entry(s,a.tree,path)
        if e!=.None || entry.kind!=.File || entry.address=={} || entry.size>online.COVER_LIMIT {continue}
        o,oe:=store.object_open(s,entry.address)
        if oe!=.None {continue}
        defer store.object_close(&o)
        if store.object_size(&o)!=entry.size {continue}
        bytes:=make([]u8,int(entry.size),context.temp_allocator)
        if store.object_read(&o,0,bytes)==.None && online.catalog_file_valid(path,bytes) {return bytes}
    }
    return nil
}

// Publishes m once the store of its account has all of it. lacking: chunks of it that are to be sent.
@(private)
release_commit :: proc(se:^Release_Caller,account:kai.Principal_Id,m:^online.Release_Manifest) -> (lacking:int,why:string,error:authority.Error) {
    sv:=se.service
    b:=sv.backing
    if m.publisher!=account {return 0,"",.Unauthorized}
    // An exact retry must not move the head, even following a rollback.
    old,oe:=release_get(b,m.game_id,se.key,m.release_id,write=true)
    if oe==.None {return 0,"",old.manifest==m^?.None:.Exists}
    if oe!=.Missing {return 0,"",oe}
    r,re:=hub.releases_take(sv,account)
    if re!=.None {return re==.Missing?1:0,"",re==.Missing?.None:re}
    defer hub.releases_done(sv,r)
    // No sweep takes what is named from here to its document.
    sync.mutex_lock(&sv.release_lock)
    defer sync.mutex_unlock(&sv.release_lock)
    lacking,why=release_account_room(sv,r.s,m) or_return
    if lacking>0 {return}
    if why!="" {return 0,why,.Too_Large}
    release_folders_check(r.s,m) or_return
    if store.commit(r.s)!=.None {return 0,"",.Io}
    now:=time.now()._nsec
    release_publish(b,se.key,m,now) or_return
    // It is published. What is not let go now, the sweep lets go.
    if channels,ce:=release_channels(b,account);ce==.None {_=release_trim(sv,r.s,channels,now)}
    // Cache by release so a rollback never shows the artwork of a later build.
    for ext,k in ([2]string{"png","txt"}) {
        file:=release_catalog_file(r.s,m,k==0?online.RELEASE_COVER:online.RELEASE_ABOUT)
        path:=release_cover_path(sv,m.game_id,m.release_id,ext)
        if len(file)>0 && (os.is_dir(os.dir(path)) || os.make_directory_all(os.dir(path))==nil) {
            _=base.file_write_atomic(path,file)
        }
    }
    return
}

// Whether the folders of m hold files alone, few enough, and the program each says it starts.
@(private)
release_folders_check :: proc(s:^store.Store,m:^online.Release_Manifest) -> authority.Error {
    for &a in m.artifacts[:m.artifact_count] {
        files:=make([dynamic]kai.File,context.temp_allocator)
        if kai.tree_files(s,a.tree,&files,context.temp_allocator)!=.None || len(files)>online.RELEASE_FILES_MAX {return .Invalid_Argument}
        entry:=false
        for f in files {
            if f.kind!=.File && f.kind!=.Executable {return .Invalid_Argument}
            entry||=f.kind==.Executable && f.path==base.text_get(a.entry[:])
        }
        if !entry {return .Invalid_Argument}
    }
    return .None
}

// The chunks of the files of a release for one system, as who reads them asks: names
// is what says which files there are and what each is made of.
@(private)
Release_Folder :: struct {
    tree:store.Hash,
    chunks:map[store.Hash]struct{},
    names:[]store.Hash,
}

@(private)
release_folder_destroy :: proc(f:^Release_Folder) {
    delete(f.chunks)
    delete(f.names)
    f^={}
}

@(private)
release_folder_read :: proc(f:^Release_Folder,s:^store.Store,tree:store.Hash) -> authority.Error {
    if f.tree==tree {return .None}
    release_folder_destroy(f)
    span:=kai.span_make()
    seen:=make(map[store.Hash]struct{},context.temp_allocator)
    chunks,names:=make([dynamic]store.Hash,context.temp_allocator),make([dynamic]store.Hash,context.temp_allocator)
    if kai.tree_chunks(s,&span,tree,&seen,&chunks,&names)!=.None {return .Io}
    if reserve(&f.chunks,len(chunks)+len(names))!=nil {return .Out_Of_Memory}
    for list in ([2][]store.Hash{chunks[:],names[:]}) {for a in list {f.chunks[a]={}}}
    e:mem.Allocator_Error
    if f.names,e=slice.clone(names[:]);e!=nil {return .Out_Of_Memory}
    f.tree=tree
    return .None
}

@(private)
release_cover_path :: proc(sv:^Service,game:online.Game_Id,release:online.Release_Id,ext:="png") -> string {
    return fmt.tprintf("%s/catalog/%s/%s.%s",sv.root,hub.id_text(game),hub.id_text(release),ext)
}

@(private)
request_release :: proc(se:^Release_Caller,kind:online.Msg,id:u32,r:^kai.Reader) -> bool {
    sv:=se.service
    b:=sv.backing
    account:kai.Principal_Id
    if kind==.Release_Commit || kind==.Release_Room {
        account=authority.user_of(b,se.key)
        if account=={} {return hub.refuse(se,id,.Unauthorized,hub.RELEASE_WHY)}
    }
    if kind==.Release_Commit {
        m,e:=online.release_manifest_decode(r.data)
        if e!=.None {return hub.refuse(se,id,.Invalid,"invalid signed release manifest")}
        if m.signing_key!=se.key {return hub.settle(se,id,.Unauthorized)}
        lacking,why,ce:=release_commit(se,account,&m)
        if why!="" {return hub.refuse(se,id,.Full,why)}
        if ce!=.None {return hub.settle(se,id,ce)}
        count:=u32le(lacking)
        return hub.answer(se,id,mem.ptr_to_bytes(&count))
    }
    game:=kai.read_value(r,online.Game_Id)
    if kind==.Release_Room {
        size:=i64(kai.read_value(r,i64le))
        if !hub.whole(r) || size<=0 {return hub.settle(se,id,.Invalid_Argument)}
        why,ae:=release_account_fits(sv,account,game,size)
        if why!="" {return hub.refuse(se,id,ae==.Too_Large?.Full:.Unauthorized,why)}
        return hub.settle(se,id,ae)
    }
    if kind==.Release_List {
        if !hub.whole(r) {return false}
        d,e:=release_read(b,game)
        if e!=.None {return hub.settle(se,id,e)}
        trusted:=release_trusted(b,&d,se.key)
        ids:[online.RELEASES_MAX]online.Release_Id
        n:=0
        for &x in d.releases {
            if trusted || release_shown(&d,&x) {ids[n]=x.release_id;n+=1}
        }
        if n==0 {return hub.settle(se,id,.Unauthorized)}
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,d.head)
        kai.write_value(&w,u16le(n))
        for item in ids[:n] {kai.write_value(&w,item)}
        if w.failed {return hub.settle(se,id,.Out_Of_Memory)}
        return hub.answer(se,id,w.data[:])
    }
    if kind==.Release_Remove {return request_remove(se,id,game,r)}
    version:=kai.read_value(r,online.Release_Id)
    if r.short || kind!=.Release_Get && kind!=.Release_Packed && !hub.whole(r) {return false}
    x,e:=release_get(b,game,se.key,version,&se.release_access,kind==.Release_Rollback)
    if e!=.None {return hub.settle(se,id,e)}
    if kind==.Release_Resolve {return hub.answer(se,id,mem.ptr_to_bytes(&x.manifest))}
    s,te:=hub.releases_take(sv,x.publisher)
    if te!=.None {return hub.settle(se,id,te)}
    defer hub.releases_done(sv,s)
    if kind==.Release_Rollback {
        if version=={} {return hub.settle(se,id,.Invalid_Argument)}
        sync.mutex_lock(&sv.release_lock)
        defer sync.mutex_unlock(&sv.release_lock)
        lacking,why,ae:=release_account_room(sv,s.s,&x.manifest)
        if why!="" {return hub.refuse(se,id,.Full,why)}
        if ae!=.None || lacking>0 {return hub.settle(se,id,ae!=.None?ae:.Missing)}
        return hub.settle(se,id,release_rollback(b,game,se.key,version))
    }
    target:=kai.read_value(r,online.Release_Target)
    addresses:=kai.addresses_read(r)
    if !hub.whole(r) {return false}
    for &a in x.artifacts[:x.artifact_count] {
        if a.target!=target || version=={} {continue}
        // What the store has beside this game is not asked here.
        f:=&se.release_folder
        if fe:=release_folder_read(f,s.s,a.tree);fe!=.None {return hub.settle(se,id,fe)}
        for c in addresses {if c not_in f.chunks {return hub.settle(se,id,.Unauthorized)}}
        if len(addresses)==0 {addresses=f.names}
        return hub.releases_answer(se,id,x.publisher,addresses,kind==.Release_Packed)
    }
    return hub.settle(se,id,.Missing)
}

@(private)
request_remove :: proc(se:^Release_Caller,id:u32,game:online.Game_Id,r:^kai.Reader) -> bool {
    sv:=se.service
    secret:=kai.read_value(r,[32]u8)
    allow:=kai.read_value(r,u8)
    if !hub.whole(r) || allow>1 {return false}
    by:kai.Principal_Id
    if secret=={} {
        by=authority.user_of(sv.backing,se.key)
        if by=={} || allow==1 {return hub.settle(se,id,.Unauthorized)}
    } else if !hub.is_operator(sv,secret) {return hub.settle(se,id,.Unauthorized)}
    d,e:=release_read(sv.backing,game)
    if re:=release_remove(sv.backing,game,by,allow==1);re!=.None {return hub.settle(se,id,re)}
    // Its files go now, and what an upload under way sent stays.
    if e==.None {_=release_sweep_account(sv,d.publisher,time.now(),store.GRACE)}
    os.remove_all(fmt.tprintf("%s/catalog/%s",sv.root,hub.id_text(game)))
    return hub.answer(se,id)
}
