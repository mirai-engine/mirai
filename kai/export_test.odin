package kai

import "core:os"
import "core:testing"
import "core:time"
import "mirai:std/base"
import "mirai:store"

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
    for path in ([]string{".MiRAi/kai/workspace",".KAi/config","game/.git/config","unresolved"}) {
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
    files:=[3]File{}
    for path,i in ([]string{"a-b","a/file","changed"}) {files[i]={path,.File,address,u64(len(data))}}
    tree,built:=tree_build(&s,files[:])
    if !testing.expect_value(t,built,Error.None) {return}
    source:Tree_Export
    defer export_free(&source)
    if !testing.expect_value(t,tree_export(&s,tree,old,record=&source),Error.None) {return}
    if FILE_CLONE_AVAILABLE {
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
        testing.expect_value(t,tree_export(&empty,one,copy_root,previous=&source),Error.None)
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
        if FILE_CLONE_AVAILABLE {
            info,e:=os.lstat(path,context.temp_allocator)
            testing.expect(t,e==nil && info.mode&os.Permissions_Execute_All=={})
        }
        bytes,read:=os.read_entire_file(path,context.temp_allocator)
        testing.expect(t,read==nil && len(bytes)==len(data) && bytes[0]==(i==2?8:7))
    }
    testing.expect_value(t,os.write_entire_file(path_join(fresh,"a-b"),data),nil)
    prior,read:=os.read_entire_file(path_join(old,"a-b"),context.temp_allocator)
    testing.expect(t,read==nil && len(prior)==len(data) && prior[0]==7)
    untouched,err:=os.read_entire_file(local,context.temp_allocator)
    testing.expect(t,err==nil && string(untouched)=="local")
}
