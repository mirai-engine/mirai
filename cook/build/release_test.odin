package build

import "core:os"
import "core:strings"
import "core:testing"
import "mirai:project"

@(test)
release_steps_run_from_the_game_loop_with_the_id_of_the_world :: proc(t:^testing.T) {
    source:=`package core
import "mirai:host"
@(storage,life="transient") World_Id :: struct {index,generation:u32}
@(storage,life="host") Pools :: struct {count:u32}
@(step="release")
pools_release :: proc(pools:^Pools,id:World_Id,app:^host.App) {}
@(step="release",loops="game editor")
later_release :: proc(pools:^Pools) {}
`
    p,ok:=contracts_project(t,"release",source)
    if !ok {return}
    output:=world_generate(&p,context.temp_allocator)
    if !testing.expect_value(t,len(output.errors),0) {return}
    for text in ([]string{output.game_world,output.editor_world}) {
        testing.expect(t,strings.contains(text,"game_release :: proc"))
        testing.expect(t,strings.contains(text,"info.loops[.Game][.Release],info.order[.Game][.Release]=game_release,order_game_release[:]"))
        testing.expect(t,strings.contains(text,"p_core.pools_release(&s.pools,w.world_id,app)"))
        testing.expect(t,strings.contains(text,"game_release :: proc(world,shared,editor:rawptr,app_data:rawptr) {\n    call_pools_release(world,shared,editor,app_data)\n    call_later_release(world,shared,editor,app_data)\n}"))
        testing.expect(t,!strings.contains(text,"&dst.world_id") && !strings.contains(text,"a.world_id,b.world_id="))
    }
    // The application runs release from the game loop alone: an editor package has none.
    editor_source:=`package editor
@(step="release")
editor_release_attempt :: proc() {}
`
    editor:=project.path(p.engine_root,"editor",allocator=context.temp_allocator)
    if !testing.expect(t,os.make_directory_all(editor)==nil) {return}
    testing.expect_value(t,os.write_entire_file(project.path(editor,"release.odin",allocator=context.temp_allocator),editor_source),nil)
    output=world_generate(&p,context.temp_allocator)
    testing.expectf(t,errors_have(output.errors,"editor_release_attempt runs in release"),"%v",output.errors)
}
