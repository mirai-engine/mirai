package editor

import vmem "core:mem/virtual"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:editor/history"
import "mirai:host"
import "mirai:platform"
import "mirai:rhi"
import gpu "mirai:render"
import "mirai:std/base"
import "mirai:ui"
import "core:strings"

@(private="file")
MS :: i64(1_000_000)

// A frame of frame_ms that a pass and a zone took their part of.
@(private="file")
sample_of :: proc(p:^Live_Profiler,number:int,frame_ms,pass_ms,zone_ms:f32) -> (sample:Profiler_Sample) {
    sample.number=u32(number)
    sample.frame_ms,sample.cpu_ms,sample.gpu_ms=frame_ms,frame_ms,pass_ms
    sample.part_ms[PROFILER_PART_EDITOR]=zone_ms
    sample.pass_ms[profiler_pass_index(p,"shadows")]=pass_ms
    sample.zone_self[profiler_zone_index(p,"a",2,{})]=zone_ms
    return
}

@(test)
the_edge_of_the_left_panel_takes_its_default_near_it :: proc(t:^testing.T) {
    Case :: struct {asked,taken:f32}
    cases:=[]Case{
        {LEFT_DEFAULT,LEFT_DEFAULT},
        // A drag that starts on the default leaves it only past the pull, and one that ends near it lands on it.
        {LEFT_DEFAULT+8,LEFT_DEFAULT},{LEFT_DEFAULT+LEFT_SNAP,LEFT_DEFAULT},{LEFT_DEFAULT+LEFT_SNAP+1,LEFT_DEFAULT+LEFT_SNAP+1},
        {400,400},{LEFT_WIDTH.max+80,LEFT_WIDTH.max},
        // The default is the narrowest too.
        {LEFT_DEFAULT-8,LEFT_DEFAULT},{LEFT_DEFAULT-120,LEFT_WIDTH.min},
    }
    for c in cases {testing.expect_value(t,left_width_snap(c.asked),c.taken)}
    testing.expect(t,LEFT_WIDTH.min==LEFT_DEFAULT && LEFT_SNAP>=12 && LEFT_SNAP<=16)

    ctx:ui.Context
    testing.expect(t,test_ui_init(&ctx,{}));defer ui.context_destroy(&ctx)
    ui.frame_begin(&ctx,{size={1600,900},pointer_absent=true})
    _=ui.frame_end(&ctx)
    g:=Editor_Ui{ctx=&ctx,layout=LAYOUT_DEFAULT}
    m:=new(Ai);defer free(m);ai_connections_reset(m)
    s:=Session{gui=&g,ai=m,has_project=true}
    // The scene starts where the panel ends, whatever its width.
    testing.expect_value(t,left_panel_width(&s),LEFT_DEFAULT)
    g.layout.left_width=400
    testing.expect_value(t,left_panel_width(&s),f32(400))
    testing.expect_value(t,dock_scene_left(&s),RAIL_WIDTH+400-LEFT_UNDER)
    g.layout.left_width=900
    testing.expect_value(t,left_panel_width(&s),LEFT_WIDTH.max)
    // In a Play the panel is over the game, which keeps its place.
    s.mode=.Play
    testing.expect_value(t,dock_scene_left(&s),RAIL_WIDTH)
    left,_:=dock_widths(&s)
    testing.expect_value(t,left,RAIL_WIDTH)
}

@(test)
the_profiler_is_a_tab_of_scenes_and_prefabs_and_stays_open_through_a_play :: proc(t:^testing.T) {
    p,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    testing.expect_value(t,error,platform.Error.None)
    if p==nil {return}
    defer platform.destroy(p)
    ctx:ui.Context
    testing.expect(t,test_ui_init(&ctx,{}));defer ui.context_destroy(&ctx)
    g:=Editor_Ui{ctx=&ctx,layout=LAYOUT_DEFAULT}
    world:Shell_Test_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    test_world_settle(&world)
    app:=host.App{platform=p}
    viewport:Viewport
    viewport_init(&viewport);defer viewport_free(&viewport)
    selection:history.Selection
    defer delete(selection.entities)
    m:=new(Ai);defer free(m);ai_connections_reset(m)
    s:=Session{info=test_world_info(&world),edit_world=&world,gui=&g,ai=m,app=&app,viewport=&viewport,selection=&selection,has_project=true}
    defer delete(s.edit_selection.entities)
    tabs:=DOCUMENT_LIBRARY_TABS
    testing.expect(t,.Profiler in library_tabs(&s) && .Profiler in tabs[.Prefab])
    names:=LIBRARY_TAB_NAMES
    testing.expect_value(t,names[.Profiler],"Profiler")

    // Open when the Play starts, it stays: the game is what it measures.
    library_select(&s,.Profiler)
    testing.expect(t,profiler_shown(&s))
    play_view_enter(&s,false)
    s.mode=.Play
    testing.expect(t,g.layout.left_open && play_panel_shown(&s) && profiler_shown(&s))
    profiler_toggle(&s)
    testing.expect(t,!g.layout.left_open && !play_panel_shown(&s))
    profiler_toggle(&s)
    testing.expect(t,play_panel_shown(&s) && g.layout.library_tab==.Profiler)
    // The chat of the pause opens over it, and gives it back.
    s.mode=.Paused
    play_chat_set(&s,true)
    testing.expect(t,s.play_chat_open && library_tab_shown(&s)==.Ai)
    play_chat_set(&s,false)
    testing.expect(t,play_panel_shown(&s) && library_tab_shown(&s)==.Profiler)
    // Without it the chat folds the panel as it closes.
    play_profiler_set(&s,false)
    play_chat_set(&s,true)
    play_chat_set(&s,false)
    testing.expect(t,!g.layout.left_open)
    // Stop puts the panels back as editing left them, at the width dragged meanwhile.
    g.layout.left_width=400
    play_view_restore(&s)
    testing.expect(t,g.layout.left_open && g.layout.library_tab==.Profiler)
    testing.expect_value(t,g.layout.left_width,f32(400))

    // Any other tab folds for the game, and the rail opens the Profiler over it.
    s.mode=.Edit
    library_select(&s,.Hierarchy)
    play_view_enter(&s,false)
    s.mode=.Play
    testing.expect(t,!g.layout.left_open && !play_panel_shown(&s))
    play_profiler_set(&s,true)
    testing.expect(t,play_panel_shown(&s) && profiler_shown(&s))
    play_view_restore(&s)
    testing.expect(t,g.layout.left_open && g.layout.library_tab==.Hierarchy)

    // An asset document has no frame of a scene to measure.
    s.mode=.Edit
    append(&s.asset_documents,Asset_Document{kind=asset.KIND_MATERIAL});defer delete(s.asset_documents)
    s.asset_shown=1
    testing.expect(t,.Profiler not_in library_tabs(&s))
}

@(test)
a_press_on_the_history_freezes_the_panel_on_the_frame_under_it :: proc(t:^testing.T) {
    p:=new(Live_Profiler);defer free(p)
    budgets:=PROFILER_BUDGET_MS
    p.budget_ms=budgets[.Fps_60]
    // Ten frames of 10 ms, and one that a pass took 12 ms more in.
    for i in 0..<10 {
        sample:=sample_of(p,i,10,2,1)
        profiler_push(p,&sample)
    }
    slow:=sample_of(p,10,22,14,1)
    profiler_push(p,&slow)
    testing.expect(t,!p.paused && profiler_kept(p)==11)
    // The newest frame is at the right edge of the strip, whatever it holds.
    rect:=ui.Rect{100,0,246,58}
    testing.expect_value(t,profiler_history_index(p,rect,rect.x+rect.w-4),10)
    testing.expect_value(t,profiler_history_index(p,rect,rect.x+4),0)
    slot:=(rect.w-6)/PROFILER_HISTORY
    testing.expect_value(t,profiler_history_index(p,rect,rect.x+3+slot*(PROFILER_HISTORY-11+4.5)),4)

    profiler_select(p,4)
    testing.expect(t,p.paused && p.selected==4 && p.shown.number==4)
    testing.expect_value(t,p.usual.frame_ms,f32(10))
    testing.expect_value(t,p.peak_ms,f32(22))
    testing.expect(t,!p.notice.shown,"a frame within the budget has nothing to explain")
    profiler_select(p,10)
    testing.expect(t,p.notice.shown && p.notice.pass)
    testing.expect_value(t,profiler_pass_name(&p.passes[p.notice.index]),"shadows")
    testing.expect_value(t,p.notice.over_ms,f32(12))
    testing.expect_value(t,p.notice.usual_ms,f32(2))
    testing.expect_value(t,profiler_frame_color_kind(p,&p.shown),"over")
    // Live again the history goes on from where it was.
    profiler_live_set(p,true)
    testing.expect(t,!p.paused && !p.notice.shown && profiler_kept(p)==11)
    // Past its length the history keeps the newest.
    for i in 0..<PROFILER_HISTORY+5 {
        sample:=sample_of(p,100+i,8,2,1)
        profiler_push(p,&sample)
    }
    testing.expect_value(t,profiler_kept(p),PROFILER_HISTORY)
    testing.expect_value(t,profiler_sample_at(p,PROFILER_HISTORY-1).number,u32(100+PROFILER_HISTORY+4))
    testing.expect_value(t,profiler_sample_at(p,0).number,u32(105))
}

// What a frame of the history is drawn as, by name.
@(private="file")
profiler_frame_color_kind :: proc(p:^Live_Profiler,sample:^Profiler_Sample) -> string {
    switch {
    case sample.frame_ms>2*p.budget_ms: return "over twice"
    case sample.frame_ms>p.budget_ms:   return "over"
    }
    return "within"
}

@(test)
a_card_focuses_the_breakdown_on_what_it_measures :: proc(t:^testing.T) {
    p:=new(Live_Profiler);defer free(p)
    g:=Editor_Ui{layout=LAYOUT_DEFAULT}
    s:=Session{gui=&g,profiler=p}
    // capture: the panel shows one, which has a timeline and the memory of all its frames.
    Case :: struct {card:Profiler_Card,capture:int,tab:Profiler_Tab,shown:Profiler_Sections,hidden:int}
    cases:=[]Case{
        {.Frame,0,.Cpu,{.Frame_Bar,.Main,.Workers,.Loads},1},
        {.Cpu,0,.Cpu,{.Frame_Bar,.Main},3},
        {.Gpu,0,.Gpu,{.Passes},0},
        {.Memory,0,.Counters,{.Gpu_Memory,.Process,.Allocations},2},
        {.Scene,0,.Counters,{.Scene,.Draw},3},
        {.Workers,0,.Cpu,{.Workers,.Allocations},3},
        {.Frame,7,.Cpu,{.Frame_Bar,.Timeline,.Main,.Workers,.Loads},2},
        {.Cpu,7,.Cpu,{.Frame_Bar,.Timeline,.Main,.Graph},3},
        {.Gpu,7,.Gpu,{.Timeline,.Passes},0},
        {.Memory,7,.Counters,{.Gpu_Memory,.Process,.Capture_Memory,.Allocations},2},
        {.Scene,7,.Counters,{.Scene,.Draw},4},
        {.Workers,7,.Cpu,{.Timeline,.Workers,.Allocations},4},
    }
    for c in cases {
        p.capture=c.capture
        p.shown.counted,p.shown.gpu_measured=true,true
        profiler_focus_set(&s,c.card)
        testing.expect_value(t,g.layout.profiler_tab,c.tab)
        shown,hidden:=profiler_sections(p,c.tab)
        testing.expect_value(t,shown,c.shown)
        testing.expect_value(t,hidden,c.hidden)
    }
    // The sections the focus hides come back on demand, and another tab frees the breakdown of it.
    tabs:=PROFILER_TAB_SECTIONS
    p.focus_all=true
    shown,_:=profiler_sections(p,.Cpu)
    testing.expect_value(t,shown,tabs[.Cpu])
    profiler_tab_set(&s,.Gpu)
    testing.expect(t,p.focus==.None && !p.focus_all && g.layout.profiler_tab==.Gpu)
    shown,_=profiler_sections(p,.Gpu)
    testing.expect_value(t,shown,tabs[.Gpu])
    // Missing readbacks neither present zeroes nor count as hidden sections.
    p.shown.counted,p.shown.gpu_measured=false,false
    profiler_focus_set(&s,.Memory)
    available,hidden:=profiler_sections(p,.Counters,false)
    testing.expect(t,available=={.Capture_Memory,.Allocations} && hidden==0)
    profiler_focus_set(&s,.None)
    // Live there is no frame of a capture to draw the timeline of, nor zones to draw the call graph of.
    p.capture=0
    shown,_=profiler_sections(p,.Gpu)
    testing.expect_value(t,shown,Profiler_Sections{.Passes})
    shown,_=profiler_sections(p,.Cpu)
    testing.expect(t,.Graph not_in shown && .Timeline not_in shown)
}

@(test)
a_row_says_its_share_of_the_frame_in_its_tip :: proc(t:^testing.T) {
    p:=new(Live_Profiler);defer free(p)
    p.shown=sample_of(p,1,16,4,2)
    a:=profiler_zone_index(p,"a",2,{})
    p.shown.zone_total[a]=4
    p.whole_ms=p.shown.frame_ms // nothing ignored (profiler_ignored_read)
    testing.expect_value(t,profiler_zone_text(p,a),"a: self 2.00 ms, 12.5%; total 4.00 ms, 25.0% of the frame")
    testing.expect_value(t,profiler_pass_text(p,profiler_pass_index(p,"shadows")),"shadows: 4.00 ms, 100.0% of the GPU; draws 0, indirect draws 0 with 0 records, dispatches 0, indirect dispatches 0, pipeline binds 0, barriers 0")
    // No frame to share: the times alone.
    p.shown.frame_ms,p.whole_ms=0,0
    testing.expect_value(t,profiler_zone_text(p,a),"a: self 2.00 ms; total 4.00 ms of the frame")
}

// What is ignored shows apart in the panel and leaves its own time out of
// the frame the shares divide, as profile.summary does.
@(test)
what_is_ignored_leaves_the_shares_of_the_panel_too :: proc(t:^testing.T) {
    p:=new(Live_Profiler);defer free(p)
    g:=Editor_Ui{layout=LAYOUT_DEFAULT}
    s:=Session{gui=&g,profiler=p}
    p.shown=sample_of(p,1,16,4,2)
    a:=profiler_zone_index(p,"a",2,{})
    p.zones[a].part=PROFILER_PART_EDITOR
    p.shown.zone_total[a]=4
    p.shown.part_ms[PROFILER_PART_EDITOR]=5
    profiler_ignored_read(&s)
    testing.expect(t,p.whole_ms==16 && !p.zone_ignored[a])
    testing.expect_value(t,profiler_time_text(p,true,2),"12.5%")
    testing.expect_value(t,profiler_time_text(p,false,2),"2.00")

    // a leaves its own 2 ms, editor the 1 ms a does not take of it.
    testing.expect(t,profile_ignore(&s.profiles,"a",true) && profile_ignore(&s.profiles,"editor",true))
    profiler_ignored_read(&s)
    testing.expect(t,p.whole_ms==13 && p.zone_ignored[a] && p.part_ignored[PROFILER_PART_EDITOR])
    testing.expect_value(t,profiler_zone_text(p,a),"a (ignored in totals): self 2.00 ms, 15.4%; total 4.00 ms, 30.8% of the frame less what is ignored")
    testing.expect_value(t,profiler_part_text(p,PROFILER_PART_EDITOR),"editor: 5.00 ms, 38.5% of the frame less what is ignored")
    profile_include_all(&s.profiles)
    profiler_ignored_read(&s)
    testing.expect(t,p.whole_ms==16 && !p.zone_ignored[a])
}

@(test)
the_gpu_passes_group_by_what_their_names_start_with :: proc(t:^testing.T) {
    Case :: struct {name:string,category:Profiler_Category}
    cases:=[]Case{
        {"shadows",.Shadow},{"shadow atlas",.Shadow},{"cull",.Visibility},{"visibility",.Visibility},{"depth pyramid",.Visibility},
        {"light tiles",.Direct},{"direct filter",.Direct},{"contact",.Contact},{"ddgi trace",.Probes},{"subsurface",.Subsurface},
        {"foliage micro",.Foliage},{"fog",.Volumes},{"water",.Volumes},{"taa",.Antialias},{"fsr",.Antialias},
        {"tonemap",.Post},{"ui",.Post},{"exposure",.Post},
        // A pass no rule names shows under Other, not nowhere.
        {"a pass of tomorrow",.Other},{"",.Other},
    }
    for c in cases {testing.expect_value(t,profiler_category(c.name),c.category)}
    // Past its rows the last one takes the rest.
    p:=new(Live_Profiler);defer free(p)
    names:[4]u8
    for i in 0..<PROFILER_PASSES+8 {
        names={u8('a'+i/26/26%26),u8('a'+i/26%26),u8('a'+i%26),'x'}
        at:=profiler_pass_index(p,string(names[:]))
        testing.expect_value(t,at,min(i,PROFILER_PASSES-1))
    }
    testing.expect_value(t,profiler_pass_name(&p.passes[PROFILER_PASSES-1]),"other")
    testing.expect_value(t,profiler_pass_index(p,"aabx"),1)
}

// Three frames as the recorder drains them: the second takes the function a
// 20 ms instead of 4, and a worker runs a job in each.
@(private="file")
capture_fixture :: proc(c:^Profile_Capture) -> bool {
    zone_at :: proc(name:string,frame:u32,thread,depth:int,start,ns:i64) -> base.Profile_Zone {
        return {name=name,start=start,duration=ns,frame=frame,depth=u16(depth),thread=u16(thread)}
    }
    zones:=make([dynamic]base.Profile_Zone,context.temp_allocator)
    a:=[3]i64{4*MS,20*MS,4*MS}
    t:=1*MS
    for f in 0..<3 {
        number:=u32(5+f)
        editor:=a[f]+2*MS
        append(&zones,
            zone_at("a",number,0,2,t+1*MS,a[f]),
            zone_at("editor",number,0,1,t+MS/2,editor),
            zone_at("render",number,0,1,t+MS/2+editor,1*MS),
            zone_at("pacing",number,0,1,t+MS/2+editor+1*MS,2*MS),
            zone_at("frame",number,0,0,t,editor+4*MS),
            zone_at("job",number,1,0,t+2*MS,2*MS),
        )
        t+=editor+5*MS
    }
    frames:=make([]host.Profile_Frame,3,context.temp_allocator)
    for &frame,i in frames {frame={number=u32(5+i),drawn=true,render_wait_ms=0.5,gpu_ms=3,device_first=u64(i+1),device_end=u64(i+2),gpu_submissions=1}}
    if vmem.arena_init_growing(&c.arena)!=nil {return false}
    c.id,c.requested,c.state=3,3,.Done
    context.allocator=vmem.arena_allocator(&c.arena)
    c.conditions={optimization="Speed",mode="Edit",preset="Ultra",window={800,600},render={800,600},workers=1}
    profile_build(c,{frames=frames,zones=zones[:],threads=2,complete=true},nil)
    return true
}

@(test)
a_capture_shows_frozen_on_its_slowest_frame :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c)) {return}
    defer profile_capture_free(&c)
    names:=[]string{"shadows","tonemap"}
    passes:=[]Profile_Pass_Record{
        {name=0,ns=2*MS,commands={indirect_draws=4}},{name=1,ns=1*MS,commands={draws=1}},
        {name=0,ns=6*MS,commands={indirect_draws=9}},
        {name=0,ns=2*MS,commands={indirect_draws=4}},
    }
    c.pass_names,c.passes=names,passes
    c.frames[0].pass_first,c.frames[0].pass_count=0,2
    c.frames[1].pass_first,c.frames[1].pass_count=2,1
    c.frames[2].pass_first,c.frames[2].pass_count=3,1
    profile_read(&c)
    p:=new(Live_Profiler);defer free(p)
    budgets:=PROFILER_BUDGET_MS
    p.budget_ms=budgets[.Fps_60]
    c.frames[1].counted=true
    c.frames[1].counts.tested[.Static].instances=7
    c.frames[1].counts.visible[.Static]={instances=3,clusters=30}
    p.shown.counters.instances=42
    profiler_capture_show(p,&c)
    testing.expect(t,p.paused && p.capture==3 && profiler_kept(p)==3)
    testing.expect_value(t,p.selected,1)
    shown:=&p.shown
    testing.expect_value(t,shown.part_ms[PROFILER_PART_EDITOR],f32(22))
    testing.expect_value(t,shown.part_ms[PROFILER_PART_RENDER],f32(1))
    testing.expect_value(t,shown.pacing_ms,f32(2))
    testing.expect_value(t,shown.wait_ms,f32(0.5))
    testing.expect_value(t,shown.counters.instances,u32(7))
    testing.expect(t,shown.counted && shown.counters.visible_instances==3 && shown.counters.visible_clusters==30)
    testing.expect(t,shown.counters.render_width==800 && shown.counters.commands.indirect_draws==9)
    testing.expect(t,shown.jobs==1 && shown.worker_ms==2 && shown.thread_ms[0]==2 && p.workers==1)
    a:=profiler_zone_index(p,"a",2,{})
    testing.expect(t,a>=0 && int(p.zones[a].part)==PROFILER_PART_EDITOR,"a zone belongs to the part it ran under")
    testing.expect_value(t,shown.zone_self[a],f32(20))
    // Each pass by its name, with what the frame shown sent in it and no other.
    shadows,tonemap:=profiler_pass_index(p,"shadows"),profiler_pass_index(p,"tonemap")
    testing.expect_value(t,p.pass_count,2)
    testing.expect_value(t,shown.pass_ms[shadows],f32(6))
    testing.expect_value(t,shown.pass_ms[tonemap],f32(0))
    testing.expect_value(t,p.passes[shadows].commands.indirect_draws,u32(9))
    testing.expect_value(t,p.passes[tonemap].commands,rhi.Pass_Commands{})
    testing.expect(t,p.passes[shadows].category==.Shadow && p.passes[tonemap].category==.Post)
    // The slow frame names what it took over the usual frame of the capture, as its reading does.
    testing.expect(t,p.cause==c.reading.cause && !p.notice.shown)
    testing.expect(t,p.cause.kind==.Zone && c.names[p.cause.name]=="a" && p.cause.outlier && p.cause.confirmed)
    testing.expect_value(t,p.cause.ms-p.cause.usual_ms,16.0)
    testing.expect_value(t,p.usual.zone_self[a],f32(4))
    profiler_select_capture_frame(p,&c,0)
    testing.expect(t,!p.shown.counted && p.shown.counters.instances==0 && p.shown.counters.commands.draws==1)
    testing.expect_value(t,p.shown.pass_ms[tonemap],f32(1))
    testing.expect(t,p.passes[shadows].commands.indirect_draws==4 && p.passes[tonemap].commands.draws==1)
    testing.expect(t,p.cause.frame==0 && !p.cause.outlier)
    // Live starts the history over: the frames of a capture are not the frames that run.
    profiler_live_set(p,true)
    testing.expect(t,!p.paused && p.capture==0 && profiler_kept(p)==0 && p.pass_count==0 && p.zone_count==0)
}

@(test)
the_profiler_fits_the_left_panel_and_its_edge_drags_it_wider :: proc(t:^testing.T) {
    world:Shell_Test_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    test_world_settle(&world)
    ctx:ui.Context
    testing.expect(t,test_ui_init(&ctx,{}))
    defer ui.context_destroy(&ctx)
    g:=Editor_Ui{ctx=&ctx,layout={left_open=true,right_open=true}}
    app:host.App
    viewport:Viewport
    viewport_init(&viewport)
    defer viewport_free(&viewport)
    selection:history.Selection
    inspector:Inspector
    edits:history.Edits
    document:Document
    build:Build_State
    ai:=new(Ai)
    defer free(ai)
    finder:Finder
    graphics:Graphics
    materials:Materials
    content:Content
    p:=new(Live_Profiler);defer free(p)
    s:=Session{info=test_world_info(&world),edit_world=&world,headless=true,app=&app,gui=&g,viewport=&viewport,selection=&selection,inspector=&inspector,edits=&edits,document=&document,build=&build,ai=ai,finder=&finder,graphics=&graphics,materials=&materials,content=&content,profiler=p}
    defer delete(selection.entities)
    defer core.value_free(&inspector,type_info_of(Inspector))
    defer core.value_free(&content,type_info_of(Content))
    history.edits_rebase(&edits,edited_world(&s))
    defer history.edits_free(&edits)
    commands:Api
    if !test_commands_open(t,&s,&commands) {return}
    defer test_commands_close(&s)
    size:=[2]f32{1440,900}
    quiet:=ui.Input{size=size,pointer_absent=true,dt=1.0/60}
    for _ in 0..<3 {shell_test_frame(&s,quiet)}

    // The rail opens it, and the readout of the frames of the toolbar folds and opens it.
    shell_test_click(t,&s,shell_id(&g,"library_tab",int(Library_Tab.Profiler)+1))
    testing.expect(t,g.layout.left_open && g.layout.library_tab==.Profiler && profiler_shown(&s))
    shell_test_click(t,&s,shell_id(&g,"fps"));commands_run(&s)
    testing.expect(t,!profiler_shown(&s))
    shell_test_frame(&s,quiet)
    shell_test_click(t,&s,shell_id(&g,"fps"));commands_run(&s)
    testing.expect(t,profiler_shown(&s))
    testing.expect(t,test_command(&s,"profiler_panel"))
    testing.expect(t,!profiler_shown(&s))
    testing.expect(t,test_command(&s,"profiler_panel"))

    // Frames with passes, zones and jobs, frozen on one over the budget, in every tab at both ends of the width.
    profiler_reset(p)
    for i in 0..<PROFILER_HISTORY {
        sample:=sample_of(p,i,i==80?40:12,i==80?30:5,3)
        sample.pass_ms[profiler_pass_index(p,"tonemap")]=1
        sample.pass_ms[profiler_pass_index(p,"a pass with a name longer than the row has room for")]=2
        sample.zone_total[profiler_zone_index(p,"a zone with a name longer than the row has room for",3,{owner=.Plugin,plugin="a_plugin"})]=1
        sample.part_ms[PROFILER_PART_RENDER],sample.wait_ms,sample.pacing_ms=4,1,2
        sample.thread_ms[0],sample.worker_ms,sample.jobs=3,3,12
        sample.allocations,sample.allocated_bytes=3,4096
        sample.memory.gpu,sample.memory.process.resident=3<<30,2<<30
        sample.counters={texture_bytes=1<<30,geometry_bytes=1<<29,geometry_free=1<<20,level_bytes=60<<20,level_memory=64<<20,instances=20000,visible_instances=12345,render_width=1920,render_height=1080,shadow_maps=12}
        sample.counters.rastered[.Static]=2_400_000
        profiler_push(p,&sample)
    }
    p.zones[0].part=PROFILER_PART_EDITOR
    p.workers=1
    profiler_select(p,80)
    testing.expect(t,p.notice.shown)
    p.category_open={.Shadow,.Post,.Other}
    for &open in p.part_open {open=true}
    left:=shell_id(&g,"left")
    for width in ([]f32{0,LEFT_WIDTH.max}) {
        g.layout.left_width=width
        for tab in Profiler_Tab {
            profiler_tab_set(&s,tab)
            for _ in 0..<3 {
                frame:=shell_test_frame(&s,quiet)
                testing.expect(t,!frame.overflow)
                testing.expect_value(t,ctx.stats.layout_errors,u32(0))
            }
            testing.expect_value(t,g.dropped,0)
            panel,found:=ui.widget_rect(&ctx,left)
            testing.expect(t,found)
            testing.expect_value(t,panel.w,width>0?width:LEFT_DEFAULT)
            ui.id_push(&ctx,left)
            for card in Profiler_Card {
                if card==.None {continue}
                rect,shown:=ui.widget_rect(&ctx,ui.id(&ctx,"profiler_card",int(card)))
                testing.expectf(t,shown && rect.x>=panel.x+PANEL_PADDING-0.01 && rect.x+rect.w<=panel.x+panel.w-PANEL_PADDING+0.01,"%v: %v in %v",card,rect,panel)
            }
            ui.id_pop(&ctx)
        }
    }
    g.layout.left_width=0
    for _ in 0..<2 {shell_test_frame(&s,quiet)}

    // A card is a button of the breakdown, and Live a button of the history.
    ui.id_push(&ctx,left)
    gpu_card,live:=ui.id(&ctx,"profiler_card",int(Profiler_Card.Gpu)),ui.id(&ctx,"profiler_live")
    ui.id_pop(&ctx)
    shell_test_click(t,&s,gpu_card)
    testing.expect(t,p.focus==.Gpu && g.layout.profiler_tab==.Gpu)
    shell_test_click(t,&s,gpu_card)
    testing.expect_value(t,p.focus,Profiler_Card.None)
    shell_test_click(t,&s,live)
    testing.expect(t,!p.paused)
    profiler_live_set(p,false)

    // The edge: a short pull leaves the panel at its default, a long one widens it, and back near the default it lands on it.
    edge,found:=ui.widget_rect(&ctx,shell_id(&g,"splitter",int(Splitter.Left)))
    if !testing.expect(t,found) {return}
    at:=ui.rect_center(edge)
    testing.expect(t,abs(at.x-(RAIL_WIDTH+LEFT_DEFAULT))<1)
    drag :: proc(s:^Session,at:[2]f32,down,pressed,released:bool) {
        input:=ui.Input{size={1440,900},pointer=at,dt=1.0/60}
        if down {input.down={.Left}}
        if pressed {input.pressed={.Left}}
        if released {input.released={.Left}}
        shell_test_frame(s,input)
    }
    drag(&s,at,false,false,false)
    drag(&s,at,true,true,false)
    drag(&s,at+{LEFT_SNAP-4,0},true,false,false)
    testing.expect_value(t,g.layout.left_width,f32(0))
    testing.expect_value(t,left_panel_width(&s),LEFT_DEFAULT)
    drag(&s,at+{70,0},true,false,false)
    testing.expect_value(t,g.layout.left_width,LEFT_DEFAULT+70)
    drag(&s,at+{70,0},true,false,false)
    panel,_:=ui.widget_rect(&ctx,left)
    testing.expect_value(t,panel.w,LEFT_DEFAULT+70)
    testing.expect_value(t,dock_scene_left(&s),RAIL_WIDTH+LEFT_DEFAULT+70-LEFT_UNDER)
    drag(&s,at+{400,0},true,false,false)
    testing.expect_value(t,g.layout.left_width,LEFT_WIDTH.max)
    drag(&s,at+{9,0},true,false,false)
    testing.expect_value(t,g.layout.left_width,f32(0))
    drag(&s,at+{9,0},false,false,true)
    drag(&s,at+{9,0},false,false,false)
    testing.expect_value(t,left_panel_width(&s),LEFT_DEFAULT)
    testing.expect_value(t,g.splitter,Splitter.None)

    // A capture of the profile methods shows in the same panel: Captures lists it, and chosen it
    // freezes the panel on it.
    c:=&s.profiles.captures[0]
    if !testing.expect(t,attribution_fixture(c)) {return}
    defer profiles_destroy(&s)
    // As long as a label gets: its title cuts it to the panel.
    c.label="a route named at length to cut"
    names:=[]string{"shadows","tonemap"}
    passes:=[]Profile_Pass_Record{{name=0,start_ns=30*MS,ns=2*MS,commands={draws=4,pipeline_binds=5}},{name=1,start_ns=33*MS,ns=1*MS,commands={dispatches=1}}}
    c.pass_names,c.passes=names,passes
    c.frames[1].pass_first,c.frames[1].pass_count=0,2
    profile_read(c)
    profiler_live_set(p,true)
    shell_test_frame(&s,quiet)
    ui.id_push(&ctx,left)
    captures,popup,choice:=ui.id(&ctx,"profiler_captures"),ui.id(&ctx,"profiler_captures_popup"),ui.id(&ctx,"profiler_capture_choice",c.id)
    timeline:=ui.id(&ctx,"profiler_timeline")
    folds:[Profiler_Fold]ui.Id
    for fold in Profiler_Fold {folds[fold]=ui.id(&ctx,"profiler_fold",int(fold)+1)}
    ui.id_pop(&ctx)
    shell_test_click(t,&s,captures)
    testing.expect(t,ui.popup_is_open(&ctx,popup))
    shell_test_frame(&s,quiet)
    shell_test_click(t,&s,choice)
    testing.expect(t,!ui.popup_is_open(&ctx,popup) && p.paused && p.capture==c.id && g.modal==.None)
    profiler_select_capture_frame(p,c,1)
    // A capture opens with only the three titles. Each unfolds independently.
    profiler_tab_set(&s,.Gpu)
    shell_test_frame(&s,quiet)
    _,visible:=ui.widget_rect(&ctx,timeline)
    testing.expect(t,p.expanded=={} && !visible)
    selected:=p.shown.number
    for fold in ([]Profiler_Fold{.Capture,.Frame}) {
        shell_test_frame(&s,quiet)
        shell_test_click(t,&s,folds[fold])
        testing.expect(t,fold in p.expanded)
        shell_test_frame(&s,quiet)
        shell_test_click(t,&s,folds[fold])
        testing.expect(t,fold not_in p.expanded)
        shell_test_frame(&s,quiet)
        title,found:=ui.widget_rect(&ctx,folds[fold])
        testing.expect(t,found && title.h==22)
    }
    shell_test_click(t,&s,folds[.Timeline])
    testing.expect(t,p.expanded=={.Timeline} && p.shown.number==selected)
    // The timeline is a section of the zones and of the passes, at both ends of the width.
    for width in ([]f32{0,LEFT_WIDTH.max}) {
        g.layout.left_width=width
        for tab in Profiler_Tab {
            profiler_tab_set(&s,tab)
            for _ in 0..<3 {
                frame:=shell_test_frame(&s,quiet)
                testing.expect(t,!frame.overflow)
                testing.expect_value(t,ctx.stats.layout_errors,u32(0))
            }
            testing.expect_value(t,g.dropped,0)
            panel,_:=ui.widget_rect(&ctx,left)
            rect,shown:=ui.widget_rect(&ctx,timeline)
            testing.expect_value(t,shown,tab!=.Counters)
            if !shown {continue}
            testing.expect_value(t,p.timeline.gpu,tab==.Gpu)
            testing.expectf(t,rect.x>=panel.x+PANEL_PADDING-0.01 && rect.x+rect.w<=panel.x+panel.w-PANEL_PADDING+0.01 && rect.h==profiler_timeline_height(&p.timeline),"%v: %v in %v",tab,rect,panel)
        }
    }
    g.layout.left_width=0
    // Folded it takes its title alone, and what follows moves up by what it took.
    profiler_focus_set(&s,.Workers)
    for _ in 0..<2 {shell_test_frame(&s,quiet)}
    open,_:=ui.widget_rect(&ctx,timeline)
    title,_:=ui.widget_rect(&ctx,folds[.Timeline])
    shell_test_click(t,&s,folds[.Timeline])
    testing.expect(t,.Timeline not_in p.expanded)
    shell_test_frame(&s,quiet)
    _,shown:=ui.widget_rect(&ctx,timeline)
    folded,_:=ui.widget_rect(&ctx,folds[.Timeline])
    testing.expect(t,!shown && folded==title && title.h==22)
    shell_test_click(t,&s,folds[.Timeline])
    shell_test_frame(&s,quiet)
    again,back:=ui.widget_rect(&ctx,timeline)
    testing.expect(t,back && again==open && .Timeline in p.expanded && p.shown.number==selected)
    // The bar under the pointer is the one a press spreads over the track.
    line:=&p.timeline
    step:=-1
    for &bar,i in line.bars[:line.count] {
        if c.names[bar.name]=="physics.step" {step=i}
    }
    if !testing.expect(t,step>=0 && !line.gpu) {return}
    bar,_:=profiler_bar_rect(line,&line.bars[step],profiler_timeline_track(line,again))
    point:=ui.rect_center(bar)
    drag(&s,point,false,false,false)
    testing.expect_value(t,line.hot,step)
    drag(&s,point,true,true,false)
    drag(&s,point,false,false,true)
    testing.expect_value(t,line.zoom,[2]f32{2,12})
    // Another frame of the history starts whole, and Live leaves the capture.
    profiler_select_capture_frame(p,c,2)
    for _ in 0..<2 {shell_test_frame(&s,quiet)}
    testing.expect(t,line.frame==2 && line.zoom==[2]f32{})
    shell_test_click(t,&s,live)
    testing.expect(t,!p.paused && p.capture==0)
    shell_test_frame(&s,quiet)
    _,shown=ui.widget_rect(&ctx,timeline)
    testing.expect(t,!shown)
    // A capture whose slot a newer one took is no longer shown.
    profiler_capture_choose(&s,c)
    profile_capture_free(c)
    shell_test_frame(&s,quiet)
    testing.expect(t,p.capture==0 && !p.paused)
}

@(test)
the_zones_of_a_frame_become_a_frame_of_the_history_when_its_own_zone_ends :: proc(t:^testing.T) {
    zone_at :: proc(name:string,frame:u32,thread,depth:int,start,ns:i64) -> base.Profile_Zone {
        return {name=name,start=start,duration=ns,frame=frame,depth=u16(depth),thread=u16(thread)}
    }
    p:=new(Live_Profiler);defer free(p)
    app:host.App
    s:=Session{app=&app,profiler=p}
    // As the rings give them: the job of the worker first, then the main thread inner first.
    start:=[2]i64{1*MS,12*MS}
    for t0,f in start {
        number:=u32(5+f)
        profiler_work_zone(p,zone_at("job",number,1,0,t0+2*MS,2*MS))
        profiler_main_zone(&s,{},zone_at("inner",number,0,3,t0+2*MS,1*MS))
        profiler_main_zone(&s,{},zone_at("jobs.wait",number,0,3,t0+3*MS,1*MS))
        profiler_main_zone(&s,{},zone_at("a",number,0,2,t0+1*MS,4*MS))
        profiler_main_zone(&s,{},zone_at("editor",number,0,1,t0+MS/2,6*MS))
        profiler_main_zone(&s,{},zone_at("pacing",number,0,1,t0+7*MS,2*MS))
        profiler_main_zone(&s,{},zone_at("frame",number,0,0,t0,9*MS))
    }
    testing.expect_value(t,profiler_kept(p),2)
    first,second:=profiler_sample_at(p,0),profiler_sample_at(p,1)
    testing.expect_value(t,first.number,u32(5))
    // The first has only its own zone to go by; the next counts what ran since the one before ended.
    testing.expect_value(t,first.frame_ms,f32(9))
    testing.expect_value(t,second.frame_ms,f32(11))
    testing.expect_value(t,second.part_ms[PROFILER_PART_EDITOR],f32(6))
    testing.expect_value(t,second.pacing_ms,f32(2))
    // The wait for a job counter is no work of the main thread, nor of the part it was in.
    testing.expect_value(t,second.job_wait_ms,f32(1))
    testing.expect_value(t,second.part_wait_ms[PROFILER_PART_EDITOR],f32(1))
    testing.expect_value(t,second.cpu_ms,f32(8))
    testing.expect_value(t,profiler_frame_parts(second),[7]f32{0,0,5,3,1,0,2})
    testing.expect(t,second.jobs==1 && second.worker_ms==2 && second.thread_ms[0]==2 && p.workers==1)
    a,inner:=profiler_zone_index(p,"a",2,{}),profiler_zone_index(p,"inner",3,{})
    testing.expect_value(t,p.zone_count,3)
    testing.expect_value(t,second.zone_total[a],f32(4))
    testing.expect_value(t,second.zone_self[a],f32(2))
    testing.expect_value(t,second.zone_self[inner],f32(1))
    testing.expect(t,int(p.zones[a].part)==PROFILER_PART_EDITOR && int(p.zones[inner].part)==PROFILER_PART_EDITOR)
    wait:=profiler_zone_index(p,"jobs.wait",3,{})
    testing.expect(t,second.zone_total[wait]==1 && second.zone_self[wait]==0)
    // As in a capture, the renderer's wait belongs only to the last submission.
    app.renderer=new(gpu.Renderer)
    defer free(app.renderer)
    app.renderer.stats.waits={slot_ns=MS,image_ns=MS}
    profiler_main_zone(&s,{},zone_at("frame begin",7,0,2,23*MS,MS))
    profiler_main_zone(&s,{},zone_at("frame begin",7,0,2,24*MS,3*MS))
    profiler_main_zone(&s,{},zone_at("render",7,0,1,23*MS,5*MS))
    profiler_main_zone(&s,{},zone_at("frame",7,0,0,23*MS,6*MS))
    begin:=profiler_zone_index(p,"frame begin",2,{})
    third:=profiler_sample_at(p,2)
    testing.expect(t,third.zone_total[begin]==4 && third.zone_self[begin]==2 && third.wait_ms==2)
    // A frame that began before the feed did is left out.
    p.partial=true
    profiler_main_zone(&s,{},zone_at("frame",8,0,0,30*MS,9*MS))
    testing.expect(t,profiler_kept(p)==3 && !p.partial)
}

@(test)
a_capture_of_record_or_of_the_methods_shows_in_the_panel_and_scrubs_whole :: proc(t:^testing.T) {
    p:=new(Live_Profiler);defer free(p)
    g:Editor_Ui
    app:host.App
    s:=Session{gui=&g,app=&app,profiler=p}
    c:=&s.profiles.captures[0]
    c.id,c.state=41,.Done
    // One without frames, or still recording, is none to show.
    profiler_capture_choose(&s,c)
    testing.expect(t,!profiler_capture_listed(c) && p.capture==0)
    frames:=make([]Profile_Frame_Record,PROFILER_HISTORY*3,context.temp_allocator)
    for &f,i in frames {f.ns,f.start_ns=MS,i64(i)*MS}
    frames[1].ns=30*MS
    c.frames=frames[:]
    last:=len(frames)-1
    frames[last].ns=2*MS
    zones:=[]Profile_Zone_Record{{name=0,frame=1,thread=1,start_ns=MS,ns=MS},{name=0,frame=last,thread=2,start_ns=frames[last].start_ns,ns=2*MS}}
    c.names=[]string{"job"}
    c.zones=zones
    c.threads=3
    {
        context.allocator=context.temp_allocator
        profile_worker_times(c,zones)
    }
    defer vmem.arena_destroy(&c.arena)
    profile_read(c)
    c.state=.Recording
    testing.expect(t,!profiler_capture_listed(c))
    c.state=.Done
    // Chosen, the panel freezes on its slowest frame: there is no other place it shows in.
    profiler_capture_choose(&s,profile_find(&s,0))
    testing.expect_value(t,g.modal,Modal.None)
    testing.expect(t,p.paused && p.capture==41 && p.shown.number==1 && p.shown.thread_ms[0]==1)
    // Longer than the history, it shows whole: a stretch a slot, each by its slowest frame.
    o:=&p.overview
    testing.expect_value(t,o.frames,len(frames))
    testing.expect(t,o.index[0]==1 && o.ms[0]==30 && int(o.index[PROFILER_HISTORY-1])==last && o.ms[PROFILER_HISTORY-1]==2)
    strip:=ui.Rect{100,0,244,PROFILER_OVERVIEW}
    testing.expect_value(t,profiler_overview_slot(strip,strip.x+3),0)
    testing.expect_value(t,profiler_overview_slot(strip,strip.x+strip.w-3),PROFILER_HISTORY-1)
    testing.expect_value(t,profiler_overview_slot(strip,strip.x-40),0)
    testing.expect_value(t,profiler_overview_slot(strip,strip.x+strip.w+40),PROFILER_HISTORY-1)
    // A press on a stretch moves the history to its slowest frame, and the timeline follows.
    profiler_select_capture_frame(p,c,int(o.index[PROFILER_HISTORY-1]))
    testing.expect(t,int(p.shown.number)==last && p.shown.thread_ms[1]==2)
    testing.expect_value(t,int(profiler_sample_at(p,0).number),len(frames)-PROFILER_HISTORY)
    profiler_timeline_read(p,c,int(p.shown.number),false)
    line:=&p.timeline
    testing.expect(t,line.capture==41 && line.frame==last && line.count==1 && line.main_rows==0 && line.rows==1 && line.threads[0]==2)
    // Inside the frames the history holds only the selection moves.
    profiler_select_capture_frame(p,c,last-3)
    testing.expect(t,int(p.shown.number)==last-3 && int(profiler_sample_at(p,0).number)==len(frames)-PROFILER_HISTORY)
    profiler_select_capture_frame(p,c,0)
    testing.expect_value(t,p.shown.number,u32(0))
    // Live leaves the capture, with what was read of it.
    profiler_live_set(p,true)
    testing.expect(t,!p.paused && p.capture==0 && p.overview.frames==0 && p.timeline.capture==0 && profiler_kept(p)==0)
    testing.expect_value(t,profiler_frames(p),int(PROFILER_HISTORY))
    p.frames=1
    testing.expect_value(t,profiler_frames(p),2)
    p.frames=host.PROFILE_FRAMES_MAX+1
    testing.expect_value(t,profiler_frames(p),int(host.PROFILE_FRAMES_MAX))
}

// Three frames of 20 ms as the recorder drains them. In each the game waits
// 6 ms for a job counter inside a step, and the frame paces 1 ms. A job of
// worker 1 begins in the first and ends in the last, and waits for a counter
// in the second; worker 2 runs a job in the first alone. The second waits
// for the image of the display longer than for its frame slot, and allocates
// more than its zones name.
@(private="file")
attribution_fixture :: proc(c:^Profile_Capture) -> bool {
    zone_at :: proc(name:string,frame:u32,thread,depth:int,start,ns:i64) -> base.Profile_Zone {
        return {name=name,start=start,duration=ns,frame=frame,depth=u16(depth),thread=u16(thread)}
    }
    zones:=make([dynamic]base.Profile_Zone,context.temp_allocator)
    for f in 0..<3 {
        number:=u32(5+f)
        t:=i64(f)*20*MS
        solve:=zone_at("solve",number,0,3,t+9*MS+MS/2,MS+MS/2)
        if f==1 {solve.allocations,solve.allocated_bytes=3,1024}
        // Inner first, as they end.
        append(&zones,
            zone_at("jobs.wait",number,0,3,t+3*MS,6*MS),
            solve,
            zone_at("physics.step",number,0,2,t+2*MS,10*MS),
            zone_at("ai.step",number,0,2,t+12*MS+MS/4,MS/2),
            zone_at("game",number,0,1,t+1*MS,12*MS),
            zone_at("frame begin",number,0,2,t+13*MS+MS/2,3*MS),
            zone_at("render",number,0,1,t+13*MS,5*MS),
            zone_at("pacing",number,0,1,t+18*MS,1*MS),
            zone_at("frame",number,0,0,t,20*MS),
        )
    }
    append(&zones,
        zone_at("job",5,2,0,3*MS,2*MS),
        zone_at("jobs.wait",6,1,1,25*MS,5*MS),
        zone_at("job",7,1,0,2*MS,45*MS),
    )
    frames:=make([]host.Profile_Frame,3,context.temp_allocator)
    for &frame,i in frames {frame={number=u32(5+i),drawn=true,gpu_ms=3,device_first=u64(i+1),device_end=u64(i+2),gpu_submissions=1}}
    frames[1].waits={slot_ns=MS/2,image_ns=2*MS,submission=1,submitted=true}
    frames[1].render_wait_ms=2.5
    frames[1].allocations,frames[1].allocated_bytes=5,4096
    if vmem.arena_init_growing(&c.arena)!=nil {return false}
    c.id,c.requested,c.state=9,3,.Done
    context.allocator=vmem.arena_allocator(&c.arena)
    c.conditions={optimization="Speed",mode="Edit",preset="Medium",window={800,600},render={800,600},workers=2}
    profile_build(c,{frames=frames,zones=zones[:],threads=3,complete=true},nil)
    return true
}

// The frame the panel shows is the frame profile.frames answers: each zone
// by its own time, where what runs inside it counts once; a bar whose parts
// sum to the frame, with what the main thread waited for apart from its
// work; each wait by its name; every job where it overlaps the frame; and
// what allocated, with what no zone names.
@(test)
the_panel_attributes_the_frame_shown_as_profile_frames_does :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,attribution_fixture(&c)) {return}
    defer profile_capture_free(&c)
    names:=[]string{"shadows","tonemap"}
    passes:=[]Profile_Pass_Record{
        {name=0,start_ns=30*MS,ns=2*MS,commands={draws=4,pipeline_binds=5}},
        {name=1,start_ns=33*MS,ns=1*MS,commands={dispatches=1}},
    }
    c.pass_names,c.passes=names,passes
    c.frames[1].pass_first,c.frames[1].pass_count=0,2
    profile_read(&c)
    p:=new(Live_Profiler);defer free(p)
    budgets:=PROFILER_BUDGET_MS
    p.budget_ms=budgets[.Fps_60]
    context.allocator=context.temp_allocator
    profiler_capture_show(p,&c)
    near :: proc(a,b:f32) -> bool {return abs(a-b)<1e-3}
    for index in 0..<len(c.frames) {
        profiler_select_capture_frame(p,&c,index)
        shown:=&p.shown
        answer:=profile_frame_out(&c,index,PROFILE_DEPTH_MAX,0)
        // Every zone the answer lists is a row with the same own and whole time.
        own,whole:[PROFILER_ZONES]f32
        for zone in answer.zones {
            if zone.depth==1 {continue}
            row:=profiler_zone_index(p,zone.name,zone.depth,{})
            own[row]+=zone.self_ms
            whole[row]+=zone.ms
        }
        for row in 0..<p.zone_count {
            testing.expectf(t,near(shown.zone_self[row],own[row]) && near(shown.zone_total[row],whole[row]),"frame %d, %s: %v of %v in the panel, %v of %v in the answer",index,profiler_zone_name(&p.zones[row]),shown.zone_self[row],shown.zone_total[row],own[row],whole[row])
        }
        // The rows of a part go by their own time and never sum to more than the part.
        order:[PROFILER_ZONES]int
        listed:=profiler_zone_order(p,PROFILER_PART_GAME,&order)
        testing.expect_value(t,listed,4)
        sum:f32
        work:=make([dynamic]string)
        for row,k in order[:listed] {
            sum+=shown.zone_self[row]
            if k>0 {testing.expect(t,shown.zone_self[order[k-1]]>=shown.zone_self[row])}
            if name:=profiler_zone_name(&p.zones[row]);name!="jobs.wait" {append(&work,name)}
        }
        testing.expectf(t,sum<=shown.part_ms[PROFILER_PART_GAME]+1e-3,"frame %d: the rows of game sum to %v of its %v",index,sum,shown.part_ms[PROFILER_PART_GAME])
        testing.expect(t,len(work)==3 && work[0]=="physics.step" && work[1]=="solve" && work[2]=="ai.step")
        // A filter lists the rows whose names hold it, whatever their case, in the same order.
        listed=profiler_zone_order(p,PROFILER_PART_GAME,&order,".STEP")
        testing.expect(t,listed==2 && profiler_zone_name(&p.zones[order[0]])=="physics.step" && profiler_zone_name(&p.zones[order[1]])=="ai.step")
        testing.expect_value(t,profiler_zone_order(p,PROFILER_PART_GAME,&order,"nothing"),0)
        // The bar: its parts sum to the frame, and the wait for jobs is none of the game's work.
        parts:=profiler_frame_parts(shown)
        total:f32
        for part in parts {total+=part}
        testing.expectf(t,near(total,shown.frame_ms) && near(total,answer.ms),"frame %d: the bar sums to %v of %v",index,total,shown.frame_ms)
        testing.expect(t,near(parts[0],6) && near(parts[4],6) && near(parts[4],answer.job_wait_ms) && near(parts[6],1))
        testing.expect(t,near(parts[0]+parts[1]+parts[2]+parts[3],answer.cpu_ms) && near(shown.cpu_ms,answer.cpu_ms))
        testing.expect(t,near(parts[5],answer.wait_ms) && near(shown.wait_ms+shown.job_wait_ms,answer.wait_ms+answer.job_wait_ms))
        // Each wait by its name, summing to the waits of the answer.
        waited:f64
        for wait in profiler_frame_waits(&c.frames[index]) {waited+=wait.ms}
        testing.expectf(t,abs(waited-f64(answer.time.wait_ms))<1e-3,"frame %d: the waits named sum to %v of %v",index,waited,answer.time.wait_ms)
    }

    // The second frame: the image of the display took most of its wait for the GPU.
    profiler_select_capture_frame(p,&c,1)
    f:=&c.frames[1]
    f.job_waits[0].step="physics.step"
    waits:=profiler_frame_waits(f)
    if testing.expect_value(t,len(waits),4) {
        testing.expect_value(t,waits[0],Profiler_Wait{"GPU slot for frame 0",0.5})
        testing.expect_value(t,waits[1],Profiler_Wait{"Image of the display",2})
        testing.expect_value(t,waits[2],Profiler_Wait{"Job counters, most in physics.step",6})
        testing.expect_value(t,waits[3],Profiler_Wait{"Pacing",1})
    }
    testing.expect(t,near(p.shown.image_ms,2) && near(p.shown.wait_ms,2.5))
    testing.expect(t,near(profiler_frame_parts(&p.shown)[1],2.5),"the render layer is without its wait")
    // A frame whose renderer did not split its wait still names it.
    unsplit:=Profile_Frame_Record{wait_ms=0.5}
    testing.expect_value(t,profiler_frame_waits(&unsplit)[0],Profiler_Wait{"GPU slot or display",0.5})

    // What it allocated: the zone and, when another, the function it ran under, and what no zone names.
    if testing.expect_value(t,len(f.sources),1) {
        testing.expect_value(t,profiler_source_text(f.sources[0]),"Other / solve (T0)")
    }
    testing.expect_value(t,profiler_source_text({thread=2,activity=.Simulation,operation="solve",step="physics.step"}),"Simulation / solve in physics.step (T2)")
    testing.expect_value(t,profiler_source_text({activity=.Simulation,operation="ai.step",step="ai.step"}),"Simulation / ai.step (T0)")
    count,bytes:=profiler_unscoped(f)
    testing.expect(t,count==2 && bytes==3072)
    count,bytes=profiler_unscoped(&c.frames[0])
    testing.expect(t,count==0 && bytes==0)

    // The capture says who owns the zone of a cause, whether or not the panel has a row of it.
    step:=-1
    for name,i in c.names {if name=="physics.step" {step=i}}
    c.owners[step]={owner=.Plugin,plugin="physics"}
    cause:=Profile_Cause{kind=.Zone,frame=1,name=step}
    out:=profile_cause_out(&c,cause)
    p.zone_count=0
    testing.expect(t,out.owner==.Plugin && out.plugin=="physics" && profiler_cause_owner(&c,cause)=="physics")
    cause.kind=.Job_Wait
    out=profile_cause_out(&c,cause)
    testing.expect(t,out.zone=="physics.step" && out.plugin=="physics" && profiler_cause_owner(&c,cause)==out.plugin)
    testing.expect_value(t,profiler_cause_owner(&c,{kind=.Unknown,frame=1,name=-1}),"")
}

// The timeline of a frame: the main thread a row a depth, then a row for
// each thread that ran in the frame and no other; a job that spans frames
// shows in each, cut to it and never outside the track, with its wait for a
// counter over it. A press spreads a bar over the track.
@(test)
the_timeline_cuts_every_job_to_the_frame_and_spreads_the_bar_pressed :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,attribution_fixture(&c)) {return}
    defer profile_capture_free(&c)
    names:=[]string{"shadows","tonemap"}
    passes:=[]Profile_Pass_Record{
        {name=0,start_ns=30*MS,ns=2*MS,commands={draws=4,pipeline_binds=5}},
        {name=1,start_ns=33*MS,ns=1*MS,commands={dispatches=1}},
    }
    c.pass_names,c.passes=names,passes
    c.frames[1].pass_first,c.frames[1].pass_count=0,2
    profile_read(&c)
    p:=new(Live_Profiler);defer free(p)
    context.allocator=context.temp_allocator
    line:=&p.timeline
    rect:=ui.Rect{70,40,230,200}
    bar_of :: proc(c:^Profile_Capture,line:^Profiler_Timeline,name:string,row:int) -> int {
        for &bar,i in line.bars[:line.count] {
            if int(bar.row)==row && c.names[bar.name]==name {return i}
        }
        return -1
    }
    near :: proc(a,b:f32) -> bool {return abs(a-b)<1e-3}
    // job: of worker 1 in the frame, in ms since it began; other: worker 2 ran in it too.
    Case :: struct {frame:int,job:[2]f32,other:bool,waits:bool}
    cases:=[]Case{{0,{2,20},true,false},{1,{0,20},false,true},{2,{0,7},false,false}}
    for k in cases {
        profiler_timeline_read(p,&c,k.frame,false)
        track:=profiler_timeline_track(line,rect)
        testing.expect(t,track.x>rect.x && near(track.x+track.w,rect.x+rect.w))
        testing.expect_value(t,line.main_rows,3)
        testing.expect_value(t,line.rows,5 if k.other else 4)
        testing.expect(t,line.threads[0]==1 && (!k.other || line.threads[1]==2) && line.hidden==0)
        testing.expect_value(t,near(profiler_timeline_height(line),f32(line.rows)*15+14),true)
        // No bar leaves the track, in a frame the job began before as in the one it ends in.
        for &bar,i in line.bars[:line.count] {
            r,shown:=profiler_bar_rect(line,&bar,track)
            testing.expectf(t,shown && r.x>=track.x && r.x+r.w<=track.x+track.w+1e-3 && r.y>=track.y && r.y+r.h<=track.y+track.h,"frame %d, bar %d: %v in %v",k.frame,i,r,track)
        }
        job:=bar_of(&c,line,"job",3)
        if !testing.expectf(t,job>=0,"frame %d has the job of worker 1",k.frame) {continue}
        bar:=&line.bars[job]
        testing.expectf(t,near(bar.start,k.job[0]) && near(bar.end,k.job[1]) && near(bar.ms,45) && !bar.idle,"frame %d: %v",k.frame,bar^)
        r,_:=profiler_bar_rect(line,bar,track)
        testing.expect(t,near(r.x,track.x+track.w*k.job[0]/20) && near(r.w,track.w*(k.job[1]-k.job[0])/20))
        testing.expect_value(t,bar_of(&c,line,"job",4)>=0,k.other)
        // Its wait for a counter is a bar over it, and the one under the pointer there.
        wait:=bar_of(&c,line,"jobs.wait",3)
        testing.expect_value(t,wait>=0,k.waits)
        if wait>=0 {
            w,_:=profiler_bar_rect(line,&line.bars[wait],track)
            testing.expect(t,line.bars[wait].idle && near(w.x,track.x+track.w*5/20) && near(w.w,track.w*5/20))
            testing.expect_value(t,profiler_timeline_hit(line,track,ui.rect_center(w)),wait)
            testing.expect_value(t,profiler_timeline_hit(line,track,{track.x+2,w.y+2}),job)
            testing.expect_value(t,profiler_bar_text(&c,line,job),"job on worker 1: 45.000 ms, 20.000 of them in this frame")
            testing.expect_value(t,profiler_bar_text(&c,line,wait),"jobs.wait: 5.000 ms waiting for a job counter")
        }
        // The waits of the main thread are no work either.
        testing.expect(t,line.bars[bar_of(&c,line,"jobs.wait",2)].idle && line.bars[bar_of(&c,line,"pacing",0)].idle && !line.bars[bar_of(&c,line,"game",0)].idle)
        // Where the job does not run its row is empty.
        testing.expect_value(t,profiler_timeline_hit(line,track,{track.x+track.w-1,track.y+3*15+2}),job if k.job[1]==20 else -1)
    }

    // A press spreads the bar over the track, where what is inside it has room; again, the whole frame.
    profiler_timeline_read(p,&c,1,false)
    track:=profiler_timeline_track(line,rect)
    step,solve,pacing:=bar_of(&c,line,"physics.step",1),bar_of(&c,line,"solve",2),bar_of(&c,line,"pacing",0)
    narrow,_:=profiler_bar_rect(line,&line.bars[solve],track)
    profiler_timeline_zoom(line,step)
    testing.expect_value(t,line.zoom,[2]f32{2,12})
    r,shown:=profiler_bar_rect(line,&line.bars[step],track)
    testing.expect(t,shown && near(r.x,track.x) && near(r.w,track.w))
    wide,_:=profiler_bar_rect(line,&line.bars[solve],track)
    testing.expect(t,near(wide.w,narrow.w*2))
    _,shown=profiler_bar_rect(line,&line.bars[pacing],track)
    testing.expect(t,!shown,"what the track does not show is not drawn")
    // A job that runs past what the track shows is cut to it.
    r,shown=profiler_bar_rect(line,&line.bars[bar_of(&c,line,"job",3)],track)
    testing.expect(t,shown && near(r.x,track.x) && near(r.w,track.w))
    testing.expect_value(t,profiler_bar_text(&c,line,step),"physics.step: 10.000 ms, 2.500 of its own")
    profiler_timeline_zoom(line,step)
    testing.expect_value(t,line.zoom,[2]f32{})
    profiler_timeline_zoom(line,solve)
    profiler_timeline_zoom(line,-1)
    testing.expect_value(t,line.zoom,[2]f32{})
    // Another frame starts whole.
    profiler_timeline_zoom(line,step)
    profiler_timeline_read(p,&c,2,false)
    testing.expect_value(t,line.zoom,[2]f32{})

    // The passes of the frame where they ran on the GPU: the track spans them and nothing before.
    profiler_timeline_read(p,&c,1,true)
    track=profiler_timeline_track(line,rect)
    testing.expect(t,line.gpu && line.count==2 && line.rows==1 && near(track.x,rect.x) && near(track.w,rect.w))
    testing.expect(t,near(line.start,10) && near(line.span,4))
    testing.expect(t,line.bars[0].category==.Shadow && line.bars[1].category==.Post)
    first,_:=profiler_bar_rect(line,&line.bars[0],track)
    second,_:=profiler_bar_rect(line,&line.bars[1],track)
    testing.expect(t,near(first.x,track.x) && near(first.w,track.w/2) && near(second.x,track.x+track.w*3/4) && near(second.w,track.w/4))
    testing.expect_value(t,profiler_bar_text(&c,line,0),"shadows: 2.000 ms, draws 4, indirect draws 0 with 0 records, dispatches 0, indirect dispatches 0, pipeline binds 5, barriers 0")
    // A frame whose passes did not come back has none to draw.
    profiler_timeline_read(p,&c,0,true)
    testing.expect(t,line.count==0 && line.rows==0)
}

// Whoever reads profile.summary and profile.frames and whoever looks at the
// panel name the same frame, the same cause, the same numbers against the
// budget and the same losses: both read the reading of the capture.
@(test)
the_panel_and_the_answers_say_the_same_frame_cause_and_losses :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c)) {return}
    defer profile_capture_free(&c)
    p:=new(Live_Profiler);defer free(p)
    budgets:=PROFILER_BUDGET_MS
    context.allocator=context.temp_allocator
    Case :: struct {name:string,lost:u64,state:Profile_State,budget:Profiler_Budget}
    cases:=[]Case{
        {"whole",0,.Done,.Fps_60},
        {"whole, at the other budget",0,.Done,.Fps_120},
        {"zones lost",7,.Done,.Fps_60},
        {"stopped",0,.Stopped,.Fps_60},
    }
    for k in cases {
        c.lost,c.state=k.lost,k.state
        profile_read(&c)
        p.budget_ms=budgets[k.budget]
        profiler_capture_show(p,&c)
        summary:=profile_summary(&c,4,p.budget_ms)
        // The frame, and what it took its time in.
        testing.expectf(t,int(p.shown.number)==summary.frame.worst[0] && summary.cause.frame==summary.frame.worst[0],"%s: the panel froze on %d, the summary says %v",k.name,p.shown.number,summary.frame.worst)
        testing.expectf(t,profile_cause_out(&c,p.cause)==summary.cause,"%s: %v and %v",k.name,p.cause,summary.cause)
        testing.expectf(t,summary.cause.confirmed==(k.lost==0) && summary.cause.zone=="a","%s: %v",k.name,summary.cause)
        // The numbers against the budget, and those of the whole capture.
        testing.expectf(t,p.over.frames==summary.frame.over_budget && p.over.block_first==summary.frame.longest_block.first && p.over.block_frames==summary.frame.longest_block.frames,"%s: %v and %v",k.name,p.over,summary.frame)
        testing.expectf(t,profile_ms(f64(p.p95_ms))==summary.frame.p95_ms && profile_ms(f64(p.peak_ms))==summary.frame.max_ms,"%s",k.name)
        // The losses, word for word.
        testing.expectf(t,summary.comparable==(c.reading.losses=={}) && len(summary.losses)==len(c.reading.loss_texts),"%s: %v",k.name,summary.losses)
        for loss,i in summary.losses {testing.expectf(t,loss.code in c.reading.losses && loss.text==c.reading.loss_texts[i],"%s: %v",k.name,loss)}
        // Any other frame the panel shows, as profile.frames answers it.
        for index in 0..<len(c.frames) {
            profiler_select_capture_frame(p,&c,index)
            frame:=profile_frame_out(&c,index,3,0)
            testing.expectf(t,profile_cause_out(&c,p.cause)==frame.cause && profile_split_out(p.split)==frame.time,"%s, frame %d: %v and %v",k.name,index,p.cause,frame.cause)
        }
    }
    // Only the one that is whole compares.
    testing.expect_value(t,c.reading.losses,Profile_Losses{.Stopped})
    c.state=.Done
    c.frames[0].transfers.lost=3
    c.frames[1].transfers.lost=2
    profile_read(&c)
    summary:=profile_summary(&c,4)
    testing.expect_value(t,c.reading.losses,Profile_Losses{.Transfers_Lost})
    testing.expect(t,!summary.comparable && summary.lost_transfers==5)
    testing.expect(t,len(summary.losses)==1 && summary.losses[0].text==c.reading.loss_texts[0])
    incomplete:=profile_digest(&c)
    testing.expect(t,!profile_compare(&incomplete,&incomplete,4).comparable)
}

// The loads the panel shows are those profile.load answers, with its notes.
@(test)
the_panel_shows_a_load_with_the_notes_profile_load_gives :: proc(t:^testing.T) {
    app:host.App
    defer host.load_profile_destroy(&app)
    ctx:ui.Context
    g:=Editor_Ui{ctx=&ctx}
    p:=new(Live_Profiler);defer free(p)
    s:=Session{app=&app,gui=&g,profiler=p}
    profiler_loads_read(&s)
    testing.expect_value(t,p.loads[.Play].state,host.Load_State.None)
    host.load_open(&app,.Play,"scenes/lab.scene")
    host.load_phase_add(&app,.World_Copy,4e6,12)
    host.load_phase_add(&app,.Nav_Tiles,9e6,3)
    host.load_ready(&app,.Play,12)
    host.load_profile_frame(&app,true)
    host.load_profile_frame(&app,true)
    profiler_loads_read(&s)
    context.allocator=context.temp_allocator
    summary,found:=host.load_summary(&app,.Play,PROFILE_LOAD_TOP)
    if !testing.expect(t,found) {return}
    slot:=&p.loads[.Play]
    testing.expect(t,slot.state==summary.state && slot.reading.ready_ms==summary.ready_ms && slot.reading.resident_ms==summary.resident_ms)
    // What the job workers summed is beside the wall time, not in it.
    testing.expect_value(t,slot.reading.summed_ms,9.0)
    notes:=profile_load_notes(summary,false)
    testing.expect_value(t,string(slot.text[:slot.length]),strings.concatenate({strings.join(notes,"\n"),"\n"}))
    testing.expect(t,len(notes)>0 && slot.hidden==0)
}

@(test)
the_call_graph_caches_a_capture_until_its_inputs_change :: proc(t:^testing.T) {
    ctx:ui.Context
    testing.expect(t,test_ui_init(&ctx,{}));defer ui.context_destroy(&ctx)
    gui:=Editor_Ui{ctx=&ctx}
    p:=new(Live_Profiler);defer free(p)
    app:=new(host.App);defer free(app)
    s:=Session{gui=&gui,profiler=p,app=app}
    defer profiles_destroy(&s)
    c:=&s.profiles.captures[0]
    if !testing.expect(t,capture_fixture(c)) {return}
    testing.expect(t,s.profiles.graph==nil && !c.sampled)
    ui.frame_begin(&ctx,{size={900,900},pointer_absent=true})
    profiler_graph_rows(&s,c)
    _=ui.frame_end(&ctx)
    pg:=s.profiles.graph
    if !testing.expect(t,pg!=nil && pg.node_count==5 && pg.edge_count==1) {return}
    profile_ignore(&s.profiles,"a",true)
    profiler_graph_read(&s,c)
    testing.expect(t,len(pg.graph.nodes)==4 && len(pg.graph.edges)==0)
    pg.view.arranged=true
    profile_ignore(&s.profiles,"a",true)
    {
        context.temp_allocator={}
        profiler_graph_read(&s,c)
    }
    testing.expect(t,pg.view.arranged)
    profile_include_all(&s.profiles)
    profiler_graph_read(&s,c)
    testing.expect(t,!pg.view.arranged && len(pg.graph.nodes)==5)
    for node in pg.graph.nodes {testing.expect(t,node.label!="" && node.detail!="")}
    testing.expect(t,len(pg.graph.edges)==1 && pg.graph.edges[0].label!="")
    pg.source=.Functions
    c.sampled=true
    c.id+=1
    profiler_graph_read(&s,c)
    testing.expect(t,strings.contains(string(pg.error[:pg.error_length]),"No function"))
    s.library_generation+=1
    profiler_graph_read(&s,c)
    testing.expect(t,strings.contains(string(pg.error[:pg.error_length]),"reloaded"))
    testing.expect(t,len(pg.graph.nodes)==0 && len(pg.graph.edges)==0)
    pg.function_length=copy(pg.function[:],"old")
    c.sampled=false
    c.id+=1
    profiler_graph_read(&s,c)
    testing.expect(t,pg.source==.Zones && pg.function_length==0 && pg.error_length==0)
    testing.expect(t,len(pg.graph.nodes)==5 && len(pg.graph.edges)==1)
}
