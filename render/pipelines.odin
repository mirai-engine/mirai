package mirai_render

import "core:fmt"
import "core:reflect"
import "core:slice"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:render/abi"
import "mirai:rhi"

// The pipelines of the stages of the engine: which there are, where they are
// kept and how the renderer makes them.

// One per stage: the constants of its shaders (`//! constant`) make the
// pipelines a frame asks for (pipeline_of).
Pipeline_Id :: enum {
	Cull_Items, Cull_Copies, Cull_Chunks, Cull_Draws, Cull_Lists, Cull_Late, Hiz, // the cull of a view (cull.odin)
	// The raster of the visibility target (visibility_pipeline): of each, its back faces left out, its front ones, or none.
	Visibility, Visibility_Front, Visibility_Both,
	Visibility_Tested, Visibility_Tested_Front, Visibility_Tested_Both,
	Visibility_Posed, Visibility_Posed_Front, Visibility_Posed_Both,
	Visibility_Posed_Tested, Visibility_Posed_Tested_Front, Visibility_Posed_Tested_Both,
	Nested_Visibility, Nested_Visibility_Front, Nested_Visibility_Both,
	Nested_Visibility_Tested, Nested_Visibility_Tested_Front, Nested_Visibility_Tested_Both,
	Nested_Visibility_Posed, Nested_Visibility_Posed_Front, Nested_Visibility_Posed_Both,
	Nested_Visibility_Posed_Tested, Nested_Visibility_Posed_Tested_Front, Nested_Visibility_Posed_Tested_Both,
	Program_Depth, Resolve, Resolve_Nested, Nested_Prime,
	// The maps of the lights (maps.odin): their cull, and their raster as that of the visibility target.
	Map_Items, Map_Copies, Map_Chunks, Map_Draws, Map_Lists, Map_Parts,
	Map, Map_Front, Map_Both, Map_Tested, Map_Tested_Front, Map_Tested_Both, Map_Posed, Map_Posed_Front, Map_Posed_Both, Map_Posed_Tested, Map_Posed_Tested_Front, Map_Posed_Tested_Both,
	Entry_Draws, // the draws of decals, layers and outlines (entries.odin)
	Decal, Decal_Emissive, Decal_Filtered, Decal_Multiply, Decal_Multiply_Emissive, Decal_Multiply_Filtered, // without the emission target, with it, and with the filter target too
	Light_Tiles, // the local lights of each tile of a view (local_lights.odin)
	Sky_Light, Ambient, Ambient_Blur, Shade_Tiles, Shade, Shade_Plain, Shade_Plain_Lights, Shade_Scatters, Shade_Parts, Shade_Sky, Shade_Inspect, Subsurface, Scene_Before, // the light of a view (light.odin)
	Around, Around_Take, Around_Half, Around_Mean, // what surrounds the eye (around.odin)
	Skin,
	Ground_Bake, // the color of the ground of a chunk (ground.odin)
	Distortion, // the lit image displaced by what the Blend stage drew into the distortion target (distortion.odin)
	Light_Clusters, Blend_Surfaces, Blend_Surfaces_Plain, Blend_Sheets, Blend_Sheets_Plain, Blend_Depth, Tint,
	Taa, History_Scale,
	Exposure_Histogram, Exposure_Adapt,
	Air_Transmittance, Air_Scattering, Air_Sky, Air_Aerial,
	Postprocess_Copy, Postprocess_Hdr, Postprocess_Ldr,
	Tonemap, Tonemap_Wide,
	Highlight, Highlight_Filter,
	Ui, Ui_World, Ui_Composite, Ui_Blur, Ui_Particles, Blit, Debug_Lines, Debug_Triangles,
	Thumbnail, Thumbnail_Values, Impostor, Preview_Backdrop,
	Depth_Probe, Bc_Reassemble,
}

// A pipeline of a stage with constants.
@(private)
Pipeline_Variant :: struct {
	id:        Pipeline_Id,
	constants: rhi.Shader_Constants,
	pipeline:  rhi.Pipeline,
	state:     Variant_State,
}

// Asked: of the pipeline thread, or made; Refused: the device did not make
// it, and it is not asked again until the shaders change.
@(private)
Variant_State :: enum u8 {None, Asked, Refused}

// Variants a renderer holds at most.
@(private)
PIPELINE_VARIANTS :: 64

// A pipeline of create_pipelines, made into target: a compute one of
// shaders[0] with constants, or a graphics one of desc.
@(private)
Pipeline_Make :: struct {
	id:       Pipeline_Id,
	target:   ^rhi.Pipeline,
	shaders:  [2]Shader_Id,
	constants: rhi.Shader_Constants,
	name:     string, // of a compute one
	clip:     bool, // it needs a device that clips by a plane
	graphics: bool,
	desc:     rhi.Graphics_Pipeline_Desc,
}

// A pipeline create_pipelines makes into target.
@(private)
Pipeline_Build :: struct {
	target:   ^rhi.Pipeline,
	graphics: rhi.Graphics_Pipeline_Desc,
	compute:  rhi.Compute_Pipeline_Desc, // made instead when it has a shader
	cost:     int, // bytes of its code: the driver takes longer with more
}

@(private)
Pipeline_List :: struct {
	items: [len(Pipeline_Id)]Pipeline_Make,
	count: int,
}

@(private)
pipeline_compute_listed :: proc(list: ^Pipeline_List, r: ^Renderer, id: Pipeline_Id, shader: Shader_Id) {
	pipeline_listed(list, {id = id, target = &r.pipelines[id], shaders = {shader, shader}, name = reflect.enum_string(id)})
}

@(private)
pipeline_graphics_listed :: proc(list: ^Pipeline_List, r: ^Renderer, id: Pipeline_Id, desc: rhi.Graphics_Pipeline_Desc) {
	pipeline_listed(list, {id = id, target = &r.pipelines[id], shaders = {shader_of(r, desc.vertex), shader_of(r, desc.fragment)}, clip = pipeline_uses_clip_distance(id), graphics = true, desc = desc})
}

@(private)
pipeline_listed :: proc(list: ^Pipeline_List, item: Pipeline_Make) {
	list.items[list.count] = item
	list.count += 1
}

// The pipelines of a renderer, or of the candidate of a reload, the same for
// every device: pipeline_possible says which this one makes.
@(private)
pipelines_list :: proc(r: ^Renderer, list: ^Pipeline_List) {
	list.count = 0
	compute :: pipeline_compute_listed
	graphics :: pipeline_graphics_listed
	compute(list, r, .Cull_Items, .Cull_Items_Comp)
	compute(list, r, .Cull_Copies, .Cull_Copies_Comp)
	compute(list, r, .Cull_Chunks, .Cull_Copies_Chunks_Comp)
	compute(list, r, .Cull_Draws, .Cull_Draws_Comp)
	compute(list, r, .Cull_Lists, .Cull_Lists_Comp)
	compute(list, r, .Cull_Late, .Cull_Late_Comp)
	compute(list, r, .Hiz, .Hiz_Comp)
	visibility_pipelines_list(r, list)
	resolve_pipelines_list(r, list)
	compute(list, r, .Map_Items, .Cull_Map_Items_Comp)
	compute(list, r, .Map_Copies, .Cull_Map_Copies_Comp)
	compute(list, r, .Map_Chunks, .Cull_Map_Copies_Chunks_Comp)
	compute(list, r, .Map_Draws, .Cull_Draws_Maps_Comp)
	compute(list, r, .Map_Lists, .Cull_Lists_Maps_Comp)
	compute(list, r, .Map_Parts, .Cull_Map_Parts_Comp)
	map_pipelines_list(r, list)
	graphics(list, r, .Nested_Prime, {
		vertex = &r.shader_codes[.Fullscreen_Vert], fragment = &r.shader_codes[.Nested_Prime_Frag],
		depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Always, name = "nested view pixels",
	})
	compute(list, r, .Entry_Draws, .Entry_Draws_Comp)
	decal_pipelines_list(r, list)
	compute(list, r, .Light_Tiles, .Light_Tiles_Comp)
	compute(list, r, .Light_Clusters, .Light_Clusters_Comp)
	blend_pipelines_list(r, list)
	compute(list, r, .Sky_Light, .Sky_Light_Comp)
	compute(list, r, .Ambient, .Ambient_Comp)
	compute(list, r, .Ambient_Blur, .Ambient_Blur_Comp)
	compute(list, r, .Shade_Tiles, .Shade_Tiles_Comp)
	compute(list, r, .Shade, .Shade_Comp)
	compute(list, r, .Shade_Plain, .Shade_Plain_Comp)
	compute(list, r, .Shade_Plain_Lights, .Shade_Plain_Lights_Comp)
	compute(list, r, .Shade_Scatters, .Shade_Scatters_Comp)
	compute(list, r, .Shade_Parts, .Shade_Parts_Comp)
	compute(list, r, .Shade_Sky, .Shade_Sky_Comp)
	compute(list, r, .Shade_Inspect, .Shade_Inspect_Comp)
	compute(list, r, .Subsurface, .Subsurface_Comp)
	compute(list, r, .Scene_Before, .Scene_Before_Comp)
	compute(list, r, .Around, .Around_Comp)
	compute(list, r, .Around_Take, .Around_Take_Comp)
	compute(list, r, .Around_Half, .Around_Half_Comp)
	compute(list, r, .Around_Mean, .Around_Mean_Comp)
	compute(list, r, .Skin, .Skin_Comp)
	compute(list, r, .Ground_Bake, .Ground_Bake_Comp)
	compute(list, r, .Taa, .Taa_Comp)
	compute(list, r, .History_Scale, .History_Scale_Comp)
	compute(list, r, .Exposure_Histogram, .Exposure_Histogram_Comp)
	compute(list, r, .Exposure_Adapt, .Exposure_Adapt_Comp)
	compute(list, r, .Air_Transmittance, .Air_Transmittance_Comp)
	compute(list, r, .Air_Scattering, .Air_Scattering_Comp)
	compute(list, r, .Air_Sky, .Air_Sky_Comp)
	compute(list, r, .Air_Aerial, .Air_Aerial_Comp)
	compute(list, r, .Depth_Probe, .Depth_Probe_Comp)
	compute(list, r, .Bc_Reassemble, .Bc_Reassemble_Comp)
	compute(list, r, .Highlight_Filter, .Highlight_Filter_Comp)
	graphics(list, r, .Highlight, {
		vertex = &r.shader_codes[.Highlight_Vert], fragment = &r.shader_codes[.Highlight_Frag],
		color_formats = {0 = .RG32_Float}, color_count = 1,
		depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater, cull = .None,
		name = "highlight mask",
	})
	fullscreen :: proc(list: ^Pipeline_List, r: ^Renderer, id: Pipeline_Id, fragment: Shader_Id, format: rhi.Format, name: string, blend := rhi.Blend_Mode.Opaque) {
		graphics(list, r, id, {vertex = &r.shader_codes[.Fullscreen_Vert], fragment = &r.shader_codes[fragment], color_formats = {0 = format}, color_count = 1, blend = {0 = blend}, name = name})
	}
	fullscreen(list, r, .Tonemap, .Tonemap_Frag, .RGBA8_Unorm, "tonemap")
	fullscreen(list, r, .Tonemap_Wide, .Tonemap_Frag, .RGBA32_Float, "tonemap wide")
	fullscreen(list, r, .Postprocess_Copy, .Blit_Frag, .RGBA8_Unorm, "postprocess copy")
	fullscreen(list, r, .Postprocess_Hdr, .Postprocess_Frag, .RGBA16_Float, "postprocess")
	fullscreen(list, r, .Postprocess_Ldr, .Postprocess_Frag, .RGBA8_Unorm, "postprocess")
	fullscreen(list, r, .Ui_Composite, .Ui_Composite_Frag, .RGBA8_Unorm, "ui layer composite", .Premultiplied)
	fullscreen(list, r, .Ui_Blur, .Ui_Blur_Frag, .RGBA8_Unorm, "ui backdrop blur")
	fullscreen(list, r, .Ui_Particles, .Ui_Particles_Frag, .RGBA8_Unorm, "particle view resolve")
	graphics(list, r, .Distortion, {
		vertex = &r.shader_codes[.Fullscreen_Vert], fragment = &r.shader_codes[.Distortion_Frag],
		color_formats = {0 = .RGBA16_Float, 1 = .R8_Unorm}, color_count = 2, blend = {0 = .Opaque, 1 = .Additive}, name = "distortion",
	})
	graphics(list, r, .Ui, {
		vertex = &r.shader_codes[.Ui_Vert], fragment = &r.shader_codes[.Ui_Frag],
		color_formats = {0 = .RGBA8_Unorm}, color_count = 1, blend = {0 = .Alpha}, name = "ui",
	})
	graphics(list, r, .Ui_World, {
		vertex = &r.shader_codes[.Ui_Vert], fragment = &r.shader_codes[.Ui_Frag], vertex_constants = {UI_VERT_WORLD}, fragment_constants = {UI_FRAG_WORLD},
		color_formats = {0 = .RGBA8_Unorm}, color_count = 1, blend = {0 = .Alpha}, name = "world ui",
	})
	graphics(list, r, .Debug_Lines, {
		vertex = &r.shader_codes[.Debug_Vert], fragment = &r.shader_codes[.Debug_Frag],
		color_formats = {0 = .RGBA8_Unorm}, color_count = 1, blend = {0 = .Alpha}, topology = .Lines, name = "debug lines",
	})
	graphics(list, r, .Debug_Triangles, {
		vertex = &r.shader_codes[.Debug_Vert], fragment = &r.shader_codes[.Debug_Frag],
		color_formats = {0 = .RGBA8_Unorm}, color_count = 1, blend = {0 = .Alpha}, cull = .Back, name = "debug triangles",
	})
	graphics(list, r, .Thumbnail, {
		vertex = &r.shader_codes[.Thumbnail_Vert], fragment = &r.shader_codes[.Thumbnail_Frag],
		color_formats = {0 = .RGBA8_Unorm}, color_count = 1, blend = {0 = .Premultiplied},
		depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater, cull = .None,
		name = "thumbnail studio",
	})
	graphics(list, r, .Thumbnail_Values, {
		vertex = &r.shader_codes[.Thumbnail_Vert], fragment = &r.shader_codes[.Thumbnail_Values_Frag],
		color_formats = {0 = .RGBA8_Unorm, 1 = .RGBA32_Float, 2 = .RGBA32_Float, 3 = .RGBA32_Float, 4 = .RGBA32_Float, 5 = .RGBA32_Float},
		color_count = 1 + len(Thumbnail_Target), blend = {0 = .Premultiplied},
		depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater, cull = .None,
		name = "material capture",
	})
	graphics(list, r, .Impostor, {
		vertex = &r.shader_codes[.Thumbnail_Vert], fragment = &r.shader_codes[.Thumbnail_Impostor_Frag],
		color_formats = {0 = .RGBA8_Srgb, 1 = .RGBA8_Unorm, 2 = .RGBA8_Unorm, 3 = .RGBA8_Unorm}, color_count = 4,
		depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater, cull = .None,
		name = "impostor capture",
	})
	graphics(list, r, .Preview_Backdrop, {
		vertex = &r.shader_codes[.Fullscreen_Vert], fragment = &r.shader_codes[.Preview_Backdrop_Frag],
		color_formats = {0 = .RGBA8_Unorm}, color_count = 1, depth_format = .D32_Float, name = "preview backdrop",
	})
}

// The index of a code of r.shader_codes.
@(private)
shader_of :: proc(r: ^Renderer, code: ^rhi.Shader_Code) -> Shader_Id {
	return Shader_Id(int(min(Shader_Id)) + int((uintptr(code) - uintptr(&r.shader_codes[min(Shader_Id)])) / size_of(rhi.Shader_Code)))
}

// Where the pipeline of a stage with constants is kept: in r.pipelines for one
// without constants, else its variant, a new one when it has none. nil without
// room for another.
@(private)
pipeline_slot :: proc(r: ^Renderer, id: Pipeline_Id, constants: rhi.Shader_Constants = {}) -> ^rhi.Pipeline {
	if constants == {} {return &r.pipelines[id]}
	for &v in r.variants[:r.variant_count] {
		if v.id == id && v.constants == constants {return &v.pipeline}
	}
	if r.variant_count == len(r.variants) {return nil}
	r.variants[r.variant_count] = {id = id, constants = constants}
	r.variant_count += 1
	return &r.variants[r.variant_count - 1].pipeline
}

// Where the pipeline a frame runs for a stage with constants is kept. A frame
// does not wait for one the pipeline thread makes, unless the renderer has no
// pipelines_async: while it is made the pass takes the stage without the
// constants of `optional` (those that only spare work), or skips, with
// Stats.problem. One the device refused holds 0 until the shaders change, and
// the refusal is reported once.
@(private)
pipeline_of :: proc(r: ^Renderer, id: Pipeline_Id, constants: rhi.Shader_Constants = {}, optional: rhi.Shader_Constants = {}) -> ^rhi.Pipeline {
	if constants == {} && r.pipelines[id] != 0 {return &r.pipelines[id]}
	for &v in r.variants[:r.variant_count] {
		if v.id == id && v.constants == constants && v.pipeline != 0 {return &v.pipeline}
	}
	list: Pipeline_List
	pipelines_list(r, &list)
	for item in list.items[:list.count] {
		if item.id != id {continue}
		target := pipeline_slot(r, id, constants)
		if target == nil {
			set_error(r, "pipeline %s: more than %d variants of stages", pipeline_name(item), PIPELINE_VARIANTS)
			break
		}
		v := variant_of(r, target)
		if v == nil {return target}
		if v.state == .None {
			graphics, compute := pipeline_desc(r, item, constants)
			if pipeline_make(r, target, graphics, compute) {v.state = .Asked}
		}
		if v.state == .Asked && target^ == 0 && !pipeline_asked(r, target) {
			v.state = .Refused
			names: [rhi.MAX_SHADER_CONSTANTS]string
			count := 0
			for name, at in r.shader_codes[item.shaders[1]].constants {
				if at < rhi.MAX_SHADER_CONSTANTS && at in constants {names[count] = name; count += 1}
			}
			r.pipeline_problem = fmt.bprintf(r.pipeline_problem_buffer[:], "the device refused the pipeline %s with the constants %v (%s): its pass is skipped until the shaders change; a newer GPU driver may make it", pipeline_name(item), names[:count], rhi.device_error(r.device))
			set_error(r, "%s", r.pipeline_problem)
		}
		if target^ != 0 {return target}
		if constants & optional != {} {return pipeline_of(r, id, constants - optional)}
		if v.state == .Asked {r.pipeline_waiting = pipeline_name(item)}
		return target
	}
	return &r.pipelines[id]
}

// The variant whose pipeline is kept in target; nil for one kept elsewhere.
@(private)
variant_of :: proc(r: ^Renderer, target: ^rhi.Pipeline) -> ^Pipeline_Variant {
	for &v in r.variants[:r.variant_count] {if &v.pipeline == target {return &v}}
	return nil
}

// What makes the pipeline an item of the list describes with more constants:
// a graphics one, or a compute one when it has a shader.
@(private)
pipeline_desc :: proc(r: ^Renderer, item: Pipeline_Make, constants: rhi.Shader_Constants = {}) -> (graphics: rhi.Graphics_Pipeline_Desc, compute: rhi.Compute_Pipeline_Desc) {
	if item.graphics {
		graphics = item.desc
		graphics.fragment_constants += constants
		return
	}
	return {}, {shader = &r.shader_codes[item.shaders[0]], constants = item.constants + constants, name = item.name}
}

// The pipelines of a renderer and their variants.
@(private)
pipelines_destroy :: proc(r: ^Renderer) {
	for p in r.pipelines {if p != 0 {rhi.pipeline_destroy(r.device, p)}}
	for v in r.variants[:r.variant_count] {if v.pipeline != 0 {rhi.pipeline_destroy(r.device, v.pipeline)}}
	r.pipelines, r.variant_count, r.pipeline_problem = {}, 0, ""
	r.features_ready, r.features_tried = {}, {}
}

@(private)
pipeline_possible :: proc(info: ^rhi.Device_Info, item: Pipeline_Make) -> bool {return !item.clip || info.features.clip_distance}

// Makes the pipelines of r that it lacks and the device can, the costliest
// first: the driver compiles each one for up to minutes. The variants of the
// stages that only spare work are left for the frames that ask for them
// (pipeline_of).
// programs: those of the stages of every Surface program of the shaders too
// (programs_listed), so no frame draws a program as its row while they are
// made. A transaction that may allocate. Once r.reload_stop is set, from any
// thread, none more is made. They are made on threads of their own, as many at
// once as cores and memory allow (Pipeline_Memory), while the calling one
// reports with progress how many are (Renderer_Desc.on_pipelines), after the
// pipeline of the screen UI, made first so it can draw
// (renderer_startup_frame). False when one the renderer needs is not there.
// Those of the features left for later are not made (pipeline_later); feature:
// those of that one alone. started: how many it was to make.
@(private)
create_pipelines :: proc(r: ^Renderer, programs := false, progress: proc(user: rawptr, made, total: int) = nil, progress_user: rawptr = nil, feature: Maybe(Render_Feature) = nil, started: ^int = nil) -> bool {
	list: Pipeline_List
	pipelines_list(r, &list)
	info := rhi.device_info(r.device)
	// The items it makes: of the feature, or every one not left for later.
	for &item in list.items[:list.count] {
		of, optional := pipeline_feature(item.id)
		if pipeline_later(r, item.id) || feature != nil && (!optional || of != feature.?) {item.target = nil}
	}
	if progress != nil && r.pipelines[.Ui] == 0 {
		for item in list.items[:list.count] {
			if item.target != &r.pipelines[.Ui] {continue}
			graphics, compute := pipeline_desc(r, item)
			pipeline_make(r, item.target, graphics, compute, now = true)
		}
	}
	builds, no_builds := make([dynamic]Pipeline_Build, 0, list.count, r.allocator)
	if no_builds != nil {
		set_error(r, "pipelines: out of memory for their list")
		return false
	}
	defer delete(builds)
	for item in list.items[:list.count] {
		if item.target == nil || item.target^ != 0 || !pipeline_possible(info, item) {continue}
		graphics, compute := pipeline_desc(r, item)
		if _, error := append(&builds, Pipeline_Build{item.target, graphics, compute, pipeline_cost(graphics, compute)}); error != nil {
			set_error(r, "pipelines: out of memory for their list")
			return false
		}
	}
	if programs && !programs_listed(r, &list, &builds) {
		set_error(r, "pipelines: out of memory for the list of those of the programs")
		return false
	}
	if started != nil {started^ = len(builds)}
	slice.sort_by(builds[:], proc(a, b: Pipeline_Build) -> bool {return a.cost > b.cost})
	// Threads of their own, owned by this call: a reload makes them on a
	// thread that is not the owner of r.jobs. Each takes the costliest build
	// left once there is room for it (Pipeline_Memory); this one watches what
	// they take and reports.
	Work :: struct {
		r:      ^Renderer,
		builds: []Pipeline_Build,
		next:   int, // the build taken next (lock)
		made:   int, // atomic
		lock:   sync.Mutex,
		room:   sync.Cond, // a compile ended or what they take was sampled
		memory: Pipeline_Memory, // lock
		ended:  sync.Sema, // a thread ended
	}
	work := Work{r = r, builds = builds[:], memory = pipeline_memory_init(len(builds))}
	run :: proc(work: ^Work) {
		r := work.r
		sync.mutex_lock(&work.lock)
		for work.next < len(work.builds) && !(r.reload_stop != nil && sync.atomic_load(r.reload_stop)) {
			if !pipeline_memory_take(&work.memory, work.builds[work.next].cost) {
				sync.cond_wait_with_timeout(&work.room, &work.lock, PIPELINE_MEMORY_POLL)
				continue
			}
			build := work.builds[work.next]
			work.next += 1
			sync.mutex_unlock(&work.lock)
			started := time.tick_now()
			pipeline_make(r, build.target, build.graphics, build.compute, now = true)
			took := time.tick_since(started)
			sync.atomic_add(&work.made, 1)
			sync.mutex_lock(&work.lock)
			pipeline_memory_end(&work.memory, build.cost, took)
			sync.cond_broadcast(&work.room)
		}
		sync.mutex_unlock(&work.lock)
		sync.sema_post(&work.ended, 1)
	}
	threads: [PIPELINE_THREADS_MAX]^thread.Thread
	count := 0
	for _ in 0 ..< (work.memory.cores if len(builds) > 0 else 0) {
		threads[count] = thread.create_and_start_with_poly_data(&work, run)
		if threads[count] == nil {break}
		count += 1
	}
	if count == 0 && len(builds) > 0 {run(&work)}
	for ended := 0; ended < count; {
		if sync.sema_wait_with_timeout(&work.ended, PIPELINE_PROGRESS_INTERVAL if progress != nil else PIPELINE_MEMORY_POLL) {
			ended += 1
			continue
		}
		sync.mutex_lock(&work.lock)
		pipeline_memory_watch(&work.memory)
		sync.cond_broadcast(&work.room)
		sync.mutex_unlock(&work.lock)
		if progress != nil {progress(progress_user, sync.atomic_load(&work.made), len(builds))}
	}
	for worker in threads[:count] {
		thread.join(worker)
		thread.destroy(worker)
	}
	for item in list.items[:list.count] {
		if !pipeline_possible(info, item) || item.target == nil || item.target^ != 0 {continue}
		set_error(r, "pipeline %s: %s", pipeline_name(item), rhi.device_error(r.device))
		return false
	}
	return true
}

// Bytes of the code of the shaders of a pipeline: the driver takes longer with more.
@(private)
pipeline_cost :: proc(graphics: rhi.Graphics_Pipeline_Desc, compute: rhi.Compute_Pipeline_Desc) -> (cost: int) {
	if compute.shader != nil {return len(rhi.shader_code_bytes(compute.shader^))}
	if graphics.vertex != nil {cost += len(rhi.shader_code_bytes(graphics.vertex^))}
	if graphics.fragment != nil {cost += len(rhi.shader_code_bytes(graphics.fragment^))}
	return
}

// Threads that make the pipelines of a renderer at most, with the one that asks.
@(private)
PIPELINE_THREADS_MAX :: 16

// How often create_pipelines reports to Renderer_Desc.on_pipelines: a frame.
@(private)
PIPELINE_PROGRESS_INTERVAL :: 16 * time.Millisecond

@(private)
pipeline_name :: proc(item: Pipeline_Make) -> string {
	return item.desc.name if item.graphics else item.name
}

// The name of a pipeline a frame needs that the device can make and r lacks;
// "" when it has them all.
@(private)
pipeline_missing :: proc(r: ^Renderer) -> string {
	list: Pipeline_List
	pipelines_list(r, &list)
	info := rhi.device_info(r.device)
	for item in list.items[:list.count] {
		if !pipeline_later(r, item.id) && pipeline_possible(info, item) && item.target^ == 0 {return pipeline_name(item)}
	}
	return ""
}

// The feature a stage is of; optional false for one every frame may run.
@(private)
pipeline_feature :: proc "contextless" (id: Pipeline_Id) -> (feature: Render_Feature, optional: bool) {
	if pipeline_uses_clip_distance(id) {return .Nested, true}
	#partial switch id {
	case .Thumbnail, .Thumbnail_Values, .Preview_Backdrop:                                                                       return .Previews, true
	case .Decal, .Decal_Emissive, .Decal_Filtered, .Decal_Multiply, .Decal_Multiply_Emissive, .Decal_Multiply_Filtered: return .Decals, true
	case .Distortion:                                                                                                             return .Distortion, true
	}
	return {}, false
}

// Whether the pipelines of a stage wait for a frame that needs them: those
// of a feature left for later, those of the nested views where the shaders
// in use have none, and those of distortion until a frame distorts.
@(private)
pipeline_later :: proc(r: ^Renderer, id: Pipeline_Id) -> bool {
	if r.ui_only {return !pipeline_ui(id)}
	feature, optional := pipeline_feature(id)
	return optional && (feature in r.later || feature == .Nested && !r.frame_layout.nested || feature == .Distortion && .Distortion not_in r.features_tried)
}

// The stages a frame of a renderer of UI alone runs (Renderer_Desc.ui_only):
// the copy that clears the window and the screen layers. Blit is made when
// the frame first presents (ensure_blit_pipeline).
@(private)
pipeline_ui :: proc "contextless" (id: Pipeline_Id) -> bool {
	#partial switch id {case .Postprocess_Copy, .Ui, .Ui_Composite, .Ui_Blur: return true}
	return false
}

// Whether a feature can draw: the shaders in use have it and the device made
// the pipelines it cannot go without, else r.error says which it refused.
// The first time a frame or a call needs it after the pipelines were made,
// it makes those it lacks, with those of the stages of every Surface program
// for it: the pipelines of a feature left for later (Renderer_Desc.later),
// for which that frame waits for the driver. A transaction that may allocate
// then; afterwards it only reads.
renderer_feature :: proc(r: ^Renderer, feature: Render_Feature) -> bool {
	if r.ui_only {return false}
	if feature == .Nested && !r.frame_layout.nested {return false}
	if feature in r.features_ready {return true}
	if feature in r.features_tried {return false}
	r.features_tried += {feature}
	r.later -= {feature}
	create_pipelines(r, programs = true, feature = feature)
	list := new(Pipeline_List, context.temp_allocator)
	pipelines_list(r, list)
	info := rhi.device_info(r.device)
	for item in list.items[:list.count] {
		of, optional := pipeline_feature(item.id)
		if !optional || of != feature || !pipeline_possible(info, item) {continue}
		if item.target == nil || item.target^ == 0 {return false}
	}
	r.features_ready += {feature}
	return true
}

// The pipelines renderer_init made, those of the stages of programs included:
// fewer with Renderer_Desc.later.
renderer_pipelines_started :: proc(r: ^Renderer) -> int {return r.pipelines_started}

// The stages of r that none of the pipelines its frames run now is made of:
// those of pipelines the device does not make. A generation that changes only
// these leaves the image as it is.
renderer_shaders_idle :: proc(r: ^Renderer) -> (idle: [Shader_Id]bool) {
	list: Pipeline_List
	pipelines_list(r, &list)
	busy: [Shader_Id]bool
	for item in list.items[:list.count] {
		for id in item.shaders {
			if item.target^ != 0 {busy[id] = true} else {idle[id] = true}
		}
	}
	for id in Shader_Id {idle[id] &&= !busy[id]}
	return
}

// These need a device that clips by a plane a vertex shader writes.
@(private)
pipeline_uses_clip_distance :: proc "contextless" (id: Pipeline_Id) -> bool {
	return id >= .Nested_Visibility && id <= .Nested_Visibility_Posed_Tested_Both || id == .Resolve_Nested || id == .Nested_Prime
}

@(private)
ensure_blit_pipeline :: proc(r: ^Renderer, format: rhi.Format) -> bool {
	if r.pipelines[.Blit] != 0 && r.blit_format == format {return true}
	if r.pipelines[.Blit] != 0 {rhi.pipeline_destroy(r.device, r.pipelines[.Blit])}
	r.pipelines[.Blit] = rhi.pipeline_create_graphics(r.device, {
		vertex = &r.shader_codes[.Fullscreen_Vert], fragment = &r.shader_codes[.Blit_Frag],
		color_formats = {0 = format}, color_count = 1, name = "present blit",
	})
	r.blit_format = format
	return r.pipelines[.Blit] != 0
}

