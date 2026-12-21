package mirai_render

import "core:os"
import "core:sync"
import si "core:sys/info"
import "core:thread"
import "core:time"
import "mirai:rhi"
import "mirai:std/base"

// The variants of the stages a frame asks for (pipeline_of) and, with
// Renderer_Desc.pipeline_thread, the pipelines of the stages of Surface
// programs (program_stages.odin), made on threads of the renderer: a frame
// that asks for one the driver has to compile does not wait for it, and
// draws without it until a later frame finds it made; one the device keeps
// across runs is made where it is asked for when the frame would draw a
// stand-in without it (pipeline_make). Those a frame draws a stand-in without
// go first, those of the latest frame before those of a view that left them
// (or of the tracer the rays left), then those that only spare work and those
// asked ahead of time (the stages of programs edited since the renderer
// started, what arrived in the scene), which no frame is short of.
// Without pipelines_async the pipelines of programs are made where they are
// asked for, and a frame waits for a variant.

PIPELINE_JOBS :: 256 // pipelines asked for and not yet in place; past them one is asked for again later
// If "cached" synchronous compiles hitch past this threshold repeatedly (e.g.
// driver evicted its disk cache), stop trusting the sync fast-path and compile
// asynchronously on the pipeline threads instead.
PIPELINE_KEPT_HITCH :: 50 * time.Millisecond
PIPELINE_KEPT_HITCHES :: 2

@(private)
Pipeline_Job :: struct {
	owner:    ^rhi.Pipeline, // where the frames find it once it is in place
	graphics: rhi.Graphics_Pipeline_Desc,
	compute:  rhi.Compute_Pipeline_Desc, // made instead when it has a shader
	made:     rhi.Pipeline,
	state:    Pipeline_Job_State,
	needed:   u64,  // one more than Renderer.frame of the last frame that drew a stand-in without it: the latest is made first; 0: none did (asked ahead of time, or it only spares work)
	cost:     int,  // bytes of its shaders: what the memory of its compile is charged by
	record:   u64,  // its Pipeline_Record, by sequence; 0: none
	feature:  Render_Feature, // with featured: the feature it is made for (feature_ask)
	featured: bool,
	rays:     Pipeline_Rays, // the tracer it is made for (pipeline_rays): a feature waits for none of the tracer the rays are not traced by
	last:     bool, // asked by Pipeline_Asker.Deferred: after every other no frame needs
	// The name of the pipeline, kept here: what the asker named it by may be
	// gone when a thread makes it (a plugin library loaded again).
	name:      [PIPELINE_JOB_NAME]u8,
	name_size: u8,
}
@(private)
PIPELINE_JOB_NAME :: 64
@(private)
Pipeline_Job_State :: enum u8 {Free, Asked, Making, Made}

@(private)
Pipeline_Thread :: struct {
	device: ^rhi.Device,
	log:    ^Pipeline_Log, // Renderer.pipeline_log
	mutex:  sync.Mutex,
	asked:  sync.Cond, // the thread waits for a job
	made:   sync.Cond, // and who waits for jobs, for the one it makes
	jobs:   [PIPELINE_JOBS]Pipeline_Job,
	busy:   int, // jobs that are not free (atomic): a frame without one takes no lock
	installed: u64, // times pipelines went in place
	quit:   bool,
	unqueued: u64, // like job.needed, for a visible request that found no free job
	missed: u64, // an extension already skipped a pass before this frame installed its pipeline
	late_frames: u64,  // submitted frames that still had a requested pipeline pending
	memory: Pipeline_Memory, // which job may start: the threads wait for room (mutex)
	threads: [PIPELINE_THREADS_MAX]^thread.Thread,
	thread_count: int,
	kept_slow: int,       // consecutive or cumulative slow sync compiles from pipeline_desc_kept
	kept_unhealthy: bool, // driver cache hitched: route even kept pipelines through the workers
}

// How many pipelines compile at once. The driver takes up to gigabytes to
// compile one (the stages of the software tracer on some drivers), which no
// count of cores tells: a compile beyond the first starts only while there is
// a physical core for it and the memory the system says is available, less a
// reserve, holds it and what those running may still take. A compile is
// charged by the bytes of its shaders, at the most memory one byte of shader
// was seen to take in this run: how much less is available than when the
// first of those running began, over the bytes of the shaders running. Until
// a compile that ran PIPELINE_CHARGE_MEASURED ended, allow up to 2 GiB for
// ordinary stages and proportionally more for large program variants. Keep
// the quarter-machine ceiling on the initial estimate for small machines.
@(private)
Pipeline_Memory :: struct {
	cores:    int, // compiles at once at most
	total:    i64, // bytes of the machine; 0 when the system does not say: one compile at a time
	running:  int,
	costs:    i64, // bytes of the shaders of those running
	largest:  i64, // bytes of the shaders of the largest compile begun
	baseline: i64, // bytes available when the first of those running began
	ratio:    f64, // the most bytes of memory one byte of shader was seen to take
	measured: bool, // a compile that ran PIPELINE_CHARGE_MEASURED ended: ratio is what this run took
}

@(private)
PIPELINE_INITIAL_RATIO :: 4096 // bytes of driver memory per shader byte before sampling
@(private)
PIPELINE_MEMORY_RESERVE_SHARE :: 16   // of the memory of the machine, left to everything else
@(private)
PIPELINE_CHARGE_MEASURED :: time.Second // a compile this long was sampled through its peak
@(private)
PIPELINE_MEMORY_POLL :: 50 * time.Millisecond // how often who waits for room looks again

// For compiles on at most cores threads (clamped to the physical cores).
@(private)
pipeline_memory_init :: proc(cores: int) -> (m: Pipeline_Memory) {
	physical, _, known := si.cpu_core_count()
	if !known || physical <= 0 {physical = os.get_processor_core_count()}
	m.cores = clamp(min(cores, physical), 1, PIPELINE_THREADS_MAX)
	total, _, ok := base.memory_stats()
	if ok {m.total = total}
	return
}

// Bytes of memory charged to a byte of shader with a compile of cost bytes of
// shaders about to begin.
@(private)
pipeline_memory_ratio :: proc(m: Pipeline_Memory, cost: i64) -> f64 {
	if m.measured {return m.ratio}
	largest := max(m.largest, cost, 1)
	estimate := max(i64(2) << 30, largest * PIPELINE_INITIAL_RATIO)
	return max(m.ratio, f64(min(m.total / 4, estimate)) / f64(largest))
}

// Whether one more compile, of cost bytes of shaders, may start with
// available bytes available now.
@(private)
pipeline_memory_admits :: proc(m: Pipeline_Memory, available, cost: i64) -> bool {
	if m.running == 0 {return true}
	if m.running >= m.cores || m.total <= 0 {return false}
	ratio := pipeline_memory_ratio(m, cost)
	taken := max(m.baseline - available, 0)
	growing := max(i64(ratio * f64(m.costs)) - taken, 0)
	return available - m.total / PIPELINE_MEMORY_RESERVE_SHARE - growing - i64(ratio * f64(cost)) >= 0
}

// What those running take, with available bytes available now.
@(private)
pipeline_memory_sample :: proc(m: ^Pipeline_Memory, available: i64) {
	if m.running == 0 || m.costs <= 0 {return}
	m.ratio = max(m.ratio, f64(m.baseline - available) / f64(m.costs))
}

// Starts a compile of cost bytes of shaders when there is room for it: the
// caller holds the lock of m.
@(private)
pipeline_memory_take :: proc(m: ^Pipeline_Memory, cost: int) -> bool {
	_, available, ok := base.memory_stats()
	if !ok {available = 0}
	if ok {pipeline_memory_sample(m, available)}
	if !pipeline_memory_admits(m^, available, i64(cost)) {return false}
	if m.running == 0 {m.baseline = available}
	m.running += 1
	m.costs += i64(cost)
	m.largest = max(m.largest, i64(cost))
	return true
}

// A compile of cost bytes of shaders that took took ended: the caller holds
// the lock of m.
@(private)
pipeline_memory_end :: proc(m: ^Pipeline_Memory, cost: int, took: time.Duration) {
	m.running = max(m.running - 1, 0)
	m.costs = max(m.costs - i64(cost), 0) if m.running > 0 else 0
	m.measured ||= took >= PIPELINE_CHARGE_MEASURED
}

// Samples what those running take: the caller holds the lock of m.
@(private)
pipeline_memory_watch :: proc(m: ^Pipeline_Memory) {
	if m.running == 0 {return}
	if _, available, ok := base.memory_stats(); ok {pipeline_memory_sample(m, available)}
}

@(private)
pipeline_thread_start :: proc(r: ^Renderer) {
	pipeline_log_start(r)
	t, t_error := new(Pipeline_Thread, r.allocator)
	if t_error != nil {return}
	t.device, t.log = r.device, r.pipeline_log
	// A core goes to the frames; the memory bounds how many of the others compile.
	t.memory = pipeline_memory_init(PIPELINE_THREADS_MAX)
	for _ in 0 ..< clamp(t.memory.cores - 1, 2, PIPELINE_THREADS_MAX) {
		t.threads[t.thread_count] = thread.create_and_start_with_poly_data(t, pipeline_thread_run)
		if t.threads[t.thread_count] == nil {break}
		t.thread_count += 1
	}
	if t.thread_count == 0 {free(t, r.allocator); return}
	r.pipeline_thread = t
}

@(private = "file")
pipeline_thread_run :: proc(t: ^Pipeline_Thread) {
	for {
		sync.mutex_lock(&t.mutex)
		job: ^Pipeline_Job
		for job == nil && !t.quit {
			next := pipeline_job_next(t.jobs[:])
			switch {
			case next < 0: sync.cond_wait(&t.asked, &t.mutex)
			case pipeline_memory_take(&t.memory, t.jobs[next].cost): job = &t.jobs[next]
			case: sync.cond_wait_with_timeout(&t.asked, &t.mutex, PIPELINE_MEMORY_POLL)
			}
		}
		if t.quit {sync.mutex_unlock(&t.mutex); return}
		job.state = .Making
		graphics, compute, record := job.graphics, job.compute, job.record
		sync.mutex_unlock(&t.mutex)
		pipeline_record_started(t.log, record)
		started := time.tick_now()
		made := rhi.pipeline_create_compute(t.device, compute) if compute.shader != nil else rhi.pipeline_create_graphics(t.device, graphics)
		took := time.tick_since(started)
		pipeline_record_made(t.log, record, made, rhi.pipeline_kept(t.device, made))
		free_all(context.temp_allocator)
		sync.mutex_lock(&t.mutex)
		job.made, job.state = made, .Made
		pipeline_memory_end(&t.memory, job.cost, took)
		sync.cond_broadcast(&t.made)
		sync.cond_broadcast(&t.asked) // the room it held is free
		sync.mutex_unlock(&t.mutex)
	}
}

// The job a thread takes next, -1 for none: the one a frame needed last, the
// first of them, so what the view left waits behind what it shows now and
// what no frame needed comes after both. A generic left for later that no
// frame needed starts only while no other job waits or is in the driver.
@(private)
pipeline_job_next :: proc(jobs: []Pipeline_Job) -> int {
	next := -1
	others := false
	for candidate, i in jobs {
		later := candidate.last && candidate.needed == 0
		others ||= !later && (candidate.state == .Asked || candidate.state == .Making)
		if candidate.state != .Asked {continue}
		if next < 0 || candidate.needed > jobs[next].needed || candidate.needed == jobs[next].needed && !later && jobs[next].last {next = i}
	}
	if next >= 0 && jobs[next].last && jobs[next].needed == 0 && others {return -1}
	return next
}

// Whether the last frame drawn, or the one being drawn, went without the
// pipeline of a job: frame is Renderer.frame.
@(private)
pipeline_job_needed :: proc "contextless" (job: Pipeline_Job, frame: u64) -> bool {
	return job.state != .Free && job.needed != 0 && job.needed >= frame
}

// With the renderer: the threads end and what they made and nobody took goes.
@(private)
pipeline_thread_destroy :: proc(r: ^Renderer) {
	defer pipeline_log_destroy(r)
	t := r.pipeline_thread
	if t == nil {return}
	pipelines_drop(r)
	sync.mutex_lock(&t.mutex)
	t.quit = true
	sync.cond_broadcast(&t.asked)
	sync.mutex_unlock(&t.mutex)
	for worker in t.threads[:t.thread_count] {
		thread.join(worker)
		thread.destroy(worker)
	}
	free(t, r.allocator)
	r.pipeline_thread = nil
}

// The pipeline of graphics, or of compute when it has a shader, into owner^:
// made now without the threads, when `now` or, unless `early` or `spare`,
// without pipelines_async or when the device keeps it across runs
// (rhi.pipeline_desc_kept: the driver takes about a millisecond, and the
// frame that asks draws with it instead of a stand-in); else asked of the
// threads, and owner^ stays 0 until the frame that finds it made. owner must
// stay where it is until then. early: asked ahead of time, before a frame
// draws with it. spare: the frame that asks draws the same without it, with
// more work, so with pipelines_async it never stops to make it. Neither
// counts as needed until a frame goes without it (pipeline_asked). False when
// no job is free: the caller asks again later. asker: who asks, as its record
// says (pipeline_log.odin); unset, what now and early say. feature: the one
// it is made for, which waits for it (feature_pending).
@(private)
pipeline_make :: proc(r: ^Renderer, owner: ^rhi.Pipeline, graphics: rhi.Graphics_Pipeline_Desc = {}, compute: rhi.Compute_Pipeline_Desc = {}, now := false, early := false, spare := false,
	asker: Maybe(Pipeline_Asker) = nil, feature: Maybe(Render_Feature) = nil) -> bool {
	// A stage without code makes none: its pass goes without, as without the pipeline.
	if !pipeline_coded(graphics, compute) {return true}
	t := r.pipeline_thread
	who := asker.? or_else (Pipeline_Asker.Readback if now else .Ahead if early else .Frame)
	needed := !early && !spare && who != .Start && who != .Tracer && who != .Deferred
	kept_sync := t != nil && !now && !early && r.pipelines_async && !spare && !t.kept_unhealthy && rhi.pipeline_desc_kept(r.device, graphics, compute)
	if t == nil || now || !early && (!r.pipelines_async || kept_sync) {
		record := pipeline_record_ask(r.pipeline_log, graphics, compute, who, feature, r.frame, needed, making = true)
		started := time.tick_now()
		owner^ = rhi.pipeline_create_compute(r.device, compute) if compute.shader != nil else rhi.pipeline_create_graphics(r.device, graphics)
		if kept_sync {
			if time.tick_since(started) >= PIPELINE_KEPT_HITCH {
				t.kept_slow += 1
				if t.kept_slow >= PIPELINE_KEPT_HITCHES {t.kept_unhealthy = true}
			} else {
				t.kept_slow = 0
			}
		}
		pipeline_record_made(r.pipeline_log, record, owner^, rhi.pipeline_kept(r.device, owner^), placed = true, frame = r.frame)
		return true
	}
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	for &job in t.jobs {
		if job.state != .Free {continue}
		job = {owner = owner, graphics = graphics, compute = compute, state = .Asked, needed = r.frame + 1 if needed else 0, cost = pipeline_cost(graphics, compute),
			record = pipeline_record_ask(r.pipeline_log, graphics, compute, who, feature, r.frame, needed, making = false)}
		job.feature, job.featured = feature.?
		job.rays, job.last = pipeline_rays(r, owner), who == .Deferred
		job.name_size = u8(copy(job.name[:], compute.name if compute.shader != nil else graphics.name))
		job.compute.name = string(job.name[:job.name_size])
		job.graphics.name = job.compute.name
		sync.atomic_add(&t.busy, 1)
		sync.cond_broadcast(&t.asked)
		return true
	}
	if needed {t.unqueued = r.frame + 1}
	return false
}

// The tracer the pipeline kept in owner is made for: that of its variant, or
// of the variant of the stage a program is drawn for; Any for one the frames
// of both run.
@(private)
pipeline_rays :: proc(r: ^Renderer, owner: ^rhi.Pipeline) -> Pipeline_Rays {
	target := owner
	// One before the table wraps past its size.
	if at := uintptr(owner) - uintptr(&r.program_graphics); at < size_of(r.program_graphics) {
		target = r.program_graphics[at / size_of(Program_Graphics)].target
	}
	if v := variant_of(r, target); v != nil {return v.rays}
	return .Any
}

// Between frames: the pipelines the thread made go where they were asked for.
@(private)
pipelines_install :: proc(r: ^Renderer, drawing := false) {
	t := r.pipeline_thread
	if t == nil || sync.atomic_load(&t.busy) == 0 {return}
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	pipeline_memory_watch(&t.memory)
	for &job in t.jobs {
		if job.state != .Made {continue}
		// A stage requested before renderer_frame already returned a placeholder.
		if drawing && job.needed > r.frame {t.missed = job.needed}
		job.owner^ = job.made
		pipeline_record_placed(r.pipeline_log, job.record, r.frame)
		job = {}
		sync.atomic_sub(&t.busy, 1)
		t.installed += 1
	}
}

// Before the shaders the jobs are made from go, or with the owners: what is
// asked is forgotten and what is made and not in place goes. An owner left
// at 0 asks again.
@(private)
pipelines_drop :: proc(r: ^Renderer) {
	// The variants of the stages are asked for again by the frames that need
	// them, of the shaders in use then: a refused one too, since the shaders change.
	for &v in r.variants[:r.variant_count] {if v.pipeline == 0 {v.state = .None}}
	// So are the stages of extensions the threads had not made, and the
	// features whose pipelines they were making (feature_ask).
	for &row in r.stage_pipelines[:STAGE_PIPELINE_BUCKETS] {if row.asked && row.pipeline == 0 && row.program == 0 {row = {}}}
	r.features_tried -= r.features_making
	r.features_making = {}
	pipeline_records_settle(r)
	t := r.pipeline_thread
	if t == nil {return}
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	for {
		making := false
		for &job in t.jobs {
			switch job.state {
			case .Free:
			case .Making: making = true
			case .Asked, .Made:
				if job.made != 0 {rhi.pipeline_destroy(r.device, job.made)}
				pipeline_record_dropped(r.pipeline_log, job.record)
				job = {}
				sync.atomic_sub(&t.busy, 1)
			}
		}
		if !making {return}
		sync.cond_wait(&t.made, &t.mutex)
	}
}

// This frame goes without the pipeline of a job and draws a stand-in: it
// counts in renderer_pipelines_pending while frames do, and the threads make
// it before what no frame is short of. The caller holds the lock of the jobs.
@(private = "file")
pipeline_job_need :: proc(r: ^Renderer, job: ^Pipeline_Job) {
	if job.needed > r.frame {return}
	if job.needed == 0 {pipeline_record_needed(r.pipeline_log, job.record, r.frame)}
	job.needed = r.frame + 1
	if job.state == .Asked {sync.cond_broadcast(&r.pipeline_thread.asked)}
}

// Whether the threads were asked for the pipeline of owner and have not put
// it in place. needed: the frame that asks draws a stand-in without it.
@(private)
pipeline_asked :: proc(r: ^Renderer, owner: ^rhi.Pipeline, needed := false) -> bool {
	t := r.pipeline_thread
	if t == nil || sync.atomic_load(&t.busy) == 0 {return false}
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	for &job in t.jobs {
		if job.owner != owner {continue}
		if needed {pipeline_job_need(r, &job)}
		return true
	}
	return false
}

// Whether the threads have pipelines of a feature that are not in place
// (feature_ask), of the tracer in use or of both: one asked for the tracer
// the rays left is still made, behind what frames go without, for when it
// returns, and no frame waits for it. needed: a frame has what the feature
// draws in view and goes without it.
@(private)
feature_pending :: proc(r: ^Renderer, feature: Render_Feature, needed := false) -> (pending: bool) {
	t := r.pipeline_thread
	if t == nil || sync.atomic_load(&t.busy) == 0 {return false}
	other := Pipeline_Rays.Software if r.hardware_rt else .Hardware
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	for &job in t.jobs {
		if job.state == .Free || !job.featured || job.feature != feature || job.rays == other {continue}
		pending = true
		if needed {pipeline_job_need(r, &job)}
	}
	return
}

// From the next frame on, as with Renderer_Desc.pipeline_thread: a window
// shows each frame to someone, who would see one wait for the driver.
renderer_pipelines_async :: proc(r: ^Renderer) {r.pipelines_async = true}

// Stops accepting work and reports a driver call that destruction would wait for.
renderer_pipelines_stop :: proc(r: ^Renderer) -> bool {
	t := r.pipeline_thread if r != nil else nil
	if t == nil {return false}
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	t.quit = true
	sync.cond_broadcast(&t.asked)
	for job in t.jobs {if job.state == .Making {return true}}
	return false
}

// The pipelines the last frame drew a stand-in without, which are not in
// place: the materials of their programs as their rows, their passes left
// out. 0 after a frame says it drew with all it needed. Those asked ahead of
// time, those that only spare work and those no frame was short of since
// (the view left what they draw) do not count, though the threads make them.
renderer_pipelines_pending :: proc(r: ^Renderer) -> (pending: int) {
	t := r.pipeline_thread if r != nil else nil
	if t == nil {return}
	// Count at least one missing pipeline even when no job could record the request.
	if max(t.unqueued, t.missed) >= max(r.frame, 1) {pending = 1}
	if sync.atomic_load(&t.busy) == 0 {return}
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	for job in t.jobs {if pipeline_job_needed(job, r.frame) {pending += 1}}
	return
}

// Frames that drew a stand-in for what a pipeline not in place draws.
renderer_pipelines_late :: proc(r: ^Renderer) -> u64 {
	return r.pipeline_thread.late_frames if r != nil && r.pipeline_thread != nil else 0
}

// Counts the times pipelines of programs went in place: what drew a program
// as its rows (an image of the editor) draws again when it changes.
renderer_pipelines_made :: proc(r: ^Renderer) -> u64 {
	return r.pipeline_thread.installed if r != nil && r.pipeline_thread != nil else 0
}

// Waits for the pipelines the last frame went without (those of
// renderer_pipelines_pending; all: every one asked for), for that of owner,
// or for those a feature waits for (feature_pending), and puts them in
// place: the next frame draws with them. What reads an image back (a
// capture) draws again after it when renderer_pipelines_pending said so.
renderer_pipelines_wait :: proc(r: ^Renderer, owner: ^rhi.Pipeline = nil, all := false, feature: Maybe(Render_Feature) = nil) {
	t := r.pipeline_thread if r != nil else nil
	if t == nil {return}
	Awaited :: struct {frame: u64, owner: ^rhi.Pipeline, all: bool, feature: Maybe(Render_Feature), other: Pipeline_Rays}
	awaited :: proc "contextless" (job: Pipeline_Job, a: Awaited) -> bool {
		if job.state != .Asked && job.state != .Making {return false}
		if a.owner != nil {return job.owner == a.owner}
		if feature, of := a.feature.?; of {return job.featured && job.feature == feature && job.rays != a.other}
		return a.all || pipeline_job_needed(job, a.frame)
	}
	a := Awaited{r.frame, owner, all, feature, .Software if r.hardware_rt else .Hardware}
	sync.mutex_lock(&t.mutex)
	for job in t.jobs {if awaited(job, a) {pipeline_record_waited(r.pipeline_log, job.record)}}
	// A readback missing an unqueued pipeline needs a slot before it redraws.
	needs_slot := owner == nil && feature == nil && t.unqueued != 0 && t.unqueued >= r.frame
	for {
		waiting, full := false, needs_slot
		for &job in t.jobs {
			waiting ||= awaited(job, a)
			full &&= job.state != .Free && job.state != .Made
		}
		if !waiting && !full {break}
		sync.cond_wait(&t.made, &t.mutex)
	}
	sync.mutex_unlock(&t.mutex)
	pipelines_install(r)
}
