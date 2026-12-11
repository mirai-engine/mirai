package editor

import vmem "core:mem/virtual"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:editor/history"
import "mirai:host"
import "mirai:platform"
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
    Case :: struct {card:Profiler_Card,tab:Profiler_Tab,shown:Profiler_Sections,hidden:int}
    cases:=[]Case{
        {.Frame,.Cpu,{.Frame_Bar,.Main,.Workers,.Loads},1},
        {.Cpu,.Cpu,{.Frame_Bar,.Main},3},
        {.Gpu,.Gpu,{.Passes},0},
        {.Memory,.Counters,{.Gpu_Memory,.Process,.Allocations},2},
        {.Scene,.Counters,{.Scene,.Draw},3},
        {.Workers,.Cpu,{.Workers,.Allocations},3},
    }
    for c in cases {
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
    profiler_capture_show(p,&c,{instances=7})
    testing.expect(t,p.paused && p.capture==3 && profiler_kept(p)==3)
    testing.expect_value(t,p.selected,1)
    shown:=&p.shown
    testing.expect_value(t,shown.part_ms[PROFILER_PART_EDITOR],f32(22))
    testing.expect_value(t,shown.part_ms[PROFILER_PART_RENDER],f32(1))
    testing.expect_value(t,shown.pacing_ms,f32(2))
    testing.expect_value(t,shown.wait_ms,f32(0.5))
    testing.expect_value(t,shown.counters.instances,u32(7))
    testing.expect(t,shown.jobs==1 && shown.worker_ms==2 && shown.thread_ms[0]==2 && p.workers==1)
    a:=profiler_zone_index(p,"a",2,{})
    testing.expect(t,a>=0 && int(p.zones[a].part)==PROFILER_PART_EDITOR,"a zone belongs to the part it ran under")
    testing.expect_value(t,shown.zone_self[a],f32(20))
    // Each pass by its name, with the most a frame of it sent.
    shadows,tonemap:=profiler_pass_index(p,"shadows"),profiler_pass_index(p,"tonemap")
    testing.expect_value(t,p.pass_count,2)
    testing.expect_value(t,shown.pass_ms[shadows],f32(6))
    testing.expect_value(t,shown.pass_ms[tonemap],f32(0))
    testing.expect_value(t,p.passes[shadows].commands.indirect_draws,u32(9))
    testing.expect(t,p.passes[shadows].category==.Shadow && p.passes[tonemap].category==.Post)
    // The slow frame names what it took over the usual frame of the capture, as its reading does.
    testing.expect(t,p.cause==c.reading.cause && !p.notice.shown)
    testing.expect(t,p.cause.kind==.Zone && c.names[p.cause.name]=="a" && p.cause.outlier && p.cause.confirmed)
    testing.expect_value(t,p.cause.ms-p.cause.usual_ms,16.0)
    testing.expect_value(t,p.usual.zone_self[a],f32(4))
    profiler_select_capture_frame(p,&c,0)
    testing.expect_value(t,p.shown.pass_ms[tonemap],f32(1))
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
    history.edits_reset(&edits,edited_world(&s))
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
        sample.counters={texture_bytes=1<<30,geometry_bytes=1<<29,geometry_free=1<<20,page_slots=64,pages_resident=60,instances=20000,visible_instances=12345,render_width=1920,render_height=1080,shadow_maps=12}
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
    testing.expect_value(t,second.cpu_ms,f32(9))
    testing.expect(t,second.jobs==1 && second.worker_ms==2 && second.thread_ms[0]==2 && p.workers==1)
    a,inner:=profiler_zone_index(p,"a",2,{}),profiler_zone_index(p,"inner",3,{})
    testing.expect_value(t,p.zone_count,2)
    testing.expect_value(t,second.zone_total[a],f32(4))
    testing.expect_value(t,second.zone_self[a],f32(3))
    testing.expect_value(t,second.zone_self[inner],f32(1))
    testing.expect(t,int(p.zones[a].part)==PROFILER_PART_EDITOR && int(p.zones[inner].part)==PROFILER_PART_EDITOR)
    // A frame that began before the feed did is left out.
    p.partial=true
    profiler_main_zone(&s,{},zone_at("frame",7,0,0,23*MS,9*MS))
    testing.expect(t,profiler_kept(p)==2 && !p.partial)
}

@(test)
the_capture_inspector_and_rail_share_the_selected_frame_across_history_windows :: proc(t:^testing.T) {
    p:=new(Live_Profiler);defer free(p)
    g:Editor_Ui
    app:host.App
    s:=Session{gui=&g,app=&app,profiler=p}
    c:=&s.profiles.captures[0]
    c.id,c.state=41,.Done
    profiler_details_open(&s,c)
    testing.expect_value(t,g.modal,Modal.None)
    frames:[PROFILER_HISTORY*3]Profile_Frame_Record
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
    profiler_details_open(&s,profile_find(&s,0))
    testing.expect_value(t,g.modal,Modal.Profile_Capture)
    testing.expect(t,p.capture==41 && p.details.shown==41 && p.details.frame==1)
    testing.expect(t,p.shown.number==1 && p.shown.thread_ms[0]==1)
    profiler_select_capture_frame(p,c,len(frames)-1)
    testing.expect(t,p.shown.number==len(frames)-1 && p.shown.thread_ms[1]==2)
    profiler_details_open(&s,c)
    testing.expect_value(t,p.details.frame,len(frames)-1)
    profiler_select_capture_frame(p,c,0)
    testing.expect_value(t,p.shown.number,u32(0))
    testing.expect_value(t,profiler_frames(p),int(PROFILER_HISTORY))
    p.frames=1
    testing.expect_value(t,profiler_frames(p),2)
    p.frames=host.PROFILE_FRAMES_MAX+1
    testing.expect_value(t,profiler_frames(p),int(host.PROFILE_FRAMES_MAX))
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
        profiler_capture_show(p,&c,{})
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
