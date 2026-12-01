package mirai_render

import "core:math/linalg"
import "mirai:render/abi"
import "mirai:rhi"

// What surrounds the eye: the scene drawn from it into the six faces of a cube,
// two opposite ones a frame, as a view draws its own (its resolve is that of
// the view), then lit (around.comp): what a ray that leaves the view meets, and
// the light that comes back from what hides the sky. The first view of a frame
// draws it and the others read it.

AROUND_REACH :: f32(600)  // metres about the eye it holds
AROUND_KEEP :: f32(6)     // texels across the smallest copy it holds
AROUND_ERROR :: f32(2)    // texels an error of a mesh may span in it
AROUND_NEAR :: f32(0.1)
AROUND_NEAREST :: f32(8)  // metres: what is nearer is as detailed as at them, for what is read of it is wide
AROUND_JUMP :: f32(4)     // metres the eye moves in a frame from which none of its faces stands

// Of the targets of its faces.
@(private)
AROUND_NAMES :: [Gbuffer_Target]string{.Image = "around image", .Albedo = "around base color", .Normal = "around normal", .Surface = "around surface", .Extra = "around extra", .Motion = "around motion", .Linear_Depth = "around linear depth"}

@(private)
Around :: struct {
	view:      View_State,   // of a face: its targets, which no view shares, for they are written between its G-buffer and its light
	atlas:     rhi.Texture,  // around.slang
	nearness:  rhi.Texture,
	colors, normals, emissions: rhi.Texture, // of its first level, as the resolve left it
	eyes:      [3]Vec4,      // of each two opposite faces, where they were drawn from; w 1 where they were
	turn:      int,          // of them, those this frame draws
	world:     u64,          // what they are of
	origin:    Vec3,
	drawn:     bool,         // this frame, by the view being recorded
}

@(private)
around_destroy :: proc(r: ^Renderer, a: ^Around) {
	destroy_targets(r, &a.view.targets)
	for t in ([]rhi.Texture{a.atlas, a.nearness, a.colors, a.normals, a.emissions}) {if t != 0 {rhi.texture_destroy(r.device, t)}}
	a^ = {}
}

@(private = "file")
around_ready :: proc(r: ^Renderer, cmd: ^rhi.Command_List, a: ^Around) -> bool {
	width, height := u32(3 * abi.AROUND_SIDE), u32(2 * abi.AROUND_SIDE)
	ok := true
	made := a.atlas == 0
	texture :: proc(r: ^Renderer, t: ^rhi.Texture, width, height: u32, format: rhi.Format, name: string) -> bool {
		if t^ == 0 {t^ = rhi.texture_create(r.device, {width = width, height = height, format = format, usage = {.Sampled, .Storage, .Color_Target}, name = name})}
		return t^ != 0
	}
	ok &&= texture(r, &a.atlas, width, height + height / 2, .RGBA16_Float, "around")
	ok &&= texture(r, &a.nearness, width, height, .R16_Float, "around nearness")
	ok &&= texture(r, &a.colors, width, height, .RGBA8_Unorm, "around colors")
	ok &&= texture(r, &a.normals, width, height, .RG16_Unorm, "around normals")
	ok &&= texture(r, &a.emissions, width, height, .RGBA16_Float, "around emissions")
	if !ok {set_error(r, "what surrounds the eye: %s", rhi.device_error(r.device)); return false}
	if made {
		clear_textures(cmd, a.atlas, a.nearness)
	}
	t := &a.view.targets
	t.width, t.height, t.output_width, t.output_height = abi.AROUND_SIDE, abi.AROUND_SIDE, abi.AROUND_SIDE, abi.AROUND_SIDE
	return geometry_targets(r, t, around = true)
}

// The faces the view draws of what surrounds its eye, and what their cull takes
// and the passes that light read of where each was drawn from.
@(private)
around_place :: proc(p: ^Pass, light: ^Gpu_Light_Frame) {
	r := p.r
	a := &r.scene.lighting.around
	params := &r.scene.maps.params
	q := &r.settings
	if !q.bounce && q.reflections == 0 {
		a.drawn, a.eyes = false, {}
		return
	}
	a.drawn = p.draw && (p.first || p.texture && r.scene.lighting.around.atlas == 0) && around_ready(r, p.cmd, a)
	if a.drawn {
		eye := p.camera.position
		moved := a.origin - r.origin
		if a.world != r.world_key || linalg.distance(a.eyes[a.turn].xyz + moved, eye) > AROUND_JUMP {a.eyes = {}}
		for &e in a.eyes {e.xyz += moved}
		a.world, a.origin = r.world_key, r.origin
		a.turn = (a.turn + 1) % 3
		a.eyes[a.turn] = {eye.x, eye.y, eye.z, 1}
		params.around = 3 << u32(2 * a.turn)
		params.around_eye = {eye.x, eye.y, eye.z, AROUND_REACH}
		params.around_detail = {2.0 / f32(abi.AROUND_SIDE), AROUND_ERROR, AROUND_KEEP, AROUND_NEAREST}
	}
	light.around_eyes = a.eyes
	light.around = {params.around, 0, 0, 0}
}

// The view of a face (around_axes of around.slang).
@(private = "file")
around_view :: proc(p: ^Pass, face: u32) -> bool {
	r := p.r
	sign := f32(-1) if face & 1 != 0 else 1
	axis := face >> 1
	forward := Vec3{sign if axis == 0 else 0, sign if axis == 1 else 0, sign if axis == 2 else 0}
	p.camera = Camera{position = p.camera.position, forward = forward, up = {0, 0, 1} if axis == 1 else {0, 1, 0}, fov_y = 90, near = AROUND_NEAR, far = AROUND_REACH, layers = p.camera.layers}
	view, proj, along := camera_matrices(p.camera, 1)
	view = matrix_from_eye(view)
	view_proj := proj * view
	eye := p.camera.position
	f := &p.frame
	f.view, f.proj, f.view_proj, f.inv_view_proj, f.view_proj_unjittered, f.prev_view_proj = view, proj, view_proj, linalg.inverse(view_proj), view_proj, view_proj
	f.camera_position = {eye.x, eye.y, eye.z, p.camera.near}
	f.camera_forward = {along.x, along.y, along.z, p.camera.far}
	f.frustum = frustum_from_eye(view_proj, eye)
	f.resolution, f.inv_resolution = abi.AROUND_SIDE, 1.0 / abi.AROUND_SIDE
	f.jitter = {}
	f.texturing.x = 0
	f.flags &~= FRAME_FLAG_NESTED
	frame_view_constants(f, p.camera, view, proj, proj, along, abi.AROUND_SIDE)
	f.prev_depth_plane, f.prev_eye = f.depth_plane, {eye.x, eye.y, eye.z, 0}
	p.constants = frame_constants(r, f^)
	return p.constants.ptr != nil
}

// The two faces of the frame: each is rastered and resolved as a view, and goes
// to its square.
@(private)
around_draw :: proc(p: ^Pass) -> bool {
	r, cmd := p.r, p.cmd
	a := &r.scene.lighting.around
	if !a.drawn {return true}
	rhi.cmd_timestamp(cmd, "around draw")
	for side in u32(0) ..< 2 {
		face := u32(2 * a.turn) + side
		q := p^
		q.t, q.view, q.decals, q.nested_count, q.inspection = &a.view.targets, &a.view, false, 0, {}
		if !around_view(&q, face) {set_error(r, "what surrounds the eye: %s", rhi.device_error(r.device)); return false}
		bind_scene_table(&q)
		t := q.t
		pass := rhi.Render_Pass_Desc{color_count = 1, name = "around"}
		pass.colors[0] = {texture = t.visibility, load = .Clear, store = .Store}
		pass.depth = {texture = t.depth, load = .Clear, store = .Store, clear = 0}
		rhi.cmd_begin_render_pass(cmd, &pass)
		map_draws(&q, abi.MAP_TARGET_AROUND + side, .Visibility)
		rhi.cmd_end_render_pass(cmd)
		if !resolve_pass(&q, &r.scene.maps.cull, false, true) {return false}
		Params :: struct {level, face, pad0, pad1: u32}
		params := Params{face = face}
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Around_Take])
		set_params(cmd, &params)
		for texture, slot in ([9]rhi.Texture{t.albedo, t.normal, t.surface, t.linear_depth, t.image, a.colors, a.normals, a.emissions, a.nearness}) {rhi.cmd_bind_texture(cmd, SLOT_PASS0 + u32(slot), texture)}
		rhi.cmd_dispatch(cmd, groups(abi.AROUND_SIDE, 8), groups(abi.AROUND_SIDE, 8))
	}
	return true
}

// The light of the faces of the frame, their smaller levels, and the mean of it all.
@(private)
around_light :: proc(p: ^Pass) {
	r, cmd := p.r, p.cmd
	a := &r.scene.lighting.around
	if !a.drawn {return}
	rhi.cmd_timestamp(cmd, "around light")
	Params :: struct {level, face, pad0, pad1: u32}
	for side in u32(0) ..< 2 {
		params := Params{face = u32(2 * a.turn) + side}
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Around])
		set_params(cmd, &params)
		for texture, slot in ([5]rhi.Texture{a.atlas, a.colors, a.normals, a.emissions, a.nearness}) {rhi.cmd_bind_texture(cmd, SLOT_PASS0 + u32(slot), texture)}
		rhi.cmd_dispatch(cmd, groups(abi.AROUND_SIDE, 8), groups(abi.AROUND_SIDE, 8))
	}
	rhi.cmd_bind_texture(cmd, SLOT_AROUND, r.dummy_texture)
	for level in u32(1) ..< abi.AROUND_LEVELS {
		params := Params{level = level}
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Around_Half])
		set_params(cmd, &params)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, a.atlas)
		rhi.cmd_dispatch(cmd, groups(u32(3 * abi.AROUND_SIDE) >> level, 8), groups(u32(2 * abi.AROUND_SIDE) >> level, 8))
	}
	params := Params{}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Around_Mean])
	set_params(cmd, &params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, a.atlas)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, r.scene.lighting.sky_light)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, a.colors)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, a.nearness)
	rhi.cmd_bind_buffer(cmd, SLOT_SKY_LIGHT, r.scene.lighting.sky_light)
	rhi.cmd_dispatch(cmd, 1)
}
