package mirai_render

import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"

@(private)
Visibility_Lists :: struct {
	visible: u64, // where the camera lists its clusters, bytes into the visible list (visible_region)
	moved:   rhi.Buffer,
}

@(private)
VISIBILITY_BIN_CAPACITY :: POINTS_PROGRAM_CAPACITY + 2
// visible_program_word keeps the class of the layers over the program id.
#assert(POINTS_PROGRAM_CAPACITY <= 1 << 10)

// What of the local lights the pixels of a tile take while shadowed ones are
// in view (vis_bin.comp): none, each that reaches them by itself, or the walk
// of the tree, which bounds a cell with more than VISIBILITY_LIGHTS_FEW.
@(private)
Visibility_Lights :: enum u32 {None, Each, Walked}

@(private, rodata)
VISIBILITY_LIGHT_CONSTANTS := [Visibility_Lights]rhi.Shader_Constants{
	.None = {VIS_SHADE_COMP_DIRECTIONAL}, .Each = {VIS_SHADE_COMP_LISTED}, .Walked = {},
}
@(private)
VISIBILITY_LIGHTS_FEW :: abi.LIGHT_LIST_WORDS - 1 // DIRECT_FEW of light_weight.slang

@(private)
Visibility_Shading :: struct {
	list, args: rhi.Buffer, // list: the pixels of the bins, then the projected decals of the view (Projected_View)
	tiles: rhi.Buffer, // the bin of each 8x8 tile and the list of the mixed ones (vis_bin.comp)
	stages: Program_Computes,
	moved: [NESTED_VIEW_CAPACITY]rhi.Buffer, // what the vertex hook gave the clusters of each nested view
}

@(private)
visibility_buffer :: proc(r: ^Renderer, dst: ^rhi.Buffer, size: u64, name: string, indirect := false) -> bool {
	if dst^ != 0 && rhi.buffer_size(r.device, dst^) >= size {return true}
	usage := rhi.Buffer_Usage{.Storage, .Indirect} if indirect else {.Storage}
	next := rhi.buffer_create(r.device, {size = size, usage = usage, name = name})
	if next == 0 {set_error(r, "%s: %s", name, rhi.device_error(r.device)); return false}
	if dst^ != 0 {rhi.buffer_destroy(r.device, dst^)}
	dst^ = next
	return true
}

// Specializations are shared with the pipeline key catalog. The general program
// shades its bin while a cheaper version with the same result is compiling.
@(private)
visibility_specialized :: proc(r: ^Renderer, id: u32, flags: rhi.Shader_Constants) -> rhi.Pipeline {
	generic := r.visibility_shading.stages.pipelines[id]
	if flags == {} || generic == 0 {return generic}
	target := pipeline_slot(r, .Vis_Shade, .Any, flags)
	if target == nil {return generic}
	entry, found := program_graphics_entry(r, target, id)
	if entry == nil {return generic}
	if !found {
		code := r.visibility_shading.stages.codes[id]
		entry^ = {target = target, program = id, code = code}
		desc := rhi.Compute_Pipeline_Desc{shader = code, constants = flags, name = code.name}
		decals := VIS_SHADE_COMP_DECALS in flags
		if !pipeline_make(r, &entry.pipeline, compute = desc, spare = !decals, now = decals) {entry^ = {}}
	}
	return entry.pipeline if entry.pipeline != 0 else generic
}

@(private)
visibility_plan :: proc(p: ^Pass) {
	r := p.r
	uses := p.plan.custom_uses + r.node_uses
	if p.inspection.record != nil {
		for use in p.inspection.uses[:clamp(p.inspection.use_count, 0, RENDER_USE_CAPACITY)] {
			uses += {use.resource}
		}
	}
	p.motion = .Motion in uses ||
	           r.settings.taa && .Resolve in p.plan.stages || p.inspection.mode == .Motion
	p.export_normal = .Normal in uses || postprocess_reads_normal(p) ||
	                  debug_view_pass_needed(p.inspection.mode)
	s := &r.scene
	if s.active_opaque_count == 0 {return}
	for program in renderer_programs(r) {
		if program.domain != .Surface || !program_bit_has(&s.active_opaque_programs, program.id) {continue}
		program_compute(r, &r.visibility_shading.stages, program, "vis_shade")
	}
}

// Whether visibility_modes may bin the view: past one row shader, or with
// local lights that split its tiles.
@(private)
visibility_binned :: proc(p: ^Pass) -> bool {
	return p.r.scene.active_opaque_count != 0 || nested_requested(p.r) || .Layers in p.surface_needs ||
	       direct_local_points_needed(p.r, p) || visibility_lights_crowded(p.r.scene.light_tree[:])
}

@(private)
visibility_tiles :: proc "contextless" (width, height: u32) -> u32 {return groups(width, 8) * groups(height, 8)}

@(private)
visibility_shade_prepare :: proc(p: ^Pass) -> bool {
	r, t := p.r, p.t
	binned := visibility_binned(p)
	capacity :: VISIBILITY_BIN_CAPACITY * len(Visibility_Lights)
	work := &r.visibility_shading
	pixels := u64(t.full_width) * u64(t.full_height)
	tiles := u64(visibility_tiles(t.full_width, t.full_height))
	words := pixels + capacity * 5 if binned else 0
	words += projected_words(&p.projected, words)
	if binned && !(visibility_buffer(r, &work.args, (1 + capacity * 3) * 3 * size_of(u32), "visibility dispatches", true) &&
	   visibility_buffer(r, &work.tiles, (1 + tiles * 2) * size_of(u32), "visibility tiles")) {return false}
	return words == 0 || visibility_buffer(r, &work.list, words * size_of(u32), "visibility by program")
}

@(private)
visibility_bins :: proc(p: ^Pass, modes: ^Visibility_Modes, view: u32, moved, scatter: bool) {
	r, cmd, t := p.r, p.cmd, p.t
	s, w := &r.scene, &r.visibility_shading
	rhi.cmd_timestamp(cmd, "surface bins")
	details, detailed := r.dummy_buffer, false
	if modes.ready != {} && view == 0 {details, detailed = program_details(r, cmd)}
	total := modes.count * modes.classes
	// The counts of both histograms, then that of the mixed tiles.
	rhi.cmd_fill_buffer(cmd, w.list, 0, (u64(total) * 2 + 1) * size_of(u32), 0)
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Vis_Bin])
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, details if detailed else r.dummy_buffer)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.opaque_depth)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, w.list)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS6, w.args)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS7, s.cull_state_buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS9, w.tiles)
	split := modes.classes > 1
	sampled := p.direct_points && (direct_local_points_needed(r, p) || view != 0)
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, texture_or_dummy(r, t.direct_points) if split && sampled else r.dummy_texture)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS8, or_dummy(r, s.light_grid_buffer) if split && sampled else r.dummy_buffer)
	rhi.cmd_bind_texture(cmd, SLOT_LIGHT_LISTS, light_grid_lists(r))
	rhi.cmd_bind_texture(cmd, SLOT_TLAS_REFS, t.subsurface[0] if scatter else r.dummy_scatter)
	Params :: struct {
		ready: [POINTS_PROGRAM_WORDS]u64,
		detailed, programs, mode, capacity, view, rows, check_ready, bins: u32,
		classes, scale, scatter, sampled: u32,
	}
	params := Params{
		ready = modes.ready,
		check_ready = u32(s.active_opaque_count == 0 || modes.ready != s.active_opaque_programs),
		detailed = u32(detailed), programs = total, bins = modes.count, rows = modes.programs,
		classes = modes.classes, scale = transient_scale(r), scatter = u32(scatter),
		sampled = u32(sampled), capacity = visibility_moved_capacity(p) if moved else 0, view = view,
	}
	Mode :: enum u32 {Count, Place, Tiles, Mixed}
	for mode in Mode {
		params.mode = u32(mode)
		set_params(cmd, &params)
		switch mode {
		case .Count: rhi.cmd_dispatch(cmd, groups(t.width, 8), groups(t.height, 8))
		case .Place: rhi.cmd_dispatch(cmd, 1)
		case .Tiles: rhi.cmd_dispatch(cmd, groups(t.width, 64), groups(t.height, 64))
		case .Mixed: rhi.cmd_dispatch_indirect(cmd, w.args, 0)
		}
	}
}

// gbuffer_position_stride stores the previous position with motion enabled.
@(private)
visibility_moved_capacity :: proc(p: ^Pass) -> u32 {
	return MOVED_POSITION_WORDS / 6 if p.motion else MOVED_POSITION_WORDS / 3
}

// A normal-only dispatch serves readers before Composite without lighting the view twice.
@(private)
Visibility_Output :: enum u32 {Color, Color_Normal, Normal_Roughness, Normal_Flags}

@(private)
visibility_parameters :: proc(p: ^Pass, id, bin, programs, view: u32, output: Visibility_Output) {
	r, t := p.r, p.t
	Params :: struct {
		program, quiet, count, scale: u32,
		sampled, gathered, contact, samples: u32,
		sun_radius: f32,
		scatter, direct, meter: u32,
		output, marks, decals, view: u32,
		projected_rows, projected_lists, projected_low, projected_size: u32,
	}
	feedback := id if id < r.points.programs else 0
	values := Params{
		program = bin, quiet = u32(!textures_feedback_turn(r, feedback)), count = programs,
		scale = transient_scale(r), sampled = u32(p.direct_points),
		gathered = u32(p.gathered), contact = u32(r.settings.contact_shadows),
		samples = clamp(r.settings.direct_samples, 1, DIRECT_SAMPLES_MAX),
		sun_radius = r.settings.sun_radius,
		scatter = u32(.Subsurface in p.surface_needs), direct = 2 if .Direct not_in p.plan.stages else u32(t.direct != 0),
		meter = u32(exposure_of_camera(r, p.camera).mode == .Auto),
		decals = decal_count(p, view), view = view,
		output = u32(output), marks = u32(t.direct_marks != 0),
	}
	if v := &p.projected; v.count > 0 && view == 0 {
		values.projected_rows, values.projected_lists = v.first, projected_lists(v)
		values.projected_low, values.projected_size = v.low.x | v.low.y << 16, v.size.x | v.size.y << 16
	}
	set_params(p.cmd, &values)
}

@(private)
decal_count :: proc(p: ^Pass, view: u32) -> u32 {
	return 1 + u32(p.decal_emission) if p.decals && view == 0 else 0
}

@(private)
Visibility_Modes :: struct {
	programs: u32, // First appended row bin, after the sky and Surface program ids.
	count: u32, // Bins of each class, or zero for a direct dispatch.
	classes: u32, // Of Visibility_Lights the tiles split into, or one for all.
	ready: [POINTS_PROGRAM_WORDS]u64,
	layers: [VISIBILITY_BIN_CAPACITY]asset.Material_Layers,
	common: rhi.Shader_Constants,
	sampled, unsampled: rhi.Shader_Constants, // Without a split: of any view, and of the main one when no point holds local light.
	lit: bool, // The view needs no debug outputs.
}

// Opaque instances outside the writer lists have only unlayered rows.
@(private)
visibility_plain_rows :: proc(s: ^Scene_State) -> bool {
	outside := len(s.instances) - s.hidden_count - len(s.writers)
	if outside > len(s.translucent) {return true}
	if outside > 0 {
		for &inst, i in s.instances {
			if s.instance_lists[i][.Writers] == 0 &&
			   inst.meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_BLENDED) == 0 {return true}
		}
	}
	b := &s.batch
	if len(b.rows) > len(b.writers) {
		for index, i in b.drawn {
			flags := b.rows[i].meta.w
			if b.records[index].needs == {} && flags & INSTANCE_FLAG_BLENDED == 0 &&
			   flags >> INSTANCE_LAYERS_SHIFT != 0 {return true}
		}
	}
	return false
}

// Resolve the same slots and overrides as instance_alpha. Each GPU row
// already includes the program's declared layers, even while it compiles.
@(private)
visibility_layers :: proc(p: ^Pass, modes: ^Visibility_Modes) {
	r, s := p.r, &p.r.scene
	modes.programs = max(1, r.points.programs)
	if s.active_opaque_count != 0 || p.nested_count != 0 {modes.count = modes.programs}
	fading: [POINTS_PROGRAM_WORDS]u64
	if s.active_opaque_count != 0 {
		for &program in renderer_programs(r) {
			id := program.id
			if program.domain != .Surface || !program_bit_has(&s.active_opaque_programs, id) {continue}
			if r.visibility_shading.stages.pipelines[id] == 0 {continue}
			program_bit_set(&modes.ready, id)
			if program.detail > 0 {program_bit_set(&fading, id)}
			modes.layers[id] += program.layers
		}
	}
	if .Layers not_in p.surface_needs {return}
	collect :: proc(
		s: ^Scene_State, modes: ^Visibility_Modes, inst: ^Gpu_Instance,
		fading: ^[POINTS_PROGRAM_WORDS]u64,
	) -> (plain: bool) {
		mesh := &s.meshes[inst.meta.x & INSTANCE_MESH_MASK]
		palette := instance_slots(s, inst.material_values)
		for packed in s.indices[mesh.slot_word:][:mesh.slot_count] {
			row := instance_row(packed, inst.meta.y, palette)
			if int(row) >= len(s.materials) {continue}
			m := instance_material(s, inst.material_values, row)
			if alpha_apart(m.alpha_mode) {continue}
			layers := transmute(asset.Material_Layers)m.layers - {.Unlit}
			id := m.program_id
			if id < modes.programs && program_bit_has(&modes.ready, id) {
				modes.layers[id] += layers
				if !program_bit_has(fading, id) {continue}
			}
			if layers == {} {plain = true; continue}
			full := layers - {.Coat, .Stylized} != {}
			modes.layers[modes.programs + u32(full)] += layers
		}
		return
	}
	plain := modes.count != 0 // The sky already needs bin zero when binning.
	for w in s.writers {
		if !plain || .Layers in w.needs {
			plain = collect(s, modes, &s.instances[w.instance], &fading) || plain
		}
	}
	for w in s.batch.writers {
		if !plain || .Layers in w.needs {
			plain = collect(s, modes, &s.batch.rows[w.instance], &fading) || plain
		}
	}
	simple, full := modes.layers[modes.programs], modes.layers[modes.programs + 1]
	if !plain && (simple == {} || full == {}) && !visibility_plain_rows(s) {
		modes.layers[0] = simple + full
	} else if full != {} {
		modes.count = modes.programs + 2
	} else if simple != {} {
		modes.count = modes.programs + 1
	}
}

// Whether a cell can hold more lights than a pixel takes one by one: neither
// tree has as many otherwise.
@(private)
visibility_lights_crowded :: proc(nodes: []Gpu_Light_Node) -> bool {
	if len(nodes) == 0 {return false}
	held := max(nodes[0].flags, nodes[light_tree_shadowless(nodes)].flags) >> GPU_LIGHT_NODE_COUNT_SHIFT
	return held > VISIBILITY_LIGHTS_FEW
}

// lighting: the dispatch lights its pixels, after the points of the direct light.
@(private)
visibility_modes :: proc(p: ^Pass, lighting := true) -> (modes: Visibility_Modes) {
	r, s := p.r, &p.r.scene
	visibility_layers(p, &modes)
	modes.lit = p.frame.debug_view == 0 && (p.gathered || !p.use_gi) &&
	            p.frame.flags & FRAME_FLAG_GI_GIVEN == 0
	if p.frame.media.counts.x == 0 {modes.common += {VIS_SHADE_COMP_DRY}}
	if media_even(&p.frame.media) {modes.common += {VIS_SHADE_COMP_EVEN}}
	crowded := visibility_lights_crowded(s.light_tree[:])
	modes.sampled = VISIBILITY_LIGHT_CONSTANTS[.Walked if crowded else .Each]
	modes.classes = 1
	local := p.direct_points && direct_local_points_needed(r, p)
	// A mapped primary view can sample the sun independently of local lights.
	if !p.direct_points || !local && p.maps && p.camera.projection == .Perspective {
		if !lights_listed(p.frame) {
			modes.unsampled = {VIS_SHADE_COMP_DIRECTIONAL}
		} else if compact_lights(&p.frame, len(s.lights), &s.light_grid) {
			modes.unsampled = {VIS_SHADE_COMP_DIRECTIONAL, VIS_SHADE_COMP_LISTED}
		} else if !crowded {
			modes.unsampled = {VIS_SHADE_COMP_LISTED}
		} else if lighting && p.frame.debug_view == 0 {
			// Over 64 shadowless lamps still list per cell unless one overflows:
			// split tiles so normal cells stay stackless (Each) and dark tiles skip local lights.
			modes.classes = len(Visibility_Lights)
			modes.count = max(modes.count, modes.programs)
		}
	} else if local && lighting && p.frame.debug_view == 0 && (crowded || p.frame.dynamic_lights.x == 0) {
		// The lights of the GPU may reach any tile: with them a split only spares the walk.
		// Every class, or those before Walked.
		modes.classes = len(Visibility_Lights) if crowded else u32(Visibility_Lights.Walked)
		modes.count = max(modes.count, modes.programs)
	}
	return
}

@(private)
visibility_flags :: proc(
	p: ^Pass, modes: ^Visibility_Modes, id, view: u32, lights := Visibility_Lights.None,
) -> (flags: rhi.Shader_Constants) {
	layers := modes.layers[id] - {.Unlit}
	flags = modes.common
	// The bins mark what does not scatter (visibility_bins). A view without
	// them has one shader, which marks it.
	if modes.lit && (.Subsurface not_in p.surface_needs || modes.count != 0 && .Subsurface not_in layers) {
		flags += {VIS_SHADE_COMP_LIT}
	}
	if decal_count(p, view) != 0 || p.projected.count > 0 && view == 0 {flags += {VIS_SHADE_COMP_DECALS}}
	if modes.classes > 1 {
		flags += VISIBILITY_LIGHT_CONSTANTS[lights]
	} else if modes.unsampled != {} {
		flags += modes.unsampled
	} else {
		flags += modes.sampled
	}
	// Directional and compact bins already exclude shapes,
	// so their last light bit can specialize away sun shadows instead.
	if VIS_SHADE_COMP_DIRECTIONAL in flags {
		if !sun_maps_needed(p.r) {flags += {VIS_SHADE_COMP_UNSHADOWED}}
	} else if !p.r.scene.light_grid.shaped && !p.r.frame_layout.light_hooks {
		flags += {VIS_SHADE_COMP_UNSHADOWED}
	}
	if layers == {} {flags += {VIS_SHADE_COMP_UNLAYERED}}
	// Row shaders restrict layers. Surface programs restrict vertex and row inputs.
	if id == 0 || id >= modes.programs {
		if layers != {} && layers - {.Coat, .Stylized} == {} {flags += {VIS_SHADE_COMP_SIMPLE}}
	} else if VIS_SHADE_COMP_DECALS not_in flags &&
	          !program_bit_has(&p.r.scene.full_input_programs, id) &&
	          (p.r.scene.visible_moved == 0 || p.nested_count == 0) {
		flags += {VIS_SHADE_COMP_SIMPLE}
	}
	return
}

@(private)
visibility_shade :: proc(p: ^Pass, mode := Visibility_Output.Color) {
	r, s := p.r, &p.r.scene
	defer bind_scene_table(p)
	output := Visibility_Output.Color_Normal if mode == .Color && p.export_normal else mode
	lighting := output == .Color || output == .Color_Normal
	modes := visibility_modes(p, lighting)
	visibility_camera(p, 0, {0, s.visible_moved}, &modes, output)
	for constants, i in p.nested_constants[:p.nested_count] {
		if p.maps && lighting {nested_maps(p, i)}
		rhi.cmd_bind_transient(p.cmd, SLOT_FRAME, constants)
		visibility_camera(p, u32(i + 1), {visible_region(s, i), r.visibility_shading.moved[i]}, &modes, output)
	}
}

// The pass of a view as one of its nested views records it.
@(private)
nested_pass :: proc(p: ^Pass, at: int) -> ^Pass {
	camera := new_clone(p^, context.temp_allocator)
	camera.nested_camera, camera.frame, camera.constants = u32(at + 1), p.nested_frames[at], p.nested_constants[at]
	camera.unjittered, camera.translucent = camera.frame.view_proj_unjittered, nil
	to, c := p.nested[at].to_world, &camera.camera
	c.position, c.forward, c.up = point_carried(to, c.position), vector_carried(to, c.forward), vector_carried(to, c.up)
	c.clip_plane = camera.frame.clip_plane
	return camera
}

// The maps of the sun of a nested view, over those of the one before.
@(private)
nested_maps :: proc(p: ^Pass, at: int) {
	r, cmd := p.r, p.cmd
	camera := nested_pass(p, at)
	rhi.cmd_bind_transient(cmd, SLOT_FRAME, camera.constants)
	rhi.cmd_fill_buffer(cmd, r.stats_buffer, u64(offset_of(Gpu_Cull_Stats, shadow)), size_of(Shadow_Stats), 0)
	if !shadow_atlas_pass(camera) {
		if r.error == "" {set_error(r, "missing sun shadow atlas for a nested view")}
		(^Gpu_Frame)(camera.constants.ptr).sun_maps = {}
	}
	cull_stats_fold(r, cmd, .Nested_Maps)
}

@(private)
visible_bind :: proc(r: ^Renderer, cmd: ^rhi.Command_List, lists: Visibility_Lists) {
	visible := r.scene.visible_buffer
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, or_dummy(r, visible), lists.visible if visible != 0 else 0)
}

@(private)
visibility_camera :: proc(p: ^Pass, view: u32, lists: Visibility_Lists, modes: ^Visibility_Modes, output: Visibility_Output) {
	r, cmd, t := p.r, p.cmd, p.t
	w := &r.visibility_shading
	count := modes.count
	binned := count != 0
	moved := view == 0 && lists.moved != 0
	lighting := output == .Color || output == .Color_Normal
	if binned {
		visible_bind(r, cmd, lists)
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.visibility)
		visibility_bins(p, modes, view, moved, lighting && modes.lit && .Subsurface in p.surface_needs)
	}
	rhi.cmd_timestamp(cmd, "visibility lighting" if lighting else "visibility normals")
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.direct_marks if lighting && t.direct_marks != 0 else r.dummy_marks)
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.display if lighting else r.dummy_output)
	rhi.cmd_bind_texture(cmd, SLOT_PASS6, t.opaque_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, texture_or_dummy(r, t.direct_points) if lighting && p.direct_points else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, (t.shadow_atlas.depth if view == 0 else texture_or_dummy(r, t.nested_shadows)) if p.maps else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_TLAS_REFS, t.subsurface[0] if lighting && .Subsurface in p.surface_needs else r.dummy_scatter)
	rhi.cmd_bind_texture(cmd, SLOT_LIGHT_LISTS, light_grid_lists(r))
	rhi.cmd_bind_texture(cmd, SLOT_DIRECT_BLOCKERS, texture_or_dummy(r, p.gi) if lighting else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_GLASS_DEPTH, t.contact_back if lighting && p.gathered && .Contact_Layers in p.surface_needs else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_BLAS_TRIANGLES, t.direct if lighting && t.direct != 0 else r.dummy_direct)
	run :: proc(p: ^Pass, modes: ^Visibility_Modes, pipeline: rhi.Pipeline, id, view: u32, output: Visibility_Output, lights: Visibility_Lights, table: u32 = 0) {
		bin, total := id + u32(lights) * modes.count, modes.count * modes.classes
		rhi.cmd_bind_pipeline(p.cmd, pipeline)
		visibility_parameters(p, id, bin, total, view, output)
		if total == 0 {
			rhi.cmd_dispatch(p.cmd, groups(p.t.width, 8), groups(p.t.height, 8))
		} else {
			rhi.cmd_dispatch_indirect(p.cmd, p.r.visibility_shading.args, u64(1 + table * total + bin) * 3 * size_of(u32))
		}
	}
	visible_bind(r, cmd, lists)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.visibility)
	rhi.cmd_bind_texture(cmd, SLOT_BLAS_NODES, t.normal if p.export_normal else r.dummy_uint)
	rhi.cmd_bind_texture(cmd, SLOT_MOTION, t.motion if lighting && p.motion else r.dummy_motion)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, w.list if binned || p.projected.count > 0 else r.dummy_buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, or_dummy(r, lists.moved))
	rhi.cmd_bind_texture(cmd, SLOT_PASS9, t.decals if p.decals && view == 0 else r.dummy_decals)
	textures_feedback_bind(r, cmd)
	rows :: proc(p: ^Pass, modes: ^Visibility_Modes, id, view: u32, output: Visibility_Output, lights := Visibility_Lights.None) {
		flags := visibility_flags(p, modes, id, view, lights)
		pipe := pipeline_of(p.r, .Vis_Shade, flags, flags - {VIS_SHADE_COMP_DECALS})^
		run(p, modes, pipe, id, view, output, lights)
	}
	if !binned {rows(p, modes, 0, view, output); return}
	// Each dispatch owns disjoint pixels and updates feedback with atomics.
	rhi.cmd_independent_dispatches(cmd, true)
	defer rhi.cmd_independent_dispatches(cmd, false)
	for class in 0 ..< modes.classes {
		lights := Visibility_Lights(class)
		rows(p, modes, 0, view, output, lights)
		for id in modes.programs ..< count {
			if modes.layers[id] != {} {rows(p, modes, id, view, output, lights)}
		}
		if modes.ready == {} {continue}
		for program in renderer_programs(r) {
			pid := program.id
			if program.domain != .Surface || pid >= modes.programs ||
			   !program_bit_has(&modes.ready, pid) {continue}
			flags := visibility_flags(p, modes, pid, view, lights)
			pipe := visibility_specialized(r, pid, flags)
			if moved && VIS_SHADE_COMP_SIMPLE in flags && pipe != w.stages.pipelines[pid] {
				full := visibility_specialized(r, pid, flags - {VIS_SHADE_COMP_SIMPLE})
				run(p, modes, pipe, pid, view, output, lights, 1)
				run(p, modes, full, pid, view, output, lights, 2)
			} else {
				run(p, modes, pipe, pid, view, output, lights)
			}
		}
	}
}
