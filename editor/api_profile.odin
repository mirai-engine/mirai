package editor

import "core:fmt"
import "core:math"
import vmem "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mirai:cook/workspace"
import "mirai:editor/api"
import "mirai:host"
import "mirai:project"
import renderer "mirai:render"
import "mirai:rhi"
import "mirai:std/base"
import "mirai:std/serial"

// The profile.* methods: record frames and answer about them with what an
// agent needs to decide, not with the events themselves. Every time is in ms.

PROFILE_TREE_ZONES :: 256 // zones of one frame in profile.frames
PROFILE_WAIT :: 900       // seconds profile.capture queues by default for a compilation or another measurement: the maximum of its wait
PROFILE_NAME_BYTES :: 128 // of a zone or a GPU pass in an answer
PROFILE_NOTE_BYTES :: 256
PROFILE_LOAD_TOP :: 8     // slowest assets and loop functions of each load in profile.load

Api_Profile_Capture_Params :: struct {
    frames:int `mirai:"optional,min=1,max=3600,label=Frames to record"`,
    advance:bool `mirai:"optional,label=Run the frames inside the call and answer with the summary; first it waits until nothing they draw is being made, and runs frames until they stop getting faster, unless those that ran just before already did, since a GPU that idled starts at a lower clock. false records the frames the loop runs next (of a window or engine.step or editor.input or play.step) and answers at once: profile.summary answers once they ran"`,
    dt:f32 `mirai:"optional,min=0.0001,max=0.25,unit=s,label=Of each frame a manual editor runs"`,
    label:[32]u8 `mirai:"optional,text,label=Name to tell the capture by"`,
    top:int `mirai:"optional,min=1,max=64,clamp,label=Zones and GPU passes in the summary"`,
    wait:int `mirai:"optional,min=0,max=900,unit=s,label=With advance: how long to queue for a compilation or another measurement that runs and for what the frames draw to be made (the pending of engine.status); past it the call fails"`,
    memory:bool `mirai:"optional,label=Also sample the memory at the end of each frame, in a zone memory of the frame: what the tables and storages of the World hold (the one Play runs, else the scene's), the process and the GPU"`,
    allow_limited:bool `mirai:"optional,label=Measure with VSync or a frame limit or graphics validation on, or without advance while the frames draw stand-ins for what is being made; the call refuses otherwise and says how to turn them off. The summary says comparable:false"`,
    budget_ms:f32 `mirai:"optional,min=1,max=1000,unit=ms,label=What a frame may take: the summary counts the frames over it; 16.667 is 60 frames a second"`,
}
Api_Profile_Id_Params :: struct {
    id:int `mirai:"optional,min=0,label=Capture; 0 is the last one"`,
    top:int `mirai:"optional,min=1,max=64,clamp,label=Zones and GPU passes in the summary"`,
    budget_ms:f32 `mirai:"optional,min=1,max=1000,unit=ms,label=What a frame may take: the summary counts the frames over it; 16.667 is 60 frames a second"`,
}
Api_Profile_Frames_Params :: struct {
    transfers:bool `mirai:"optional,label=Include upload bytes, resource events and queue latency for each frame"`,
    id:int `mirai:"optional,min=0,label=Capture; 0 is the last one"`,
    worst:int `mirai:"optional,min=1,max=16,clamp,label=The slowest frames when first is not given"`,
    first:int `mirai:"optional,min=-1,max=3599,label=First frame of a range by index in the capture; -1 takes the worst"`,
    count:int `mirai:"optional,min=1,max=16,clamp,label=Frames of the range"`,
    depth:int `mirai:"optional,min=1,max=16,label=Deepest zone: 1 the parts of the frame; 2 the functions of the loops; 3 what runs inside them"`,
    min_ms:f32 `mirai:"optional,min=0,max=1000,label=Zones shorter than this are left out"`,
}
Api_Profile_Zone_Params :: struct {
    id:int `mirai:"optional,min=0,label=Capture; 0 is the last one"`,
    name:[64]u8 `mirai:"text,label=A zone: a part of the frame or a function of the loops or a job or range"`,
    thread:[16]u8 `mirai:"optional,text,label=main or workers; empty: main or else workers when only they have it"`,
}
Api_Profile_Compare_Params :: struct {
    base:int `mirai:"optional,min=0,label=Capture to compare against; 0 is the one before id"`,
    baseline:[PROFILE_BASELINE_NAME_BYTES]u8 `mirai:"optional,text,label=A baseline the project saved (profile.save) to compare against instead of base"`,
    id:int `mirai:"optional,min=0,label=Capture compared; 0 is the last one"`,
    top:int `mirai:"optional,min=1,max=64,clamp,label=Zones and GPU passes that changed the most"`,
}
Api_Profile_Export_Params :: struct {
    id:int `mirai:"optional,min=0,label=Capture; 0 is the last one"`,
    path:[API_PATH_BYTES]u8 `mirai:"optional,text,label=JSON file to write; empty: .mirai/profiles/profile-<id>.json of the project"`,
}

Api_Profile_Stat :: struct {
    name:string,
    mean_ms,p95_ms,max_ms:f32,
}
Api_Profile_Bounds :: struct {cpu,gpu,paced,jobs:int}
Api_Profile_Frame_Stats :: struct {
    count:int,
    mean_ms:f32 `mirai:"label=Of the time of a frame: from its start to the start of the next"`,
    p50_ms:f32,
    p95_ms:f32 `mirai:"label=19 frames of 20 took this or less"`,
    p99_ms:f32 `mirai:"label=99 frames of 100 took this or less"`,
    max_ms:f32 `mirai:"label=Of the worst frame, worst[0]"`,
    min_ms:f32,
    fps:f32,
    cpu_ms:f32 `mirai:"label=Mean of the main thread when it was not waiting"`,
    wait_ms:f32 `mirai:"label=Mean wait for a frame slot or image acquisition"`,
    pacing_ms:f32 `mirai:"label=Mean wait for the frame limit or VSync"`,
    between_ms:f32 `mirai:"label=Mean from the end of a frame to the start of the next"`,
    gpu_ms:f32 `mirai:"label=Mean of the GPU over the frames whose GPU times came back"`,
    gpu_frames:int `mirai:"label=Frames whose every submission gave back its GPU times: gpu_ms and gpu count only them"`,
    bound:Api_Profile_Bounds `mirai:"label=Frames by what they waited for"`,
    spikes:int `mirai:"label=Frames over twice the median"`,
    worst:[]int `mirai:"label=The slowest frames by index; the slowest first, and of those that tie the earliest"`,
    budget_ms:f32 `mirai:"label=What a frame may take, as asked"`,
    over_budget:int `mirai:"label=Frames that took more than budget_ms"`,
    longest_block:Api_Profile_Block `mirai:"label=The longest run of consecutive frames over budget_ms by the wall time they took together: how long what is shown stayed behind"`,
}
Api_Profile_Block :: struct {
    first:int `mirai:"label=Its first frame by index; -1 when no frame is over the budget"`,
    frames:int,
    ms:f32 `mirai:"label=The wall time of those frames together"`,
}
// wall_ms = work_ms + wait_ms + unknown_ms; parallel_ms is beside them.
Api_Profile_Split :: struct {
    wall_ms:f32 `mirai:"label=From the start of a frame to the start of the next"`,
    work_ms:f32 `mirai:"label=Of the main thread inside its zones, without its waits"`,
    wait_ms:f32 `mirai:"label=Main thread waiting for jobs, pacing, a GPU slot or the display"`,
    unknown_ms:f32 `mirai:"label=Of the wall time inside no zone, in the frame outside its parts and between frames: nothing says what ran"`,
    parallel_ms:f32 `mirai:"label=Summed over the other threads in their jobs: it ran beside the wall time, is no part of it and can exceed it"`,
}
Api_Profile_Loss :: struct {
    code:Profile_Loss,
    text:string `mirai:"label=What is missing and how to record without it"`,
}
Api_Profile_Cause :: struct {
    frame:int `mirai:"label=The frame it is the cause of, by index in the capture"`,
    code:Profile_Cause_Kind `mirai:"label=Zone: code of the main thread; Gpu_Wait: frame slot or image acquisition; Job_Wait: main thread waiting for jobs; Pacing: it waited for the frame limit or the display; Unknown: time inside no zone"`,
    zone:string `mirai:"optional,label=Zone with the largest self time increase or the step with the longest Job_Wait when known"`,
    owner:Profile_Owner `mirai:"optional,label=Who declares the loop function the zone measures; absent on a zone that measures none"`,
    plugin:string `mirai:"optional,label=Of a Plugin owner"`,
    ms:f32 `mirai:"label=What it took in the frame: of a zone its own time, where the zones inside it count in the innermost alone and the jobs of the other threads in none"`,
    usual_ms:f32 `mirai:"label=The median of that over the frames of the capture"`,
    outlier:bool `mirai:"label=ms is over usual_ms; false: the frame took what its frames usually take"`,
    confirmed:bool `mirai:"label=Measured inside what it names; false: a hypothesis, as nothing names the time or zones were lost, which next settles"`,
    evidence:string `mirai:"label=The numbers it rests on"`,
    next:string `mirai:"label=The call that confirms or refutes it"`,
}
Api_Profile_Zone :: struct {
    name:string,
    thread:string `mirai:"label=main or workers"`,
    owner:Profile_Owner `mirai:"optional,label=Who declares the loop function it measures; absent on a zone that measures none"`,
    plugin:string `mirai:"optional,label=Of a Plugin owner"`,
    calls_per_frame:f32,
    self_ms:f32 `mirai:"label=Mean per frame without the zones inside"`,
    total_ms:f32 `mirai:"label=Mean per frame"`,
    p95_ms:f32 `mirai:"label=Of the total per frame"`,
    max_ms:f32 `mirai:"label=Of the total per frame"`,
    share:f32 `mirai:"label=self_ms over the mean frame"`,
}
Api_Profile_Workers :: struct {
    threads:int `mirai:"label=Of the job system besides the main one"`,
    busy_ms:f32 `mirai:"label=Per frame: all of them together"`,
    jobs_per_frame:f32,
    utilization:f32 `mirai:"label=busy_ms over threads times the mean frame"`,
}
Api_Profile_Presentation :: struct {
    generated_frames:int `mirai:"label=Frames that drew an image shown before their own (frame generation)"`,
    images:int `mirai:"label=Given to the display"`,
    images_per_second:f32 `mirai:"label=Images given to the display over the time of the frames"`,
    interval_mean_ms:f32 `mirai:"label=Between two images given to the display"`,
    interval_deviation_ms:f32 `mirai:"label=Standard deviation of those intervals: the evenness of the pacing"`,
    latency_mean_ms:f32 `mirai:"label=From the start of a frame to its own image going to the display with its GPU work done; without frame generation the GPU is taken to start each frame once it is submitted and the one before is done"`,
    latency_p95_ms:f32,
}
// In MB. world: what the tables and storages of the World that ran hold
// (core.world_memory); what game code allocates outside its storages is not in it.
Api_Profile_Memory :: struct {
    world_mb:f32 `mirai:"label=At the end of the last frame"`,
    world_peak_mb:f32 `mirai:"label=The most at the end of a frame of the capture"`,
    world_rise_mb:f32 `mirai:"label=From the end of the first frame to that of the last"`,
    private_mb:f32 `mirai:"label=Of the process: what only it uses, at the end of the last frame"`,
    private_rise_mb:f32 `mirai:"label=From the end of the first frame to that of the last"`,
    resident_mb:f32 `mirai:"label=Of the process in physical memory, shared pages included"`,
    gpu_mb:f32 `mirai:"label=Of the device memory the process holds"`,
}
Api_Profile_Frame_Memory :: struct {world_mb,private_mb,gpu_mb:f32}
Api_Profile_Summary :: struct {
    id:int `mirai:"label=What the id of the other profile methods takes"`,
    label:string,
    state:Profile_State `mirai:"label=Stopped: ended by profile.stop. While Recording (profile.capture without advance) only id and label and state and frames_requested are given"`,
    frames_recorded:int `mirai:"optional"`,
    frames_requested:int,
    conditions:Profile_Conditions `mirai:"optional,label=How it was measured"`,
    run:Profile_Run `mirai:"optional,label=Build fingerprints, startup pipeline store, tick before recording and first drawn camera"`,
    comparable:bool `mirai:"optional,label=Without losses: whole and measured so that its times are the cost of its frames"`,
    losses:[]Api_Profile_Loss `mirai:"optional,label=What it lacks or was measured under that keeps it from comparing; the Profiler shows the same"`,
    frame:Api_Profile_Frame_Stats `mirai:"optional"`,
    time:Api_Profile_Split `mirai:"optional,label=Where the wall time went, as the mean of the frames"`,
    cause:Api_Profile_Cause `mirai:"optional,label=What the worst frame took its time in; profile.frames says it of any frame, and the Profiler of the frame it shows"`,
    presentation:Api_Profile_Presentation `mirai:"optional,label=The images given to the display, the generated ones included"`,
    parts:[]Api_Profile_Stat `mirai:"optional,label=The parts of the frame by their mean time; other: what the frame took besides them; between: what ran between frames"`,
    zones:[]Api_Profile_Zone `mirai:"optional,label=The other zones that cost the most by their own time"`,
    gpu:[]Api_Profile_Pass_Stat `mirai:"optional,label=The GPU passes that cost the most"`,
    workers:Api_Profile_Workers `mirai:"optional"`,
    memory:Api_Profile_Memory `mirai:"optional,label=Of a capture with memory"`,
    lost_zones:u64 `mirai:"optional,label=Zones the recorder had no room for"`,
    lost_transfers:int `mirai:"optional,label=Transfer events omitted across the capture"`,
    lost_passes:u64 `mirai:"optional,label=GPU pass details omitted from the recording"`,
    allocation_sources:[]Profile_Allocation `mirai:"optional,label=Largest exclusive allocations across all frames, by bytes. profile.frames gives the full breakdown"`,
    hidden_allocation_sources:int,
    allocating_frames:int `mirai:"optional,label=Frames whose code allocated from the allocator of the application; a stable frame allocates nothing (profile.frames says how much)"`,
    notes:[]string `mirai:"optional,label=What to know before reading the numbers"`,
}

Api_Profile_Tree :: struct {
    name:string,
    depth:int `mirai:"label=1 for a part of the frame"`,
    start_ms:f32 `mirai:"label=Since the frame began"`,
    ms:f32,
    self_ms:f32 `mirai:"label=Without the zones inside"`,
}
Api_Profile_Pass :: struct {
    name:string,
    start_ms:f32 `mirai:"label=When it ran on the GPU, since the frame began on the CPU"`,
    ms:f32,
    commands:rhi.Pass_Commands `mirai:"label=Draws, indirect draws and their records, dispatches and pipeline binds it recorded"`,
}
Api_Profile_Drawn :: struct {
    tested:Api_Kinds `mirai:"label=What the cull of its last view tested by kind: instances, and the clusters the levels of those visible gave with their triangles"`,
    visible:Api_Kinds `mirai:"label=What it drew of them; the rest was culled"`,
    culled_instances:int `mirai:"label=Out of the view: frustum, layers, distance or fade"`,
    occluded_instances:int `mirai:"label=Hidden by the depth of the frame"`,
    rastered_triangles:Api_Kind_Counts `mirai:"label=Of the triangles of the clusters drawn, those its raster drew: they cover a pixel center and face the eye"`,
    small_triangles:Api_Kind_Counts `mirai:"label=Of the triangles of the clusters drawn, those whose box spans less than a pixel each way"`,
    shadow:Api_Profile_Shadow_Drawn `mirai:"label=What the maps of the shadows of its views drew"`,
}
Api_Profile_Shadow_Drawn :: struct {
    maps:int `mirai:"label=Maps drawn: every level of the sun, and the tiles of the lights whose casters changed"`,
    instances:int `mirai:"label=Instances that handed clusters over, once for each map"`,
    clusters:int `mirai:"label=The clusters the maps drew, once for each map, those of masked materials too"`,
    triangles:int `mirai:"label=Their triangles"`,
    rastered_triangles:Api_Kind_Counts `mirai:"label=Of those triangles, by kind, those that cover a texel center"`,
    small_triangles:Api_Kind_Counts `mirai:"label=Of them, those whose box spans less than a texel each way, by kind"`,
}
Api_Profile_Pass_Stat :: struct {
    name:string,
    mean_ms,p95_ms,max_ms:f32,
    commands:rhi.Pass_Commands `mirai:"label=The most a frame recorded in it of each: draws, indirect draws and their records, dispatches and pipeline binds"`,
}
Api_Profile_Frame :: struct {
    index:int `mirai:"label=In the capture"`,
    ms:f32 `mirai:"label=From its start to the start of the next"`,
    cpu_ms:f32 `mirai:"label=Of the main thread when it was not waiting"`,
    wait_ms:f32 `mirai:"label=For a frame slot of the GPU"`,
    pacing_ms:f32 `mirai:"label=For the frame limit or VSync"`,
    between_ms:f32 `mirai:"label=From its end to the start of the next"`,
    gpu_ms:f32 `mirai:"label=Of its own submissions"`,
    gpu_measured:bool `mirai:"label=Every submission of the frame gave back its GPU times; without them gpu_ms and gpu are partial"`,
    bound:Profile_Bound `mirai:"label=What it waited for"`,
    time:Api_Profile_Split `mirai:"label=Where its wall time went"`,
    cause:Api_Profile_Cause `mirai:"optional,label=What it took its time in"`,
    workers_busy_ms:f32,
    waits:rhi.Frame_Waits `mirai:"label=GPU slot and image acquisition costs. Submission identifies the previous use of the slot when submitted"`,
    waited_frame:int `mirai:"label=Capture index of the submission awaited, -1 if unknown or outside the capture"`,
    job_waits:[]Profile_Job_Wait `mirai:"optional,label=Blocked job counter intervals ending in this frame. An absent step means the caller is unknown"`,
    job_wait_ms:f32 `mirai:"label=Main thread unable to help while waiting for a job counter"`,
    workers:[]Api_Profile_Worker `mirai:"label=By worker, from worker 1. Completed job intervals overlapping this frame"`,
    jobs:int,
    zones:[]Api_Profile_Tree `mirai:"label=Of the main thread by start"`,
    hidden_zones:int `mirai:"label=Deeper or shorter than asked or past the most listed"`,
    gpu:[]Api_Profile_Pass `mirai:"label=Its passes in the order they ran; their ms sum to gpu_ms"`,
    commands:rhi.Pass_Commands `mirai:"label=Of all its passes: draws, indirect draws and their records, dispatches and pipeline binds"`,
    drawn:Api_Profile_Drawn `mirai:"optional,label=What the GPU counted of it, when that came back with its passes"`,
    allocations:Api_Allocations `mirai:"label=What the allocator of the application gave in it; a stable frame gives nothing"`,
    allocation_sources:[]Profile_Allocation `mirai:"optional,label=Exclusive requests of zones ending in this frame. Unmatched totals have unknown origin"`,
    load:host.Load_Frame `mirai:"optional,label=Load sample. Reported systems gave fresh evidence and busy can include earlier observations"`,
    lost_zones,lost_passes:u64,
    transfers:renderer.Transfer_Report `mirai:"optional,label=Transfers recorded across submissions. Ready means installed, independent of visibility. Lost counts missing events"`,
    memory:Api_Profile_Frame_Memory `mirai:"optional,label=At its end, in MB, of a capture with memory"`,
}
Api_Profile_Worker :: struct {
    busy_ms:f32 `mirai:"label=Elapsed in jobs outside observed counter waits. Other stalls may be included"`,
    wait_ms:f32 `mirai:"label=Unable to help while a job counter was pending"`,
}
Api_Profile_Frames :: struct {
    id:int,
    cold:bool `mirai:"label=Long gaps between frames may affect GPU timings. Use profile.capture with advance before comparing"`,
    frames:[]Api_Profile_Frame,
}

Api_Profile_Spread :: struct {mean_ms,p50_ms,p95_ms,max_ms:f32}
Api_Profile_Parent :: struct {
    name:string,
    calls_per_frame:f32,
}
Api_Profile_Related :: struct {
    name:string,
    calls_per_frame,total_ms:f32,
}
Api_Profile_Worst :: struct {
    index:int `mirai:"label=Of the frame in the capture"`,
    ms:f32 `mirai:"label=Of the zone in that frame"`,
    frame_ms:f32,
}
Api_Profile_Zone_Detail :: struct {
    id:int,
    name:string,
    thread:string `mirai:"label=main or workers"`,
    frames_present:int `mirai:"label=Frames it ran in"`,
    calls:int,
    calls_per_frame:f32,
    total:Api_Profile_Spread `mirai:"label=Of its time per frame"`,
    self:Api_Profile_Spread `mirai:"label=Of its time per frame without the zones inside"`,
    share:f32 `mirai:"label=The mean of self over the mean frame"`,
    parents:[]Api_Profile_Parent `mirai:"label=The zones around it; empty on the workers"`,
    children:[]Api_Profile_Related `mirai:"label=The zones inside it per frame by their time; empty on the workers"`,
    worst_frames:[]Api_Profile_Worst `mirai:"label=Where it took the longest"`,
}

Api_Profile_Delta :: struct {
    base,id:f32,
    delta:f32 `mirai:"label=id minus base"`,
    delta_pct:f32 `mirai:"label=Of base; 0 when base is 0"`,
}
Api_Profile_Change :: struct {
    name:string,
    thread:string `mirai:"label=main or workers; gpu for a pass"`,
    base_ms,id_ms,delta_ms:f32,
    delta_pct:f32 `mirai:"label=Of base_ms; 0 when it is 0"`,
}
Api_Profile_Difference :: struct {
    field:string `mirai:"label=A key of conditions"`,
    base:string `mirai:"label=Its value in base as text"`,
    id:string `mirai:"label=Its value in id as text"`,
    blocking:bool `mirai:"label=It changes the times by itself"`,
}
Api_Profile_Compare_Loss :: struct {
    capture:string `mirai:"label=base or id"`,
    code:Profile_Loss,
}
Profile_Verdict :: enum u8 {Invalid,Saving,Mixed,Regression,Unchanged}
Api_Profile_Compare :: struct {
    base,id:int,
    baseline:string `mirai:"optional,label=The baseline base is, instead of a capture"`,
    comparable:bool `mirai:"label=Matching conditions and no losses in either: what follows compares. false: only differences and losses and notes are given, and no change in time"`,
    verdict:Profile_Verdict `mirai:"label=Invalid for unequal frame counts, blocking differences or losses. Saving for improvements only, Regression for worsening only, Mixed for both, Unchanged for neither. Checks the mean, frames over 16.667 ms, their longest block and p99 or worst frame above budget"`,
    differences:[]Api_Profile_Difference `mirai:"label=How their conditions differ"`,
    losses:[]Api_Profile_Compare_Loss `mirai:"optional,label=What either lacks or was measured under that keeps them from comparing"`,
    mean_ms:Api_Profile_Delta `mirai:"optional,label=Of the time of a frame"`,
    p95_ms:Api_Profile_Delta `mirai:"optional"`,
    p99_ms:Api_Profile_Delta `mirai:"optional"`,
    max_ms:Api_Profile_Delta `mirai:"optional,label=Of the worst frame"`,
    over_budget:Api_Profile_Delta `mirai:"optional,label=Frames over 16.667 ms, 60 frames a second"`,
    longest_block_ms:Api_Profile_Delta `mirai:"optional,label=The wall time of the longest run of consecutive frames over 16.667 ms"`,
    cpu_ms:Api_Profile_Delta `mirai:"optional,label=Mean of the main thread when it was not waiting"`,
    gpu_ms:Api_Profile_Delta `mirai:"optional,label=Mean of the GPU"`,
    zones:[]Api_Profile_Change `mirai:"optional,label=Own time per frame of the zones both have; the largest change first"`,
    gpu:[]Api_Profile_Change `mirai:"optional,label=The GPU passes both have; the largest change first"`,
    only_in_base:[]string `mirai:"optional,label=Zones only base has"`,
    only_in_id:[]string `mirai:"optional,label=Zones only id has"`,
    notes:[]string `mirai:"label=What to know before reading the changes"`,
}

Api_Profile_Export :: struct {
    id:int,
    path:[API_PATH_BYTES]u8 `mirai:"text"`,
    events:int `mirai:"label=Trace events written"`,
    bytes:int,
}

Api_Profile_List_Item :: struct {
    id:int,
    label:string,
    state:Profile_State,
    frames:int,
    mean_ms,p95_ms:f32,
    mode,optimization,preset,document:string,
    arena_bytes:uint `mirai:"label=Bytes used in this capture's arena including alignment padding"`,
}
Api_Profile_List :: struct {
    recording:int `mirai:"label=The capture that records; 0: none"`,
    recorded:int `mirai:"label=Frames the capture that records recorded so far"`,
    requested:int `mirai:"label=Frames the capture that records asked for"`,
    captures:[]Api_Profile_List_Item `mirai:"label=Those that ended; the newest last"`,
    baselines:[]string `mirai:"optional,label=The baselines the project saved (profile.save)"`,
}
Api_Profile_Save_Params :: struct {
    id:int `mirai:"optional,min=0,label=Capture; 0 is the last one"`,
    name:[PROFILE_BASELINE_NAME_BYTES]u8 `mirai:"text,label=Of the baseline: letters, digits, _ and -; one of that name is replaced"`,
}
Api_Profile_Saved :: struct {
    path:string `mirai:"label=The file, in .mirai/profiles/baselines of the project, outside git"`,
}

@(private)
profile_api_register :: proc(s:^Session,st:^Api_State) {
    capture_default:=Api_Profile_Capture_Params{frames=120,advance=true,dt=HEADLESS_DT,top=12,wait=PROFILE_WAIT,budget_ms=PROFILE_BUDGET_MS}
    id_default:=Api_Profile_Id_Params{top=12,budget_ms=PROFILE_BUDGET_MS}
    frames_default:=Api_Profile_Frames_Params{worst=5,first=-1,count=1,depth=3,min_ms=0.02}
    compare_default:=Api_Profile_Compare_Params{top=12}
    api_register(s,st,{name="profile.capture",summary="Records frames to see where their time goes: a zone per part of the frame, per function of the loops and per job, the waits of the renderer and the GPU passes.",params=type_info_of(Api_Profile_Capture_Params),result=type_info_of(Api_Profile_Summary),defaults=&capture_default,run=api_profile_capture})
    api_register(s,st,{name="profile.stop",summary="Ends the capture that is recording before its frames are done; it keeps those it recorded.",params=type_info_of(Api_Profile_Id_Params),result=type_info_of(Api_Profile_Summary),defaults=&id_default,run=api_profile_stop})
    api_register(s,st,{name="profile.list",summary="The captures kept in memory and the one that is recording.",result=type_info_of(Api_Profile_List),flags={.Read_Only},run=api_profile_list})
    api_register(s,st,{name="profile.summary",summary="What a capture says: where the time of its frames went and what bounds them, what the worst frame took its time in, what the capture lacks and notes on how to read it.",params=type_info_of(Api_Profile_Id_Params),result=type_info_of(Api_Profile_Summary),defaults=&id_default,flags={.Read_Only},run=api_profile_summary})
    api_register(s,st,{name="profile.frames",summary="The slowest frames of a capture, or a range of them, zone by zone with their GPU passes: where a spike went.",params=type_info_of(Api_Profile_Frames_Params),result=type_info_of(Api_Profile_Frames),defaults=&frames_default,flags={.Read_Only},run=api_profile_frames})
    api_register(s,st,{name="profile.zone",summary="One zone across a capture: how its time spreads with and without what runs inside it, the zones around and inside it and the frames where it took the longest.",params=type_info_of(Api_Profile_Zone_Params),result=type_info_of(Api_Profile_Zone_Detail),flags={.Read_Only},run=api_profile_zone})
    api_register(s,st,{name="profile.compare",summary="Two captures: whether they compare and, when they do, whether the later one saves time, with what changed the most zone by zone and pass by pass.",params=type_info_of(Api_Profile_Compare_Params),result=type_info_of(Api_Profile_Compare),defaults=&compare_default,flags={.Read_Only},run=api_profile_compare})
    api_register(s,st,{name="profile.save",summary="Keeps what profile.compare reads of a capture in the project as a baseline of that name, which profile.compare takes in a later session.",params=type_info_of(Api_Profile_Save_Params),result=type_info_of(Api_Profile_Saved),run=api_profile_save})
    load_default:=Api_Profile_Load_Params{top=PROFILE_LOAD_TOP}
    api_register(s,st,{name="profile.load",summary="Where the seconds of the last load of the document, of Play and of a section went: phase by phase, by kind of asset with the slowest, the loop functions meanwhile and what it waited for until a frame drew with all of it resident; Loading until then.",params=type_info_of(Api_Profile_Load_Params),result=type_info_of(Api_Profile_Loads),defaults=&load_default,flags={.Read_Only},run=api_profile_load})
    cost_default:=Api_Profile_Cost_Params{top=10,dt=HEADLESS_DT}
    api_register(s,st,{name="profile.cost",summary="What one frame of the viewport costs by mesh and by material: the instances, clusters, triangles and pixels the view drew of each and what the maps of the shadows drew, the costliest first.",params=type_info_of(Api_Profile_Cost_Params),result=type_info_of(Api_Profile_Cost),defaults=&cost_default,flags={.Draws,.As_User},run=api_profile_cost})
    gpu_memory_default:=Api_Profile_Gpu_Memory_Params{top=24}
    api_register(s,st,{name="profile.gpu_memory",summary="Where the memory of the GPU goes: every buffer, texture and acceleration structure the device holds, grouped by the name it was made with and the largest first, against what the driver says the editor holds.",params=type_info_of(Api_Profile_Gpu_Memory_Params),result=type_info_of(Api_Profile_Gpu_Memory),defaults=&gpu_memory_default,flags={.Read_Only},run=api_profile_gpu_memory})
    api_register(s,st,{name="profile.export",summary="Writes a capture as a Chrome trace (JSON) for Perfetto, chrome://tracing or Spall.",params=type_info_of(Api_Profile_Export_Params),result=type_info_of(Api_Profile_Export),run=api_profile_export})
}

@(private)
api_profile_get :: proc(s:^Session,call:^api.Call,id:int) -> ^Profile_Capture {
    profile_collect(s)
    c:=profile_find(s,id)
    if c!=nil && c.state==.Recording {
        api.call_failf(call,api.SERVER_ERROR,"Capture %d is still recording; wait for profile.list to say Done, or end it with profile.stop",c.id)
        return nil
    }
    if c==nil {
        if s.profiles.recording!=0 && (id==0 || id==s.profiles.recording) {api.call_failf(call,api.SERVER_ERROR,"Capture %d is still recording; profile.stop ends it",s.profiles.recording)}
        else if id==0 {api.call_fail(call,api.SERVER_ERROR,"No capture yet: profile.capture records one")}
        else {api.call_failf(call,api.INVALID_PARAMS,"No capture %d: profile.list lists them",id)}
    }
    return c
}

@(private)
api_profile_capture :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Profile_Capture_Params)
    started:=time.tick_now()
    if !p.allow_limited {
        conditions:Profile_Conditions
        {
            context.allocator=context.temp_allocator
            conditions=profile_conditions(s)
        }
        limits:=profile_limits(conditions)
        // What is being made is waited for below.
        if p.advance {limits-={.Stand_Ins}}
        if refusal:=profile_refusal(limits);refusal!="" {api.call_fail(call,api.SERVER_ERROR,refusal);return}
    }
    // The frames that settle draw as any call that draws: not while another
    // measurement runs. The frames it times run alone among the checkouts, or
    // not at all: in the turn this takes only for them, or in that of the
    // measurement the caller is part of.
    wait:=time.Duration(p.wait)*time.Second
    measure:workspace.Lock
    defer workspace.lock_release(&measure)
    if st:=api_state(s);p.advance && st!=nil && st.manual && !st.person {
        if ok,holder:=gpu_work_begin(s,call.measure,max(wait,time.Nanosecond));!ok {
            api.call_failf(call,api.SERVER_ERROR,"Another measurement runs (%s) and did not end within wait (%d s); mirai locks says who holds its turn, and the call can be made again when it ends",holder,p.wait)
            return
        }
    }
    // Kept in the memory of the call: the frames that settle below free the temporary one.
    loaded:=make([dynamic]string,call.allocator)
    if p.advance && s.engine_root!="" {
        // While it waits for the turn its GPU turn says it is idle (measure_try).
        ok:bool
        holder:string
        why:workspace.Measure_Wait
        measure,ok,holder,why=workspace.measure_try(s.engine_root,workspace.measure_holder(fmt.tprintf("profile.capture in %s",s.project_root)),max(wait-time.tick_since(started),0),call.measure)
        if !ok {
            what:=why==.Build?"A compilation":why==.Gpu?"GPU work of another process":"Another measurement"
            api.call_failf(call,api.SERVER_ERROR,"%s runs (%s) and did not end within wait (%d s); mirai locks says who holds its turn, and the call can be made again when it ends",what,holder,p.wait)
            return
        }
        // What else loads the GPU, said by the measurement that holds the turn.
        if measure.held {
            context.allocator=call.allocator
            workspace.gpu_load(&loaded,{os.get_pid()},"Before the frames",true)
        }
    }
    // After the waits above, in which the GPU idles: the frames settle right before they are timed.
    // While another capture records, profile_begin refuses: no frames run into it.
    profile_collect(s)
    warmup,settled:=0,true
    if p.advance && s.profiles.recording==0 {
        if ok,_:=api_view_wait(s,call,p.dt,started,wait);!ok {return}
        warmup,settled=profile_settle(s,p.dt)
        // What the frames of the warmup found being made.
        if ok,_:=api_view_wait(s,call,p.dt,started,wait);!ok {return}
    }
    c,error:=profile_begin(s,p.frames,base.text_get(p.label[:]),p.memory)
    if c==nil {api.call_fail(call,api.SERVER_ERROR,error);return}
    c.warmup,c.unsettled=warmup,!settled
    profile_loaded_set(c,loaded[:])
    if !p.advance {
        api.call_result(call,Api_Profile_Summary)^={id=c.id,label=c.label,state=.Recording,frames_requested=p.frames}
        return
    }
    api_frames(s,p.frames,p.dt)
    // The GPU times of the last frames come back in the frames after them.
    for late:=0;s.app.profiler.recording && late<host.PROFILE_GPU_LATE;late+=1 {api_frames(s,1,p.dt)}
    host.profile_stop(s.app)
    profile_collect(s)
    api.call_result(call,Api_Profile_Summary)^=profile_summary(c,p.top,p.budget_ms)
}

@(private)
api_profile_stop :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Profile_Id_Params)
    id:=s.profiles.recording
    if id==0 {api.call_fail(call,api.SERVER_ERROR,"Nothing is recording");return}
    host.profile_stop(s.app)
    if c:=api_profile_get(s,call,id);c!=nil {api.call_result(call,Api_Profile_Summary)^=profile_summary(c,p.top,p.budget_ms)}
}

@(private)
api_profile_list :: proc(s:^Session,call:^api.Call) {
    profile_collect(s)
    out:Api_Profile_List
    out.recording=s.profiles.recording
    if out.recording!=0 {
        out.recorded,out.requested=s.app.profiler.frame_count,s.app.profiler.wanted
    }
    list:=make([dynamic]Api_Profile_List_Item,call.allocator)
    for &c in s.profiles.captures {
        if c.id==0 || c.state==.Recording {continue}
        spread:=c.reading.spread
        append(&list,Api_Profile_List_Item{c.id,c.label,c.state,len(c.frames),profile_ms(spread.mean),profile_ms(spread.p95),c.conditions.mode,c.conditions.optimization,c.conditions.preset,c.conditions.document,vmem.arena_total_used(&c.arena)})
    }
    slice.sort_by(list[:],proc(a,b:Api_Profile_List_Item) -> bool {return a.id<b.id})
    out.captures=list[:]
    if s.has_project {out.baselines=profile_baselines(s.project_root,call.allocator)}
    api.call_result(call,Api_Profile_List)^=out
}

@(private)
api_profile_summary :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Profile_Id_Params)
    if c:=api_profile_get(s,call,p.id);c!=nil {api.call_result(call,Api_Profile_Summary)^=profile_summary(c,p.top,p.budget_ms)}
}

// ---------------------------------------------------------------- summary

profile_summary :: proc(c:^Profile_Capture,top:int,budget_ms:f32=PROFILE_BUDGET_MS) -> (out:Api_Profile_Summary) {
    context.allocator=context.temp_allocator
    r:=&c.reading
    out.id,out.label,out.state=c.id,c.label,c.state
    out.frames_recorded,out.frames_requested=len(c.frames),c.requested
    out.conditions=c.conditions
    out.run=c.run
    out.comparable=r.losses=={}
    out.losses=profile_losses_out(r)
    out.notes=r.notes
    out.lost_zones=c.lost
    out.lost_passes=c.lost_passes
    out.lost_transfers=r.lost_transfers
    out.allocation_sources=c.largest_sources[:clamp(top,0,len(c.largest_sources))]
    out.hidden_allocation_sources=c.source_count-len(out.allocation_sources)
    for f in c.frames {if f.allocations>0 {out.allocating_frames+=1}}
    n:=len(c.frames)
    if n==0 {return}
    cpu,wait,pacing,between:=make([]f64,n),make([]f64,n),make([]f64,n),make([]f64,n)
    for f,i in c.frames {
        cpu[i],wait[i]=profile_frame_cpu_ms(f),f64(f.wait_ms)
        pacing[i],between[i]=f64(f.pacing_ns)/1e6,f64(f.between_ns)/1e6
    }
    spread:=r.spread
    out.frame.bound={r.bound[.Cpu],r.bound[.Gpu],r.bound[.Paced],r.bound[.Jobs]}
    out.frame.count=n
    out.frame.mean_ms,out.frame.p50_ms,out.frame.p95_ms=profile_ms(spread.mean),profile_ms(spread.p50),profile_ms(spread.p95)
    out.frame.p99_ms,out.frame.max_ms,out.frame.min_ms=profile_ms(spread.p99),profile_ms(spread.max),profile_ms(spread.min)
    if spread.mean>0 {out.frame.fps=profile_ms(1000/spread.mean)}
    out.frame.cpu_ms,out.frame.wait_ms=profile_ms(profile_spread(cpu).mean),profile_ms(profile_spread(wait).mean)
    out.frame.pacing_ms,out.frame.between_ms=profile_ms(profile_spread(pacing).mean),profile_ms(profile_spread(between).mean)
    out.frame.gpu_ms,out.frame.gpu_frames=profile_ms(profile_spread(profile_gpu_ms(c)).mean),r.gpu_frames
    out.frame.spikes=r.spikes
    out.frame.worst=profile_worst(c,min(3,n))
    over:=profile_over(c,budget_ms)
    out.frame.budget_ms,out.frame.over_budget=profile_ms(over.budget_ms),over.frames
    out.frame.longest_block={over.block_first,over.block_frames,profile_ms(over.block_ms)}
    out.time=profile_split_out(r.split)
    out.cause=profile_cause_out(c,r.cause)
    out.presentation=profile_presentation(c,spread.mean*f64(n))
    if c.memory {out.memory=profile_memory(c)}

    aggregates:=profile_aggregate(c)
    parts:=make([dynamic]Api_Profile_Stat)
    zones:=make([dynamic]Api_Profile_Zone)
    covered:=make([]f64,n)
    for a in aggregates {
        name:=c.names[a.name]
        if !a.worker && profile_is_part(name) {
            for v,i in a.total {covered[i]+=v}
            total:=profile_spread(a.total)
            append(&parts,Api_Profile_Stat{name,profile_ms(total.mean),profile_ms(total.p95),profile_ms(total.max)})
            continue
        }
        total,own:=profile_spread(a.total),profile_spread(a.self)
        append(&zones,Api_Profile_Zone{
            name=name,thread=a.worker?"workers":"main",owner=c.owners[a.name].owner,plugin=c.owners[a.name].plugin,calls_per_frame=profile_ms(f64(a.calls)/f64(n)),
            self_ms=profile_ms(own.mean),total_ms=profile_ms(total.mean),p95_ms=profile_ms(total.p95),max_ms=profile_ms(total.max),
            share=spread.mean>0?profile_ms(own.mean/spread.mean):0,
        })
    }
    // What the frame zone took besides its parts: the editor between its loops, input, Play.
    other:=make([]f64,n)
    for f,i in c.frames {other[i]=max(f64(f.ns)/1e6-covered[i],0)}
    other_spread:=profile_spread(other)
    append(&parts,Api_Profile_Stat{"other",profile_ms(other_spread.mean),profile_ms(other_spread.p95),profile_ms(other_spread.max)})
    between_spread:=profile_spread(between)
    append(&parts,Api_Profile_Stat{"between",profile_ms(between_spread.mean),profile_ms(between_spread.p95),profile_ms(between_spread.max)})
    slice.sort_by(parts[:],proc(a,b:Api_Profile_Stat) -> bool {return a.mean_ms>b.mean_ms})
    slice.sort_by(zones[:],proc(a,b:Api_Profile_Zone) -> bool {return a.self_ms>b.self_ms})
    out.parts=parts[:]
    out.zones=zones[:min(len(zones),top)]

    passes:=profile_passes_by_name(c)
    most:=profile_pass_commands(c)
    gpu_list:=make([dynamic]Api_Profile_Pass_Stat)
    for values,i in passes {
        pass:=profile_spread(values)
        append(&gpu_list,Api_Profile_Pass_Stat{c.pass_names[i],profile_ms(pass.mean),profile_ms(pass.p95),profile_ms(pass.max),most[i]})
    }
    slice.sort_by(gpu_list[:],proc(a,b:Api_Profile_Pass_Stat) -> bool {return a.mean_ms>b.mean_ms})
    out.gpu=gpu_list[:min(len(gpu_list),top)]

    out.workers.threads=c.conditions.workers
    busy,jobs:f64
    for f in c.frames {busy+=f64(f.worker_ns)/1e6;jobs+=f64(f.jobs)}
    out.workers.busy_ms,out.workers.jobs_per_frame=profile_ms(busy/f64(n)),profile_ms(jobs/f64(n))
    if out.workers.threads>0 && spread.mean>0 {out.workers.utilization=profile_ms(busy/f64(n)/(f64(out.workers.threads)*spread.mean))}
    return
}

@(private="file")
Ranked :: struct {index:int,value:f64}

// The indices of the largest values, largest first.
@(private="file")
profile_largest :: proc(values:[]f64,count:int) -> []int {
    ranked:=make([]Ranked,len(values),context.temp_allocator)
    for v,i in values {ranked[i]={i,v}}
    slice.sort_by(ranked,proc(a,b:Ranked) -> bool {return a.value>b.value || (a.value==b.value && a.index<b.index)})
    out:=make([]int,min(count,len(ranked)),context.temp_allocator)
    for &v,i in out {v=ranked[i].index}
    return out
}

// The slowest frames, slowest first.
@(private)
profile_worst :: proc(c:^Profile_Capture,count:int) -> []int {
    totals:=make([]f64,len(c.frames),context.temp_allocator)
    for f,i in c.frames {totals[i]=profile_frame_ms(f)}
    return profile_largest(totals,count)
}

// The images the frames gave to the display, and how evenly.
profile_presentation :: proc(c:^Profile_Capture,total_ms:f64) -> (out:Api_Profile_Presentation) {
    intervals:=0
    sum,square:f64
    latencies:=make([dynamic]f64,context.temp_allocator)
    for f in c.frames {
        if f.generated {out.generated_frames+=1}
        out.images+=f.presented
        intervals+=f.intervals
        sum+=f.interval_total_ms
        square+=f.interval_square
        if f.drawn && f.latency_ms>0 {append(&latencies,f64(f.latency_ms))}
    }
    if total_ms>0 {out.images_per_second=profile_ms(f64(out.images)*1000/total_ms)}
    if intervals>0 {
        mean:=sum/f64(intervals)
        out.interval_mean_ms=profile_ms(mean)
        out.interval_deviation_ms=profile_ms(math.sqrt(max(square/f64(intervals)-mean*mean,0)))
    }
    if len(latencies)>0 {
        latency:=profile_spread(latencies[:])
        out.latency_mean_ms,out.latency_p95_ms=profile_ms(latency.mean),profile_ms(latency.p95)
    }
    return
}

profile_losses_out :: proc(r:^Profile_Reading) -> []Api_Profile_Loss {
    out:=make([dynamic]Api_Profile_Loss,context.temp_allocator)
    for loss in Profile_Loss {
        if loss in r.losses && len(out)<len(r.loss_texts) {append(&out,Api_Profile_Loss{loss,r.loss_texts[len(out)]})}
    }
    return out[:]
}

profile_split_out :: proc(s:Profile_Split) -> Api_Profile_Split {
    return {profile_ms(s.wall),profile_ms(s.work),profile_ms(s.wait),profile_ms(s.unknown),profile_ms(s.parallel)}
}

profile_cause_out :: proc(c:^Profile_Capture,cause:Profile_Cause) -> (out:Api_Profile_Cause) {
    out.frame,out.code=cause.frame,cause.kind
    out.ms,out.usual_ms,out.outlier,out.confirmed=profile_ms(cause.ms),profile_ms(cause.usual_ms),cause.outlier,cause.confirmed
    if cause.name>=0 && cause.name<len(c.names) && (cause.kind==.Zone || cause.kind==.Job_Wait) {
        out.zone=c.names[cause.name]
        if cause.name<len(c.owners) {out.owner,out.plugin=c.owners[cause.name].owner,c.owners[cause.name].plugin}
    }
    out.evidence,out.next=profile_cause_text(c,cause)
    return
}

// ---------------------------------------------------------------- frames

@(private)
api_profile_frames :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Profile_Frames_Params)
    c:=api_profile_get(s,call,p.id)
    if c==nil {return}
    context.allocator=context.temp_allocator
    indices:[]int
    if p.first>=0 {
        if p.first>=len(c.frames) {api.call_failf(call,api.INVALID_PARAMS,"Capture %d has %d frames (0 to %d)",c.id,len(c.frames),len(c.frames)-1);return}
        list:=make([dynamic]int)
        for i in p.first..<min(p.first+p.count,len(c.frames)) {append(&list,i)}
        indices=list[:]
    } else {
        indices=profile_worst(c,p.worst)
    }
    out:=Api_Profile_Frames{id=c.id,cold=c.cold>0,frames=make([]Api_Profile_Frame,len(indices))}
    for index,k in indices {
        out.frames[k]=profile_frame_out(c,index,p.depth,f64(p.min_ms))
        if p.transfers {out.frames[k].transfers=c.frames[index].transfers}
    }
    api.call_result(call,Api_Profile_Frames)^=out
}

profile_mb :: proc(bytes:i64) -> f32 {return f32(math.round(f64(bytes)/(1<<20)*100)/100)}

profile_memory :: proc(c:^Profile_Capture) -> (out:Api_Profile_Memory) {
    if len(c.frames)==0 {return}
    first,last:=c.frames[0].memory,c.frames[len(c.frames)-1].memory
    peak:i64
    for f in c.frames {peak=max(peak,f.memory.world)}
    out.world_mb,out.world_peak_mb,out.world_rise_mb=profile_mb(last.world),profile_mb(peak),profile_mb(last.world-first.world)
    out.private_mb,out.private_rise_mb=profile_mb(i64(last.process.private)),profile_mb(i64(last.process.private)-i64(first.process.private))
    out.resident_mb,out.gpu_mb=profile_mb(i64(last.process.resident)),profile_mb(i64(last.gpu))
    return
}

profile_frame_out :: proc(c:^Profile_Capture,index,depth:int,min_ms:f64) -> (out:Api_Profile_Frame) {
    f:=c.frames[index]
    out.index=index
    out.allocation_sources,out.load=f.sources,f.load
    out.lost_zones,out.lost_passes=f.lost_zones,f.lost_passes
    out.ms,out.cpu_ms,out.wait_ms=profile_ms(profile_frame_ms(f)),profile_ms(profile_frame_cpu_ms(f)),profile_ms(f64(f.wait_ms))
    out.pacing_ms,out.between_ms,out.gpu_ms=profile_ms(f64(f.pacing_ns)/1e6),profile_ms(f64(f.between_ns)/1e6),profile_ms(f64(f.gpu_ms))
    out.gpu_measured=f.gpu_measured
    if c.memory {out.memory={profile_mb(f.memory.world),profile_mb(i64(f.memory.process.private)),profile_mb(i64(f.memory.gpu))}}
    out.bound=profile_frame_bound(f)
    out.time=profile_split_out(profile_frame_split(c,index))
    out.cause=profile_cause_out(c,profile_frame_cause(c,index))
    out.workers_busy_ms,out.jobs=profile_ms(f64(f.worker_ns)/1e6),f.jobs
    out.waits,out.waited_frame,out.job_waits=f.waits,f.waited_frame,f.job_waits
    out.job_wait_ms=profile_ms(f64(f.job_wait_ns)/1e6)
    out.workers=make([]Api_Profile_Worker,len(f.workers))
    for w,i in f.workers {out.workers[i]={profile_ms(f64(w.busy_ns)/1e6),profile_ms(f64(w.wait_ns)/1e6)}}
    zones:=make([dynamic]Api_Profile_Tree)
    for zone in c.zones[f.zone_first:][:f.zone_count] {
        ms:=f64(zone.ns)/1e6
        if zone.depth>depth || ms<min_ms || len(zones)>=PROFILE_TREE_ZONES {out.hidden_zones+=1;continue}
        append(&zones,Api_Profile_Tree{c.names[zone.name],zone.depth,profile_ms(f64(zone.start_ns-f.start_ns)/1e6),profile_ms(ms),profile_ms(f64(zone.self_ns)/1e6)})
    }
    out.zones=zones[:]
    out.gpu=make([]Api_Profile_Pass,f.pass_count)
    for pass,i in c.passes[f.pass_first:][:f.pass_count] {
        out.gpu[i]={c.pass_names[pass.name],profile_ms(f64(pass.start_ns-f.start_ns)/1e6),profile_ms(f64(pass.ns)/1e6),pass.commands}
        out.commands=profile_commands_add(out.commands,pass.commands,most=false)
    }
    out.allocations={f.allocations,f.allocated_bytes}
    if n:=f.counts;f.counted {
        sh:=n.shadow
        out.drawn={api_kinds(n.tested),api_kinds(n.visible),int(n.culled_instances),int(n.occluded_instances),api_kind_counts(n.rastered_triangles),api_kind_counts(n.small_triangles),
            {int(sh.maps),int(sh.instances),int(sh.clusters+sh.clusters_masked),int(sh.triangles),api_kind_counts(sh.rastered),api_kind_counts(sh.small)}}
    }
    return
}

// ---------------------------------------------------------------- zone

@(private)
api_profile_zone :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Profile_Zone_Params)
    c:=api_profile_get(s,call,p.id)
    if c==nil {return}
    out,error:=profile_zone_detail(c,base.text_get(p.name[:]),base.text_get(p.thread[:]))
    if error!="" {api.call_fail(call,api.INVALID_PARAMS,error);return}
    api.call_result(call,Api_Profile_Zone_Detail)^=out
}

profile_zone_detail :: proc(c:^Profile_Capture,name,thread:string) -> (out:Api_Profile_Zone_Detail,error:string) {
    context.allocator=context.temp_allocator
    if thread!="" && thread!="main" && thread!="workers" {return {},"thread is main or workers"}
    aggregates:=profile_aggregate(c)
    found:^Profile_Aggregate
    for &a in aggregates {
        if c.names[a.name]!=name {continue}
        if thread=="workers" && !a.worker {continue}
        if thread=="main" && a.worker {continue}
        if found==nil || (thread=="" && !a.worker) {found=&a}
    }
    if found==nil {
        known:=make([dynamic]string)
        for a in aggregates {if len(known)<8 && strings.contains(c.names[a.name],name) {append(&known,c.names[a.name])}}
        if len(known)>0 {return {},fmt.tprintf("No zone %q in capture %d; close names: %s",name,c.id,strings.join(known[:],", "))}
        return {},fmt.tprintf("No zone %q in capture %d: profile.summary lists the costliest",name,c.id)
    }
    n:=f64(len(c.frames))
    out.id,out.name,out.thread=c.id,name,found.worker?"workers":"main"
    out.frames_present,out.calls=found.frames_present,found.calls
    out.calls_per_frame=profile_ms(f64(found.calls)/n)
    total,own:=profile_spread(found.total),profile_spread(found.self)
    out.total={profile_ms(total.mean),profile_ms(total.p50),profile_ms(total.p95),profile_ms(total.max)}
    out.self={profile_ms(own.mean),profile_ms(own.p50),profile_ms(own.p95),profile_ms(own.max)}
    frames:=make([]f64,len(c.frames))
    for f,i in c.frames {frames[i]=profile_frame_ms(f)}
    if mean:=profile_spread(frames).mean;mean>0 {out.share=profile_ms(own.mean/mean)}

    // Parents and children: on the main thread, where zones nest.
    if !found.worker {
        parents:=make(map[int]int)
        children:=make(map[int][2]f64) // calls, ms
        for f in c.frames {
            zones:=c.zones[f.zone_first:][:f.zone_count]
            for zone,i in zones {
                if zone.name!=found.name {continue}
                for j:=i-1;j>=0;j-=1 {
                    if zones[j].depth<zone.depth {parents[zones[j].name]+=1;break}
                }
                for j in i+1..<len(zones) {
                    if zones[j].depth<=zone.depth {break}
                    if zones[j].depth==zone.depth+1 {
                        v:=children[zones[j].name]
                        children[zones[j].name]={v[0]+1,v[1]+f64(zones[j].ns)/1e6}
                    }
                }
            }
        }
        around:=make([dynamic]Api_Profile_Parent)
        for key,calls in parents {append(&around,Api_Profile_Parent{c.names[key],profile_ms(f64(calls)/n)})}
        out.parents=around[:]
        list:=make([dynamic]Api_Profile_Related)
        for key,v in children {append(&list,Api_Profile_Related{c.names[key],profile_ms(v[0]/n),profile_ms(v[1]/n)})}
        slice.sort_by(list[:],proc(a,b:Api_Profile_Related) -> bool {return a.total_ms>b.total_ms})
        out.children=list[:min(len(list),16)]
    }
    values:=found.total
    worst:=make([dynamic]Api_Profile_Worst)
    for index in profile_largest(values,5) {
        if values[index]<=0 {break}
        append(&worst,Api_Profile_Worst{index,profile_ms(values[index]),profile_ms(profile_frame_ms(c.frames[index]))})
    }
    out.worst_frames=worst[:]
    return
}

// ---------------------------------------------------------------- compare

@(private)
api_profile_save :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Profile_Save_Params)
    if !s.has_project {api.call_fail(call,api.SERVER_ERROR,"Without a project there is no .mirai folder to keep a baseline in");return}
    c:=api_profile_get(s,call,p.id)
    if c==nil {return}
    path,error:=profile_baseline_save(s.project_root,base.text_get(p.name[:]),profile_digest(c))
    if error!="" {api.call_fail(call,api.INVALID_PARAMS,error);return}
    api.call_result(call,Api_Profile_Saved).path=strings.clone(path,call.allocator)
}

@(private)
api_profile_compare :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Profile_Compare_Params)
    name:=base.text_get(p.baseline[:])
    if name!="" && p.base>0 {api.call_fail(call,api.INVALID_PARAMS,"base and baseline both name what to compare against: pass one or the other");return}
    if name!="" && !s.has_project {api.call_fail(call,api.SERVER_ERROR,"Without a project there are no baselines: compare against a capture with base");return}
    b:=api_profile_get(s,call,p.id)
    if b==nil {return}
    after:=profile_digest(b)
    if name!="" {
        before,error:=profile_baseline_load(s.project_root,name,call.allocator)
        if error!="" {api.call_fail(call,api.INVALID_PARAMS,error);return}
        api.call_result(call,Api_Profile_Compare)^=profile_compare(&before,&after,p.top)
        return
    }
    base_id:=p.base
    if base_id==0 {
        for &c in s.profiles.captures {
            if c.id!=0 && c.id<b.id && c.state!=.Recording && c.id>base_id {base_id=c.id}
        }
        if base_id==0 {api.call_failf(call,api.SERVER_ERROR,"Capture %d has none before it: record another, or pass base or baseline",b.id);return}
    }
    a:=api_profile_get(s,call,base_id)
    if a==nil {return}
    if a==b {api.call_fail(call,api.INVALID_PARAMS,"base and id are the same capture");return}
    before:=profile_digest(a)
    api.call_result(call,Api_Profile_Compare)^=profile_compare(&before,&after,p.top)
}

profile_compare :: proc(a,b:^Profile_Digest,top:int) -> (out:Api_Profile_Compare) {
    context.allocator=context.temp_allocator
    out.base,out.id,out.baseline=a.id,b.id,a.baseline
    out.differences=profile_differences(a,b)
    apart:=false
    for d in out.differences {if d.blocking {apart=true}}
    losses:=make([dynamic]Api_Profile_Compare_Loss)
    for loss in Profile_Loss {
        if loss in a.losses {append(&losses,Api_Profile_Compare_Loss{"base",loss})}
        if loss in b.losses {append(&losses,Api_Profile_Compare_Loss{"id",loss})}
    }
    out.losses=losses[:]
    out.comparable=!apart && len(losses)==0
    notes:=make([dynamic]string)
    if apart {append(&notes,"Measured in different conditions: a change in time can be the conditions and not the code. Record both alike")}
    either:=a.losses+b.losses
    if either&{.Vsync,.Frame_Limit,.Validation,.Stand_Ins}!={} {append(&notes,"A capture was measured with VSync, a frame limit, graphics validation or stand-ins for what was being made (allow_limited): its frame time is not the cost")}
    if .Resized in either {append(&notes,"Render size changed during recording. Keep the viewport size fixed.")}
    if either&{.Passes_Lost,.Transfers_Lost,.Zones_Lost,.Stopped,.No_Frames,.Gpu_Unmeasured}!={} {append(&notes,"A capture is not whole: it lost zones, passes, transfers or GPU times, or stopped before its frames. Record it again; profile.summary says what it lacks")}
    if .Cold in either {append(&notes,"Gaps between frames may affect GPU timings. Record with advance before comparing times.")}
    if !out.comparable {
        append(&notes,"No change in time is given: a saving only counts between two captures that compare")
        out.notes=notes[:]
        return
    }
    out.mean_ms,out.p95_ms,out.p99_ms,out.max_ms=delta(a.mean_ms,b.mean_ms),delta(a.p95_ms,b.p95_ms),delta(a.p99_ms,b.p99_ms),delta(a.max_ms,b.max_ms)
    out.over_budget,out.longest_block_ms=delta(f64(a.over_budget),f64(b.over_budget)),delta(a.block_ms,b.block_ms)
    out.cpu_ms,out.gpu_ms=delta(a.cpu_ms,b.cpu_ms),delta(a.gpu_ms,b.gpu_ms)
    // A change within what two runs of the same frames differ by is none.
    changed :: proc(x,y:f64) -> int {
        if abs(y-x)<=max(x,y)*PROFILE_SETTLE_TOLERANCE {return 0}
        return -1 if y<x else 1
    }
    // A frame within the budget is no hitch, however much longer than it was.
    hitch_changed :: proc(x,y:f64) -> int {return changed(x,y) if max(x,y)>PROFILE_BUDGET_MS else 0}
    // Counts are exact over equal-length captures. A flat metric cannot erase an improvement.
    better,worse:=b.over_budget<a.over_budget,b.over_budget>a.over_budget
    for change in ([?]int{
        changed(a.mean_ms,b.mean_ms),changed(a.block_ms,b.block_ms),
        hitch_changed(a.p99_ms,b.p99_ms),hitch_changed(a.max_ms,b.max_ms),
    }) {
        better||=change<0
        worse||=change>0
    }
    switch {
    case better && worse:
        out.verdict=.Mixed
        append(&notes,"Some measures improved and others worsened. Count no saving. Check mean_ms, over_budget, longest_block_ms, p99_ms and max_ms")
    case better: out.verdict=.Saving
    case worse:  out.verdict=.Regression
    case:        out.verdict=.Unchanged
    }
    if out.verdict!=.Unchanged {append(&notes,"The verdict rests on one capture a side, and two runs of the same code differ too, more on a busy machine: record both again, or let mirai bench compare alternate pairs, before counting on it")}

    Key :: struct {name:string,worker:bool}
    mb:=make(map[Key]f64)
    for z in b.zones {mb[{z.name,z.worker}]=z.self_ms}
    seen:=make(map[Key]bool)
    changes:=make([dynamic]Api_Profile_Change)
    only_a,only_b:=make([dynamic]string),make([dynamic]string)
    for z in a.zones {
        key:=Key{z.name,z.worker}
        seen[key]=true
        y,found:=mb[key]
        if !found {append(&only_a,z.name);continue}
        d:=delta(z.self_ms,y)
        append(&changes,Api_Profile_Change{z.name,z.worker?"workers":"main",d.base,d.id,d.delta,d.delta_pct})
    }
    for z in b.zones {if (Key{z.name,z.worker}) not_in seen {append(&only_b,z.name)}}
    slice.sort_by(changes[:],proc(x,y:Api_Profile_Change) -> bool {return abs(x.delta_ms)>abs(y.delta_ms)})
    out.zones=changes[:min(len(changes),top)]
    out.only_in_base,out.only_in_id=only_a[:min(len(only_a),top)],only_b[:min(len(only_b),top)]

    pb:=make(map[string]f64)
    for pass in b.passes {pb[pass.name]=pass.ms}
    gpu_changes:=make([dynamic]Api_Profile_Change)
    for pass in a.passes {
        y,found:=pb[pass.name]
        if !found {continue}
        d:=delta(pass.ms,y)
        append(&gpu_changes,Api_Profile_Change{pass.name,"gpu",d.base,d.id,d.delta,d.delta_pct})
    }
    slice.sort_by(gpu_changes[:],proc(x,y:Api_Profile_Change) -> bool {return abs(x.delta_ms)>abs(y.delta_ms)})
    out.gpu=gpu_changes[:min(len(gpu_changes),top)]
    if a.frames<30 || b.frames<30 {append(&notes,"Fewer than 30 frames in a capture: differences of a few percent are noise")}
    out.notes=notes[:]
    return
}

@(private="file")
delta :: proc(x,y:f64) -> Api_Profile_Delta {
    return {profile_ms(x),profile_ms(y),profile_ms(y-x),f32(x>0?math.round((y-x)/x*1000)/10:0)}
}

@(private="file")
difference_check :: proc(list:^[dynamic]Api_Profile_Difference,field:string,x,y:$T,blocking:bool) {
    if x!=y {append(list,Api_Profile_Difference{field,fmt.tprint(x),fmt.tprint(y),blocking})}
}

// How two captures were measured differently. A blocking difference changes
// the times by itself: the build, the device, the graphics, the scene.
profile_differences :: proc(before,after:^Profile_Digest) -> []Api_Profile_Difference {
    a,b:=before.conditions,after.conditions
    x,y:=before.run,after.run
    list:=make([dynamic]Api_Profile_Difference)
    difference_check(&list,"frames",before.frames,after.frames,true)
    difference_check(&list,"memory",before.memory,after.memory,true)
    difference_check(&list,"optimization",a.optimization,b.optimization,true)
    difference_check(&list,"debug",a.debug,b.debug,true)
    difference_check(&list,"write_checks",a.write_checks,b.write_checks,true)
    difference_check(&list,"validation",a.validation,b.validation,true)
    difference_check(&list,"backend",a.backend,b.backend,true)
    difference_check(&list,"device",a.device,b.device,true)
    difference_check(&list,"device_type",a.device_type,b.device_type,true)
    difference_check(&list,"mode",a.mode,b.mode,true)
    difference_check(&list,"headless",a.headless,b.headless,true)
    difference_check(&list,"manual",a.manual,b.manual,true)
    difference_check(&list,"window",a.window,b.window,true)
    difference_check(&list,"render",a.render,b.render,true)
    difference_check(&list,"preset",a.preset,b.preset,true)
    difference_check(&list,"ray_tracing",a.ray_tracing,b.ray_tracing,true)
    difference_check(&list,"resolution",a.resolution,b.resolution,true)
    difference_check(&list,"vsync",a.vsync,b.vsync,true)
    difference_check(&list,"frame_limit",a.frame_limit,b.frame_limit,true)
    difference_check(&list,"refresh_hz",a.refresh_hz,b.refresh_hz,true)
    difference_check(&list,"document",a.document,b.document,true)
    difference_check(&list,"entities",a.entities,b.entities,false)
    difference_check(&list,"workers",a.workers,b.workers,false)
    difference_check(&list,"engine",x.engine,y.engine,false)
    difference_check(&list,"project",x.project,y.project,false)
    difference_check(&list,"pipeline_store",x.pipeline_store,y.pipeline_store,true)
    difference_check(&list,"camera",x.camera,y.camera,true)
    difference_check(&list,"tick_before",x.tick_before,y.tick_before,true)
    difference_check(&list,"resized",x.resized,y.resized,true)
    return list[:]
}

// ---------------------------------------------------------------- export

@(private)
api_profile_export :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Profile_Export_Params)
    c:=api_profile_get(s,call,p.id)
    if c==nil {return}
    path,native:=project.path_native(base.text_get(p.path[:]))
    if !native {api.call_failf(call,api.INVALID_PARAMS,"%s: %s",path,document_error_text(.Bad_Path));return}
    if path=="" {
        if !s.has_project {api.call_fail(call,api.INVALID_PARAMS,"Without a project there is no .mirai folder: pass path");return}
        folder:=project.path(project.folder_path(s.project_root,.Generated,context.temp_allocator),"profiles",allocator=context.temp_allocator)
        if os.make_directory_all(folder)!=nil && !os.is_dir(folder) {api.call_failf(call,api.SERVER_ERROR,"%s could not be made",folder);return}
        path=project.path(folder,fmt.tprintf("profile-%d.json",c.id),allocator=context.temp_allocator)
    }
    text,events:=profile_trace(c)
    if os.write_entire_file(path,transmute([]u8)text)!=nil {api.call_failf(call,api.SERVER_ERROR,"%s could not be written",path);return}
    r:=api.call_result(call,Api_Profile_Export)
    r.id,r.events,r.bytes=c.id,events,len(text)
    base.text_set(r.path[:],path)
}

// The capture in the Trace Event Format: a complete event per zone, a thread
// per ring, one per GPU pass where it ran, and counters with the time of
// each frame and of the GPU.
profile_trace :: proc(c:^Profile_Capture) -> (text:string,events:int) {
    b:=strings.builder_make(context.temp_allocator)
    strings.write_string(&b,`{"displayTimeUnit":"ms","traceEvents":[`)
    first:=true
    event :: proc(b:^strings.Builder,first:^bool) {
        if !first^ {strings.write_byte(b,',')}
        first^=false
        strings.write_byte(b,'\n')
    }
    for thread in 0..<max(c.threads,1) {
        event(&b,&first)
        fmt.sbprintf(&b,`{{"name":"thread_name","ph":"M","pid":1,"tid":%d,"args":{{"name":"%s"}}}}`,thread,thread==0?"main":fmt.tprintf("worker %d",thread))
        events+=1
    }
    gpu_thread:=max(c.threads,1)
    if len(c.passes)>0 {
        event(&b,&first)
        fmt.sbprintf(&b,`{{"name":"thread_name","ph":"M","pid":1,"tid":%d,"args":{{"name":"GPU"}}}}`,gpu_thread)
        events+=1
    }
    for pass in c.passes {
        event(&b,&first)
        strings.write_string(&b,`{"name":`)
        strings.write_string(&b,serial.text_quote(c.pass_names[pass.name]))
        fmt.sbprintf(&b,`,"ph":"X","pid":1,"tid":%d,"ts":%.3f,"dur":%.3f}}`,gpu_thread,f64(pass.start_ns)/1e3,f64(pass.ns)/1e3)
        events+=1
    }
    for f,i in c.frames {
        event(&b,&first)
        fmt.sbprintf(&b,`{{"name":"frame %d","ph":"X","pid":1,"tid":0,"ts":%.3f,"dur":%.3f}}`,i,f64(f.start_ns)/1e3,f64(f.ns)/1e3)
        event(&b,&first)
        fmt.sbprintf(&b,`{{"name":"ms","ph":"C","pid":1,"ts":%.3f,"args":{{"frame":%.3f,"gpu":%.3f,"wait":%.3f}}}}`,f64(f.start_ns)/1e3,profile_frame_ms(f),f64(f.gpu_ms),f64(f.wait_ms))
        events+=2
        if c.memory {
            event(&b,&first)
            fmt.sbprintf(&b,`{{"name":"MB","ph":"C","pid":1,"ts":%.3f,"args":{{"world":%.2f,"private":%.2f,"gpu":%.2f}}}}`,f64(f.start_ns)/1e3,profile_mb(f.memory.world),profile_mb(i64(f.memory.process.private)),profile_mb(i64(f.memory.gpu)))
            events+=1
        }
    }
    for zone in c.zones {
        event(&b,&first)
        strings.write_string(&b,`{"name":`)
        strings.write_string(&b,serial.text_quote(c.names[zone.name]))
        fmt.sbprintf(&b,`,"ph":"X","pid":1,"tid":%d,"ts":%.3f,"dur":%.3f}}`,zone.thread,f64(zone.start_ns)/1e3,f64(zone.ns)/1e3)
        events+=1
    }
    strings.write_string(&b,"\n]}\n")
    return strings.to_string(b),events
}
