package editor

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "mirai:core"
import "mirai:editor/kit"
import "mirai:host"
import "mirai:platform"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:std/base"
import "mirai:std/jobs"
import "mirai:ui"

// The Profiler tab of the left panel: the frame as it runs. A history of the
// last frames, six cards with what a frame took and held, and under them what
// the GPU passes, the zones of the main thread and the counters of the
// renderer say of the frame shown. Live it reads the zones and the GPU passes
// the host keeps on while asked (host.profile_request), paused it shows one
// frame of the history, and a capture of the profile.* methods, the one Record
// makes or any Captures lists, shows frozen on one of its frames, with what
// the capture says and the timeline of that frame (profiler_timeline.odin).
// Shown, it takes a frame a frame; hidden, nothing.

PROFILER_HISTORY :: 120 // frames of the history, and those Record asks for
PROFILER_PASSES :: 96   // GPU passes by name; the last one takes those past them
PROFILER_ZONES :: 128   // zones of the main thread by name; those past them count in their part alone
PROFILER_WORKERS :: 16  // threads of the job system with a row of their own
PROFILER_THREADS :: 64  // rings read
PROFILER_NAME :: 40     // bytes kept of the name of a zone
PROFILER_FUNCTIONS :: 12 // functions of a sampled capture listed
PROFILER_FUNCTION_NAME :: PROFILE_FUNCTION_NAME // bytes of the name of a function: whole, as profile.instructions takes it
PROFILER_INSTRUCTIONS :: 16 // the hottest instructions of the function opened, in the order of its code
PROFILER_FILTER :: 64   // bytes of the filter of the zones and the passes
PROFILER_MEMORY_EVERY :: 15 // frames between two samples of the memory, which ask the system and the driver
PROFILER_TEXT_SECONDS :: f64(0.125) // between two changes of the numbers shown live, so that they can be read
PROFILER_SMOOTH :: f32(0.1)   // what each new frame weighs in the numbers shown live
PROFILER_NOTICE_MS :: f32(PROFILE_CAUSE_MS) // the least a zone or a pass takes over its usual time to be named
PROFILER_LOAD_TEXT :: 1536    // bytes of the notes of a load, a line each
PROFILER_ROW :: f32(24)       // of a row of the breakdown
PROFILER_GRAPH :: f32(28)     // of the graph of a card
PROFILER_STRIP :: f32(58)     // of the history
PROFILER_OVERVIEW :: f32(18)  // of the strip of a capture longer than the history

Profiler_Card :: enum u8 {None,Frame,Cpu,Gpu,Memory,Scene,Workers}
Profiler_Tab :: enum u8 {Gpu,Cpu,Counters}
Profiler_Budget :: enum u8 {Fps_60,Fps_120}
PROFILER_BUDGET_MS :: [Profiler_Budget]f32{.Fps_60=1000.0/60,.Fps_120=1000.0/120}
PROFILER_BUDGET_NAMES :: [Profiler_Budget]string{.Fps_60="60 fps · 16.7 ms",.Fps_120="120 fps · 8.3 ms"}
PROFILER_BUDGET_SHORT :: [Profiler_Budget]string{.Fps_60="16.7 ms",.Fps_120="8.3 ms"}

// The sections of the breakdown, each in one tab but Allocations, which the
// zones and the counters both show, and Timeline, which the passes and the
// zones do. Timeline, Graph and Capture_Memory are of a capture alone.
Profiler_Section :: enum u8 {Timeline,Passes,Frame_Bar,Main,Graph,Workers,Allocations,Gpu_Memory,Process,Capture_Memory,Scene,Draw,Loads}
Profiler_Sections :: bit_set[Profiler_Section;u16]
PROFILER_TAB_SECTIONS :: [Profiler_Tab]Profiler_Sections{.Gpu={.Timeline,.Passes},.Cpu={.Frame_Bar,.Timeline,.Main,.Graph,.Workers,.Allocations,.Loads},.Counters={.Gpu_Memory,.Process,.Capture_Memory,.Scene,.Draw,.Allocations}}
PROFILER_CAPTURE_SECTIONS :: Profiler_Sections{.Timeline,.Graph,.Capture_Memory}
PROFILER_TAB_NAMES :: [Profiler_Tab]string{.Gpu="GPU Passes",.Cpu="CPU Zones",.Counters="Memory & Counters"}

// What a card brings into view when it is chosen: its tab and the sections of it that are about the card.
Profiler_Focus :: struct {tab:Profiler_Tab,sections:Profiler_Sections}
PROFILER_FOCUS :: [Profiler_Card]Profiler_Focus{
    .None={},
    .Frame={.Cpu,{.Frame_Bar,.Timeline,.Main,.Workers,.Loads}},
    .Cpu={.Cpu,{.Frame_Bar,.Timeline,.Main,.Graph}},
    .Gpu={.Gpu,{.Timeline,.Passes}},
    .Memory={.Counters,{.Gpu_Memory,.Process,.Capture_Memory,.Allocations}},
    .Scene={.Counters,{.Scene,.Draw}},
    .Workers={.Cpu,{.Timeline,.Workers,.Allocations}},
}
PROFILER_CARD_NAMES :: [Profiler_Card]string{.None="",.Frame="Frame",.Cpu="CPU",.Gpu="GPU",.Memory="Memory",.Scene="Scene",.Workers="Workers"}

Profiler_Menu :: enum u8 {Zone,Pass,Part,Function}

// What a click on its title folds: a folded one takes its title alone.
Profiler_Fold :: enum u8 {Capture,Frame,Timeline}

// What the GPU passes are grouped by, from their names. Other takes every
// pass no rule names: one a plugin adds tomorrow shows there.
Profiler_Category :: enum u8 {Shadow,Visibility,Direct,Contact,Probes,Subsurface,Foliage,Volumes,Antialias,Post,Other}
PROFILER_CATEGORY_NAMES :: [Profiler_Category]string{
    .Shadow="Shadow Atlas",.Visibility="G-Buffer / Visibility",.Direct="Direct Light",.Contact="Contact Occlusion",.Probes="DDGI Probes",
    .Subsurface="Subsurface",.Foliage="Foliage Micro",.Volumes="Fog / Water",.Antialias="TAA / FSR",.Post="Post / UI",.Other="Other",
}
// They tell the categories apart beside their names, and say nothing by themselves.
PROFILER_CATEGORY_COLORS :: [Profiler_Category]ui.Color{
    .Shadow={148,124,236,255},.Visibility={90,140,240,255},.Direct={255,214,120,255},.Contact={236,150,96,255},.Probes={110,210,200,255},
    .Subsurface={238,128,160,255},.Foliage={122,204,120,255},.Volumes={96,188,236,255},.Antialias={175,165,230,255},.Post={184,184,194,255},.Other={126,126,138,255},
}

@(private)
profiler_category :: proc(name:string) -> Profiler_Category {
    Rule :: struct {prefix:string,category:Profiler_Category}
    rules:=[?]Rule{
        {"shadow",.Shadow},{"cull",.Visibility},{"visib",.Visibility},{"depth pyramid",.Visibility},{"resolve",.Visibility},
        {"light ",.Direct},{"direct",.Direct},{"contact",.Contact},{"occlusion",.Contact},{"ddgi",.Probes},{"subsurface",.Subsurface},
        {"foliage micro",.Foliage},{"fog",.Volumes},{"water",.Volumes},{"taa",.Antialias},{"fsr",.Antialias},
        {"exposure",.Post},{"lens",.Post},{"tonemap",.Post},{"postprocess",.Post},{"ui",.Post},{"display",.Post},{"composite",.Post},{"highlight",.Post},{"overlays",.Post},
    }
    for rule in rules {if strings.has_prefix(name,rule.prefix) {return rule.category}}
    return .Other
}

// The parts of the frame the cards and the frame bar name.
@(private) PROFILER_PART_PLATFORM :: 0
@(private) PROFILER_PART_WATCH :: 1
@(private) PROFILER_PART_GAME :: 2
@(private) PROFILER_PART_EDITOR :: 3
@(private) PROFILER_PART_RENDER :: 5
@(private) PROFILER_PART_PACING :: 6
#assert(PROFILE_PARTS[PROFILER_PART_PLATFORM]=="platform" && PROFILE_PARTS[PROFILER_PART_WATCH]=="watch" && PROFILE_PARTS[PROFILER_PART_GAME]=="game")
#assert(PROFILE_PARTS[PROFILER_PART_EDITOR]=="editor" && PROFILE_PARTS[PROFILER_PART_RENDER]=="render" && PROFILE_PARTS[PROFILER_PART_PACING]=="pacing")

// The times of a frame, in ms but fps: every field an f32, so that they are
// smoothed and their medians taken as one array.
Profiler_Times :: struct {
    frame_ms,cpu_ms,gpu_ms:f32,
    wait_ms:f32,   // of the main thread for a frame slot of the GPU and an image of the display, inside render
    image_ms:f32,  // of wait_ms, what the image took
    pacing_ms:f32,
    prepare_ms,record_ms,end_ms:f32, // of the renderer, inside render
    worker_ms,job_wait_ms:f32,
    fps:f32,
    part_ms:[len(PROFILE_PARTS)]f32,    // in PROFILE_PARTS order
    part_wait_ms:[len(PROFILE_PARTS)]f32, // of part_ms, what the main thread waited for a job counter
    thread_ms:[PROFILER_WORKERS]f32,    // by ring, the first worker at 0
    thread_wait_ms:[PROFILER_WORKERS]f32,
    pass_ms:[PROFILER_PASSES]f32,       // by row of Live_Profiler.passes
    zone_self,zone_total:[PROFILER_ZONES]f32, // by row of Live_Profiler.zones
}
@(private) PROFILER_TIMES :: size_of(Profiler_Times)/size_of(f32)
#assert(size_of(Profiler_Times)%size_of(f32)==0)

// What the renderer and the world held in a frame.
Profiler_Counters :: struct {
    texture_bytes,geometry_bytes,geometry_free,geometry_free_largest,ray_bytes,view_target_bytes,transient_bytes,transient_ring_bytes:u64,
    textures,textures_pending,textures_reduced:u32,
    level_bytes,level_memory:u64,
    host_memory:int,
    entities:int,
    instances,visible_instances,culled_instances,occluded_instances,visible_clusters,lights,probes,probes_traced:u32,
    visible:[gpu.Draw_Kind]gpu.Visible_Kind,
    rastered:[gpu.Draw_Kind]u32,
    commands:rhi.Pass_Commands,
    shadow_maps,shadow_triangles:u32,
    render_width,render_height:u32,
}

// One frame as the panel shows it.
Profiler_Sample :: struct {
    number:u32, // of the frame as its zones count it; of a capture, its place in it
    using times:Profiler_Times,
    jobs:int,
    memory:host.Profile_Memory,
    counters:Profiler_Counters,
    counted,gpu_measured:bool, // readbacks of a recorded frame
    allocations,allocated_bytes:u64,
}

Profiler_Function :: struct {
    name:[PROFILER_FUNCTION_NAME]u8,
    length:u16,
    cut:bool, // its name was longer than name: it is shown cut, and cannot be opened by it
    place:[PROFILER_NAME]u8, // file:line
    place_length:u8,
    self,inclusive:int,
    self_ms:f32,
}

PROFILER_RELATIVES :: 3 // callers, and callees, of the function open shown

// A caller or a callee of the function open, as profile.samples gives them.
Profiler_Relative :: struct {
    name:[PROFILER_NAME]u8,
    length:u8,
    callee:bool,
    samples:int,
    share:f32,
}

// An instruction of the function opened in Functions, as profile.instructions gives it.
Profiler_Instruction :: struct {
    text:[64]u8,
    length:u8,
    piece,offset,line:int,
    samples:int,
}

Profiler_Zone :: struct {
    name:[PROFILER_NAME]u8,
    length:u8,
    hash:u32,
    depth:u8,
    part:i8, // of PROFILE_PARTS it ran under; -1: none of them
    owner:Profile_Owner,
    plugin:[24]u8,
    plugin_length:u8,
    place:[PROFILER_NAME]u8, // file:line of the loop function it measures; the end when it is long
    place_length:u8,
}

Profiler_Pass :: struct {
    name:[host.PROFILE_PASS_NAME_BYTES]u8,
    length:u8,
    category:Profiler_Category,
    commands:rhi.Pass_Commands, // of the last frame that ran it; of a capture, of the frame shown
}

// What the other threads did in a frame, until the main thread closes it.
@(private)
Profiler_Work :: struct {number:u32,used:bool,ms:f32,jobs:int,thread_ms,thread_wait_ms:[PROFILER_WORKERS]f32}

// The row of the breakdown a frozen frame of the live history took most over
// its usual time in. A capture says it in its reading (Profile_Cause).
Profiler_Notice :: struct {shown,pass:bool,index:int,over_ms,usual_ms:f32}

// The last load of a kind as the panel shows it: what profile.load answers of
// it, read again when the load changes and a few times a second while it loads.
Profiler_Load :: struct {
    id:u64,
    state:host.Load_State,
    at:f64, // ui time it was read
    reading:Profile_Load_Reading,
    text:[PROFILER_LOAD_TEXT]u8, // its notes, a line each
    length:int,
    hidden:int, // notes that did not fit
}

// A capture longer than the history, whole: the slowest frame of each of the
// stretches it splits into, as many as the history has frames.
Profiler_Overview :: struct {
    frames:int, // of the capture; 0: the history holds all of it
    index:[PROFILER_HISTORY]i32,
    ms:[PROFILER_HISTORY]f32,
}

@(storage)
Live_Profiler :: struct {
    frames:f64, // requested recording length, zero for the history length
    timing_only:bool,
    stacks:bool, // Record samples the stacks of the threads too (profile.capture samples:true)
    paused:bool,
    selected:int,       // paused: the frame shown, of those kept, the oldest at 0
    capture:int,        // id of the Profile_Capture shown frozen; 0: the live history
    recording:int,      // id of the capture Record started and waits for; 0: none
    focus:Profiler_Card,
    focus_all:bool,     // the sections the focus hides are shown anyway
    scroll:[2]f32,
    budget_ms:f32,      // of the Layout, for what draws
    width:f32,          // of what the panel lists, for the titles that cut their text to it
    samples:[PROFILER_HISTORY]Profiler_Sample, // a ring, the newest at (count-1)%PROFILER_HISTORY
    count:int,
    smooth:Profiler_Times, // live: the frames as they came, smoothed
    shown:Profiler_Sample, // what the numbers say: live the smoothed times, paused the frame selected
    shown_at:f64,          // ui time shown last changed
    usual:Profiler_Times,  // the median of the history when it froze
    p95_ms,peak_ms:f32,    // of the frames kept, when shown last changed
    notice:Profiler_Notice,
    passes:[PROFILER_PASSES]Profiler_Pass,
    pass_count:int,
    zones:[PROFILER_ZONES]Profiler_Zone,
    zone_count:int,
    zone_seen:[PROFILER_ZONES]bool, // it ended since the last part did: that part is its own
    // Of the capture shown when it sampled stacks: its functions as profile.samples gives them, read once.
    functions_capture:int,
    functions_thread:Profiler_Thread,       // what Functions lists: the samples of these threads
    functions_thread_read:Profiler_Thread,  // and those the rows were read for
    functions_zone:[PROFILER_NAME]u8,       // only the samples inside this zone (profile.samples zone); empty: all
    functions_zone_length:int,
    functions_read_key:u64,                 // of the zone and the names ignored the rows were read for
    functions:[PROFILER_FUNCTIONS]Profiler_Function,
    function_count:int,
    function_samples:int,
    function_open:int, // 1 + the row whose instructions are shown under it; 0: none
    // Of the function open: read once it opens.
    instructions_of:int, // function_open they were read for; 0: not read
    instructions:[PROFILER_INSTRUCTIONS]Profiler_Instruction,
    instruction_count:int,
    instruction_samples,instruction_outside,instruction_pieces:int,
    instruction_error:[128]u8,
    instruction_error_length:u8,
    // Of the function open too: who calls it and what it calls (profile.samples function).
    relatives:[2*PROFILER_RELATIVES]Profiler_Relative,
    relative_count:int,
    function_lost:int,
    function_stopped_us:f32,
    functions_error:[192]u8, // why profile.samples gave none
    functions_error_length:u8,
    part_open:[len(PROFILE_PARTS)+1]bool, // the last one: the zones under no part
    category_open:bit_set[Profiler_Category;u16],
    filter:[PROFILER_FILTER]u8, // the zones and passes listed are those whose names hold it, their parts and categories open
    filter_length:int,
    menu:Profiler_Menu, // the kind of row a right click opened the menu of
    menu_index:int,     // of passes, zones or PROFILE_PARTS
    // Of the frame shown, what Profiles.ignored leaves out: read each time the panel builds.
    zone_ignored:[PROFILER_ZONES]bool,
    part_ignored:[len(PROFILE_PARTS)]bool,
    whole_ms:f32, // the frame less the own time of what is ignored: what shares divide
    workers:int,          // threads that ran jobs in the frames kept
    // The live feed.
    cursors:[PROFILER_THREADS]u64, // of host.profile_read, one per ring
    child_ns:[PROFILE_DEPTH_MAX]i64, // of the main thread: what the zones inside an open one took, by depth
    wait_open_ms:f32,              // of the main thread for job counters since a part ended: of the part that ends next
    begin_row:int,
    begin_self_ms:f32, // self of the last submission before deducting its wait
    building:Profiler_Sample,      // the frame the main thread has not closed yet
    partial:bool,                  // it began before the feed did: it is left out
    work:[2]Profiler_Work,
    fed:u64,                       // host frames, plus one, when it was fed last; 0: never
    last_end_ns:i64,
    last_number:u32,
    memory:host.Profile_Memory,
    memory_age:int,
    // Of the reading of the capture shown, what depends on the frame shown and
    // on the budget: read again when the capture, the frame or the budget changes.
    read_capture,read_frame:int,
    read_budget:f32,
    over:base.Profile_Over,
    split:Profile_Split,
    cause:Profile_Cause,
    gpu_mean_ms:f32, // of the capture shown, over the frames whose GPU times came back
    capture_memory:Api_Profile_Memory, // of the capture shown, when it sampled the memory
    loads:[host.Load_Kind]Profiler_Load,
    expanded:bit_set[Profiler_Fold;u8],
    overview:Profiler_Overview,
    timeline:Profiler_Timeline,
}

// ---------------------------------------------------------------- the frames kept

@(private)
profiler_kept :: proc "contextless" (p:^Live_Profiler) -> int {return min(p.count,PROFILER_HISTORY)}

// The frame i of those kept, the oldest at 0.
@(private)
profiler_sample_at :: proc "contextless" (p:^Live_Profiler,i:int) -> ^Profiler_Sample {
    kept:=profiler_kept(p)
    return &p.samples[(p.count-kept+clamp(i,0,max(kept-1,0)))%PROFILER_HISTORY]
}

@(private)
profiler_times_values :: proc "contextless" (t:^Profiler_Times) -> []f32 {return ([^]f32)(t)[:PROFILER_TIMES]}

profiler_push :: proc(p:^Live_Profiler,sample:^Profiler_Sample) {
    p.samples[p.count%PROFILER_HISTORY]=sample^
    if p.count==0 {
        p.smooth=sample.times
    } else {
        to:=profiler_times_values(&sample.times)
        for &value,i in profiler_times_values(&p.smooth) {value+=(to[i]-value)*PROFILER_SMOOTH}
    }
    p.count+=1
}

// Forgets the frames and the names of their zones and passes.
@(private)
profiler_reset :: proc(p:^Live_Profiler) {
    p.count,p.selected,p.capture,p.pass_count,p.zone_count,p.workers=0,0,0,0,0,0
    p.zone_seen,p.notice,p.shown,p.shown_at={},{},{},0
    p.fed,p.read_capture,p.overview.frames,p.timeline.capture=0,0,0,0
}

// A frame as the analysis of the captures reads one: what bounds it and its
// time of work are said by the same rule for both.
@(private)
profiler_record :: proc "contextless" (sample:^Profiler_Sample) -> Profile_Frame_Record {
    return {ns=i64(f64(sample.frame_ms)*1e6),pacing_ns=i64(f64(sample.pacing_ms)*1e6),job_wait_ns=i64(f64(sample.job_wait_ms)*1e6),wait_ms=sample.wait_ms}
}

profiler_bound :: proc(sample:^Profiler_Sample) -> Profile_Bound {return profile_frame_bound(profiler_record(sample))}

// The median of every time over the frames kept: what a frame usually takes.
@(private)
profiler_usual :: proc(p:^Live_Profiler) {
    kept:=profiler_kept(p)
    p.usual={}
    if kept==0 {return}
    usual:=profiler_times_values(&p.usual)
    values:[PROFILER_HISTORY]f32
    for field in 0..<PROFILER_TIMES {
        any:=false
        for i in 0..<kept {
            values[i]=profiler_times_values(&profiler_sample_at(p,i).times)[field]
            any||=values[i]!=0
        }
        if !any {continue}
        slice.sort(values[:kept])
        usual[field]=values[kept/2]
    }
}

// The 95th percentile and the most of the frame times kept.
@(private)
profiler_spread :: proc(p:^Live_Profiler) {
    kept:=profiler_kept(p)
    p.p95_ms,p.peak_ms=0,0
    if kept==0 {return}
    values:[PROFILER_HISTORY]f32
    for i in 0..<kept {values[i]=profiler_sample_at(p,i).frame_ms}
    slice.sort(values[:kept])
    p.p95_ms,p.peak_ms=values[clamp(int(math.ceil(0.95*f32(kept)))-1,0,kept-1)],values[kept-1]
}

// What the frame shown took most over its usual time in, among the GPU passes
// and the zones of the main thread, when it is over the budget.
@(private)
profiler_notice_find :: proc(p:^Live_Profiler) {
    p.notice={}
    if !p.paused || p.capture!=0 || profiler_kept(p)==0 || p.shown.frame_ms<=p.budget_ms {return}
    best:=PROFILER_NOTICE_MS
    for i in 0..<p.pass_count {
        if over:=p.shown.pass_ms[i]-p.usual.pass_ms[i];over>best {best=over;p.notice={true,true,i,over,p.usual.pass_ms[i]}}
    }
    for i in 0..<p.zone_count {
        if over:=p.shown.zone_self[i]-p.usual.zone_self[i];over>best {best=over;p.notice={true,false,i,over,p.usual.zone_self[i]}}
    }
}

// Live again, or frozen on the newest frame. Going live from a capture starts the history over.
profiler_live_set :: proc(p:^Live_Profiler,live:bool) {
    if live {
        if p.capture!=0 {profiler_reset(p)}
        p.paused,p.notice=false,{}
        return
    }
    if p.paused {return}
    p.paused=true
    p.selected=max(profiler_kept(p)-1,0)
    profiler_usual(p)
    profiler_spread(p)
    profiler_select(p,p.selected)
}

// Freezes on a frame of those kept.
profiler_select :: proc(p:^Live_Profiler,index:int) {
    if !p.paused {profiler_live_set(p,false)}
    kept:=profiler_kept(p)
    p.selected=clamp(index,0,max(kept-1,0))
    if kept>0 {p.shown=profiler_sample_at(p,p.selected)^}
    profiler_notice_find(p)
}

// The frame of the history under a point of its strip, of those kept.
@(private)
profiler_history_index :: proc "contextless" (p:^Live_Profiler,rect:ui.Rect,x:f32) -> int {
    kept:=profiler_kept(p)
    inner:=ui.rect_inset(rect,3)
    if kept==0 || inner.w<=0 {return 0}
    slot:=int(math.floor((x-inner.x)/inner.w*PROFILER_HISTORY))
    return clamp(slot-(PROFILER_HISTORY-kept),0,kept-1)
}

// A card chosen: its tab and its sections come into view; chosen again, all of them.
profiler_focus_set :: proc(s:^Session,card:Profiler_Card) {
    p:=s.profiler
    p.focus,p.focus_all=card,false
    focus:=PROFILER_FOCUS
    if card!=.None {s.gui.layout.profiler_tab=focus[card].tab}
}

// A tab chosen: one the focus is not of clears the focus.
profiler_tab_set :: proc(s:^Session,tab:Profiler_Tab) {
    p:=s.profiler
    s.gui.layout.profiler_tab=tab
    focus:=PROFILER_FOCUS
    if p.focus!=.None && focus[p.focus].tab!=tab {p.focus,p.focus_all=.None,false}
}

// The sections the breakdown shows, of those of its tab.
@(private)
profiler_sections :: proc(p:^Live_Profiler,tab:Profiler_Tab,sampled:=true) -> (shown:Profiler_Sections,hidden:int) {
    tabs:=PROFILER_TAB_SECTIONS
    focus:=PROFILER_FOCUS
    shown=tabs[tab]
    if p.capture==0 {shown-=PROFILER_CAPTURE_SECTIONS} else {
        if !sampled {shown-={.Gpu_Memory,.Process}}
        if !p.shown.counted {shown-={.Scene}}
        if !p.shown.gpu_measured {shown-={.Draw}}
    }
    if p.focus==.None || focus[p.focus].tab!=tab {return}
    for section in shown-focus[p.focus].sections {hidden+=1}
    if !p.focus_all {shown&=focus[p.focus].sections}
    return
}

// ---------------------------------------------------------------- names

@(private)
profiler_hash :: proc "contextless" (name:string) -> (h:u32) {
    h=2166136261
    for i in 0..<len(name) {h=(h~u32(name[i]))*16777619}
    return
}

@(private)
profiler_zone_name :: proc "contextless" (z:^Profiler_Zone) -> string {return string(z.name[:z.length])}

@(private)
profiler_pass_name :: proc "contextless" (pass:^Profiler_Pass) -> string {return string(pass.name[:pass.length])}

// file:line in at most size bytes: the end that fits, from a folder on, so the file and its line stay.
@(private)
profiler_place_text :: proc(file:string,line,size:int) -> string {
    place:=fmt.tprintf("%s:%d",file,line)
    if len(place)<=size {return place}
    cut:=len(place)-(size-3)
    for cut<len(place) && place[cut-1]!='/' && place[cut-1]!='\\' {cut+=1}
    return fmt.tprintf("...%s",place[cut:])
}

// The row of a zone of the main thread by its name, made the first time it is seen; -1 when no row is left.
@(private)
profiler_zone_index :: proc(p:^Live_Profiler,name:string,depth:int,owner:Profile_Zone_Owner) -> int {
    name:=name[:min(len(name),PROFILER_NAME)]
    hash:=profiler_hash(name)
    for &zone,i in p.zones[:p.zone_count] {
        if zone.hash==hash && profiler_zone_name(&zone)==name {
            zone.depth=min(zone.depth,u8(min(depth,255)))
            return i
        }
    }
    if p.zone_count>=PROFILER_ZONES {return -1}
    zone:=&p.zones[p.zone_count]
    zone^={hash=hash,depth=u8(min(depth,255)),part=-1,owner=owner.owner}
    zone.length=u8(copy(zone.name[:],name))
    zone.plugin_length=u8(copy(zone.plugin[:],owner.plugin))
    if owner.file!="" {zone.place_length=u8(copy(zone.place[:],profiler_place_text(owner.file,owner.line,len(zone.place))))}
    p.zone_count+=1
    return p.zone_count-1
}

// The row of a GPU pass by its name; the last one takes those past the capacity.
@(private)
profiler_pass_index :: proc(p:^Live_Profiler,name:string) -> int {
    name:=name[:min(len(name),host.PROFILE_PASS_NAME_BYTES)]
    for &pass,i in p.passes[:p.pass_count] {
        if profiler_pass_name(&pass)==name {return i}
    }
    if p.pass_count>=PROFILER_PASSES {return PROFILER_PASSES-1}
    pass:=&p.passes[p.pass_count]
    pass^={}
    pass.length=u8(copy(pass.name[:],"other" if p.pass_count==PROFILER_PASSES-1 else name))
    pass.category=profiler_category(profiler_pass_name(pass))
    p.pass_count+=1
    return p.pass_count-1
}

@(private)
profiler_part :: proc "contextless" (name:string) -> int {
    parts:=PROFILE_PARTS
    for part,i in parts {if part==name {return i}}
    return -1
}

// ---------------------------------------------------------------- the live feed

@(private)
profiler_counters_read :: proc(c:^Profiler_Counters,stats:^gpu.Stats) {
    c.texture_bytes,c.geometry_bytes,c.geometry_free,c.geometry_free_largest=stats.texture_bytes,stats.geometry_bytes,stats.geometry_free,stats.geometry_free_largest
    c.ray_bytes,c.view_target_bytes,c.transient_bytes,c.transient_ring_bytes=stats.ray_bytes,stats.view_target_bytes,stats.transient_bytes,stats.transient_ring_bytes
    c.textures,c.textures_pending,c.textures_reduced=stats.textures,stats.textures_pending,stats.textures_reduced
    c.level_bytes,c.level_memory=stats.level_bytes,stats.level_memory
    c.host_memory=stats.host_memory
    c.instances,c.visible_instances,c.culled_instances,c.occluded_instances=stats.instances,stats.visible_instances,stats.culled_instances,stats.occluded_instances
    c.visible_clusters,c.lights,c.probes,c.probes_traced=stats.visible_clusters,stats.lights,stats.probes,stats.probes_traced
    c.visible,c.rastered,c.commands=stats.visible_kinds,stats.rastered_triangles,stats.commands
    c.shadow_maps,c.shadow_triangles=stats.shadow.maps,stats.shadow.triangles
    c.render_width,c.render_height=stats.render_width,stats.render_height
}

// What the zones of a frame do not carry: the times of the renderer, the GPU
// passes that came back last, the memory and the counters.
@(private)
profiler_sample_finish :: proc(s:^Session,w:core.World_Ref,sample:^Profiler_Sample) {
    p,app:=s.profiler,s.app
    sample.fps=app.stats.fps
    sample.allocations,sample.allocated_bytes=app.stats.allocations,app.stats.allocated_bytes
    sample.memory=p.memory
    if w.data!=nil {sample.counters.entities=core.world_entities(w).alive}
    if r:=app.renderer;r!=nil {
        stats:=gpu.renderer_stats(r)
        sample.wait_ms,sample.prepare_ms,sample.record_ms,sample.end_ms=rhi.waits_ms(stats.waits),stats.cpu_prepare_ms,stats.cpu_record_ms,stats.cpu_end_ms
        sample.image_ms=f32(f64(stats.waits.image_ns)/1e6)
        if p.begin_self_ms>0 {sample.zone_self[p.begin_row]-=min(p.begin_self_ms,sample.wait_ms)}
        sample.gpu_ms=stats.gpu_ms
        profiler_counters_read(&sample.counters,stats)
    }
    if passes,gpu_ms,serial:=host.profile_live_passes(app);serial!=0 {
        sample.gpu_ms=gpu_ms
        for &pass in passes {
            at:=profiler_pass_index(p,host.profile_live_pass_name(&pass))
            sample.pass_ms[at]+=pass.ms
            p.passes[at].commands=pass.commands
        }
    }
    sample.pacing_ms=sample.part_ms[PROFILER_PART_PACING]
    sample.cpu_ms=f32(profile_frame_cpu_ms(profiler_record(sample)))
}

// A job a worker finished, in the frame it ended in.
@(private)
profiler_work_zone :: proc(p:^Live_Profiler,zone:base.Profile_Zone) {
    waiting:=zone.name==jobs.WAIT_ZONE
    if zone.depth!=0 && !waiting || zone.thread==0 {return}
    work:^Profiler_Work
    for &slot in p.work {
        if slot.used && slot.number==zone.frame {work=&slot}
    }
    if work==nil {
        // The slot that is free, or that of the older frame.
        work=&p.work[0]
        if work.used && (!p.work[1].used || p.work[1].number<work.number) {work=&p.work[1]}
        work^={number=zone.frame,used=true}
    }
    ms:=f32(f64(zone.duration)/1e6)
    if waiting {
        if thread:=int(zone.thread)-1;thread<PROFILER_WORKERS {work.thread_wait_ms[thread]+=ms}
        ms=-ms if zone.depth>0 else 0
    } else {work.jobs+=1}
    work.ms+=ms
    if thread:=int(zone.thread)-1;thread<PROFILER_WORKERS {work.thread_ms[thread]+=ms}
    p.workers=max(p.workers,min(int(zone.thread),PROFILER_WORKERS))
}

// A zone the main thread finished: zones end inner first, so what the ones
// inside it took is known when it does, and the zone of the frame ends last.
@(private)
profiler_main_zone :: proc(s:^Session,w:core.World_Ref,zone:base.Profile_Zone) {
    p:=s.profiler
    depth:=min(int(zone.depth),PROFILE_DEPTH_MAX-2)
    self:=max(zone.duration-p.child_ns[depth+1],0)
    p.child_ns[depth+1]=0
    p.child_ns[depth]+=zone.duration
    if zone.depth==0 {
        if zone.name=="frame" {profiler_frame_close(s,w,zone)}
        return
    }
    b:=&p.building
    ms:=f32(f64(zone.duration)/1e6)
    if zone.name==jobs.WAIT_ZONE {
        self=0
        b.job_wait_ms+=ms
        if zone.depth>1 {p.wait_open_ms+=ms}
    }
    if part:=profiler_part(zone.name) if zone.depth==1 else -1;part>=0 {
        b.part_ms[part]+=ms
        b.part_wait_ms[part]+=p.wait_open_ms
        p.wait_open_ms=0
        for &seen,i in p.zone_seen[:p.zone_count] {
            if seen {p.zones[i].part,seen=i8(part),false}
        }
        return
    }
    steps:=s.app.info.steps if s.app.info!=nil else nil
    at:=profiler_zone_index(p,zone.name,depth,profile_zone_owner(steps,zone.name) if p.zone_count<PROFILER_ZONES else {})
    if at<0 {return}
    b.zone_total[at]+=ms
    own:=f32(f64(self)/1e6)
    b.zone_self[at]+=own
    if zone.name=="frame begin" {p.begin_row,p.begin_self_ms=at,own}
    p.zone_seen[at]=zone.depth>1
}

@(private)
profiler_frame_close :: proc(s:^Session,w:core.World_Ref,zone:base.Profile_Zone) {
    p:=s.profiler
    b:=&p.building
    defer b^={}
    defer p.begin_self_ms=0
    p.child_ns,p.wait_open_ms={},0
    end:=zone.start+zone.duration
    contiguous:=p.last_end_ns>0 && zone.frame==p.last_number+1
    last_end:=p.last_end_ns
    p.last_end_ns,p.last_number=end,zone.frame
    if p.partial {
        p.partial=false
        return
    }
    b.number=zone.frame
    // As whoever plays sees it: with what ran since the frame before ended.
    b.frame_ms=f32(f64(end-last_end if contiguous else zone.duration)/1e6)
    for &work in p.work {
        if !work.used || work.number!=zone.frame {continue}
        b.worker_ms,b.jobs,b.thread_ms=max(work.ms,0),work.jobs,work.thread_ms
        b.thread_wait_ms=work.thread_wait_ms
        for &ms in b.thread_ms {ms=max(ms,0)}
        work={}
    }
    profiler_sample_finish(s,w,b)
    profiler_push(p,b)
}

// Takes the frames that ended since it was last fed: once a frame while the
// panel shows live. The zones of a frame are whole once its own zone ended,
// on every thread, and each becomes a frame of the history then. Without
// zones (a build without them, no memory for their rings) a frame is what the
// application measured of its last one.
@(private)
profiler_feed :: proc(s:^Session,w:core.World_Ref) {
    p,app:=s.profiler,s.app
    profiler_record_poll(s)
    if p.paused {
        p.fed=0
        return
    }
    // An application that owns no allocator reserves no rings.
    zones:=base.PROFILE_COMPILED && app.allocator.procedure!=nil && host.profile_request(app)
    frame:=app.stats.frames+1
    resumed:=p.fed+1!=frame
    p.fed=frame
    if p.memory_age==0 {p.memory=host.profile_memory_sample(app)}
    p.memory_age=(p.memory_age+1)%PROFILER_MEMORY_EVERY
    if !zones {
        if resumed && p.count>0 && app.stats.frames==0 {return}
        sample:=&p.building
        sample^={number=u32(app.stats.frames)}
        sample.frame_ms=app.stats.frame_ms
        sample.part_ms[PROFILER_PART_PLATFORM],sample.part_ms[PROFILER_PART_WATCH]=app.stats.platform_ms,app.stats.watch_ms
        sample.part_ms[PROFILER_PART_GAME],sample.part_ms[PROFILER_PART_EDITOR],sample.part_ms[PROFILER_PART_RENDER]=app.stats.game_ms,app.stats.editor_ms,app.stats.render_ms
        profiler_sample_finish(s,w,sample)
        profiler_push(p,sample)
        return
    }
    threads:=min(host.profile_threads(app),PROFILER_THREADS)
    if resumed {
        // What the rings hold began before the feed: it starts at the next whole frame.
        for thread in 0..<threads {_,p.cursors[thread],_=host.profile_read(app,thread,max(u64),nil)}
        p.partial,p.building,p.work,p.child_ns,p.wait_open_ms,p.last_end_ns=true,{},{},{},0,0
        return
    }
    // The other threads first: their jobs of a frame are in when the main thread closes it.
    for thread:=threads-1;thread>=0;thread-=1 {
        _,written,_:=host.profile_read(app,thread,max(u64),nil)
        pending:=int(min(written-min(written,p.cursors[thread]),host.PROFILE_RING))
        if pending==0 {continue}
        // A few more than were pending: the workers go on finishing zones.
        read:=make([]base.Profile_Zone,pending+(thread==0?0:64),context.temp_allocator)
        count,next,_:=host.profile_read(app,thread,p.cursors[thread],read)
        p.cursors[thread]=next
        for zone in read[:count] {
            if thread==0 {profiler_main_zone(s,w,zone)} else {profiler_work_zone(p,zone)}
        }
    }
}

// ---------------------------------------------------------------- recording

@(private)
profiler_frames :: proc(p:^Live_Profiler) -> int {
    return p.frames==0?PROFILER_HISTORY:clamp(int(p.frames),2,host.PROFILE_FRAMES_MAX)
}

// Record: a capture shared with the API, which the
// panel shows frozen when it ends; while one records, it stops it.
profiler_record_toggle :: proc(s:^Session) {
    p:=s.profiler
    if s.profiles.recording!=0 {
        host.profile_stop(s.app)
        return
    }
    c,error:=profile_begin(s,profiler_frames(p),"profiler",memory=!p.timing_only,samples=p.stacks)
    if error!="" {
        notify(s,error)
        return
    }
    p.recording=c.id
    profiler_live_set(p,true)
}

// The capture Record started, once it ended, is what the panel shows.
@(private)
profiler_record_poll :: proc(s:^Session) {
    p:=s.profiler
    if p.recording==0 {return}
    profile_collect(s)
    c:=profile_find(s,p.recording)
    if c!=nil && c.state==.Recording {return}
    p.recording=0
    if c!=nil {profiler_freeze_capture(s,c)}
}

@(private)
profiler_freeze_capture :: proc(s:^Session,c:^Profile_Capture) {
    p:=s.profiler
    first:=clamp(c.reading.worst-PROFILER_HISTORY/2,0,max(len(c.frames)-PROFILER_HISTORY,0))
    profiler_capture_show(p,c,first)
}

// A long recording has a sliding window in the rail. Dragging within that
// window only changes the selection, without rebuilding the samples.
@(private)
profiler_select_capture_frame :: proc(p:^Live_Profiler,c:^Profile_Capture,frame:int) {
    if frame<0 || frame>=len(c.frames) {return}
    first:=int(p.samples[0].number)
    if p.capture!=c.id || frame<first || frame>=first+p.count {
        first=clamp(frame-PROFILER_HISTORY/2,0,max(len(c.frames)-PROFILER_HISTORY,0))
        profiler_capture_show(p,c,first)
    }
    profiler_select(p,frame-first)
    profiler_read(p,c)
}

// Freezes the panel on a capture: up to PROFILER_HISTORY frames as the
// history, each with its own zones, GPU passes, memory and counts, on its
// slowest frame. Live counters can belong to a different world.
profiler_capture_show :: proc(p:^Live_Profiler,c:^Profile_Capture,first:=0) {
    profiler_reset(p)
    last:=min(first+PROFILER_HISTORY,len(c.frames))
    slowest:=0
    rows:[PROFILER_ZONES]int // by row of p.zones: the name of the capture it is of
    for &f,i in c.frames[first:last] {
        sample:=&p.samples[i]
        sample^={number=u32(first+i),counted=f.counted,gpu_measured=f.gpu_measured}
        sample.counters.render_width,sample.counters.render_height=u32(c.conditions.render.x),u32(c.conditions.render.y)
        sample.frame_ms=f32(profile_frame_ms(f))
        sample.pacing_ms,sample.wait_ms=f32(f64(f.pacing_ns)/1e6),f.wait_ms
        sample.image_ms=f32(f64(f.waits.image_ns)/1e6)
        sample.cpu_ms,sample.gpu_ms=f32(profile_frame_cpu_ms(f)),f.gpu_ms
        sample.prepare_ms,sample.record_ms,sample.end_ms=f.render_prepare_ms,f.render_record_ms,f.render_end_ms
        sample.worker_ms,sample.jobs=f32(f64(f.worker_ns)/1e6),f.jobs
        sample.job_wait_ms=profile_ms(f64(f.job_wait_ns)/1e6)
        for worker,k in f.workers[:min(len(f.workers),PROFILER_WORKERS)] {
            sample.thread_ms[k]=profile_ms(f64(worker.busy_ns)/1e6)
            sample.thread_wait_ms[k]=profile_ms(f64(worker.wait_ns)/1e6)
            if worker!={} {p.workers=max(p.workers,k+1)}
        }
        sample.fps=1000/sample.frame_ms if sample.frame_ms>0 else 0
        sample.memory,sample.allocations,sample.allocated_bytes=f.memory,f.allocations,f.allocated_bytes
        if f.counted {
            for kind in gpu.Draw_Kind {
                sample.counters.instances+=f.counts.tested[kind].instances
                sample.counters.visible_instances+=f.counts.visible[kind].instances
                sample.counters.visible_clusters+=f.counts.visible[kind].clusters
            }
            sample.counters.visible,sample.counters.rastered=f.counts.visible,f.counts.rastered_triangles
            sample.counters.culled_instances,sample.counters.occluded_instances=f.counts.culled_instances,f.counts.occluded_instances
            sample.counters.shadow_maps,sample.counters.shadow_triangles=f.counts.shadow.maps,f.counts.shadow.triangles
        }
        // By start: a part comes before the zones inside it.
        part:=-1
        for zone in c.zones[f.zone_first:][:f.zone_count] {
            name:=c.names[zone.name]
            ms:=f32(f64(zone.ns)/1e6)
            if zone.depth==1 {
                part=profiler_part(name)
                if part>=0 {
                    sample.part_ms[part]+=ms
                    for wait in f.job_waits {
                        if wait.thread==0 && wait.start_ns>=zone.start_ns && wait.start_ns<zone.start_ns+zone.ns {sample.part_wait_ms[part]+=f32(f64(wait.ns)/1e6)}
                    }
                    continue
                }
            }
            owner:=c.owners[zone.name] if zone.name<len(c.owners) else Profile_Zone_Owner{}
            at:=profiler_zone_index(p,name,zone.depth,owner)
            if at<0 {continue}
            rows[at]=zone.name
            sample.zone_total[at]+=ms
            sample.zone_self[at]+=f32(f64(zone.self_ns)/1e6)
            if zone.depth>1 {p.zones[at].part=i8(part)}
        }
        for pass in c.passes[f.pass_first:][:f.pass_count] {
            sample.counters.commands=rhi.pass_commands_add(sample.counters.commands,pass.commands,most=false)
            sample.pass_ms[profiler_pass_index(p,c.pass_names[pass.name])]+=f32(f64(pass.ns)/1e6)
        }
        if sample.frame_ms>p.samples[slowest].frame_ms {slowest=i}
    }
    p.count=last-first
    p.paused,p.capture=true,c.id
    profiler_usual(p)
    // What a zone or a pass usually takes is that of the whole capture, as its reading has it.
    r:=&c.reading
    if len(r.usual_self)==len(c.names) {
        for &usual,row in p.usual.zone_self[:p.zone_count] {usual=f32(r.usual_self[rows[row]])}
    }
    if len(r.usual_pass)==len(c.pass_names) {
        for &pass,row in p.passes[:p.pass_count] {
            for name,i in c.pass_names {
                if profiler_pass_name(&pass)==name {p.usual.pass_ms[row]=f32(r.usual_pass[i])}
            }
        }
    }
    p.p95_ms,p.peak_ms=f32(r.spread.p95),f32(r.spread.max)
    gpu_ms:f64
    for &f in c.frames {
        if f.gpu_measured {gpu_ms+=f64(f.gpu_ms)}
    }
    p.gpu_mean_ms=f32(gpu_ms/f64(max(r.gpu_frames,1)))
    p.capture_memory=profile_memory(c) if c.memory else {}
    if n:=len(c.frames);n>PROFILER_HISTORY {
        o:=&p.overview
        o.frames=n
        for slot in 0..<PROFILER_HISTORY {
            worst:=slot*n/PROFILER_HISTORY
            for i in worst+1..<(slot+1)*n/PROFILER_HISTORY {
                if profile_frame_ms(c.frames[i])>profile_frame_ms(c.frames[worst]) {worst=i}
            }
            o.index[slot],o.ms[slot]=i32(worst),f32(profile_frame_ms(c.frames[worst]))
        }
    }
    // The worst frame of the capture when the frames shown hold it.
    if r.worst>=first && r.worst<last {slowest=r.worst-first}
    profiler_select(p,slowest)
    profiler_read(p,c)
}

// What the reading of the capture shown says of the frame shown and at the
// budget of the panel, and what the passes of that frame sent to the GPU.
@(private)
profiler_read :: proc(p:^Live_Profiler,c:^Profile_Capture) {
    frame:=int(p.shown.number)
    if p.read_capture==c.id && p.read_frame==frame && p.read_budget==p.budget_ms {return}
    if p.read_capture!=c.id || p.read_budget!=p.budget_ms {p.over=profile_over(c,p.budget_ms)}
    p.read_capture,p.read_frame,p.read_budget=c.id,frame,p.budget_ms
    p.split,p.cause={},{frame=-1,name=-1}
    for &pass in p.passes[:p.pass_count] {pass.commands={}}
    if frame>=len(c.frames) {return}
    p.split,p.cause=profile_frame_split(c,frame),profile_frame_cause(c,frame)
    f:=&c.frames[frame]
    for pass in c.passes[f.pass_first:][:f.pass_count] {
        row:=&p.passes[profiler_pass_index(p,c.pass_names[pass.name])]
        row.commands=rhi.pass_commands_add(row.commands,pass.commands,most=false)
    }
}

// ---------------------------------------------------------------- text

@(private)
profiler_ms_text :: proc(ms:f32) -> string {return fmt.tprintf("%.1f" if ms>=10 else "%.2f",ms)}

@(private)
profiler_bytes_text :: proc(bytes:u64) -> string {
    switch {
    case bytes>=1<<30: return fmt.tprintf("%.2f GB",f64(bytes)/f64(1<<30))
    case bytes>=1<<20: return fmt.tprintf("%.0f MB",f64(bytes)/f64(1<<20))
    case bytes>=1<<10: return fmt.tprintf("%.0f KB",f64(bytes)/f64(1<<10))
    }
    return fmt.tprintf("%d B",bytes)
}

@(private)
profiler_count_text :: proc(count:u64) -> string {
    switch {
    case count>=10_000_000: return fmt.tprintf("%.1fM",f64(count)/1e6)
    case count>=1_000_000:  return fmt.tprintf("%.2fM",f64(count)/1e6)
    case count>=10_000:     return fmt.tprintf("%.1fk",f64(count)/1e3)
    }
    return fmt.tprintf("%d",count)
}

@(private)
profiler_bound_text :: proc "contextless" (bound:Profile_Bound) -> string {
    switch bound {
    case .Gpu:   return "GPU-bound"
    case .Jobs: return "Job wait"
    case .Paced: return "Frame limit"
    case .Cpu:
    }
    return "CPU-bound"
}

@(private)
profiler_triangles :: proc "contextless" (c:^Profiler_Counters) -> (total:u64) {
    for count in c.rastered {total+=u64(count)}
    return
}

// ---------------------------------------------------------------- drawing

@(private)
profiler_mix :: proc "contextless" (a,b:ui.Color,k:f32) -> (c:ui.Color) {
    for i in 0..<4 {c[i]=u8(f32(a[i])+(f32(b[i])-f32(a[i]))*k)}
    return
}

// What a frame of the history is drawn in: over the budget or twice it, else what bounds it.
@(private)
profiler_frame_color :: proc(ctx:^ui.Context,p:^Live_Profiler,sample:^Profiler_Sample) -> ui.Color {
    switch {
    case sample.frame_ms>2*p.budget_ms: return ui.tone(ctx,"danger")
    case sample.frame_ms>p.budget_ms:   return ui.tone(ctx,"profile_warn")
    }
    switch profiler_bound(sample) {
    case .Gpu:   return ui.tone(ctx,"profile_gpu")
    case .Paced,.Jobs: return ui.tone(ctx,"text_faint")
    case .Cpu:
    }
    return ui.tone(ctx,"profile_cpu")
}

// A line across an area at a height, as dashes.
@(private)
profiler_dashes :: proc(ctx:^ui.Context,rect:ui.Rect,y:f32,color:ui.Color) {
    top:=math.round(y*ctx.draw.ppu)*ctx.draw.pixel
    for x:=rect.x;x<rect.x+rect.w;x+=6 {
        ui.draw_rect(ctx,{x,top,min(3,rect.x+rect.w-x),ctx.draw.pixel},color)
    }
}

// The history: a bar a frame, the newest at the right edge whatever it holds,
// with one device pixel between bars whenever the slot has room for it.
@(private)
profiler_history_draw :: proc(ctx:^ui.Context,rect:ui.Rect,user:rawptr) {
    p:=(^Live_Profiler)(user)
    radius:=ui.metric(ctx,"radius_control")
    ui.draw_rounded(ctx,rect,radius,ui.tone(ctx,"well"))
    ui.draw_rounded_stroke(ctx,rect,radius,1,ui.tone(ctx,"well_stroke"))
    kept:=profiler_kept(p)
    inner:=ui.rect_inset(rect,3)
    if kept==0 || inner.w<=0 || inner.h<=0 || p.budget_ms<=0 {return}
    // A hitch does not flatten the rest: the top is four budgets at most, and what passes it is cut.
    high:=p.budget_ms*1.3
    for i in 0..<kept {high=max(high,profiler_sample_at(p,i).frame_ms)}
    high=min(high,p.budget_ms*4)*1.05
    ppu:=ctx.draw.ppu if ctx.draw.ppu>0 else 1
    edge :: proc "contextless" (inner:ui.Rect,slot:int,ppu:f32) -> f32 {return math.round((inner.x+inner.w*f32(slot)/PROFILER_HISTORY)*ppu)/ppu}
    for i in 0..<kept {
        sample:=profiler_sample_at(p,i)
        slot:=i+PROFILER_HISTORY-kept
        x0,x1:=edge(inner,slot,ppu),edge(inner,slot+1,ppu)
        height:=max(clamp(sample.frame_ms/high,0,1)*inner.h,1)
        color:=profiler_frame_color(ctx,p,sample)
        if p.paused && i==p.selected {ui.draw_rect(ctx,{x0,inner.y,x1-x0,inner.h},ui.color_alpha(ui.tone(ctx,"text"),40))}
        if p.paused && i!=p.selected {color=ui.color_alpha(color,150)}
        width:=x1-x0
        if math.round(width*ppu)>=2 {width-=ctx.draw.pixel}
        ui.draw_rect(ctx,{x0,inner.y+inner.h-height,width,height},color)
    }
    target:=inner.y+inner.h-p.budget_ms/high*inner.h
    profiler_dashes(ctx,inner,target,ui.color_alpha(ui.tone(ctx,"text"),120))
    axis:=ui.metric(ctx,"font_axis")
    buffer:[16]u8
    label:=fmt.bprintf(buffer[:],"%.1f ms",p.budget_ms)
    w:=ui.text_width(&ctx.font,label,axis,ui.FONT_MONO)+6
    h:=axis*ui.TEXT_LINE
    if inner.w>=w && inner.h>=h {
        x:=inner.x
        if p.paused && edge(inner,p.selected+PROFILER_HISTORY-kept,ppu)<x+w+2 {
            x+=inner.w-w
        }
        y:=max(inner.y,target-h-ctx.draw.pixel)
        ui.draw_rect(ctx,{x,y,w,h},ui.color_alpha(ui.tone(ctx,"well"),210))
        ui.draw_text(ctx,label,x+3,y,axis,ui.tone(ctx,"text_muted"),ui.FONT_MONO)
    }
    if p.paused {
        slot:=p.selected+PROFILER_HISTORY-kept
        x0,x1:=edge(inner,slot,ppu),edge(inner,slot+1,ppu)
        ui.draw_rect_lines(ctx,{x0-1,rect.y+1,x1-x0+2,rect.h-2},1,ui.tone(ctx,"text"))
    }
}

// The stretch of a capture under a point of the strip that shows it whole.
@(private)
profiler_overview_slot :: proc "contextless" (rect:ui.Rect,x:f32) -> int {
    inner:=ui.rect_inset(rect,2)
    if inner.w<=0 {return 0}
    return clamp(int(math.floor((x-inner.x)/inner.w*PROFILER_HISTORY)),0,PROFILER_HISTORY-1)
}

// A capture longer than the history, whole: a bar a stretch as high as its
// slowest frame, with the frames the history holds marked and the frame shown
// as a line.
@(private)
profiler_overview_draw :: proc(ctx:^ui.Context,rect:ui.Rect,user:rawptr) {
    p:=(^Live_Profiler)(user)
    o:=&p.overview
    radius:=ui.metric(ctx,"radius_control")
    ui.draw_rounded(ctx,rect,radius,ui.tone(ctx,"well"))
    ui.draw_rounded_stroke(ctx,rect,radius,1,ui.tone(ctx,"well_stroke"))
    inner:=ui.rect_inset(rect,2)
    kept:=profiler_kept(p)
    if o.frames<=0 || kept==0 || inner.w<=0 || inner.h<=0 || p.budget_ms<=0 {return}
    high:=p.budget_ms*1.3
    for ms in o.ms {high=max(high,ms)}
    high=min(high,p.budget_ms*4)*1.05
    // The frames of the history, then the stretches over them.
    first:=f32(profiler_sample_at(p,0).number)
    x0,x1:=inner.x+inner.w*first/f32(o.frames),inner.x+inner.w*(first+f32(kept))/f32(o.frames)
    ui.draw_rect(ctx,{x0,inner.y,max(x1-x0,1),inner.h},ui.color_alpha(ui.tone(ctx,"text"),34))
    step:=inner.w/PROFILER_HISTORY
    for ms,slot in o.ms {
        color:=ui.tone(ctx,"text_faint")
        switch {
        case ms>2*p.budget_ms: color=ui.tone(ctx,"danger")
        case ms>p.budget_ms:   color=ui.tone(ctx,"profile_warn")
        }
        height:=max(clamp(ms/high,0,1)*inner.h,1)
        ui.draw_rect(ctx,{inner.x+f32(slot)*step,inner.y+inner.h-height,max(step-0.5,1),height},color)
    }
    if p.paused {
        x:=math.round(inner.x+inner.w*(f32(p.shown.number)+0.5)/f32(o.frames))
        ui.draw_rect(ctx,{x,rect.y+1,1,rect.h-2},ui.tone(ctx,"text"))
    }
}

@(private) profiler_value_frame :: proc(s:^Profiler_Sample) -> f32 {return s.frame_ms}
@(private) profiler_value_gpu :: proc(s:^Profiler_Sample) -> f32 {return s.gpu_ms}
@(private) profiler_value_memory :: proc(s:^Profiler_Sample) -> f32 {return f32(f64(s.memory.gpu)/f64(1<<20))}
@(private) profiler_value_triangles :: proc(s:^Profiler_Sample) -> f32 {return f32(profiler_triangles(&s.counters))}
@(private) profiler_value_workers :: proc(s:^Profiler_Sample) -> f32 {return s.worker_ms}

// Where the frames kept fall in the graph of a card, the newest at its right
// edge: the place of each along it, and the range of value over them.
@(private)
profiler_graph_x :: proc "contextless" (rect:ui.Rect,kept,i:int) -> f32 {
    return rect.x+(f32(i+PROFILER_HISTORY-kept)+0.5)*rect.w/PROFILER_HISTORY
}

// The line of a value over the frames kept, filled under it, with the frame
// shown marked. own: the graph spans the range of the value instead of
// starting at zero. budget: the line of the budget crosses it, and what is
// over the budget is drawn as the history draws it.
@(private)
profiler_line_draw :: proc(ctx:^ui.Context,rect:ui.Rect,p:^Live_Profiler,value:proc(s:^Profiler_Sample) -> f32,color:ui.Color,own:=false,budget:=false) {
    kept:=profiler_kept(p)
    if kept<2 || rect.w<=0 || rect.h<=3 {return}
    low,high:=max(f32),f32(0)
    for i in 0..<kept {
        v:=value(profiler_sample_at(p,i))
        low,high=min(low,v),max(high,v)
    }
    if !own {low=0}
    if budget {high=min(max(high,p.budget_ms*1.3),p.budget_ms*4)}
    span:=max(high-low,1e-6)*1.08
    points:[PROFILER_HISTORY][2]f32
    bottom:=rect.y+rect.h-1
    for i in 0..<kept {
        v:=clamp((value(profiler_sample_at(p,i))-low)/span,0,1)
        points[i]={profiler_graph_x(rect,kept,i),bottom-v*(rect.h-3)}
    }
    under,clear:=ui.color_alpha(color,44),ui.color_alpha(color,10)
    for i in 0..<kept-1 {
        a,b:=points[i],points[i+1]
        ui.draw_quad_colors(ctx,{a,b,{b.x,bottom},{a.x,bottom}},{under,under,clear,clear})
    }
    if budget {
        profiler_dashes(ctx,rect,bottom-(p.budget_ms-low)/span*(rect.h-3),ui.tone(ctx,"rule"))
        colors:[PROFILER_HISTORY-1]ui.Color
        for i in 0..<kept-1 {
            a,b:=profiler_sample_at(p,i),profiler_sample_at(p,i+1)
            worst:=a if a.frame_ms>=b.frame_ms else b
            colors[i]=profiler_frame_color(ctx,p,worst) if worst.frame_ms>p.budget_ms else color
        }
        ui.draw_polyline(ctx,points[:kept],1.25,color,segment_colors=colors[:kept-1])
    } else {
        ui.draw_polyline(ctx,points[:kept],1.25,color)
    }
    if p.paused {
        x:=math.round(profiler_graph_x(rect,kept,p.selected))
        ui.draw_rect(ctx,{x,rect.y,1,rect.h},ui.color_alpha(ui.tone(ctx,"text"),200))
    }
}

@(private)
profiler_frame_graph :: proc(ctx:^ui.Context,rect:ui.Rect,user:rawptr) {
    profiler_line_draw(ctx,rect,(^Live_Profiler)(user),profiler_value_frame,ui.tone(ctx,"text_body"),budget=true)
}

@(private)
profiler_gpu_graph :: proc(ctx:^ui.Context,rect:ui.Rect,user:rawptr) {
    profiler_line_draw(ctx,rect,(^Live_Profiler)(user),profiler_value_gpu,ui.tone(ctx,"profile_gpu"))
}

@(private)
profiler_memory_graph :: proc(ctx:^ui.Context,rect:ui.Rect,user:rawptr) {
    profiler_line_draw(ctx,rect,(^Live_Profiler)(user),profiler_value_memory,ui.tone(ctx,"profile_series"),own=true)
}

@(private)
profiler_scene_graph :: proc(ctx:^ui.Context,rect:ui.Rect,user:rawptr) {
    profiler_line_draw(ctx,rect,(^Live_Profiler)(user),profiler_value_triangles,ui.tone(ctx,"profile_warn"))
}

// The layers of the CPU card, from the bottom: the game, the renderer without
// its wait for the GPU, the editor, and the rest of the frame. Each without
// what it waited for a job counter, so they sum to the work of the main thread.
@(private)
profiler_cpu_layers :: proc "contextless" (s:^Profiler_Sample) -> [4]f32 {
    game:=max(s.part_ms[PROFILER_PART_GAME]-s.part_wait_ms[PROFILER_PART_GAME],0)
    editor:=max(s.part_ms[PROFILER_PART_EDITOR]-s.part_wait_ms[PROFILER_PART_EDITOR],0)
    render:=max(s.part_ms[PROFILER_PART_RENDER]-s.part_wait_ms[PROFILER_PART_RENDER]-s.wait_ms,0)
    return {game,render,editor,max(s.cpu_ms-game-render-editor,0)}
}

// The frame as its bar splits it: the layers of the work of the main thread,
// then what it waited for. They sum to the time of the frame.
PROFILER_FRAME_PARTS :: [7]string{"Game","Render","Editor","Rest","Job wait","GPU wait","Pacing"}

@(private)
profiler_frame_parts :: proc "contextless" (s:^Profiler_Sample) -> [7]f32 {
    layers:=profiler_cpu_layers(s)
    return {layers[0],layers[1],layers[2],layers[3],s.job_wait_ms,s.wait_ms,s.pacing_ms}
}

@(private)
profiler_cpu_colors :: proc(ctx:^ui.Context) -> [4]ui.Color {
    return {ui.tone(ctx,"profile_cpu"),ui.tone(ctx,"profile_gpu"),ui.tone(ctx,"profile_series"),ui.tone(ctx,"text_faint")}
}

@(private)
profiler_cpu_graph :: proc(ctx:^ui.Context,rect:ui.Rect,user:rawptr) {
    p:=(^Live_Profiler)(user)
    kept:=profiler_kept(p)
    if kept<2 || rect.w<=0 || rect.h<=3 {return}
    high:=f32(1e-6)
    for i in 0..<kept {
        total:f32
        for layer in profiler_cpu_layers(profiler_sample_at(p,i)) {total+=layer}
        high=max(high,total)
    }
    high*=1.08
    colors:=profiler_cpu_colors(ctx)
    bottom:=rect.y+rect.h-1
    before:[5]f32
    for i in 0..<kept {
        layers:=profiler_cpu_layers(profiler_sample_at(p,i))
        tops:[5]f32
        tops[0]=bottom
        for layer,k in layers {tops[k+1]=tops[k]-layer/high*(rect.h-3)}
        if i>0 {
            x0,x1:=profiler_graph_x(rect,kept,i-1),profiler_graph_x(rect,kept,i)
            for k in 0..<4 {
                fill:=ui.color_alpha(colors[k],170)
                ui.draw_quad_colors(ctx,{{x0,before[k+1]},{x1,tops[k+1]},{x1,tops[k]},{x0,before[k]}},{fill,fill,fill,fill})
            }
        }
        before=tops
    }
    if p.paused {
        x:=math.round(profiler_graph_x(rect,kept,p.selected))
        ui.draw_rect(ctx,{x,rect.y,1,rect.h},ui.color_alpha(ui.tone(ctx,"text"),200))
    }
}

// The Workers card: a bar a frame for what the allocator gave in it, as high
// as the square root of its count so that a few show, and the time of the jobs over them.
@(private)
profiler_workers_graph :: proc(ctx:^ui.Context,rect:ui.Rect,user:rawptr) {
    p:=(^Live_Profiler)(user)
    kept:=profiler_kept(p)
    if kept<2 || rect.w<=0 || rect.h<=3 {return}
    most:=f32(1)
    for i in 0..<kept {most=max(most,math.sqrt(f32(profiler_sample_at(p,i).allocations)))}
    bar:=ui.color_alpha(ui.tone(ctx,"profile_warn"),150)
    width:=max(rect.w/PROFILER_HISTORY-0.5,1)
    for i in 0..<kept {
        allocations:=profiler_sample_at(p,i).allocations
        if allocations==0 {continue}
        height:=max(math.sqrt(f32(allocations))/most*(rect.h-3),1)
        ui.draw_rect(ctx,{profiler_graph_x(rect,kept,i)-width*0.5,rect.y+rect.h-1-height,width,height},bar)
    }
    profiler_line_draw(ctx,rect,p,profiler_value_workers,ui.tone(ctx,"profile_series"))
}

// ---------------------------------------------------------------- the panel

// The state of the Profiler at the right of the name of its tab.
@(private)
profiler_header_state :: proc(s:^Session) {
    p:=s.profiler
    if p==nil {return}
    ctx:=s.gui.ctx
    text,color:="Live",ui.tone(ctx,"success")
    switch {
    case s.profiles.recording!=0:
        recording:=host.profile_recording(s.app)
        text,color=fmt.tprintf("Recording %d / %d",len(recording.frames),s.app.profiler.wanted),ui.tone(ctx,"danger")
    case p.capture!=0:
        text,color=fmt.tprintf("Capture %d",p.capture),ui.tone(ctx,"text_faint")
        if c:=profile_find(s,p.capture);c!=nil && c.state==.Stopped {text=fmt.tprintf("Capture %d, stopped",p.capture)}
    case p.paused:
        text,color="Paused",ui.tone(ctx,"text_faint")
    }
    if ui.box(ctx,{width=ui.FIT,height=ui.GROW,gap=6,padding={0,0,4,0},align_y=.Center}) {
        if ui.box(ctx,{width=ui.fixed(7),height=ui.fixed(7),fill=color,radius=3.5}) {}
        ui.label(ctx,text,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted"))
    }
}

@(private)
profiler_build :: proc(s:^Session,w:core.World_Ref,width,room:f32) {
    p:=s.profiler
    if p==nil || s.app==nil {return}
    g:=s.gui
    ctx:=g.ctx
    l:=&g.layout
    // What the panel takes of the frame shows in its own tree, under the editor.
    zone:base.Profile_Scope
    if host.profile_active(s.app) {zone=host.profile_activity_begin(&s.app.profiler.profile,host.PROFILE_MAIN,"profiler panel",.Measurement)}
    defer base.profile_end(zone)
    budgets:=PROFILER_BUDGET_MS
    p.budget_ms=budgets[l.profiler_budget]
    p.width=width-ui.SCROLL_GUTTER
    // A newer capture can take the slot of the one shown.
    capture:=profile_find(s,p.capture) if p.capture>0 else nil
    if p.capture!=0 && capture==nil {profiler_live_set(p,true)}
    profiler_feed(s,w)
    kept:=profiler_kept(p)
    // Live, the numbers change a few times a second; frozen, they are those of the frame.
    if !p.paused && kept>0 && (p.shown_at==0 || ctx.time<p.shown_at || ctx.time-p.shown_at>=PROFILER_TEXT_SECONDS) {
        p.shown=profiler_sample_at(p,kept-1)^
        p.shown.times=p.smooth
        p.shown_at=ctx.time
        profiler_spread(p)
    }
    row:=ui.metric(ctx,"row")
    small:=ui.metric(ctx,"font_small")
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(row),gap=6,align_y=.Center}) {
        if kit.segments(ctx,ui.FIT,row) {
            look:=ui.Button{variant="tab",height=row-4,size=small,center=true}
            live,pause:=look,look
            live.label,live.active="Live",!p.paused
            pause.label,pause.active="Pause",p.paused
            if ui.button(ctx,ui.id(ctx,"profiler_live"),live).clicked {profiler_live_set(p,true)}
            if ui.button(ctx,ui.id(ctx,"profiler_pause"),pause).clicked {profiler_live_set(p,false)}
        }
        profiler_record_button(s,row)
        ui.spacer(ctx)
        profiler_budget_menu(s,row,width)
    }
    if ui.scroll_area(ctx,ui.id(ctx,"profiler_scroll"),&p.scroll,{height=ui.fixed(max(room-row-8,40)),gap=6,fade=ui.tone(ctx,"panel")}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(row),gap=6,align_y=.Center}) {
            if p.frames==0 {p.frames=PROFILER_HISTORY}
            recording:=s.profiles.recording!=0
            ui.number_field(ctx,ui.id(ctx,"profiler_frames"),&p.frames,{width=ui.fixed(56),unit="fr",decimals=0,speed=1,has_min=true,min=2,has_max=true,max=f64(host.PROFILE_FRAMES_MAX),disabled=recording})
            if ui.button(ctx,ui.id(ctx,"profiler_memory"),{label="Memory",active=!p.timing_only,variant="toggle",size=small,disabled=recording,tip="Sample memory during recording"}).clicked {p.timing_only=!p.timing_only}
            when platform.SAMPLER_SUPPORTED {
                if ui.button(ctx,ui.id(ctx,"profiler_stacks"),{label="Stacks",active=p.stacks,variant="toggle",size=small,disabled=recording,tip="Sample the stacks of the threads every ms during recording: Functions says where the time went"}).clicked {p.stacks=!p.stacks}
            }
            ui.spacer(ctx)
            profiler_capture_menu(s,row)
        }
        // The feed, Record or Captures may have changed what is shown.
        capture=profile_find(s,p.capture) if p.capture>0 else nil
        kept=profiler_kept(p)
        note:="No frames yet"
        if kept>0 {
            note=fmt.tprintf("frame %d of %d",p.selected+1,kept) if p.paused else fmt.tprintf("%d frames",kept)
        }
        // Of a capture, the index the profile methods name the frame by.
        if capture!=nil {note=fmt.tprintf("index %d of %d frames",p.shown.number,len(capture.frames))}
        kit.section(ctx,"Frame history",note)
        profiler_history(s,capture)
        if capture!=nil {profiler_read(p,capture)}
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Grid,columns=2,gap=6}) {
            // What a card has inside its padding once the list scrolls and its bar takes its room.
            room:=math.floor((width-ui.SCROLL_GUTTER-6)/2)-16
            for card in Profiler_Card {
                if card!=.None {profiler_card(s,card,room,capture)}
            }
        }
        if capture!=nil {
            profiler_capture_reading(s,capture)
            profiler_frame_reading(s,capture)
        } else {profiler_notice(s)}
        profiler_tabs(s,width)
        profiler_ignored_read(s)
        shown,hidden:=profiler_sections(p,l.profiler_tab,capture==nil || capture.memory)
        profiler_focus_row(s,hidden)
        if l.profiler_tab!=.Counters {
            if ui.box(ctx,{width=ui.GROW,height=ui.fixed(24),gap=6,align_y=.Center}) {
                ui.text_field(ctx,ui.id(ctx,"profiler_filter"),p.filter[:],&p.filter_length,{placeholder="Filter passes" if l.profiler_tab==.Gpu else "Filter zones",live=true,keep_caret=true,height=24})
                if l.profiler_tab==.Cpu && ui.button(ctx,ui.id(ctx,"profiler_shares"),{label="%",variant="toggle",active=l.profiler_shares,height=24,size=small,
                    tip="Self and Total as shares of the frame, less what is ignored, instead of ms"}).clicked {l.profiler_shares=!l.profiler_shares}
            }
        }
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=1,padding={0,0,0,10}}) {
            if .Frame_Bar in shown {profiler_frame_bar(s)}
            if .Timeline in shown && capture!=nil {profiler_timeline_rows(s,capture)}
            if .Passes in shown {profiler_gpu_rows(s)}
            if .Main in shown {profiler_zone_rows(s)}
            if .Graph in shown && capture!=nil {profiler_graph_rows(s,capture)}
            if .Workers in shown {profiler_worker_rows(s)}
            if .Gpu_Memory in shown {profiler_memory_rows(s)}
            if .Process in shown {profiler_process_rows(s)}
            if .Capture_Memory in shown && capture!=nil {profiler_capture_memory_rows(s,capture)}
            if .Scene in shown {profiler_scene_rows(s)}
            if .Draw in shown {profiler_draw_rows(s)}
            if .Allocations in shown {profiler_allocation_rows(s)}
            if .Loads in shown {profiler_load_rows(s)}
        }
    }
}

// Record, and while it records how far it is, behind what stops it.
@(private)
profiler_record_button :: proc(s:^Session,height:f32) {
    ctx:=s.gui.ctx
    id:=ui.id(ctx,"profiler_record")
    recording:=s.profiles.recording!=0
    it:=ui.interact(ctx,id,{.Focusable})
    if it.clicked {profiler_record_toggle(s)}
    if it.hot {ui.tooltip(ctx,"Stop recording" if recording else fmt.tprintf("Record %d frames and show them frozen",profiler_frames(s.profiler)))}
    fill,stroke,color:=ui.tone(ctx,"field_hover" if it.hot else "field"),ui.tone(ctx,"border"),ui.tone(ctx,"text")
    if recording {fill,stroke,color=ui.tone(ctx,"danger_surface"),ui.tone(ctx,"danger_stroke"),ui.tone(ctx,"danger_soft")}
    if ui.box(ctx,{id=id,width=ui.fixed(84),height=ui.fixed(height),direction=.Stack,fill=fill,stroke=stroke,radius=ui.metric(ctx,"radius_control")}) {
        text:="Record"
        if recording {
            frames,wanted:=len(host.profile_recording(s.app).frames),max(s.app.profiler.wanted,1)
            ui.progress(ctx,{value=clamp(f32(frames)/f32(wanted),0,1),width=ui.GROW,height=ui.GROW,fill=ui.color_alpha(ui.tone(ctx,"danger"),48),radius=ui.metric(ctx,"radius_control")})
            text=fmt.tprintf("%d / %d",frames,wanted)
        }
        if ui.box(ctx,{width=ui.GROW,height=ui.GROW,gap=6,align_x=.Center,align_y=.Center}) {
            // A dot records, a square stops.
            if ui.box(ctx,{width=ui.fixed(8),height=ui.fixed(8),fill=ui.tone(ctx,"danger"),radius=1.5 if recording else 4}) {}
            ui.label(ctx,text,ui.metric(ctx,"font_small"),color)
        }
    }
}

// The budget frames are marked against: its time alone while the panel is narrow.
@(private)
profiler_budget_menu :: proc(s:^Session,height,width:f32) {
    g:=s.gui
    ctx:=g.ctx
    l:=&g.layout
    id,popup:=ui.id(ctx,"profiler_budget"),ui.id(ctx,"profiler_budget_popup")
    names,short:=PROFILER_BUDGET_NAMES,PROFILER_BUDGET_SHORT
    label:=names[l.profiler_budget] if width>=350 else short[l.profiler_budget]
    if ui.button(ctx,id,{label=label,tip="Frame budget",variant="well",height=height,size=ui.metric(ctx,"font_small"),active=ui.popup_is_open(ctx,popup),icon=.Chevron_Down,icon_size=13,icon_after=true,icon_color=ui.tone(ctx,"text_muted"),padding=7}).clicked {
        anchor,_:=ui.widget_rect(ctx,id)
        ui.popup_open(ctx,popup,anchor)
    }
    if ui.popup(ctx,popup,{min_width=160,align_right=true}) {
        for budget in Profiler_Budget {
            if ui.menu_item(ctx,ui.id(ctx,"profiler_budget_choice",int(budget)+1),names[budget],{checked=l.profiler_budget==budget}) {l.profiler_budget=budget}
        }
    }
}

// The captures of the profile.* methods, those of Record and those an agent
// made alike: the one chosen shows frozen in the panel, and Live leaves it.
@(private)
profiler_capture_menu :: proc(s:^Session,height:f32) {
    p:=s.profiler
    ctx:=s.gui.ctx
    profile_collect(s)
    any:=false
    for &c in s.profiles.captures {any||=profiler_capture_listed(&c)}
    id,popup:=ui.id(ctx,"profiler_captures"),ui.id(ctx,"profiler_captures_popup")
    label:=fmt.tprintf("Capture %d",p.capture) if p.capture!=0 else "Captures"
    if ui.button(ctx,id,{label=label,tip="Show a capture of Record or of the profile methods",variant="well",height=height,size=ui.metric(ctx,"font_small"),active=ui.popup_is_open(ctx,popup),disabled=!any || s.profiles.recording!=0,icon=.Chevron_Down,icon_size=13,icon_after=true,icon_color=ui.tone(ctx,"text_muted"),padding=7}).clicked {
        anchor,_:=ui.widget_rect(ctx,id)
        ui.popup_open(ctx,popup,anchor)
    }
    if ui.popup(ctx,popup,{min_width=200,align_right=true}) {
        if ui.menu_item(ctx,ui.id(ctx,"profiler_capture_live"),"Live",{checked=p.capture==0}) {profiler_live_set(p,true)}
        // The newest first, as their ids grow.
        listed:[PROFILE_CAPTURES]^Profile_Capture
        count:=0
        for &c in s.profiles.captures {
            if !profiler_capture_listed(&c) {continue}
            at:=count
            for at>0 && listed[at-1].id<c.id {listed[at]=listed[at-1];at-=1}
            listed[at]=&c
            count+=1
        }
        for c in listed[:count] {
            text:=fmt.tprintf("%d  %s  %d frames",c.id,c.label,len(c.frames)) if c.label!="" else fmt.tprintf("%d  %d frames",c.id,len(c.frames))
            if ui.menu_item(ctx,ui.id(ctx,"profiler_capture_choice",c.id),text,{checked=p.capture==c.id}) {profiler_capture_choose(s,c)}
        }
    }
}

// A capture the panel can show: one that ended with frames.
@(private)
profiler_capture_listed :: proc "contextless" (c:^Profile_Capture) -> bool {
    return c.id!=0 && c.state!=.Recording && len(c.frames)>0
}

// Shows a capture frozen on its slowest frame, as when Record ends.
@(private)
profiler_capture_choose :: proc(s:^Session,c:^Profile_Capture) {
    if !profiler_capture_listed(c) || s.profiler.capture==c.id {return}
    profiler_freeze_capture(s,c)
}

// The history: a press on it freezes the panel on the frame under the
// pointer, and a drag follows the pointer. Under it, a capture longer than
// the history shows whole, where a press moves the history to the slowest
// frame of the stretch under the pointer.
@(private)
profiler_history :: proc(s:^Session,c:^Profile_Capture) {
    p:=s.profiler
    g:=s.gui
    ctx:=g.ctx
    id:=ui.id(ctx,"profiler_history")
    it:=drawing(g,id,ui.GROW,ui.fixed(PROFILER_STRIP),profiler_history_draw,p)
    rect,found:=ui.widget_rect(ctx,id)
    kept:=profiler_kept(p)
    if found && kept>0 {
        index:=profiler_history_index(p,rect,ctx.pointer.x)
        if it.pressed || it.active {profiler_select(p,index)}
        if it.hot {
            g.cursor=.Crosshair
            sample:=profiler_sample_at(p,index)
            ui.tooltip(ctx,fmt.tprintf("%s %d: %s ms, CPU %s, GPU %s, %s","Index" if p.capture!=0 else "Frame",int(sample.number) if p.capture!=0 else index+1,profiler_ms_text(sample.frame_ms),profiler_ms_text(sample.cpu_ms),profiler_ms_text(sample.gpu_ms),profiler_bound_text(profiler_bound(sample))))
        }
    }
    if o:=&p.overview;c!=nil && o.frames==len(c.frames) && o.frames>0 {
        whole:=ui.id(ctx,"profiler_overview")
        it=drawing(g,whole,ui.GROW,ui.fixed(PROFILER_OVERVIEW),profiler_overview_draw,p)
        if area,shown:=ui.widget_rect(ctx,whole);shown {
            slot:=profiler_overview_slot(area,ctx.pointer.x)
            if it.pressed || it.active {profiler_select_capture_frame(p,c,int(o.index[slot]))}
            if it.hot {
                g.cursor=.Crosshair
                ui.tooltip(ctx,fmt.tprintf("Index %d: %s ms, the slowest of %d to %d",o.index[slot],profiler_ms_text(o.ms[slot]),slot*o.frames/PROFILER_HISTORY,(slot+1)*o.frames/PROFILER_HISTORY-1))
            }
        }
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(14),gap=10,align_y=.Center}) {
        key :: proc(ctx:^ui.Context,color:ui.Color,text:string) {
            if ui.box(ctx,{width=ui.FIT,height=ui.FIT,gap=4,align_y=.Center}) {
                if ui.box(ctx,{width=ui.fixed(7),height=ui.fixed(7),fill=color,radius=1.5}) {}
                ui.label(ctx,text,ui.metric(ctx,"font_axis"),ui.tone(ctx,"text_muted"))
            }
        }
        key(ctx,ui.tone(ctx,"profile_cpu"),"CPU")
        key(ctx,ui.tone(ctx,"profile_gpu"),"GPU")
        key(ctx,ui.tone(ctx,"text_faint"),"Limit")
        key(ctx,ui.tone(ctx,"profile_warn"),"Over budget")
        key(ctx,ui.tone(ctx,"danger"),"Over 2×")
    }
}

// A card: what it measures, its number as the frame shown has it, its graph
// over the frames kept and a line under it. A click focuses the breakdown on it.
// room: the width it has for what it shows.
@(private)
profiler_card :: proc(s:^Session,card:Profiler_Card,room:f32,capture:^Profile_Capture) {
    p:=s.profiler
    g:=s.gui
    ctx:=g.ctx
    id:=ui.id(ctx,"profiler_card",int(card))
    it:=ui.interact(ctx,id,{.Focusable})
    on:=p.focus==card
    if it.clicked {profiler_focus_set(s,.None if on else card)}
    fill,stroke:=ui.tone(ctx,"well"),ui.tone(ctx,"well_stroke_hover" if it.hot else "well_stroke")
    if on {fill,stroke=profiler_mix(fill,ui.tone(ctx,"toggle_on"),0.5),ui.tone(ctx,"accent")}
    shown:=&p.shown
    names:=PROFILER_CARD_NAMES
    small,caption,axis:=ui.metric(ctx,"font_small"),ui.metric(ctx,"font_caption"),ui.metric(ctx,"font_axis")
    muted:=ui.tone(ctx,"text_muted")
    value,unit,meta,foot:string
    color:=ui.tone(ctx,"text")
    graph:Drawing_Proc
    #partial switch card {
    case .Frame:
        value,unit,meta=fmt.tprintf("%.2f",shown.frame_ms),"ms",fmt.tprintf("%.0f fps",shown.fps)
        if shown.frame_ms>2*p.budget_ms {color=ui.tone(ctx,"danger")} else if shown.frame_ms>p.budget_ms {color=ui.tone(ctx,"profile_warn")}
        foot=fmt.tprintf("p95 %s · max %s",profiler_ms_text(p.p95_ms),profiler_ms_text(p.peak_ms))
        graph=profiler_frame_graph
    case .Cpu:
        // What the main thread waited for the GPU and for job counters; the pacing is no wait of its work.
        value,unit,meta=fmt.tprintf("%.2f",shown.cpu_ms),"ms",fmt.tprintf("+%s wait",profiler_ms_text(shown.wait_ms+shown.job_wait_ms))
        graph=profiler_cpu_graph
    case .Gpu:
        value,unit=fmt.tprintf("%.2f",shown.gpu_ms),"ms"
        foot=fmt.tprintf("%d × %d",shown.counters.render_width,shown.counters.render_height)
        graph=profiler_gpu_graph
    case .Memory:
        value,unit="0",""
        if shown.memory.gpu>0 {value,unit=fmt.tprintf("%.2f",f64(shown.memory.gpu)/f64(1<<30)),"GB VRAM"}
        meta=profiler_bytes_text(shown.memory.process.resident)
        graph=profiler_memory_graph
        if capture!=nil {foot=fmt.tprintf("%s private",profiler_bytes_text(shown.memory.process.private))}
    case .Scene:
        value,unit=profiler_count_text(u64(shown.counters.visible_instances)),fmt.tprintf("/ %s",profiler_count_text(u64(shown.counters.instances)))
        meta=fmt.tprintf("%d maps",shown.counters.shadow_maps)
        foot=fmt.tprintf("%s triangles",profiler_count_text(profiler_triangles(&shown.counters)))
        graph=profiler_scene_graph
    case .Workers:
        value,unit,meta=fmt.tprintf("%.2f",shown.worker_ms),"ms",fmt.tprintf("%d jobs",shown.jobs)
        foot="no allocations" if shown.allocations==0 else fmt.tprintf("%s allocations",profiler_count_text(shown.allocations))
        graph=profiler_workers_graph
    }
    if capture!=nil && (card==.Memory && !capture.memory || card==.Scene && !shown.counted || card==.Gpu && !shown.gpu_measured) {
        value,unit,meta,graph="-","","",nil
        foot="Not sampled" if card==.Memory else "No readback"
    }
    if ui.box(ctx,{id=id,width=ui.GROW,height=ui.FIT,direction=.Column,padding={8,6,8,6},fill=fill,stroke=stroke,radius=ui.metric(ctx,"radius_control")}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(16),gap=6,align_y=.Center}) {
            ui.label(ctx,names[card],small,ui.tone(ctx,"text_body"))
            ui.spacer(ctx)
            if card==.Gpu && graph!=nil {
                // What bounds the frame: the GPU, the main thread, or the limit of the frames.
                bound:=profiler_bound(shown)
                dot:=ui.tone(ctx,"profile_gpu" if bound==.Gpu else "profile_cpu" if bound==.Cpu else "text_faint")
                if ui.box(ctx,{width=ui.FIT,height=ui.fixed(15),gap=4,padding={4,0,5,0},align_y=.Center,fill=ui.tone(ctx,"chip_on"),radius=3}) {
                    if ui.box(ctx,{width=ui.fixed(6),height=ui.fixed(6),fill=dot,radius=3}) {}
                    ui.label(ctx,profiler_bound_text(bound),axis,muted)
                }
            } else {
                ui.label(ctx,meta,caption,muted,font=ui.FONT_MONO)
            }
        }
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(24),gap=5,align_y=.Baseline}) {
            ui.label(ctx,value,ui.metric(ctx,"font_title"),color,font=ui.FONT_MONO)
            ui.label(ctx,unit,caption,muted,font=ui.FONT_MONO)
        }
        ui.spacer(ctx,-1,3)
        if graph==nil {
            ui.spacer(ctx,-1,PROFILER_GRAPH+4)
            ui.label(ctx,foot,axis,muted)
        } else if card==.Memory && capture==nil {
            // Under a shorter graph, what the memory of the GPU and of the process is of.
            drawing(g,ui.id(ctx,"profiler_graph",int(card)),ui.GROW,ui.fixed(PROFILER_GRAPH-9),graph,p,{.Passive})
            pools:=[3]u64{shown.counters.texture_bytes,shown.counters.geometry_bytes,shown.memory.process.private}
            colors:=[3]ui.Color{ui.tone(ctx,"profile_gpu"),ui.tone(ctx,"profile_cpu"),ui.tone(ctx,"profile_series")}
            total:=f32(max(pools[0]+pools[1]+pools[2],1))
            ui.spacer(ctx,-1,5)
            if ui.box(ctx,{width=ui.GROW,height=ui.fixed(4),gap=1}) {
                for pool,k in pools {
                    if ui.box(ctx,{width=ui.percent(f32(pool)/total*0.98),height=ui.GROW,fill=colors[k],radius=1}) {}
                }
            }
            profiler_card_keys(ctx,colors[:],{"tex","geo","cpu"},room)
        } else {
            drawing(g,ui.id(ctx,"profiler_graph",int(card)),ui.GROW,ui.fixed(PROFILER_GRAPH),graph,p,{.Passive})
            if card==.Cpu {
                colors:=profiler_cpu_colors(ctx)
                profiler_card_keys(ctx,colors[:],{"game","render","editor","rest"},room)
            } else {
                ui.spacer(ctx,-1,4)
                ui.label(ctx,foot,axis,muted,0,font=ui.FONT_MONO)
            }
        }
    }
}

// The colors of a graph and what they are of, under it: as many as the card has room for.
@(private)
profiler_card_keys :: proc(ctx:^ui.Context,colors:[]ui.Color,names:[]string,room:f32) {
    count,used:=0,f32(0)
    for name in names {
        used+=9+math.ceil(ui.text_width(&ctx.font,name,ui.metric(ctx,"font_axis")))+(7 if count>0 else 0)
        if used>room {break}
        count+=1
    }
    ui.spacer(ctx,-1,4)
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(14),gap=7,align_y=.Center}) {
        for name,k in names[:count] {
            if ui.box(ctx,{width=ui.FIT,height=ui.FIT,gap=3,align_y=.Center}) {
                if ui.box(ctx,{width=ui.fixed(6),height=ui.fixed(6),fill=colors[k],radius=1.5}) {}
                ui.label(ctx,name,ui.metric(ctx,"font_axis"),ui.tone(ctx,"text_muted"))
            }
        }
    }
}

// What a frozen frame over the budget took most over its usual time in: a
// click shows its tab with its group open.
@(private)
profiler_notice :: proc(s:^Session) {
    p:=s.profiler
    n:=p.notice
    if !n.shown {return}
    ctx:=s.gui.ctx
    id:=ui.id(ctx,"profiler_notice")
    it:=ui.interact(ctx,id,{.Focusable})
    name:=profiler_pass_name(&p.passes[n.index]) if n.pass else profiler_zone_name(&p.zones[n.index])
    if it.clicked {
        profiler_tab_set(s,.Gpu if n.pass else .Cpu)
        p.focus,p.focus_all=.None,false
        if n.pass {
            p.category_open+={p.passes[n.index].category}
        } else {
            part:=p.zones[n.index].part
            p.part_open[int(part) if part>=0 else len(PROFILE_PARTS)]=true
        }
    }
    bad:=p.shown.frame_ms>2*p.budget_ms
    warn:=ui.tone(ctx,"profile_warn")
    fill,stroke:=ui.color_alpha(warn,18),ui.color_alpha(warn,56)
    if bad {fill,stroke=ui.tone(ctx,"danger_surface"),ui.tone(ctx,"danger_stroke")}
    if it.hot {stroke=ui.color_alpha(stroke,150)}
    small:=ui.metric(ctx,"font_small")
    if ui.box(ctx,{id=id,width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),gap=7,padding={8,0,8,0},align_y=.Center,fill=fill,stroke=stroke,radius=ui.metric(ctx,"radius_control")}) {
        ui.label(ctx,fmt.tprintf("+%s ms",profiler_ms_text(n.over_ms)),ui.metric(ctx,"font_caption"),ui.tone(ctx,"danger_soft") if bad else warn,font=ui.FONT_MONO)
        ui.label(ctx,name,small,ui.tone(ctx,"text"),0,fade=true)
        ui.label(ctx,fmt.tprintf("usual %s",profiler_ms_text(n.usual_ms)),ui.metric(ctx,"font_caption"),ui.tone(ctx,"text_faint"),font=ui.FONT_MONO)
    }
}

// The title of a part of the panel that folds, with what it says at its right
// end: true when what it holds is to be built.
@(private)
profiler_fold :: proc(s:^Session,fold:Profiler_Fold,title,note:string,note_color:ui.Color={}) -> bool {
    p:=s.profiler
    ctx:=s.gui.ctx
    open:=fold in p.expanded
    if kit.collapsible(ctx,ui.id(ctx,"profiler_fold",int(fold)+1),title,&open,{note=note,note_color=note_color,width=p.width}).toggled {p.expanded~={fold}}
    return open
}

// What the capture shown says of all its frames, as profile.summary answers
// it: how it was measured, what it lacks, its frames against the budget, and
// what else to know. Nothing in it is of the frame shown.
@(private)
profiler_capture_reading :: proc(s:^Session,c:^Profile_Capture) {
    p:=s.profiler
    ctx:=s.gui.ctx
    r:=&c.reading
    small,caption:=ui.metric(ctx,"font_small"),ui.metric(ctx,"font_caption")
    whole:=r.losses=={}
    title:=fmt.tprintf("Capture %d, %s",c.id,c.label) if c.label!="" else fmt.tprintf("Capture %d",c.id)
    if !profiler_fold(s,.Capture,title,"comparable" if whole else "not comparable",{} if whole else ui.tone(ctx,"danger")) {return}
    ui.text(ctx,profiler_conditions_text(c.conditions),ui.prose(ctx,caption,ui.tone(ctx,"text_muted")),ui.GROW)
    for text in r.loss_texts {ui.text(ctx,text,ui.prose(ctx,small,ui.tone(ctx,"danger")),ui.GROW)}
    if len(c.frames)==0 {return}
    warn:=ui.tone(ctx,"profile_warn")
    profiler_counter(ctx,"Frames, mean",fmt.tprintf("%d, %s ms",len(c.frames),profiler_ms_text(f32(r.spread.mean))))
    profiler_counter(ctx,"p95, p99",fmt.tprintf("%s, %s ms",profiler_ms_text(f32(r.spread.p95)),profiler_ms_text(f32(r.spread.p99))))
    profiler_counter(ctx,"Worst frame",fmt.tprintf("%s ms at index %d",profiler_ms_text(f32(r.spread.max)),r.worst))
    over:=p.over
    profiler_counter(ctx,fmt.tprintf("Frames over %s ms",profiler_ms_text(f32(over.budget_ms))),fmt.tprintf("%d of %d",over.frames,len(c.frames)),warn if over.frames>0 else ui.Color{})
    if over.block_frames>0 {
        profiler_counter(ctx,"Longest block over it",fmt.tprintf("%s ms, %d from index %d",profiler_ms_text(f32(over.block_ms)),over.block_frames,over.block_first),warn)
    }
    if r.gpu_frames>0 {profiler_counter(ctx,"GPU mean",fmt.tprintf("%s ms of %d frames",profiler_ms_text(p.gpu_mean_ms),r.gpu_frames))}
    for note in r.notes {ui.text(ctx,note,ui.prose(ctx,caption,ui.tone(ctx,"text_muted")),ui.GROW)}
}

// How a capture was measured, in a line.
@(private)
profiler_conditions_text :: proc(k:Profile_Conditions) -> string {
    b:=strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&b,"%s, %d × %d",k.mode,k.render.x,k.render.y)
    if k.preset!="" {fmt.sbprintf(&b,", %s",k.preset)}
    if k.backend!="" {fmt.sbprintf(&b,", %s %s",k.backend,k.device)}
    return strings.to_string(b)
}

// The frame shown of the capture, as profile.frames answers it: where its
// wall time went, each wait by what it waited for, and what it took its time in.
@(private)
profiler_frame_reading :: proc(s:^Session,c:^Profile_Capture) {
    p:=s.profiler
    ctx:=s.gui.ctx
    if p.read_frame<0 || p.read_frame>=len(c.frames) {return}
    split:=p.split
    if !profiler_fold(s,.Frame,fmt.tprintf("Frame %d",p.read_frame),fmt.tprintf("%s ms",profiler_ms_text(f32(split.wall)))) {return}
    warn:=ui.tone(ctx,"profile_warn")
    f:=&c.frames[p.read_frame]
    profiler_counter(ctx,"Work in zones",fmt.tprintf("%s ms",profiler_ms_text(f32(split.work))))
    profiler_counter(ctx,"Waits",fmt.tprintf("%s ms",profiler_ms_text(f32(split.wait))))
    for wait in profiler_frame_waits(f) {profiler_counter(ctx,fmt.tprintf("    %s",wait.name),fmt.tprintf("%.3f ms",wait.ms))}
    profiler_counter(ctx,"Unknown",fmt.tprintf("%s ms",profiler_ms_text(f32(split.unknown))),warn if split.unknown>=max(split.work,PROFILE_CAUSE_MS) else ui.Color{})
    profiler_counter(ctx,"Workers, beside the wall time",fmt.tprintf("%s ms",profiler_ms_text(f32(split.parallel))))
    if f.transfers.lost>0 {profiler_counter(ctx,"Lost transfer events",fmt.tprintf("%d",f.transfers.lost),warn)}
    profiler_cause(s,c)
}

Profiler_Wait :: struct {name:string,ms:f64}

// What the main thread waited for in a frame of a capture, each by its name,
// in the temporary allocator: the frame slot of the GPU and the submission
// that held it, the image of the display, the job counters with the loop
// function that waited the longest, and the pacing. They sum to its waits.
@(private)
profiler_frame_waits :: proc(f:^Profile_Frame_Record) -> []Profiler_Wait {
    waits:=make([dynamic]Profiler_Wait,0,4,context.temp_allocator)
    switch {
    case f.waits.slot_ns+f.waits.image_ns<=0:
        // A frame whose renderer did not say which of the two it waited for.
        if f.wait_ms>0 {append(&waits,Profiler_Wait{"GPU slot or display",f64(f.wait_ms)})}
    case:
        if f.waits.submitted || f.waits.slot_ns>0 {
            name:="GPU slot"
            if f.waits.submitted {name=fmt.tprintf("GPU slot for frame %d",f.waited_frame) if f.waited_frame>=0 else "GPU slot, held outside the capture"}
            append(&waits,Profiler_Wait{name,f64(f.waits.slot_ns)/1e6})
        }
        if f.waits.image_ns>0 {append(&waits,Profiler_Wait{"Image of the display",f64(f.waits.image_ns)/1e6})}
    }
    if f.job_wait_ns>0 {
        name:="Job counters"
        // Those of the main thread come first, the longest first.
        if len(f.job_waits)>0 && f.job_waits[0].thread==0 {
            name=fmt.tprintf("Job counters, most in %s",f.job_waits[0].step) if f.job_waits[0].step!="" else "Job counters, outside a known step"
        }
        append(&waits,Profiler_Wait{name,f64(f.job_wait_ns)/1e6})
    }
    if f.pacing_ns>=500 {append(&waits,Profiler_Wait{"Pacing",f64(f.pacing_ns)/1e6})}
    return waits[:]
}

// Who declares the function a zone measures.
@(private)
profiler_owner_name :: proc "contextless" (owner:Profile_Owner,plugin:string) -> string {
    switch owner {
    case .Game:   return "game"
    case .Engine: return "engine"
    case .Plugin: return plugin
    }
    return ""
}

// Who owns the zone a cause names, as the capture says it: the panel may
// have no row of the zone, or one with its name cut.
@(private)
profiler_cause_owner :: proc "contextless" (c:^Profile_Capture,cause:Profile_Cause) -> string {
    if (cause.kind!=.Zone && cause.kind!=.Job_Wait) || cause.name<0 || cause.name>=len(c.owners) {return ""}
    return profiler_owner_name(c.owners[cause.name].owner,c.owners[cause.name].plugin)
}

// What the frame shown took its time in, as profile.frames answers it: a
// click shows its tab with its group open.
@(private)
profiler_cause :: proc(s:^Session,c:^Profile_Capture) {
    p:=s.profiler
    cause:=p.cause
    if cause.kind==.None {return}
    ctx:=s.gui.ctx
    name:string
    owner:=profiler_cause_owner(c,cause)
    row:=-1 // of the zones of the panel, when the frames it holds ran it
    switch cause.kind {
    case .Zone:
        name=c.names[cause.name]
        for &zone,i in p.zones[:p.zone_count] {
            if profiler_zone_name(&zone)==name[:min(len(name),PROFILER_NAME)] {row=i}
        }
    case .Job_Wait:
        name="Job wait"
        if cause.name>=0 {name=fmt.tprintf("Job wait in %s",c.names[cause.name])}
    case .Gpu_Wait:
        name="GPU slot or display"
    case .Pacing:  name="pacing"
    case .Unknown: name="unknown"
    case .None:
    }
    id:=ui.id(ctx,"profiler_cause")
    it:=ui.interact(ctx,id,{.Focusable})
    if it.clicked {
        profiler_tab_set(s,.Gpu if cause.kind==.Gpu_Wait else .Cpu)
        p.focus,p.focus_all=.None,false
        if row>=0 {
            part:=p.zones[row].part
            p.part_open[int(part) if part>=0 else len(PROFILE_PARTS)]=true
        }
    }
    bad:=p.shown.frame_ms>2*p.budget_ms
    warn:=ui.tone(ctx,"profile_warn")
    fill,stroke:=ui.color_alpha(warn,18),ui.color_alpha(warn,56)
    if bad {fill,stroke=ui.tone(ctx,"danger_surface"),ui.tone(ctx,"danger_stroke")}
    if it.hot {stroke=ui.color_alpha(stroke,150)}
    small,caption:=ui.metric(ctx,"font_small"),ui.metric(ctx,"font_caption")
    if ui.box(ctx,{id=id,width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),gap=7,padding={8,0,8,0},align_y=.Center,fill=fill,stroke=stroke,radius=ui.metric(ctx,"radius_control")}) {
        time:=fmt.tprintf("+%s ms",profiler_ms_text(f32(cause.ms-cause.usual_ms))) if cause.outlier else fmt.tprintf("%s ms",profiler_ms_text(f32(cause.ms)))
        ui.label(ctx,time,caption,ui.tone(ctx,"danger_soft") if bad else warn,font=ui.FONT_MONO)
        ui.label(ctx,name,small,ui.tone(ctx,"text"),0,fade=true)
        if owner!="" {ui.label(ctx,owner,caption,ui.tone(ctx,"text_faint"))}
        ui.label(ctx,"measured" if cause.confirmed else "hypothesis",caption,ui.tone(ctx,"text_muted"))
    }
    evidence,next:=profile_cause_text(c,cause)
    ui.text(ctx,evidence,ui.prose(ctx,caption,ui.tone(ctx,"text_body")),ui.GROW)
    ui.text(ctx,fmt.tprintf("Next: %s",next),ui.prose(ctx,caption,ui.tone(ctx,"text_muted")),ui.GROW)
}

// Reads the last load of each kind when it changed, and a few times a second
// while it loads: what profile.load answers of it, with the same notes.
@(private)
profiler_loads_read :: proc(s:^Session) {
    p:=s.profiler
    now:=s.gui.ctx.time
    manual:=false
    if st:=api_state(s);st!=nil {manual=st.manual}
    for &slot,kind in p.loads {
        record:=&s.app.load_profile.records[kind]
        if record.state==.None {slot={};continue}
        if slot.id==record.id && slot.state==record.state && slot.reading.control_frame==record.control_frame && (record.state!=.Loading || (now>=slot.at && now-slot.at<PROFILER_TEXT_SECONDS)) {continue}
        context.allocator=context.temp_allocator
        summary,found:=host.load_summary(s.app,kind,PROFILE_LOAD_TOP)
        if !found {slot={};continue}
        slot={id=record.id,state=record.state,at=now,reading=profile_load_reading(summary)}
        for note in profile_load_notes(summary,manual) {
            if slot.hidden>0 || slot.length+len(note)+1>len(slot.text) {slot.hidden+=1;continue}
            slot.length+=copy(slot.text[slot.length:],note)
            slot.text[slot.length]='\n'
            slot.length+=1
        }
    }
}

// The last load of the document, of Play and of a section: when it was ready
// and resident, its wall time apart from what its job workers summed, and the
// notes of profile.load.
@(private)
profiler_load_rows :: proc(s:^Session) {
    p:=s.profiler
    ctx:=s.gui.ctx
    profiler_loads_read(s)
    kit.section(ctx,"Loads")
    caption:=ui.metric(ctx,"font_caption")
    any:=false
    for &slot,kind in p.loads {
        if slot.state==.None {continue}
        any=true
        l:=slot.reading
        profiler_counter(ctx,fmt.tprintf("%v",kind),fmt.tprintf("%v",slot.state),ui.tone(ctx,"danger") if slot.state==.Failed else ui.Color{})
        profiler_counter(ctx,"    ready",fmt.tprintf("%.0f ms",l.ready_ms) if l.ready_ms>0 else "not yet")
        if l.control_frame>0 {
            profiler_counter(ctx,"    control with collision",fmt.tprintf("%.0f ms, frame %d",l.control_ms,l.control_frame))
        } else if kind==.Play {profiler_counter(ctx,"    control with collision","unobserved")}
        profiler_counter(ctx,"    resident",fmt.tprintf("%.0f ms",l.resident_ms) if l.resident_ms>0 else "not yet")
        profiler_counter(ctx,"    wall time",fmt.tprintf("%.0f ms",l.elapsed_ms))
        if l.summed_ms>0 {profiler_counter(ctx,"    summed over job workers",fmt.tprintf("%.0f ms",l.summed_ms))}
        notes:=string(slot.text[:slot.length])
        for note in strings.split_lines_iterator(&notes) {ui.text(ctx,note,ui.prose(ctx,caption,ui.tone(ctx,"text_muted")),ui.GROW)}
        if slot.hidden>0 {ui.label(ctx,fmt.tprintf("%d more notes in profile.load",slot.hidden),caption,ui.tone(ctx,"text_faint"))}
    }
    if !any {ui.label(ctx,"Nothing loaded yet",ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))}
}

// The tabs of the breakdown, the last one wider for its longer name.
@(private)
profiler_tabs :: proc(s:^Session,width:f32) {
    ctx:=s.gui.ctx
    names:=PROFILER_TAB_NAMES
    tab:=s.gui.layout.profiler_tab
    if kit.segments(ctx,ui.GROW,28) {
        for candidate in Profiler_Tab {
            look:=ui.Layout{width=ui.grow(),height=ui.fixed(24)}
            if candidate==.Counters {look.width=ui.percent(0.44)}
            if ui.button(ctx,ui.id(ctx,"profiler_tab",int(candidate)+1),{label=names[candidate],variant="tab",active=tab==candidate,size=ui.metric(ctx,"font_small"),center=true,layout=&look}).clicked {profiler_tab_set(s,candidate)}
        }
    }
}

// The card the breakdown is focused on, which a click frees it of, and what the focus hides.
@(private)
profiler_focus_row :: proc(s:^Session,hidden:int) {
    p:=s.profiler
    focus:=PROFILER_FOCUS
    if p.focus==.None || focus[p.focus].tab!=s.gui.layout.profiler_tab {return}
    ctx:=s.gui.ctx
    names:=PROFILER_CARD_NAMES
    caption:=ui.metric(ctx,"font_caption")
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(20),gap=6,align_y=.Center}) {
        ui.label(ctx,"Focus",caption,ui.tone(ctx,"text_faint"))
        if ui.button(ctx,ui.id(ctx,"profiler_focus_clear"),{label=names[p.focus],icon=.Cross,icon_after=true,icon_size=10,variant="toggle",active=true,height=20,size=caption}).clicked {profiler_focus_set(s,.None)}
        ui.spacer(ctx)
        if hidden>0 {
            label:="Hide the others" if p.focus_all else fmt.tprintf("%d more %s",hidden,"section" if hidden==1 else "sections")
            if ui.button(ctx,ui.id(ctx,"profiler_focus_all"),{label=label,variant="ghost",height=20,size=caption}).clicked {p.focus_all=!p.focus_all}
        }
    }
}

// ---------------------------------------------------------------- rows of the breakdown

Profiler_Row :: struct {
    name:string,
    note:string,     // after the name, fainter: who owns a zone, what a pass sent
    value,share:string,
    bar:f32,         // 0 to 1 of the row
    color:ui.Color,  // of its bar, and of its swatch when it has one
    swatch:bool,
    indent:int,
    idle:bool,       // a wait, not work: its name and its bar say so
    foldable,open:bool,
    over:string,     // frozen: what it took over its usual time; "": nothing to say
    tip:string,      // what it says more under the pointer
    right:^bool,     // set when a right click went down on it
    mono:bool,       // its name is code: in the monospaced font
}

// A row of the breakdown: a bar from its left edge behind its name and its
// numbers, so that the bars of the rows compare. Returns true when it was clicked.
@(private)
profiler_row :: proc(ctx:^ui.Context,id:ui.Id,r:Profiler_Row) -> (clicked:bool) {
    hot:bool
    if r.foldable {
        it:=ui.interact(ctx,id,{.Focusable})
        clicked,hot=it.clicked,it.hot
        if r.right!=nil {r.right^=it.right}
        if hot && r.tip!="" {ui.tooltip(ctx,r.tip)}
    } else if r.tip!="" {
        it:=ui.interact(ctx,id,{})
        if it.hot {ui.tooltip(ctx,r.tip)}
        if r.right!=nil {r.right^=it.right}
    }
    small,caption:=ui.metric(ctx,"font_small"),ui.metric(ctx,"font_caption")
    if ui.box(ctx,{id=id if r.foldable || r.tip!="" else 0,width=ui.GROW,height=ui.fixed(PROFILER_ROW),direction=.Stack,fill=ui.tone(ctx,"chip") if hot else {},radius=4}) {
        if r.bar>0 {
            tint:=ui.tone(ctx,"text_faint") if r.idle else r.color
            if ui.box(ctx,{width=ui.percent(clamp(r.bar,0.01,1)),height=ui.fixed(PROFILER_ROW-6),
                self_y=.Center,fill=ui.color_alpha(tint,56),radius=3}) {}
        }
        if ui.box(ctx,{width=ui.GROW,height=ui.GROW,gap=6,padding={6+f32(r.indent)*10,0,6,0},align_y=.Center}) {
            if r.foldable {ui.icon(ctx,.Chevron_Down if r.open else .Chevron_Right,ui.tone(ctx,"text_faint"),10)} else if r.indent==0 {ui.spacer(ctx,10,0)}
            if r.swatch {
                if ui.box(ctx,{width=ui.fixed(8),height=ui.fixed(8),fill=r.color,radius=2}) {}
            }
            font:=u8(ui.FONT_MONO if r.mono else ui.FONT_ITALIC if r.idle else ui.FONT_REGULAR)
            ui.label(ctx,r.name,small,ui.tone(ctx,"text_muted" if r.idle else "text_body"),0,font=font,fade=true)
            if r.note!="" {ui.label(ctx,r.note,caption,ui.tone(ctx,"text_muted"))}
            if r.over!="" {ui.label(ctx,r.over,caption,ui.tone(ctx,"profile_warn"),font=ui.FONT_MONO)}
            profiler_cell(ctx,r.value,44,small,ui.tone(ctx,"text"),ui.FONT_MONO)
            if r.share!="" {
                profiler_cell(ctx,r.share,42,caption,ui.tone(ctx,"text_muted"),ui.FONT_MONO)
            }
        }
    }
    return
}

@(private)
profiler_cell :: proc(ctx:^ui.Context,text:string,width,size:f32,color:ui.Color,font:u8=0) {
    ui.text(ctx,text,{size=size,color=color,font=font,align_x=.End,align_y=.Center},
            ui.fixed(width),ui.fixed(size+6))
}

// The head of the columns of a list of rows.
@(private)
profiler_columns :: proc(ctx:^ui.Context,name,value,share:string) {
    caption:=ui.metric(ctx,"font_caption")
    muted:=ui.tone(ctx,"text_muted")
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(20),gap=6,padding={22,0,6,0},align_y=.Center}) {
        ui.label(ctx,name,caption,muted,0)
        profiler_cell(ctx,value,44,caption,muted)
        if share!="" {profiler_cell(ctx,share,42,caption,muted)}
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(1),fill=ui.tone(ctx,"row_rule")}) {}
}

// A counter: its name and what it counts.
@(private)
profiler_counter :: proc(ctx:^ui.Context,name,value:string,color:ui.Color={}) {
    small:=ui.metric(ctx,"font_small")
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(PROFILER_ROW),gap=8,padding={6,0,6,0},align_y=.Center}) {
        ui.label(ctx,name,small,color if color!={} else ui.tone(ctx,"text_muted"),0,fade=true)
        ui.label(ctx,value,small,color if color!={} else ui.tone(ctx,"text"),font=ui.FONT_MONO)
    }
}

// A counter with what it has of its room, which turns to a warning past nine tenths.
@(private)
profiler_meter :: proc(ctx:^ui.Context,name,value:string,part:f32) {
    profiler_counter(ctx,name,value)
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(6),padding={6,0,6,2}}) {
        ui.progress(ctx,{value=clamp(part,0,1),width=ui.GROW,height=ui.fixed(4),fill=ui.tone(ctx,"profile_warn" if part>0.9 else "profile_gpu"),track=ui.tone(ctx,"chip_on"),radius=2})
    }
}

@(private)
profiler_over_text :: proc(p:^Live_Profiler,shown,usual:f32) -> string {
    if !p.paused || shown-usual<PROFILER_NOTICE_MS {return ""}
    return fmt.tprintf("+%s",profiler_ms_text(shown-usual))
}

@(private)
profiler_share_text :: proc(part,whole:f32) -> string {
    if whole<=0 {return ""}
    return fmt.tprintf("%.1f%%",clamp(part/whole,0,9.99)*100)
}

// All a pass sent to the GPU, each by its kind; the GPU may find the records
// of an indirect draw empty.
@(private)
profiler_commands_detail :: proc(c:rhi.Pass_Commands) -> string {
    return fmt.tprintf("draws %d, indirect draws %d with %d records, dispatches %d, indirect dispatches %d, pipeline binds %d, barriers %d",c.draws,c.indirect_draws,c.indirect_records,c.dispatches,c.indirect_dispatches,c.pipeline_binds,c.barriers)
}

// What a pass sent to the GPU: its draws, or its dispatches.
@(private)
profiler_commands_text :: proc(c:rhi.Pass_Commands) -> string {
    draws,dispatches:=c.draws+c.indirect_draws,c.dispatches+c.indirect_dispatches
    switch {
    case draws>0 && dispatches>0: return fmt.tprintf("%d draws, %d dispatches",draws,dispatches)
    case draws>0:      return fmt.tprintf("%d %s",draws,"draw" if draws==1 else "draws")
    case dispatches>0: return fmt.tprintf("%d %s",dispatches,"dispatch" if dispatches==1 else "dispatches")
    }
    return ""
}

// The GPU passes of the frame shown: a row a category, the one that took
// most first, which opens into its passes.
@(private)
profiler_gpu_rows :: proc(s:^Session) {
    p:=s.profiler
    ctx:=s.gui.ctx
    shown:=&p.shown
    filter:=profiler_filter_text(p)
    totals,usual:[Profiler_Category]f32
    counts:[Profiler_Category]int
    matched:bit_set[Profiler_Category;u16]
    for &pass,i in p.passes[:p.pass_count] {
        totals[pass.category]+=shown.pass_ms[i]
        usual[pass.category]+=p.usual.pass_ms[i]
        counts[pass.category]+=1
        if profiler_filter_shows(filter,false,profiler_pass_name(&pass)) {matched+={pass.category}}
    }
    kit.section(ctx,"GPU passes",fmt.tprintf("%s ms",profiler_ms_text(shown.gpu_ms)))
    if p.pass_count==0 {
        ui.label(ctx,"The GPU reported no passes yet",ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))
        return
    }
    order:[len(Profiler_Category)]Profiler_Category
    count:=0
    for category in Profiler_Category {
        if counts[category]==0 {continue}
        at:=count
        for at>0 && totals[order[at-1]]<totals[category] {order[at]=order[at-1];at-=1}
        order[at]=category
        count+=1
    }
    largest:=max(totals[order[0]],1e-6)
    names,colors:=PROFILER_CATEGORY_NAMES,PROFILER_CATEGORY_COLORS
    profiler_columns(ctx,"Pass","ms","% GPU")
    any:=false
    for category in order[:count] {
        // A category the filter names lists all its passes; else those it names.
        whole:=profiler_filter_shows(filter,false,names[category])
        if !whole && category not_in matched {continue}
        any=true
        open:=category in p.category_open || filter!=""
        if profiler_row(ctx,ui.id(ctx,"profiler_category",int(category)+1),{name=names[category],value=profiler_ms_text(totals[category]),share=profiler_share_text(totals[category],shown.gpu_ms),
            bar=totals[category]/largest,color=colors[category],swatch=true,foldable=true,open=open,over=profiler_over_text(p,totals[category],usual[category])}) {
            p.category_open~={category}
        }
        if !open {continue}
        passes:[PROFILER_PASSES]int
        listed:=0
        for &pass,i in p.passes[:p.pass_count] {
            if pass.category!=category || !profiler_filter_shows(filter,whole,profiler_pass_name(&pass)) {continue}
            at:=listed
            for at>0 && shown.pass_ms[passes[at-1]]<shown.pass_ms[i] {passes[at]=passes[at-1];at-=1}
            passes[at]=i
            listed+=1
        }
        for i in passes[:listed] {
            pass:=&p.passes[i]
            right:bool
            profiler_row(ctx,ui.id(ctx,"profiler_pass",i+1),{right=&right,name=profiler_pass_name(pass),note=profiler_commands_text(pass.commands),value=profiler_ms_text(shown.pass_ms[i]),share=profiler_share_text(shown.pass_ms[i],shown.gpu_ms),
                bar=shown.pass_ms[i]/largest,color=colors[category],indent=2,over=profiler_over_text(p,shown.pass_ms[i],p.usual.pass_ms[i]),tip=profiler_pass_text(p,i)})
            if right {profiler_row_menu_open(p,ctx,.Pass,i)}
        }
    }
    if !any {profiler_filter_none(ctx,"No pass matches the filter")}
    profiler_row_menu(s)
}

@(private)
profiler_row_menu_open :: proc(p:^Live_Profiler,ctx:^ui.Context,menu:Profiler_Menu,index:int) {
    p.menu,p.menu_index=menu,index
    ui.popup_open(ctx,ui.id(ctx,"profiler_row_menu"),{ctx.pointer.x,ctx.pointer.y,0,0})
}

// What a right click on a zone, a part or a pass offers: the row as a line
// of text on the clipboard, for an issue or an agent, the filter set to its
// name, and for a zone or a part, leaving its own time out of the totals of
// the panel and of the answers (profile.ignore) or taking it back.
@(private)
profiler_row_menu :: proc(s:^Session) {
    p:=s.profiler
    ctx:=s.gui.ctx
    if ui.popup(ctx,ui.id(ctx,"profiler_row_menu"),{min_width=180}) {
        parts:=PROFILE_PARTS
        count:=[Profiler_Menu]int{.Zone=p.zone_count,.Pass=p.pass_count,.Part=len(parts),.Function=p.function_count}
        if p.menu_index>=count[p.menu] {ui.popup_close(ctx);return}
        name,text:string
        switch p.menu {
        case .Zone: name,text=profiler_zone_name(&p.zones[p.menu_index]),profiler_zone_text(p,p.menu_index)
        case .Pass: name,text=profiler_pass_name(&p.passes[p.menu_index]),profiler_pass_text(p,p.menu_index)
        case .Part: name,text=parts[p.menu_index],profiler_part_text(p,p.menu_index)
        case .Function:
            f:=&p.functions[p.menu_index]
            name,text=string(f.name[:f.length]),profiler_function_text(p,p.menu_index)
        }
        if ui.menu_item(ctx,ui.id(ctx,"profiler_row_copy"),"Copy",{icon=.Copy}) {
            if s.app==nil || !platform.clipboard_set(s.app.platform,text) {notify(s,"The row does not fit in the clipboard")}
        }
        if ui.menu_item(ctx,ui.id(ctx,"profiler_row_filter"),"Filter to this name",{icon=.Filter}) {
            p.filter_length=copy(p.filter[:],name)
        }
        if p.menu==.Zone {
            // Functions lists the samples taken inside it (profile.samples zone).
            if ui.menu_item(ctx,ui.id(ctx,"profiler_row_functions"),"Functions inside it",{icon=.Filter}) {
                p.functions_zone_length=copy(p.functions_zone[:],name)
            }
        }
        if p.menu!=.Pass {
            ignored:=profile_is_ignored(&s.profiles,name)
            if ui.menu_item(ctx,ui.id(ctx,"profiler_row_ignore"),"Include in totals" if ignored else "Ignore in totals",{icon=.Eye if ignored else .Eye_Off}) {
                if !profile_ignore(&s.profiles,name,!ignored) {notify(s,fmt.tprintf("At most %d names are left out of the totals at once",PROFILE_IGNORED))}
            }
        }
    }
}

// Of the frame shown, the zones and parts Profiles.ignored names, and the
// frame less their own time: a part's own time is what the zones right
// inside it did not take.
@(private)
profiler_ignored_read :: proc(s:^Session) {
    p:=s.profiler
    shown:=&p.shown
    parts:=PROFILE_PARTS
    p.whole_ms=shown.frame_ms
    for &zone,i in p.zones[:p.zone_count] {
        p.zone_ignored[i]=s.profiles.ignored_count>0 && profile_is_ignored(&s.profiles,profiler_zone_name(&zone))
        if p.zone_ignored[i] {p.whole_ms-=shown.zone_self[i]}
    }
    for name,part in parts {
        p.part_ignored[part]=s.profiles.ignored_count>0 && profile_is_ignored(&s.profiles,name)
        if p.part_ignored[part] {p.whole_ms-=profiler_part_self(p,part)}
    }
}

// What a part took besides the zones right inside it.
@(private)
profiler_part_self :: proc "contextless" (p:^Live_Profiler,part:int) -> f32 {
    own:=p.shown.part_ms[part]
    for &zone,i in p.zones[:p.zone_count] {
        if int(zone.part)==part && zone.depth==2 {own-=p.shown.zone_total[i]}
    }
    return max(own,0)
}

// A part of the frame shown as a line of text: its time and its share.
@(private)
profiler_part_text :: proc(p:^Live_Profiler,part:int) -> string {
    parts:=PROFILE_PARTS
    ms:=p.shown.part_ms[part]
    return fmt.tprintf("%s: %s ms%s %s",parts[part],profiler_ms_text(ms),profiler_share_suffix(ms,p.whole_ms),profiler_whole_text(p))
}

// What the shares of the main thread divide: the frame, less what is ignored.
@(private)
profiler_whole_text :: proc "contextless" (p:^Live_Profiler) -> string {
    if p.whole_ms!=p.shown.frame_ms {return "of the frame less what is ignored"}
    return "of the frame"
}

// A time of the main thread as its column shows it: ms, or its share of the whole.
@(private)
profiler_time_text :: proc(p:^Live_Profiler,shares:bool,ms:f32) -> string {
    if !shares {return profiler_ms_text(ms)}
    text:=profiler_share_text(ms,p.whole_ms)
    return text if text!="" else "-"
}

// A pass of the frame shown as a line of text: its time, its share of the GPU and what it sent.
@(private)
profiler_pass_text :: proc(p:^Live_Profiler,i:int) -> string {
    pass:=&p.passes[i]
    ms:=p.shown.pass_ms[i]
    return fmt.tprintf("%s: %s ms%s of the GPU; %s",profiler_pass_name(pass),profiler_ms_text(ms),profiler_share_suffix(ms,p.shown.gpu_ms),profiler_commands_detail(pass.commands))
}

// The filter of the zones and the passes; empty: all of them.
@(private)
profiler_filter_text :: proc "contextless" (p:^Live_Profiler) -> string {return string(p.filter[:p.filter_length])}

// Whether a row of name shows under filter: whole, its part or category matched it.
@(private)
profiler_filter_shows :: proc(filter:string,whole:bool,name:string) -> bool {return filter=="" || whole || base.contains_fold(name,filter)}

@(private)
profiler_filter_none :: proc(ctx:^ui.Context,text:string) {
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(PROFILER_ROW),padding={22,0,6,0},align_y=.Center}) {
        ui.label(ctx,text,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))
    }
}

// The frame as one bar: what the main thread worked on, then what it waited
// for, with the budget marked across it.
@(private)
profiler_frame_bar :: proc(s:^Session) {
    p:=s.profiler
    ctx:=s.gui.ctx
    shown:=&p.shown
    kit.section(ctx,"Frame",fmt.tprintf("%s of %s ms",profiler_ms_text(shown.frame_ms),profiler_ms_text(p.budget_ms)))
    colors:=profiler_cpu_colors(ctx)
    idle:=ui.tone(ctx,"text_faint")
    parts:=profiler_frame_parts(shown)
    fills:=[7]ui.Color{colors[0],colors[1],colors[2],colors[3],ui.color_alpha(idle,140),ui.color_alpha(idle,90),ui.color_alpha(idle,45)}
    names:=PROFILER_FRAME_PARTS
    total:f32
    for part in parts {total+=part}
    scale:=max(total,p.budget_ms*1.1,1e-6)
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(16),direction=.Stack,padding={6,0,6,0}}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(10),self_y=.Center,fill=ui.tone(ctx,"well"),radius=2,clip_x=true}) {
            for part,k in parts {
                if part<=0 {continue}
                if ui.box(ctx,{width=ui.percent(part/scale),height=ui.GROW,fill=fills[k]}) {}
            }
        }
        if ui.box(ctx,{width=ui.GROW,height=ui.GROW}) {
            if ui.box(ctx,{width=ui.percent(clamp(p.budget_ms/scale,0,1)),height=ui.GROW}) {}
            if ui.box(ctx,{width=ui.fixed(1),height=ui.GROW,fill=ui.tone(ctx,"text")}) {}
        }
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Wrap,gap=8,padding={6,2,6,4}}) {
        for name,k in names {
            // The work always, a wait when the frame had it.
            if k>=4 && parts[k]<0.005 {continue}
            if ui.box(ctx,{width=ui.FIT,height=ui.fixed(16),gap=4,align_y=.Center}) {
                if ui.box(ctx,{width=ui.fixed(7),height=ui.fixed(7),fill=fills[k],radius=1.5}) {}
                ui.label(ctx,name,ui.metric(ctx,"font_caption"),ui.tone(ctx,"text_faint"))
                ui.label(ctx,profiler_ms_text(parts[k]),ui.metric(ctx,"font_caption"),ui.tone(ctx,"text_muted"),font=ui.FONT_MONO)
            }
        }
    }
}

// The main thread: the parts of the frame, the one that took most first, each
// opening into the zones that ran under it. The waits of the frame are not
// work, and say what they wait for.
@(private)
profiler_zone_rows :: proc(s:^Session) {
    p:=s.profiler
    ctx:=s.gui.ctx
    shown:=&p.shown
    kit.section(ctx,"Main thread",fmt.tprintf("%s ms of work",profiler_ms_text(shown.cpu_ms)))
    parts:=PROFILE_PARTS
    order:[len(PROFILE_PARTS)]int
    for &part,i in order {part=i}
    for i in 1..<len(order) {
        for at:=i;at>0 && shown.part_ms[order[at-1]]<shown.part_ms[order[at]];at-=1 {order[at-1],order[at]=order[at],order[at-1]}
    }
    largest:=max(shown.part_ms[order[0]],1e-6)
    shares:=s.gui.layout.profiler_shares
    profiler_columns(ctx,"Zone","Self","Total")
    if s.profiles.ignored_count>0 {
        caption:=ui.metric(ctx,"font_caption")
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(20),gap=6,padding={22,0,6,0},align_y=.Center}) {
            count:=s.profiles.ignored_count
            ui.label(ctx,fmt.tprintf("%d %s left out of the totals",count,"name" if count==1 else "names"),caption,ui.tone(ctx,"text_faint"),0)
            if ui.button(ctx,ui.id(ctx,"profiler_include_all"),{label="Include all",variant="ghost",height=20,size=caption}).clicked {profile_include_all(&s.profiles)}
        }
    }
    cpu,series:=ui.tone(ctx,"profile_cpu"),ui.tone(ctx,"profile_series")
    filter:=profiler_filter_text(p)
    renderer:=[?]string{"prepare","gpu wait","image wait","record","submit"}
    any:=false
    for part in order {
        total:=shown.part_ms[part]
        children:=part==PROFILER_PART_RENDER
        for &zone in p.zones[:p.zone_count] {children||=int(zone.part)==part}
        if total<=0 && !children {continue}
        // A part the filter names lists all it holds; else the rows of it the filter names.
        whole:=profiler_filter_shows(filter,false,parts[part])
        matched:=whole
        for &zone,i in p.zones[:p.zone_count] {matched||=int(zone.part)==part && shown.zone_total[i]>0 && profiler_filter_shows(filter,false,profiler_zone_name(&zone))}
        if part==PROFILER_PART_RENDER {
            for name in renderer {matched||=profiler_filter_shows(filter,false,name)}
        }
        if !matched {continue}
        any=true
        open:=p.part_open[part] || filter!=""
        pacing:=part==PROFILER_PART_PACING
        left:=p.part_ignored[part]
        right:bool
        if profiler_row(ctx,ui.id(ctx,"profiler_part",part+1),{right=&right,name=parts[part],note="ignored in totals" if left else "the frame limit or the display" if pacing else "",value="",share=profiler_time_text(p,shares,total),bar=total/largest,color=cpu,idle=pacing || left,
            foldable=children,open=open,over="" if left else profiler_over_text(p,total,p.usual.part_ms[part]),tip="" if children else profiler_part_text(p,part)}) {
            p.part_open[part]=!p.part_open[part]
        }
        if right {profiler_row_menu_open(p,ctx,.Part,part)}
        if !open || !children {continue}
        if part==PROFILER_PART_RENDER {
            // Not zones: what the renderer measures of its own frame.
            slot:=max(shown.wait_ms-shown.image_ms,0)
            rows:=[len(renderer)]Profiler_Row{
                {name=renderer[0],share=profiler_time_text(p,shares,shown.prepare_ms),bar=shown.prepare_ms/largest},
                {name=renderer[1],note="a frame slot of the GPU",share=profiler_time_text(p,shares,slot),bar=slot/largest,idle=true},
                {name=renderer[2],note="an image of the display",share=profiler_time_text(p,shares,shown.image_ms),bar=shown.image_ms/largest,idle=true},
                {name=renderer[3],share=profiler_time_text(p,shares,shown.record_ms),bar=shown.record_ms/largest},
                {name=renderer[4],share=profiler_time_text(p,shares,shown.end_ms),bar=shown.end_ms/largest},
            }
            for &r,k in rows {
                if k==2 && shown.image_ms<=0 || !profiler_filter_shows(filter,whole,r.name) {continue}
                r.color,r.indent=series,2
                profiler_row(ctx,0,r)
            }
        }
        profiler_zones_of(p,ctx,part,largest,"" if whole else filter,shares)
    }
    // The zones under none of the parts.
    stray,whole:=false,profiler_filter_shows(filter,false,"other")
    for &zone,i in p.zones[:p.zone_count] {stray||=zone.part<0 && shown.zone_total[i]>0 && profiler_filter_shows(filter,whole,profiler_zone_name(&zone))}
    if stray {
        any=true
        open:=p.part_open[len(PROFILE_PARTS)] || filter!=""
        if profiler_row(ctx,ui.id(ctx,"profiler_part",len(PROFILE_PARTS)+1),{name="other",value="",share="",color=cpu,foldable=true,open=open}) {p.part_open[len(PROFILE_PARTS)]=!p.part_open[len(PROFILE_PARTS)]}
        if open {profiler_zones_of(p,ctx,-1,largest,"" if whole else filter,shares)}
    }
    if !any {profiler_filter_none(ctx,"No zone matches the filter")}
    profiler_row_menu(s)
    if c:=profile_find(s,p.capture);p.capture!=0 && c!=nil && (c.sampled || c.sampling_failed) {profiler_function_rows(s,c)}
}

// The threads whose samples Functions lists.
Profiler_Thread :: enum u8 {Both,Main,Workers}
PROFILER_THREAD_NAMES :: [Profiler_Thread]string{.Both="",.Main="main",.Workers="workers"}

// The functions the stacks a capture sampled spent their time in, the most
// first, as profile.samples gives them for the whole capture.
@(private)
profiler_function_rows :: proc(s:^Session,c:^Profile_Capture) {
    p:=s.profiler
    ctx:=s.gui.ctx
    // Named once a capture: names taken before a reload of the code stay right.
    if p.functions_capture!=c.id && profile_code_reloaded(s,c) {
        kit.section(ctx,"Functions","")
        ui.label(ctx,"The code was reloaded after this capture began: capture again to name its functions",ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))
        return
    }
    // The rows are read again when the capture, the threads, the zone or what is ignored changes.
    zone:=string(p.functions_zone[:p.functions_zone_length])
    ignored:=profile_ignored_names(&s.profiles)
    key:=base.hash64(transmute([]u8)zone)
    for name in ignored {key=base.hash64(transmute([]u8)name,key)}
    if p.functions_capture!=c.id || p.functions_thread_read!=p.functions_thread || p.functions_read_key!=key {
        p.functions_capture,p.functions_thread_read,p.functions_read_key,p.function_count,p.function_samples=c.id,p.functions_thread,key,0,0
        p.function_lost,p.function_stopped_us,p.functions_error_length=0,0,0
        threads:=PROFILER_THREAD_NAMES
        p.function_open,p.instructions_of=0,0
        symbols:platform.Sampler_Symbols
        context.user_ptr=profile_symbols_open(&symbols)
        out,error:=profile_samples_out(c,zone,threads[p.functions_thread],PROFILER_FUNCTIONS,profile_symbolize,ignored)
        platform.sampler_symbols_close(&symbols)
        context.user_ptr=nil
        p.functions_error_length=u8(copy(p.functions_error[:],error))
        if error=="" {
            p.function_samples,p.function_lost,p.function_stopped_us=out.samples,out.lost,out.stopped_us
            for f in out.functions {
                row:=&p.functions[p.function_count]
                row.length=u16(copy(row.name[:],f.name))
                row.cut=len(f.name)>len(row.name)
                place:=fmt.tprintf("%s:%d",f.file,f.line) if f.file!="" else ""
                if len(place)>len(row.place) {
                    // The end that fits, from a folder on: the file and its line.
                    cut:=len(place)-(len(row.place)-3)
                    for cut<len(place) && place[cut-1]!='/' && place[cut-1]!='\\' {cut+=1}
                    place=fmt.tprintf("...%s",place[cut:])
                }
                row.place_length=u8(copy(row.place[:],place))
                row.self,row.inclusive,row.self_ms=f.self,f.inclusive,f.self_ms
                p.function_count+=1
            }
        }
    }
    // What sampling lost and what it cost the threads, as profile.samples says them.
    cost:=fmt.tprintf(", %d lost",p.function_lost) if p.function_lost>0 else ""
    if p.function_stopped_us>0 {cost=fmt.tprintf("%s, %.0f µs stopped each",cost,p.function_stopped_us)}
    kit.section(ctx,"Functions",fmt.tprintf("%d samples%s",p.function_samples,cost))
    small:=ui.metric(ctx,"font_small")
    if zone!="" {
        // Inside one zone, which the menu of a zone picked: a click takes all back.
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(22),gap=6,align_y=.Center}) {
            ui.label(ctx,fmt.tprintf("Inside %s",zone),small,ui.tone(ctx,"text_muted"),0,fade=true)
            if ui.button(ctx,ui.id(ctx,"profiler_functions_all"),{label="All",size=small,tip="The samples of the whole capture"}).clicked {p.functions_zone_length=0}
        }
    }
    if p.functions_error_length>0 && (!c.sampled || zone!="") {
        ui.label(ctx,string(p.functions_error[:p.functions_error_length]),small,ui.tone(ctx,"text_faint"),0)
        return
    }
    // Of which threads: both, the main one or the workers, as profile.samples thread.
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(24),gap=4,align_y=.Center}) {
        labels:=[Profiler_Thread]string{.Both="Both",.Main="Main",.Workers="Workers"}
        for label,thread in labels {
            if ui.button(ctx,ui.id(ctx,"profiler_functions_thread",int(thread)),{label=label,active=p.functions_thread==thread,variant="toggle",size=small}).clicked {p.functions_thread=thread}
        }
    }
    if p.function_count==0 {
        ui.label(ctx,"No sample named a function",small,ui.tone(ctx,"text_faint"))
        return
    }
    profiler_columns(ctx,"Function","ms","Self")
    largest:=f32(max(p.functions[0].self,1))
    filter:=profiler_filter_text(p)
    shown:=0
    for &f,i in p.functions[:p.function_count] {
        name:=string(f.name[:f.length])
        if !profiler_filter_shows(filter,false,name) {continue}
        shown+=1
        open:=p.function_open==i+1
        right:bool
        // Open: its instructions under it; a function with no self sample has none.
        if profiler_row(ctx,ui.id(ctx,"profiler_function",i+1),{right=&right,name=name,value=profiler_ms_text(f.self_ms),share=profiler_share_text(f32(f.self),f32(p.function_samples)),
            bar=f32(f.self)/largest,color=ui.tone(ctx,"profile_series"),foldable=f.self>0,open=open,tip=profiler_function_text(p,i)}) {
            p.function_open=0 if open else i+1
        }
        if right {profiler_row_menu_open(p,ctx,.Function,i)}
        if p.function_open==i+1 {profiler_instruction_rows(s,c,i)}
    }
    if shown==0 {profiler_filter_none(ctx,"No function matches the filter")}
}

// A function of Functions as a line of text: its tooltip and what Copy takes.
@(private)
profiler_function_text :: proc(p:^Live_Profiler,i:int) -> string {
    f:=&p.functions[i]
    place:=string(f.place[:f.place_length])
    return fmt.tprintf("%s: %d samples on top (%s ms a frame, %s), %d with what it calls%s%s",string(f.name[:f.length]),f.self,profiler_ms_text(f.self_ms),
        profiler_share_text(f32(f.self),f32(p.function_samples)),f.inclusive,"; " if place!="" else "",place)
}

// The hottest instructions of the function of row index, under it: where in
// its code its self samples stopped.
@(private)
profiler_instruction_rows :: proc(s:^Session,c:^Profile_Capture,index:int) {
    p:=s.profiler
    ctx:=s.gui.ctx
    f:=&p.functions[index]
    if p.instructions_of!=index+1 {
        p.instructions_of=index+1
        if profile_code_reloaded(s,c) {
            profiler_instructions_take(p,{},f.self_ms,profile_code_reloaded_text(c))
        } else {
            symbols:platform.Sampler_Symbols
            context.user_ptr=profile_symbols_open(&symbols)
            // Of the threads the function list is of.
            threads:=PROFILER_THREAD_NAMES
            out,error:=profile_instructions_out(c,string(f.name[:f.length]),"",threads[p.functions_thread],PROFILER_INSTRUCTIONS,profile_symbolize,profile_code_of)
            platform.sampler_symbols_close(&symbols)
            context.user_ptr=nil
            if f.cut {error=fmt.tprintf("Its name is longer than %d bytes, all profile.instructions takes",PROFILER_FUNCTION_NAME)}
            profiler_instructions_take(p,out,f.self_ms,error)
            p.relative_count=0
            if !f.cut {
                context.user_ptr=profile_symbols_open(&symbols)
                callers,callees,_:=profile_samples_edges(c,"",threads[p.functions_thread],string(f.name[:f.length]),PROFILER_RELATIVES,profile_symbolize)
                platform.sampler_symbols_close(&symbols)
                context.user_ptr=nil
                for list,k in ([2][]Api_Profile_Edge{callers,callees}) {
                    for e in list {
                        r:=&p.relatives[p.relative_count]
                        r.length=u8(copy(r.name[:],e.name))
                        r.callee,r.samples,r.share=k==1,e.samples,e.share
                        p.relative_count+=1
                    }
                }
            }
        }
    }
    small,caption:=ui.metric(ctx,"font_small"),ui.metric(ctx,"font_caption")
    // Who calls it and what it calls, before where its own time went.
    for &r,i in p.relatives[:p.relative_count] {
        name:=string(r.name[:r.length])
        profiler_row(ctx,ui.id(ctx,"profiler_relative",i+1),{name=name,note="it calls" if r.callee else "calls it",indent=2,
            share=profiler_share_text(r.share,1),bar=r.share,color=ui.tone(ctx,"text_faint"),
            tip=fmt.tprintf("%s %s in %d of the stacks with it",name,"is called by it" if r.callee else "calls it",r.samples)})
    }
    if p.instruction_error_length>0 {
        if ui.box(ctx,{width=ui.GROW,padding={32,2,6,4}}) {
            ui.label(ctx,string(p.instruction_error[:p.instruction_error_length]),caption,ui.tone(ctx,"text_faint"),0)
        }
        return
    }
    largest:=1
    for instruction in p.instructions[:p.instruction_count] {largest=max(largest,instruction.samples)}
    for &instruction,i in p.instructions[:p.instruction_count] {
        text:=string(instruction.text[:instruction.length])
        at:=fmt.tprintf("+0x%x",instruction.offset) if p.instruction_pieces<=1 else fmt.tprintf("%d+0x%x",instruction.piece,instruction.offset)
        share:=f32(instruction.samples)/f32(max(p.instruction_samples,1))
        line:=fmt.tprintf(", line %d",instruction.line) if instruction.line>0 else ""
        profiler_row(ctx,ui.id(ctx,"profiler_instruction",i+1),{name=text,note=at,mono=true,indent=2,
            value=profiler_ms_text(f.self_ms*share),share=profiler_share_text(f32(instruction.samples),f32(p.instruction_samples)),
            bar=f32(instruction.samples)/f32(largest),color=ui.tone(ctx,"profile_series"),
            tip=fmt.tprintf("%s at %s%s: %d of the %d samples of the function that stopped in it",text,at,line,instruction.samples,p.instruction_samples)})
    }
    if p.instruction_outside>0 {
        if ui.box(ctx,{width=ui.GROW,padding={32,2,6,4}}) {
            ui.label(ctx,fmt.tprintf("%d samples between instruction starts or in code without unwind data",p.instruction_outside),small,ui.tone(ctx,"text_faint"),0)
        }
    }
}

// Keeps what profile.instructions gave for the function open, or why it gave
// nothing: the hottest PROFILER_INSTRUCTIONS, in the order of the code, and
// only those a sample stopped at (a top larger than them fills up with cold ones).
profiler_instructions_take :: proc(p:^Live_Profiler,out:Api_Profile_Instructions,self_ms:f32,error:string) {
    p.instruction_count,p.instruction_error_length=0,0
    p.instruction_samples,p.instruction_outside,p.instruction_pieces=out.samples,out.outside,out.pieces
    if error!="" {
        p.instruction_error_length=u8(copy(p.instruction_error[:],error))
        return
    }
    for instruction in out.instructions {
        if p.instruction_count==PROFILER_INSTRUCTIONS {break}
        if instruction.samples==0 {continue}
        row:=&p.instructions[p.instruction_count]
        row.length=u8(copy(row.text[:],instruction.text))
        row.piece,row.offset,row.line,row.samples=instruction.piece,instruction.offset,instruction.line,instruction.samples
        p.instruction_count+=1
    }
}

// The rows of the zones that ran under a part in the frame shown, by their
// own time, the most first: what the zones inside one took counts in them
// alone, so the rows of a part never sum to more than it. A filter leaves
// out those whose names do not hold it.
@(private)
profiler_zone_order :: proc(p:^Live_Profiler,part:int,zones:^[PROFILER_ZONES]int,filter:="") -> (listed:int) {
    shown:=&p.shown
    for &zone,i in p.zones[:p.zone_count] {
        if int(zone.part)!=part || shown.zone_total[i]<=0 || !profiler_filter_shows(filter,false,profiler_zone_name(&zone)) {continue}
        at:=listed
        for at>0 && shown.zone_self[zones[at-1]]<shown.zone_self[i] {zones[at]=zones[at-1];at-=1}
        zones[at]=i
        listed+=1
    }
    return
}

@(private)
profiler_zones_of :: proc(p:^Live_Profiler,ctx:^ui.Context,part:int,largest:f32,filter:string,shares:=false) {
    shown:=&p.shown
    zones:[PROFILER_ZONES]int
    listed:=profiler_zone_order(p,part,&zones,filter)
    series:=ui.tone(ctx,"profile_series")
    for i in zones[:listed] {
        zone:=&p.zones[i]
        name:=profiler_zone_name(zone)
        // A wait for a job counter is no work of the zone around it.
        idle:=name==jobs.WAIT_ZONE
        // Ignored, it shows apart as a wait does, and says so where its own time was.
        left:=p.zone_ignored[i]
        right:bool
        profiler_row(ctx,ui.id(ctx,"profiler_zone",i+1),{right=&right,name=name,note="a job counter" if idle else profiler_owner_name(zone.owner,string(zone.plugin[:zone.plugin_length])),tip=profiler_zone_text(p,i),
            value="ignored" if left else "" if idle else profiler_time_text(p,shares,shown.zone_self[i]),share=profiler_time_text(p,shares,shown.zone_total[i]),
            bar=(shown.zone_total[i] if idle else shown.zone_self[i])/largest,color=series,indent=2+clamp(int(zone.depth)-2,0,2),idle=idle || left,
            over="" if idle || left else profiler_over_text(p,shown.zone_self[i],p.usual.zone_self[i])})
        if right {profiler_row_menu_open(p,ctx,.Zone,i)}
    }
}

// A zone of the frame shown as a line of text: its own and whole time, each
// with its share of the frame less what is ignored, as the share and
// total_share of profile.summary.
@(private)
profiler_zone_text :: proc(p:^Live_Profiler,i:int) -> string {
    zone:=&p.zones[i]
    shown:=&p.shown
    owner:=profiler_owner_name(zone.owner,string(zone.plugin[:zone.plugin_length]))
    ignored:=" (ignored in totals)" if p.zone_ignored[i] else ""
    place:=string(zone.place[:zone.place_length])
    return fmt.tprintf("%s%s%s: self %s ms%s; total %s ms%s %s%s",profiler_zone_name(zone),fmt.tprintf(" (%s)",owner) if owner!="" else "",ignored,
        profiler_ms_text(shown.zone_self[i]),profiler_share_suffix(shown.zone_self[i],p.whole_ms),profiler_ms_text(shown.zone_total[i]),profiler_share_suffix(shown.zone_total[i],p.whole_ms),profiler_whole_text(p),
        fmt.tprintf("; %s",place) if place!="" else "")
}

// ", 12.5%" of whole; nothing when there is no whole to share.
@(private)
profiler_share_suffix :: proc(part,whole:f32) -> string {
    text:=profiler_share_text(part,whole)
    return fmt.tprintf(", %s",text) if text!="" else ""
}

// The other threads of the job system: what each spent in jobs in the frame shown.
@(private)
profiler_worker_rows :: proc(s:^Session) {
    p:=s.profiler
    ctx:=s.gui.ctx
    shown:=&p.shown
    kit.section(ctx,"Workers",fmt.tprintf("%s ms in %d jobs",profiler_ms_text(shown.worker_ms),shown.jobs))
    if shown.job_wait_ms>0 {profiler_row(ctx,0,{name="Main waiting for jobs",value=profiler_ms_text(shown.job_wait_ms)})}
    if c:=profile_find(s,p.capture);p.capture!=0 && c!=nil && int(shown.number)<len(c.frames) {
        waits:=c.frames[shown.number].job_waits
        for w in waits[:min(6,len(waits))] {
            caller:=w.step if w.step!="" else "unknown step"
            profiler_counter(ctx,fmt.tprintf("T%d / %s",w.thread,caller),fmt.tprintf("%.3f ms",f64(w.ns)/1e6))
        }
        if len(waits)>6 {profiler_counter(ctx,"More counter waits",fmt.tprintf("%d",len(waits)-6))}
    }
    if p.workers==0 {
        ui.label(ctx,"No job ran on another thread",ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))
        return
    }
    largest:=f32(1e-6)
    for ms in shown.thread_ms[:p.workers] {largest=max(largest,ms)}
    for ms,thread in shown.thread_ms[:p.workers] {
        name:=fmt.tprintf("worker %d",thread+1)
        if wait:=shown.thread_wait_ms[thread];wait>0 {name=fmt.tprintf("%s (wait %s ms)",name,profiler_ms_text(wait))}
        profiler_row(ctx,0,{name=name,value=profiler_ms_text(ms),share=profiler_share_text(ms,shown.frame_ms),bar=ms/largest,color=ui.tone(ctx,"profile_series")})
    }
}

// A zone that allocated, as its row names it: what it ran for, the zone and,
// when it is not that zone, the loop function it ran under, with its thread.
@(private)
profiler_source_text :: proc(source:Profile_Allocation) -> string {
    if source.step=="" || source.step==source.operation {return fmt.tprintf("%v / %s (T%d)",source.activity,source.operation,source.thread)}
    return fmt.tprintf("%v / %s in %s (T%d)",source.activity,source.operation,source.step,source.thread)
}

// What the allocator gave in a frame that none of its sources names: asked
// for outside every zone, or inside one that had not ended when the frame did.
@(private)
profiler_unscoped :: proc "contextless" (f:^Profile_Frame_Record) -> (count,bytes:u64) {
    for source in f.sources {
        count+=source.count
        bytes+=source.bytes
    }
    return f.allocations-min(count,f.allocations),f.allocated_bytes-min(bytes,f.allocated_bytes)
}

// What the allocator of the application gave in the frame shown: a stable frame gives nothing.
@(private)
profiler_allocation_rows :: proc(s:^Session) {
    ctx:=s.gui.ctx
    shown:=&s.profiler.shown
    kit.section(ctx,"Allocations",)
    warn:=ui.tone(ctx,"profile_warn") if shown.allocations>0 else ui.Color{}
    profiler_counter(ctx,"Allocations in the frame",fmt.tprintf("%d",shown.allocations),warn)
    profiler_counter(ctx,"Bytes in the frame",profiler_bytes_text(shown.allocated_bytes),warn)
    if s.profiler.capture==0 {return}
    c:=profile_find(s,s.profiler.capture)
    if c==nil || int(shown.number)>=len(c.frames) {return}
    f:=&c.frames[shown.number]
    for source in f.sources[:min(len(f.sources),8)] {
        profiler_counter(ctx,profiler_source_text(source),fmt.tprintf("%d / %s",source.count,profiler_bytes_text(source.bytes)))
    }
    if len(f.sources)>8 {profiler_counter(ctx,"More allocating zones",fmt.tprintf("%d",len(f.sources)-8))}
    if count,bytes:=profiler_unscoped(f);count>0 {
        profiler_counter(ctx,"Unscoped",fmt.tprintf("%d / %s",count,profiler_bytes_text(bytes)),warn)
    }
    if f.lost_zones+f.lost_passes>0 {
        profiler_counter(ctx,"Lost zones / GPU passes",fmt.tprintf("%d / %d",f.lost_zones,f.lost_passes),warn)
    }
}

@(private)
profiler_memory_rows :: proc(s:^Session) {
    ctx:=s.gui.ctx
    shown:=&s.profiler.shown
    c:=&shown.counters
    kit.section(ctx,"GPU memory",profiler_bytes_text(shown.memory.gpu))
    if s.profiler.capture!=0 {return}
    // Device memory that was full sends resources to system memory, which slows every frame.
    if c.host_memory>0 {profiler_counter(ctx,"Resources in system memory",fmt.tprintf("%d",c.host_memory),ui.tone(ctx,"danger"))}
    profiler_counter(ctx,"Texture pool",fmt.tprintf("%s in %d",profiler_bytes_text(c.texture_bytes),c.textures))
    if c.textures_pending+c.textures_reduced>0 {profiler_counter(ctx,"Textures pending, reduced",fmt.tprintf("%d, %d",c.textures_pending,c.textures_reduced))}
    if c.geometry_bytes>0 {
        used:=c.geometry_bytes-min(c.geometry_free,c.geometry_bytes)
        profiler_meter(ctx,"Geometry pool",fmt.tprintf("%s of %s",profiler_bytes_text(used),profiler_bytes_text(c.geometry_bytes)),f32(f64(used)/f64(c.geometry_bytes)))
        profiler_counter(ctx,"Largest free range",profiler_bytes_text(c.geometry_free_largest))
    }
    if c.level_bytes>0 && c.level_memory>0 {profiler_meter(ctx,"Geometry levels",fmt.tprintf("%s of %s",profiler_bytes_text(c.level_bytes),profiler_bytes_text(c.level_memory)),f32(f64(c.level_bytes)/f64(c.level_memory)))}
    if c.transient_ring_bytes>0 {
        profiler_meter(ctx,"Transient ring",fmt.tprintf("%s of %s",profiler_bytes_text(c.transient_bytes),profiler_bytes_text(c.transient_ring_bytes)),f32(f64(c.transient_bytes)/f64(c.transient_ring_bytes)))
    }
    profiler_counter(ctx,"Ray structures",profiler_bytes_text(c.ray_bytes))
    profiler_counter(ctx,"View targets",profiler_bytes_text(c.view_target_bytes))
}

@(private)
profiler_process_rows :: proc(s:^Session) {
    ctx:=s.gui.ctx
    memory:=&s.profiler.shown.memory
    kit.section(ctx,"Process")
    profiler_counter(ctx,"Resident",profiler_bytes_text(memory.process.resident))
    profiler_counter(ctx,"Private",profiler_bytes_text(memory.process.private))
    profiler_counter(ctx,"World",profiler_bytes_text(u64(max(memory.world,0))))
}

// The memory over all the frames of the capture shown, as profile.summary
// answers it: what the frame shown holds is in the sections around this one.
@(private)
profiler_capture_memory_rows :: proc(s:^Session,c:^Profile_Capture) {
    ctx:=s.gui.ctx
    kit.section(ctx,"Capture memory",fmt.tprintf("%d frames",len(c.frames)))
    if !c.memory {
        ui.label(ctx,"This capture did not sample the memory",ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))
        return
    }
    m:=s.profiler.capture_memory
    warn:=ui.tone(ctx,"profile_warn")
    profiler_counter(ctx,"World at its end, peak",fmt.tprintf("%.1f, %.1f MB",m.world_mb,m.world_peak_mb))
    profiler_counter(ctx,"World rise",fmt.tprintf("%+.2f MB",m.world_rise_mb),warn if m.world_rise_mb>0 else ui.Color{})
    profiler_counter(ctx,"Private at its end",fmt.tprintf("%.1f MB",m.private_mb))
    profiler_counter(ctx,"Private rise",fmt.tprintf("%+.2f MB",m.private_rise_mb),warn if m.private_rise_mb>0 else ui.Color{})
    profiler_counter(ctx,"Resident, GPU at its end",fmt.tprintf("%.1f, %.1f MB",m.resident_mb,m.gpu_mb))
}

@(private)
profiler_scene_rows :: proc(s:^Session) {
    ctx:=s.gui.ctx
    c:=&s.profiler.shown.counters
    kit.section(ctx,"Scene")
    if s.profiler.capture==0 {profiler_counter(ctx,"Entities alive",fmt.tprintf("%d",c.entities))}
    profiler_meter(ctx,"Instances visible",fmt.tprintf("%d of %d",c.visible_instances,c.instances),f32(c.visible_instances)/f32(max(c.instances,1))*0.9)
    profiler_counter(ctx,"Culled, occluded",fmt.tprintf("%d, %d",c.culled_instances,c.occluded_instances))
    profiler_counter(ctx,"Visible clusters",profiler_count_text(u64(c.visible_clusters)))
    profiler_counter(ctx,"Rastered triangles",profiler_count_text(profiler_triangles(c)))
    for kind in gpu.Draw_Kind {
        if c.visible[kind].instances==0 && c.rastered[kind]==0 {continue}
        profiler_counter(ctx,fmt.tprintf("    %v",kind),fmt.tprintf("%d, %s tris",c.visible[kind].instances,profiler_count_text(u64(c.rastered[kind]))))
    }
    if s.profiler.capture!=0 {return}
    profiler_counter(ctx,"Lights",fmt.tprintf("%d",c.lights))
    profiler_counter(ctx,"Probes traced",fmt.tprintf("%d of %d",c.probes_traced,c.probes))
}

@(private)
profiler_draw_rows :: proc(s:^Session) {
    ctx:=s.gui.ctx
    c:=&s.profiler.shown.counters
    kit.section(ctx,"Draw")
    profiler_counter(ctx,"Draws",fmt.tprintf("%d",c.commands.draws))
    profiler_counter(ctx,"Indirect draws, records",fmt.tprintf("%d, %d",c.commands.indirect_draws,c.commands.indirect_records))
    profiler_counter(ctx,"Dispatches",fmt.tprintf("%d",c.commands.dispatches+c.commands.indirect_dispatches))
    profiler_counter(ctx,"Pipeline binds",fmt.tprintf("%d",c.commands.pipeline_binds))
    if s.profiler.capture!=0 && !s.profiler.shown.counted {return}
    profiler_counter(ctx,"Shadow maps",fmt.tprintf("%d",c.shadow_maps))
    profiler_counter(ctx,"Shadow triangles",profiler_count_text(u64(c.shadow_triangles)))
}
