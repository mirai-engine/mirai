package host

import "base:runtime"
import "core:math"
import "core:math/rand"
import "core:mem"
import "core:testing"
import "mirai:core"
import "mirai:platform"
import "mirai:std/jobs"

@(private)
@(test_world)
Ticks_Test_World :: struct {
    using world:Test_World,
    time:core.Time,
    frame_time:core.Frame_Time,
    clock:core.Clock,
    input:core.Input,
    frame:core.Frame_Input,
    ticks,presses:int,
    scores:core.Table(u32),
}

@(private="file")
ticks_test_fixed :: proc(data,shared,editor,app:rawptr) {
    w:=cast(^Ticks_Test_World)data
    w.ticks+=1
    if .Space in w.input.keys_pressed {w.presses+=1}
}

@(test)
rollback_compares_each_fixed_tick_and_keeps_the_first_divergence :: proc(t:^testing.T) {
    p,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    if !testing.expect(t,error==.None && p!=nil) {return}
    defer platform.destroy(p)
    w:Ticks_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    info:=test_world_info(&w)
    info.loops[.Game][.Fixed]=proc(data,shared,editor,app:rawptr) {
        w:=cast(^Ticks_Test_World)data
        clock:=core.world_storage_of(app_world_ref(cast(^App)app,data),core.Clock)
        clock.scale+=.Space in w.input.keys_pressed?2:1
        if w.time.resimulating && w.time.tick==2 {clock.scale+=1}
    }
    order:=[2]i32{0,1}
    steps:=[2]core.Step_Info{{name="input",call=proc(data,shared,editor,app:rawptr) {}},
        {name="adjust_clock",call=info.loops[.Game][.Fixed]}}
    info.steps,info.order[.Game][.Fixed]=steps[:],order[:]
    app:=App{info=info,allocator=context.allocator,platform=p,tick_dt=1.0/60,max_ticks=4}
    defer delete(app.worlds)
    defer app_world_scratch_free(&app)
    check:Rollback_Check
    if !testing.expect(t,rollback_check_init(&app,&check)) {return}
    defer rollback_check_destroy(&app,&check)
    platform.input_inject(p,platform.Key_Event{key=.Space,down=true})
    platform.frame_begin(p)
    app_game_frame(&app,&w,dt=4*f64(app.tick_dt),rollback=&check)
    testing.expect(t,check.failed && check.expected!=check.actual)
    testing.expect_value(t,check.difference,"Clock")
    testing.expect_value(t,check.step,"adjust_clock")
    testing.expect_value(t,check.checked,u64(3))
    testing.expect_value(t,check.tick,u64(3))
    testing.expect_value(t,w.time.tick,u64(4))
    testing.expect_value(t,w.clock.scale,f32(6)) // the replay-only error never entered the live World
    testing.expect(t,!w.time.resimulating)
}

@(private="file")
ticks_test_frame :: proc(app:^App,w:^Ticks_Test_World,dt:=f64(-1),step:=false,record:^Frame_Record=nil,replay:^Frame_Record=nil) -> int {
    before:=w.ticks
    platform.frame_begin(app.platform)
    app_game_frame(app,w,step=step,dt=dt,record=record,replay=replay)
    return w.ticks-before
}

// The fixed ticks of a frame are those its time completes, at the speed of
// the clock: what is left waits for the next frame, a slow frame runs
// max_ticks and drops the rest, a paused clock runs none and a step runs one.
// A recorded frame runs the same over the world it found, and a steady frame
// allocates nothing.
@(test)
a_frame_runs_the_ticks_its_time_completes_up_to_its_limit_and_a_record_runs_them_again :: proc(t:^testing.T) {
    p,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    testing.expect_value(t,error,platform.Error.None)
    if p==nil {return}
    defer platform.destroy(p)
    w:Ticks_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    info:=test_world_info(&w)
    info.loops[.Game][.Fixed]=ticks_test_fixed
    app:=App{info=info,platform=p,tick_dt=1.0/60,max_ticks=4}
    defer delete(app.worlds)
    tick:=f64(app.tick_dt)

    testing.expect_value(t,ticks_test_frame(&app,&w),1)
    testing.expect_value(t,ticks_test_frame(&app,&w,dt=2.5*tick),2)
    testing.expect_value(t,w.frame_time.accumulator,0.5*tick)
    testing.expect_value(t,ticks_test_frame(&app,&w,dt=0.5*tick),1)
    testing.expect_value(t,w.time.tick,u64(4))

    dropped:=app.stats.ticks_dropped
    testing.expect_value(t,ticks_test_frame(&app,&w,dt=1),4)
    testing.expect_value(t,app.stats.ticks_dropped-dropped,u64(int(1/tick)-4))
    testing.expect(t,w.frame_time.accumulator>=0 && w.frame_time.accumulator<tick)
    w.frame_time.accumulator=0

    w.clock.paused=true
    testing.expect_value(t,ticks_test_frame(&app,&w,dt=1),0)
    before_step:=w
    stepped:Frame_Record
    testing.expect_value(t,ticks_test_frame(&app,&w,dt=1,step=true,record=&stepped),1)
    testing.expect_value(t,w.frame_time.alpha,f32(1))
    app_game_frame(&app,&w,{.Ui},dt=0)
    testing.expect_value(t,w.frame_time.alpha,f32(1))
    w=before_step
    testing.expect_value(t,ticks_test_frame(&app,&w,replay=&stepped),1)
    testing.expect_value(t,w.frame_time.alpha,f32(1))
    testing.expect_value(t,w.frame_time.accumulator,f64(0))
    w.clock=core.Clock{scale=2}
    twice:=ticks_test_frame(&app,&w,dt=tick)+ticks_test_frame(&app,&w,dt=tick)
    testing.expect_value(t,f64(twice)*tick+w.frame_time.accumulator,4*tick)
    w.clock=core.CLOCK_DEFAULT
    w.frame_time.dilation=-1
    testing.expect_value(t,ticks_test_frame(&app,&w,dt=1),0)
    w.frame_time.dilation=0

    found:=w
    record:Frame_Record
    platform.input_inject(p,platform.Key_Event{key=.Space,down=true})
    ran:=ticks_test_frame(&app,&w,dt=3*tick,record=&record)
    played:=w
    testing.expect(t,ran>0 && played.presses==1)
    // The editor keeps the World of a frame, not the counts of ticks before it.
    w=found
    w.frame_time.seen,w.frame_time.ran,w.frame_time.typical=0,{},{}
    testing.expect_value(t,ticks_test_frame(&app,&w,replay=&record),ran)
    testing.expect(t,w.presses==played.presses && w.time==played.time && w.frame_time.accumulator==played.frame_time.accumulator && w.frame_time.alpha==played.frame_time.alpha)

    tracking:mem.Tracking_Allocator;mem.tracking_allocator_init(&tracking,context.allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    context.allocator=mem.tracking_allocator(&tracking)
    for _ in 0..<8 {ticks_test_frame(&app,&w,dt=tick)}
    testing.expect_value(t,tracking.total_allocation_count,i64(0))
}

// Frames paced at a steady rate, each woken up to 50 us late, run a steady count of ticks: one each
// at the tick rate, the same count in every repeat of the pattern at other rates, with the shown
// time advancing evenly and the ticks keeping up with the clock over 10 minutes. A hitch still runs
// max_ticks and drops the rest.
@(test)
frames_whose_time_jitters_run_a_steady_count_of_ticks_that_keeps_up_with_the_clock :: proc(t:^testing.T) {
    p,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    testing.expect_value(t,error,platform.Error.None)
    if p==nil {return}
    defer platform.destroy(p)
    state:=rand.create(3)
    random:=rand.default_random_generator(&state)
    // repeat: frames in which the ticks repeat; ticks: how many run in them.
    for c in ([3]struct{fps,repeat,ticks:int}{{60,1,1},{144,12,5},{30,1,2}}) {
        w:Ticks_Test_World
        if !test_world_init(t,&w) {return}
        defer test_world_destroy(&w)
        info:=test_world_info(&w)
        info.loops[.Game][.Fixed]=ticks_test_fixed
        app:=App{info=info,platform=p,tick_dt=1.0/60,max_ticks=4}
        defer delete(app.worlds)
        tick:=f64(app.tick_dt)
        budget:=f64(1_000_000_000/c.fps)*1e-9
        late,clock,shown:=rand.float64(random)*50e-6,f64(0),f64(0)
        ran:[12]int
        uneven,off:=0,0
        for frame in 0..<36_000 {
            next:=rand.float64(random)*50e-6
            dt:=budget+next-late
            late=next
            clock+=dt
            ran[frame%c.repeat]=ticks_test_frame(&app,&w,dt=dt)
            now:=f64(w.time.tick)+f64(w.frame_time.alpha)
            if frame>=120 {
                if math.sum(ran[:c.repeat])!=c.ticks {uneven+=1}
                if abs(now-shown-budget/tick)>0.005 {off+=1}
            }
            shown=now
        }
        testing.expectf(t,uneven==0,"%d fps: %d frames ran a count of ticks off the pattern",c.fps,uneven)
        testing.expectf(t,off==0,"%d fps: the shown time moved unevenly in %d frames",c.fps,off)
        drift:=f64(w.time.tick)*tick+w.frame_time.accumulator-clock
        testing.expectf(t,abs(drift)<1e-9,"%d fps: the ticks are %v s off the clock after 10 minutes",c.fps,drift)

        dropped,due:=app.stats.ticks_dropped,int((w.frame_time.accumulator+0.5)/tick)
        testing.expect_value(t,ticks_test_frame(&app,&w,dt=0.5),4)
        testing.expect_value(t,app.stats.ticks_dropped-dropped,u64(due-4))
        testing.expect_value(t,w.frame_time.alpha,f32(w.frame_time.accumulator/tick))
    }
}

@(private)
@(test_world)
Loops_Test_World :: struct {
    using world:Test_World,
    time:core.Time,
    frame_time:core.Frame_Time,
    shared,own:int,
}

// Over a World the game loop already ran in this frame, the editor loop calls only its own
// functions in the phases the game ran: one of both loops runs once. In a frame the game did not
// run (a paused game), the editor loop calls both.
@(test)
the_editor_loop_does_not_call_again_what_the_game_loop_ran_on_a_world_in_the_frame :: proc(t:^testing.T) {
    p,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    testing.expect_value(t,error,platform.Error.None)
    if p==nil {return}
    defer platform.destroy(p)
    shared_step :: proc(world,_,_,_:rawptr) {(cast(^Loops_Test_World)world).shared+=1}
    own_step :: proc(world,_,_,_:rawptr) {(cast(^Loops_Test_World)world).own+=1}
    steps:=[2]core.Step_Info{{name="both",phases={.Frame},loops={.Game,.Editor},call=shared_step},{name="own",phases={.Frame},loops={.Editor},call=own_step}}
    game_order,editor_order:=[1]i32{0},[2]i32{0,1}
    w:Loops_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    info:=test_world_info(&w)
    info.steps=steps[:]
    info.order[.Game][.Frame],info.order[.Editor][.Frame]=game_order[:],editor_order[:]
    info.loops[.Game][.Frame]=proc(world,shared,editor,app:rawptr) {shared_step(world,shared,editor,app)}
    info.loops[.Editor][.Frame]=proc(world,shared,editor,app:rawptr) {shared_step(world,shared,editor,app);own_step(world,shared,editor,app)}
    app:=App{info=info,platform=p,tick_dt=1.0/60,max_ticks=4}
    defer delete(app.worlds)
    app_frame_begin(&app)
    app_game_frame(&app,&w,ALL_PHASES-{.Render})
    app_editor_frame(&app,&w,nil,played=true)
    testing.expectf(t,w.shared==1 && w.own==1,"a frame the game ran calls each once: %d and %d",w.shared,w.own)
    app_frame_begin(&app)
    app_editor_frame(&app,&w,nil,played=true)
    testing.expectf(t,w.shared==2 && w.own==2,"a frame without the game calls both: %d and %d",w.shared,w.own)
}

@(test)
rollback_repeats_a_sequence_across_content_adoption_and_returns_to_live :: proc(t:^testing.T) {
    p,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    if !testing.expect(t,error==.None && p!=nil) {return}
    defer platform.destroy(p)
    w:Ticks_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    info:=test_world_info(&w)
    info.events_rewind=proc(world:rawptr) {((^Ticks_Test_World)(world)).frame_time.dilation=0.25}
    Seen :: struct {ticks:[8]u64,count:int,job:Content_Job,value:int}
    seen:Seen
    info.loops[.Game][.Fixed]=proc(data,shared,editor,app_ptr:rawptr) {
        app:=cast(^App)app_ptr
        s:=cast(^Seen)shared
        time:=(^Ticks_Test_World)(data).time
        state:=core.world_storage_of(app_world_ref(app,data),core.Clock)
        if time.resimulating {s.ticks[s.count]=time.tick;s.count+=1}
        state.scale+=content_available(app,&s.job)?f32(s.value):1
    }
    app:=App{info=info,shared=&seen,allocator=context.allocator,platform=p,tick_dt=1.0/60,max_ticks=4}
    content:Content
    app.content=&content
    defer delete(app.worlds)
    defer app_world_scratch_free(&app)
    check:Rollback_Check
    if !testing.expect(t,rollback_check_init(&app,&check)) {return}
    defer rollback_check_destroy(&app,&check)
    if !testing.expect(t,content_submit(&app,&seen.job,proc(p:^int,worker:int){p^=4},&seen.value)) {return}
    for i in 0..<3 {
        if i==1 {app_content_adopt(&app)}
        platform.frame_begin(p)
        // A frame of the clock: an explicit step would wait for the job. The state is the speed of the clock.
        app_game_frame(&app,&w,dt=f64(app.tick_dt)/f64(w.clock.scale),rollback=&check)
    }
    testing.expect(t,!check.failed && check.checked==3 && seen.count==5)
    testing.expect_value(t,seen.ticks,[8]u64{0,1,0,1,2,0,0,0})
    testing.expect_value(t,w.clock.scale,f32(10))
    testing.expect_value(t,w.frame_time.dilation,f32(0))
}

// Content a chain of two jobs makes, as a collision file and the tree built from it: the state of the test below.
@(private="file")
Chain :: struct {jobs:[2]Content_Job,values:[2]int,passes:int,found:[4]bool,played:[4]bool}

// Asks for what its chain still needs, and says whether it has it all.
@(private="file")
chain_ask :: proc(app:^App,c:^Chain) -> bool {
    for &job,i in c.jobs {
        if c.values[i]==0 && job.link==nil && !content_submit(app,&job,proc(value:^int,worker:int) {value^=1},&c.values[i]) {return false}
        if !content_available(app,&job) {return false}
    }
    return true
}

// The first tick of a scene that replaced the world has the content its fixed steps ask for, in a run without a
// renderer as in any other: only those that ready a World run before it, with a dt of zero. A tick of the clock
// goes on without what it asks for later; an explicit step has it in the same tick, and so when it plays again.
@(test)
the_content_of_the_simulation_is_ready_before_the_first_tick_and_in_an_explicit_step :: proc(t:^testing.T) {
    p,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    if !testing.expect(t,error==.None && p!=nil) {return}
    defer platform.destroy(p)
    from:Ticks_Test_World
    if !test_world_init(t,&from) {return}
    defer test_world_destroy(&from)
    info:=test_world_info(&from)
    fixed :: proc(data,shared,editor,app_ptr:rawptr) {
        app,w,c:=cast(^App)app_ptr,cast(^Ticks_Test_World)data,cast(^Chain)shared
        ready:=chain_ask(app,c)
        if w.time.dt==0 {c.passes+=1} else if w.time.resimulating {c.played[w.time.tick]=ready} else {c.found[w.time.tick]=ready}
    }
    other :: proc(data,shared,editor,app:rawptr) {(cast(^Ticks_Test_World)data).presses+=1}
    steps:=[2]core.Step_Info{{name="ground",library="ground",call=fixed,prepare=true},{name="rules",library="rules",call=other}}
    order:=[2]i32{0,1}
    info.steps=steps[:]
    info.order[.Game][.Fixed]=order[:]
    info.loops[.Game][.Fixed]=proc(data,shared,editor,app:rawptr) {fixed(data,shared,editor,app);other(data,shared,editor,app)}
    chain:Chain
    content:Content
    app:=App{info=info,shared=&chain,content=&content,allocator=context.allocator,platform=p,tick_dt=1.0/60,max_ticks=4}
    defer {for &job in chain.jobs {content_cancel(&job)};delete(app.worlds)}
    if !testing.expect(t,jobs.system_init(&app.jobs,{threads=2})) {return}
    defer jobs.system_destroy(&app.jobs)
    w:=cast(^Ticks_Test_World)app_world_create(&app)
    if !testing.expect(t,w!=nil) {return}
    defer app_world_free(&app,w)
    frame :: proc(app:^App,w:^Ticks_Test_World,step:=false,record:^Frame_Record=nil,replay:^Frame_Record=nil) {
        platform.frame_begin(app.platform)
        app_game_frame(app,w,ALL_PHASES-{.Ui,.Render},step=step,dt=f64(app.tick_dt),record=record,replay=replay)
    }
    // A dedicated server: its scene comes in the input of a frame that also ticks.
    info.loops[.Game][.Input]=proc(data,_,_,a:rawptr) {app_scene_replaced(cast(^App)a,app_world_ref(cast(^App)a,data))}
    frame(&app,w)
    info.loops[.Game][.Input]=nil
    testing.expectf(t,chain.found[0] && w.time.tick==1,"the first tick has the content: %v at tick %d",chain.found,w.time.tick)
    testing.expect(t,chain.passes==3 && w.presses==1,"each pass asks for the next of the chain, and no other step runs")
    frame(&app,w)
    testing.expect(t,chain.passes==3,"a world is readied once")
    for step in ([2]bool{false,true}) {
        for &job in chain.jobs {content_cancel(&job)}
        chain.jobs,chain.values={},{}
        tick:=w.time.tick
        record:Frame_Record
        frame(&app,w,step=step,record=&record)
        testing.expectf(t,chain.found[tick]==step,"step %v: found %v",step,chain.found[tick])
        testing.expect(t,app.content_policy==.Async)
        w.time.tick,w.time.resimulating=tick,true
        frame(&app,w,replay=&record)
        w.time.resimulating=false
        testing.expectf(t,chain.played[tick]==step,"step %v played again: found %v",step,chain.played[tick])
        testing.expect(t,content_barrier(&app)!=step)
        testing.expect(t,!content_barrier(&app),"nothing is left")
    }
}

// What nothing in the World names yet keeps no explicit step, neither the one that asks nor those after, until
// the World names it: that step has it.
@(test)
an_explicit_step_waits_for_what_is_asked_ahead_only_once_the_world_names_it :: proc(t:^testing.T) {
    content:Content
    app:=App{content=&content,allocator=context.allocator,content_policy=.Sync_Simulation}
    if !testing.expect(t,jobs.system_init(&app.jobs,{threads=1})) {return}
    defer jobs.system_destroy(&app.jobs)
    work :: proc(value:^int,worker:int) {value^=worker+1}
    job,named:Content_Job
    values:[2]int
    testing.expect(t,content_submit(&app,&job,work,&values[0],ahead=true))
    testing.expect(t,!content_available(&app,&job) && values[0]==0,"no step waits for it")
    testing.expect(t,content_submit(&app,&named,work,&values[1]) && content_available(&app,&named) && values[1]==1)
    testing.expect(t,!content_barrier(&app,ahead=false) && !content_available(&app,&job))
    content_due(&app,&job)
    testing.expect(t,content_available(&app,&job) && values[0]!=0 && !content_barrier(&app),"the step that names it has it")
}

@(test)
content_file_requires_an_asset_registry :: proc(t:^testing.T) {
    app:App
    files:[dynamic]^Content_File
    for owner in ([2]^App{&app,nil}) {
        testing.expect(t,content_file(owner,&files,{1,2},{},proc(data:^Content_File,worker:int){})==nil)
    }
    testing.expect_value(t,len(files),0)
}

@(test)
preparation_passes_release_scratch_and_keep_the_callers_data :: proc(t:^testing.T) {
    w:Ticks_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    info:=test_world_info(&w)
    Probe :: struct {block:^runtime.Memory_Block,used:uint,passes:int}
    steps:=[1]core.Step_Info{{prepare=true,call=proc(data,shared,editor,app:rawptr) {
        probe:=cast(^Probe)shared
        arena:=&runtime.global_default_temp_allocator_data.arena
        clean:=arena.curr_block==probe.block && probe.block.used==probe.used
        scratch:=make([]u8,128<<10,context.temp_allocator)
        if clean && len(scratch)>0 {probe.passes+=1}
        w:=cast(^Ticks_Test_World)data
        w.ticks+=1
        load_report(cast(^App)app,.Sections,w.ticks<32)
    }}}
    order:=[1]i32{0}
    info.steps=steps[:]
    info.order[.Game][.Fixed]=order[:]
    temp:=&runtime.global_default_temp_allocator_data
    context.temp_allocator=runtime.default_temp_allocator(temp)
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    kept:=make([]u8,32,context.temp_allocator)
    kept[0]=42
    probe:=Probe{block=temp.arena.curr_block,used=temp.arena.curr_block.used}
    app:=App{info=info,shared=&probe,allocator=context.allocator}
    for _ in 0..<4 {
        w.ticks=0
        if !testing.expect(t,world_prepare(&app,&w)) {return}
    }
    testing.expect_value(t,probe.passes,4*32)
    testing.expect(t,temp.arena.curr_block==probe.block && probe.block.used==probe.used)
    testing.expect_value(t,kept[0],42)
}

@(test)
rollback_names_the_first_step_and_entity_before_a_later_write :: proc(t:^testing.T) {
    w:Ticks_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    info:=test_world_info(&w)
    change :: proc(data,shared,editor,app:rawptr) {
        w:=cast(^Ticks_Test_World)data
        if w.time.resimulating {core.edit(&w.scores,w.scores.entities[1])^+=1}
    }
    order:=[3]i32{0,1,2}
    steps:=[3]core.Step_Info{{name="before",call=proc(data,shared,editor,app:rawptr) {}},
        {name="score",call=change},{name="after",call=change}}
    info.steps,info.order[.Game][.Fixed]=steps[:],order[:]
    info.loops[.Game][.Fixed]=proc(data,shared,editor,app:rawptr) {
        change(data,shared,editor,app)
        change(data,shared,editor,app)
    }
    for _ in 0..<2 {core.add(&w.scores,core.create(&w.entities),u32(0))}
    test_world_settle(&w)
    app:=App{info=info,allocator=context.allocator}
    defer delete(app.worlds)
    defer app_world_scratch_free(&app)
    check:Rollback_Check
    if !testing.expect(t,rollback_check_init(&app,&check)) {return}
    defer rollback_check_destroy(&app,&check)
    if !testing.expect(t,core.prediction_save(&check.history,0,app_world_ref(&app,&w))) {return}
    core.time_advance(&w.time)
    rollback_compare(&app,&w,&check,1)
    testing.expect_value(t,check.step,"score")
    testing.expect_value(t,check.entity,w.scores.entities[1])
    testing.expect_value(t,w.scores.values[1],u32(0))
}
