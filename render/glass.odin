package mirai_render

import "core:math"
import "core:math/linalg"
import "core:slice"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"
import mm "mirai:std/math"

GLASS_LAYERS_MAX :: 2

Glass_Layer :: struct {
	albedo:   rhi.Texture, // rgb base color, a metallic
	normal:   rhi.Texture, // xyz shading normal, a roughness
	emission: rhi.Texture, // rgb emission, a alpha
	ids:      rhi.Texture, // material row, instance
	depth:    rhi.Texture, // linear view depth; 0 where the layer is empty
	surface:  rhi.Texture, // evaluated F0 RGB and F90
	layers:   rhi.Texture, // the layers of the material (gbuffer_layers_pack), while a blended instance has them
}

@(private)
glass_layer_count :: proc "contextless" (r: ^Renderer) -> int {return int(clamp(r.settings.glass_layers, 1, GLASS_LAYERS_MAX))}

@(private)
ensure_glass_targets :: proc(r: ^Renderer, t: ^Targets) -> bool {
	present, layered := false, false
	for entry in r.scene.translucent {
		present ||= entry.glass
		layered ||= entry.layered
	}
	if !present {return true}
	attachment := rhi.Texture_Usage{.Color_Target, .Sampled}
	for &layer in t.glass[:glass_layer_count(r)] {
		if !target(r, nil, &layer.albedo, t.width, t.height, .RGBA8_Srgb, attachment, "glass albedo") ||
		   !target(r, nil, &layer.normal, t.width, t.height, .RGBA16_Float, attachment, "glass normal") ||
		   !target(r, nil, &layer.emission, t.width, t.height, .RGBA16_Float, attachment, "glass emission") ||
		   !target(r, nil, &layer.ids, t.width, t.height, .RG32_Uint, attachment, "glass ids") ||
		   !target(r, nil, &layer.depth, t.width, t.height, .R32_Float, attachment, "glass depth") ||
		   !target(r, nil, &layer.surface, t.width, t.height, .RGBA8_Srgb, attachment, "glass surface") ||
		   layered && !target(r, nil, &layer.layers, t.width, t.height, .RGBA32_Uint, attachment, "glass material layers") {
			return false
		}
	}
	if !scene_copy_target(r, t) {return false}
	return target(r, nil, &t.glass_zbuffer, t.width, t.height, .D32_Float, {.Depth_Target}, "glass z")
}

// Every texture of the glass of a view, made or not, but scene_copy, which is of its frame.
@(private)
glass_textures :: proc(t: ^Targets) -> (all: [GLASS_LAYERS_MAX * 7 + 1]rhi.Texture) {
	for layer, i in t.glass {
		each := [7]rhi.Texture{layer.albedo, layer.normal, layer.emission, layer.ids, layer.depth, layer.surface, layer.layers}
		copy(all[i * 7:], each[:])
	}
	all[GLASS_LAYERS_MAX * 7] = t.glass_zbuffer
	return
}

@(private)
destroy_glass_targets :: proc(r: ^Renderer, t: ^Targets) {
	for tex in glass_textures(t) {if tex != 0 {rhi.texture_destroy(r.device, tex)}}
	t.glass, t.glass_zbuffer = {}, 0
	// The view that distorts keeps it.
	if t.scene_copy != 0 && t.distortion == 0 {
		shared_target_release(r, t.scene_copy)
		t.scene_copy = 0
	}
}

// Metres above the sheet where a ray can still start below it at the near plane.
GLASS_MEDIUM_NEAR :: f32(0.25)

// Pick the innermost solid by its volume down to the camera. A surface
// open below can lie entirely outside the frustum while its medium still
// surrounds the eye. Only an explicit top for this eye can establish that.
@(private)
glass_medium :: proc(p: ^Pass, entry: ^Translucent, box: mm.Aabb, camera: Vec3,
                     visible: bool, smallest: ^f32) {
	r := p.r
	lo, hi := box.min, box.max
	surface := hi.y
	cuts: Solid_Cuts
	key := r.scene.instance_keys[entry.instance]
	matched, dry := false, false
	for &given in r.solid_tops[:r.solid_top_count] {
		if given.object != key.object || given.owner != key.owner {continue}
		eye := origin_point(given.eye, r.origin)
		gap := linalg.abs(eye - camera)
		if max(gap.x, gap.y, gap.z) > SOLID_TOP_EYE {continue}
		surface = min(origin_point({given.eye.x, given.top, given.eye.z}, r.origin).y, hi.y)
		matched = true
		cuts.count, dry = 0, false
		for rows in given.cuts.boxes[:given.cuts.count] {
			local := origin_from_world(rows, r.origin)
			inside := true
			for row in local {inside &&= abs(linalg.dot(row.xyz, camera) + row.w) <= 0.5}
			dry ||= inside
			cuts.boxes[cuts.count] = local
			cuts.count += 1
		}
	}
	cut_view := visible && cuts.count > 0
	if !cut_view && (camera.x < lo.x || camera.z < lo.z || camera.x > hi.x || camera.z > hi.z) {return}
	// A sheet can enclose the sea below it. A closed pane bounds its medium
	// on every side, including when tilted over the camera.
	inst := &r.scene.instances[entry.instance]
	mesh := &r.scene.meshes[inst.meta.x & INSTANCE_MESH_MASK]
	if mesh.flags & MESH_FLAG_CLOSED != 0 {
		for row, i in inst.world_inv {
			at := linalg.dot(row.xyz, camera) + row.w
			if at < mesh.bounds_min[i] || at > mesh.bounds_max[i] {return}
		}
	}
	if (!visible && !matched) || (!dry && !cut_view && camera.y > surface + GLASS_MEDIUM_NEAR) {return}
	size := hi - lo
	volume := size.x * size.z * max(surface - min(lo.y, camera.y), 0)
	if volume >= smallest^ {return}
	smallest^ = volume
	p.glass_medium, p.glass_medium_row = entry.instance + 1, entry.medium - 1
	p.glass_medium_top, p.glass_cuts = surface, cuts
}

// Partitions the scene list in place. Only the visible prefix is sorted and drawn.
@(private)
glass_visible :: proc(p: ^Pass, frame: ^Gpu_Frame) -> []Translucent {
	r := p.r
	s := &r.scene
	frustum := transmute(mm.Frustum)frame.frustum
	smallest := max(f32)
	count := 0
	for &entry, i in s.translucent {
		inst := &s.instances[entry.instance]
		flags := inst.meta.w
		layers := flags >> INSTANCE_LAYERS_SHIFT
		owner := frame.own & 0xff
		own := owner != 0 && flags & INSTANCE_FLAG_OWNED != 0 &&
		       (flags >> INSTANCE_OWNER_SHIFT) & 3 == owner - 1
		// A viewmodel, in no layer, is of the view whose list has it.
		box, listed := viewmodel_drawn(s, frame, entry.instance)
		if (inst.meta.x & INSTANCE_VIEWMODEL != 0 ? !listed : layers & frame.layers & LAYERS_ALL == 0 ||
		   own && (layers & (frame.layers >> 16) != 0 || frame.own >> 16 == 65535)) ||
		   instance_values_fade(s, inst.material_values) >= 1 {continue}
		visible := mm.frustum_overlaps_aabb(frustum, box)
		if entry.medium != 0 && (visible || r.solid_top_count > 0) {
			glass_medium(p, &entry, box, frame.camera_position.xyz, visible, &smallest)
		}
		if !visible {continue}
		offset := (box.min + box.max) * 0.5 - frame.camera_position.xyz
		entry.distance = linalg.dot(offset, offset)
		entry.box = box
		entry.mirrored = rows_mirrored(inst.world)
		s.translucent[count], s.translucent[i] = s.translucent[i], s.translucent[count]
		count += 1
	}
	visible := s.translucent[:count]
	// With the blended instances of the batches, in a list of the view.
	if s.batch.blended > 0 {
		clear(&s.batch.visible)
		append(&s.batch.visible, ..visible)
		batches_translucent(r, frame, &s.batch.visible)
		visible = s.batch.visible[:]
	}
	slice.sort_by(visible, proc(a, b: Translucent) -> bool {
		return a.distance > b.distance || a.distance == b.distance && a.instance < b.instance
	})
	return visible
}

@(private)
translucency_in_frustum :: proc(p: ^Pass, f: ^Gpu_Frame) {
	p.translucent = glass_visible(p, f)
	for &entry in p.translucent {
		p.local_blend_shadows ||= shadowed_lights_reach(p.r.scene.light_tree[:], transmute(mm.Frustum)f.frustum, &entry.box)
		p.draw_forward ||= entry.forward
		p.draw_glass ||= entry.glass
		p.glass_material_layers ||= entry.layered
		p.forward_material_layers ||= entry.forward_layered
		p.forward_additive ||= entry.additive
		p.glass_rough ||= entry.glass && !entry.glass_smooth
	}
	// Glass the device has no pipelines for is not drawn (renderer_feature says why).
	if (p.draw_glass || p.glass_medium != 0) && !renderer_feature(p.r, .Glass) {
		p.draw_glass, p.glass_rough, p.glass_medium = false, false, 0
	}
	translucent_before_glass(p, f)
}

// Tiles per side of the screen over which a view keeps the nearest glass.
GLASS_TILES :: 32

// Marks the blended instances of the view nearer than every glass in the tiles
// they cover: no layer is in front of them, so only the raster in front of the
// nearest layer has fragments of them to draw.
@(private = "file")
translucent_before_glass :: proc(p: ^Pass, f: ^Gpu_Frame) {
	if !p.draw_glass || !p.draw_forward {return}
	s := &p.r.scene
	eye, forward := f.camera_position.xyz, f.camera_forward.xyz
	margin := 2 / linalg.max(f.resolution, Vec2{1, 1})
	// The nearest and farthest view depth (fragment_depth) of a box and the tiles it covers.
	span :: proc(box: mm.Aabb, f: ^Gpu_Frame, eye, forward: Vec3, margin: Vec2) -> (near, far: f32, lo, hi: [2]int) {
		along := linalg.dot((box.min + box.max) * 0.5 - eye, forward)
		reach := linalg.dot((box.max - box.min) * 0.5, linalg.abs(forward))
		rect := projected_box(box, f.view_proj, eye)
		if !(rect.x <= rect.z && rect.y <= rect.w) {rect = {0, 0, 1, 1}}
		for axis in 0 ..< 2 {
			lo[axis] = clamp(int(math.floor((rect[axis] - margin[axis]) * GLASS_TILES)), 0, GLASS_TILES - 1)
			hi[axis] = clamp(int(math.floor((rect[axis + 2] + margin[axis]) * GLASS_TILES)), lo[axis], GLASS_TILES - 1)
		}
		return along - reach, along + reach, lo, hi
	}
	nearest: [GLASS_TILES * GLASS_TILES]f32
	if p.draw_glass && p.draw_forward {
		slice.fill(nearest[:], max(f32))
		for entry in p.translucent {
			if !entry.glass {continue}
			near, _, lo, hi := span(entry.box, f, eye, forward, margin)
			for y in lo.y ..= hi.y {
				for &tile in nearest[y * GLASS_TILES:][lo.x:hi.x + 1] {tile = min(tile, near)}
			}
		}
	}
	for &entry in p.translucent {
		entry.before = false
		if !p.draw_glass || !entry.forward {continue}
		_, far, lo, hi := span(entry.box, f, eye, forward, margin)
		entry.before = true
		rows: for y in lo.y ..= hi.y {
			for tile in nearest[y * GLASS_TILES:][lo.x:hi.x + 1] {
				if !(far < tile) {entry.before = false; break rows}
			}
		}
	}
}

// The indirect draw of each entry of p.translucent (translucent_draws.comp),
// once a frame of the view and outside a render pass: the levels of its mesh
// its cut can take, or none where the depth pyramid of this frame hides it.
@(private)
translucent_draws_record :: proc(p: ^Pass) -> bool {
	if p.translucent_drawn {return true}
	r, cmd, t := p.r, p.cmd, p.t
	s := &r.scene
	count := len(p.translucent)
	if count == 0 || count > s.translucent_draws_capacity {return false}
	instances := rhi.frame_alloc(r.device, u64(count) * size_of(u32), 16)
	if instances.ptr == nil {return false}
	for entry, k in p.translucent {([^]u32)(instances.ptr)[k] = entry.instance}
	// The cells of those split for shadowless lights, a thread each, in a pass after; skipped without shadowless lights.
	shadowless := lights_listed(p.frame)
	cells := pipeline_of(r, .Translucent_Draws, {TRANSLUCENT_DRAWS_COMP_CELLS})^ if shadowless else 0
	Params :: struct {count, hiz_levels, occlusion, cells, split, pad0, pad1, pad2: u32}
	params := Params{
		count = u32(count), hiz_levels = t.hiz_levels, occlusion = 1 if p.pyramid else 0,
		cells = u32(s.translucent_draws_capacity), split = 1 if cells != 0 else 0,
	}
	if cells != 0 {rhi.cmd_fill_buffer(cmd, s.translucent_cell_jobs, 0, size_of([2]u32), 0)}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Translucent_Draws])
	set_params(cmd, &params)
	rhi.cmd_bind_transient(cmd, SLOT_PASS0, instances)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.hiz[p.current] if p.pyramid else r.dummy_texture)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, s.translucent_draws)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, s.translucent_lists)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, s.translucent_entries)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS5, s.translucent_cell_jobs)
	rhi.cmd_dispatch(cmd, groups(u32(count), 64))
	if cells != 0 {
		rhi.cmd_bind_pipeline(cmd, cells)
		rhi.cmd_dispatch(cmd, groups(abi.TRANSLUCENT_CELLS, 64))
	}
	p.translucent_drawn = true
	return true
}

// Consecutive entries of p.translucent drawn with one pipeline and program,
// as one indirect draw of all of them.
@(private = "file")
Translucent_Run :: struct {
	pipeline: rhi.Pipeline,
	program, first, count: u32,
	cull: rhi.Cull_Mode,
}

// The commands of the pass a run records: pipeline, program, cull and draw.
@(private = "file")
RUN_COMMANDS :: 4

// Whether a transform of rows (Gpu_Instance.world) mirrors what it places,
// as instance_mirrored of scene.slang.
@(private)
rows_mirrored :: proc "contextless" (rows: [3]Vec4) -> bool {
	return linalg.dot(rows[0].xyz, linalg.cross(rows[1].xyz, rows[2].xyz)) < 0
}

// The faces of an entry the raster of a stage of the blends leaves out:
// the back faces where every material it shows there has no other
// (fragment_blended), which the faces of an instance that mirrors its mesh
// turn. glass: a stage of its glass, where the solid the camera may be in
// (medium, Pass.glass_medium) keeps its back faces to leave by.
@(private)
translucent_cull :: proc "contextless" (entry: Translucent, glass: bool, medium: u32 = 0) -> rhi.Cull_Mode {
	front := entry.glass_front && entry.instance + 1 != medium if glass else entry.forward_front
	if !front {return .None}
	return .Front if entry.mirrored else .Back
}

@(private = "file")
translucent_run_end :: proc(p: ^Pass, run: ^Translucent_Run, plain: rhi.Transient) {
	if run.count == 0 {return}
	cmd := p.cmd
	rhi.cmd_bind_pipeline(cmd, run.pipeline)
	if run.program == 0 {rhi.cmd_bind_transient(cmd, SLOT_DRAW, plain)} else {
		drawn := [4]u32{run.program, 0, 0, 0}
		rhi.cmd_set_constants(cmd, SLOT_DRAW, &drawn, size_of(drawn))
	}
	rhi.cmd_set_cull(cmd, run.cull)
	rhi.cmd_draw_indexed_indirect(cmd, p.r.scene.translucent_draws, u64(run.first) * size_of(rhi.Draw_Indexed_Indirect), run.count)
	run.count = 0
}

// A stage of the blends: its pipeline, the one with the constants that spare
// work, and that one without the feedback of the textures
// (translucent_forward_pipelines).
@(private)
Translucent_Stage :: struct {
	base, target, quiet: ^rhi.Pipeline,
}

// The pipeline of a stage of the blends for a Surface program.
@(private = "file")
translucent_pipeline :: proc(r: ^Renderer, stage: Translucent_Stage, program: u32) -> rhi.Pipeline {
	return program_spared(r, stage.base, stage.target if textures_feedback_turn(r, program) else stage.quiet, program)
}

// The draws of the blended programs of entry k with that stage, leaving out
// the faces cull names (translucent_cull).
@(private = "file")
translucent_entry_draw :: proc(p: ^Pass, run: ^Translucent_Run, stage: Translucent_Stage, k: int, cull: rhi.Cull_Mode, plain: rhi.Transient) -> (flushed: int) {
	entry := p.translucent[k]
	if !entry.multi_program {
		return translucent_run_add(p, run, translucent_pipeline(p.r, stage, entry.program), entry.program, k, cull, plain)
	}
	programs, count := instance_blended_programs(&p.r.scene, entry.instance)
	for program in programs[:count] {
		flushed += translucent_run_add(p, run, translucent_pipeline(p.r, stage, program), program, k, cull, plain)
	}
	return
}

@(private = "file")
translucent_run_add :: proc(p: ^Pass, run: ^Translucent_Run, pipeline: rhi.Pipeline, program: u32, k: int, cull: rhi.Cull_Mode, plain: rhi.Transient) -> (flushed: int) {
	if run.count > 0 && (run.pipeline != pipeline || run.program != program || run.cull != cull || run.first + run.count != u32(k)) {
		translucent_run_end(p, run, plain)
		flushed = RUN_COMMANDS
	}
	if run.count == 0 {run^ = {pipeline = pipeline, program = program, first = u32(k), cull = cull}}
	run.count += 1
	return
}

// Split between complete instances so the command count stays within the pass bound.
@(private = "file")
glass_raster :: proc(p: ^Pass, pass: ^rhi.Render_Pass_Desc, target: ^rhi.Pipeline) {
	r, cmd := p.r, p.cmd
	s := &r.scene
	#assert(RUN_COMMANDS * asset.MESH_MAX_SLOTS <= rhi.MAX_RENDER_PASS_COMMANDS)
	plain := rhi.frame_alloc(r.device, 4 * size_of(u32))
	if plain.ptr == nil {return}
	(^[4]u32)(plain.ptr)^ = {}
	rhi.cmd_bind_index_buffer(cmd, s.mesh_draws)
	rhi.cmd_begin_render_pass(cmd, pass)
	commands := 0
	run: Translucent_Run
	for entry, k in p.translucent {
		if !entry.glass {continue}
		needed := RUN_COMMANDS * (int(entry.slots) if entry.multi_program else 1)
		if commands + needed + RUN_COMMANDS > rhi.MAX_RENDER_PASS_COMMANDS {
			translucent_run_end(p, &run, plain)
			rhi.cmd_end_render_pass(cmd)
			for &color in pass.colors[:pass.color_count] {color.load = .Load}
			pass.depth.load = .Load
			rhi.cmd_begin_render_pass(cmd, pass)
			commands = 0
		}
		commands += translucent_entry_draw(p, &run, {target, target, target}, k, translucent_cull(entry, true, p.glass_medium), plain)
	}
	translucent_run_end(p, &run, plain)
	rhi.cmd_end_render_pass(cmd)
}

@(private)
glass_layers :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	rhi.cmd_timestamp(cmd, "glass layers")
	if !translucent_draws_record(p) {return}
	for k in 0 ..< glass_layer_count(r) {
		layer := t.glass[k]
		nearer := t.glass[k - 1].depth if k > 0 else r.dummy_texture
		layered := p.glass_material_layers
		pass := rhi.Render_Pass_Desc{color_count = 7 if layered else 6, name = "glass layer"}
		for target, i in ([7]rhi.Texture{layer.albedo, layer.normal, layer.emission, layer.ids, layer.depth, layer.surface, layer.layers}) {
			if i < int(pass.color_count) {pass.colors[i] = {texture = target, load = .Clear, store = .Store}}
		}
		// From the depth of the opaque scene: what it hides fails the test before its fragment runs.
		rhi.cmd_copy_texture(cmd, t.depth, t.glass_zbuffer)
		pass.depth = {texture = t.glass_zbuffer, load = .Load, store = .Store}
		Params :: struct {peeled, medium, pad1: u32, medium_top: f32, cuts: Solid_Cuts}
		params := Params{peeled = u32(k), medium = p.glass_medium, medium_top = p.glass_medium_top, cuts = p.glass_cuts}
		target := &r.pipelines[.Glass_Layer_Layers if layered else .Glass_Layer]
		set_params(cmd, &params)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.linear_depth)
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, nearer)
		textures_feedback_bind(r, cmd)
		glass_raster(p, &pass, target)
	}
}

// The blended surfaces between two glass layers (0: none), back to front,
// tested against the depth of the opaque scene; overflow: also the glass
// beyond the layers. Those before the glass are drawn only in front of it.
// The additive ones add their coverage to the reactive target of the view.
@(private)
translucent_forward :: proc(p: ^Pass, near_layer, far_layer: rhi.Texture, overflow := false) {
	if !p.draw_forward && !overflow {return}
	r, cmd, t := p.r, p.cmd, p.t
	rhi.cmd_timestamp(cmd, "translucent")
	if !translucent_draws_record(p) {return}
	s := &r.scene
	#assert((RUN_COMMANDS * asset.MESH_MAX_SLOTS + 1) * 3 <= rhi.MAX_RENDER_PASS_COMMANDS)
	plain := rhi.frame_alloc(r.device, 4 * size_of(u32))
	if plain.ptr == nil {return}
	(^[4]u32)(plain.ptr)^ = {}
	write_reactive := p.forward_additive || p.blended || t.reactive_discard == 0
	pass := rhi.Render_Pass_Desc{color_count = 2, name = "translucent forward"}
	pass.colors[0] = {texture = t.display, load = .Load, store = .Store}
	if write_reactive {
		pass.colors[1] = {texture = t.reactive, load = .Load if p.blended else .Clear, store = .Store}
	} else {
		pass.colors[1] = {texture = t.reactive_discard, load = .Dont_Care, store = .Dont_Care}
	}
	pass.depth = {texture = t.depth, load = .Load, store = .Store}
	if s.light_grid_dirty {
		light_grid_record(r, cmd)
		s.light_grid_dirty = false
	}
	cells := s.light_grid.size.x * s.light_grid.size.y * s.light_grid.size.z
	Params :: struct {
		light_budget, near_layer, far_layer, overflow: u32,
		grid_origin: Vec3, grid_cell: f32,
		grid_size: [3]u32, cells: u32,
		media: Media_Grid,
	}
	media, media_cells := view_media(p)
	params := Params{
		light_budget = r.settings.light_budget,
		near_layer = 1 if near_layer != 0 else 0, far_layer = 1 if far_layer != 0 else 0,
		grid_origin = s.light_grid.origin, grid_cell = s.light_grid.cell,
		grid_size = s.light_grid.size, cells = cells if s.light_grid_buffer != 0 else 0,
		media = media_cells,
	}
	bind_light_maps(p, p.frame.sun_maps.x != 0)
	textures_feedback_bind(r, cmd)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, texture_or_dummy(r, near_layer))
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.linear_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, texture_or_dummy(r, far_layer))
	// Behind the glass the fog from the eye to its nearest layer is laid later over it all (fog_apply).
	rhi.cmd_bind_texture(cmd, SLOT_MEDIA, media if media != 0 else r.dummy_volume)
	rhi.cmd_bind_texture(cmd, SLOT_GLASS_DEPTH, texture_or_dummy(r, t.glass[0].depth if near_layer != 0 else 0))
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, or_dummy(r, s.light_grid_buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, s.translucent_entries)
	rhi.cmd_bind_texture(cmd, SLOT_LIGHT_LISTS, s.translucent_lists)
	params_forward := rhi.frame_alloc(r.device, size_of(Params))
	if params_forward.ptr == nil {return}
	(^Params)(params_forward.ptr)^ = params
	params_overflow: rhi.Transient
	if overflow {
		params_overflow = rhi.frame_alloc(r.device, size_of(Params))
		if params_overflow.ptr == nil {return}
		over := params
		over.overflow = 1
		(^Params)(params_overflow.ptr)^ = over
	}
	rhi.cmd_bind_transient(cmd, SLOT_PARAMS, params_forward)
	stages := translucent_forward_pipelines(p, overflow)
	behind := near_layer != 0
	rhi.cmd_bind_index_buffer(cmd, s.mesh_draws)
	rhi.cmd_begin_render_pass(cmd, &pass)
	if write_reactive {
		pass.colors[1].load = .Load
		p.blended = true
	}
	commands := 0
	run: Translucent_Run
	for entry, k in p.translucent {
		forward := entry.forward && !(behind && entry.before)
		draws := 0
		for stage, i in stages {
			if stage.base != nil && (i < 2 ? entry.glass : forward) {draws += 1}
		}
		if draws == 0 {continue}
		needed := (RUN_COMMANDS * (int(entry.slots) if entry.multi_program else 1) + 1) * draws
		if commands + needed + RUN_COMMANDS > rhi.MAX_RENDER_PASS_COMMANDS {
			translucent_run_end(p, &run, plain)
			rhi.cmd_end_render_pass(cmd)
			rhi.cmd_begin_render_pass(cmd, &pass)
			commands = 0
		}
		for stage, i in stages {
			if stage.base == nil || (i < 2 ? !entry.glass : !forward) {continue}
			if filter := u32(1 if i < 2 else 0); filter != params.overflow {
				if run.count > 0 {
					translucent_run_end(p, &run, plain)
					commands += RUN_COMMANDS
				}
				params.overflow = filter
				rhi.cmd_bind_transient(cmd, SLOT_PARAMS, params_overflow if filter != 0 else params_forward)
				commands += 1
			}
			commands += translucent_entry_draw(p, &run, stage, k, translucent_cull(entry, i < 2), plain)
		}
	}
	translucent_run_end(p, &run, plain)
	rhi.cmd_end_render_pass(cmd)
}

@(private)
glass_shade :: proc(p: ^Pass) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	layers := glass_layer_count(r)
	translucent_forward(p, t.glass[layers - 1].depth, 0, true)

	rhi.cmd_timestamp(cmd, "glass")
	params := glass_params(p)
	media, grid := view_media(p)
	params.media = grid
	rhi.cmd_bind_texture(cmd, SLOT_MEDIA, media if media != 0 else r.dummy_volume)
	pipeline := pipeline_of(r, .Glass)^
	// While no glass in sight may transmit diffusely, its light is that of the front alone, of fewer registers;
	// the plain pipeline while that one is made.
	transmits := false
	for entry in p.translucent {transmits ||= entry.glass && entry.transmits}
	front := rhi.Shader_Constants{} if transmits else {GLASS_LIGHT_COMP_FRONT}
	light := pipeline_of(r, .Glass_Light, front, front)^
	maps := p.frame.sun_maps.x != 0
	for k := layers - 1; k >= 0; k -= 1 {
		if k < layers - 1 {translucent_forward(p, t.glass[k].depth, t.glass[k + 1].depth)}
		rhi.cmd_bind_pipeline(cmd, pipeline)
		glass_layer_bind(p, k)
		params.deeper = u32(k + 1 < layers)
		rhi.cmd_bind_texture(cmd, SLOT_GLASS_DEPTH, t.glass[k + 1].depth if k + 1 < layers else r.dummy_texture)
		// The layer reads the scene from a copy and writes over its own pixels: its own light
		// (glass_light.comp, with the maps of the view), then what it lets through.
		params.snapshot = 1
		set_params(cmd, &params)
		rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.display)
		rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.scene_copy, 0)
		rhi.cmd_dispatch_indirect(cmd, p.view.glass_dispatch, 0)
		if p.glass_rough {glass_scene_levels_record(p)}
		glass_layer_bind(p, k)
		params.snapshot = 0
		rhi.cmd_timestamp(cmd, "glass light")
		rhi.cmd_bind_pipeline(cmd, light)
		set_params(cmd, &params)
		rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.shadow_atlas.depth if maps else r.dummy_texture)
		rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.display)
		rhi.cmd_dispatch_indirect(cmd, p.view.glass_dispatch, 0)
		rhi.cmd_timestamp(cmd, "glass through")
		rhi.cmd_bind_pipeline(cmd, pipeline)
		set_params(cmd, &params)
		rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.scene_copy)
		rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.linear_depth)
		rhi.cmd_dispatch_indirect(cmd, p.view.glass_dispatch, 0)
	}
	rhi.cmd_bind_texture(cmd, SLOT_LAYERS, t.layers if t.layers != 0 else r.dummy_layers)
	return true
}

// The levels of the copy of the scene behind a layer: down to the one the
// widest blur of glass_pass.slang takes (scene_blurred, 8 % of the height).
@(private)
glass_scene_levels :: proc(t: ^Targets) -> u32 {
	widest := u32(math.ceil(math.log2(max(0.08 * f32(t.height), 1)) - 0.5)) + 1
	full := u32(1)
	for (max(t.width, t.height) >> full) > 0 {full += 1}
	return clamp(widest, 1, min(full, rhi.MAX_TEXTURE_MIPS))
}

// Each level of the scene the layer reads from the one before (glass_levels.comp).
@(private)
glass_scene_levels_record :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	Params :: struct {source_size: [2]i32, first, pad: u32}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Glass_Levels])
	levels := glass_scene_levels(t)
	for level in 1 ..< levels {
		params := Params{source_size = {i32(max(t.width >> (level - 1), 1)), i32(max(t.height >> (level - 1), 1))}, first = 1 if level == 1 else 0}
		set_params(cmd, &params)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.scene_copy, i32(level - 1))
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.scene_copy, i32(level))
		rhi.cmd_dispatch(cmd, groups(max(t.width >> level, 1), 8), groups(max(t.height >> level, 1), 8))
	}
}

// glass_pass.slang Params_Block.
@(private)
Glass_Params :: struct {
	light_budget, layered: u32,
	max_distance: f32,
	snapshot, medium: u32,
	deeper: u32,
	medium_row: u32,
	medium_top: f32,
	cuts: Solid_Cuts,
	media: Media_Grid,
}

@(private)
glass_params :: proc(p: ^Pass) -> Glass_Params {
	settings := &p.r.settings
	params := Glass_Params{
		light_budget = settings.light_budget, max_distance = settings.gi_max_distance,
		medium = p.glass_medium, medium_row = p.glass_medium_row,
		medium_top = p.glass_medium_top, layered = u32(p.draw_glass),
	}
	params.cuts = p.glass_cuts
	return params
}

@(private = "file")
glass_bind_layers :: proc(p: ^Pass, layer: Glass_Layer) {
	rhi.cmd_bind_texture(p.cmd, SLOT_LAYERS, layer.layers if p.glass_material_layers else p.r.dummy_layers)
}

// What the glass passes read of layer k.
@(private)
glass_layer_bind :: proc(p: ^Pass, k: int) {
	cmd, t := p.cmd, p.t
	layer := t.glass[k]
	rhi.cmd_bind_texture(cmd, SLOT_PASS9, layer.surface)
	glass_bind_layers(p, layer)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, layer.albedo)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, layer.normal)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, layer.emission)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, layer.ids)
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, layer.depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.linear_depth)
}

// The camera under some instance of glass may be inside it: what the solid
// absorbs and scatters from the camera to the nearest layer, before the
// fog in front of it. Without a layer the image already contains that fog.
@(private)
glass_inside :: proc(p: ^Pass) {
	if p.glass_medium == 0 {return}
	r, cmd, t := p.r, p.cmd, p.t
	rhi.cmd_timestamp(cmd, "glass inside")
	params := glass_params(p)
	media, grid := view_media(p)
	params.media = grid
	rhi.cmd_bind_texture(cmd, SLOT_MEDIA, media if media != 0 else r.dummy_volume)
	glass_layer_bind(p, 0)
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.display)
	rhi.cmd_bind_pipeline(cmd, pipeline_of(r, .Glass_Inside)^)
	set_params(cmd, &params)
	// Culling the boundary never culls the path from the eye to the scene.
	rhi.cmd_dispatch(cmd, groups(t.width, 8), groups(t.height, 8))
	rhi.cmd_bind_texture(cmd, SLOT_LAYERS, t.layers if t.layers != 0 else r.dummy_layers)
}
