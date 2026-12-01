package mirai_render

import "core:math"
import "core:math/linalg"
import "core:slice"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"

// What blends over the lit image of a view (blend.frag). With something of it
// in view, the Transparency stage records, in order: how far the nearest of
// its surfaces is at each pixel; the media and the Blend stage of extensions
// behind them (Glass_Side); the copy of the image they bend, filter and
// reflect; the surfaces (water, glass), the farthest first, which write their
// depth, their motion and their linear depth; the media in front; the sheets
// (clouds, mist), the farthest first, each in the media before it; and the
// Blend stage in front. And what glass about the eye lets through of the sun,
// from it, before the light (tint.frag).

BLEND_ENTRIES :: 512         // entries a view draws at most, the nearest; those of the sun
TINT_SIDE :: u32(384)        // texels a side of the map of what glass lets through of the sun
TINT_REACH :: f32(24)        // metres from its middle to its sides
TINT_DEPTH :: f32(1024)      // and of depth either side of it
BLEND_SUN_REACH :: f32(26)   // texels about a place its penumbra reads (SUN_REACH of light_tiles.comp)

// An entry of the scene that blends.
@(private)
Blend_Entry :: struct {
	row:     Gpu_Entry,
	program: u32,
	batch:   i32,  // the row of its batch; -1: of an instance alone
	surface: bool, // it may be a surface, and not a sheet
	tints:   bool, // the sun comes through it
	plain:   bool, // its material has no layer but those of MATERIAL_LAYERS_PLAIN
}

@(private)
Blend_Order :: struct {
	entry:    u32,
	distance: f32,
}

@(private)
Blend_State :: struct {
	entries:  [dynamic]Blend_Entry, // of the scene (entries_make)
	order:    [dynamic]Blend_Order, // those of the view being recorded, in their order
	list:     Entry_List,
	tint:     rhi.Texture,
	tint_depth: rhi.Texture,
}

@(private)
blend_init :: proc(r: ^Renderer) {
	b := &r.scene.blend
	b.entries = make([dynamic]Blend_Entry, r.allocator)
	b.order = make([dynamic]Blend_Order, r.allocator)
	b.list.runs = make([dynamic]Entry_Run, r.allocator)
}

@(private)
blend_destroy :: proc(r: ^Renderer) {
	b := &r.scene.blend
	for buffer in ([]rhi.Buffer{b.list.entries, b.list.shapes, b.list.arguments}) {if buffer != 0 {rhi.buffer_destroy(r.device, buffer)}}
	for texture in ([]rhi.Texture{b.tint, b.tint_depth}) {if texture != 0 {rhi.texture_destroy(r.device, texture)}}
	delete(b.entries); delete(b.order); delete(b.list.runs)
	b^ = {}
}

// The slots of an instance that blend, of each of count instances from the one
// at `instance`.
@(private)
blend_entries :: proc(r: ^Renderer, inst: ^Gpu_Instance, instance, count: u32, batch: i32, slots: []Entry_Slot) -> bool {
	s := &r.scene
	for slot in slots {
		if !alpha_blended(slot.shown.alpha_mode) {continue}
		mesh := inst.meta.x & INSTANCE_MESH_MASK
		draw := mesh_draws(r, mesh, slot.chain, slot.slot, 0)
		if draw == GPU_NONE {return false}
		glass := slot.shown.transmission > 0
		layers := transmute(asset.Material_Layers)slot.shown.layers
		unlit := asset.Material_Layer.Unlit in layers
		entry := Blend_Entry{
			row = {chain = s.meshes[mesh].chain_first + slot.chain, draw = draw, material = slot.row, base = slot.row},
			program = slot.shown.program_id, batch = batch, tints = glass && inst.meta.x & INSTANCE_UNSHADOWED == 0,
			plain = layers - {.Unlit, .Diffuse_Transmission} == {}, surface = glass || slot.shown.program_id != 0 || !unlit && slot.shown.roughness < 0.5,
		}
		for at in instance ..< instance + count {
			entry.row.instance = at
			if _, error := append(&s.blend.entries, entry); error != nil {return false}
		}
	}
	return true
}

@(private = "file")
blend_bounds :: proc "contextless" (s: ^Scene_State, e: ^Blend_Entry) -> (low, high: Vec3) {
	inst := &s.instances[e.row.instance] if e.batch < 0 else &s.batch.rows[e.batch]
	return inst.bounds_min, inst.bounds_max.xyz
}

// What the entries of b.order, in that order, draw: their rows, their runs, and
// their levels and draws in the view whose constants are bound.
@(private = "file")
blend_record :: proc(p: ^Pass, pyramid: rhi.Texture) -> bool {
	r, cmd := p.r, p.cmd
	b := &r.scene.blend
	list := &b.list
	count := u32(len(b.order))
	if count == 0 {return false}
	ok, _ := ensure_buffer(r, &list.entries, BLEND_ENTRIES * size_of(Gpu_Entry), {.Storage, .Transfer_Dst}, "blended entries")
	if ok {ok, _ = ensure_buffer(r, &list.shapes, BLEND_ENTRIES * size_of(u32), {.Storage}, "levels of the blended entries")}
	if ok {ok, _ = ensure_buffer(r, &list.arguments, BLEND_ENTRIES * abi.DRAW_WORDS * size_of(u32), {.Storage, .Indirect}, "draws of the blended entries")}
	rows := rhi.frame_alloc(r.device, u64(count) * size_of(Gpu_Entry), 16)
	if !ok || rows.ptr == nil {set_error(r, "blended entries: %s", rhi.device_error(r.device)); return false}
	clear(&list.runs)
	for o, k in b.order {
		e := &b.entries[o.entry]
		([^]Gpu_Entry)(rows.ptr)[k] = e.row
		if n := len(list.runs); n > 0 && list.runs[n - 1].program == e.program && list.runs[n - 1].plain == e.plain {list.runs[n - 1].count += 1} else {append(&list.runs, Entry_Run{program = e.program, first = u32(k), count = 1, plain = e.plain})}
	}
	rhi.cmd_copy_buffer(cmd, rows.buffer, rows.offset, list.entries, 0, u64(count) * size_of(Gpu_Entry))
	entries_dispatch(p, list, count, pyramid, false)
	return true
}

// The entries the view shows, the farthest first. False where none does.
@(private)
blend_view :: proc(p: ^Pass) -> bool {
	s := &p.r.scene
	b := &s.blend
	clear(&b.order)
	if !p.draw || view_inspected(p.inspection) || reserve(&b.order, len(b.entries)) != nil {return false}
	for &e, k in b.entries {
		low, high := blend_bounds(s, &e)
		outside := false
		for plane in p.frame.frustum {
			corner := Vec3{high.x if plane.x >= 0 else low.x, high.y if plane.y >= 0 else low.y, high.z if plane.z >= 0 else low.z}
			outside ||= linalg.dot(plane.xyz, corner) + plane.w < 0
		}
		if !outside {append(&b.order, Blend_Order{u32(k), linalg.length((low + high) * 0.5 - p.camera.position)})}
	}
	slice.sort_by(b.order[:], proc(x, y: Blend_Order) -> bool {return x.distance > y.distance || x.distance == y.distance && x.entry < y.entry})
	if over := len(b.order) - BLEND_ENTRIES; over > 0 {remove_range(&b.order, 0, over)}
	return len(b.order) > 0
}

@(private = "file")
blend_draw :: proc(p: ^Pass, id: Pipeline_Id, programs := true, plain: Pipeline_Id = {}) {
	r, cmd := p.r, p.cmd
	list := &r.scene.blend.list
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, list.entries)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, list.shapes)
	rhi.cmd_bind_index_buffer(cmd, r.scene.geometry.indices.buffer, 0, short = true)
	for run in list.runs {
		rhi.cmd_bind_pipeline(cmd, program_graphics(r, &r.pipelines[plain if run.plain && plain != {} else id], run.program if programs else 0))
		medium := p.medium_reach
		set_params(cmd, &medium)
		entry_run_draw(cmd, list, run)
	}
}

// What the surfaces and the sheets read of the view.
@(private = "file")
blend_bind :: proc(p: ^Pass) {
	cmd, t := p.cmd, p.t
	light_bind(p)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.linear_depth_behind)
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.scene_before)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.scene_before_depth)
	rhi.cmd_bind_texture(cmd, SLOT_MEDIUM, p.medium if p.medium != 0 else p.r.dummy_volume)
	textures_feedback_bind(p.r, cmd)
}

// The media and the dispatches of extensions over the lit image of a side of what blends.
@(private)
pass_lit :: proc(p: ^Pass) {
	if p.r.pass_count > 0 && !view_inspected(p.inspection) {stage_run(p, .Lit)}
}

// The cells of the levels of the sun what blends in the view may read, whose
// places are not those of its depth (sun_shown of light_lists.slang).
@(private)
blend_shown :: proc(p: ^Pass, light: ^Gpu_Light_Frame) -> (shown: [SUN_LEVELS * abi.SUN_SHOWN]u32) {
	s := &p.r.scene
	if light.sun_right.w <= 0 {return}
	for &e in s.blend.entries {
		low, high := blend_bounds(s, &e)
		center, half := (low + high) * 0.5, (high - low) * 0.5
		outside := false
		for plane in p.frame.frustum {outside ||= linalg.dot(plane.xyz, center) + linalg.dot(linalg.abs(plane.xyz), half) + plane.w < 0}
		if outside {continue}
		at := [2]f32{linalg.dot(center, light.sun_right.xyz), linalg.dot(center, light.sun_above.xyz)}
		spread := [2]f32{linalg.dot(half, linalg.abs(light.sun_right.xyz)), linalg.dot(half, linalg.abs(light.sun_above.xyz))}
		for k in u32(0) ..< SUN_LEVELS {
			texel := light.sun_right.w * f32(u32(1) << k)
			scale := f32(abi.SUN_SHOWN) / (texel * light.sun_above.w)
			from := (at - light.sun_levels[k].xy - spread - BLEND_SUN_REACH * texel) * scale + 0.5 * abi.SUN_SHOWN
			to := (at - light.sun_levels[k].xy + spread + BLEND_SUN_REACH * texel) * scale + 0.5 * abi.SUN_SHOWN
			if to.x < 0 || to.y < 0 || from.x >= abi.SUN_SHOWN || from.y >= abi.SUN_SHOWN {continue}
			a, b := linalg.max(from, [2]f32{}), linalg.min(to, [2]f32{abi.SUN_SHOWN - 1, abi.SUN_SHOWN - 1})
			bits := u32((u64(2) << u32(u32(b.x) - u32(a.x))) - 1) << u32(a.x)
			for y in u32(a.y) ..= u32(b.y) {shown[k * abi.SUN_SHOWN + y] |= bits}
		}
	}
	return
}

// The Transparency stage of a view.
@(private)
pass_transparent :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	distortion_targets_settle(r, t)
	drawn := r.pipelines[.Blend_Surfaces] != 0 && blend_view(p)
	drawn &&= target(r, nil, &t.blend_depth, t.width, t.height, .R32_Float, {.Color_Target, .Sampled}, "blend depth", shared = true) &&
		target(r, nil, &t.blend_test, t.width, t.height, .D32_Float, {.Depth_Target}, "blend depth test", shared = true) &&
		target(r, nil, &t.linear_depth_behind, t.width, t.height, .R32_Float, {.Sampled, .Transfer_Dst}, "opaque linear depth", shared = true) &&
		blend_record(p, t.hiz[p.current] if p.pyramid else 0)
	if drawn {
		// What the surfaces take the place of.
		rhi.cmd_copy_texture(cmd, t.linear_depth, t.linear_depth_behind)
		rhi.cmd_timestamp(cmd, "blend depth")
		pass := rhi.Render_Pass_Desc{color_count = 1, name = "blend depth"}
		pass.colors[0] = {texture = t.blend_depth, load = .Clear, store = .Store}
		pass.depth = {texture = t.blend_test, load = .Clear, store = .Dont_Care}
		rhi.cmd_begin_render_pass(cmd, &pass)
		rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.linear_depth_behind)
		blend_draw(p, .Blend_Depth, false)
		rhi.cmd_end_render_pass(cmd)
		p.glass = .Behind
		pass_lit(p)
		if p.blend {
			stage_run(p, .Blend)
			distortion_apply(p)
		}
		p.glass = .Front
	}
	if !view_inspected(p.inspection) {
		scene_before_record(p)
		if drawn {
			rhi.cmd_timestamp(cmd, "blend")
			pass := rhi.Render_Pass_Desc{color_count = 4, name = "blended surfaces"}
			pass.colors[0] = {texture = t.image, load = .Load, store = .Store}
			pass.colors[1] = {texture = t.reactive, load = .Load if p.blended else .Clear, store = .Store}
			pass.colors[2] = {texture = t.motion, load = .Load, store = .Store}
			pass.colors[3] = {texture = t.linear_depth, load = .Load, store = .Store}
			pass.depth = {texture = t.depth, load = .Load, store = .Store}
			rhi.cmd_begin_render_pass(cmd, &pass)
			blend_bind(p)
			blend_draw(p, .Blend_Surfaces, plain = .Blend_Surfaces_Plain)
			rhi.cmd_end_render_pass(cmd)
			p.blended = true
		}
	}
	pass_lit(p)
	if drawn {
		rhi.cmd_timestamp(cmd, "sheets")
		pass := rhi.Render_Pass_Desc{color_count = 2, name = "sheets"}
		pass.colors[0] = {texture = t.image, load = .Load, store = .Store}
		pass.colors[1] = {texture = t.reactive, load = .Load, store = .Store}
		pass.depth = {texture = t.depth, load = .Load, store = .Store}
		rhi.cmd_begin_render_pass(cmd, &pass)
		blend_bind(p)
		blend_draw(p, .Blend_Sheets, plain = .Blend_Sheets_Plain)
		rhi.cmd_end_render_pass(cmd)
	}
	if p.blend {
		stage_run(p, .Blend)
		distortion_apply(p)
	}
	p.glass = .All
	t.distorted = p.distortion_drawn
	// Without what blends the mask of the frame is zero, as a pass that replaces the Resolve stage reads it.
	if p.blended {t.reactive_drawn = true} else if t.reactive_drawn {
		clear_textures(cmd, t.reactive)
		t.reactive_drawn = false
	}
}

// What the glass about the eye lets through of the sun, the nearest the sun of
// each texel, into the constants of the light. Nothing where there is no glass.
@(private)
pass_tint :: proc(p: ^Pass, light: ^Gpu_Light_Frame, toward: Vec3) {
	r, cmd := p.r, p.cmd
	s := &r.scene
	b := &s.blend
	clear(&b.order)
	if !p.draw || r.pipelines[.Tint] == 0 || reserve(&b.order, len(b.entries)) != nil {return}
	right, above := map_axes(toward)
	eye := p.camera.position
	texel := 2 * TINT_REACH / f32(TINT_SIDE)
	middle := [2]f32{math.round(linalg.dot(eye, right) / texel) * texel, math.round(linalg.dot(eye, above) / texel) * texel}
	for &e, k in b.entries {
		if !e.tints || len(b.order) == BLEND_ENTRIES {continue}
		low, high := blend_bounds(s, &e)
		center, radius := (low + high) * 0.5, linalg.length(high - low) * 0.5
		if abs(linalg.dot(center, right) - middle.x) - radius > TINT_REACH || abs(linalg.dot(center, above) - middle.y) - radius > TINT_REACH {continue}
		append(&b.order, Blend_Order{u32(k), 0})
	}
	if len(b.order) == 0 {return}
	if b.tint == 0 {
		b.tint = rhi.texture_create(r.device, {width = TINT_SIDE, height = TINT_SIDE, format = .RGBA16_Float, usage = {.Sampled, .Color_Target}, name = "sun through glass"})
		b.tint_depth = rhi.texture_create(r.device, {width = TINT_SIDE, height = TINT_SIDE, format = .D32_Float, usage = {.Depth_Target}, name = "sun through glass depth"})
	}
	if b.tint == 0 || b.tint_depth == 0 {set_error(r, "sun through glass: %s", rhi.device_error(r.device)); return}
	place := right * middle.x + above * middle.y + toward * (linalg.dot(eye, toward) + TINT_DEPTH)
	up := Vec3{0, 0, 1} if abs(toward.y) > 0.99 else Vec3{0, 1, 0}
	camera := Camera{position = place, forward = -toward, up = up, projection = .Orthographic, height = 2 * TINT_REACH, near = 1, far = 2 * TINT_DEPTH}
	view, proj, forward := camera_matrices(camera, 1, camera.far)
	view = matrix_from_eye(view)
	f := p.frame
	detail_eye, detail_footprint := f.detail_eye, f.detail_footprint
	f.view, f.proj, f.view_proj, f.view_proj_unjittered, f.inv_view_proj = view, proj, proj * view, proj * view, linalg.inverse(proj * view)
	f.jitter = {}
	f.camera_position = {place.x, place.y, place.z, camera.near}
	f.camera_forward = {forward.x, forward.y, forward.z, camera.far}
	f.frustum = frustum_from_eye(proj * view, place)
	f.resolution, f.inv_resolution = {f32(TINT_SIDE), f32(TINT_SIDE)}, {1 / f32(TINT_SIDE), 1 / f32(TINT_SIDE)}
	frame_view_constants(&f, camera, view, proj, proj, forward, f32(TINT_SIDE))
	f.detail_eye, f.detail_footprint = detail_eye, detail_footprint
	constants := frame_constants(r, f)
	if constants.ptr == nil {return}
	rhi.cmd_timestamp(cmd, "sun through glass")
	rhi.cmd_bind_transient(cmd, SLOT_FRAME, constants)
	if blend_record(p, 0) {
		pass := rhi.Render_Pass_Desc{color_count = 1, name = "sun through glass"}
		pass.colors[0] = {texture = b.tint, load = .Clear, store = .Store, clear = {1, 1, 1, min(f32)}}
		pass.depth = {texture = b.tint_depth, load = .Clear, store = .Dont_Care, clear = 0}
		rhi.cmd_begin_render_pass(cmd, &pass)
		textures_feedback_bind(r, cmd)
		blend_draw(p, .Tint)
		rhi.cmd_end_render_pass(cmd)
		light.tint_right, light.tint_above = {right.x, right.y, right.z, middle.x}, {above.x, above.y, above.z, middle.y}
		light.tint_reach = {TINT_REACH, f32(TINT_SIDE), 0, 0}
	}
	rhi.cmd_bind_transient(cmd, SLOT_FRAME, p.constants)
}

@(private)
blend_pipelines_list :: proc(r: ^Renderer, list: ^Pipeline_List) {
	surfaces := rhi.Graphics_Pipeline_Desc{
		vertex = &r.shader_codes[.Blend_Vert], fragment = &r.shader_codes[.Blend_Frag], color_count = 4,
		color_formats = {0 = .RGBA16_Float, 1 = .R8_Unorm, 2 = .RG16_Float, 3 = .R32_Float}, blend = {0 = .Premultiplied, 1 = .Premultiplied},
		depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater, cull = .None, name = "blended surfaces",
	}
	pipeline_graphics_listed(list, r, .Blend_Surfaces, surfaces)
	surfaces.fragment_constants = {BLEND_FRAG_PLAIN}
	pipeline_graphics_listed(list, r, .Blend_Surfaces_Plain, surfaces)
	sheets := surfaces
	sheets.color_count, sheets.depth_write, sheets.name = 2, false, "sheets"
	sheets.fragment_constants = {BLEND_FRAG_SHEETS}
	pipeline_graphics_listed(list, r, .Blend_Sheets, sheets)
	sheets.fragment_constants = {BLEND_FRAG_SHEETS, BLEND_FRAG_PLAIN}
	pipeline_graphics_listed(list, r, .Blend_Sheets_Plain, sheets)
	pipeline_graphics_listed(list, r, .Blend_Depth, {
		vertex = &r.shader_codes[.Blend_Vert], fragment = &r.shader_codes[.Blend_Depth_Frag], color_count = 1, color_formats = {0 = .R32_Float},
		depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater, cull = .None, name = "blend depth",
	})
	pipeline_graphics_listed(list, r, .Tint, {
		vertex = &r.shader_codes[.Blend_Vert], fragment = &r.shader_codes[.Tint_Frag], color_count = 1, color_formats = {0 = .RGBA16_Float},
		depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater, cull = .None, name = "sun through glass",
	})
}
