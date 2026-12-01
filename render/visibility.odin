package mirai_render

import "core:math/linalg"
import "core:mem"
import "mirai:render/abi"
import "mirai:rhi"

// The surfaces of a view: the raster of what its cull lists into the
// visibility target (the copy and the triangle nearest at each pixel), and the
// resolve, which evaluates the material of each pixel once into the G-buffer,
// a draw over the view for each class of the pixels of a Surface program, at
// the depth that only they have. The nested
// views of a view take the same way over the pixels their masks gave them.

// The pipelines of the visibility target: of each class, the faces it leaves
// out, whether its pixels are cut and whether its vertices are posed; then the
// same of a nested view, cut by its plane.
@(private)
VISIBILITY_FACES :: 3 // of one side, of its back faces (mirrored), of both sides
@(private)
VISIBILITY_PIPELINES :: VISIBILITY_FACES * 4

// The place of the pipeline of a class among them.
@(private)
class_pipeline :: proc "contextless" (class: u32) -> int {
	at := 2 if class & abi.CLASS_BOTH != 0 else 1 if class & abi.CLASS_FRONT != 0 else 0
	if class & abi.CLASS_TESTED != 0 {at += VISIBILITY_FACES}
	if class & abi.CLASS_POSED != 0 {at += 2 * VISIBILITY_FACES}
	return at
}

@(private)
visibility_pipelines_list :: proc(r: ^Renderer, list: ^Pipeline_List) {
	vertices := [2][4]Shader_Id{
		{.Visibility_Vert, .Visibility_Tested_Vert, .Visibility_Posed_Vert, .Visibility_Posed_Tested_Vert},
		{.Visibility_Nested_Vert, .Visibility_Nested_Tested_Vert, .Visibility_Nested_Posed_Vert, .Visibility_Nested_Posed_Tested_Vert},
	}
	faces := [VISIBILITY_FACES]rhi.Cull_Mode{.Back, .Front, .None}
	for at in 0 ..< 2 * VISIBILITY_PIPELINES {
		nested := at >= VISIBILITY_PIPELINES
		kind := at % VISIBILITY_PIPELINES / VISIBILITY_FACES
		pipeline_graphics_listed(list, r, Pipeline_Id(int(Pipeline_Id.Visibility) + at), {
			vertex = &r.shader_codes[vertices[1 if nested else 0][kind]],
			fragment = &r.shader_codes[.Visibility_Tested_Frag if kind & 1 != 0 else .Visibility_Frag],
			color_formats = {0 = VISIBILITY_FORMAT}, color_count = 1,
			depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater,
			cull = faces[at % VISIBILITY_FACES], name = "visibility of a nested view" if nested else "visibility",
		})
	}
}

// The raster of a phase of the cull into the visibility target, a draw of many
// of each class.
@(private)
visibility_pass :: proc(p: ^Pass, late: bool, depth: rhi.Texture, nested := false, mirrors := false) {
	r, cmd, t := p.r, p.cmd, p.t
	s := &r.scene
	c := &s.cull
	pass := rhi.Render_Pass_Desc{color_count = 1, name = "visibility late" if late else "visibility"}
	pass.colors[0] = {texture = t.visibility, load = .Load if late else .Clear, store = .Store}
	pass.depth = {texture = depth, load = .Load if late || nested else .Clear, store = .Dont_Care if nested else .Store, clear = 0}
	rhi.cmd_begin_render_pass(cmd, &pass)
	if p.draw {
		rhi.cmd_bind_buffer(cmd, SLOT_PASS0, c.lists)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS1, c.moved)
		rhi.cmd_bind_index_buffer(cmd, s.geometry.indices.buffer, 0, short = true)
		draws := u32(len(s.draws.rows))
		phase := u32(1) if late else 0
		for count, class in s.class_draws {
			if count == 0 {continue}
			at := class_pipeline(u32(class))
			// A view that mirrors the world turns the front and the back of what it draws around.
			if mirrors && at % VISIBILITY_FACES < 2 {at += 1 - 2 * (at % VISIBILITY_FACES)}
			rhi.cmd_bind_pipeline(cmd, r.pipelines[Pipeline_Id(int(Pipeline_Id.Nested_Visibility if nested else Pipeline_Id.Visibility) + at)])
			first := abi.DRAWS_FIRST + (c.first_draw[class] + phase * draws) * abi.DRAW_WORDS
			rhi.cmd_draw_indexed_indirect_count(cmd, c.arguments, u64(first) * size_of(u32), u64(phase * CLASSES + u32(class)) * size_of(u32), count, abi.DRAW_WORDS * size_of(u32))
		}
	}
	rhi.cmd_end_render_pass(cmd)
}

// The G-buffer of a view and the formats of its targets, in the order of
// gbuffer_output.slang.
@(private)
GBUFFER_FORMATS :: [Gbuffer_Target]rhi.Format{
	.Image = .RGBA16_Float, .Albedo = .RGBA8_Srgb, .Normal = .RG16_Unorm, .Surface = .RGBA8_Unorm,
	.Extra = .RGBA32_Uint, .Motion = .RG16_Float, .Linear_Depth = .R32_Float,
}
@(private)
GBUFFER_NAMES :: [Gbuffer_Target]string{.Image = "image", .Albedo = "gbuffer albedo", .Normal = "gbuffer normal", .Surface = "gbuffer surface", .Extra = "gbuffer extra", .Motion = "gbuffer motion", .Linear_Depth = "gbuffer depth"}
Gbuffer_Target :: enum u8 {Image, Albedo, Normal, Surface, Extra, Motion, Linear_Depth}
VISIBILITY_FORMAT :: rhi.Format.RG32_Uint

@(private)
gbuffer_targets :: proc(t: ^Targets) -> [Gbuffer_Target]rhi.Texture {
	return {.Image = t.image, .Albedo = t.albedo, .Normal = t.normal, .Surface = t.surface, .Extra = t.extra, .Motion = t.motion, .Linear_Depth = t.linear_depth}
}

// What draws into the G-buffer, without the stages of its pipeline.
@(private)
gbuffer_pipeline :: proc() -> (desc: rhi.Graphics_Pipeline_Desc) {
	for format, target in GBUFFER_FORMATS {desc.color_formats[target] = format}
	desc.color_count = len(Gbuffer_Target)
	return
}

@(private)
gbuffer_pass :: proc(p: ^Pass, name: string, load: rhi.Load_Op) -> (pass: rhi.Render_Pass_Desc) {
	pass = {color_count = len(Gbuffer_Target), name = name}
	for texture, target in gbuffer_targets(p.t) {pass.colors[target] = {texture = texture, load = load, store = .Store}}
	return
}

// The depths of the classes of the programs (program_depth.frag).
PROGRAM_DEPTH_FORMAT :: rhi.Format.D16_Unorm

@(private)
resolve_pipelines_list :: proc(r: ^Renderer, list: ^Pipeline_List) {
	pipeline_graphics_listed(list, r, .Program_Depth, {
		vertex = &r.shader_codes[.Fullscreen_Vert], fragment = &r.shader_codes[.Program_Depth_Frag],
		depth_format = PROGRAM_DEPTH_FORMAT, depth_test = true, depth_write = true, depth_compare = .Always, name = "program depth",
	})
	desc := gbuffer_pipeline()
	desc.vertex, desc.fragment = &r.shader_codes[.Resolve_Vert], &r.shader_codes[.Resolve_Frag]
	desc.depth_format, desc.depth_test, desc.depth_compare = PROGRAM_DEPTH_FORMAT, true, .Equal
	desc.cull, desc.name = .None, "resolve"
	pipeline_graphics_listed(list, r, .Resolve, desc)
	desc.fragment_constants, desc.name = {RESOLVE_FRAG_NESTED}, "resolve of a nested view"
	pipeline_graphics_listed(list, r, .Resolve_Nested, desc)
}

// The classes of the pixels of the programs: those of the largest id, and past them none.
@(private = "file")
resolve_classes :: proc(r: ^Renderer) -> u32 {
	programs: u32 = 1
	for program in renderer_programs(r) {if program.domain == .Surface && program.id < PROGRAM_CAPACITY {programs = max(programs, program.id + 1)}}
	return programs * abi.RESOLVE_CLASSES
}

// The depth of the class of each pixel of the visibility target, and the draw
// of each class with a pixel. detailed: the programs take their detail
// (program_details). rich: every pixel takes the resolve that takes all a copy
// may have.
@(private = "file")
program_depth_record :: proc(p: ^Pass, classes: u32, details: rhi.Buffer, detailed, rich: bool) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	ok, _ := ensure_buffer(r, &r.class_draws, u64(classes) * size_of(Gpu_Draw), {.Storage, .Indirect, .Transfer_Dst}, "draws of the classes")
	if !ok {set_error(r, "draws of the classes: %s", rhi.device_error(r.device)); return false}
	rhi.cmd_fill_buffer(cmd, r.class_draws, 0, u64(classes) * size_of(Gpu_Draw), 0)
	pass := rhi.Render_Pass_Desc{name = "program depth"}
	pass.depth = {texture = t.program_depth, load = .Clear, store = .Store, clear = 0}
	rhi.cmd_begin_render_pass(cmd, &pass)
	if p.draw {
		Params :: struct {classes, detailed, rich, pad0: u32}
		params := Params{classes = classes, detailed = 1 if detailed else 0, rich = 1 if rich else 0}
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Program_Depth])
		set_params(cmd, &params)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS0, r.class_draws)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS1, or_dummy(r, details))
		rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.depth if detailed else r.dummy_texture)
		rhi.cmd_draw(cmd, 3)
	}
	rhi.cmd_end_render_pass(cmd)
	return true
}

// The G-buffer from the visibility target, of the copies of the cull that drew
// it. A nested view resolves its own pixels over those of its view, with no
// depth to take the detail of its programs by. around: of a face of what
// surrounds the eye, whose pixels are few: every one takes the rich resolve and
// none records what it samples.
@(private)
resolve_pass :: proc(p: ^Pass, cull: ^Cull_Buffers, nested: bool, around := false) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	render_zone(r, "material resolve")
	details, detailed := program_details(r, cmd)
	detailed &&= !nested && r.scene.programmed_rows > 0
	classes := resolve_classes(r)
	if !around {rhi.cmd_timestamp(cmd, "program depth")}
	rhi.cmd_bind_buffer(cmd, SLOT_COPIES, cull.copies)
	if !program_depth_record(p, classes, details, detailed, around) {return false}
	if !around {rhi.cmd_timestamp(cmd, "resolve")}
	pass := gbuffer_pass(p, "nested view resolve" if nested else "resolve", .Load if nested else .Clear)
	pass.depth = {texture = t.program_depth, load = .Load, store = .Dont_Care}
	rhi.cmd_begin_render_pass(cmd, &pass)
	if p.draw {
		rhi.cmd_bind_buffer(cmd, SLOT_PASS2, cull.moved)
		// The decals of the view, which a nested view does not show.
		decals := p.decals && !nested
		textures, drawn := decal_textures(p)
		slots := DECAL_SLOTS
		for texture, target in textures {
			held := decals && target in drawn
			rhi.cmd_bind_texture(cmd, slots[target], texture if held else r.dummy_texture)
		}
		textures_feedback_bind(r, cmd)
		resolve_programs_draw(r, cmd, .Resolve_Nested if nested else .Resolve, classes, decals, decals && .Filter in drawn, around)
	}
	rhi.cmd_end_render_pass(cmd)
	return true
}

// The resolve of the materials without a program, then that of each Surface
// program of the scene, with the stage of the program, or with that of
// `target` while the shaders in use have none. The draw of a class without a
// pixel in the view draws nothing. The plain pixels, and off its feedback turn
// a program, take the pipelines without what they spare once they are made
// (textures_feedback_turn). decals: it applies what the decals of the view
// left (decal_buffer.slang), once its pipelines are made.
@(private = "file")
resolve_programs_draw :: proc(r: ^Renderer, cmd: ^rhi.Command_List, id: Pipeline_Id, classes: u32, decals, filtered, around: bool) {
	s := &r.scene
	applied := rhi.Shader_Constants{RESOLVE_FRAG_DECALS} if decals else {}
	Pipelines :: struct {base: ^rhi.Pipeline, spared: [abi.RESOLVE_CLASSES][2]^rhi.Pipeline}
	pipelines := Pipelines{base = pipeline_of(r, id, applied, optional = applied)}
	for &class, k in pipelines.spared {
		for &pipeline, recorded in class {
			spared := rhi.Shader_Constants{}
			if k != abi.RESOLVE_RICH {spared += {RESOLVE_FRAG_PLAIN}}
			if k == abi.RESOLVE_SWAYED {spared += {RESOLVE_FRAG_SWAYED}}
			if recorded == 0 {spared += {RESOLVE_FRAG_QUIET}}
			pipeline = pipeline_of(r, id, applied + spared, optional = applied + spared)
		}
	}
	draw :: proc(r: ^Renderer, cmd: ^rhi.Command_List, pipelines: ^Pipelines, program: u32, filtered, around: bool) {
		for class, k in pipelines.spared {
			if around && k != abi.RESOLVE_RICH {continue}
			rhi.cmd_bind_pipeline(cmd, program_spared(r, pipelines.base, class[1 if !around && textures_feedback_turn(r, program) else 0], program))
			drawn := [4]u32{1 if filtered else 0, 0, 0, 0}
			rhi.cmd_set_constants(cmd, SLOT_DRAW, &drawn, size_of(drawn))
			rhi.cmd_draw_indirect(cmd, r.class_draws, u64(program * abi.RESOLVE_CLASSES + u32(k)) * size_of(Gpu_Draw), 1, size_of(Gpu_Draw))
		}
	}
	draw(r, cmd, &pipelines, 0, filtered, around)
	if s.programmed_rows == 0 {return}
	for program in renderer_programs(r) {
		// A program only blended rows show has no pixel there.
		if program.domain != .Surface || program.id == 0 || program.id * abi.RESOLVE_CLASSES >= classes || s.program_opaque_rows[program.id] == 0 && !s.program_shown_opaque[program.id] {continue}
		draw(r, cmd, &pipelines, program.id, filtered, around)
	}
}

// The surfaces of the view. What the depth pyramid of the frame before hides
// waits: after the early raster, the pyramid of this frame says what of it is
// seen after all, so the image is exact. The pyramid the next frame tests
// against holds the depths of the view alone, before any nested one.
@(private)
pass_geometry :: proc(p: ^Pass) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	s := &r.scene
	pyramid := t.hiz[p.previous] if t.hiz_valid else 0
	p.pyramid_previous = pyramid != 0
	if r.probe.instance > 0 {r.probe.eye = p.camera.position}
	// The batches the GPU fills draw what the Instances stage of this view writes alone.
	if len(s.batch.counts) > 0 && s.values.buffer != 0 {
		for word in s.batch.counts {rhi.cmd_fill_buffer(cmd, s.values.buffer, u64(word) * 4, 4, 0)}
		if stage_asked(r, .Instances) {stage_run(p, .Instances)}
	}
	rhi.cmd_timestamp(cmd, "cull")
	cull_record(p, pyramid)
	rhi.cmd_timestamp(cmd, "visibility")
	visibility_pass(p, false, t.depth)
	if p.draw {
		rhi.cmd_timestamp(cmd, "depth pyramid")
		build_depth_pyramid(p, t.hiz[p.current])
		if pyramid != 0 {
			rhi.cmd_timestamp(cmd, "cull late")
			cull_late_record(p, t.hiz[p.current])
			rhi.cmd_timestamp(cmd, "visibility late")
			visibility_pass(p, true, t.depth)
			// What the late phase drew hides what is behind it in the next frame.
			rhi.cmd_timestamp(cmd, "depth pyramid")
			build_depth_pyramid(p, t.hiz[p.current])
		}
	}
	t.hiz_valid, p.pyramid = p.draw, p.draw
	// What the stats show: the first view of the window, or in a frame without one the first view.
	if p.first && !p.texture || s.cull.shown[p.slot] < 0 {s.cull.shown[p.slot] = s.cull.views if s.cull.views < CULL_VIEWS else -1}
	cull_count(p)
	if p.decals {pass_decals(p)}
	if !resolve_pass(p, &s.cull, false) {return false}
	if p.first && stage_asked(r, .Simulate) {stage_run(p, .Simulate)}
	if stage_asked(r, .Gbuffer) {stage_run(p, .Gbuffer)}
	if !p.texture && s.highlighted > 0 && ensure_highlight_targets(r, t) {
		rhi.cmd_timestamp(cmd, "highlight")
		highlight_pass(p)
	}
	return true
}

// The masks extensions draw in the Mask stage and the G-buffers of the nested
// views they add.
@(private)
pass_nested :: proc(p: ^Pass) -> bool {
	if p.r.pass_count == 0 {return true}
	stage_run(p, .Mask)
	return nested_views_record(p)
}

// What the view sees of the world through a nested view: its frustum carried
// by the transform of the nested view, behind its clip plane.
@(private = "file")
nested_frustum :: proc(frustum: [6]Vec4, nested: ^Nested_View) -> (carried: [6]Vec4) {
	inverse := linalg.inverse(nested.to_world)
	for plane, i in frustum {carried[i] = plane_carried(plane, inverse)}
	if length := linalg.length(nested.clip_plane.xyz); length > 1e-8 {carried[5] = nested.clip_plane / length}
	return
}

// The constants of a nested view, from those of its view.
@(private = "file")
nested_frame :: proc(view: Gpu_Frame, nested: ^Nested_View) -> Gpu_Frame {
	inverse := linalg.inverse(nested.to_world)
	inverse_previous := linalg.inverse(nested.previous)
	f := view
	// The matrices take a point from the eye, which the transform carries with the camera.
	turn, turn_previous := matrix_from_eye(inverse), matrix_from_eye(inverse_previous)
	f.view = f.view * turn
	f.view_proj = f.view_proj * turn
	f.view_proj_unjittered = f.view_proj_unjittered * turn
	f.inv_view_proj = matrix_from_eye(nested.to_world) * f.inv_view_proj
	f.prev_view_proj = f.prev_view_proj * turn_previous
	prev_eye := point_carried(nested.previous, f.prev_eye.xyz)
	f.prev_eye = {prev_eye.x, prev_eye.y, prev_eye.z, 0}
	position := point_carried(nested.to_world, f.camera_position.xyz)
	forward := vector_carried(nested.to_world, f.camera_forward.xyz)
	f.camera_position = {position.x, position.y, position.z, f.camera_position.w}
	f.camera_forward = {forward.x, forward.y, forward.z, f.camera_forward.w}
	f.frustum = nested_frustum(view.frustum, nested)
	for row in ([]^Vec4{&f.eye_du, &f.eye_dv, &f.ray_origin, &f.ray_du, &f.ray_dv}) {
		v := vector_carried(nested.to_world, row.xyz)
		row^ = {v.x, v.y, v.z, 0}
	}
	origin := point_carried(nested.to_world, f.eye_origin.xyz)
	f.eye_origin = {origin.x, origin.y, origin.z, 0}
	eye := point_carried(nested.to_world, f.eye.xyz) if f.eye.w > 0.5 else vector_carried(nested.to_world, f.eye.xyz)
	f.eye = {eye.x, eye.y, eye.z, f.eye.w}
	detail := point_carried(nested.to_world, f.detail_eye.xyz)
	f.detail_eye = {detail.x, detail.y, detail.z, f.detail_eye.w}
	f.depth_plane = plane_carried(f.depth_plane, inverse)
	f.prev_depth_plane = plane_carried(f.prev_depth_plane, inverse_previous)
	f.clip_plane = nested.clip_plane
	f.layers = nested.layers & LAYERS_ALL if nested.layers & LAYERS_ALL != 0 else LAYERS_ALL
	// A mirror or a portal shows the body its view hides.
	f.own = 0
	return f
}

// The G-buffers of the nested views an extension added in the Mask stage.
// Each one is drawn from its own camera into the targets of the view, with a
// depth buffer that lets through the pixels its mask gave it and no other.
@(private = "file")
nested_views_record :: proc(p: ^Pass) -> bool {
	if p.nested_count == 0 {return true}
	r, cmd, t := p.r, p.cmd, p.t
	if !target(r, nil, &t.nested_depth, t.width, t.height, .D32_Float, {.Depth_Target}, "nested view depth", shared = true) {return false}
	rhi.cmd_timestamp(cmd, "nested views")
	for &nested, at in p.nested[:p.nested_count] {
		f := nested_frame(p.frame, &nested)
		constants := rhi.frame_alloc(r.device, u64(r.frame_layout.size), 256)
		if constants.ptr == nil {set_error(r, "nested view constants: %s", rhi.device_error(r.device)); return false}
		mem.copy(constants.ptr, p.constants.ptr, r.frame_layout.size)
		mem.copy(constants.ptr, &f, size_of(Gpu_Frame))
		frame_exposure_copy(p, constants)
		rhi.cmd_bind_transient(cmd, SLOT_FRAME, constants)
		// What the nested camera sees, without the pyramid of the view: its depths are of another camera.
		cull_record(p, 0)
		cull_count(p)
		// Its pixels alone pass the depth test of its draws: the farthest depth where the mask named it, the nearest elsewhere.
		prime := rhi.Render_Pass_Desc{name = "nested view pixels"}
		prime.depth = {texture = t.nested_depth, load = .Clear, store = .Store, clear = 1}
		rhi.cmd_begin_render_pass(cmd, &prime)
		Prime_Params :: struct {index, pad0, pad1, pad2: u32}
		params := Prime_Params{index = u32(at + 1)}
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Nested_Prime])
		set_params(cmd, &params)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.views)
		if nested.rect.z > 0 && nested.rect.w > 0 {
			x, y := clamp(nested.rect.x, 0, i32(t.width)), clamp(nested.rect.y, 0, i32(t.height))
			rhi.cmd_set_scissor(cmd, x, y, u32(clamp(nested.rect.z, 0, i32(t.width) - x)), u32(clamp(nested.rect.w, 0, i32(t.height) - y)))
		}
		rhi.cmd_draw(cmd, 3)
		rhi.cmd_end_render_pass(cmd)
		visibility_pass(p, false, t.nested_depth, nested = true, mirrors = linalg.determinant(linalg.matrix3_from_matrix4(nested.to_world)) < 0)
		if !resolve_pass(p, &r.scene.cull, true) {return false}
	}
	bind_scene_table(p)
	return true
}
