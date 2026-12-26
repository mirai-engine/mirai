package editor

import "core:bufio"
import "core:fmt"
import "core:io"
import "core:math"
import vmem "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mirai:cook/workspace"
import "mirai:editor/api"
import "mirai:host"
import "mirai:platform"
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
PROFILE_SUMMARY_TOP :: 8  // default top zones and GPU passes in profile.capture / profile.summary
PROFILE_SUMMARY_ALLOC_CAP :: 5 // default cap on allocation_sources in profile.summary
// The frames advance runs until the probe volume stops gathering light. A world
// shown anew takes up to 1024 at the least budget of a preset
// (gpu.GI_WARM_UPDATES); one whose lights move never stops.
PROFILE_GI_MAX :: 1200
PROFILE_GI_STEADY :: 240 // of those, past the warm-up
PROFILE_GI_QUIET :: 4    // in a row without work: the GPU says what it traced some frames late
PROFILE_LEAD :: 60       // drawn before seconds, so that what builds up over frames follows the jump of the clock

Api_Profile_Capture_Params :: struct {
    frames:int `mirai:"optional,min=1,max=3600,label=Frames to record"`,
    advance:bool `mirai:"optional,label=Run the frames inside the call and answer with the summary; first it waits until nothing they draw is being made, and runs frames until they stop getting faster, unless those that ran just before already did, since a GPU that idled starts at a lower clock, and until the indirect light gathered. false records the frames the loop runs next (of a window or engine.step or editor.input or play.step) and answers at once: profile.summary answers once they ran"`,
    dt:f32 `mirai:"optional,min=0.0001,max=0.25,unit=s,label=Of each frame a manual editor runs"`,
    seconds:f64 `mirai:"optional,min=-1,max=1e9,unit=s,label=With advance: the clock of the window when the recorded frames start, which water and fog and lights that animate draw by, set once the frames settled; below 0 it goes on. Captures from the same seconds with the same dt and frames draw the same animation. A game that plays goes by its ticks"`,
    label:[32]u8 `mirai:"optional,text,label=Name to tell the capture by"`,
    top:int `mirai:"optional,min=1,max=64,clamp,label=Zones and GPU passes in the summary"`,
    wait:int `mirai:"optional,min=0,max=900,unit=s,label=With advance: how long to queue for a compilation or another measurement that runs and for what the frames draw to be made (the pending of engine.status); past it the call fails"`,
    memory:bool `mirai:"optional,label=Also sample the memory at the end of each frame, in a zone memory of the frame: what the tables and storages of the World hold (the one Play runs, else the scene's), the process and the GPU"`,
    details:bool `mirai:"optional,label=Include the GPU command counts of each pass and of a frame (commands), what the pipelines of each pass ask of a core (pressure), the analytic bytes of the passes (traffic) and uncapped allocation_sources in the summary"`,
    frame_only:bool `mirai:"optional,label=Time the GPU by whole frame (one pass named frame) instead of by pass, which on Metal splits encoders; gpu_ms then compares whole frames. Only this capture"`,
    allow_limited:bool `mirai:"optional,label=Measure with VSync or a frame limit or graphics validation on, or without advance while the frames draw stand-ins for what is being made; the call refuses otherwise and says how to turn them off. The summary says comparable:false"`,
    budget_ms:f32 `mirai:"optional,min=1,max=1000,unit=ms,label=What a frame may take: the summary counts the frames over it; 16.667 is 60 frames a second"`,
    samples:bool `mirai:"optional,label=Also sample the stacks of the threads with rings every ms, for profile.samples: which functions the time of a zone went to. Stopping the threads costs time: compare captures with samples only with captures with samples"`,
}
Api_Profile_Id_Params :: struct {
    id:int `mirai:"optional,min=0,label=Capture; 0 is the last one"`,
    top:int `mirai:"optional,min=1,max=64,clamp,label=Zones and GPU passes in the summary"`,
    details:bool `mirai:"optional,label=Include the GPU command counts of each pass and of a frame (commands), what the pipelines of each pass ask of a core (pressure), the analytic bytes of the passes (traffic) and uncapped allocation_sources in the summary"`,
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
    depth:int `mirai:"optional,min=1,max=8,label=Levels of the zones around and inside it; 1: those right around and right inside"`,
}
Api_Profile_Ignore_Params :: struct {
    name:[PROFILER_NAME]u8 `mirai:"optional,text,label=A zone or a part of the main thread to leave out of the totals (its own time), or a sampled function to leave out of profile.samples; with include, to take back; empty: only answers what is left out"`,
    include:bool `mirai:"optional,label=Take name back into the totals"`,
    clear:bool `mirai:"optional,label=Take every name back into the totals"`,
}
Api_Profile_Ignore :: struct {
    ignored:[]string `mirai:"label=The zones and parts left out of the totals of profile.summary, profile.zone and profile.compare and of the Profiler, which leaves out the same"`,
}
Api_Profile_Compare_Params :: struct {
    base:int `mirai:"optional,min=0,label=Capture to compare against; 0 is the one before id"`,
    baseline:[PROFILE_BASELINE_NAME_BYTES]u8 `mirai:"optional,text,label=A baseline the project saved (profile.save) to compare against instead of base"`,
    id:int `mirai:"optional,min=0,label=Capture compared; 0 is the last one"`,
    top:int `mirai:"optional,min=1,max=64,clamp,label=Zones and GPU passes that changed the most"`,
}
// Chrome: the Trace Event Format (Perfetto, chrome://tracing, Spall).
// Folded: collapsed stacks (flamegraph.pl, inferno, speedscope), the capture as one flame graph.
// Dot: the call graph of the zones for Graphviz (dot -Tsvg), drawn outside the engine.
Profile_Export_Format :: enum u8 {Chrome,Folded,Dot}

Api_Profile_Export_Params :: struct {
    id:int `mirai:"optional,min=0,label=Capture; 0 is the last one"`,
    format:Profile_Export_Format `mirai:"optional,label=Chrome: a trace of every zone; Folded: a line per call path of zones with its self time in ns, for a flame graph; Dot: the zones as a call graph, what calls what with calls and ms per frame"`,
    path:[API_PATH_BYTES]u8 `mirai:"optional,text,label=File to write; empty: .mirai/profiles/profile-<id>.json (or .folded or .dot) of the project"`,
    function:[PROFILE_FUNCTION_NAME]u8 `mirai:"optional,text,label=Dot of a capture with samples: the call graph of the functions of the stacks with this one, as profile.samples names them, instead of the zones"`,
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
    file:string `mirai:"optional,label=Of the loop function it measures: from the root of the project for its packages, else from the root of the engine"`,
    line:int `mirai:"optional,label=Of the declaration of that function"`,
    calls_per_frame:f32,
    self_ms:f32 `mirai:"label=Mean per frame without the zones inside"`,
    total_ms:f32 `mirai:"label=Mean per frame"`,
    p95_ms:f32 `mirai:"label=Of the total per frame"`,
    max_ms:f32 `mirai:"label=Of the total per frame"`,
    share:f32 `mirai:"label=self_ms over the mean frame less the own time of what is ignored"`,
    total_share:f32 `mirai:"label=total_ms over the same"`,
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
    interval_mean_ms:f32 `mirai:"label=Between two images given to the display: on Metal without frame generation, when the display showed them, an image it dropped spanning no interval of its own; otherwise when the swapchain took them"`,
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
    ignored:[]Api_Profile_Stat `mirai:"optional,label=The zones and parts of the main thread left out of parts, zones and the frame that share divides by (profile.ignore), by their own time"`,
    gpu:[]Api_Profile_Pass_Stat `mirai:"optional,label=The GPU passes that cost the most"`,
    commands:rhi.Pass_Commands `mirai:"optional,label=The most a frame recorded of each over all its passes: draws, indirect draws and their records, dispatches of both kinds, pipeline binds, barriers, render passes and Metal encoders (one more at each pass while timed). The same on any machine for the same frames; included when details is true"`,
    command_buffers:int `mirai:"optional,label=The most command buffers a frame submitted whose passes came back; included when details is true"`,
    traffic:Api_Profile_Traffic `mirai:"optional,label=Analytic: the bytes the passes of the views of the last frame read and write by what they declare, each resource used once whole at the size and format the view holds it; leaves out the scene, the targets a stage keeps to itself, caches and compression; included when details is true"`,
    workers:Api_Profile_Workers `mirai:"optional"`,
    gpu_clock:workspace.Gpu_Clock `mirai:"optional,label=Of a capture with advance: the clock of the GPU in MHz right after its last frame and its performance state (0 the fastest), where nvidia-smi says them. Captures at other clocks differ in time by the clock"`,
    gpu_memory:Api_Gpu_Memory `mirai:"label=GPU memory held, driver budget, and count of GPU-local resources spilled to system RAM"`,
    memory:Api_Profile_Memory `mirai:"optional,label=Of a capture with memory"`,
    lost_zones:u64 `mirai:"optional,label=Zones the recorder had no room for"`,
    lost_transfers:int `mirai:"optional,label=Transfer events omitted across the capture"`,
    lost_passes:u64 `mirai:"optional,label=GPU pass details omitted from the recording"`,
    allocation_sources:[]Profile_Allocation `mirai:"optional,label=Largest exclusive allocations across all frames, by bytes (top 5 by default). profile.frames gives the full breakdown"`,
    hidden_allocation_sources:int `mirai:"optional"`,
    allocating_frames:int `mirai:"optional,label=Frames whose code allocated from the allocator of the application; a stable frame allocates nothing (profile.frames says how much)"`,
    notes:[]string `mirai:"optional,label=Non-obvious warnings to know before reading the numbers"`,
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
    maps:int `mirai:"label=Sun shadow levels drawn in this frame"`,
    instances:int `mirai:"label=Instances that handed clusters over, once for each map"`,
    clusters:int `mirai:"label=The clusters the maps drew, once for each map, those of masked materials too"`,
    triangles:int `mirai:"label=Their triangles"`,
    rastered_triangles:Api_Kind_Counts `mirai:"label=Of those triangles, by kind, those that cover a texel center"`,
    small_triangles:Api_Kind_Counts `mirai:"label=Of them, those whose box spans less than a texel each way, by kind"`,
}
Api_Profile_Pass_Stat :: struct {
    name:string,
    mean_ms,p95_ms,max_ms:f32,
    commands:rhi.Pass_Commands `mirai:"optional,label=The most a frame recorded in it of each: draws, indirect draws and their records, dispatches, pipeline binds, barriers, render passes and Metal encoders; included when details is true"`,
    pressure:rhi.Pipeline_Pressure `mirai:"optional,label=The worst any pipeline bound in it asks of a core: registers of a thread (Vulkan with MIRAI_PIPELINE_STATISTICS=1, where the driver says it) and the most threads of a group (Metal: maxTotalThreadsPerThreadgroup, under 1024 when registers limit it); 0 not known; included when details is true"`,
}
Api_Profile_Traffic :: struct {
    views:int `mirai:"label=Views of the last frame counted"`,
    read_mb,written_mb:f32 `mirai:"label=Of all their passes, in MiB"`,
    passes:[]Api_Profile_Pass_Traffic `mirai:"label=By pass, in the order the first view ran them, summed over the views"`,
}
Api_Profile_Pass_Traffic :: struct {
    name:string `mirai:"label=The stage, or the custom pass of a pipeline"`,
    read_mb,written_mb:f32,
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
    depth:int `mirai:"label=1: right around the zone; 2: around that one"`,
    calls_per_frame:f32,
}
Api_Profile_Related :: struct {
    name:string,
    parent:string `mirai:"label=The zone it is right inside: the zone asked at depth 1"`,
    depth:int `mirai:"label=1: right inside the zone; 2: inside one of those"`,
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
    file:string `mirai:"optional,label=Of the loop function it measures: from the root of the project for its packages, else from the root of the engine"`,
    line:int `mirai:"optional,label=Of the declaration of that function"`,
    frames_present:int `mirai:"label=Frames it ran in"`,
    calls:int,
    calls_per_frame:f32,
    total:Api_Profile_Spread `mirai:"label=Of its time per frame"`,
    self:Api_Profile_Spread `mirai:"label=Of its time per frame without the zones inside"`,
    share:f32 `mirai:"label=The mean of self over the mean frame less the own time of what is ignored"`,
    total_share:f32 `mirai:"label=The mean of total over the same"`,
    ignored:bool `mirai:"optional,label=It is left out of the totals (profile.ignore)"`,
    left_out:int `mirai:"optional,label=Zones around or inside it profile.ignore left out of parents and children; what an ignored zone holds hangs from the zone around it"`,
    parents:[]Api_Profile_Parent `mirai:"label=The zones around it, up to depth levels, the nearest first; empty on the workers"`,
    children:[]Api_Profile_Related `mirai:"label=The zones inside it per frame, up to depth levels: by level, then by time; parent makes the tree; empty on the workers"`,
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
    ignored:[]string `mirai:"optional,label=Zones of the main thread left out of zones (profile.ignore)"`,
    notes:[]string `mirai:"label=What to know before reading the changes"`,
}

Api_Profile_Export :: struct {
    id:int,
    path:[API_PATH_BYTES]u8 `mirai:"text"`,
    events:int `mirai:"label=Trace events written (Chrome), call paths (Folded) or zones of the graph (Dot)"`,
    bytes:int,
    left_out:int `mirai:"optional,label=Dot: zones of the main thread profile.ignore left out of the graph"`,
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
    capture_default:=Api_Profile_Capture_Params{frames=120,advance=true,dt=HEADLESS_DT,seconds=-1,top=PROFILE_SUMMARY_TOP,wait=PROFILE_WAIT,budget_ms=PROFILE_BUDGET_MS}
    id_default:=Api_Profile_Id_Params{top=PROFILE_SUMMARY_TOP,budget_ms=PROFILE_BUDGET_MS}
    frames_default:=Api_Profile_Frames_Params{worst=5,first=-1,count=1,depth=3,min_ms=0.02}
    compare_default:=Api_Profile_Compare_Params{top=12}
    api_register(s,st,{name="profile.capture",summary="Records frames to see where their time goes: a zone per part of the frame, per function of the loops and per job, the waits of the renderer and the GPU passes.",params=type_info_of(Api_Profile_Capture_Params),result=type_info_of(Api_Profile_Summary),defaults=&capture_default,run=api_profile_capture})
    api_register(s,st,{name="profile.stop",summary="Ends the capture that is recording before its frames are done; it keeps those it recorded.",params=type_info_of(Api_Profile_Id_Params),result=type_info_of(Api_Profile_Summary),defaults=&id_default,run=api_profile_stop})
    api_register(s,st,{name="profile.list",summary="The captures kept in memory and the one that is recording.",result=type_info_of(Api_Profile_List),flags={.Read_Only},run=api_profile_list})
    api_register(s,st,{name="profile.summary",summary="What a capture says: where the time of its frames went and what bounds them, what the worst frame took its time in, what the capture lacks and notes on how to read it.",params=type_info_of(Api_Profile_Id_Params),result=type_info_of(Api_Profile_Summary),defaults=&id_default,flags={.Read_Only},run=api_profile_summary})
    api_register(s,st,{name="profile.frames",summary="The slowest frames of a capture, or a range of them, zone by zone with their GPU passes: where a spike went.",params=type_info_of(Api_Profile_Frames_Params),result=type_info_of(Api_Profile_Frames),defaults=&frames_default,flags={.Read_Only},run=api_profile_frames})
    api_register(s,st,{name="profile.zone",summary="One zone across a capture: how its time spreads with and without what runs inside it, the zones around and inside it and the frames where it took the longest.",params=type_info_of(Api_Profile_Zone_Params),result=type_info_of(Api_Profile_Zone_Detail),flags={.Read_Only},run=api_profile_zone})
    api_register(s,st,{name="profile.samples",summary="Which functions the time of a capture recorded with samples:true went to, overall or inside one zone: the stacks of the threads sampled every ms, by the function on top (self) and by every function of the stack (inclusive), with file and line.",params=type_info_of(Api_Profile_Samples_Params),result=type_info_of(Api_Profile_Samples),flags={.Read_Only},run=api_profile_samples})
    api_register(s,st,{name="profile.instructions",summary="Where the self time of one function of a capture recorded with samples:true went, instruction by instruction: its code decoded from this process, each instruction with the samples that stopped at it and its line.",params=type_info_of(Api_Profile_Instructions_Params),result=type_info_of(Api_Profile_Instructions),flags={.Read_Only},run=api_profile_instructions})
    api_register(s,st,{name="profile.ignore",summary="Leaves a zone or a part of the main thread out of the totals, as Ignore in totals of the Profiler does: profile.summary, profile.zone and profile.compare leave out its own time from the shares and their lists, and say so.",params=type_info_of(Api_Profile_Ignore_Params),result=type_info_of(Api_Profile_Ignore),run=api_profile_ignore})
    api_register(s,st,{name="profile.compare",summary="Two captures: whether they compare and, when they do, whether the later one saves time, with what changed the most zone by zone and pass by pass.",params=type_info_of(Api_Profile_Compare_Params),result=type_info_of(Api_Profile_Compare),defaults=&compare_default,flags={.Read_Only},run=api_profile_compare})
    api_register(s,st,{name="profile.save",summary="Keeps what profile.compare reads of a capture in the project as a baseline of that name, which profile.compare takes in a later session.",params=type_info_of(Api_Profile_Save_Params),result=type_info_of(Api_Profile_Saved),run=api_profile_save})
    load_default:=Api_Profile_Load_Params{top=PROFILE_LOAD_TOP}
    api_register(s,st,{name="profile.load",summary="Where the seconds of the last load of the document, of Play and of a section went: phase by phase, by kind of asset with the slowest, the loop functions meanwhile and what it waited for until a frame drew with all of it resident; Loading until then.",params=type_info_of(Api_Profile_Load_Params),result=type_info_of(Api_Profile_Loads),defaults=&load_default,flags={.Read_Only},run=api_profile_load})
    cost_default:=Api_Profile_Cost_Params{top=10,dt=HEADLESS_DT}
    api_register(s,st,{name="profile.cost",summary="What one frame of the viewport costs by mesh and by material: the instances, clusters, triangles and pixels the view drew of each and what the maps of the shadows drew, the costliest first.",params=type_info_of(Api_Profile_Cost_Params),result=type_info_of(Api_Profile_Cost),defaults=&cost_default,flags={.Draws,.As_User},run=api_profile_cost})
    gpu_memory_default:=Api_Profile_Gpu_Memory_Params{top=24}
    api_register(s,st,{name="profile.gpu_memory",summary="Reports GPU memory by resource name and kind, with optional session baselines for GPU and CPU allocation changes.",params=type_info_of(Api_Profile_Gpu_Memory_Params),result=type_info_of(Api_Profile_Gpu_Memory),defaults=&gpu_memory_default,flags={.View},run=api_profile_gpu_memory})
    api_register(s,st,{name="profile.export",summary="Writes a capture as a Chrome trace (JSON) for Perfetto, chrome://tracing or Spall, or as folded stacks for a flame graph (flamegraph.pl, inferno, speedscope).",params=type_info_of(Api_Profile_Export_Params),result=type_info_of(Api_Profile_Export),run=api_profile_export})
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

// The frames that ran for the probe volume, and how many in a row found it quiet.
Profile_Gi_Wait :: struct {frames,steady,quiet:int}

// Whether one more frame runs, from what the renderer says after the last:
// settling, it still gathers light (gpu.renderer_gi_settling); warming, that of
// a world shown anew. It settled once quiet reaches PROFILE_GI_QUIET.
profile_gi_next :: proc "contextless" (w:^Profile_Gi_Wait,settling,warming:bool) -> bool {
    w.quiet=settling?0:w.quiet+1
    if settling && !warming {w.steady+=1}
    if w.quiet>=PROFILE_GI_QUIET || w.frames>=PROFILE_GI_MAX || w.steady>=PROFILE_GI_STEADY {return false}
    w.frames+=1
    return true
}

// Runs frames until the probe volume stops gathering light: how many, and whether it did.
@(private)
profile_gi_settle :: proc(s:^Session,dt:f32) -> (frames:int,settled:bool) {
    r:=s.app.renderer
    if r==nil {return 0,true}
    w:Profile_Gi_Wait
    for profile_gi_next(&w,renderer.renderer_gi_settling(r),r.gi_warm || r.gi_warm_spread>0) {
        if api_frames(s,1,dt)==0 || s.quit {break}
    }
    return w.frames,w.quiet>=PROFILE_GI_QUIET
}

@(private)
api_profile_capture :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Profile_Capture_Params)
    if p.seconds>=0 && !p.advance {api.call_fail(call,api.INVALID_PARAMS,"seconds needs advance: without it the frames run in engine.step, which takes its own seconds");return}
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
            api.call_failf(call,api.SERVER_ERROR,"The GPU turn held by %s was still busy after %d s. Check mirai locks before retrying",holder,p.wait)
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
        // The light first: while it gathers, the frames cost more than those after.
        gathered,quiet:=profile_gi_settle(s,p.dt)
        if !quiet {append(&loaded,fmt.aprintf("The indirect light still gathered after %d frames, as where lights move: part of the time of ddgi is that work",gathered,allocator=call.allocator))}
        warmup,settled=profile_settle(s,p.dt)
        warmup+=gathered
        if p.seconds>=0 {
            s.app.seconds=max(p.seconds-PROFILE_LEAD*f64(p.dt),0)
            warmup+=api_frames(s,PROFILE_LEAD,p.dt)
        }
        // What the frames of the warmup found being made.
        if ok,_:=api_view_wait(s,call,p.dt,started,wait);!ok {return}
        if p.seconds>=0 {s.app.seconds=p.seconds}
    }
    c,error:=profile_begin(s,p.frames,base.text_get(p.label[:]),memory=p.memory,samples=p.samples,frame_only=p.frame_only)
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
    if s.app.device!=nil {c.reading.clock,_=workspace.gpu_clock()}
    profile_collect(s)
    api.call_result(call,Api_Profile_Summary)^=profile_summary(c,p.top,p.budget_ms,p.details,s.app,profile_ignored_names(&s.profiles))
}

@(private)
api_profile_stop :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Profile_Id_Params)
    id:=s.profiles.recording
    if id==0 {api.call_fail(call,api.SERVER_ERROR,"Nothing is recording");return}
    host.profile_stop(s.app)
    if c:=api_profile_get(s,call,id);c!=nil {api.call_result(call,Api_Profile_Summary)^=profile_summary(c,p.top,p.budget_ms,p.details,s.app,profile_ignored_names(&s.profiles))}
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
    if c:=api_profile_get(s,call,p.id);c!=nil {api.call_result(call,Api_Profile_Summary)^=profile_summary(c,p.top,p.budget_ms,p.details,s.app,profile_ignored_names(&s.profiles))}
}

// ---------------------------------------------------------------- summary

// The analytic traffic of a capture in MiB.
profile_traffic_out :: proc(c:^Profile_Capture) -> (out:Api_Profile_Traffic) {
    MIB :: f64(1<<20)
    out.views=c.traffic_views
    out.passes=make([]Api_Profile_Pass_Traffic,len(c.traffic))
    read,written:u64
    for pass,i in c.traffic {
        out.passes[i]={pass.name,f32(f64(pass.read)/MIB),f32(f64(pass.written)/MIB)}
        read+=pass.read
        written+=pass.written
    }
    out.read_mb,out.written_mb=f32(f64(read)/MIB),f32(f64(written)/MIB)
    return
}

// Drops repetitive boilerplate notes already evident from conditions or normal
// warmup, keeping only non-obvious warnings.
@(private="file")
profile_summary_notes :: proc(notes:[]string) -> []string {
    if len(notes)==0 {return nil}
    kept:=make([dynamic]string,0,len(notes),context.temp_allocator)
    for note in notes {
        if strings.has_prefix(note,"Headless: ") || strings.has_prefix(note,"Manual editor: ") ||
           strings.has_prefix(note,"No GPU: ") || strings.has_suffix(note,"frames ran before recording, until their times settled") {
            continue
        }
        append(&kept,note)
    }
    return kept[:] if len(kept)>0 else nil
}

profile_summary :: proc(c:^Profile_Capture,top:int,budget_ms:f32=PROFILE_BUDGET_MS,details:=false,app:^host.App=nil,ignored:[]string=nil) -> (out:Api_Profile_Summary) {
    context.allocator=context.temp_allocator
    r:=&c.reading
    out.id,out.label,out.state=c.id,c.label,c.state
    out.frames_recorded,out.frames_requested=len(c.frames),c.requested
    out.conditions=c.conditions
    out.run=c.run
    out.comparable=r.losses=={}
    out.losses=profile_losses_out(r)
    out.notes=profile_summary_notes(r.notes)
    out.gpu_clock=r.clock
    out.gpu_memory=api_gpu_memory(app)
    out.lost_zones=c.lost
    out.lost_passes=c.lost_passes
    out.lost_transfers=r.lost_transfers
    alloc_cap:=top if details else min(top,PROFILE_SUMMARY_ALLOC_CAP)
    out.allocation_sources=c.largest_sources[:clamp(alloc_cap,0,len(c.largest_sources))]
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
    if pres:=profile_presentation(c,spread.mean*f64(n));pres.images>0 {out.presentation=pres}
    if c.memory {
        out.memory=profile_memory(c)
        if out.gpu_memory.used_mb==0 && out.memory.gpu_mb>0 {out.gpu_memory.used_mb=out.memory.gpu_mb}
    }

    aggregates:=profile_aggregate(c)
    parts:=make([dynamic]Api_Profile_Stat)
    zones:=make([dynamic]Api_Profile_Zone)
    covered:=make([]f64,n)
    part_add :: proc(parts:^[dynamic]Api_Profile_Stat,name:string,s:base.Profile_Times) {
        mean,p95,worst:=profile_ms(s.mean),profile_ms(s.p95),profile_ms(s.max)
        if mean>0 || p95>0 || worst>0 {append(parts,Api_Profile_Stat{name,mean,p95,worst})}
    }
    // What is ignored leaves its own time out of the frame the shares divide.
    whole:=spread.mean
    left_out:=make([dynamic]Api_Profile_Stat)
    for a in aggregates {
        if a.worker || !profile_name_in(ignored,c.names[a.name]) {continue}
        own:=profile_spread(a.self)
        whole-=own.mean
        append(&left_out,Api_Profile_Stat{c.names[a.name],profile_ms(own.mean),profile_ms(own.p95),profile_ms(own.max)})
    }
    slice.sort_by(left_out[:],proc(a,b:Api_Profile_Stat) -> bool {return a.mean_ms>b.mean_ms})
    out.ignored=left_out[:]
    for a in aggregates {
        name:=c.names[a.name]
        left:=!a.worker && profile_name_in(ignored,name)
        if !a.worker && profile_is_part(name) {
            for v,i in a.total {covered[i]+=v}
            if !left {part_add(&parts,name,profile_spread(a.total))}
            continue
        }
        if left {continue}
        total,own:=profile_spread(a.total),profile_spread(a.self)
        append(&zones,Api_Profile_Zone{
            name=name,thread=a.worker?"workers":"main",owner=c.owners[a.name].owner,plugin=c.owners[a.name].plugin,
            file=c.owners[a.name].file,line=c.owners[a.name].line,calls_per_frame=profile_ms(f64(a.calls)/f64(n)),
            self_ms=profile_ms(own.mean),total_ms=profile_ms(total.mean),p95_ms=profile_ms(total.p95),max_ms=profile_ms(total.max),
            share=whole>0?profile_ms(own.mean/whole):0,total_share=whole>0?profile_ms(total.mean/whole):0,
        })
    }
    // What the frame zone took besides its parts: the editor between its loops, input, Play.
    other:=make([]f64,n)
    for f,i in c.frames {other[i]=max(f64(f.ns)/1e6-covered[i],0)}
    part_add(&parts,"other",profile_spread(other))
    part_add(&parts,"between",profile_spread(between))
    slice.sort_by(parts[:],proc(a,b:Api_Profile_Stat) -> bool {return a.mean_ms>b.mean_ms})
    slice.sort_by(zones[:],proc(a,b:Api_Profile_Zone) -> bool {return a.self_ms>b.self_ms})
    out.parts=parts[:]
    out.zones=zones[:min(len(zones),top)]

    passes:=profile_passes_by_name(c)
    most:[]rhi.Pass_Commands
    pressure:[]rhi.Pipeline_Pressure
    if details {most,pressure=profile_pass_commands(c)}
    gpu_list:=make([dynamic]Api_Profile_Pass_Stat)
    for values,i in passes {
        pass:=profile_spread(values)
        cmds:=most[i] if i<len(most) else rhi.Pass_Commands{}
        asks:=pressure[i] if i<len(pressure) else rhi.Pipeline_Pressure{}
        append(&gpu_list,Api_Profile_Pass_Stat{c.pass_names[i],profile_ms(pass.mean),profile_ms(pass.p95),profile_ms(pass.max),cmds,asks})
    }
    if details {
        out.commands,out.command_buffers=profile_frame_commands(c)
        out.traffic=profile_traffic_out(c)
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
        out.commands=rhi.pass_commands_add(out.commands,pass.commands,most=false)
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
    out,error:=profile_zone_detail(c,base.text_get(p.name[:]),base.text_get(p.thread[:]),max(p.depth,1),profile_ignored_names(&s.profiles))
    if error!="" {api.call_fail(call,api.INVALID_PARAMS,error);return}
    api.call_result(call,Api_Profile_Zone_Detail)^=out
}

profile_zone_detail :: proc(c:^Profile_Capture,name,thread:string,depth:=1,ignored:[]string=nil) -> (out:Api_Profile_Zone_Detail,error:string) {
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
    if found.name<len(c.owners) {out.file,out.line=c.owners[found.name].file,c.owners[found.name].line}
    out.frames_present,out.calls=found.frames_present,found.calls
    out.calls_per_frame=profile_ms(f64(found.calls)/n)
    total,own:=profile_spread(found.total),profile_spread(found.self)
    out.total={profile_ms(total.mean),profile_ms(total.p50),profile_ms(total.p95),profile_ms(total.max)}
    out.self={profile_ms(own.mean),profile_ms(own.p50),profile_ms(own.p95),profile_ms(own.max)}
    frames:=make([]f64,len(c.frames))
    for f,i in c.frames {frames[i]=profile_frame_ms(f)}
    whole:=profile_spread(frames).mean
    for a in aggregates {
        if !a.worker && profile_name_in(ignored,c.names[a.name]) {whole-=profile_spread(a.self).mean}
    }
    if whole>0 {out.share,out.total_share=profile_ms(own.mean/whole),profile_ms(total.mean/whole)}
    out.ignored=!found.worker && profile_name_in(ignored,name)

    // Parents and children up to depth levels: on the main thread, where zones nest.
    if !found.worker {
        Around :: struct {name,depth:int}
        Inside :: struct {parent,name,depth:int}
        parents:=make(map[Around]int)
        children:=make(map[Inside][2]f64) // calls, ms
        left_out:=make(map[int]bool)
        for f in c.frames {
            zones:=c.zones[f.zone_first:][:f.zone_count]
            for zone,i in zones {
                if zone.name!=found.name {continue}
                // Before it in the order they began, each zone less deep than the last found holds it.
                need:=zone.depth
                for j:=i-1;j>=0 && zone.depth-need<depth;j-=1 {
                    // Ended before it did: a zone of an earlier branch, not around it.
                    if zones[j].depth>=need || zones[j].start_ns+zones[j].ns<zone.start_ns+zone.ns {continue}
                    need=zones[j].depth
                    if profile_name_in(ignored,c.names[zones[j].name]) {left_out[zones[j].name]=true;continue}
                    parents[{zones[j].name,zone.depth-need}]+=1
                }
                // After it, until one as shallow: the zone open nearest above holds
                // each, still open when it began. A level a lost zone left empty, or an
                // ignored zone left (profile.ignore), takes the one above it, never a
                // zone of an earlier branch.
                Held :: struct {name:int,end_ns:i64}
                open:[PROFILE_DEPTH_MAX]Held
                for &o in open {o={-1,0}}
                open[zone.depth%PROFILE_DEPTH_MAX]={zone.name,zone.start_ns+zone.ns}
                for j in i+1..<len(zones) {
                    inner:=zones[j]
                    if inner.depth<=zone.depth {break}
                    level:=inner.depth-zone.depth
                    if profile_name_in(ignored,c.names[inner.name]) {
                        open[inner.depth%PROFILE_DEPTH_MAX]={-1,inner.start_ns+inner.ns}
                        if level<=depth {left_out[inner.name]=true}
                        continue
                    }
                    open[inner.depth%PROFILE_DEPTH_MAX]={inner.name,inner.start_ns+inner.ns}
                    if level>depth {continue}
                    parent:=zone.name
                    for d:=inner.depth-1;d>zone.depth;d-=1 {
                        held:=open[d%PROFILE_DEPTH_MAX]
                        if held.name>=0 && held.end_ns>=inner.start_ns+inner.ns {parent=held.name;break}
                    }
                    key:=Inside{parent,inner.name,level}
                    v:=children[key]
                    children[key]={v[0]+1,v[1]+f64(inner.ns)/1e6}
                }
            }
        }
        around:=make([dynamic]Api_Profile_Parent)
        for key,calls in parents {append(&around,Api_Profile_Parent{c.names[key.name],key.depth,profile_ms(f64(calls)/n)})}
        slice.sort_by(around[:],proc(a,b:Api_Profile_Parent) -> bool {return a.depth!=b.depth?a.depth<b.depth:a.calls_per_frame>b.calls_per_frame})
        out.parents=around[:]
        list:=make([dynamic]Api_Profile_Related)
        for key,v in children {append(&list,Api_Profile_Related{c.names[key.name],c.names[key.parent],key.depth,profile_ms(v[0]/n),profile_ms(v[1]/n)})}
        slice.sort_by(list[:],proc(a,b:Api_Profile_Related) -> bool {return a.depth!=b.depth?a.depth<b.depth:a.total_ms>b.total_ms})
        out.children=list[:min(len(list),16*depth)]
        out.left_out=len(left_out)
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
api_profile_ignore :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Profile_Ignore_Params)
    name:=base.text_get(p.name[:])
    if p.clear {profile_include_all(&s.profiles)}
    if p.include && name=="" {api.call_fail(call,api.INVALID_PARAMS,"include takes back a name: pass name, or clear to take back all");return}
    if name!="" && !profile_ignore(&s.profiles,name,!p.include) {
        api.call_failf(call,api.INVALID_PARAMS,"At most %d names are left out at once: take one back with include, or all with clear",PROFILE_IGNORED)
        return
    }
    api.call_result(call,Api_Profile_Ignore)^={profile_ignored_names(&s.profiles)}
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
        api.call_result(call,Api_Profile_Compare)^=profile_compare(&before,&after,p.top,profile_ignored_names(&s.profiles))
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
    api.call_result(call,Api_Profile_Compare)^=profile_compare(&before,&after,p.top,profile_ignored_names(&s.profiles))
}

profile_compare :: proc(a,b:^Profile_Digest,top:int,ignored:[]string=nil) -> (out:Api_Profile_Compare) {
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
        if !z.worker && profile_name_in(ignored,z.name) {continue}
        y,found:=mb[key]
        if !found {append(&only_a,z.name);continue}
        d:=delta(z.self_ms,y)
        append(&changes,Api_Profile_Change{z.name,z.worker?"workers":"main",d.base,d.id,d.delta,d.delta_pct})
    }
    for z in b.zones {if (Key{z.name,z.worker}) not_in seen {append(&only_b,z.name)}}
    slice.sort_by(changes[:],proc(x,y:Api_Profile_Change) -> bool {return abs(x.delta_ms)>abs(y.delta_ms)})
    out.zones=changes[:min(len(changes),top)]
    out.only_in_base,out.only_in_id=only_a[:min(len(only_a),top)],only_b[:min(len(only_b),top)]
    out.ignored=ignored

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
    difference_check(&list,"frame_only",a.frame_only,b.frame_only,true)
    if a.samples!=b.samples {
        difference_check(&list,"samples",a.samples,b.samples,true)
    } else {
        difference_check(&list,"samples",before.sampled,after.sampled,true)
    }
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
    difference_check(&list,"thermal",a.thermal,b.thermal,false)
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
    // The graph of the functions around one: made before the file is, so that
    // a function no sample has fails without writing anything.
    graph:strings.Builder
    graph_nodes:int
    if function:=base.text_get(p.function[:]);function!="" {
        if p.format!=.Dot {api.call_fail(call,api.INVALID_PARAMS,"function draws a call graph: format Dot");return}
        if !c.sampled {api.call_failf(call,api.INVALID_PARAMS,"Capture %d sampled no stacks: record with profile.capture samples:true",c.id);return}
        if profile_code_reloaded(s,c) {api.call_fail(call,api.INVALID_PARAMS,profile_code_reloaded_text(c));return}
        symbols:platform.Sampler_Symbols
        context.user_ptr=profile_symbols_open(&symbols)
        defer platform.sampler_symbols_close(&symbols)
        graph=strings.builder_make(context.temp_allocator)
        error:string
        graph_nodes,error=profile_function_dot(c,strings.to_writer(&graph),function,profile_symbolize)
        if error!="" {api.call_fail(call,api.INVALID_PARAMS,error);return}
    }
    path,native:=project.path_native(base.text_get(p.path[:]))
    if !native {api.call_failf(call,api.INVALID_PARAMS,"%s: %s",path,document_error_text(.Bad_Path));return}
    if path=="" {
        if !s.has_project {api.call_fail(call,api.INVALID_PARAMS,"Without a project there is no .mirai folder: pass path");return}
        folder:=project.path(project.folder_path(s.project_root,.Generated,context.temp_allocator),"profiles",allocator=context.temp_allocator)
        if os.make_directory_all(folder)!=nil {api.call_failf(call,api.SERVER_ERROR,"%s could not be made",folder);return}
        extensions:=PROFILE_EXPORT_EXTENSIONS
        path=project.path(folder,fmt.tprintf("profile-%d.%s",c.id,extensions[p.format]),allocator=context.temp_allocator)
    }
    // Written as it is made: a capture of 262144 zones is tens of MB of text.
    file,open_error:=os.create(path)
    if open_error!=nil {api.call_failf(call,api.SERVER_ERROR,"%s could not be written",path);return}
    defer os.close(file)
    out:bufio.Writer
    bufio.writer_init(&out,os.to_writer(file),1<<16,context.temp_allocator)
    w:=bufio.writer_to_writer(&out)
    events,left_out:int
    switch p.format {
    case .Chrome:events=profile_trace(c,w)
    case .Folded:
        // With samples, the functions under the zones, named as profile.samples names them.
        if c.sampled {
            symbols:platform.Sampler_Symbols
            context.user_ptr=profile_symbols_open(&symbols)
            defer platform.sampler_symbols_close(&symbols)
            events=profile_folded_sampled(c,w,profile_symbolize)
        } else {
            events=profile_folded(c,w)
        }
    case .Dot:
        if graph_nodes>0 {
            io.write_string(w,strings.to_string(graph))
            events=graph_nodes
        } else {
            events,left_out=profile_dot_ignoring(c,w,profile_ignored_names(&s.profiles))
        }
    }
    if bufio.writer_flush(&out)!=nil {api.call_failf(call,api.SERVER_ERROR,"%s could not be written",path);return}
    size,_:=os.file_size(file)
    r:=api.call_result(call,Api_Profile_Export)
    r.id,r.events,r.bytes,r.left_out=c.id,events,int(size),left_out
    base.text_set(r.path[:],path)
}

// The capture in the Trace Event Format: a complete event per zone, a thread
// per ring, one per GPU pass where it ran, and counters with the time of
// each frame and of the GPU.
profile_trace :: proc(c:^Profile_Capture,w:io.Writer) -> (events:int) {
    io.write_string(w,`{"displayTimeUnit":"ms","traceEvents":[`)
    first:=true
    event :: proc(w:io.Writer,first:^bool) {
        if !first^ {io.write_byte(w,',')}
        first^=false
        io.write_byte(w,'\n')
    }
    for thread in 0..<max(c.threads,1) {
        event(w,&first)
        fmt.wprintf(w,`{{"name":"thread_name","ph":"M","pid":1,"tid":%d,"args":{{"name":"%s"}}}}`,thread,thread==0?"main":fmt.tprintf("worker %d",thread))
        events+=1
    }
    gpu_thread:=max(c.threads,1)
    if len(c.passes)>0 {
        event(w,&first)
        fmt.wprintf(w,`{{"name":"thread_name","ph":"M","pid":1,"tid":%d,"args":{{"name":"GPU"}}}}`,gpu_thread)
        events+=1
    }
    for pass in c.passes {
        event(w,&first)
        io.write_string(w,`{"name":`)
        io.write_string(w,serial.text_quote(c.pass_names[pass.name]))
        fmt.wprintf(w,`,"ph":"X","pid":1,"tid":%d,"ts":%.3f,"dur":%.3f}}`,gpu_thread,f64(pass.start_ns)/1e3,f64(pass.ns)/1e3)
        events+=1
    }
    for f,i in c.frames {
        event(w,&first)
        fmt.wprintf(w,`{{"name":"frame %d","ph":"X","pid":1,"tid":0,"ts":%.3f,"dur":%.3f}}`,i,f64(f.start_ns)/1e3,f64(f.ns)/1e3)
        event(w,&first)
        fmt.wprintf(w,`{{"name":"ms","ph":"C","pid":1,"ts":%.3f,"args":{{"frame":%.3f,"gpu":%.3f,"wait":%.3f}}}}`,f64(f.start_ns)/1e3,profile_frame_ms(f),f64(f.gpu_ms),f64(f.wait_ms))
        events+=2
        if c.memory {
            event(w,&first)
            fmt.wprintf(w,`{{"name":"MB","ph":"C","pid":1,"ts":%.3f,"args":{{"world":%.2f,"private":%.2f,"gpu":%.2f}}}}`,f64(f.start_ns)/1e3,profile_mb(f.memory.world),profile_mb(i64(f.memory.process.private)),profile_mb(i64(f.memory.gpu)))
            events+=1
        }
    }
    for zone in c.zones {
        event(w,&first)
        io.write_string(w,`{"name":`)
        io.write_string(w,serial.text_quote(c.names[zone.name]))
        fmt.wprintf(w,`,"ph":"X","pid":1,"tid":%d,"ts":%.3f,"dur":%.3f`,zone.thread,f64(zone.start_ns)/1e3,f64(zone.ns)/1e3)
        // Where a loop function is, for the viewers that show the args of an event.
        if zone.name<len(c.owners) && c.owners[zone.name].file!="" {
            io.write_string(w,`,"args":{"file":`)
            io.write_string(w,serial.text_quote(c.owners[zone.name].file))
            fmt.wprintf(w,`,"line":%d}}`,c.owners[zone.name].line)
        }
        io.write_byte(w,'}')
        events+=1
    }
    io.write_string(w,"\n]}\n")
    return
}

// The capture as collapsed stacks: a line "thread;outer;...;zone ns" per call
// path of zones, with the self time of that path summed over every frame, in
// lines sorted by path. Nesting comes from depth and time: a zone hangs from
// the last zone one level up on its thread that was still open when it began,
// and from "?" when that one was lost. The frame zone of the main thread is
// not in a capture, so main paths begin at its parts.
profile_folded :: proc(c:^Profile_Capture,w:io.Writer) -> (paths:int) {return profile_folded_sampled(c,w,nil)}

// profile_folded, and of a capture with samples, named by symbolize, the
// functions under the zones: each sample inside a zone adds the period to the
// path of that zone followed by its stack, the outermost function first, and
// the zone's own line keeps what its samples do not explain. A sample inside
// no zone is left out, as profile.samples leaves it.
profile_folded_sampled :: proc(c:^Profile_Capture,w:io.Writer,symbolize:Profile_Symbolize) -> (paths:int) {
    Open :: struct {name:int,end_ns:i64}
    zones:=slice.clone(c.zones,context.temp_allocator)
    slice.sort_by(zones,proc(a,b:Profile_Zone_Record) -> bool {
        if a.thread!=b.thread {return a.thread<b.thread}
        if a.start_ns!=b.start_ns {return a.start_ns<b.start_ns}
        return a.depth<b.depth
    })
    // The samples by thread and time, swept with the zones of their thread.
    Key :: struct {thread:int,ns:i64,index:int}
    order:[]Key
    if symbolize!=nil && c.sampled {
        order=make([]Key,len(c.samples),context.temp_allocator)
        for sample,i in c.samples {order[i]={sample.thread,sample.ns,i}}
        slice.sort_by(order,proc(a,b:Key) -> bool {return a.thread!=b.thread?a.thread<b.thread:a.ns<b.ns})
    }
    period_ns:=i64(c.sample_period_us)*1000
    names:Profile_Symbol_Names
    names.names=make(map[[2]uintptr]string,64,context.temp_allocator)
    names.places=make(map[string]Profile_Place,64,context.temp_allocator)
    totals:=make(map[string]i64,64,context.temp_allocator)
    explained:=make(map[string]i64,64,context.temp_allocator) // of a zone's path, the time its samples took
    path:=strings.builder_make(context.temp_allocator)
    stack:[PROFILE_DEPTH_MAX]Open
    height,thread,lowest,next:=0,-1,0,0
    label:string
    // The path of the zones open at ns, into path: "" when none is.
    zone_path :: proc(path:^strings.Builder,label:string,stack:[]Open,names:[]string,ns:i64,starting:bool) -> bool {
        height:=len(stack)
        if !starting {
            for height>0 && stack[height-1].end_ns<=ns {height-=1}
            if height==0 {return false}
        }
        strings.builder_reset(path)
        strings.write_string(path,label)
        for open in stack[:height] {
            strings.write_byte(path,';')
            outer:=open.name>=0 && open.end_ns>=ns
            folded_name(path,outer?names[open.name]:"?")
        }
        return true
    }
    // The samples of the thread swept so far taken before (until_thread, until_ns).
    samples_until :: proc(c:^Profile_Capture,order:[]Key,next:^int,until_thread:int,until_ns:i64,thread:int,label:string,stack:[]Open,
        path:^strings.Builder,totals,explained:^map[string]i64,names:^Profile_Symbol_Names,symbolize:Profile_Symbolize,period_ns:i64) {
        for next^<len(order) {
            key:=order[next^]
            if key.thread>until_thread || (key.thread==until_thread && key.ns>=until_ns) {return}
            next^+=1
            if key.thread!=thread {continue} // a thread of no zones
            if !zone_path(path,label,stack,c.names,key.ns,false) {continue}
            zone:=strings.clone(strings.to_string(path^),context.temp_allocator)
            explained[zone]+=period_ns
            frames:=c.samples[key.index].frames
            for i:=len(frames)-1;i>=0;i-=1 {
                strings.write_byte(path,';')
                folded_name(path,profile_symbol_name(names,symbolize,frames[i],i>0))
            }
            whole:=strings.to_string(path^)
            if whole not_in totals^ {whole=strings.clone(whole,context.temp_allocator)}
            totals[whole]+=period_ns
        }
    }
    for zone,i in zones {
        samples_until(c,order,&next,zone.thread,zone.start_ns,thread,label,stack[:height],&path,&totals,&explained,&names,symbolize,period_ns)
        if zone.thread!=thread {
            thread,height,lowest=zone.thread,0,max(int)
            label=thread==0?"main":fmt.tprintf("worker %d",thread)
            for other in zones[i:] {
                if other.thread!=thread {break}
                lowest=min(lowest,other.depth)
            }
        }
        depth:=clamp(zone.depth-lowest,0,PROFILE_DEPTH_MAX-1)
        for level in height..<depth {stack[level]={name=-1}}
        stack[depth]={zone.name,zone.start_ns+zone.ns}
        height=depth+1
        if zone.self_ns<=0 {continue}
        zone_path(&path,label,stack[:height],c.names,zone.start_ns,true)
        key:=strings.to_string(path)
        if key not_in totals {key=strings.clone(key,context.temp_allocator)}
        totals[key]+=zone.self_ns
    }
    samples_until(c,order,&next,max(int),0,thread,label,stack[:height],&path,&totals,&explained,&names,symbolize,period_ns)
    for zone,ns in explained {
        if zone in totals {totals[zone]=max(totals[zone]-ns,0)}
    }
    keys:=make([dynamic]string,0,len(totals),context.temp_allocator)
    for key,ns in totals {
        if ns>0 {append(&keys,key)}
    }
    slice.sort(keys[:])
    for key in keys {fmt.wprintf(w,"%s %d\n",key,totals[key])}
    return len(keys)
}

PROFILE_EXPORT_EXTENSIONS :: [Profile_Export_Format]string{.Chrome="json",.Folded="folded",.Dot="dot"}

// A call graph of a capture, as the DOT export writes it and the Call graph
// of the profiler draws it: of its zones, or of the functions of its samples
// around one. heat is the share of the mean frame (zones) or of the stacks
// with the function (functions), 0 to 1.
Profile_Graph_Node :: struct {
    name:string,
    worker:bool,         // zones: of the workers, not of the main thread
    ms,self_ms:f64,      // zones: per frame
    stacks,top:int,      // functions: the stacks it is in, and on top of
    heat:f64,
}
Profile_Graph_Edge :: struct {
    from,to:int,         // nodes
    calls,ms:f64,        // zones: per frame
    stacks:int,          // functions
    heat:f64,
}
Profile_Graph :: struct {
    nodes:[]Profile_Graph_Node,
    edges:[]Profile_Graph_Edge,
    frame_ms:f64,        // zones: the mean frame, less the own time of what is ignored
    left_out:int,        // zones: of the main thread profile.ignore left out
    holding:int,         // functions: stacks with the function
    function:int,        // functions: the node of the one asked for
}

// The capture as the call graph of its zones: a node per zone and kind of
// thread with its own and whole time per frame, an edge per zone right inside
// another with its calls and time per frame. The zones of the main thread
// ignored leaves out (profile.ignore) are not in it: what they hold hangs from
// the zone around them, and the frame the heat divides loses their own time,
// as the shares of profile.summary do. The main thread's zones come first, by
// name, then the workers'. In context.temp_allocator.
profile_zone_graph :: proc(c:^Profile_Capture,ignored:[]string) -> (g:Profile_Graph) {
    Node :: struct {name:int,worker:bool}
    Edge :: struct {from,to:Node}
    Sum :: struct {calls:int,ns,self_ns:i64}
    Open :: struct {node:Node,end_ns:i64}
    allocator:=context.temp_allocator
    zones:=slice.clone(c.zones,allocator)
    slice.sort_by(zones,proc(a,b:Profile_Zone_Record) -> bool {
        if a.thread!=b.thread {return a.thread<b.thread}
        if a.start_ns!=b.start_ns {return a.start_ns<b.start_ns}
        return a.depth<b.depth
    })
    sums:=make(map[Node]Sum,64,allocator)
    edges:=make(map[Edge]Sum,64,allocator)
    stack:[PROFILE_DEPTH_MAX]Open
    thread:=-1
    out_names:=make(map[int]bool,8,allocator)
    ignored_ns:i64
    for zone in zones {
        if zone.thread!=thread {thread=zone.thread;stack={}}
        node:=Node{zone.name,zone.thread!=0}
        depth:=clamp(zone.depth,0,PROFILE_DEPTH_MAX-1)
        if zone.thread==0 && profile_name_in(ignored,c.names[zone.name]) {
            // Left out: in its place, the zone around it, open until it ends.
            out_names[zone.name]=true
            ignored_ns+=zone.self_ns
            parent:=stack[max(depth-1,0)]
            stack[depth]={parent.node,zone.start_ns+zone.ns} if depth>0 && parent.end_ns>0 else {}
            continue
        }
        sum:=sums[node]
        sums[node]={sum.calls+1,sum.ns+zone.ns,sum.self_ns+zone.self_ns}
        // Right inside the zone open one level up, when that one holds it.
        if parent:=stack[max(depth-1,0)];depth>0 && parent.end_ns>0 && parent.end_ns>=zone.start_ns+zone.ns {
            e:=edges[{parent.node,node}]
            edges[{parent.node,node}]={e.calls+1,e.ns+zone.ns,0}
        }
        stack[depth]={node,zone.start_ns+zone.ns}
    }
    n:=f64(max(len(c.frames),1))
    g.frame_ms=f64(c.reading.spread.mean)-f64(ignored_ns)/1e6/n
    g.left_out=len(out_names)
    heat :: proc(ms,frame:f64) -> f64 {return clamp(ms/frame,0,1) if frame>0 else 0}
    keys,_:=slice.map_keys(sums,allocator)
    slice.sort_by(keys,proc(a,b:Node) -> bool {return a.worker!=b.worker?!a.worker:a.name<b.name})
    ids:=make(map[Node]int,len(keys),allocator)
    g.nodes=make([]Profile_Graph_Node,len(keys),allocator)
    for key,i in keys {
        ids[key]=i
        sum:=sums[key]
        ms:=f64(sum.ns)/1e6/n
        g.nodes[i]={name=c.names[key.name],worker=key.worker,ms=ms,self_ms=f64(sum.self_ns)/1e6/n,heat=heat(ms,g.frame_ms)}
    }
    edge_keys,_:=slice.map_keys(edges,allocator)
    slice.sort_by(edge_keys,proc(a,b:Edge) -> bool {
        if a.from!=b.from {return a.from.worker!=b.from.worker?!a.from.worker:a.from.name<b.from.name}
        return a.to.worker!=b.to.worker?!a.to.worker:a.to.name<b.to.name
    })
    g.edges=make([]Profile_Graph_Edge,len(edge_keys),allocator)
    for key,i in edge_keys {
        e:=edges[key]
        ms:=f64(e.ns)/1e6/n
        g.edges[i]={from=ids[key.from],to=ids[key.to],calls=f64(e.calls)/n,ms=ms,heat=heat(ms,g.frame_ms)}
    }
    return
}

// The capture as the call graph of its zones, for Graphviz: profile_zone_graph
// as a box a zone, in a cluster of the main thread and one of the workers. As
// the call graph of Luke Stackwalker, both take a hue from green to red by
// their heat, and an arrow under PROFILE_DOT_FAINT of it is dotted.
profile_dot :: proc(c:^Profile_Capture,w:io.Writer) -> (nodes:int) {
    nodes,_=profile_dot_ignoring(c,w,nil)
    return
}

profile_dot_ignoring :: proc(c:^Profile_Capture,w:io.Writer,ignored:[]string) -> (nodes,left_out:int) {
    g:=profile_zone_graph(c,ignored)
    hue :: proc(h:f64) -> string {return fmt.tprintf("%.3f 0.85 0.80",0.33*(1-h))}
    fmt.wprintf(w,"digraph \"capture %d\" {{\n",c.id)
    fmt.wprintf(w,"    label=\"capture %d: %d frames, %.2f ms a frame%s\"; labelloc=t; fontname=\"Sans\";\n",c.id,len(c.frames),g.frame_ms,
        fmt.tprintf(" less %d zones left out (profile.ignore)",g.left_out) if g.left_out>0 else "")
    io.write_string(w,"    node [shape=box, style=filled, fontname=\"Sans\", fontsize=11];\n    edge [fontname=\"Sans\", fontsize=9];\n")
    for worker in ([2]bool{false,true}) {
        fmt.wprintf(w,"    subgraph cluster_%s {{\n        label=\"%s\";\n","workers" if worker else "main","workers" if worker else "main thread")
        for node,id in g.nodes {
            if node.worker!=worker {continue}
            h:=node.heat
            fmt.wprintf(w,"        n%d [label=\"",id)
            dot_name(w,node.name)
            fmt.wprintf(w,"\\nself %.3f ms, total %.3f ms\\n%.1f%% of the frame\", color=\"%s\", fillcolor=\"%.3f 0.25 1.0\", penwidth=%.1f];\n",node.self_ms,node.ms,h*100,hue(h),0.33*(1-h),1+2*h)
        }
        io.write_string(w,"    }\n")
    }
    for e in g.edges {
        h:=e.heat
        fmt.wprintf(w,"    n%d -> n%d [label=\"%.2f calls, %.3f ms\", color=\"%s\", penwidth=%.1f%s];\n",e.from,e.to,e.calls,e.ms,hue(h),1+3*h,", style=dotted" if h<PROFILE_DOT_FAINT else "")
    }
    io.write_string(w,"}\n")
    return len(g.nodes),g.left_out
}

PROFILE_DOT_FAINT :: 0.08 // of the mean frame: an arrow that carries less is dotted
PROFILE_DOT_FUNCTIONS :: 48 // functions of a call graph of functions, those in the most stacks

// The call graph of the functions of the stacks with function, as Luke
// Stackwalker draws the graph around a function: a node a function, with the
// stacks it is in and those it is on top of; an edge a function right inside
// another, with the stacks it is in. The PROFILE_DOT_FUNCTIONS in the most
// stacks, function always among them, the most first. In context.temp_allocator.
profile_function_graph :: proc(c:^Profile_Capture,function:string,symbolize:Profile_Symbolize) -> (g:Profile_Graph,error:string) {
    context.allocator=context.temp_allocator
    inside,_,problem:=profile_samples_inside(c,"","")
    if problem!="" {return {},problem}
    Node :: struct {stacks,top:int}
    Edge :: struct {from,to:string}
    names:Profile_Symbol_Names
    counts:=make(map[string]Node)
    edges:=make(map[Edge]int)
    holding:=0
    stack:[platform.SAMPLE_FRAMES]string
    for index in inside {
        frames:=c.samples[index].frames
        found:=false
        for address,i in frames {
            stack[i]=profile_symbol_name(&names,symbolize,address,i>0)
            found||=stack[i]==function
        }
        if !found {continue}
        holding+=1
        // Each function and each arrow once a stack, however many times it recurses.
        for name,i in stack[:len(frames)] {
            if slice.contains(stack[:i],name) {continue}
            n:=counts[name]
            n.stacks+=1
            if i==0 {n.top+=1}
            counts[name]=n
        }
        for i in 1..<len(frames) {
            e:=Edge{stack[i],stack[i-1]}
            repeated:=false
            for j in 1..<i {repeated||=stack[j]==e.from && stack[j-1]==e.to}
            if !repeated {edges[e]+=1}
        }
    }
    if holding==0 {return {},fmt.tprintf("No sample of capture %d has %q in its stack: profile.samples lists the functions",c.id,function)}
    Ranked :: struct {name:string,stacks:int}
    order:=make([]Ranked,len(counts))
    {
        k:=0
        for name,n in counts {order[k]={name,n.stacks};k+=1}
    }
    slice.sort_by(order,proc(a,b:Ranked) -> bool {return a.stacks!=b.stacks?a.stacks>b.stacks:a.name<b.name})
    kept:=make(map[string]int)
    for r in order {
        if len(kept)>=PROFILE_DOT_FUNCTIONS && r.name!=function {continue}
        kept[r.name]=len(kept)
    }
    heat :: proc(n,whole:int) -> f64 {return clamp(f64(n)/f64(max(whole,1)),0,1)}
    g.holding=holding
    g.nodes=make([]Profile_Graph_Node,len(kept))
    for r in order {
        id,found:=kept[r.name]
        if !found {continue}
        n:=counts[r.name]
        g.nodes[id]={name=r.name,stacks=n.stacks,top=n.top,heat=heat(n.stacks,holding)}
        if r.name==function {g.function=id}
    }
    edge_keys,_:=slice.map_keys(edges)
    slice.sort_by(edge_keys,proc(a,b:Edge) -> bool {return a.from!=b.from?a.from<b.from:a.to<b.to})
    g.edges=make([]Profile_Graph_Edge,len(edge_keys))
    count:=0
    for e in edge_keys {
        from,known_from:=kept[e.from]
        to,known_to:=kept[e.to]
        if !known_from || !known_to {continue}
        g.edges[count]={from=from,to=to,stacks=edges[e],heat=heat(edges[e],holding)}
        count+=1
    }
    g.edges=g.edges[:count]
    return
}

// profile_function_graph for Graphviz: hue and width by heat, dotted under
// PROFILE_DOT_FAINT, function framed bold.
profile_function_dot :: proc(c:^Profile_Capture,w:io.Writer,function:string,symbolize:Profile_Symbolize) -> (nodes:int,error:string) {
    g,problem:=profile_function_graph(c,function,symbolize)
    if problem!="" {return 0,problem}
    hue :: proc(h:f64) -> string {return fmt.tprintf("%.3f 0.85 0.80",0.33*(1-h))}
    fmt.wprintf(w,"digraph \"capture %d: ",c.id)
    dot_name(w,function)
    fmt.wprintf(w,"\" {{\n    label=\"capture %d: the %d stacks with ",c.id,g.holding)
    dot_name(w,function)
    io.write_string(w,"\"; labelloc=t; fontname=\"Sans\";\n    node [shape=box, style=filled, fontname=\"Sans\", fontsize=11];\n    edge [fontname=\"Sans\", fontsize=9];\n")
    for node,id in g.nodes {
        h:=node.heat
        fmt.wprintf(w,"    n%d [label=\"",id)
        dot_name(w,node.name)
        fmt.wprintf(w,"\\n%d stacks, %d on top\", color=\"%s\", fillcolor=\"%.3f 0.25 1.0\", penwidth=%.1f%s];\n",node.stacks,node.top,hue(h),0.33*(1-h),1+2*h,", style=\"filled,bold\"" if id==g.function else "")
    }
    for e in g.edges {
        h:=e.heat
        fmt.wprintf(w,"    n%d -> n%d [label=\"%d\", color=\"%s\", penwidth=%.1f%s];\n",e.from,e.to,e.stacks,hue(h),1+3*h,", style=dotted" if h<PROFILE_DOT_FAINT else "")
    }
    io.write_string(w,"}\n")
    return len(g.nodes),""
}

// A name inside the quotes of a DOT label.
@(private="file")
dot_name :: proc(w:io.Writer,name:string) {
    for r in name {
        switch r {
        case '"','\\': io.write_byte(w,'\\');io.write_rune(w,r)
        case '\n','\r': io.write_byte(w,' ')
        case: io.write_rune(w,r)
        }
    }
}

// ';' separates the frames of a path and a line ends it: a zone name keeps neither.
@(private="file")
folded_name :: proc(b:^strings.Builder,name:string) {
    for r in name {
        strings.write_rune(b,r==';' || r=='\n' || r=='\r'?'_':r)
    }
}
