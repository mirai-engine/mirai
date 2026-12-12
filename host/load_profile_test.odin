package host

import "core:strings"
import "core:testing"
import "core:time"
import render "mirai:render"
import "mirai:rhi"

@(test)
load_samples_distinguish_readiness_ticks_explicit_reports_and_residency :: proc(t:^testing.T) {
    app:=App{allocator=context.allocator,played_count=1}
    defer load_profile_destroy(&app)
    defer profile_release(&app)
    id:=load_open(&app,.Play,"level")
    load_ready(&app,.Play,1)
    if !testing.expect(t,profile_start(&app,6)) {return}
    for i in 1..=6 {
        profile_frame_open(&app)
        if i==2 || i==4 {app.stats.ticks+=1}
        if i==2 {load_report(&app,.Physics,true)}
        if i==3 {app.load_profile.colliding=7}
        if i==4 {app.load_profile.colliding=9}
        if i==3 || i==4 {load_report(&app,.Physics,false)}
        load_report(&app,.Sections,i==1 || i==2 || i==4 || i==5)
        if i==3 {load_report(&app,.Navigation,true)}
        if i==4 {load_report(&app,.Navigation,false)}
        profile_frame_end(&app,true)
    }
    recording:=profile_recording(&app)
    if !testing.expect(t,recording.complete && len(recording.frames)==6) {return}
    for frame,i in recording.frames {
        f:=frame.load
        testing.expect(t,f.id==id && f.frame==i+1 && f.ready)
        testing.expect_value(t,f.game_tick,i==1 || i==3)
        testing.expect_value(t,.Physics in f.reported,i>=1 && i<=3)
    }
    summary,ok:=load_summary(&app,.Play,0,context.temp_allocator)
    testing.expect(t,ok && summary.state==.Done)
    testing.expect_value(t,summary.first_tick_frame,2)
    testing.expect_value(t,summary.physics_clear_frame,4)
    testing.expect(t,summary.control_frame==4 && summary.controlled_body==9)
    testing.expect(t,summary.control_ms==summary.physics_clear_ms && recording.frames[3].load.controlled_body==9)
    testing.expect(t,summary.ready_ms<=summary.first_tick_ms)
    testing.expect(t,summary.first_tick_ms<=summary.physics_clear_ms)
    testing.expect(t,summary.physics_clear_ms<=summary.resident_ms)
    if !testing.expect_value(t,len(summary.waits),3) {return}
    sections:=summary.waits[0]
    testing.expect(t,sections.busy==.Sections && sections.frames==4)
    testing.expect(t,sections.first_frame==1 && sections.last_frame==5)
    frames:=recording.frames
    longest:=max(frames[1].load.elapsed_ns-frames[0].load.elapsed_ns,
                 frames[4].load.elapsed_ns-frames[3].load.elapsed_ns)
    testing.expect_value(t,sections.longest_ms,load_ms(longest))
    testing.expect_value(t,sections.first_ms,load_ms(frames[0].load.elapsed_ns))
    testing.expect_value(t,sections.until_ms,load_ms(frames[4].load.elapsed_ns))
}

@(test)
section_pipeline_interval_starts_where_its_own_job_started :: proc(t:^testing.T) {
    app:=App{allocator=context.allocator}
    tally:Load_Tally
    for first in ([]u64{19,7}) {
        load_section(&app,"room",time.tick_now(),first,&tally,2)
        testing.expect_value(t,app.load_profile.records[.Section].pipeline_span.from,first)
    }
}

// A load says nothing of pipelines it did not compile, and of those it did,
// why: a first start, an update of the driver, or a start that read the kept
// pipelines and still compiled (keys that changed).
@(test)
load_pipelines_note_says_why_pipelines_compiled :: proc(t:^testing.T) {
    Case :: struct {name:string,pipelines:Load_Pipelines,store:rhi.Pipeline_Store_State,words:[]string}
    cases:=[]Case{
        {"all kept",{made=100,kept=100},.Read,nil},
        {"nothing made",{},.Missing,nil},
        {"keys changed",{made=100,kept=97,ns=4_000_000},.Read,{"3 pipelines without a confirmed cache hit","although the kept pipelines were read"}},
        {"first start",{made=100},.Missing,{"100 pipelines","first start"}},
        {"driver updated",{made=100},.Other_Device,{"driver was updated"}},
        {"frames late only",{made=5,kept=5,late=12},.Read,{"12 frames drew materials without their pipelines"}},
        {"both",{made=10,kept=4,late=3},.Read,{"6 pipelines without a confirmed cache hit","3 frames"}},
    }
    for c in cases {
        note:=load_pipelines_note(Load_Summary{pipelines=c.pipelines,store=c.store})
        if len(c.words)==0 {testing.expectf(t,note=="","%s: says nothing, not %q",c.name,note)}
        for word in c.words {testing.expectf(t,strings.contains(note,word),"%s: %q says %q",c.name,note,word)}
    }
}

// A load says what its frames lost to its pipelines one by one: what the
// thread of the frames waited for the driver, those that went in place after
// a frame needed them, those asked ahead and those not in place at the first
// frame with control; nothing when its frames lost nothing.
@(test)
load_pipeline_waits_note_says_what_the_frames_lost :: proc(t:^testing.T) {
    Case :: struct {name:string,records:render.Pipeline_Records_Summary,control_frame,missing:int,lost:u64,words:[]string}
    cases:=[]Case{
        {"nothing asked",{},0,0,0,nil},
        {"made without a wait",{asked=4,compiled=2},0,0,0,nil},
        {"only part of the driver work blocked the main thread",{asked=5,waited=3,blocked=250*time.Millisecond,driver=900*time.Millisecond},0,0,0,{"waited 250 ms","for 3 pipelines","900 ms across all 5 pipelines"}},
        {"in place late",{asked=2,late=2,without=1500*time.Millisecond},0,0,0,{"2 pipelines went in place after a frame needed them","up to 1500 ms"}},
        {"asked ahead",{asked=5,ahead=5,ahead_idle=2},0,0,0,{"5 were asked ahead of the frames","2 of them taken by no pass yet"}},
        {"still being made",{asked=2,pending=2},0,0,0,{"2 are still being made"}},
        {"missing at control",{asked=1,late=1},102,3,0,{"At the first frame with control 3 pipelines or programs were not in place"}},
        {"none missing at control",{asked=1,compiled=1},102,0,0,nil},
        {"no control frame says nothing of it",{asked=1},0,3,0,nil},
        {"records gone",{asked=1,waited=1,blocked=time.Millisecond},0,0,40,{"40 older records of its pipelines are gone"}},
    }
    for c in cases {
        note:=load_pipeline_waits_note(Load_Summary{pipeline_records=c.records,control_frame=c.control_frame,pipelines_missing_at_control=c.missing,pipeline_records_lost=c.lost})
        if len(c.words)==0 {testing.expectf(t,note=="","%s: says nothing, not %q",c.name,note)}
        for word in c.words {testing.expectf(t,strings.contains(note,word),"%s: %q says %q",c.name,note,word)}
    }
}

@(test)
control_after_an_intro_keeps_the_original_residency :: proc(t:^testing.T) {
    app:=App{allocator=context.allocator,played_count=1}
    defer load_profile_destroy(&app)
    id:=load_open(&app,.Play,"intro")
    load_ready(&app,.Play,1)
    app.stats.ticks+=1
    load_profile_frame(&app,true)
    first,ok:=load_summary(&app,.Play,0,context.temp_allocator)
    testing.expect(t,ok && first.state==.Done && first.control_frame==0)
    report:=load_profile_text(&app,1,context.temp_allocator)
    testing.expect(t,strings.contains(report,"resident") && !strings.contains(report,"local control"))
    app.played_count=0
    load_profile_frame(&app,true)
    testing.expect(t,app.load_profile.control_pending && app.load_profile.control_frames==1)
    app.played_count=1
    app.stats.ticks+=1
    app.load_profile.colliding=7
    load_profile_frame(&app,false)
    app.stats.ticks+=1
    app.load_profile.colliding=9
    seen:=load_profile_frame(&app,true)
    testing.expect(t,seen.id==id && seen.frame==3 && seen.controlled_body==9)
    last,_:=load_summary(&app,.Play,0,context.temp_allocator)
    testing.expect(t,last.control_frame==3 && last.controlled_body==9 && last.frames==1)
    testing.expect(t,last.resident_ms==first.resident_ms && last.control_ms>=last.resident_ms)
    testing.expect(t,!app.load_profile.control_pending)
    app.load_profile.records[.Play].pipeline_span.missing_at_control=2
    late:=load_profile_text(&app,1,context.temp_allocator)
    testing.expect(t,strings.contains(late,"load frame 3") && !strings.contains(late,"resident"))
    testing.expect(t,strings.contains(late,"2 missing pipelines or programs"))
    testing.expect_value(t,load_profile_text(&app,1,context.temp_allocator),"")
}

@(test)
only_the_run_that_started_a_play_load_can_end_it :: proc(t:^testing.T) {
    app:=App{allocator=context.allocator}
    defer load_profile_destroy(&app)
    old:=load_open(&app,.Play,"first")
    id:=load_open(&app,.Play,"next")
    load_ready(&app,.Play,1)
    load_play_end(&app,old)
    testing.expect(t,app.load_profile.control_pending && app.load_profile.loading)
    load_profile_frame(&app,true)
    testing.expect(t,app.load_profile.control_pending && !app.load_profile.loading)
    load_play_end(&app,id)
    testing.expect(t,!app.load_profile.control_pending && app.load_profile.records[.Play].state==.Done)
    loading:=load_open(&app,.Play,"loading")
    load_play_end(&app,loading)
    testing.expect(t,!app.load_profile.loading && app.load_profile.records[.Play].state==.Interrupted)
}
