package editor

import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:host"
import gpu "mirai:render"
import "mirai:ui"

@(test)
an_embedded_player_draws_its_image_without_a_tint :: proc(t:^testing.T) {
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    renderer:=new(gpu.Renderer)
    defer free(renderer)
    append(&renderer.textures.textures,1)
    defer delete(renderer.textures.textures)
    renderer.textures.count=1
    app:=host.App{renderer=renderer}
    gui:=Editor_Ui{ctx=&ctx}
    processes:=Player_Processes{embedded=true,opened=true,first=1,count=1}
    processes.processes[0].images[0]=1
    s:=Session{app=&app,gui=&gui,processes=&processes}
    player_surface_line(&s,&processes.processes[0],"frame 0")
    ui.frame_begin(&ctx,{size={1280,800},pointer_absent=true})
    player_processes_view_build(&s)
    frame:=ui.frame_end(&ctx)
    for v in frame.vertices {
        if ui.quad_kind(v.quad)!=.Image {continue}
        testing.expect(t,v.color=={1,1,1,1})
        return
    }
    testing.expect(t,false,"the frame has a label but no player image")
}

@(test)
player_processes_run_the_game_of_the_library_of_the_editor :: proc(t:^testing.T) {
    app:host.App
    app.density=1
    gui:Editor_Ui
    processes:Player_Processes
    s:=Session{app=&app,gui=&gui,processes=&processes,project_root="/game"}
    s.store.root="/store"
    player_processes_reserve(&s,1,2)
    for embedded in ([2]bool{false,true}) {
        processes.embedded=embedded
        command:=player_process_command(&s,"mirai-player",{"--connect","code"},1,{0,0,1920,1080},true)
        // Attached to this editor, before the arguments of the plugin.
        testing.expect(t,slice.equal(command[:4],[]string{"mirai-player","--attached","--connect","code"}),strings.join(command," ",context.temp_allocator))
        testing.expect(t,slice.contains(command,embedded?"--surface":"--window"),strings.join(command," ",context.temp_allocator))
    }
    testing.expect(t,processes.processes[1].asked.x>0,"a surfaced process is told the pixels of its tile")
}
