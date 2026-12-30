package editor

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:cook/workspace"
import "mirai:editor/api"
import "mirai:host"
import "mirai:rhi"
import "mirai:std/base"

@(test)
headless_display_options_survive_restart_and_are_refused_for_a_window :: proc(t:^testing.T) {
    o,ok:=options_read({"--headless","--density","1.25"})
    testing.expect(t,ok && o.density==1.25)
    Scale :: struct {args:[]string,scale:int}
    for c in ([]Scale{
        {{"--headless","--native-resolution"},100},
        {{"--headless","--render-scale","67"},67},
        {{"--headless","--render-scale","100","--native-resolution"},100},
        {{"--headless"},0},
    }) {
        o,ok=options_read(c.args)
        testing.expectf(t,ok && o.render_scale==c.scale,"%v: %v, scale %d",c.args,ok,o.render_scale)
    }
    for args in ([][]string{
        {"--headless","--density","1.5","--frames","3"},
        {"--headless","--native-resolution","--frames","3"},
        {"--headless","--render-scale","67","--frames","3"},
    }) {
        kept:=options_passed(args)
        testing.expectf(t,slice.equal(kept,args[:len(args)-2]),"restart with %v kept %v",args,kept)
    }
    for args in ([][]string{
        {"--density","1.25"},{"--native-resolution"},{"--render-scale","67"},
        {"--headless","--density","9"},{"--headless","--density","high"},
        {"--headless","--render-scale","20"},{"--headless","--render-scale","67","--native-resolution"},
    }) {
        _,accepted:=options_read(args)
        testing.expectf(t,!accepted,"accepted %v",args)
    }
}

// --api-port 0 asks for a free port, never the default one, which stays the one of the user's editor.
@(test)
api_port_zero_is_a_free_one_and_never_the_default :: proc(t:^testing.T) {
    o,ok:=options_read({"--headless","--api-port","0"})
    testing.expect(t,ok && o.api_port_any && o.api_port==0)
    o,ok=options_read({"--api-port","7957"})
    testing.expect(t,ok && !o.api_port_any && o.api_port==7957)
    o,ok=options_read({})
    testing.expect(t,ok && !o.api_port_any && o.api_port==0,"without it: the default one")
    _,ok=options_read({"--api-port","-1"})
    testing.expect(t,!ok)
    _,ok=options_read({"--api-port","70000"})
    testing.expect(t,!ok)
}

// --gpu-turn names the handle of the turn of the GPU the tool gave; a restart
// passes the one the editor holds (gpu_turn_pass), never the one it was given.
@(test)
the_turn_of_the_gpu_is_a_handle_and_a_restart_passes_its_own :: proc(t:^testing.T) {
    o,ok:=options_read({"--headless","--gpu-turn","1234"})
    testing.expect(t,ok && o.gpu_turn==1234)
    _,ok=options_read({"--gpu-turn","0"})
    testing.expect(t,!ok)
    _,ok=options_read({"--gpu-turn","many"})
    testing.expect(t,!ok)
    testing.expect_value(t,len(options_passed({"--headless","--gpu-turn","1234"})),1)
}

// A scenario says how long its steps wait for the GPU work of others (play.scenario.run gpu_wait): past it the
// call that draws fails with who holds the GPU.
@(test)
a_step_of_a_scenario_waits_for_the_gpu_at_most_what_it_was_given :: proc(t:^testing.T) {
    root:=base.test_folder(t,"gpu-wait")
    if root=="" {return}
    other:=fmt.tprintf("pid %d, measurement",os.get_pid()+1)
    lock,held:=workspace.lock_acquire(workspace.lock_path(root,workspace.MEASURE_LOCK,context.temp_allocator),other)
    if !testing.expect(t,held) {return}
    defer workspace.lock_release(&lock)
    device:=new(rhi.Device);defer free(device)
    app:=host.App{device=device}
    s:=Session{app=&app,engine_root=root,headless=true}
    st:=new(Api_State);defer free(st)
    st.manual,st.gpu_wait=true,time.Millisecond
    method:=api.Method{name="play.start",flags={.Draws}}
    call:=api.Call{method=&method,allocator=context.temp_allocator}
    testing.expect(t,!api_measured_wait(&s,st,&call) && call.failed)
    testing.expect_value(t,call.error.code,api.SERVER_ERROR)
    testing.expect(t,strings.contains(call.error.message,other),call.error.message)
    app.device=nil
    testing.expect(t,api_measured_wait(&s,st,&call),"without a device it waits for nothing")
}

@(test)
a_cpu_session_runs_during_a_measurement_but_cannot_start_another :: proc(t:^testing.T) {
    root:=base.test_folder(t,"gpu-turn")
    if root=="" {return}
    other:=fmt.tprintf("pid %d, measurement",os.get_pid()+1)
    lock,held:=workspace.lock_acquire(workspace.lock_path(root,workspace.MEASURE_LOCK,context.temp_allocator),other)
    testing.expect(t,held)
    if !held {return}
    defer workspace.lock_release(&lock)
    app:host.App
    s:=Session{app=&app,engine_root=root,headless=true}
    ok,holder:=gpu_work_begin(&s,"",time.Millisecond)
    testing.expect(t,ok && holder=="",holder)
    measure,taken,by,why:=workspace.measure_try(root,"profile.capture")
    defer workspace.lock_release(&measure)
    testing.expect(t,!taken && why==.Measurement && by==other,by)
}

@(test)
play_only_launcher_implies_launcher_and_stays_within_play_views :: proc(t:^testing.T) {
    o,ok:=options_read({"--play-only","--headless","--no-gpu","--frames","2"})
    testing.expect(t,ok && o.play_only && o.launcher && o.headless && o.no_gpu && o.frames==2)
    kept:=options_passed({"--play-only","--headless","--frames","2"})
    testing.expect(t,slice.equal(kept,[]string{"--play-only","--headless"}))
    p:=new(Projects);defer free(p)
    p.launcher,p.play_only,p.view=true,true,.Explore
    s:=Session{projects=p}
    for view in ([4]Projects_View{.Recent,.All,.Team,.New_Project}) {
        projects_view_set(&s,view)
        testing.expect_value(t,p.view,Projects_View.Explore)
    }
    for view in ([4]Projects_View{.Friends,.Settings,.Account,.Explore}) {
        projects_view_set(&s,view)
        testing.expect_value(t,p.view,view)
    }
}
