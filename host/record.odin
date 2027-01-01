package host

import "base:runtime"
import audio "mirai:audio"
import "mirai:core"
import "mirai:platform"
import render "mirai:render"

// What a frame of the game loop gave its world besides its state: how long
// it lasted, the time its fixed ticks came from (Frame_Time.accumulator, once
// the clock and a step moved it) and how many ran, the input its first tick
// and the frame saw and the content it found loaded. Played again over the
// World it found, it runs the same.
Frame_Record :: struct {
    dt:f64,
    accumulator:f64,
    lag:f64, // Frame_Time.lag once its ticks were decided
    ticks:int,
    input:core.Input,
    frame_input:core.Input,
    content:u32, // Content.generations when it began: a first load a job made after is pending
    stepped:bool, // present the completed tick even when the accumulator is empty
}

// Compare every tick immediately. Once per block, also repeat the complete
// sequence from its first entry, including any loads adopted between ticks.
@(private)
Check_Tick :: struct {
    trace:[]u64,
    entry,exit:[]core.Copy_Mark,
    content:u32,
    tick,hash:u64,
}

Rollback_Check :: struct {
    history:core.Prediction_History,
    block:[core.CHECK_TICKS]Check_Tick,
    work:[]core.Copy_Mark,
    live:rawptr,
    difference,step:string,
    entity:core.Entity,
    checked,tick,expected,actual:u64,
    failed:bool,
}

rollback_check_init :: proc(app:^App,check:^Rollback_Check) -> (ok:bool) {
    if !core.prediction_init(&check.history,app.info,len(check.block),app.allocator) {return false}
    defer if !ok {rollback_check_destroy(app,check)}
    error:runtime.Allocator_Error
    n:=core.copy_marks_count(app.info)
    if check.work,error=make([]core.Copy_Mark,n,app.allocator);error!=nil {return false}
    for &slot in check.block {
        if slot.trace,error=make([]u64,n+1,app.allocator);error!=nil {return false}
        if slot.entry,error=make([]core.Copy_Mark,n,app.allocator);error!=nil {return false}
        if slot.exit,error=make([]core.Copy_Mark,n,app.allocator);error!=nil {return false}
    }
    check.live=world_alloc(app,.World)
    return check.live!=nil
}

rollback_check_destroy :: proc(app:^App,check:^Rollback_Check) {
    core.prediction_destroy(&check.history)
    for slot in check.block {
        delete(slot.entry,app.allocator)
        delete(slot.exit,app.allocator)
        delete(slot.trace,app.allocator)
    }
    delete(check.work,app.allocator)
    if check.live!=nil {world_free(app,check.live,.World)}
    check^={}
}

@(private)
rollback_compare :: proc(app:^App,world:rawptr,check:^Rollback_Check,tick:u64) {
    last:=int(check.checked%len(check.block))
    current:=&check.block[last]
    current.tick=tick
    current.hash,_=core.world_state_hash_trace(world,app.info,current.trace)
    check.checked+=1
    ref:=app_world_ref(app,world)
    fence:=core.prediction_fence(ref)
    core.prediction_park(app.info,world,check.live)
    defer {
        core.prediction_park(app.info,world,check.live)
        core.prediction_boundary(ref,current.exit)
    }
    first:=last
    if last==len(check.block)-1 && check.block[0].tick+u64(last)==tick {first=0}
    for first<last && (check.block[first].tick<=fence.oldest || content_reloaded_after(app,check.block[first].content)) {first+=1}
    if !app_prediction_restore(app,world,&check.history,first,parked=check.work) {check.failed=true;return}
    for i in first..=last {
        slot:=&check.block[i]
        if i!=first && !core.prediction_inputs(&check.history,i,ref,app.scratch,
            check.block[i-1].exit,slot.entry,check.work) {check.failed=true;return}
        t:=core.world_storage_of(ref,core.Time)
        t.resimulating=true
        app_tick_replay(app,world,slot.content)
        t.resimulating=false
        check.tick,check.expected=slot.tick,slot.hash
        check.actual,check.difference=core.world_state_hash_trace(world,app.info,slot.trace)
        if check.expected!=check.actual {
            check.failed=true
            rollback_attribute(app,world,check,i)
            return
        }
    }
}

// Only a failed comparison needs two copies of the tick entry. Swap each
// into the registered world so steps see the same world id, inputs and loads.
// The original game stays parked in check.live until rollback_compare returns.
@(private)
rollback_attribute :: proc(app:^App,world:rawptr,check:^Rollback_Check,index:int) {
    info:=app.info
    order:=info.order[.Game][.Fixed]
    if len(order)==0 {return}
    straight:=world_alloc(app,.World)
    if straight==nil {return}
    defer world_free(app,straight,.World)
    if !app_prediction_restore(app,world,&check.history,index,parked=check.work) {return}
    core.prediction_park(info,world,straight)
    if !app_prediction_restore(app,world,&check.history,index,parked=check.work) {return}
    slot:=&check.block[index]
    seen:Maybe(u32)
    if c:=app.content;c!=nil {seen,c.replay=c.replay,slot.content}
    defer if c:=app.content;c!=nil {c.replay=seen}
    ref:=app_world_ref(app,world)
    clock:=core.world_storage_of(ref,core.Time)
    frame:=core.world_storage_of(ref,core.Frame_Time)
    saved:core.Frame_Time
    if frame!=nil {saved=frame^;frame.phase=.Fixed}
    defer if frame!=nil {frame^=saved}
    problems:=app_world_storage(app,world,core.Problems)
    if problems!=nil {problems.resimulating=true}
    defer if problems!=nil {problems.resimulating=false}
    for i in order {
        step:=&info.steps[i]
        if step.call==nil {return}
        core.prediction_park(info,world,straight)
        if frame!=nil {frame.phase=.Fixed}
        clock.resimulating=false
        step.call(world,app.shared,nil,app)
        expected,_:=core.world_state_hash_trace(world,info,slot.trace)
        core.prediction_park(info,world,straight)
        clock.resimulating=true
        step.call(world,app.shared,nil,app)
        clock.resimulating=false
        actual,first:=core.world_state_hash_trace(world,info,slot.trace)
        if actual==expected {continue}
        check.step,check.difference=step.name,first
        check.entity=rollback_entity(info,straight,world,first)
        return
    }
}

@(private)
rollback_entity :: proc(info:^core.World_Info,straight,replay:rawptr,first:string) -> core.Entity {
    a,b:=core.world_ref(straight,info),core.world_ref(replay,info)
    if first=="Entities" {
        x,y:=core.world_entities(a),core.world_entities(b)
        for i in 0..<max(len(x.generation),len(y.generation)) {
            if i>=len(x.generation) {return core.entity_make(i,y.generation[i])}
            if i>=len(y.generation) || x.generation[i]!=y.generation[i] {return core.entity_make(i,x.generation[i])}
        }
    }
    for &t in info.tables {
        if t.place!=.World || t.name!=first {continue}
        x,y:=core.world_table_at(a,&t),core.world_table_at(b,&t)
        for i in 0..<max(len(x.entities),len(y.entities)) {
            if i>=len(x.entities) {return y.entities[i]}
            if i>=len(y.entities) || x.entities[i]!=y.entities[i] ||
               x.off[i]!=y.off[i] || x.single && x.turns[i]!=y.turns[i] ||
               x.stamps[i]&1!=y.stamps[i]&1 ||
               !core.value_equal(core.raw_value(x,t.info,i),core.raw_value(y,t.info,i),t.info) {
                return x.entities[i]
            }
        }
    }
    return core.NONE
}

// A recording of a world: frame after frame drawn alone through the camera of
// its View into an image of its own size, with the histories of the view kept
// between frames, and each image read back wide (render.View_Wide); the
// mixer, taken from the audio device, renders what the frames make heard.
World_Recording :: struct {
    texture:render.Texture_Handle,
    size:[2]i32,
    wide:render.View_Wide,
    ui:bool,         // draw the game HUD and screens over each recorded frame (Display only)
    frames:int,      // drawn
    mixed:u64,       // frames of audio rendered
    device_paused:bool, // the device was paused before the recording took the mixer
    mixing:bool,     // the recording renders the mixer
}

// Starts a recording at size pixels. With audio the mixer of the application
// is rendered only by app_recording_mix until the end: the audio device stops
// asking for it. A load transaction between frames; false without a
// renderer, for a size the renderer does not take, or without memory.
app_recording_begin :: proc(app:^App,rec:^World_Recording,size:[2]i32,wide:render.View_Wide,audio_:bool,ui_:=false) -> bool {
    rec^={size=size,wide=wide,ui=ui_ && wide==.Display}
    if app.renderer==nil || size.x<=0 || size.y<=0 || wide==.None {return false}
    texture,made:=render.view_texture_add(app.renderer,u32(size.x),u32(size.y),"recording")
    if !made {return false}
    rec.texture=texture
    if audio_ && app.mixer!=nil {
        if app.platform!=nil && platform.audio_device_is_open(app.platform) {
            rec.device_paused=platform.audio_device_paused(app.platform)
            // Paused, the device leaves the mixer alone: this thread renders it.
            if !rec.device_paused && !platform.audio_device_set_paused(app.platform,true) {
                render.view_texture_remove(app.renderer,texture)
                rec^={}
                return false
            }
        }
        rec.mixing=true
    }
    return true
}

// Draws the next frame of the recording from the render phase of the game of
// world and reads it into out (RGBA 32-bit float, size.x*size.y*4, rows from
// the top). A nil output warms the same view without readback or UI.
// Only the first draw starts the histories of the view. Between frames.
app_recording_frame :: proc(app:^App,rec:^World_Recording,world:rawptr,out:[]f32) -> bool {
    r:=app.renderer
    if r==nil || world==nil || rec.texture==0 {return false}
    context.temp_allocator=runtime.default_context().temp_allocator
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    draw_ui:=rec.ui && out!=nil
    ui_only:=app.ui_only
    app.ui_only=false
    defer app.ui_only=ui_only
    scene,shift:=app.scene,app.scene_shift
    ui_size:=app.ui_input.size
    if draw_ui {
        app.scene,app.scene_shift={},{}
        scale:=r.ui_scale if r.ui_scale>0 else max(app.density,1)
        app.ui_input.size={f32(rec.size.x),f32(rec.size.y)}/scale
        run_phase(app,.Game,.Ui,{.Ui},world,nil)
    }
    defer if draw_ui {app.scene,app.scene_shift,app.ui_input.size=scene,shift,ui_size}
    app.stats.frames+=1
    app_textures_stream(app)
    app_assets_releases_step(app)
    offscreen_origin(app,app_world_ref(app,world))
    run_phase(app,.Game,.Render,{.Render},world,nil)
    cut:=rec.frames==0
    extras:=&app.extras
    seen:=[1]render.Frame_View{{camera=app.camera,camera_cut=cut,rect={0,0,rec.size.x,rec.size.y},texture=rec.texture,inspection=app.inspection,wide=rec.ui?.None:rec.wide}}
    drawn:=render.renderer_frame(r,{
        camera=app.camera,camera_cut=cut,inspection=app.inspection,time=app.time,views=seen[:],
        ui=extras.layers[:extras.layer_count] if draw_ui else nil,
        panels=extras.panels[:extras.panel_count] if draw_ui else nil,
        ui_textures=extras.ui_textures[:extras.ui_texture_count],effect_views=extras.effect_views[:extras.effect_view_count],
        texture_writes=extras.texture_writes[:extras.texture_write_count],
        offscreen=true,streamed=true,views_only=true,settle_gi=true,
        urgent_geometry=assets_load_urgent(app.assets),
    })
    extras.layer_count,extras.panel_count,extras.debug_count=0,0,0
    clear(&extras.instances)
    extras.ui_texture_count,extras.effect_view_count,extras.probe_count,extras.texture_write_count=0,0,0,0
    app.camera_cut=false
    app.inspection={}
    app.view_count=0
    if !drawn {return false}
    render.textures_update(r)
    rec.frames+=1
    if out==nil {return true}
    if rec.ui {
        pixels,w,h,ok:=render.view_texture_capture(r,rec.texture,context.temp_allocator)
        if !ok || w*h*4!=len(out) {return false}
        for b,i in pixels {out[i]=f32(b)*(1.0/255.0)}
        return true
    }
    return render.view_texture_wide(r,rec.texture,out)
}

// Renders the next frames of audio of the recording into out, interleaved
// at the channels of the mixer, and lets the mixer free what ended. Silence
// without a mixer.
app_recording_mix :: proc(app:^App,rec:^World_Recording,out:[]f32) {
    if !rec.mixing {
        for &sample in out {sample=0}
        _,channels:=app_recording_audio(app,rec)
        rec.mixed+=u64(len(out)/channels)
        return
    }
    // Faster than real time: what plays from feeds is decoded here, not left to the decoder thread.
    audio.mixer_decode(app.mixer)
    audio.mixer_render(app.mixer,out)
    audio.mixer_update(app.mixer)
    rec.mixed+=u64(len(out)/app.mixer.channels)
}

// Ends a recording: the device plays the mixer again as before, and the next
// frame shown starts a new history.
app_recording_end :: proc(app:^App,rec:^World_Recording) {
    if rec.texture!=0 && app.renderer!=nil {
        render.view_texture_remove(app.renderer,rec.texture)
        render.renderer_camera_cut(app.renderer)
    }
    if rec.mixing && app.platform!=nil && platform.audio_device_is_open(app.platform) && !rec.device_paused {
        platform.audio_device_set_paused(app.platform,false)
    }
    rec^={}
}

// Sample rate and channels of what app_recording_mix renders.
app_recording_audio :: proc(app:^App,rec:^World_Recording) -> (rate,channels:int) {
    if !rec.mixing {return 48000,2}
    return app.mixer.sample_rate,app.mixer.channels
}
