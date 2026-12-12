package mirai_render

import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:rhi"

// What became of each pipeline the renderer was asked for: who asked for it
// first, when the driver began and ended it, when it went where the frames
// find it, how long the thread of the frames waited for it, the first frame
// that needed it while it was not there and the first that took it. Whoever
// explains a load reads the records of its span (renderer_pipelines_asked,
// renderer_pipeline_records); nothing else reads them. A frame that asks for
// no pipeline and takes none of those watched writes nothing here. The last
// PIPELINE_RECORDS are kept, and a reader is told how many of its span are
// gone.

PIPELINE_RECORDS :: 1024       // pipelines whose records are kept: the last asked for
PIPELINE_RECORD_NAME :: 88     // bytes of the name of one, cut past them
PIPELINE_WATCHED :: 64         // in place and taken by no pass yet, at once: past them the first use of one is not seen
PIPELINE_WATCH_FRAMES :: 1800  // frames one in place is watched for its first use

// Who asked for a pipeline first.
Pipeline_Asker :: enum u8 {
	Frame,    // a pass of a frame that needed it to draw
	Ahead,    // ahead of the frames that draw with it: what arrived in the scene will need it (programs_ask)
	Readback, // a draw read back at once, which waits for it (a thumbnail)
	Start,    // renderer_init: what the renderer starts with
	Feature,  // the first frame or call that needed a feature left for later (renderer_feature)
	Tracer,   // a change of the tracer of the rays (renderer_apply_settings)
}

Pipeline_Record_State :: enum u8 {
	Asked,   // waiting for a thread
	Making,  // in the driver
	Made,    // out of the driver, not yet where the frames find it
	Placed,  // where the frames find it
	Refused, // the device did not make it
	Dropped, // forgotten before it was in place: the shaders it was asked from went
}

Pipeline_Record :: struct {
	sequence:     u64, // its place among those asked for since the renderer was made, from 1
	name:         [PIPELINE_RECORD_NAME]u8, // its stage, or the shader of its program, then its constants
	name_length:  u8,
	asker:        Pipeline_Asker,
	feature:      Render_Feature, // of Feature and of what was asked ahead for one: which
	featured:     bool,           // feature says one
	state:        Pipeline_Record_State,
	kept:         bool, // the driver confirmed it came from the pipelines kept across runs: no compile
	asked_frame:  u64,  // frames the renderer had drawn then (renderer_frames), as the other frames here
	needed_frame: u64,
	placed_frame: u64,
	used_frame:   u64,
	asked:        time.Tick,
	needed:       time.Tick, // a frame first needed it: it drew without it, or waited, until placed; zero: none did before it was in place
	started:      time.Tick, // into the driver
	ended:        time.Tick, // out of it
	placed:       time.Tick, // where the frames find it
	used:         time.Tick, // a pass first took it; zero: none yet, or none in PIPELINE_WATCH_FRAMES
	waited:       time.Tick, // the thread of the frames began to wait for it, until ended; zero: it never did
}

@(private)
Pipeline_Log :: struct {
	mutex:     sync.Mutex,
	records:   [PIPELINE_RECORDS]Pipeline_Record,
	owners:    [PIPELINE_RECORDS]^rhi.Pipeline, // where the frames find each
	asked:     u64, // records written since the renderer was made
	watched:   [PIPELINE_WATCHED]u64, // sequences of those in place no pass took yet
	watching:  int, // atomic, how many of watched: 0 lets a frame take a pipeline without a look here
	unwatched: u64, // went in place with watched full
}

@(private)
pipeline_log_start :: proc(r: ^Renderer) {
	if log, error := new(Pipeline_Log, r.allocator); error == nil {r.pipeline_log = log}
}

@(private)
pipeline_log_destroy :: proc(r: ^Renderer) {
	if r.pipeline_log != nil {free(r.pipeline_log, r.allocator)}
	r.pipeline_log = nil
}

// The record of a sequence, while later ones did not take its place; the
// caller holds the lock.
@(private = "file")
record_of :: proc(log: ^Pipeline_Log, sequence: u64) -> ^Pipeline_Record {
	if log == nil || sequence == 0 {return nil}
	record := &log.records[(sequence - 1) % PIPELINE_RECORDS]
	return record if record.sequence == sequence else nil
}

// The name of a pipeline as its record keeps it: the shader of a compute
// one, which says its tracer, or the name of a graphics one, then the
// constants it is made with.
@(private = "file")
record_name :: proc(record: ^Pipeline_Record, graphics: rhi.Graphics_Pipeline_Desc, compute: rhi.Compute_Pipeline_Desc) {
	b := strings.builder_from_bytes(record.name[:])
	constants :: proc(b: ^strings.Builder, code: ^rhi.Shader_Code, set: rhi.Shader_Constants) {
		if code == nil {return}
		for name, at in code.constants {
			if at < rhi.MAX_SHADER_CONSTANTS && at in set {
				strings.write_string(b, " +")
				strings.write_string(b, name)
			}
		}
	}
	if compute.shader != nil {
		strings.write_string(&b, compute.shader.name)
		constants(&b, compute.shader, compute.constants)
	} else {
		strings.write_string(&b, graphics.name)
		constants(&b, graphics.vertex, graphics.vertex_constants)
		constants(&b, graphics.fragment, graphics.fragment_constants)
	}
	record.name_length = u8(strings.builder_len(b))
}

pipeline_record_name :: proc(record: ^Pipeline_Record) -> string {return string(record.name[:record.name_length])}

// A pipeline was asked for, to be kept in owner^: its place among the
// records, 0 without them. making: the calling thread makes it now, and the
// thread of the frames waits for it, itself or for the batch it is of
// (create_pipelines). frame: Renderer.frame.
@(private)
pipeline_record_ask :: proc(log: ^Pipeline_Log, owner: ^rhi.Pipeline, graphics: rhi.Graphics_Pipeline_Desc, compute: rhi.Compute_Pipeline_Desc,
	asker: Pipeline_Asker, feature: Maybe(Render_Feature), frame: u64, making: bool) -> u64 {
	if log == nil {return 0}
	now := time.tick_now()
	sync.guard(&log.mutex)
	log.asked += 1
	slot := (log.asked - 1) % PIPELINE_RECORDS
	record := &log.records[slot]
	record^ = {sequence = log.asked, asker = asker, asked = now, asked_frame = frame}
	if of, featured := feature.?; featured {record.feature, record.featured = of, true}
	log.owners[slot] = owner
	record_name(record, graphics, compute)
	if asker == .Frame || asker == .Readback || asker == .Feature {record.needed, record.needed_frame = now, frame}
	if making {record.state, record.started, record.waited = .Making, now, now}
	return record.sequence
}

// A thread took it into the driver.
@(private)
pipeline_record_started :: proc(log: ^Pipeline_Log, sequence: u64) {
	if log == nil || sequence == 0 {return}
	now := time.tick_now()
	sync.guard(&log.mutex)
	if record := record_of(log, sequence); record != nil {record.state, record.started = .Making, now}
}

// The driver ended it: made, or refused. kept: rhi.pipeline_kept. placed: it
// is in owner^ already (the calling thread made it there); else
// pipeline_record_placed says when.
@(private)
pipeline_record_made :: proc(log: ^Pipeline_Log, sequence: u64, made, kept: bool, placed := false, frame: u64 = 0) {
	if log == nil || sequence == 0 {return}
	now := time.tick_now()
	sync.guard(&log.mutex)
	record := record_of(log, sequence)
	if record == nil {return}
	record.ended, record.kept = now, made && kept
	record.state = .Made if made else .Refused
	if placed && made {record_place(log, record, frame, now)}
}

// It went where the frames find it.
@(private)
pipeline_record_placed :: proc(log: ^Pipeline_Log, sequence, frame: u64) {
	if log == nil || sequence == 0 {return}
	now := time.tick_now()
	sync.guard(&log.mutex)
	if record := record_of(log, sequence); record != nil && record.state == .Made {record_place(log, record, frame, now)}
}

// What a pass asks for by where it is kept is watched for its first use; the
// pipelines of a batch are those of stages, which a pass takes without asking.
@(private = "file")
record_place :: proc(log: ^Pipeline_Log, record: ^Pipeline_Record, frame: u64, now: time.Tick) {
	record.state, record.placed, record.placed_frame = .Placed, now, frame
	if record.asker != .Frame && record.asker != .Ahead && record.asker != .Readback || record.featured {return}
	watching := sync.atomic_load(&log.watching)
	if watching == PIPELINE_WATCHED {log.unwatched += 1; return}
	log.watched[watching] = record.sequence
	sync.atomic_store(&log.watching, watching + 1)
}

// A frame needs it and it is not in place: the frame draws without it.
@(private)
pipeline_record_needed :: proc(log: ^Pipeline_Log, sequence, frame: u64) {
	if log == nil || sequence == 0 {return}
	now := time.tick_now()
	sync.guard(&log.mutex)
	if record := record_of(log, sequence); record != nil && record.needed == {} {record.needed, record.needed_frame = now, frame}
}

// The thread of the frames begins to wait for it.
@(private)
pipeline_record_waited :: proc(log: ^Pipeline_Log, sequence: u64) {
	if log == nil || sequence == 0 {return}
	now := time.tick_now()
	sync.guard(&log.mutex)
	if record := record_of(log, sequence); record != nil && record.waited == {} && record.ended == {} {record.waited = now}
}

// It was forgotten before it was in place.
@(private)
pipeline_record_dropped :: proc(log: ^Pipeline_Log, sequence: u64) {
	if log == nil || sequence == 0 {return}
	sync.guard(&log.mutex)
	if record := record_of(log, sequence); record != nil && record.state != .Placed {record.state = .Dropped}
}

// The owners change (the shaders go): what is watched could be taken for
// another pipeline kept at the same place.
@(private)
pipeline_records_unwatch :: proc(log: ^Pipeline_Log) {
	if log == nil {return}
	sync.guard(&log.mutex)
	sync.atomic_store(&log.watching, 0)
}

// A pass takes the pipeline kept in owner^: the first time since it went in
// place is its first use. Nothing while none is watched.
@(private)
pipeline_taken :: #force_inline proc(r: ^Renderer, owner: ^rhi.Pipeline) {
	if log := r.pipeline_log; log != nil && sync.atomic_load_explicit(&log.watching, .Relaxed) > 0 {pipeline_record_used(log, owner, r.frame)}
}

@(private)
pipeline_record_used :: proc(log: ^Pipeline_Log, owner: ^rhi.Pipeline, frame: u64) {
	now := time.tick_now()
	sync.guard(&log.mutex)
	watching := sync.atomic_load(&log.watching)
	for at := watching - 1; at >= 0; at -= 1 {
		sequence := log.watched[at]
		record := record_of(log, sequence)
		taken := record != nil && log.owners[(sequence - 1) % PIPELINE_RECORDS] == owner
		if taken {record.used, record.used_frame = now, frame}
		if taken || record == nil || frame - record.placed_frame > PIPELINE_WATCH_FRAMES {
			watching -= 1
			log.watched[at] = log.watched[watching]
		}
	}
	sync.atomic_store(&log.watching, watching)
}

// A frame or a call takes a feature: the first use of the pipelines made for it.
@(private)
pipeline_records_feature_used :: proc(log: ^Pipeline_Log, feature: Render_Feature, frame: u64) {
	if log == nil {return}
	now := time.tick_now()
	sync.guard(&log.mutex)
	for &record in log.records {
		if record.sequence != 0 && record.featured && record.feature == feature && record.state == .Placed && record.used == {} {record.used, record.used_frame = now, frame}
	}
}

// How many pipelines the renderer was asked for since it was made: the
// sequence of the last. Two of them bound a span: a load, a route.
renderer_pipelines_asked :: proc(r: ^Renderer) -> u64 {
	log := r.pipeline_log if r != nil else nil
	if log == nil {return 0}
	sync.guard(&log.mutex)
	return log.asked
}

// Frames the renderer drew: what the frames of a Pipeline_Record count.
renderer_frames :: proc(r: ^Renderer) -> u64 {return r.frame if r != nil else 0}

// The records with a sequence after `after` and up to `until`, the oldest
// first, into out, as they are now: one still being made says so. lost: those
// of the span that are not there, because later ones took their place or out
// is short.
renderer_pipeline_records :: proc(r: ^Renderer, after, until: u64, out: []Pipeline_Record) -> (count: int, lost: u64) {
	log := r.pipeline_log if r != nil else nil
	if log == nil {return}
	sync.guard(&log.mutex)
	last := min(until, log.asked)
	for sequence := after + 1; sequence <= last; sequence += 1 {
		record := record_of(log, sequence)
		if record == nil || count == len(out) {lost += 1; continue}
		out[count] = record^
		count += 1
	}
	return
}

// What the records of a span add up to. blocked is the time the thread of the
// frames waited for the driver: where waits overlap (the pipelines of a batch
// compile at once) they count once, so it is wall time, not the sum of what
// the driver took.
Pipeline_Records_Summary :: struct {
	asked:       int,
	compiled:    int, // out of the driver without a confirmed hit of the kept pipelines
	pending:     int, // not out of the driver, or not in place, yet
	refused:     int,
	dropped:     int,
	ahead:       int, // asked ahead of the frames
	ahead_idle:  int, // of ahead: in place and taken by no pass
	late:        int, // a frame needed it before it was in place and went on without it
	waited:      int, // the thread of the frames waited for it
	driver:      time.Duration, // started to ended, summed: several run at once
	blocked:     time.Duration,
	without:     time.Duration, // the longest a frame-needed one was missing: needed to placed
}

// records: of one span, in any order; it sorts a copy of their waits in the
// temporary allocator. now: the end of the wait of one still being made.
pipeline_records_summary :: proc(records: []Pipeline_Record, now: time.Tick) -> (s: Pipeline_Records_Summary) {
	Wait :: struct {from, to: time.Tick}
	waits := make([dynamic]Wait, 0, len(records), context.temp_allocator)
	for &record in records {
		s.asked += 1
		made := record.ended != {}
		if made && !record.kept && record.state != .Refused {s.compiled += 1}
		#partial switch record.state {
		case .Asked, .Making, .Made: s.pending += 1
		case .Refused:               s.refused += 1
		case .Dropped:               s.dropped += 1
		}
		if record.asker == .Ahead {
			s.ahead += 1
			if record.state == .Placed && record.used == {} {s.ahead_idle += 1}
		}
		if record.started != {} {s.driver += time.tick_diff(record.started, record.ended if made else now)}
		if record.waited != {} {
			s.waited += 1
			append(&waits, Wait{record.waited, record.ended if made else now})
		} else if record.needed != {} && record.state != .Dropped {
			// It was missing from when a frame needed it until it was in place.
			s.late += 1
			s.without = max(s.without, time.tick_diff(record.needed, record.placed if record.placed != {} else now))
		}
	}
	slice.sort_by(waits[:], proc(a, b: Wait) -> bool {return time.tick_diff(a.from, b.from) > 0})
	open: Wait
	for wait, at in waits {
		if at == 0 {open = wait; continue}
		if time.tick_diff(open.to, wait.from) > 0 {
			s.blocked += time.tick_diff(open.from, open.to)
			open = wait
		} else if time.tick_diff(open.to, wait.to) > 0 {
			open.to = wait.to
		}
	}
	if len(waits) > 0 {s.blocked += time.tick_diff(open.from, open.to)}
	return
}
