package editor

import "core:os"
import "core:strings"
import "core:testing"
import "mirai:cook/build"
import "mirai:cook/workspace"
import "mirai:project"
import "mirai:std/base"

@(test)
live_code_hash_names_sources_by_content_and_relative_path :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"live-hash")
    if folder=="" {return}
    host,guest:=project.path(folder,"host"),project.path(folder,"guest")
    files:=[?]string{
        project.PROJECT_FILE,"game/a.odin","editor/b.odin","plugins/p/plugin.mirai",
        "plugins/p/runtime/sub/c.odin","plugins/p/shaders/d.slang","shaders/e.slang",
    }
    write :: proc(t:^testing.T,root,name,text:string) {
        path:=project.path(root,name)
        testing.expect_value(t,base.make_directory_all(os.dir(path)),nil)
        testing.expect_value(t,os.write_entire_file(path,transmute([]u8)text),nil)
    }
    for path in files {write(t,host,path,"one\ntwo")}
    for i:=len(files)-1;i>=0;i-=1 {write(t,guest,files[i],"one\r\ntwo")}
    hash,ok:=live_code_hash(host)
    if !testing.expect(t,ok) {return}
    for path in ([]string{"assets/sky.png",".mirai/gen/world.odin","game/a_test.odin"}) {
        write(t,guest,path,"different")
    }
    same,read:=live_code_hash(guest)
    testing.expect(t,read && same==hash)
    for path in files {
        write(t,guest,path,"two\r\none")
        changed,found:=live_code_hash(guest)
        testing.expectf(t,found && changed!=hash,"%s affects the hash",path)
        write(t,guest,path,"one\ntwo")
    }
    source:=project.path(guest,"game/a.odin")
    testing.expect_value(t,os.rename(source,project.path(guest,"game/renamed.odin")),nil)
    renamed,found:=live_code_hash(guest)
    testing.expect(t,found && renamed!=hash)
    if os.symlink(project.path(host,"game/a.odin"),source)==nil {
        _,linked:=live_code_hash(guest)
        testing.expect(t,!linked)
    }
}

@(test)
live_checkout_reclaims_a_crashed_guest_and_keeps_the_one_in_use :: proc(t:^testing.T) {
    parent:=base.test_folder(t,"live-guest")
    if parent=="" {return}
    first,second:workspace.Lock
    active:=live_checkout_new(parent,&first)
    if !testing.expect(t,active!="" && first.held) {return}
    kept:=strings.clone(active,context.temp_allocator)
    defer {
        live_checkout_release(active,&first)
        testing.expect(t,!os.exists(kept))
    }
    other:=live_checkout_new(parent,&second)
    if !testing.expect(t,other!="" && other!=active && second.held) {return}
    defer delete(other)
    testing.expect(t,os.is_dir(active) && os.is_dir(other))
    outside:=project.path(parent,"keep",allocator=context.temp_allocator)
    testing.expect_value(t,os.make_directory(outside),nil)
    _=os.symlink(outside,project.path(other,"link",allocator=context.temp_allocator))
    workspace.lock_release(&second)
    live_checkout_sweep(parent)
    testing.expect(t,os.is_dir(outside) && os.is_dir(active) && !os.exists(other))
}

@(test)
live_checkout_build_refuses_missing_plugins_and_a_different_engine :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"live-build")
    if folder=="" {return}
    root:=project.path(folder,"guest",allocator=context.temp_allocator)
    if !testing.expect_value(t,os.make_directory(root),nil) {return}
    manifest:=project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator)
    for c in ([]struct{text,want:string}{
        {`{"name":"Guest","sources":[{"name":"p","url":"../outside","commit":"1234567890123456789012345678901234567890"}]}`,"Git plugins"},
        {`{"name":"Guest"}`,"Engine_Defines"},
    }) {
        testing.expect_value(t,os.write_entire_file(manifest,transmute([]u8)c.text),nil)
        why:=live_checkout_build(root,folder,root,"",nil)
        defer delete(why)
        testing.expectf(t,strings.contains(why,c.want),"%s: %s",c.want,why)
    }
}

// A checkout with a built editor can exercise the real guest build, including
// the check against the libraries that will load it, without opening a window.
@(test)
live_checkout_builds_the_guest_library_in_its_own_directory :: proc(t:^testing.T) {
    engine,_:=os.lookup_env("MIRAI_ROOT",context.temp_allocator)
    paths:=build.engine_paths(engine,build.ENGINE_MODE_HERE,context.temp_allocator)
    if !os.is_file(paths.stamp) {return}
    parent:=base.test_folder(t,"live-build-guest")
    if parent=="" {return}
    lock:workspace.Lock
    root:=live_checkout_new(parent,&lock)
    if !testing.expect(t,root!="") {return}
    defer live_checkout_release(root,&lock)
    write :: proc(root,value:string) {
        a:=context.temp_allocator
        _=os.write_entire_file(project.path(root,project.PROJECT_FILE,allocator=a),`{"name":"Guest"}`)
        _=os.make_directory(project.path(root,"game",allocator=a))
        code:=strings.concatenate({"package game\nvalue :: proc() -> int {return ",value,"}\n"},a)
        _=os.write_entire_file(project.path(root,"game/game.odin",allocator=a),code)
    }
    write(root,"1")
    why:=live_checkout_build(root,engine,paths.folder,"",nil)
    defer delete(why)
    if !testing.expect_value(t,why,"") {return}
    testing.expect(t,build.target_stamp_of(root,.Editor,context.temp_allocator)!="")
    testing.expect(t,!os.exists(project.path(root,".mirai/kai",allocator=context.temp_allocator)))
    // A change of logic relinks the same editor objects under the new root.
    next_lock:workspace.Lock
    next:=live_checkout_new(parent,&next_lock)
    if !testing.expect(t,next!="") {return}
    defer live_checkout_release(next,&next_lock)
    for name in ([]string{"chat","build/project.lock","build/project.owner"}) {
        testing.expect_value(t,os.write_entire_file(project.path(root,".mirai",name,allocator=context.temp_allocator),"private"),nil)
    }
    write(next,"2")
    previous:=Live_Open{root=root}
    result:=live_checkout_build(next,engine,paths.folder,"",nil,&previous)
    defer delete(result)
    if !testing.expect_value(t,result,"") {return}
    for name in ([]string{"chat","build/project.lock","build/project.owner"}) {
        testing.expect(t,!os.exists(project.path(next,".mirai",name,allocator=context.temp_allocator)))
    }
    objects :: proc(root:string) -> string {
        record,_:=os.read_entire_file(project.path(root,".mirai/build/editor.link",allocator=context.temp_allocator),context.temp_allocator)
        _,_,rest:=strings.partition(string(record),"\n")
        folder,_,_:=strings.partition(rest,"\n")
        return folder
    }
    first:=objects(root)
    if !testing.expect(t,strings.has_prefix(first,root)) {return}
    testing.expect(t,os.is_dir(first))
    testing.expect_value(t,objects(next),strings.concatenate({next,first[len(root):]},context.temp_allocator))
}
