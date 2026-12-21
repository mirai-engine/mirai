package mirai_render

import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "mirai:asset"
import "mirai:rhi"
import mm "mirai:std/math"
import "mirai:rhi/shared_device"

// The shared device of the GPU tests and a renderer on it.
Fixture :: struct {
	device:    ^rhi.Device,
	renderer:  ^Renderer, // on the heap: a Renderer is too big for the stack
	reference: Reference_Set, // what fixture_frame draws with the references (reference_test.odin)
	gi:        Reference_Gi,
}

// The generation with the Surface programs of testdata/ (Grid and Pieces) and
// the stages of the references, which `mirai test` makes before the tests run:
// the engine has neither.
TEST_GENERATION :: #directory + "/../.mirai/test-shaders/render"

// False with the test told why: there is no device (shared_device.take_or_skip)
// or the renderer does not start. desc gives what a test sets besides the size
// and the settings. programs: the renderer starts with TEST_GENERATION.
fixture_init :: proc(t: ^testing.T, f: ^Fixture, width, height: u32, settings: Maybe(Settings) = nil, hardware_rt := true, desc: Renderer_Desc = {}, programs := false, reference := Reference_Set{}, loc := #caller_location) -> bool {
	if s, given := settings.?; given && s.trace_mode == .Software && !SOFTWARE_TRACER {
		fmt.println("skipped: rays are traced by software only on Vulkan")
		return false
	}
	device := shared_device.take_or_skip(t, hardware_rt, loc)
	if device == nil {return false}
	desc := desc
	desc.device, desc.width, desc.height, desc.settings = device, width, height, settings
	// With the pipeline thread a test is of the route of a compile: as with a
	// device that keeps no pipeline, whatever earlier tests left in its store.
	rhi.device_forget_kept(device, desc.pipeline_thread)
	assets: Shader_Assets
	f.reference = reference
	if programs || reference != {} {
		problem: string
		assets, problem = shader_assets_load(TEST_GENERATION)
		if !testing.expectf(t, problem == "", "%s in %s: `mirai test render` generates it", problem, TEST_GENERATION, loc = loc) {return false}
		desc.shaders = &assets
	}
	r := new(Renderer)
	if !testing.expect(t, renderer_init(r, desc), r.error, loc = loc) {
		renderer_destroy(r)
		free(r)
		shader_assets_destroy(&assets)
		return false
	}
	f.device, f.renderer = device, r
	// The stages of the references are those of an extension, which the
	// threads make with pipeline_thread: in place before the first frame.
	if desc.pipeline_thread {
		if .Lights in reference {stage_pipeline(r, {stage = .Custom, shader = "reference_lights", name = "reference lights"})}
		if .Gi in reference {stage_pipeline(r, {stage = .Custom, shader = "gi_reference", name = "reference gi"})}
		renderer_pipelines_wait(r)
	}
	return true
}

// Whether a renderer can trace with mode: rays by software only where the
// backend has them (Vulkan), by hardware where the device passed its self-test.
// A test of what each tracer gives runs the cases of those it can.
fixture_traces :: proc(r: ^Renderer, mode: Trace_Mode) -> bool {
	switch mode {
	case .Auto: return true
	case .Software: return SOFTWARE_TRACER
	case .Hardware: return r.hardware_rt_verified
	}
	return false
}

// A frame of the renderer of f, with the references f asks for.
fixture_frame :: proc(f: ^Fixture, frame: Frame_Desc) -> bool {
	if f.reference == {} {return renderer_frame(f.renderer, frame)}
	return reference_frame(f.renderer, frame, f.reference, &f.gi)
}

// Holds the threads of the pipelines from starting a compile, as with a
// driver that takes long, or lets them go: what is asked for meanwhile stays
// asked for. Only while none of them is in the driver.
pipeline_threads_hold :: proc(r: ^Renderer, hold: bool) {
	t := r.pipeline_thread
	sync.mutex_lock(&t.mutex)
	t.memory.running = t.memory.cores if hold else 0
	sync.cond_broadcast(&t.asked)
	sync.mutex_unlock(&t.mutex)
}

// Takes every job of the threads but `free` of them, as with the pipelines of
// others in the driver for as long as the test says, or gives them back
// (free < 0). Only while none is asked for; what waits for every job
// (renderer_pipelines_wait, all) would wait for these.
pipeline_jobs_take :: proc(r: ^Renderer, free: int) {
	t := r.pipeline_thread
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	for &job, at in t.jobs {
		switch {
		case free >= 0 && at >= free && job.state == .Free:
			job = {state = .Making}
			sync.atomic_add(&t.busy, 1)
		case free < 0 && job.state == .Making && job.owner == nil:
			job = {}
			sync.atomic_sub(&t.busy, 1)
		}
	}
}

// The catalog of TEST_GENERATION for a renderer without a device, which the
// test destroys with it (program_catalog_destroy).
fixture_catalog :: proc(t: ^testing.T, r: ^Renderer, loc := #caller_location) -> bool {
	bytes, read_error := os.read_entire_file(TEST_GENERATION + "/catalog.json", context.temp_allocator)
	if !testing.expectf(t, read_error == nil, "%s has no catalog: `mirai test render` generates it", TEST_GENERATION, loc = loc) {return false}
	catalog, valid := program_catalog_parse(bytes, r.allocator)
	if !testing.expect(t, valid, "the catalog of the programs of testdata/ is read", loc = loc) {return false}
	r.programs = catalog
	r.programs.loaded = true
	return true
}

fixture_destroy :: proc(f: ^Fixture) {
	if f.renderer == nil {return}
	renderer_destroy(f.renderer)
	free(f.renderer)
	f.renderer = nil
}

// The lights, the sun and the sky in place of those the scene has, through
// what a frame does with them: the lights that give light take the first
// indices, those past them go, and the lights settle.
scene_lights_given :: proc(r: ^Renderer, lights: []Light_Desc, sun: Sun_Desc, environment: Environment) -> bool {
	count := 0
	for l in lights {
		if !light_gives(l) {continue}
		if !scene_light_update(r, u32(count), l) {return false}
		count += 1
	}
	for i := len(r.scene.lights) - 1; i >= count; i -= 1 {scene_light_remove(r, u32(i))}
	scene_set_environment(r, sun, environment)
	return scene_lights_settle(r)
}

// The instances, the lights, the sun and the sky in place of those the scene
// has, as the sync of a world gives them and a frame settles them.
scene_given :: proc(r: ^Renderer, instances: []Instance_Desc, lights: []Light_Desc, sun: Sun_Desc, environment: Environment) -> bool {
	if !scene_update(r, 0, instances, true) {return false}
	tlas_settle(&r.scene)
	return scene_lights_given(r, lights, sun, environment)
}

// A grid of 3 by 3 vertices, and the Pieces program of the tests, which moves vertices.
moved_grid :: proc(t: ^testing.T, r: ^Renderer) -> (source: Mesh_Handle, pieces: ^Program, ok: bool) {
	vertices := make([]asset.Vertex, 9, context.temp_allocator)
	for &v, i in vertices {
		x, z := f32(i % 3), f32(i / 3)
		v = {position = {x, 0, z}, normal = mm.normal_pack({0, 1, 0}), color = 0xffffffff, tangent = mm.tangent_pack({1, 0, 0}, 1), uv = {x / 2, z / 2}, uv1 = {f32(i), 0}}
	}
	indices := []u32{0, 3, 1, 1, 3, 4, 1, 4, 2, 2, 4, 5, 3, 6, 4, 4, 6, 7, 4, 7, 5, 5, 7, 8}
	g: asset.Mesh_Geometry
	if !testing.expect(t, asset.mesh_chains_make({vertices = vertices}, indices, false, &g, context.temp_allocator)) {return}
	added: bool
	source, added = mesh_add_geometry(r, g, {0})
	if !testing.expect(t, added) || !fixture_catalog(t, r) {return}
	pieces = program_find(r, "Pieces", .Surface)
	ok = testing.expect(t, pieces != nil && pieces.vertex.declared && pieces.vertex.reach_offset >= 0, "the tests have the Pieces program, whose reach is a parameter")
	return
}

// A readback consumes the separate image just as a custom pass would.
@(private)
fixture_read_direct :: proc(r: ^Renderer, pipeline: Render_Pipeline_Handle = 0) {
	_, plan := view_plan(r, pipeline, true)
	plan.custom_uses += {.Direct}
}
