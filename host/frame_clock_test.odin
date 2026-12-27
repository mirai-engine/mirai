package host

import "core:slice"
import "core:testing"
import "core:time"
import "mirai:core"
import "mirai:platform"
import "mirai:std/base"

@(private)
@(test_world)
Clock_Test_World :: struct {
    using world:Test_World,
    time:core.Time,
    frame_time:core.Frame_Time,
}

@(private="file")
clock_test_render :: proc(data,shared,editor,app:rawptr) {}

@(private="file")
clock_test_frame :: proc(app:^App,w:^Clock_Test_World,wait:time.Duration) -> f32 {
    time.sleep(wait)
    before:=app.time
    app_frame_begin(app)
    app_editor_frame(app,w,nil)
    return app.time-before
}

// What a world gives the renderer is a part of the frame beside that of the loop that runs it, in a game, in the
// editor and in a world both run; a loop without its Render has none.
@(test)
the_extraction_of_a_world_is_not_time_of_its_loop :: proc(t:^testing.T) {
    when !base.PROFILE_COMPILED {return}
    w:Clock_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    info:=test_world_info(&w)
    zone :: proc(app:rawptr,name:string) {base.profile_end(profile_part(cast(^App)app,name))}
    for loop in core.Loop {
        info.loops[loop][.Ui]=proc(_,_,_,app:rawptr) {zone(app,"tools")}
        info.loops[loop][.Render]=proc(_,_,_,app:rawptr) {zone(app,"sync")}
    }
    p,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    if !testing.expect_value(t,error,platform.Error.None) {return}
    defer platform.destroy(p)
    app:=App{info=info,platform=p,tick_dt=1.0/60,max_ticks=8,allocator=context.allocator}
    defer delete(app.worlds)
    defer profile_release(&app)
    Case :: struct {name:string,run:proc(app:^App,w:rawptr),loops:[]string,extracted:int}
    for c in ([]Case{
        {"game",proc(app:^App,w:rawptr) {app_game_frame(app,w)},{"game"},1},
        {"editor",proc(app:^App,w:rawptr) {app_editor_frame(app,w,nil)},{"editor"},1},
        {"played in the editor",proc(app:^App,w:rawptr) {app_game_frame(app,w,ALL_PHASES-{.Render});app_editor_frame(app,w,nil,played=true)},{"game","editor"},1},
        {"a simulation alone",proc(app:^App,w:rawptr) {app_game_frame(app,w,{.Input,.Fixed})},{"game"},0},
    }) {
        app.played_count=0
        if !testing.expect(t,profile_start(&app,1)) {return}
        profile_frame_open(&app)
        c.run(&app,&w)
        profile_frame_end(&app,false)
        recording:=profile_recording(&app)
        parts:[dynamic]string
        defer delete(parts)
        // A zone ends after those in it: the part of one is the next at depth 1.
        inside:=""
        for zone in recording.zones {
            switch {
            case zone.name=="tools" || zone.name=="sync": inside=zone.name
            case zone.depth==1:
                append(&parts,zone.name)
                testing.expectf(t,(inside=="sync")==(zone.name=="extract"),"%s: %q ran in %q",c.name,inside,zone.name)
                inside=""
            }
        }
        extracted:=0
        for part in parts {if part=="extract" {extracted+=1}}
        testing.expectf(t,extracted==c.extracted && len(parts)==len(c.loops)+extracted,"%s: %v",c.name,parts)
        for loop in c.loops {testing.expectf(t,slice.contains(parts[:],loop),"%s: %q is no part of %v",c.name,loop,parts)}
    }
}

@(test)
outside_play_the_render_clock_advances_the_dt_of_each_frame_and_not_the_time_between_them :: proc(t:^testing.T) {
    w:Clock_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    info:=test_world_info(&w)
    info.loops[.Editor][.Render]=clock_test_render

    manual,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    testing.expect_value(t,error,platform.Error.None)
    if manual==nil {return}
    defer platform.destroy(manual)
    app:=App{info=info,platform=manual,tick_dt=1.0/60,max_ticks=8}
    defer delete(app.worlds)
    for _ in 0..<3 {
        dt:=clock_test_frame(&app,&w,40*time.Millisecond)
        testing.expectf(t,abs(dt-1.0/60)<1e-5,"a frame of a manual run lasts its fixed dt: %v s",dt)
    }
    manual.fixed_dt=0.25
    stepped:=clock_test_frame(&app,&w,0)
    testing.expectf(t,abs(stepped-0.25)<1e-5,"engine.step gives its dt to the frame: %v s",stepped)
    testing.expect(t,!w.time.playing)

    live,live_error:=platform.create({headless=true,pacing=platform.Frame_Pacing{}})
    testing.expect_value(t,live_error,platform.Error.None)
    if live==nil {return}
    defer platform.destroy(live)
    app.platform=live
    clock_test_frame(&app,&w,0)
    waited:=clock_test_frame(&app,&w,40*time.Millisecond)
    testing.expectf(t,waited>=0.035,"without a fixed dt the clock is the real one: %v s",waited)
}

// A capture of a world out of Play runs its fixed phase as the loop of the
// editor does, so its terrain goes on being built, and leaves its clocks. One
// that plays does not step.
@(test)
a_world_drawn_off_the_window_steps_only_out_of_play_and_keeps_its_clocks :: proc(t:^testing.T) {
    for playing in ([2]bool{false,true}) {
        w:Clock_Test_World
        if !test_world_init(t,&w) {return}
        defer test_world_destroy(&w)
        info:=test_world_info(&w)
        info.loops[.Editor][.Fixed]=proc(data,_,_,app:rawptr) {
            w:=cast(^Clock_Test_World)data
            if w.time.dt==0 && w.frame_time.dt==0 && w.frame_time.phase==.Fixed {(cast(^App)app).building+=1}
        }
        app:=App{info=info}
        defer delete(app.worlds)
        w.time.playing,w.time.tick,w.frame_time.dt=playing,7,0.25
        world_edit_step(&app,test_world_ref(&w),&w)
        testing.expect_value(t,app.building,playing?0:1)
        testing.expect_value(t,w.time.tick,u64(7))
        testing.expect_value(t,w.frame_time.dt,f32(0.25))
    }
}
