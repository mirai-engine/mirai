package mirai_render

import "core:math"
import "core:math/linalg"
import "core:slice"
import "mirai:asset"
import "mirai:rhi"
import mm "mirai:std/math"

// Cull starts the view and point dispatches. Points mark the through
// dispatch of the layer, a pair for the scene copy and each mip batch (after and before
// wet effects), and the 8x8 tiles it covers, whose list follows them.
// Their storage range starts at an offset any device can bind. In a view with
// water the layer goes through them twice, where it is behind it and where before.
GLASS_DISPATCH_POINTS :: 16
GLASS_DISPATCH_THROUGH :: 256
GLASS_DISPATCH_SLOTS :: 2
GLASS_DISPATCH_COPY :: GLASS_DISPATCH_THROUGH + 16 * GLASS_DISPATCH_SLOTS
GLASS_DISPATCH_PAIR :: 32
GLASS_MIP_BATCHES :: (rhi.MAX_TEXTURE_MIPS - 1 + DEPTH_PYRAMID_BATCH - 1) / DEPTH_PYRAMID_BATCH
GLASS_DISPATCH_LAYER :: GLASS_DISPATCH_PAIR * (1 + GLASS_MIP_BATCHES)
GLASS_DISPATCH_TILES :: GLASS_DISPATCH_COPY + GLASS_DISPATCH_LAYER * GLASS_DISPATCH_SLOTS
GLASS_DISPATCH_SIZE :: GLASS_DISPATCH_TILES + 16 * GLASS_DISPATCH_SLOTS // what each frame clears: the list of tiles starts here

Glass_Layer :: struct {
	surface:  rhi.Texture, // base color, metallic, F0, F90, normal, roughness, alpha and flags
	meta:     rhi.Texture, // material row and instance, with RGB half-float emission while a blended instance has it (Targets.glass_emission)
	depth:    rhi.Texture, // linear view depth; 0 where the layer is empty
	layers:   rhi.Texture, // the layers of the material (gbuffer_layers_pack), while a blended instance has them
}

// Whether the glass layer draws an entry: its glass, but for the surfaces of
// water of the view (water.odin). The layer holds the nearest glass of each
// pixel, which glass_light.comp lights and shows the scene through; past it,
// the forward pass draws the rest (overflow), and in front of and behind it
// what lets no light through (Translucent.forward).
@(private)
translucent_in_layer :: proc "contextless" (entry: Translucent) -> bool {
	return !entry.single && entry.glass
}

// Whether a surface of an entry the layer draws may emit: by its instance,
// the vertices of a far mesh, its row or its program, which can write
// emission whatever its row says.
@(private)
glass_emits :: proc "contextless" (s: ^Scene_State, entry: Translucent) -> bool {
	inst, mesh := scene_row(s, entry.instance), &s.meshes[entry.mesh]
	values := inst.material_values
	if mesh.flags & MESH_FLAG_SURFACE != 0 || instance_emission(s, values) != {} {return true}
	palette := instance_slots(s, values)
	for packed in s.indices[mesh.slot_word:][:mesh.slot_count] {
		row := instance_row(packed, inst.meta.y, palette)
		if int(row) >= len(s.materials) {continue}
		m := instance_material(s, values, row)
		if m.transmission > 0 && (m.program_id != 0 || m.emission != {}) {return true}
	}
	return false
}

// The stage of the glass layer for the targets a view has. A program is asked for
// ahead with Glass_Layer (row_stages), the one its draws take (glass_emits).
@(private)
glass_layer_pipeline :: proc "contextless" (layered, emission: bool) -> Pipeline_Id {
	if emission {return .Glass_Layer_Layers if layered else .Glass_Layer}
	return .Glass_Layer_Layers_Dark if layered else .Glass_Layer_Dark
}

@(private)
ensure_glass_targets :: proc(p: ^Pass) -> bool {
	r, t := p.r, p.t
	t.glass_backed = true
	t.glass_materials ||= p.glass_material_layers
	if !t.glass_emission {
		for entry in p.translucent {
			if translucent_in_layer(entry) && glass_emits(&r.scene, entry) {t.glass_emission = true; break}
		}
	}
	return scene_copy_target(r, t) && glass_depth_target(p, false)
}

// The private Z of the layer lives within one render pass, in tile memory.
// stored: its pass may split and load it again, so it takes memory of its own,
// which the view then keeps.
@(private)
glass_depth_target :: proc(p: ^Pass, stored: bool) -> bool {
	r, t := p.r, p.t
	if stored && t.glass_zbuffer != 0 && .Transient in rhi.texture_desc(r.device, t.glass_zbuffer).usage {
		rhi.texture_destroy(r.device, t.glass_zbuffer)
		t.glass_zbuffer = 0
	}
	return target(r, nil, &t.glass_zbuffer, t.full_width, t.full_height, .D32_Float, {.Depth_Target} if stored else {.Depth_Target, .Transient}, "glass z")
}

// Room for one word for each tile of the view. The sides of the water use the list in turn.
@(private)
ensure_glass_tiles :: proc(p: ^Pass) -> bool {
	tiles := u64(groups(p.t.full_width, 8)) * u64(groups(p.t.full_height, 8))
	ok, _ := ensure_buffer(p.r, &p.view.glass_dispatch, GLASS_DISPATCH_SIZE + 4 * tiles, {.Storage, .Indirect}, "glass dispatch")
	return ok
}

@(private)
destroy_glass_targets :: proc(r: ^Renderer, t: ^Targets) {
	if t.glass_zbuffer != 0 {rhi.texture_destroy(r.device, t.glass_zbuffer)}
	t.glass, t.glass_zbuffer = {}, 0
	t.glass_backed, t.glass_materials, t.glass_emission, t.glass_wet, t.water = false, false, false, false, false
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
		if !visible {continue}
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
		batches_translucent(r, frame, &s.batch.visible)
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
@(private = "file")
translucent_draw_room :: proc "contextless" (entry: Translucent) -> int {
	return int(entry.slots) if entry.multi_program else 1
}

@(private)
translucency_in_frustum :: proc(p: ^Pass, f: ^Gpu_Frame) {
	p.translucent = glass_visible(p, f)
	water_in_frustum(p)
	p.draw_water = p.water_count > 0
	for &entry in p.translucent {
		in_layer := translucent_in_layer(entry)
		p.blend_draw_room += translucent_draw_room(entry)
		p.glass_transmits ||= (in_layer || entry.single) && entry.transmits
		p.draw_forward ||= entry.forward
		p.draw_glass ||= in_layer
		p.glass_under ||= p.draw_water && in_layer && water_may_cover(p, entry.box, f.camera_position.xyz)
		p.glass_material_layers ||= in_layer && entry.layered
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
// what lies behind it: a blend, or a node of the Blend stage that places what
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
@(private = "file")
Translucent_Run :: struct {
	pipeline:     rhi.Pipeline,
	first, count: u32,
	cull:         rhi.Cull_Mode,
}

// The commands of the pass a run records: pipeline, cull and draw.
@(private = "file")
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

@(private = "file")
translucent_run_end :: proc(p: ^Pass, run: ^Translucent_Run) {
	if run.count == 0 {return}
	cmd := p.cmd
	rhi.cmd_bind_pipeline(cmd, run.pipeline)
	rhi.cmd_set_cull(cmd, run.cull)
	cluster_draws_draw(p.r, cmd, run.first, run.count)
	run.count = 0
}

// The draws of the blended programs of entry k with the stage of each,
// leaving out the faces cull names (translucent_cull).
@(private = "file")
translucent_entry_draw :: proc(p: ^Pass, run: ^Translucent_Run, stage: ^rhi.Pipeline, k: int, cull: rhi.Cull_Mode) -> (flushed: int) {
	entry := p.translucent[k]
	programs, count := translucent_programs(&p.r.scene, entry)
	for program, j in programs[:count] {
		draw := entry.draw + u32(j)
		pipeline := program_graphics(p.r, stage, program)
		if run.count > 0 && (run.pipeline != pipeline || run.cull != cull || run.first + run.count != draw) {
			translucent_run_end(p, run)
			flushed += RUN_COMMANDS
		}
		if run.count == 0 {run^ = {pipeline = pipeline, first = draw, cull = cull}}
		run.count += 1
	}
	return
}

// Only a restart of its pass reloads its private Z. Each prepared program
// record can flush at most one run. Reserve the next entry and a pending run
// as in glass_raster, even though draw_cursor includes earlier passes too.
@(private)
glass_can_split :: proc "contextless" (p: ^Pass) -> bool {
	UNSPLIT :: rhi.MAX_RENDER_PASS_COMMANDS / RUN_COMMANDS - asset.MESH_MAX_SLOTS - 1
	return p.draw_cursor > UNSPLIT
}

@(private)
glass_depth_attachment :: proc "contextless" (p: ^Pass) -> rhi.Depth_Attachment {
	return {texture = p.t.glass_zbuffer, load = .Clear, store = .Store if glass_can_split(p) else .Dont_Care}
}

// Split between complete instances so the command count stays within the pass bound.
@(private = "file")
glass_raster :: proc(p: ^Pass, pass: ^rhi.Render_Pass_Desc, target: ^rhi.Pipeline) {
	r, cmd := p.r, p.cmd
	#assert(RUN_COMMANDS * asset.MESH_MAX_SLOTS <= rhi.MAX_RENDER_PASS_COMMANDS)
	cluster_draws_bind(r, cmd)
	rhi.cmd_begin_render_pass(cmd, pass)
	commands := 0
	run: Translucent_Run
	for entry, k in p.translucent {
		if !translucent_in_layer(entry) {continue}
		needed := RUN_COMMANDS * translucent_draw_room(entry)
		if commands + needed + RUN_COMMANDS > rhi.MAX_RENDER_PASS_COMMANDS {
			translucent_run_end(p, &run)
			rhi.cmd_end_render_pass(cmd)
			for &color in pass.colors[:pass.color_count] {color.load = .Load}
			pass.depth.load = .Load
			rhi.cmd_begin_render_pass(cmd, pass)
			commands = 0
		}
		commands += translucent_entry_draw(p, &run, target, k, translucent_cull(entry, true, p.glass_medium))
	}
	translucent_run_end(p, &run)
	rhi.cmd_end_render_pass(cmd)
}

// The nearest of the glass and the water, 0 without any.
@(private)
layer_nearest :: proc "contextless" (p: ^Pass) -> rhi.Texture {
	if p.draw_water {return p.t.layer_nearest if p.draw_glass else p.t.water_depth}
	return p.t.glass.depth if p.draw_glass else 0
}

// Dry cuts can keep a medium active well above its surface. Only a camera
// near or below that surface can see a back face as an exit.
@(private)
glass_can_exit :: proc "contextless" (p: ^Pass) -> bool {
	return p.glass_medium != 0 && p.frame.camera_position.y <= p.glass_medium_top + GLASS_MEDIUM_NEAR
}

// The nearest water and the nearest glass of each pixel.
@(private)
glass_layer :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	rhi.cmd_timestamp(cmd, "glass layer")
	if !translucent_draws_record(p) || p.draw_glass && glass_can_split(p) && !glass_depth_target(p, true) {
		// While the lists grow, no stage may sample an unwritten layer.
		p.draw_glass, p.draw_water, p.draw_forward = false, false, false
		return
	}
	if p.draw_water {water_depth(p)}
	if !p.draw_glass {return}
	if p.draw_water {rhi.cmd_timestamp(cmd, "glass layer")}
	layered := p.glass_material_layers
	pass := rhi.Render_Pass_Desc{
		color_count = GLASS_BASE_TARGETS + int(layered),
		name = "glass layer", area = {t.width, t.height},
	}
	targets := GLASS_TARGETS
	for &color, i in pass.colors[:pass.color_count] {
		color = {texture = transient_slot(t, targets[i])^, load = .Clear, store = .Store}
	}
	pass.depth = glass_depth_attachment(p)
	Params :: struct {medium, can_exit: u32, pad: [2]u32, cuts: Solid_Cuts}
	params := Params{medium = p.glass_medium, can_exit = u32(glass_can_exit(p)), cuts = p.glass_cuts}
	set_params(cmd, &params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.opaque_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.depth)
	textures_feedback_bind(r, cmd)
	glass_raster(p, &pass, &r.pipelines[glass_layer_pipeline(layered, t.glass_emission)])
	if p.draw_water {layer_split(p, .Nearest)}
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
			commands += translucent_entry_draw(p, &run, stage, k, translucent_cull(entry, i < 2))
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

@(private)
glass_shade :: proc(p: ^Pass, side: Water_Side) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	rhi.cmd_timestamp(cmd, "glass")
	// The layer on this side of the water, and what ends the way behind it.
	near, far := t.glass.depth, rhi.Texture(0)
	if side != .None {
		layer_split(p, .Under if side == .Under else .Over)
		near, far = t.layer_near, t.layer_far
	}
	params, media := glass_params(p)
	params.copy_levels = glass_scene_levels(t)
	params.points = u32(p.use_gi || lights_listed(p.frame) || direct_local_points_needed(r, p))
	params.side = u32(side)
	slot := 1 if side == .Over else 0
	rows := u64(GLASS_DISPATCH_THROUGH + 16 * slot)
	tiles := u64(GLASS_DISPATCH_TILES + 16 * slot)
	snapshot := u64(GLASS_DISPATCH_COPY + GLASS_DISPATCH_LAYER * slot)
	params.slot = u32(slot)
	params.copy_word = u32((snapshot - GLASS_DISPATCH_THROUGH) / 4)
	params.tile_word = u32((tiles - GLASS_DISPATCH_THROUGH) / 4)
	params.tile_list = (GLASS_DISPATCH_SIZE - GLASS_DISPATCH_THROUGH) / 4
	effect := t.glass_effect if p.wet_blend else r.dummy_texture

	rhi.cmd_timestamp(cmd, "glass points")
	light_grid_record(r, cmd)
	rhi.cmd_bind_texture(cmd, SLOT_LIGHT_LISTS, light_grid_lists(r))
	local := rhi.Shader_Constants{} if p.glass_transmits else {GLASS_POINTS_COMP_FRONT}
	if compact_lights(&p.frame, len(r.scene.lights), &r.scene.light_grid) {local += {GLASS_POINTS_COMP_COMPACT}}
	rhi.cmd_bind_pipeline(cmd, pipeline_of(r, .Glass_Points, local, local)^)
	glass_layer_bind(p, media, near)
	set_params(cmd, &params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS6, p.view.glass_dispatch, GLASS_DISPATCH_THROUGH)
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.glass_points)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.glass_probes)
	rhi.cmd_dispatch_indirect(cmd, p.view.glass_dispatch, GLASS_DISPATCH_POINTS)

	if p.wet_blend {
		// Preserve the raw background, then attenuate it before what is blended over it.
		params.snapshot = 3
		glass_snapshot(p, &params, effect, near, far, snapshot + 16)
		rhi.cmd_timestamp(cmd, "glass background")
		params.snapshot = 2
		rhi.cmd_bind_pipeline(cmd, glass_stage(p))
		set_params(cmd, &params)
		rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.scene_copy)
		rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.display)
		rhi.cmd_dispatch_indirect(cmd, p.view.glass_dispatch, rows)
	}
	translucent_forward(p, near, far, true)
	if !p.composed {set_error(r, "glass overflow: %s", rhi.device_error(r.device)); return false}
	if p.blend {side_run(p, .Blend, .Behind, near, far if far != 0 else near)}

	glass_layer_bind(p, media, near)
	params.snapshot = 1
	glass_snapshot(p, &params, effect, near, far, snapshot)
	rhi.cmd_timestamp(cmd, "glass shade")
	modes: rhi.Shader_Constants
	if !p.glass_material_layers {modes += {GLASS_LIGHT_COMP_UNLAYERED}}
	if !p.glass_sheets && p.glass_medium == 0 {modes += {GLASS_LIGHT_COMP_PANES}}
	if p.frame.media.counts.x == 0 {modes += {GLASS_LIGHT_COMP_DRY}}
	if media_even(&p.frame.media) {modes += {GLASS_LIGHT_COMP_EVEN}}
	id := Pipeline_Id.Glass_Light
	if glass_mapped(p) {
		id = .Glass_Mapped
	} else if !p.glass_transmits {
		modes += {GLASS_LIGHT_COMP_FRONT}
	}
	rhi.cmd_bind_pipeline(cmd, pipeline_of(r, id, modes, modes)^)
	set_params(cmd, &params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.glass_points)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, p.view.glass_dispatch, GLASS_DISPATCH_THROUGH)
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.scene_copy)
	rhi.cmd_bind_texture(cmd, SLOT_PASS6, effect)
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.display)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.opaque_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS9, t.glass_probes)
	rhi.cmd_bind_texture(cmd, SLOT_GLASS_DEPTH, t.shadow_atlas.depth if p.frame.sun_maps.x != 0 else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_DIRECT_BLOCKERS, t.composition)
	rhi.cmd_dispatch_indirect(cmd, p.view.glass_dispatch, tiles)
	return true
}

// The stage of glass.comp: without the walks of a water that varies while the view meets none.
@(private)
glass_stage :: proc(p: ^Pass) -> rhi.Pipeline {
	modes := rhi.Shader_Constants{GLASS_COMP_EVEN} if media_even(&p.frame.media) else {}
	return pipeline_of(p.r, .Glass, modes, modes)^
}

@(private)
glass_snapshot :: proc(p: ^Pass, params: ^Glass_Params, effect, near, far: rhi.Texture, snapshot: u64) {
	r, cmd, t := p.r, p.cmd, p.t
	rhi.cmd_timestamp(cmd, "glass snapshot")
	rhi.cmd_bind_pipeline(cmd, glass_stage(p))
	set_params(cmd, params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.display)
	rhi.cmd_bind_texture(cmd, SLOT_PASS6, effect)
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.scene_copy, 0)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.opaque_depth)
	rhi.cmd_bind_texture(cmd, SLOT_GLASS_DEPTH, texture_or_dummy(r, far))
	rhi.cmd_dispatch_indirect(cmd, p.view.glass_dispatch, snapshot)
	if params.copy_levels > 1 {
		glass_scene_levels_record(p, snapshot, params.copy_levels)
		glass_surface_bind(p, t.glass, near)
	}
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
// whole: the groups of the view, those past a level left out by the shader.
@(private)
glass_scene_levels_record :: proc(p: ^Pass, snapshot: u64, levels: u32, whole := false) {
	r, cmd, t := p.r, p.cmd, p.t
	Params :: struct {source_size: [2]i32, first, count: u32}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Glass_Levels])
	offset := snapshot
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
		offset += GLASS_DISPATCH_PAIR
		rhi.cmd_dispatch_indirect(cmd, p.view.glass_dispatch, 0 if whole else offset)
	}
}

// glass_pass.slang Params_Block.
@(private)
Glass_Params :: struct {
	light_budget, points: u32,
	max_distance: f32,
	snapshot, medium: u32,
	layered: u32, // the view has a layer of glass
	medium_row: u32,
	medium_top: f32,
	copy_word, copy_levels, wet_blend: u32,
	tile_word: u32, // of the dispatch of the tiles of the layer, from GLASS_DISPATCH_THROUGH
	tile_list: u32, // of the first tile
	slot: u32, // of the layer among the dispatches: behind the water, then before it
	side: u32, // Water_Side of the layer shaded
	waters: u32, // surfaces of water the view draws
	can_exit: u32, // the camera may see the inside face of the solid it is in
	water_pass: u32, // the layer of the pass is the water
	pad: [2]u32,
	cuts: Solid_Cuts,
	media: Media_Grid,
	water: [WATER_SURFACES_MAX][2]u32, // the row and the instance of each
}

@(private)
glass_params :: proc(p: ^Pass) -> (Glass_Params, rhi.Texture) {
	settings := &p.r.settings
	media, grid := view_media(p)
	return {
		light_budget = settings.light_budget, max_distance = settings.gi_max_distance,
		medium = p.glass_medium, medium_row = p.glass_medium_row,
		medium_top = p.glass_medium_top, layered = u32(p.draw_glass),
		cuts = p.glass_cuts, wet_blend = u32(p.wet_blend), media = grid,
		waters = u32(p.water_count) if p.draw_water else 0, water = water_table(p),
	}, media if media != 0 else p.r.dummy_volume
}

@(private)
glass_surface_bind :: proc(p: ^Pass, layer: Glass_Layer, near: rhi.Texture) {
	cmd := p.cmd
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, p.t.water_depth if p.draw_water else p.r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, layer.surface)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, layer.meta)
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, near)
}

@(private)
glass_layer_bind :: proc(p: ^Pass, media, near: rhi.Texture) {
	r, cmd, t := p.r, p.cmd, p.t
	near := near
	rhi.cmd_bind_texture(cmd, SLOT_MEDIA, media)
	layer := t.glass
	if !p.draw_glass {
		// The eye path still runs when the boundary is outside the frustum.
		layer = {r.dummy_layers, r.dummy_layers, t.opaque_depth, r.dummy_layers}
		near = layer.depth
	}
	rhi.cmd_bind_texture(cmd, SLOT_LAYERS, layer.layers if p.glass_material_layers else r.dummy_layers)
	glass_surface_bind(p, layer, near)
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
	glass_layer_bind(p, media, t.glass.depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.opaque_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS6, r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.display)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.opaque_depth)
	rhi.cmd_bind_texture(cmd, SLOT_GLASS_DEPTH, t.opaque_depth)
	rhi.cmd_bind_pipeline(cmd, glass_stage(p))
	set_params(cmd, &params)
	// Culling the boundary never culls the path from the eye to the scene.
	rhi.cmd_dispatch(cmd, groups(t.width, 8), groups(t.height, 8))
}
