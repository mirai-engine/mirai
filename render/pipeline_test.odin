package mirai_render

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "mirai:rhi"

@(private = "file")
expect_error :: proc(t: ^testing.T, desc: Render_Pipeline_Desc, words: string, loc := #caller_location) {
	plan: Render_Plan
	buffer: [512]u8
	ok, error := plan_compile(&plan, desc, buffer[:])
	testing.expectf(t, !ok, "the pipeline compiled, and should say %q", words, loc = loc)
	testing.expectf(t, strings.contains(error, words), "the error %q does not say %q", error, words, loc = loc)
}

@(private)
nothing :: proc(s: ^Stage_Pass, user: rawptr) {}

@(test)
pipelines_keep_their_order_leave_out_what_nothing_reads_and_say_what_is_wrong :: proc(t: ^testing.T) {
	buffer: [512]u8
	for kind in Standard_Pipeline {
		plan: Render_Plan
		ok, error := plan_compile(&plan, {passes = standard_pipeline_passes(kind)}, buffer[:])
		testing.expect(t, ok, error)
		testing.expect_value(t, plan.order_count, len(standard_pipeline_passes(kind)))
		for at in 0 ..< plan.order_count {testing.expect_value(t, int(plan.order[at]), at)}
	}
	light: Render_Plan
	plan_compile(&light, {passes = standard_pipeline_passes(.Light)}, buffer[:])
	testing.expect(t, .Indirect not_in light.stages)
	// The Indirect stage declares what its passes read: the contact occlusion and the probe volume.
	{
		full: Render_Plan
		plan_compile(&full, {passes = standard_pipeline_passes(.Full)}, buffer[:])
		want := []Render_Use{{.Opaque_Depth, .Read, false}, {.Exposure, .Read, false}, {.Visibility, .Read, false}, {.Probes, .Read, false}, {.Gi, .Write, false}, {.Gi_Work, .Write, false}}
		for &pass in full.passes[:full.pass_count] {
			if pass.stage == .Indirect {testing.expectf(t, slice.equal(pass.uses[:pass.use_count], want), "the Indirect stage uses %v", pass.uses[:pass.use_count])}
		}
	}

	// A pass whose resource nothing reads is left out; the passes it would have read from stay.
	{
		unread := []Render_Use{{.Display, .Read, false}, {.Ray_Scene, .Read, false}, {.Custom0, .Write, false}}
		passes := []Render_Pass_Desc{
			{stage = .Geometry}, {stage = .Direct}, {stage = .Composite},
			{stage = .Custom, name = "unread", uses = unread, record = nothing},
			{stage = .Output},
		}
		resources := []Render_Resource_Desc{{id = .Custom0, format = .RGBA16_Float}}
		plan: Render_Plan
		ok, error := plan_compile(&plan, {passes = passes, resources = resources}, buffer[:])
		testing.expect(t, ok, error)
		testing.expect_value(t, plan.order_count, 4)
		testing.expect(t, .Custom not_in plan.stages)
		testing.expect(t, .Ray_Scene not_in plan.custom_uses)
		testing.expect_value(t, plan.lifetime[.Custom0].first, i8(-1))
	}
	// Optional reads: a pipeline without reflections, screen GI or temporal resolve.
	{
		passes := []Render_Pass_Desc{{stage = .Geometry}, {stage = .Direct}, {stage = .Composite}, {stage = .Output}}
		plan: Render_Plan
		ok, error := plan_compile(&plan, {passes = passes}, buffer[:])
		testing.expect(t, ok, error)
	}

	// Composite lights the view: it takes the points of the Direct stage when
	// one ran before it, and a view without one has no direct light.
	for passes in ([][]Render_Pass_Desc{
		{{stage = .Geometry}, {stage = .Direct}, {stage = .Composite}, {stage = .Output}},
		{{stage = .Geometry}, {stage = .Composite}, {stage = .Output}},
		{{stage = .Geometry}, {stage = .Composite}, {stage = .Direct}, {stage = .Output}},
	}) {
		plan: Render_Plan
		ok, error := plan_compile(&plan, {passes = passes}, buffer[:])
		testing.expect(t, ok, error)
		testing.expect_value(t, .Direct in plan.stages, passes[1].stage == .Direct)
		testing.expect_value(t, plan.unlit, passes[1].stage != .Direct)
		at := i8(plan.order_count - 2)
		testing.expect_value(t, plan.lifetime[.Direct], Lifetime{at, at})
		testing.expect_value(t, plan.lifetime[.Change], Lifetime{at, at})
	}
	early := []Render_Use{{.Direct, .Read, false}, {.Custom0, .Write, false}}
	expect_error(t, {
		passes = []Render_Pass_Desc{{stage = .Geometry}, {stage = .Direct}, {stage = .Custom, name = "early", uses = early, record = nothing}, {stage = .Composite}, {stage = .Output}},
		resources = []Render_Resource_Desc{{id = .Custom0, format = .RGBA16_Float}},
	}, "reads Direct, which no pass before it writes")
	expect_error(t, {passes = []Render_Pass_Desc{{stage = .Geometry}, {stage = .Direct}, {stage = .Composite}}}, "no Output stage")
	expect_error(t, {passes = []Render_Pass_Desc{{stage = .Geometry}, {stage = .Geometry}, {stage = .Output}}}, "second Geometry stage")
	expect_error(t, {passes = []Render_Pass_Desc{{stage = .Geometry, uses = []Render_Use{{.Display, .Read, false}}}, {stage = .Output}}}, "declares its own resources")
	writes_normal := []Render_Use{{.Normal, .Write, false}}
	expect_error(t, {passes = []Render_Pass_Desc{{stage = .Custom, name = "paint", uses = writes_normal, record = nothing}}}, "writes Normal, which a custom pass can only read")
	undeclared := []Render_Use{{.Custom3, .Write, false}}
	expect_error(t, {passes = []Render_Pass_Desc{{stage = .Custom, name = "own", uses = undeclared, record = nothing}}}, "does not declare in resources")
	previous := []Render_Use{{.Display, .Read, true}}
	expect_error(t, {passes = []Render_Pass_Desc{{stage = .Custom, name = "past", uses = previous, record = nothing}}}, "previous Display")
	expect_error(t, {passes = []Render_Pass_Desc{{stage = .Custom, name = "silent", uses = previous}}}, "has no record procedure")
	expect_error(t, {passes = []Render_Pass_Desc{{stage = .Output}}, resources = []Render_Resource_Desc{{id = .Taa, format = .RGBA16_Float}}}, "declares Taa")
	expect_error(t, {passes = []Render_Pass_Desc{{stage = .Output}}, resources = []Render_Resource_Desc{{id = .Custom0, format = .RGBA8_Srgb}}}, "format RGBA8_Srgb")
	expect_error(t, {passes = []Render_Pass_Desc{{stage = .Output}}, resources = []Render_Resource_Desc{{id = .Custom0, bytes = 6}}}, "multiple of 4")
	expect_error(t, {passes = []Render_Pass_Desc{{stage = .Output}}, resources = []Render_Resource_Desc{{id = .Custom0, format = .R8_Unorm, history = true, kept = true}}}, "history and kept")
	expect_error(t, {passes = []Render_Pass_Desc{{stage = .Output}}, resources = []Render_Resource_Desc{{id = .Custom0, size = .Fixed, width = 1, height = 1, pixel_bytes = 4}}}, "pixel_bytes and a Fixed size")
	expect_error(t, {passes = []Render_Pass_Desc{{stage = .Output}}, resources = []Render_Resource_Desc{{id = .Custom0, size = .Fixed, width = 4, height = 4, shift = 1, format = .R8_Unorm}}}, "Fixed with a shift")
	writes_depth := []Render_Use{{.Depth, .Write, false}}
	expect_error(t, {passes = []Render_Pass_Desc{{stage = .Custom, name = "depth", uses = writes_depth, record = nothing}}}, "writes Depth")
	// A custom pass in place of the Indirect stage gives Gi; beside it, the two would write it.
	{
		gives := []Render_Use{{.Normal, .Read, false}, {.Ray_Scene, .Read, false}, {.Gi, .Write, false}}
		for indirect in ([]bool{false, true}) {
			passes := [?]Render_Pass_Desc{{stage = .Geometry}, {stage = .Direct}, {stage = .Indirect}, {stage = .Custom, name = "gi", uses = gives, record = nothing}, {stage = .Composite}, {stage = .Output}}
			listed := passes[:] if indirect else []Render_Pass_Desc{passes[0], passes[1], passes[3], passes[4], passes[5]}
			if indirect {expect_error(t, {passes = listed}, "leave the Indirect stage out"); continue}
			plan: Render_Plan
			ok, error := plan_compile(&plan, {passes = listed}, buffer[:])
			testing.expect(t, ok && plan.gi_given && .Ray_Scene in plan.custom_uses, error)
		}
		standard: Render_Plan
		plan_compile(&standard, {passes = standard_pipeline_passes(.Full)}, buffer[:])
		testing.expect(t, !standard.gi_given)
	}
	// A pass in place of the Resolve stage asks for the jitter of an upscaler.
	{
		resolves := []Render_Use{{.Display, .Read, false}, {.Depth, .Read, false}, {.Exposure, .Read, false}, {.Custom0, .Read, false}, {.Custom1, .Write, false}, {.Taa, .Write, false}}
		resources := []Render_Resource_Desc{{id = .Custom0, format = .R8_Unorm, kept = true}, {id = .Custom1, format = .RG16_Float, shift = 1, align = 32, mips = RENDER_MIPS_ALL}}
		passes := []Render_Pass_Desc{{stage = .Geometry}, {stage = .Direct}, {stage = .Composite}, {stage = .Custom, name = "upscale", uses = resolves, record = nothing}, {stage = .Output}}
		expect_error(t, {passes = passes, resources = resources}, "jitter Upscale")
		plan: Render_Plan
		ok, error := plan_compile(&plan, {passes = passes, resources = resources, jitter = .Upscale}, buffer[:])
		testing.expect(t, ok, error)
		testing.expect_value(t, plan.jitter, Render_Jitter.Upscale)
		testing.expect(t, .Custom in plan.stages)
	}
	// Passes after the Output stage generate a frame: nothing reads Generated, and they stay.
	{
		flow := []Render_Use{{.Ldr, .Read, false}, {.Custom0, .Read, true}, {.Custom0, .Write, false}}
		interpolate := []Render_Use{{.Ldr, .Read, false}, {.Custom0, .Read, false}, {.Generated, .Write, false}}
		resources := []Render_Resource_Desc{{id = .Custom0, format = .R8_Uint, size = .Output, history = true}}
		passes := []Render_Pass_Desc{
			{stage = .Geometry}, {stage = .Direct}, {stage = .Composite}, {stage = .Output},
			{stage = .Custom, name = "flow", uses = flow, record = nothing},
			{stage = .Custom, name = "interpolate", uses = interpolate, record = nothing},
		}
		plan: Render_Plan
		ok, error := plan_compile(&plan, {passes = passes, resources = resources}, buffer[:])
		testing.expect(t, ok, error)
		testing.expect(t, plan.generates)
		testing.expect_value(t, plan.order_count, 6)
		standard: Render_Plan
		plan_compile(&standard, {passes = standard_pipeline_passes(.Full)}, buffer[:])
		testing.expect(t, !standard.generates)
		paints := []Render_Use{{.Ldr, .Read, false}, {.Display, .Write, false}}
		expect_error(t, {passes = []Render_Pass_Desc{{stage = .Geometry}, {stage = .Direct}, {stage = .Composite}, {stage = .Output}, {stage = .Custom, name = "late", uses = paints, record = nothing}}}, "comes after the Output stage and writes Display")
		early := []Render_Use{{.Display, .Read, false}, {.Generated, .Write, false}}
		expect_error(t, {passes = []Render_Pass_Desc{{stage = .Geometry}, {stage = .Direct}, {stage = .Composite}, {stage = .Custom, name = "early", uses = early, record = nothing}, {stage = .Output}}}, "writes Generated before the Output stage")
	}
}

@(test)
history_edges_keep_their_producers_and_live_ranges_choose_the_owners :: proc(t: ^testing.T) {
	for kept in ([2]bool{false, true}) {
		passes := []Render_Pass_Desc{
			{stage = .Geometry}, {stage = .Direct}, {stage = .Composite},
			{stage = .Custom, name = "previous", record = nothing, uses = {{.Display, .Read, false}, {.Custom1, .Read, !kept}, {.Display, .Write, false}}},
			{stage = .Custom, name = "source", record = nothing, uses = {{.Display, .Read, false}, {.Custom3, .Write, false}}},
			{stage = .Custom, name = "expand", record = nothing, uses = {{.Custom3, .Read, false}, {.Custom2, .Write, false}}},
			{stage = .Custom, name = "reduce", record = nothing, uses = {{.Custom2, .Read, false}, {.Custom0, .Write, false}}},
			{stage = .Custom, name = "store", record = nothing, uses = {{.Custom0, .Read, false}, {.Custom1, .Write, false}}},
			{stage = .Output},
		}
		resources := []Render_Resource_Desc{
			{id = .Custom3, bytes = 16}, {id = .Custom2, bytes = 16},
			{id = .Custom1, bytes = 16, history = !kept, kept = kept}, {id = .Custom0, bytes = 16},
		}
		plan: Render_Plan
		buffer: [512]u8
		ok, error := plan_compile(&plan, {passes = passes, resources = resources}, buffer[:])
		if !testing.expect(t, ok, error) {continue}
		testing.expect_value(t, plan.order_count, len(passes))
		testing.expect_value(t, plan.lifetime[.Custom3], Lifetime{4, 5})
		testing.expect_value(t, plan.lifetime[.Custom0], Lifetime{6, 7})
		testing.expect_value(t, plan.lifetime[.Custom1], Lifetime{3, 7})
		testing.expect_value(t, plan.owner[3], plan.owner[0])
		testing.expect_value(t, plan.owner[1], u8(1))
		testing.expect_value(t, plan.owner[2], u8(2))
		testing.expect_value(t, plan.lifetime[.Meter], Lifetime{2, 8})
		testing.expect_value(t, plan.lifetime[.Light_Points], Lifetime{1, 2})
		testing.expect_value(t, plan.lifetime[.Direct_Work], Lifetime{1, 1})
		testing.expect_value(t, plan.lifetime[.Glass_Points], Lifetime{-1, -1})
	}
}

@(test)
pipeline_resources_follow_the_view_by_shift_align_and_pixels :: proc(t: ^testing.T) {
	// A frame of dynamic resolution draws a share of the targets: the resources follow those as allocated.
	targets := Targets{full_width = 1001, full_height = 563, width = 640, height = 360, resolved_width = 1920, resolved_height = 1080, output_width = 3840, output_height = 2160}
	w, h := resource_size(&targets, {size = .Full, shift = 1, align = 32})
	testing.expect_value(t, w, u32(512))
	testing.expect_value(t, h, u32(288))
	w, h = resource_size(&targets, {size = .Full, align = 8})
	testing.expect_value(t, w, u32(1008))
	testing.expect_value(t, h, u32(568))
	w, h = resource_size(&targets, {size = .Output, shift = 3})
	testing.expect_value(t, w, u32(240))
	testing.expect_value(t, h, u32(135))
	// After the Output stage, the size the view is shown at: a pixel per device pixel.
	w, h = resource_size(&targets, {size = .Output, shift = 3}, late = true)
	testing.expect_value(t, w, u32(480))
	testing.expect_value(t, h, u32(270))
	w, h = resource_size(&targets, {size = .Fixed, width = 1, height = 1})
	testing.expect_value(t, w, u32(1))
	testing.expect_value(t, mip_count(512, 288), u32(10))
	// The image is resolved at a pixel per point: half the drawable of a
	// Retina display, never under what is drawn nor over the output.
	Resolved :: struct {output, rendered: u32, density: f32, resolved: u32}
	for c in ([]Resolved{{1698, 720, 2, 849}, {2896, 1228, 2, 1448}, {1080, 900, 1, 1080}, {2160, 1440, 1, 2160}, {1800, 1000, 2, 1000}, {100, 50, 0.5, 100}}) {
		testing.expectf(t, resolved_extent(c.output, c.rendered, c.density) == c.resolved, "%v: %d", c, resolved_extent(c.output, c.rendered, c.density))
	}
	// Automatic lines: the share of the lines of points spanned, within
	// RENDER_SCALE_MIN and 1; a share that is not a number is 1.
	Auto :: struct {points, share: f32, lines: u32}
	nan := transmute(f32)u32(0x7fc00000)
	for c in ([]Auto{{1440, 0.5, 720}, {1440, 0.67, 965}, {900, 0.77, 693}, {849, 1, 849}, {1080, 0, 270}, {1080, 2, 1080}, {1080, nan, 1080}, {1, 0.25, 1}}) {
		testing.expectf(t, resolution_auto(c.points, c.share) == c.lines, "%v: %d", c, resolution_auto(c.points, c.share))
	}
	testing.expect_value(t, upscale_jitter_phases(1280, 1920), u32(18))
	testing.expect_value(t, upscale_jitter_phases(1920, 1920), u32(8))
	// The slots of a custom pass, as custom_slots.slang declares them for shaders.
	bindings := CUSTOM_PASS_BINDINGS
	testing.expect_value(t, bindings[0], u32(SLOT_PASS0))
	testing.expect_value(t, bindings[9], u32(SLOT_PASS9))
	testing.expect_value(t, bindings[10], u32(SLOT_INSTANCES))
	testing.expect_value(t, bindings[CUSTOM_PASS_SLOTS - 1], u32(SLOT_POINTS))
	// The material points bind the texture feedback between the dispatches of
	// any pass: a slot of a pass would lose what the pass bound there.
	testing.expect(t, TEXTURE_FEEDBACK_SLOT < rhi.MAX_BUFFER_BINDING_SLOTS)
	for binding in bindings {testing.expect(t, binding != SLOT_MATERIAL_SAMPLER && binding != SLOT_PARAMS && binding != TEXTURE_FEEDBACK_SLOT)}
}

// Pipelines no frame asks for make room for others; the standard ones stay.
@(test)
pipelines_a_frame_does_not_ask_for_make_room :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.frame = 1
	for kind in Standard_Pipeline {
		handle, error := renderer_pipeline(r, {passes = standard_pipeline_passes(kind)})
		testing.expect(t, handle != 0, error)
		plan_find(r, handle).standard = true
		r.standard_pipelines[kind] = handle
	}
	names: [RENDER_PIPELINE_CAPACITY + 4][8]u8
	made: [RENDER_PIPELINE_CAPACITY + 4]Render_Pipeline_Handle
	reads := []Render_Use{{.Display, .Read, false}, {.Display, .Write, false}}
	for i in 0 ..< len(made) {
		// Each one differs by the name of the pass it brings.
		name := fmt.bprintf(names[i][:], "p%d", i)
		passes := [5]Render_Pass_Desc{{stage = .Geometry}, {stage = .Direct}, {stage = .Composite}, {stage = .Custom, name = name, uses = reads, record = nothing}, {stage = .Output}}
		desc := Render_Pipeline_Desc{passes = passes[:]}
		r.frame = u64(2 + i)
		handle, error := renderer_pipeline(r, desc)
		testing.expect(t, handle != 0, error)
		made[i] = handle
		again, _ := renderer_pipeline(r, desc)
		testing.expect_value(t, again, handle)
	}
	// The latest ones are there, the first ones went, the standard ones stayed.
	testing.expect(t, plan_find(r, made[len(made) - 1]) != nil)
	testing.expect(t, plan_find(r, made[0]) == nil)
	for kind in Standard_Pipeline {testing.expect(t, plan_find(r, r.standard_pipelines[kind]) != nil)}
	// A frame that asked for every place has none for another.
	for i in 0 ..< RENDER_PIPELINE_CAPACITY {r.plans[i].asked = r.frame}
	_, error := renderer_pipeline(r, {passes = standard_pipeline_passes(.Light)[:4]})
	testing.expect(t, strings.contains(error, "places are in use"), error)
}

// The threads make first what the last frame drew a stand-in without, then
// what a view went without and left, then what no frame was short of (asked
// ahead of time, or only to spare work). Only the first counts as pending,
// while it is not in place: in the driver or out of it too.
@(test)
pipeline_jobs_go_by_need_and_count_while_the_last_frame_went_without :: proc(t: ^testing.T) {
	r := new(Renderer); defer free(r)
	threads := new(Pipeline_Thread); defer free(threads)
	r.pipeline_thread = threads
	FRAME :: 40 // frames drawn: the last was 39
	in_state :: proc(job: Pipeline_Job, state: Pipeline_Job_State) -> Pipeline_Job {
		job := job
		job.state = state
		return job
	}
	ahead := Pipeline_Job{state = .Asked, cost = 900}
	left := Pipeline_Job{state = .Asked, needed = FRAME - 1, cost = 100} // frame 38 went without it, 39 did not
	last := Pipeline_Job{state = .Asked, needed = FRAME, cost = 100}
	drawing := Pipeline_Job{state = .Asked, needed = FRAME + 1, cost = 100}
	Case :: struct {name: string, jobs: []Pipeline_Job, next, pending: int}
	cases := []Case{
		{"nothing asked", {{}, in_state(ahead, .Making)}, -1, 0},
		{"asked ahead of time, or to spare work: the first, and none pending", {in_state(ahead, .Making), ahead, ahead}, 1, 0},
		{"the last frame went without one", {ahead, ahead, last}, 2, 1},
		{"what the view left waits behind what it shows now", {ahead, left, last, last}, 2, 2},
		{"and goes before what no frame was short of, without counting", {ahead, left}, 1, 0},
		{"in the driver, or out of it and not in place, it still counts", {in_state(last, .Making), in_state(last, .Made), in_state(left, .Made)}, -1, 2},
		{"the frame being drawn counts as the last", {last, drawing}, 1, 2},
	}
	for c in cases {
		threads.jobs = {}
		copy(threads.jobs[:], c.jobs)
		threads.busy, r.frame = len(c.jobs), FRAME
		testing.expectf(t, pipeline_job_next(threads.jobs[:len(c.jobs)]) == c.next, "%s: next is %d, not %d", c.name, pipeline_job_next(threads.jobs[:len(c.jobs)]), c.next)
		testing.expectf(t, renderer_pipelines_pending(r) == c.pending, "%s: %d pending, not %d", c.name, renderer_pipelines_pending(r), c.pending)
	}
	// A view turns to what was asked ahead of time, away from it and back: it
	// counts for the frames that went without it and for no other.
	owners: [2]rhi.Pipeline
	threads.jobs = {}
	threads.jobs[0], threads.jobs[1] = {owner = &owners[0], state = .Asked}, {owner = &owners[1], state = .Making}
	threads.busy = 2
	Step :: struct {name: string, needs: bool, pending: int}
	for step, at in ([]Step{{"out of view", false, 0}, {"in view", true, 1}, {"still in view", true, 1}, {"the view left it", false, 0}, {"back in view", true, 1}}) {
		r.frame = u64(at)
		if step.needs {testing.expect(t, pipeline_asked(r, &owners[0], needed = true), step.name)}
		testing.expect(t, pipeline_asked(r, &owners[1]), "one only asked about is not needed")
		r.frame += 1 // the frame ends
		testing.expectf(t, renderer_pipelines_pending(r) == step.pending, "frame %d, %s: %d pending", at, step.name, renderer_pipelines_pending(r))
	}
	testing.expect(t, !pipeline_asked(r, &r.pipelines[.Ui], needed = true), "one the threads were not asked for")

	// An extension asks before renderer_frame installs completed jobs. It
	// already left the pass out even if the driver just finished making it.
	threads.jobs = {}
	threads.busy = 1
	threads.jobs[0] = {owner = &owners[0], state = .Made, made = 7}
	testing.expect(t, pipeline_asked(r, &owners[0], needed = true))
	pipelines_install(r, drawing = true)
	r.frame += 1
	testing.expect(t, owners[0] == 7 && renderer_pipelines_pending(r) == 1)
	r.frame += 1
	testing.expect_value(t, renderer_pipelines_pending(r), 0)
	owners[0] = 0

	// Saturated with unrelated work. An optional variant and prefetch leave the
	// frame complete, but one needed for the image must count even without a job.
	r.device = new(rhi.Device)
	defer free(r.device)
	rhi.device_forget_kept(r.device, true)
	r.pipelines_async = true
	for &job in threads.jobs {job = ahead}
	threads.busy = len(threads.jobs)
	testing.expect(t, !pipeline_make(r, &owners[0], early = true))
	testing.expect(t, !pipeline_make(r, &owners[0], spare = true))
	testing.expect_value(t, renderer_pipelines_pending(r), 0)
	testing.expect(t, !pipeline_make(r, &owners[0]))
	r.frame += 1
	testing.expect_value(t, renderer_pipelines_pending(r), 1)
	threads.jobs = {}
	threads.busy = 0
	testing.expect_value(t, renderer_pipelines_pending(r), 1)
	r.frame += 1
	testing.expect_value(t, renderer_pipelines_pending(r), 0)

	// A job keeps the name it was asked by: what named it (a plugin library
	// loaded again) may be gone when a thread makes it.
	{
		code := rhi.Shader_Code{name = "fog_lit"}
		when rhi.SHADER_FORMAT == .Msl {code.msl = "kernel"} else {code.spirv = {3, 2, 35, 7}}
		asked := [?]u8{'f', 'o', 'g', ' ', 'l', 'i', 't'}
		testing.expect(t, pipeline_make(r, &owners[1], compute = {shader = &code, name = string(asked[:])}))
		asked = {}
		testing.expect_value(t, threads.jobs[0].compute.name, "fog lit")
		threads.jobs = {}
		threads.busy = 0
	}

	// Without scratch space a feature stays retryable. Only a visible
	// request fails the frame and reports the reason to a readback.
	r.later += {.Glass}
	{
		context.temp_allocator = mem.nil_allocator()
		feature_ahead(r, .Glass)
	}
	testing.expect_value(t, renderer_pipelines_pending(r), 0)
	testing.expect_value(t, r.error, "")
	{
		context.temp_allocator = mem.nil_allocator()
		testing.expect(t, !renderer_feature(r, .Glass))
	}
	testing.expect(t, .Glass in r.later && .Glass not_in r.features_tried)
	testing.expect(t, strings.contains(r.error, "out of memory"))
	r.frame += 1
	testing.expect_value(t, renderer_pipelines_pending(r), 1)
}

// How many pipelines compile at once follows the memory as well as the cores:
// a machine with little available starts one, one with many cores no more
// than memory holds, and a charge measured in this run replaces the first
// guess. Compiles are charged by the bytes of their shaders: before one is
// measured the largest is capped at a quarter of the machine, so the largest go a
// few at a time and the smaller ones after them on every core. Those running
// count with what they may still take.
@(test)
pipeline_compiles_at_once_follow_memory_and_cores :: proc(t: ^testing.T) {
	GiB :: i64(1) << 30
	MiB :: i64(1) << 20
	KiB :: i64(1) << 10
	// largest: the bytes of shaders of the first compile to begin; rest: of each after it.
	Case :: struct {name: string, memory: Pipeline_Memory, available, largest, rest: i64, at_once: int}
	cases := []Case{
		{"32 GB, ordinary stages fill the cores", {cores = 8, total = 32 * GiB}, 18 * GiB, 400 * KiB, 400 * KiB, 8},
		{"32 GB, limited headroom", {cores = 8, total = 32 * GiB}, 8 * GiB, 400 * KiB, 400 * KiB, 3},
		{"32 GB, large programs", {cores = 8, total = 32 * GiB}, 18 * GiB, MiB, MiB, 4},
		{"16 GB, 4 cores, nothing measured: two", {cores = 4, total = 16 * GiB}, 10 * GiB, MiB, MiB, 2},
		{"8 GB with 2 available on 32 cores: one", {cores = 32, total = 8 * GiB}, 2 * GiB, MiB, MiB, 1},
		{"little available on many cores: one", {cores = 16, total = 64 * GiB}, 4 * GiB, MiB, MiB, 1},
		{"no memory said: one", {cores = 16}, 0, MiB, MiB, 1},
		{"nothing measured, as large as the largest: two on 16 GB", {cores = 8, total = 16 * GiB}, 10 * GiB, 1400 * KiB, 1400 * KiB, 2},
		{"nothing measured, a tenth of the largest after it: every core", {cores = 8, total = 16 * GiB}, 12 * GiB, 1400 * KiB, 140 * KiB, 8},
		{"measured cheap: as many as cores", {cores = 16, total = 16 * GiB, ratio = 100, measured = true}, 8 * GiB, MiB, MiB, 16},
		{"measured cheap, 4 cores: four", {cores = 4, total = 128 * GiB, ratio = 100, measured = true}, 100 * GiB, MiB, MiB, 4},
		{"measured 2.5 GB on 16 GB: three", {cores = 8, total = 16 * GiB, ratio = 2560, measured = true}, 10 * GiB, MiB, MiB, 3},
		{"those running may still grow to their charge", {cores = 8, total = 16 * GiB, ratio = 3072, measured = true, running = 2, costs = 2 * MiB, baseline = 9 * GiB}, 8 * GiB, MiB, MiB, 2},
		{"those that took their charge leave what is available", {cores = 8, total = 16 * GiB, ratio = 2048, measured = true, running = 2, costs = 2 * MiB, baseline = 12 * GiB}, 8 * GiB, MiB, MiB, 5},
	}
	for c in cases {
		m := c.memory
		for m.running < 64 {
			cost := c.rest if m.largest > 0 else c.largest
			if !pipeline_memory_admits(m, c.available, cost) {break}
			if m.running == 0 {m.baseline = c.available}
			m.running += 1
			m.costs += cost
			m.largest = max(m.largest, cost)
		}
		testing.expectf(t, m.running == c.at_once, "%s: %d at once, not %d", c.name, m.running, c.at_once)
	}
	// What those running take since the first began, over the bytes of their
	// shaders, is what a byte of shader is charged: the most seen.
	m := Pipeline_Memory{cores = 4, total = 16 * GiB, running = 2, costs = 2 * MiB, baseline = 12 * GiB}
	pipeline_memory_sample(&m, 6 * GiB)
	pipeline_memory_sample(&m, 9 * GiB)
	testing.expect_value(t, m.ratio, 3072)
	pipeline_memory_end(&m, int(MiB), PIPELINE_CHARGE_MEASURED / 2)
	testing.expect(t, m.running == 1 && m.costs == MiB && !m.measured, "a short compile measures nothing")
	pipeline_memory_end(&m, int(MiB), PIPELINE_CHARGE_MEASURED)
	testing.expect(t, m.running == 0 && m.costs == 0 && m.measured, "a long one measures the ratio")
	init := pipeline_memory_init(1 << 20)
	testing.expect(t, init.cores >= 1 && init.cores <= PIPELINE_THREADS_MAX, "the cores are clamped")
}

// A record says who asked for a pipeline first, when the driver had it, what
// the thread of the frames waited for it and when a frame first went without
// it; its times never run backwards, whichever thread writes them. Its first
// use is the device's to say (pipeline_first_use_is_the_bind_of_a_pass).
@(test)
pipeline_records_follow_each_pipeline_from_who_asked_to_where_frames_find_it :: proc(t: ^testing.T) {
	r := new(Renderer); defer free(r)
	r.allocator = context.allocator
	pipeline_log_start(r)
	defer pipeline_log_destroy(r)
	log := r.pipeline_log
	if !testing.expect(t, log != nil) {return}
	code := rhi.Shader_Code{name = "contact.comp", constants = []string{"screen", "gather_only"}}
	compute := rhi.Compute_Pipeline_Desc{shader = &code, constants = {1}, name = "Contact"}
	Case :: struct {
		name:    string,
		asker:   Pipeline_Asker,
		feature: Maybe(Render_Feature),
		making:  bool, // the calling thread makes it: the frames wait for it
		made:    bool,
		asked_needed: bool, // the frame that asks goes without it
		needed:  bool, // a later frame does, before it is in place
		state:   Pipeline_Record_State,
	}
	cases := []Case{
		{"a frame without a window makes it and waits", .Frame, nil, true, true, true, false, .Placed},
		{"asked ahead, a thread makes it and no frame goes without", .Ahead, nil, false, true, false, false, .Placed},
		{"asked ahead and needed before it is in place", .Ahead, nil, false, true, false, true, .Placed},
		{"a frame asks for one that only spares work", .Frame, nil, false, true, false, false, .Placed},
		{"of a feature left for later", .Feature, Render_Feature.Glass, true, true, true, false, .Placed},
		{"refused by the device", .Frame, nil, true, false, true, false, .Refused},
	}
	for c, i in cases {
		r.frame = u64(10 + i)
		sequence := pipeline_record_ask(log, {}, compute, c.asker, c.feature, r.frame, c.asked_needed, c.making)
		testing.expectf(t, sequence == u64(i + 1), "%s: sequence %d", c.name, sequence)
		if !c.making {
			if c.needed {pipeline_record_needed(log, sequence, r.frame + 2)}
			pipeline_record_started(log, sequence)
		}
		// No device here: none says when a pass binds it.
		pipeline_record_made(log, sequence, rhi.Pipeline(7) if c.made else 0, kept = i == 1, placed = c.making, frame = r.frame)
		// The frames begin to wait for one the driver already ended: they waited for nothing.
		pipeline_record_waited(log, sequence)
		if !c.making {pipeline_record_placed(log, sequence, r.frame + 3)}
	}
	testing.expect_value(t, renderer_pipelines_asked(r), u64(len(cases)))
	out: [8]Pipeline_Record
	count, lost := renderer_pipeline_records(r, 0, max(u64), out[:])
	if !testing.expect(t, count == len(cases) && lost == 0) {return}
	for c, i in cases {
		record := &out[i]
		testing.expectf(t, record.state == c.state && record.asker == c.asker, "%s: %v asked by %v", c.name, record.state, record.asker)
		testing.expectf(t, pipeline_record_name(record) == "contact.comp +gather_only", "%s: named %q", c.name, pipeline_record_name(record))
		testing.expectf(t, (record.waited != {}) == c.making, "%s: the frames waited: %v", c.name, record.waited != {})
		testing.expectf(t, (record.needed != {}) == (c.needed || c.asked_needed), "%s: needed %v", c.name, record.needed != {})
		testing.expectf(t, record.started != {} && record.ended != {} && (record.placed != {}) == c.made, "%s: its times", c.name)
		testing.expectf(t, time.tick_diff(record.asked, record.started) >= 0 && time.tick_diff(record.started, record.ended) >= 0, "%s: asked, into the driver and out of it in order", c.name)
		testing.expectf(t, record.waited == {} || time.tick_diff(record.waited, record.ended) >= 0, "%s: the wait ends at or after it began", c.name)
		testing.expectf(t, record.placed == {} || time.tick_diff(record.ended, record.placed) >= 0, "%s: in place at or after the driver ended it", c.name)
		testing.expectf(t, record.kept == (i == 1) && record.used == {}, "%s: kept %v", c.name, record.kept)
		testing.expectf(t, record.featured == (c.feature != nil), "%s: of a feature: %v", c.name, record.featured)
	}
	testing.expect(t, out[2].needed_frame == 14 && out[2].placed_frame == 15, "the frames it was missing")
	// A span is what was asked after a count and up to another.
	count, lost = renderer_pipeline_records(r, 1, 3, out[:])
	testing.expect(t, count == 2 && lost == 0 && out[0].sequence == 2 && out[1].sequence == 3, "a span of the records")
	// The shaders go: one not in place is dropped, and the records stay.
	sequence := pipeline_record_ask(log, {name = "translucent"}, {}, .Ahead, nil, r.frame, false, false)
	pipeline_record_dropped(log, sequence)
	pipeline_records_settle(r)
	count, _ = renderer_pipeline_records(r, u64(len(cases)), max(u64), out[:])
	testing.expect(t, count == 1 && out[0].state == .Dropped && pipeline_record_name(&out[0]) == "translucent", "a dropped one says so")
	// The last PIPELINE_RECORDS are kept: a reader is told how many of its span are gone.
	for _ in 0 ..< PIPELINE_RECORDS {pipeline_record_ask(log, {name = "many"}, {}, .Start, nil, r.frame, false, true)}
	many := make([]Pipeline_Record, PIPELINE_RECORDS + 8, context.temp_allocator)
	count, lost = renderer_pipeline_records(r, 0, max(u64), many)
	testing.expectf(t, count == PIPELINE_RECORDS && lost == u64(len(cases) + 1), "%d kept and %d gone", count, lost)
	testing.expect(t, many[0].sequence == u64(len(cases) + 2) && pipeline_record_name(&many[0]) == "many", "the oldest kept is first")
	count, lost = renderer_pipeline_records(r, 0, 2, many)
	testing.expect(t, count == 0 && lost == 2, "a span entirely before the ring")
	count, lost = renderer_pipeline_records(r, 0, max(u64), many[:1])
	testing.expect(t, count == 1 && lost == log.asked - 1, "both overwritten and omitted records")
	count, lost = renderer_pipeline_records(r, max(u64), max(u64), many)
	testing.expect(t, count == 0 && lost == 0, "an empty span cannot wrap around")
}

// What the records of a span add up to: the thread of the frames is blocked
// for the union of its waits, not their sum, and a pipeline a frame needed
// before it was in place counts by how long it was missing.
@(test)
pipeline_records_add_up_to_what_the_frames_waited_and_went_without :: proc(t: ^testing.T) {
	at :: proc(ms: i64) -> time.Tick {return {_nsec = 1_000_000_000 + ms * 1_000_000}}
	waited :: proc(from, to: i64, asker := Pipeline_Asker.Feature, kept := false) -> Pipeline_Record {
		return {asker = asker, state = .Placed, kept = kept, asked = at(from), needed = at(from), started = at(from), waited = at(from), ended = at(to), placed = at(to), used = at(to)}
	}
	Case :: struct {name: string, records: []Pipeline_Record, want: Pipeline_Records_Summary}
	ms :: time.Millisecond
	cases := []Case{
		{"nothing asked", {}, {}},
		{"a batch compiles at once: its waits overlap", {waited(0, 100), waited(50, 150), waited(60, 90)}, {asked = 3, compiled = 3, waited = 3, driver = 230 * ms, blocked = 150 * ms}},
		{"waits apart add, in any order", {waited(300, 400, .Frame), waited(0, 100, .Frame, true)}, {asked = 2, compiled = 1, waited = 2, driver = 200 * ms, blocked = 200 * ms}},
		{
			"a thread makes them: a frame went without one, another was asked ahead and never taken, one is still in the driver",
			{
				{asker = .Frame, state = .Placed, asked = at(0), needed = at(0), started = at(10), ended = at(60), placed = at(70), used = at(70)},
				{asker = .Ahead, state = .Placed, asked = at(0), started = at(0), ended = at(30), placed = at(40)},
				{asker = .Ahead, state = .Making, asked = at(100), started = at(120)},
				{asker = .Frame, state = .Refused, asked = at(0), needed = at(0), started = at(0), ended = at(5), waited = at(0)},
				{asker = .Ahead, state = .Dropped, asked = at(0), needed = at(1)},
			},
			{asked = 5, compiled = 2, pending = 1, refused = 1, dropped = 1, ahead = 3, ahead_idle = 1, late = 1, waited = 1, driver = (50 + 30 + 80 + 5) * ms, blocked = 5 * ms, without = 70 * ms},
		},
		{
			"one the device refused never goes in place: it is refused, not late, and what a frame went without it ends there; one still asked for is missing until now",
			{
				{asker = .Frame, state = .Refused, asked = at(0), needed = at(20), started = at(20), ended = at(25)},
				{asker = .Frame, state = .Asked, asked = at(100), needed = at(150)},
			},
			{asked = 2, pending = 1, refused = 1, late = 1, driver = 5 * ms, without = 50 * ms},
		},
	}
	for c in cases {
		got := pipeline_records_summary(c.records, at(200))
		testing.expectf(t, got == c.want, "%s:\n got %v\nwant %v", c.name, got, c.want)
	}
}

@(test)
ui_pipelines_isolate_previews_and_programs :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.later = {.Previews}
	for c in ([]struct {material: u32, screen, world: Pipeline_Id}{
		{1, .Ui, .Ui_World},
		{UI_MATERIAL_THUMBNAIL, .Ui, .Ui_World},
		{UI_MATERIAL_SHAPE_BIT | 3, .Ui, .Ui_World},
		{UI_MATERIAL_IMAGE_BIT | 7, .Ui, .Ui_World},
		{UI_MATERIAL_PROGRAM_BIT | 5, .Ui_Program, .Ui_Program_World},
		{UI_MATERIAL_PREVIEW_BIT | 4, .Ui_Thumbnail, .Ui_Thumbnail_World},
	}) {
		testing.expect_value(t, ui_pipeline(c.material, false), c.screen)
		testing.expect_value(t, ui_pipeline(c.material, true), c.world)
		testing.expect_value(t, pipeline_later(r, c.screen), c.screen != .Ui)
		testing.expect_value(t, pipeline_later(r, c.world), c.world != .Ui_World)
	}
	r.ui_only = true
	testing.expect(t, pipeline_later(r, .Ui_Thumbnail) && !pipeline_later(r, .Ui))
}

@(test)
core_stages_check_view_buffers_and_the_last_extension_history :: proc(t: ^testing.T) {
	when !USES_CHECKED {return}
	r := new(Renderer)
	defer free(r)
	cmd := new(rhi.Command_List)
	defer free(cmd)
	p := Pass{r = r, cmd = cmd, view = &r.main, t = &r.main.targets, previous = 1}
	p.view.exposure, p.view.glass_dispatch = 1, 2
	for &e, i in p.view.extension_textures {
		e.resource, e.history = .Extension0, true
		e.textures = {rhi.Texture(2*i + 1), rhi.Texture(2*i + 2)}
	}
	stage := Plan_Pass{stage = .Indirect}
	testing.expect(t, stage_contract(stage.stage, &stage))
	full := Plan_Pass{use_count = RENDER_USE_CAPACITY}
	testing.expect(t, !stage_contract(.Transparency, &full))
	for a in ([]rhi.Access_Entry{
		{buffer = p.view.exposure}, {buffer = p.view.exposure, write = true},
		{buffer = p.view.glass_dispatch}, {texture = rhi.Texture(2*EXTENSION_TEXTURE_CAPACITY)},
	}) {
		r.error = ""
		uses_check_begin(&p)
		r.use_log.entries[0], r.use_log.count = a, 1
		want := a.buffer == p.view.exposure && !a.write
		testing.expect_value(t, uses_check_end(&p, &stage), want)
		testing.expect_value(t, r.error == "", want)
		testing.expect(t, cmd.access_log == nil)
	}
}

// A node declares all it reads and writes, and its passes bind those alone:
// what a stage may declare, the names of the textures extensions share, and
// a bind or a texture the node did not declare refused with an error.
@(test)
frame_nodes_bind_only_what_they_declare :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	shared := resource_declare(r, "test shared")
	testing.expect(t, shared == .Extension0 && resource_declare(r, "test shared") == shared && resource_declare(r, "test other") == .Extension1)
	testing.expect_value(t, resource_declare(r, ""), Render_Resource.None)
	Case :: struct {stage: Frame_Stage, use: Render_Use, valid: bool}
	cases := [?]Case{
		{.Lit, {resource = .Opaque_Depth}, true},
		{.Lit, {resource = .Visibility}, true},
		{.Lit, {resource = .Visibility, access = .Write}, false},
		{.Lit, {resource = .Visibility, previous = true}, false},
		{.Blended, {resource = .Visibility}, false},
		{.Lit, {resource = .Shadow_Atlas}, true},
		{.Simulate, {resource = .Ray_Scene}, true},
		{.Lit, {resource = .Ray_Scene}, true},
		{.Geometry, {resource = .Ray_Scene}, false},
		{.Lit, {resource = .Ray_Scene, access = .Write}, false},
		{.Lit, {resource = .Ray_Scene, previous = true}, false},
		{.Lit, {resource = .Normal, access = .Write}, false},
		{.Lit, {resource = .Direct, previous = true}, false},
		{.Lit, {resource = .Image, access = .Write}, true},
		{.Inspect, {resource = .Image}, true},
		{.Post, {resource = .Image}, true},
		{.Post, {resource = .Image, access = .Write}, false},
		{.Blend, {resource = .Image}, false},
		{.Blended, {resource = .Image, access = .Write}, true},
		{.Blended, {resource = .Image_Next, access = .Write}, false},
		{.Blended, {resource = .Opaque_Depth}, true},
		{.Post, {resource = .Image_Next, access = .Write}, true},
		{.Lit, {resource = .Image_Next, access = .Write}, false},
		{.Lit, {resource = .Media, access = .Write}, true},
		{.Lit, {resource = .Media, access = Render_Access(255)}, false},
		{.Blend, {resource = shared, previous = true}, true},
		{.Post, {resource = .Extension2}, false},
		{.Lit, {resource = .Taa}, false},
		{.Lit, {resource = .Custom0}, false},
		{.Lit, {resource = .None}, false},
		{.Simulate, {resource = .Motion}, false},
		{.Lit, {resource = .Depth, access = .Write}, true},
		{.Blend, {resource = .Water_Depth}, true},
		{.Post, {resource = .Water_Depth}, false},
		{.Simulate, {resource = .Water_Depth}, false},
		{.Post, {resource = .Reactive}, true},
		{.Blend, {resource = .Reactive}, false},
		{.Lit, {resource = .Glass}, false},
		{.Post, {resource = .Change}, false},
		{.Mask, {resource = .Nested_Views, access = .Write}, true},
		{.Mask, {resource = .Nested_Views}, false},
		{.Mask, {resource = .Nested_Views, access = .Write, previous = true}, false},
		{.Lit, {resource = .Nested_Views, access = .Write}, false},
	}
	record :: proc(s: ^Stage_Pass, user: rawptr) {}
	for c in cases {
		r.error = ""
		testing.expectf(t, node_uses_valid(r, c.stage, "test", {c.use}) == c.valid, "%v %v", c.stage, c.use)
		testing.expectf(t, (r.error != "") == !c.valid, "%v %v: error %q", c.stage, c.use, r.error)
		testing.expect_value(t, frame_node(r, {stage = c.stage, uses = {c.use}, record = record}), c.valid && c.stage != .Inspect)
		r.node_count = 0
	}
	bound :: proc(eye: Vec3, user: rawptr) -> Media_Visibility {return {}}
	node := Node_Desc{stage = .Lit, name = "fog", record = record, visibility = bound}
	r.error = ""
	testing.expect(t, !frame_node(r, node) && strings.contains(r.error, "Media"))
	node.uses = {{resource = .Media, access = .Read}}
	testing.expect(t, !frame_node(r, node))
	node.uses[0].access = .Write
	testing.expect(t, frame_node(r, node) && r.nodes[0].visibility == bound)
	r.node_count = 0
	far := media_opaque_depth(156, {far_slices = 16})
	testing.expect(t, far > 185 && far < 186)
	testing.expect_value(t, media_opaque_depth(MEDIA_FAR_REACH + 1, MEDIA_QUALITY_DEFAULT), f32(0))
	many: [RENDER_USE_CAPACITY + 1]Render_Use
	for &use in many {use.resource = .Opaque_Depth}
	testing.expect(t, node_uses_valid(r, .Lit, "test", many[:RENDER_USE_CAPACITY]) && !node_uses_valid(r, .Lit, "test", many[:]))
	// Asked again, a node is asked once; its uses are kept.
	uses := []Render_Use{{resource = .Image, access = .Write}, {resource = shared, access = .Write}}
	testing.expect(t, frame_node(r, {stage = .Lit, name = "test node", uses = uses, record = record}) && frame_node(r, {stage = .Lit, record = record}))
	testing.expect(t, r.node_count == 1 && r.nodes[0].use_count == 2 && string(r.nodes[0].name[:r.nodes[0].name_size]) == "test node")
	testing.expect(t, !frame_node(r, {stage = .Lit}) && !frame_node(r, {stage = .Custom, record = record}) && !frame_node(r, {stage = .Inspect, record = record}))
	for _ in 1 ..< FRAME_NODE_CAPACITY {testing.expect(t, frame_node(r, {stage = .Blend, record = record, user = rawptr(uintptr(r.node_count))}))}
	testing.expect(t, !frame_node(r, {stage = .Blend, record = record, user = r}))
	// The binds of its passes: what it did not declare is an error, what it did binds nothing without a view.
	p := Pass{r = r}
	s := Stage_Pass{stage = .Lit, pass = &p, uses = r.nodes[0].uses[:r.nodes[0].use_count], name = "test node"}
	mask := Stage_Pass{stage = .Mask, pass = &p, name = "mask without cameras"}
	r.error = ""
	testing.expect(t, pass_nested_add(&mask, {}) == 0 && p.invalid_access && strings.contains(r.error, mask.name))
	p.invalid_access = false
	r.error = ""
	testing.expect(t, !pass_resource(&s, 0, .Image) && r.error == "")
	testing.expect(t, !pass_resource(&s, 0, .Normal) && strings.contains(r.error, "test node"))
	r.error = ""
	testing.expect(t, !pass_resource(&s, 0, shared, previous = true) && r.error != "")
	r.error = ""
	testing.expect(t, !pass_resource(&s, 10, .Image) && r.error == "", "past the slots of the stage")
	ok, _ := pass_texture_shape(&s, {resource = shared, format = .R32_Float, width = 4, height = 4})
	testing.expect(t, !ok && r.error == "", "no view")
	ok, _ = pass_texture_shape(&s, {resource = .Media, format = .R32_Float, width = 4, height = 4})
	testing.expect(t, !ok && r.error != "", "Media is not declared")
	// Its names fill Extension0 to Extension31.
	for at in 2 ..< EXTENSION_RESOURCE_CAPACITY {testing.expect(t, resource_declare(r, fmt.tprintf("test %d", at)) == Render_Resource(int(Render_Resource.Extension0) + at))}
	r.error = ""
	testing.expect(t, resource_declare(r, "test past") == .None && r.error != "")
	testing.expect_value(t, resource_declare(r, "test shared"), shared)
}

// What the last frame missed without a job to wait for is answered by the
// wait: a caller that asks again before it draws is not told to wait forever.
@(test)
a_wait_answers_the_pipelines_the_last_frame_missed :: proc(t: ^testing.T) {
	thread := new(Pipeline_Thread)
	defer free(thread)
	r := new(Renderer)
	defer free(r)
	r.pipeline_thread, r.frame = thread, 5
	for mark in ([]^u64{&thread.missed, &thread.unqueued}) {
		mark^ = r.frame
		testing.expect_value(t, renderer_pipelines_pending(r), 1)
		renderer_pipelines_wait(r)
		testing.expect_value(t, renderer_pipelines_pending(r), 0)
	}
}
