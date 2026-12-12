package kai

import "core:os"
import "core:testing"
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
