package kai

import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:std/base"
import "mirai:store"

@(private="file")
hostile_store :: proc(t:^testing.T,folder,name:string) -> (s:store.Store,ok:bool) {
    e:store.Error
    s,e=store.open(strings.concatenate({folder,"/",name},context.temp_allocator))
    return s,testing.expect_value(t,e,store.Error.None)
}

// A checkout refuses to write under a folder that is a link, so nothing
// outside the root is written or removed; a link where a file goes is
// replaced, never followed; and a tree never writes what Kai keeps of the
// workspace, whatever the case of its names.
@(test)
a_checkout_writes_nothing_outside_its_root_or_into_kai :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-hostile-checkout")
    if folder=="" {return}
    s,ok:=hostile_store(t,folder,"store")
    if !ok {return}
    defer store.close(&s)
    root:=strings.concatenate({folder,"/work"},context.temp_allocator)
    outside:=strings.concatenate({folder,"/outside"},context.temp_allocator)
    os.make_directory_all(root)
    os.make_directory_all(outside)
    keep:=strings.concatenate({outside,"/keep.txt"},context.temp_allocator)
    testing.expect(t,os.write_entire_file(keep,transmute([]u8)string("mine"))==nil)
    w:Workspace
    if !testing.expect_value(t,workspace_create(&w,root,&s,identity_make()),Error.None) {return}
    defer workspace_close(&w)
    file :: proc(t:^testing.T,s:^store.Store,path,text:string) -> File {
        address,e:=store.put(s,transmute([]u8)text)
        testing.expect_value(t,e,store.Error.None)
        return {path=path,kind=.File,address=address,size=u64(len(text))}
    }
    tree :: proc(t:^testing.T,s:^store.Store,files:..File) -> store.Hash {
        slice.sort_by(files,proc(a,b:File) -> bool {return a.path<b.path})
        root,e:=tree_build(s,files)
        testing.expect_value(t,e,Error.None)
        return root
    }
    kai_before:=make([dynamic][]u8,context.temp_allocator)
    for name in ([]string{"workspace","lock"}) {
        bytes,_:=os.read_entire_file(strings.concatenate({root,"/",STATE_FOLDER,"/",name},context.temp_allocator),context.temp_allocator)
        append(&kai_before,bytes)
    }

    // What Kai keeps, by any case, is no file of the project: no tree is made
    // with one, and one somebody else made does not read.
    for prefix in ([]string{".kai/",".KAI/",".Kai/","sub/.kai/","sub/.KAI/"}) {
        _,e:=tree_build(&s,{file(t,&s,strings.concatenate({prefix,"lock"},context.temp_allocator),"forged")})
        testing.expect_value(t,e,Error.Invalid_Argument)
    }
    for name in ([]string{".kai",".KAI",".git",".GIT","git~1",".hg",".jj"}) {
        inner:=tree(t,&s,file(t,&s,"forged","forged"))
        totals,_:=tree_totals(&s,inner)
        made,e:=folder_put(&s,{{name=name,kind=.Folder,address=inner,files=totals.files,size=totals.size}})
        testing.expect(t,e==.None && checkout(&w,made.address)==.Corrupt && !os.exists(strings.concatenate({root,"/",name,"/forged"},context.temp_allocator)),name)
    }
    testing.expect_value(t,checkout(&w,tree(t,&s,file(t,&s,"a.txt","alpha"))),Error.None)
    testing.expect(t,!os.exists(strings.concatenate({root,"/sub/.kai"},context.temp_allocator)),"nor of a workspace inside")
    for name,k in ([]string{"workspace","lock"}) {
        bytes,_:=os.read_entire_file(strings.concatenate({root,"/",STATE_FOLDER,"/",name},context.temp_allocator),context.temp_allocator)
        testing.expectf(t,name=="workspace" || slice.equal(bytes,kai_before[k]),"the tree writes no %s of Kai",name)
        testing.expect(t,!strings.contains(string(bytes),"forged"))
    }
    a,_:=os.read_entire_file(strings.concatenate({root,"/a.txt"},context.temp_allocator),context.temp_allocator)
    testing.expect_value(t,string(a),"alpha")

    linked:=strings.concatenate({root,"/linked"},context.temp_allocator)
    leaf:=strings.concatenate({root,"/leaf"},context.temp_allocator)
    if os.symlink(outside,linked)!=nil || os.symlink(outside,leaf)!=nil {
        fmt.println("a_checkout_writes_nothing_outside_its_root_or_into_kai: no symbolic links here, the link cases are skipped")
        return
    }
    under:=tree(t,&s,file(t,&s,"a.txt","alpha"),file(t,&s,"linked/evil.txt","escaped"),file(t,&s,"linked/keep.txt","replaced"))
    testing.expect_value(t,checkout(&w,under),Error.Blocked)
    kept,_:=os.read_entire_file(keep,context.temp_allocator)
    testing.expect(t,string(kept)=="mine" && !os.exists(strings.concatenate({outside,"/evil.txt"},context.temp_allocator)),"nothing is written through a linked folder")
    // A file where the link is: refused, the link stays and so does what it points at.
    over:=tree(t,&s,file(t,&s,"a.txt","alpha"),file(t,&s,"leaf","a file now"))
    testing.expect_value(t,checkout(&w,over),Error.Blocked)
    info,le:=os.lstat(leaf,context.temp_allocator)
    testing.expect(t,le==nil && info.type==.Symlink,"no commit holds the link, so none removes it")
    kept,_=os.read_entire_file(keep,context.temp_allocator)
    testing.expect_value(t,string(kept),"mine")
}

// A device secret that does not read now (its file is there and this user
// may not read it) is an error, never replaced by a new one.
@(test)
an_unreadable_device_secret_is_kept :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-hostile-secret")
    if folder=="" {return}
    s,ok:=hostile_store(t,folder,"store")
    if !ok {return}
    defer store.close(&s)
    first,e:=machine_identity(&s)
    testing.expect_value(t,e,Error.None)
    path:=strings.concatenate({s.root,"/",IDENTITY_FILE},context.temp_allocator)
    before,_:=os.read_entire_file(path,context.temp_allocator)
    if os.change_mode(path,{})!=nil {return}
    defer os.change_mode(path,{.Read_User,.Write_User})
    if _,readable:=os.read_entire_file(path,context.temp_allocator);readable==nil {
        fmt.println("an_unreadable_device_secret_is_kept: this user reads a file of no rights, skipped")
        return
    }
    _,again:=machine_identity(&s)
    testing.expect_value(t,again,Error.Io)
    os.change_mode(path,{.Read_User,.Write_User})
    after,_:=os.read_entire_file(path,context.temp_allocator)
    testing.expect(t,slice.equal(before,after),"the secret is the one made first")
    second,se:=machine_identity(&s)
    testing.expect(t,se==.None && second.key==first.key)
}

// A pull never fetches the empty object, so a store that does not hold it
// still checks an empty file out.
@(test)
an_empty_file_is_written_by_a_store_without_its_object :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-empty-file")
    if folder=="" {return}
    s,ok:=hostile_store(t,folder,"store")
    if !ok {return}
    defer store.close(&s)
    root:=strings.concatenate({folder,"/work"},context.temp_allocator)
    os.make_directory_all(root)
    w:Workspace
    if !testing.expect_value(t,workspace_create(&w,root,&s,identity_make()),Error.None) {return}
    defer workspace_close(&w)
    tree,e:=tree_build(&s,[]File{{path="empty.log",kind=.File,address=empty_address(),size=0}})
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,checkout(&w,tree),Error.None)
    bytes,read:=os.read_entire_file(strings.concatenate({root,"/empty.log"},context.temp_allocator),context.temp_allocator)
    testing.expect(t,read==nil && len(bytes)==0,"the empty file is written")
}

// What another program runs from a folder is in no tree, at any depth and in
// any case, git~1 being .git by the short names of Windows.
@(test)
a_name_another_program_reads_is_in_no_tree :: proc(t:^testing.T) {
    for name in ([]string{".git",".GIT",".Git","git~1","GIT~1",".kai",".Kai",".kai-part",".hg",".svn",".SVN",".jj"}) {
        testing.expectf(t,!part_valid(name),"%s",name)
        for path in ([2]string{"%s/hooks/pre-commit","a/b/%s"}) {testing.expectf(t,!path_valid(fmt.tprintf(path,name)),path,name)}
    }
    for name in ([]string{".gitignore",".github",".gitattributes","git","git~2","git~10","a.git",".kaiignore","kai",".hgignore",".jjx"}) {
        testing.expectf(t,part_valid(name) && path_valid(fmt.tprintf("a/%s/b",name)),"%s",name)
    }
}
