package kai

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import "mirai:std/base"
import "mirai:store"

@(test)
detached_workspaces_freeze_one_revision_even_when_its_commit_is_rewritten :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-detach")
    if folder=="" {return}
    s,e:=store.open(path_join(folder,"store"))
    if !testing.expect_value(t,e,store.Error.None) {return}
    defer store.close(&s)
    author:=identity_make()
    commit:=Commit{id=random_id(Commit_Id),author=author.key}
    revisions:[2]Revision
    for text,i in ([]string{"original","rewritten"}) {
        address,put:=store.put(&s,transmute([]u8)text)
        if !testing.expect_value(t,put,store.Error.None) {return}
        tree,built:=tree_build(&s,[]File{{path="game/a.odin",kind=.File,address=address,size=u64(len(text))}})
        if !testing.expect_value(t,built,Error.None) {return}
        commit.tree=tree
        revision,written:=commit_put(&s,&commit,&author)
        if !testing.expect_value(t,written,Error.None) {return}
        revisions[i]=revision
    }
    a,b,c:=path_join(folder,"a"),path_join(folder,"b"),path_join(folder,"c")
    for dir in ([]string{a,b,c}) {testing.expect_value(t,os.make_directory(dir),nil)}
    for bad in ([]string{"../outside",".kai/workspace",".Kai/config","game/.kai/lock",".mirai/store/LAYOUT","game//a"}) {
        testing.expect_value(t,workspace_detach(&s,revisions[0],a,{{path=bad}}),Error.Invalid_Argument)
    }
    testing.expect_value(t,workspace_detach(&s,revisions[0],a,{{path="assets/main",data=transmute([]u8)string("RAM")}}),Error.None)
    testing.expect_value(t,workspace_detach(&s,revisions[0],b),Error.None)
    testing.expect_value(t,workspace_detach(&s,revisions[1],c),Error.None)
    testing.expect_value(t,os.write_entire_file(path_join(a,"game/a.odin"),transmute([]u8)string("local")),nil)
    for x in ([]struct{root,path,want:string}{{a,"assets/main","RAM"},{a,"game/a.odin","local"},{b,"game/a.odin","original"},{c,"game/a.odin","rewritten"}}) {
        data,err:=os.read_entire_file(path_join(x.root,x.path),context.temp_allocator)
        testing.expect_value(t,err,nil)
        testing.expect_value(t,string(data),x.want)
        _,linked:=workspace_repo_of(x.root)
        testing.expect(t,!linked)
    }
    testing.expect(t,!os.exists(path_join(b,"assets/main")))
}

@(test)
a_tree_exports_once_without_workspace_state_or_links :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-export")
    if folder=="" {return}
    s,e:=store.open(path_join(folder,"store"))
    if !testing.expect_value(t,e,store.Error.None) {return}
    defer store.close(&s)
    root:=path_join(folder,"guest")
    if !testing.expect_value(t,os.make_directory(root),nil) {return}
    address,put:=store.put(&s,transmute([]u8)string("hello"))
    if !testing.expect_value(t,put,store.Error.None) {return}
    file:=File{path="game/text",kind=.File,address=address,size=5}
    for path in ([]string{".MiRAi/store/LAYOUT","unresolved"}) {
        bad:=file
        bad.path=path
        if path=="unresolved" {bad.kind=.Conflict}
        tree,build:=tree_build(&s,[]File{bad})
        if !testing.expect_value(t,build,Error.None) {return}
        testing.expect_value(t,tree_export(&s,tree,root),Error.Invalid_Argument)
    }
    empty:=File{path="empty",kind=.File,address=empty_address()}
    tree,build:=tree_build(&s,[]File{empty,file})
    if !testing.expect_value(t,build,Error.None) {return}
    testing.expect_value(t,tree_export(&s,tree,root,[]store.Hash{address}),Error.Missing)
    stopped:=true
    testing.expect_value(t,tree_export(&s,tree,root,stop=&stopped),Error.Unreachable)
    link:=path_join(folder,"link")
    if os.symlink(root,link)==nil {
        testing.expect_value(t,tree_export(&s,tree,link),Error.Invalid_Argument)
    }
    if !testing.expect_value(t,tree_export(&s,tree,root),Error.None) {return}
    testing.expect(t,!os.exists(path_join(root,".mirai")) && os.is_file(path_join(root,"empty")))
    bytes,read:=os.read_entire_file(path_join(root,file.path),context.temp_allocator)
    testing.expect(t,read==nil && string(bytes)=="hello")
    testing.expect_value(t,tree_export(&s,tree,root),Error.Invalid_Argument)
}

@(test)
exports_clone_only_unchanged_files_and_preserve_the_previous_project :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-reexport")
    if folder=="" {return}
    s,e:=store.open(path_join(folder,"store"))
    if !testing.expect_value(t,e,store.Error.None) {return}
    defer store.close(&s)
    data:=make([]u8,128<<10,context.temp_allocator)
    data[0]=7
    address,put:=store.put(&s,data)
    if !testing.expect_value(t,put,store.Error.None) {return}
    old:=path_join(folder,"old")
    fresh:=path_join(folder,"new")
    for root in ([]string{old,fresh}) {if !testing.expect_value(t,os.make_directory(root),nil) {return}}
    files:=[4]File{}
    for path,i in ([]string{"a-b","a/file","changed"}) {files[i]={path=path,kind=.File,address=address,size=u64(len(data))}}
    small,small_put:=store.put(&s,data[:32])
    if !testing.expect_value(t,small_put,store.Error.None) {return}
    files[3]={path="game/main.odin",kind=.File,address=small,size=32}
    tree,built:=tree_build(&s,files[:])
    if !testing.expect_value(t,built,Error.None) {return}
    source:Tree_Export
    defer export_free(&source)
    if !testing.expect_value(t,tree_export(&s,tree,old,record=&source),Error.None) {return}
    {
        for f in files {
            row,known:=stat_find(&source.index,f.path)
            if !testing.expect(t,known) {return}
            // Simulate files older than the time resolution of the volume.
            old_time:=time.time_add(time.now(),-time.Hour)
            path:=path_join(old,f.path)
            if !testing.expect_value(t,os.change_times(path,old_time,old_time),nil) {return}
            info,err:=os.lstat(path,context.temp_allocator)
            if !testing.expect_value(t,err,nil) {return}
            row.mtime_ns=time.to_unix_nanoseconds(info.modification_time)
        }
    }
    export_seal(&source)
    // With just the tree and no payload, only a clone can supply the unchanged file.
    if probe:=path_join(folder,"probe");base.file_clone(path_join(old,"a-b"),probe,file_permissions(false)) {
        empty,opened:=store.open(path_join(folder,"metadata"))
        if !testing.expect_value(t,opened,store.Error.None) {return}
        defer store.close(&empty)
        one,put_tree:=tree_build(&empty,files[:1])
        if !testing.expect_value(t,put_tree,Error.None) {return}
        copy_root:=path_join(folder,"copy")
        if !testing.expect_value(t,os.make_directory(copy_root),nil) {return}
        both,two:=tree_build(&empty,{files[0],files[3]})
        if !testing.expect_value(t,two,Error.None) {return}
        detached:=export_source(old,&source.index)
        defer export_free(&detached)
        original,_:=stat_find(&source.index,files[3].path)
        original.flags|=STAT_ABSENT
        // A later workspace scan cannot change the clone job's metadata.
        testing.expect_value(t,tree_export(&empty,both,copy_root,previous=&detached),Error.None)
        original.flags&=~STAT_ABSENT
        sparse:=path_join(folder,"sparse")
        if !testing.expect_value(t,os.make_directory(sparse),nil) {return}
        seed:Tree_Export
        defer export_free(&seed)
        testing.expect_value(t,tree_export(&empty,both,sparse,previous=&detached,record=&seed,
            only={"game"}),Error.None)
        testing.expect(t,len(seed.index.rows)==1 && !os.exists(path_join(sparse,"a-b")))
        testing.expect_value(t,os.write_entire_file(path_join(copy_root,files[3].path),data),nil)
        prior,read:=os.read_entire_file(path_join(old,files[3].path),context.temp_allocator)
        testing.expect(t,read==nil && len(prior)==32 && prior[0]==7)
        // Even an exact stat match cannot vouch for a file exposed too soon.
        row,_:=stat_find(&source.index,"a-b")
        row.flags|=STAT_RACY
        racy:=path_join(folder,"racy")
        if !testing.expect_value(t,os.make_directory(racy),nil) {return}
        testing.expect_value(t,tree_export(&empty,one,racy,previous=&source),Error.Missing)
        row.flags&=~STAT_RACY
        // The original inode behind a new directory link is no longer a source.
        nested:=path_join(old,"a")
        moved:=path_join(folder,"outside")
        if !testing.expect_value(t,os.rename(nested,moved),nil) {return}
        if os.symlink(moved,nested)==nil {
            linked,built:=tree_build(&empty,files[1:2])
            if !testing.expect_value(t,built,Error.None) {return}
            testing.expect_value(t,tree_export(&empty,linked,racy,previous=&source),Error.Missing)
            if !testing.expect_value(t,os.remove(nested),nil) {return}
        }
        if !testing.expect_value(t,os.rename(moved,nested),nil) {return}
    }
    local:=path_join(old,"a/file")
    if !testing.expect_value(t,os.write_entire_file(local,transmute([]u8)string("local")),nil) {return}
    data[0]=8
    changed,stored:=store.put(&s,data)
    if !testing.expect_value(t,stored,store.Error.None) {return}
    files[2].address=changed
    next,rebuilt:=tree_build(&s,files[:])
    if !testing.expect_value(t,rebuilt,Error.None) {return}
    testing.expect_value(t,tree_export(&s,next,fresh,[]store.Hash{address},previous=&source),Error.Missing)
    if !testing.expect_value(t,tree_export(&s,next,fresh,previous=&source),Error.None) {return}
    for f,i in files {
        path:=path_join(fresh,f.path)
        when ODIN_OS!=.Windows {
            info,e:=os.lstat(path,context.temp_allocator)
            testing.expect(t,e==nil && info.mode&os.Permissions_Execute_All=={})
        }
        bytes,read:=os.read_entire_file(path,context.temp_allocator)
        testing.expect(t,read==nil && u64(len(bytes))==f.size && bytes[0]==(i==2?8:7))
    }
    testing.expect_value(t,os.write_entire_file(path_join(fresh,"a-b"),data),nil)
    prior,read:=os.read_entire_file(path_join(old,"a-b"),context.temp_allocator)
    testing.expect(t,read==nil && len(prior)==len(data) && prior[0]==7)
    untouched,err:=os.read_entire_file(local,context.temp_allocator)
    testing.expect(t,err==nil && string(untouched)=="local")
}

@(test)
sparse_exports_filter_payloads_and_overlays_before_writing :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-sparse-export")
    s,e:=store.open(path_join(folder,"store"))
    if !testing.expect_value(t,e,store.Error.None) {return}
    defer store.close(&s)
    data:=transmute([]u8)string("yes")
    address,put:=store.put(&s,data)
    if !testing.expect_value(t,put,store.Error.None) {return}
    paths:=[]string{IGNORE_FILE,"src/a","src/b","src2/a"}
    files:=[4]File{}
    for path,i in paths {files[i]={path=path,kind=.File,address=address,size=3}}
    tree,built:=tree_build(&s,files[:])
    if !testing.expect_value(t,built,Error.None) {return}
    author:=identity_make()
    commit:=Commit{id=random_id(Commit_Id),tree=tree,author=author.key}
    revision,written:=commit_put(&s,&commit,&author)
    if !testing.expect_value(t,written,Error.None) {return}
    for x,i in ([]struct{only,exclude:[]string,want:[5]bool}{
        {nil,nil,{true,true,true,true,true}},
        {{"src/a"},nil,{true,true,false,false,false}},
        {nil,{"src"},{true,false,false,true,false}},
        {{"src"},{"src/b"},{true,true,false,false,true}},
        {{"src"},{"src",IGNORE_FILE},{}},
    }) {
        root:=path_join(folder,fmt.tprintf("out%d",i))
        if !testing.expect_value(t,os.make_directory(root),nil) {return}
        overlay:=[]Overlay_File{{path="src/c",data=data}}
        testing.expect_value(t,workspace_detach(&s,revision,root,overlay,only=x.only,
            exclude=x.exclude),Error.None)
        for path,k in paths {testing.expect_value(t,os.is_file(path_join(root,path)),x.want[k])}
        testing.expect_value(t,os.is_file(path_join(root,"src/c")),x.want[4])
    }
    root:=path_join(folder,"bad")
    if !testing.expect_value(t,os.make_directory(root),nil) {return}
    for bad in ([]string{"","../x","/root","a//b",".git/config",".kai/state","a\\b","a/CON"}) {
        testing.expect_value(t,tree_export(&s,tree,root,only={bad}),Error.Invalid_Argument)
        testing.expect_value(t,tree_export(&s,tree,root,exclude={bad}),Error.Invalid_Argument)
    }
}

@(test)
parallel_exports_fetch_only_selected_misses_once_in_order :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-parallel-export")
    s,e:=store.open(path_join(folder,"store"))
    if !testing.expect_value(t,e,store.Error.None) {return}
    defer store.close(&s)
    N :: PARALLEL_MIN+7
    Source :: struct {s:^store.Store,calls:int,stop:^bool}
    source:=Source{s=&s}
    fetch:=Export_Fetch{data=&source,procedure=proc(data:rawptr,addresses:[]store.Hash) -> Error {
        x:=(^Source)(data)
        x.calls+=1
        if len(addresses)!=N {return .Corrupt}
        if x.stop!=nil {x.stop^=true;return .None}
        for a,i in addresses {
            h,e:=store.put(x.s,{u8(i)})
            if e!=.None || h!=a {return .Corrupt}
        }
        return .None
    }}
    origin,opened:=store.open(path_join(folder,"origin"))
    if !testing.expect_value(t,opened,store.Error.None) {return}
    defer store.close(&origin)
    files:=[N+1]File{}
    for &f,i in files {
        object,put:=store.put(&origin,{u8(i)})
        if !testing.expect_value(t,put,store.Error.None) {return}
        f={path=fmt.tprintf("dir/%03d",i),kind=.File,address=object,size=1}
    }
    tree,built:=tree_build(&s,files[:])
    if !testing.expect_value(t,built,Error.None) {return}
    for cancel,i in ([]bool{true,false}) {
        root:=path_join(folder,fmt.tprintf("out%d",i))
        if !testing.expect_value(t,os.make_directory(root),nil) {return}
        record:Tree_Export
        defer export_free(&record)
        stop:=false
        source.stop=cancel?&stop:nil
        result:=tree_export(&s,tree,root,stop=&stop,record=&record,fetch=fetch,
            only={"dir"},exclude={files[N].path})
        testing.expect_value(t,source.calls,i+1)
        if cancel {
            testing.expect(t,result==.Unreachable && record.root=="")
            continue
        }
        if !testing.expect_value(t,result,Error.None) {return}
        testing.expect_value(t,len(record.index.rows),N)
        testing.expect(t,!os.exists(path_join(root,files[N].path)))
        for f,j in files[:N] {
            row,ok:=stat_find(&record.index,f.path)
            bytes,read:=os.read_entire_file(path_join(root,f.path),context.temp_allocator)
            testing.expect(t,ok && row.address==f.address)
            testing.expect(t,read==nil && len(bytes)==1 && bytes[0]==u8(j))
        }
    }
}
