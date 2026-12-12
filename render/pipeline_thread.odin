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
// across runs is made where it is asked for (pipeline_make). Those a frame
// needs go before those asked ahead of time (the stages of programs edited
// since the renderer started, what arrived in the scene).
// Without pipelines_async the pipelines of programs are made where they are
// asked for, and a frame waits for a variant.

PIPELINE_JOBS :: 256 // pipelines asked for and not yet in place; past them one is asked for again later

@(private)
Pipeline_Job :: struct {
	owner:    ^rhi.Pipeline, // where the frames find it once it is in place
	graphics: rhi.Graphics_Pipeline_Desc,
	compute:  rhi.Compute_Pipeline_Desc, // made instead when it has a shader
	made:     rhi.Pipeline,
	state:    Pipeline_Job_State,
	urgent:   bool, // a frame needs it: made before those asked ahead of time
	cost:     int,  // bytes of its shaders: what the memory of its compile is charged by
	record:   u64,  // its Pipeline_Record, by sequence; 0: none
	feature:  Render_Feature, // with featured: the feature it is made for (feature_ask)
	featured: bool,
}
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
	late_frames: u64,  // submitted frames that still had a requested pipeline pending
	memory: Pipeline_Memory, // which job may start: the threads wait for room (mutex)
	threads: [PIPELINE_THREADS_MAX]^thread.Thread,
	thread_count: int,
}

// How many pipelines compile at once. The driver takes up to gigabytes to
// compile one (the stages of the software tracer on some drivers), which no
// count of cores tells: a compile beyond the first starts only while there is
// a physical core for it and the memory the system says is available, less a
// reserve, holds it and what those running may still take. A compile is
// charged by the bytes of its shaders, at the most memory one byte of shader
// was seen to take in this run: how much less is available than when the
// first of those running began, over the bytes of the shaders running. Until
// a compile that ran PIPELINE_CHARGE_MEASURED ended, the largest compile begun
// is charged at least 1/PIPELINE_CHARGE_FIRST_SHARE of the memory of the
// machine and smaller ones by their share of its bytes: the largest go a few
// at a time and the many small ones on every core.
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
PIPELINE_CHARGE_FIRST_SHARE :: 4      // of the memory of the machine, charged to the largest compile before one is measured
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
	return max(m.ratio, f64(m.total / PIPELINE_CHARGE_FIRST_SHARE) / f64(max(m.largest, cost, 1)))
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
		pipeline_record_made(t.log, record, made != 0, rhi.pipeline_kept(t.device, made))
		free_all(context.temp_allocator)
		sync.mutex_lock(&t.mutex)
		job.made, job.state = made, .Made
		pipeline_memory_end(&t.memory, job.cost, took)
		sync.cond_broadcast(&t.made)
		sync.cond_broadcast(&t.asked) // the room it held is free
		sync.mutex_unlock(&t.mutex)
	}
}

// The job a thread takes next, -1 for none: one a frame needs, else one asked
// ahead of time.
@(private)
pipeline_job_next :: proc(jobs: []Pipeline_Job) -> int {
	next := -1
	for candidate, i in jobs {
		if candidate.state != .Asked {continue}
		if candidate.urgent {return i}
		if next < 0 {next = i}
	}
	return next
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
// made now without the threads, when `now` or, unless `early`, without
// pipelines_async or when the device keeps it across runs
// (rhi.pipeline_desc_kept: the driver takes milliseconds, and the frame that
// asks draws with it); else asked of the threads, and owner^ stays 0 until the
// frame that finds it made. owner must stay where it is until then. early:
// asked ahead of time, behind what frames ask for (pipeline_urgent). False
// when no job is free: the caller asks again later. asker: who asks, as its
// record says (pipeline_log.odin); unset, what now and early say. feature:
// the one it is made for, whose first use is that of the feature.
@(private)
pipeline_make :: proc(r: ^Renderer, owner: ^rhi.Pipeline, graphics: rhi.Graphics_Pipeline_Desc = {}, compute: rhi.Compute_Pipeline_Desc = {}, now := false, early := false,
	asker: Maybe(Pipeline_Asker) = nil, feature: Maybe(Render_Feature) = nil) -> bool {
	t := r.pipeline_thread
	who := asker.? or_else (Pipeline_Asker.Readback if now else .Ahead if early else .Frame)
	if t == nil || now || !early && (!r.pipelines_async || rhi.pipeline_desc_kept(r.device, graphics, compute)) {
		record := pipeline_record_ask(r.pipeline_log, owner, graphics, compute, who, feature, r.frame, making = true)
		owner^ = rhi.pipeline_create_compute(r.device, compute) if compute.shader != nil else rhi.pipeline_create_graphics(r.device, graphics)
		pipeline_record_made(r.pipeline_log, record, owner^ != 0, rhi.pipeline_kept(r.device, owner^), placed = true, frame = r.frame)
		return true
	}
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	for &job in t.jobs {
		if job.state != .Free {continue}
		job = {owner = owner, graphics = graphics, compute = compute, state = .Asked, urgent = !early, cost = pipeline_cost(graphics, compute),
			record = pipeline_record_ask(r.pipeline_log, owner, graphics, compute, who, feature, r.frame, making = false)}
		job.feature, job.featured = feature.?
		sync.atomic_add(&t.busy, 1)
		sync.cond_broadcast(&t.asked)
		return true
	}
	return false
}

// Between frames: the pipelines the thread made go where they were asked for.
@(private)
pipelines_install :: proc(r: ^Renderer) {
	t := r.pipeline_thread
	if t == nil || sync.atomic_load(&t.busy) == 0 {return}
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	pipeline_memory_watch(&t.memory)
	for &job in t.jobs {
		if job.state != .Made {continue}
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
	pipeline_records_unwatch(r.pipeline_log)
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

// Whether the thread was asked for the pipeline of owner and has not put it in place.
@(private)
pipeline_asked :: proc(r: ^Renderer, owner: ^rhi.Pipeline) -> bool {
	t := r.pipeline_thread
	if t == nil || sync.atomic_load(&t.busy) == 0 {return false}
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	for job in t.jobs {if job.state != .Free && job.owner == owner {return true}}
	return false
}

// A frame needs the pipeline of owner: when the threads have not begun it,
// they make it before those asked ahead of time; until it is in place it
// counts in renderer_pipelines_pending even when they had begun it.
@(private)
pipeline_urgent :: proc(r: ^Renderer, owner: ^rhi.Pipeline) {
	t := r.pipeline_thread
	if t == nil || sync.atomic_load(&t.busy) == 0 {return}
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	for &job in t.jobs {
		if job.state == .Free || job.owner != owner || job.urgent {continue}
		job.urgent = true
		pipeline_record_needed(r.pipeline_log, job.record, r.frame)
		if job.state == .Asked {sync.cond_broadcast(&t.asked)}
		break
	}
}

// Whether the threads have pipelines of a feature that are not in place
// (feature_ask). urgent: a frame needs them, as pipeline_urgent.
@(private)
feature_pending :: proc(r: ^Renderer, feature: Render_Feature, urgent := false) -> (pending: bool) {
	t := r.pipeline_thread
	if t == nil || sync.atomic_load(&t.busy) == 0 {return false}
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	for &job in t.jobs {
		if job.state == .Free || !job.featured || job.feature != feature {continue}
		pending = true
		if !urgent || job.urgent {continue}
		job.urgent = true
		pipeline_record_needed(r.pipeline_log, job.record, r.frame)
		if job.state == .Asked {sync.cond_broadcast(&t.asked)}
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

// The pipelines frames asked for that are not in place: the frames draw the
// materials of their programs as their rows, or their passes without them,
// meanwhile. Those asked ahead of time do not count.
renderer_pipelines_pending :: proc(r: ^Renderer) -> (pending: int) {
	t := r.pipeline_thread if r != nil else nil
	if t == nil || sync.atomic_load(&t.busy) == 0 {return}
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	for job in t.jobs {if job.state != .Free && job.urgent {pending += 1}}
	return
}

// Frames that submitted with requested pipelines pending.
renderer_pipelines_late :: proc(r: ^Renderer) -> u64 {
	return r.pipeline_thread.late_frames if r != nil && r.pipeline_thread != nil else 0
}

// Counts the times pipelines of programs went in place: what drew a program
// as its rows (an image of the editor) draws again when it changes.
renderer_pipelines_made :: proc(r: ^Renderer) -> u64 {
	return r.pipeline_thread.installed if r != nil && r.pipeline_thread != nil else 0
}

// Waits for the pipelines frames asked for (all: those asked ahead of time
// too), or for that of owner, and puts them in place: the next frame draws with them. What
// reads an image back (a capture) draws again after it when
// renderer_pipelines_pending said so.
renderer_pipelines_wait :: proc(r: ^Renderer, owner: ^rhi.Pipeline = nil, all := false) {
	t := r.pipeline_thread if r != nil else nil
	if t == nil {return}
	sync.mutex_lock(&t.mutex)
	for job in t.jobs {
		if ((all || job.urgent) if owner == nil else job.owner == owner) && (job.state == .Asked || job.state == .Making) {pipeline_record_waited(r.pipeline_log, job.record)}
	}
	for {
		waiting := false
		for job in t.jobs {waiting ||= ((all || job.urgent) if owner == nil else job.owner == owner) && (job.state == .Asked || job.state == .Making)}
		if !waiting {break}
		sync.cond_wait(&t.made, &t.mutex)
	}
	sync.mutex_unlock(&t.mutex)
	pipelines_install(r)
}
