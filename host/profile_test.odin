package host

import "core:testing"
import "mirai:rhi"
import "mirai:std/base"

// A request reserves only the rings, not the ~13 MB of buffers that only an
// editor recording reads, and lasts through the next frame.
@(test)
a_request_reserves_the_rings_and_lasts_a_frame :: proc(t:^testing.T) {
    app: App
    app.allocator = context.allocator
    defer profile_release(&app)

    testing.expect(t, !profile_active(&app))
    if !testing.expect(t, profile_request(&app)) {return}
    testing.expect(t, app.profiler.rings_ready)
    testing.expect(t, !app.profiler.reserved)
    testing.expect_value(t, len(app.profiler.zones), 0)
    testing.expect_value(t, profile_threads(&app), 1)
    for frame in 0 ..< 2 {
        testing.expectf(t, profile_active(&app), "frame %d after the request records", frame)
        profile_frame_open(&app)
        zone := profile_part(&app, "work")
        base.profile_end(zone)
        profile_frame_end(&app, false)
    }
    testing.expect(t, !profile_active(&app), "without a new request the frame after the next records nothing")
    zones: [8]base.Profile_Zone
    count, _, _ := profile_read(&app, 0, 0, zones[:])
    testing.expect_value(t, count, 4)
}

// The rings are reserved once; starting a recording adds its buffers without
// initializing or leaking the rings.
@(test)
a_recording_adds_its_buffers_to_ready_rings :: proc(t:^testing.T) {
    app: App
    app.allocator = context.allocator
    defer profile_release(&app)

    if !testing.expect(t, profile_reserve_rings(&app)) {return}
    profile := &app.profiler.profile
    if !testing.expect(t, profile_reserve(&app)) {return}
    testing.expect(t, &app.profiler.profile == profile)
    testing.expect(t, app.profiler.reserved)
    testing.expect_value(t, len(app.profiler.frames), PROFILE_FRAMES_MAX)
    testing.expect_value(t, len(app.profiler.zones), PROFILE_ZONES)
    testing.expect_value(t, len(app.profiler.passes), PROFILE_PASSES)
    testing.expect_value(t, len(app.profiler.cursors), 1)
}

@(test)
recording_from_inside_a_live_panel_keeps_the_next_frame_at_depth_zero :: proc(t:^testing.T) {
    app: App
    app.allocator = context.allocator
    defer profile_release(&app)
    if !testing.expect(t, profile_request(&app)) {return}
    profile_frame_open(&app)
    panel := profile_part(&app, "panel")
    if !testing.expect(t, profile_start(&app, 2)) {return}
    base.profile_end(panel)
    profile_frame_end(&app, false)
    testing.expect_value(t, len(profile_recording(&app).frames), 0)
    for _ in 0 ..< 2 {
        profile_frame_open(&app)
        base.profile_end(profile_part(&app, "work"))
        profile_frame_end(&app, false)
    }
    recording := profile_recording(&app)
    testing.expect(t, recording.complete)
    if !testing.expect_value(t, len(recording.zones), 4) {return}
    for frame, i in recording.frames {
        work, root := recording.zones[2*i], recording.zones[2*i+1]
        testing.expect(t, work.name == "work" && work.depth == 1)
        testing.expect(t, root.name == "frame" && root.depth == 0 && root.frame == frame.number)
    }
}

// Memory is sampled only by a recording that asks for it, inside the frame:
// its zone memory is a part of the frame, not time between frames.
@(test)
a_recording_samples_the_memory_only_when_asked_inside_the_frame :: proc(t:^testing.T) {
    app: App
    app.allocator = context.allocator
    defer profile_release(&app)
    for memory in ([]bool{true, false}) {
        if !testing.expect(t, profile_start(&app, 2, memory)) {return}
        for _ in 0 ..< 2 {
            profile_frame_open(&app)
            profile_frame_end(&app, false)
        }
        recording := profile_recording(&app)
        testing.expect_value(t, len(recording.frames), 2)
        sampled := false
        for zone in recording.zones {
            if zone.name == "memory" {
                sampled = true
                testing.expect_value(t, zone.depth, u16(1))
            }
        }
        testing.expect_value(t, sampled, memory)
        testing.expect_value(t, recording.frames[1].memory.process.private > 0, memory)
    }
}

// The passes read live are those of the submissions of one frame, summed by
// name in the order they ran; a frame none came back in keeps those before.
@(test)
the_live_passes_are_the_submissions_of_a_frame_summed_by_name :: proc(t:^testing.T) {
    live:=new(Profile_Live)
    defer free(live)
    first:=[?]rhi.Gpu_Timing{{name="cull",ms=1,commands={dispatches=2}},{name="resolve",ms=3,commands={draws=1}}}
    second:=[?]rhi.Gpu_Timing{{name="cull",ms=0.5,commands={dispatches=1}},{name="ui",ms=0.25,commands={draws=4}}}
    profile_live_keep(live,{{frame=7,timings=first[:]},{frame=8,timings=second[:],counted=true,counts={culled_instances=9}}})
    testing.expect_value(t,live.serial,u64(1))
    testing.expect_value(t,live.count,3)
    testing.expect_value(t,live.gpu_ms,f32(4.75))
    testing.expect_value(t,profile_live_pass_name(&live.passes[0]),"cull")
    testing.expect_value(t,live.passes[0].ms,f32(1.5))
    testing.expect_value(t,live.passes[0].commands.dispatches,u32(3))
    testing.expect_value(t,profile_live_pass_name(&live.passes[2]),"ui")
    testing.expect(t,live.counted && live.counts.culled_instances==9)
    profile_live_keep(live,{})
    testing.expect(t,live.serial==1 && live.count==3,"a frame without submissions leaves the passes of the one before")
    // Past the capacity the last pass takes the rest under one name.
    names:[PROFILE_LIVE_PASSES+8][8]u8
    many:[PROFILE_LIVE_PASSES+8]rhi.Gpu_Timing
    for &timing,i in many {
        names[i]={'p',u8('0'+i/100),u8('0'+i/10%10),u8('0'+i%10),0,0,0,0}
        timing={name=string(names[i][:4]),ms=1}
    }
    profile_live_keep(live,{{frame=9,timings=many[:]}})
    testing.expect_value(t,live.count,PROFILE_LIVE_PASSES)
    testing.expect_value(t,profile_live_pass_name(&live.passes[PROFILE_LIVE_PASSES-1]),"other")
    testing.expect_value(t,live.passes[PROFILE_LIVE_PASSES-1].ms,f32(9))
    testing.expect_value(t,live.gpu_ms,f32(PROFILE_LIVE_PASSES+8))
}
