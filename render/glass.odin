package mirai_render

import "core:math"
import "core:math/linalg"
import "core:slice"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"
import mm "mirai:std/math"

// The dispatches of the passes over a layer, which cull writes: the groups of the view, then those of its points.
GLASS_DISPATCH_POINTS :: 16
GLASS_DISPATCH_SIZE :: 32

// Whether the glass layer draws an entry: its glass, but for the surfaces of
// water of the view (water.odin). The layer holds the nearest glass of each
// pixel, which layer.frag lights and shows the scene through; past it,
// the forward pass draws the rest (overflow), and in front of and behind it
// what lets no light through (Translucent.forward).
@(private)
translucent_in_layer :: proc "contextless" (entry: Translucent) -> bool {
	return !entry.single && entry.glass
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
		for cut in given.cuts.cuts[:given.cuts.count] {
			cuts.cuts[cuts.count] = place_relative(cut, r.origin)
			dry ||= place_holds(cuts.cuts[cuts.count], camera)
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

// Whether nothing of a blend shows that only reflects light: too few pixels
// across, or behind the media around the eye, which leave less than a
// hundredth of what comes from `faint` metres on (Media_Visibility.faint; 0:
// unknown). What the camera can be in, water and what gives light of its own
// always show, and glass at any size: it fades out by no opacity.
@(private)
blend_lost :: proc "contextless" (s: ^Scene_State, f: ^Gpu_Frame, entry: Translucent, box: mm.Aabb, values: u32, faint: f32) -> bool {
	if entry.glows || entry.water || entry.medium != 0 {return false}
	away :: proc "contextless" (box: mm.Aabb, eye: Vec3) -> f32 {return linalg.length(eye - linalg.clamp(eye, box.min, box.max))}
	lost := faint > 0 && away(box, f.camera_position.xyz) > faint
	if !lost && !entry.glass {
		width := f.detail_footprint.x + f.detail_footprint.y * max(away(box, f.detail_eye.xyz), f.detail_eye.w)
		lost = linalg.length(box.max - box.min) <= abi.BLEND_SMALL * f.cut.y * width
	}
	return lost && instance_emission(s, values) == {}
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
		box, draws := instance_view_box(s, frame, entry.instance)
		if !draws {continue}
		visible := mm.frustum_overlaps_aabb(frustum, box)
		if entry.medium != 0 && (visible || r.solid_top_count > 0) {
			glass_medium(p, &entry, box, frame.camera_position.xyz, visible, &smallest)
			if visible || p.glass_medium == entry.instance + 1 {
				p.wet_blend ||= s.meshes[entry.mesh].flags & MESH_FLAG_CLOSED == 0
			}
		}
		if !visible || blend_lost(s, frame, entry, box, inst.material_values, p.blend_faint) {continue}
		offset := (box.min + box.max) * 0.5 - frame.camera_position.xyz
		entry.distance = linalg.dot(offset, offset)
		entry.box = box
		entry.mirrored = rows_mirrored(inst.world)
		if count != i {
			s.translucent[count], s.translucent[i] = s.translucent[i], s.translucent[count]
			s.instance_lists[s.translucent[i].instance][.Translucent] = u32(i + 1)
		}
		count += 1
	}
	visible := s.translucent[:count]
	// With the blended instances of the batches, in a list of the view.
	if s.batch.blended > 0 {
		clear(&s.batch.visible)
		append(&s.batch.visible, ..visible)
		batches_translucent(r, frame, &s.batch.visible, p.blend_faint)
		visible = s.batch.visible[:]
	}
	slice.sort_by(visible, proc(a, b: Translucent) -> bool {
		return a.distance > b.distance || a.distance == b.distance && a.instance < b.instance
	})
	// With batches the sort touched only the copy. The partition still moved the prefix.
	for entry, i in s.translucent[:count] {s.instance_lists[entry.instance][.Translucent] = u32(i + 1)}
	return visible
}

// Each blended Surface program takes one draw, at most one per slot.
@(private)
translucent_draw_room :: proc "contextless" (entry: Translucent) -> int {
	return int(entry.slots) if entry.multi_program else 1
}

@(private)
translucency_in_frustum :: proc(p: ^Pass, f: ^Gpu_Frame) {
	p.translucent = glass_visible(p, f)
	water_in_frustum(p)
	layer_solids(p)
	p.draw_water = p.water_count > 0
	for &entry in p.translucent {
		in_layer := translucent_in_layer(entry)
		p.blend_draw_room += translucent_draw_room(entry)
		p.glass_transmits ||= (in_layer || entry.single) && entry.transmits
		p.draw_forward ||= entry.forward
		p.draw_glass ||= in_layer
		// Batches do not say whether a blend of theirs has a medium.
		solid := entry.medium != 0 || int(entry.instance) >= len(p.r.scene.instances)
		p.glass_sheets ||= in_layer && solid && p.r.scene.meshes[entry.mesh].flags & MESH_FLAG_CLOSED == 0
	}
	// Glass the device has no pipelines for is not drawn (renderer_feature says why).
	if (p.draw_glass || p.draw_water || p.glass_medium != 0) && !renderer_feature(p.r, .Glass) {
		p.draw_glass, p.draw_water, p.glass_medium = false, false, 0
	}
	translucent_before_glass(p, f)
	p.wet_blend &&= f.media.counts.x != 0 && blends_wet(p, f)
}

// Whether something is blended between a surface of a medium of the view and
// what lies behind it: a blend, glass behind the water, or a node of the Blend stage that places what
// it draws by Water_Depth (Node_Desc.box). What it takes of the background is
// then taken before them (glass.comp), for each to lose its own way alone.
@(private)
blends_wet :: proc(p: ^Pass, f: ^Gpu_Frame) -> bool {
	if !p.draw_glass && !p.draw_water {return false}
	behind :: proc(p: ^Pass, box: mm.Aabb, eye: Vec3) -> bool {
		return p.glass_sheets || p.draw_glass && p.glass_medium != 0 || water_may_cover(p, box, eye)
	}
	r, eye := p.r, f.camera_position.xyz
	for entry in p.translucent {
		if entry.forward && !entry.before && behind(p, entry.box, eye) {return true}
		if translucent_in_layer(entry) && water_may_cover(p, entry.box, eye) {return true}
	}
	nodes: for &node in r.nodes[:r.node_count] {
		if node.stage != .Blend {continue}
		for use in node.uses[:node.use_count] {
			if use.resource != .Water_Depth {continue}
			box, given := node.box.?
			if !given {return true}
			box = {origin_point(box.min, r.origin), origin_point(box.max, r.origin)}
			if mm.frustum_overlaps_aabb(transmute(mm.Frustum)f.frustum, box) && behind(p, box, eye) {return true}
			continue nodes
		}
	}
	return false
}

// Tiles per side of the screen over which a view keeps the nearest glass.
GLASS_TILES :: 32

// Marks the blended instances of the view nearer than every glass in the tiles
// they cover: only the raster in front of the glass has fragments of them to draw.
@(private = "file")
translucent_before_glass :: proc(p: ^Pass, f: ^Gpu_Frame) {
	if !p.draw_glass && !p.draw_water || !p.draw_forward {return}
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
	slice.fill(nearest[:], max(f32))
	for entry in p.translucent {
		if !translucent_in_layer(entry) && !entry.single {continue}
		near, _, lo, hi := span(entry.box, f, eye, forward, margin)
		for y in lo.y ..= hi.y {
			for &tile in nearest[y * GLASS_TILES:][lo.x:hi.x + 1] {tile = min(tile, near)}
		}
	}
	for &entry in p.translucent {
		entry.before = false
		if !entry.forward {continue}
		_, far, lo, hi := span(entry.box, f, eye, forward, margin)
		entry.before = true
		rows: for y in lo.y ..= hi.y {
			for tile in nearest[y * GLASS_TILES:][lo.x:hi.x + 1] {
				if !(far < tile) {entry.before = false; break rows}
			}
		}
	}
}

// The draws of the entries of p.translucent, once a frame of the view and
// outside a render pass: of each blended Surface program of an entry, the
// clusters of its materials the cut of the view takes that the frustum and
// the depth pyramid of this frame show (cluster_draws.odin), from entry.draw.
@(private)
translucent_draws_record :: proc(p: ^Pass) -> bool {
	s := &p.r.scene
	if len(p.translucent) == 0 {return false}
	rows := cluster_rows(p, p.blend_draw_room)
	for &entry in p.translucent {
		entry.draw = p.draw_cursor + rows.count
		programs, count := translucent_programs(s, entry)
		for program in programs[:count] {cluster_entry_add(&rows, entry.instance, program, cluster_room(s, entry.mesh))}
	}
	_, ok := cluster_draws_record(p, rows, .Blended, true)
	return ok
}

// The blended Surface programs of an entry, a draw each, in order of id.
@(private = "file")
translucent_programs :: proc(s: ^Scene_State, entry: Translucent) -> (programs: [asset.MESH_MAX_SLOTS]u32, count: int) {
	if !entry.multi_program {
		programs[0] = entry.program
		return programs, 1
	}
	return instance_blended_programs(s, entry.instance)
}

// Consecutive draws with one pipeline and the same faces left out, as one
// indirect draw of all of them.
@(private)
Translucent_Run :: struct {
	pipeline:     rhi.Pipeline,
	first, count: u32,
	cull:         rhi.Cull_Mode,
}

// The commands of the pass a run records: pipeline, cull and draw.
@(private)
RUN_COMMANDS :: 3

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

@(private)
translucent_run_end :: proc(p: ^Pass, run: ^Translucent_Run) {
	if run.count == 0 {return}
	cmd := p.cmd
	rhi.cmd_bind_pipeline(cmd, run.pipeline)
	rhi.cmd_set_cull(cmd, run.cull)
	cluster_draws_draw(p.r, cmd, run.first, run.count)
	run.count = 0
}

// The draws of the blended programs of entry k with the stage of each,
// leaving out the faces cull names (translucent_cull). base: the stage that of
// a program stands in for (program_spared); nil: no program has one of its own.
@(private)
translucent_entry_draw :: proc(p: ^Pass, run: ^Translucent_Run, base, stage: ^rhi.Pipeline, k: int, cull: rhi.Cull_Mode) -> (flushed: int) {
	entry := p.translucent[k]
	programs, count := translucent_programs(&p.r.scene, entry)
	for program, j in programs[:count] {
		draw := entry.draw + u32(j)
		pipeline := stage^ if base == nil else program_spared(p.r, base, stage, program)
		if run.count > 0 && (run.pipeline != pipeline || run.cull != cull || run.first + run.count != draw) {
			translucent_run_end(p, run)
			flushed += RUN_COMMANDS
		}
		if run.count == 0 {run^ = {pipeline = pipeline, first = draw, cull = cull}}
		run.count += 1
	}
	return
}

// The nearest of the glass and the water, 0 without any.
@(private)
layer_nearest :: proc "contextless" (p: ^Pass) -> rhi.Texture {
	if p.draw_water {return p.t.layer_nearest if p.draw_glass else p.t.water_depth}
	return p.t.glass_depth if p.draw_glass else 0
}

// Dry cuts can keep a medium active well above its surface. Only a camera
// near or below that surface can see a back face as an exit.
@(private)
glass_can_exit :: proc "contextless" (p: ^Pass) -> bool {
	return p.glass_medium != 0 && p.frame.camera_position.y <= p.glass_medium_top + GLASS_MEDIUM_NEAR
}

// The nearest water of each pixel, the nearest glass in front of it, and the nearest of both.
@(private)
glass_layer :: proc(p: ^Pass) {
	if !translucent_draws_record(p) {
		// While the lists grow, no stage may sample an unwritten layer.
		p.draw_glass, p.draw_water, p.draw_forward = false, false, false
		return
	}
	if p.draw_water {layer_depth(p, true)}
	if p.draw_glass {layer_depth(p, false)}
	if !p.draw_water || !p.draw_glass {return}
	cmd, t := p.cmd, p.t
	rhi.cmd_bind_pipeline(cmd, p.r.pipelines[.Layer_Nearest])
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.glass_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.water_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.layer_nearest)
	rhi.cmd_dispatch(cmd, groups(t.width, 8), groups(t.height, 8))
}

// The blended surfaces from one depth to another (0: none), of the glass
// layer or the water, back to front, tested against the depth of the opaque
// scene; overflow: also the glass past the layer. Those before the glass are drawn only in front of it.
// The additive ones add their coverage to the reactive target of the view.
@(private)
translucent_forward :: proc(p: ^Pass, near_layer, far_layer: rhi.Texture, overflow := false, sheet := false) {
	if !p.draw_forward && !overflow {return}
	r, cmd, t := p.r, p.cmd, p.t
	rhi.cmd_timestamp(cmd, "translucent")
	s := &r.scene
	// A graph can omit Direct.
	light_grid_record(r, cmd)
	rhi.cmd_bind_texture(cmd, SLOT_LIGHT_LISTS, light_grid_lists(r))
	if !p.draw_glass && !p.draw_water && !translucent_draws_record(p) {return}
	#assert((RUN_COMMANDS * asset.MESH_MAX_SLOTS + 1) * 3 <= rhi.MAX_RENDER_PASS_COMMANDS)
	pass := rhi.Render_Pass_Desc{color_count = 3, name = "translucent forward", area = {t.width, t.height}}
	pass.colors[0] = {texture = t.display, load = .Load, store = .Store}
	pass.colors[1] = {texture = t.reactive, load = .Load if p.blended else .Clear, store = .Store}
	pass.colors[2] = {texture = t.composition, load = .Load if p.composed else .Clear, store = .Store}
	pass.depth = {texture = blend_depth(p, t.opaque_depth), load = .Load, store = .Store}
	Params :: struct {
		light_budget, near_layer, far_layer, overflow, sheet: u32,
		pad: [3]u32,
		media: Media_Grid,
	}
	media, media_cells := view_media(p)
	params := Params{
		light_budget = r.settings.light_budget,
		near_layer = 1 if near_layer != 0 else 0, far_layer = 1 if far_layer != 0 else 0, sheet = u32(sheet),
		media = media_cells,
	}
	bind_light_maps(p, p.frame.sun_maps.x != 0)
	textures_feedback_bind(r, cmd)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, texture_or_dummy(r, near_layer))
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.opaque_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, texture_or_dummy(r, far_layer))
	// Behind the glass the fog from the eye to the nearest of it is laid later over it all (fog_apply).
	rhi.cmd_bind_texture(cmd, SLOT_MEDIA, media if media != 0 else r.dummy_volume)
	rhi.cmd_bind_texture(cmd, SLOT_GLASS_DEPTH, texture_or_dummy(r, layer_nearest(p) if near_layer != 0 else 0))
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, or_dummy(r, s.light_grid_buffer))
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
	cluster_draws_bind(r, cmd)
	rhi.cmd_begin_render_pass(cmd, &pass)
	pass.colors[1].load, pass.colors[2].load = .Load, .Load
	p.blended, p.composed = true, true
	commands := 0
	run: Translucent_Run
	for entry, k in p.translucent {
		takes := [4]bool{0 ..= 1 = translucent_in_layer(entry)}
		if entry.forward && !(behind && entry.before) {takes[2 if entry.lit_blend else 3] = true}
		draws := 0
		for stage, i in stages {
			takes[i] &&= stage != nil
			draws += int(takes[i])
		}
		if draws == 0 {continue}
		needed := (RUN_COMMANDS * translucent_draw_room(entry) + 1) * draws
		if commands + needed + RUN_COMMANDS > rhi.MAX_RENDER_PASS_COMMANDS {
			translucent_run_end(p, &run)
			rhi.cmd_end_render_pass(cmd)
			rhi.cmd_begin_render_pass(cmd, &pass)
			commands = 0
		}
		for stage, i in stages {
			if !takes[i] {continue}
			if filter := u32(1 if i < 2 else 0); filter != params.overflow {
				if run.count > 0 {
					translucent_run_end(p, &run)
					commands += RUN_COMMANDS
				}
				params.overflow = filter
				rhi.cmd_bind_transient(cmd, SLOT_PARAMS, params_overflow if filter != 0 else params_forward)
				commands += 1
			}
			commands += translucent_entry_draw(p, &run, stage, stage, k, translucent_cull(entry, i < 2))
		}
	}
	translucent_run_end(p, &run)
	rhi.cmd_end_render_pass(cmd)
}

// The maps always answer for a front. Only diffuse back lighting may also
// trace. Refraction and exits use the same shader either way.
@(private)
glass_mapped :: proc "contextless" (p: ^Pass) -> bool {
	return p.frame.sun_maps.x != 0 && !p.glass_transmits
}

// The stage of glass.comp: without the walks of a water that varies while the view meets none.
@(private)
glass_stage :: proc(p: ^Pass) -> rhi.Pipeline {
	modes := rhi.Shader_Constants{GLASS_COMP_EVEN} if media_even(&p.frame.media) else {}
	return pipeline_of(p.r, .Glass, modes, modes)^
}

// The levels of the copy of the scene behind a layer: down to the one the
// widest blur of glass_pass.slang takes (scene_blurred, 8 % of the height).
@(private)
glass_scene_levels :: proc(t: ^Targets) -> u32 {
	widest := u32(math.ceil(math.log2(max(0.08 * f32(t.full_height), 1)) - 0.5)) + 1
	full := u32(1)
	for (max(t.full_width, t.full_height) >> full) > 0 {full += 1}
	return clamp(widest, 1, min(full, rhi.MAX_TEXTURE_MIPS))
}

// Each group reduces its tile through up to four levels (glass_levels.comp).
// The groups of the view run for each, those past a level left out by the shader.
@(private)
glass_scene_levels_record :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	Params :: struct {source_size: [2]i32, first, count: u32}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Glass_Levels])
	levels := glass_scene_levels(t)
	for first: u32 = 1; first < levels; first += DEPTH_PYRAMID_BATCH {
		count := min(DEPTH_PYRAMID_BATCH, levels - first)
		params := Params{
			source_size = {i32(max(t.width >> (first - 1), 1)), i32(max(t.height >> (first - 1), 1))},
			first = u32(first == 1), count = count,
		}
		set_params(cmd, &params)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.scene_copy, i32(first - 1))
		for i in 0 ..< count {
			rhi.cmd_bind_texture(cmd, SLOT_PASS1 + i, t.scene_copy, i32(first + i))
		}
		// Binding a writable mip twice would force another Vulkan barrier batch.
		unused := [3]rhi.Texture{r.dummy_output, r.dummy_direct, r.dummy_texture}
		for i in count ..< u32(DEPTH_PYRAMID_BATCH) {
			rhi.cmd_bind_texture(cmd, SLOT_PASS1 + i, unused[i - count])
		}
		rhi.cmd_dispatch_indirect(cmd, p.view.glass_dispatch, 0)
	}
}

// glass_pass.slang Params_Block.
@(private)
Glass_Params :: struct {
	light_budget, points: u32,
	max_distance: f32,
	snapshot, medium: u32,
	layered: u32, // the view draws a layer
	medium_row: u32,
	medium_top: f32,
	wet_blend: u32,
	waters: u32, // surfaces of water the view draws
	can_exit: u32, // the camera may see the inside face of the solid it is in
	water_pass: u32, // the layer of the pass is the water
	solid_count: u32, // of solids
	pad: [3]u32,
	cuts: Solid_Cuts,
	media: Media_Grid,
	solids: [LAYER_SOLIDS_MAX][2]u32, // the row and the instance of each (layer_solids)
}

@(private)
glass_params :: proc(p: ^Pass) -> (Glass_Params, rhi.Texture) {
	settings := &p.r.settings
	media, grid := view_media(p)
	return {
		light_budget = settings.light_budget, max_distance = settings.gi_max_distance,
		medium = p.glass_medium, medium_row = p.glass_medium_row,
		medium_top = p.glass_medium_top, layered = u32(p.draw_glass || p.draw_water),
		cuts = p.glass_cuts, wet_blend = u32(p.wet_blend), media = grid,
		waters = u32(p.water_count) if p.draw_water else 0, can_exit = u32(glass_can_exit(p)),
		solid_count = u32(p.solid_count), solids = layer_table(p),
	}, media if media != 0 else p.r.dummy_volume
}

// The camera under some instance of glass may be inside it: what the solid
// absorbs and scatters from the camera to the nearest layer, before the
// fog in front of it. Without one the image already contains that fog.
@(private)
glass_inside :: proc(p: ^Pass) {
	if p.glass_medium == 0 {return}
	r, cmd, t := p.r, p.cmd, p.t
	rhi.cmd_timestamp(cmd, "glass inside")
	params, media := glass_params(p)
	rhi.cmd_bind_texture(cmd, SLOT_MEDIA, media)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, r.dummy_texture)
	// The eye path still runs when the boundary is outside the frustum.
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, texture_or_dummy(r, layer_nearest(p)))
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.opaque_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS6, r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.display)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.opaque_depth)
	rhi.cmd_bind_pipeline(cmd, glass_stage(p))
	set_params(cmd, &params)
	// Culling the boundary never culls the path from the eye to the scene.
	rhi.cmd_dispatch(cmd, groups(t.width, 8), groups(t.height, 8))
}
