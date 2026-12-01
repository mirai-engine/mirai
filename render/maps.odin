package mirai_render

import "core:math"
import "core:math/linalg"
import "mirai:render/abi"
import "mirai:rhi"

// The maps of depth that light a view, drawn again by each view of each frame:
// the levels of the sun about its eye and the directions of the sky, squares
// of one atlas, and the faces of the local lights, of another. One cull makes
// the lists of them all, and of what surrounds the eye (around.odin), from the
// items the view is culled from (cull.slang, MIRAI_CULL_MAPS); a vertex places
// a copy in the square of its face, so an atlas is one pass. Nothing of the
// frame before.

SUN_LEVELS :: abi.SUN_LEVELS // each twice as wide as the one before
SKY_TURNS :: abi.SKY_TURNS   // directions of the sky
SUN_NEAREST :: f32(16)       // metres from the middle of the finest level of the sun to its sides, more where all of them reach no farther than Settings.sun_distance (sun_nearest)
SUN_DEPTH :: f32(1500)       // metres a map takes toward its light from its middle, and as many away from it
SKY_REACH :: f32(64)         // metres from its middle to its sides
SKY_ABOUT :: f32(76)         // metres about the eye what may hide the sky is taken from
SKY_KEEP :: f32(5)           // texels across the smallest caster it holds
SKY_ERROR :: f32(2)          // texels an error may span in it

// A face of a map (maps.slang).
Gpu_Map_Face :: struct {
	x, y, z, w: Vec4, // the rows that take a place from its eye to the clip space of the face
	eye:        Vec4, // w the metres of a texel: of an orthographic face, or of one a metre away
	square:     Vec4, // of the atlas: scale xy, offset zw
}

// Params_Block of cull.slang, of the maps.
@(private)
Map_Params :: struct {
	using cull:     Cull_Params,
	sun, around, rows, groups: u32,
	sun_right, sun_above, sun_toward: Vec4,
	sun_levels:     [SUN_LEVELS]Vec4,
	sky, sky_detail, around_eye, around_detail: Vec4,
	copies, pad0, pad1, pad2: u32,
}

@(private)
Map_State :: struct {
	cull:    Cull_Buffers,
	faces:   rhi.Buffer,  // Gpu_Map_Face: of the sun, of the sky and of the local lights
	atlas:   rhi.Texture, // of the sun and the sky
	side:    u32,         // texels a side of a level of the sun there
	sky_side: u32,        // and of the map of a direction of the sky
	params:  Map_Params,  // of the view being recorded
	counted: [rhi.MAX_FRAMES_IN_FLIGHT]bool, // the readback of a slot holds what the last view of its frame counted
}

@(private)
MAP_FACES_LIGHTS :: SUN_LEVELS + SKY_TURNS // the first face of the local lights

@(private)
MAP_PIPELINES :: VISIBILITY_FACES * 4

@(private)
maps_destroy :: proc(r: ^Renderer) {
	m := &r.scene.maps
	cull_buffers_destroy(r, &m.cull)
	if m.faces != 0 {rhi.buffer_destroy(r.device, m.faces)}
	if m.atlas != 0 {rhi.texture_destroy(r.device, m.atlas)}
	m^ = {}
}

@(private)
map_pipelines_list :: proc(r: ^Renderer, list: ^Pipeline_List) {
	vertices := [4]Shader_Id{.Map_Vert, .Map_Tested_Vert, .Map_Posed_Vert, .Map_Posed_Tested_Vert}
	faces := [VISIBILITY_FACES]rhi.Cull_Mode{.Back, .Front, .None}
	for at in 0 ..< MAP_PIPELINES {
		kind := at / VISIBILITY_FACES
		desc := rhi.Graphics_Pipeline_Desc{
			vertex = &r.shader_codes[vertices[kind]], fragment = &r.shader_codes[.Map_Tested_Frag if kind & 1 != 0 else .Map_Frag],
			depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater,
			cull = faces[at % VISIBILITY_FACES], name = "map",
		}
		id := Pipeline_Id(int(Pipeline_Id.Map) + at)
		pipeline_listed(list, {id = id, target = &r.pipelines[id], shaders = {vertices[kind], .Map_Tested_Frag if kind & 1 != 0 else .Map_Frag}, clip = true, graphics = true, desc = desc})
	}
}

// The buffers of the maps and the atlas of the sun and the sky, once a frame.
@(private)
maps_prepare :: proc(r: ^Renderer, cmd: ^rhi.Command_List) -> bool {
	s := &r.scene
	m := &s.maps
	side, sky := max(r.settings.sun_side, 256), r.settings.sky_side
	if m.atlas != 0 && (m.side != side || m.sky_side != sky) {
		rhi.texture_destroy(r.device, m.atlas)
		m.atlas = 0
	}
	if m.atlas == 0 {
		m.atlas = rhi.texture_create(r.device, {width = SUN_LEVELS / 2 * side, height = 2 * side + sky, format = .D32_Float, usage = {.Sampled, .Depth_Target}, name = "sun and sky maps"})
		m.side, m.sky_side = side, sky
	}
	ok, _ := ensure_buffer(r, &m.faces, MAP_FACES_LIGHTS * size_of(Gpu_Map_Face), {.Storage, .Transfer_Dst}, "map faces")
	ok &&= m.atlas != 0
	ok &&= cull_buffers_prepare(r, cmd, &m.cull, abi.MAP_TARGETS, "map")
	if !ok {set_error(r, "the maps of the lights: %s", rhi.device_error(r.device))}
	return ok
}

// The axes of a light that comes from `toward`, across its maps.
@(private)
map_axes :: proc "contextless" (toward: Vec3) -> (right, above: Vec3) {
	up := Vec3{0, 0, 1} if abs(toward.y) > 0.99 else Vec3{0, 1, 0}
	right = linalg.normalize(linalg.cross(up, toward))
	above = linalg.cross(toward, right)
	return
}

// A square of the atlas of the sun and the sky, as the faces place theirs in it.
@(private = "file")
atlas_square :: proc(m: ^Map_State, x, y, side: u32) -> Vec4 {
	width, height := f32(SUN_LEVELS / 2 * m.side), f32(2 * m.side + m.sky_side)
	return {
		f32(side) / width, f32(side) / height,
		2 * (f32(x) + 0.5 * f32(side)) / width - 1, 1 - 2 * (f32(y) + 0.5 * f32(side)) / height,
	}
}

// An orthographic face about `middle`, `half` metres to its sides.
@(private = "file")
map_face :: proc(right, above, toward, middle: Vec3, half, texel: f32, square: Vec4) -> Gpu_Map_Face {
	x, y, z := right / half, above / half, toward / (2 * SUN_DEPTH)
	return {x = {x.x, x.y, x.z, 0}, y = {y.x, y.y, y.z, 0}, z = {z.x, z.y, z.z, 0.5}, w = {0, 0, 0, 1}, eye = {middle.x, middle.y, middle.z, texel}, square = square}
}

// Metres from the middle of the finest level of the sun to its sides, and how
// many levels, each twice as wide as the one before, take it to a distance.
@(private)
sun_nearest :: proc "contextless" (distance: f32) -> f32 {return max(SUN_NEAREST, distance / f32(u32(1) << (SUN_LEVELS - 1)))}
@(private)
sun_levels :: proc "contextless" (distance: f32) -> (levels: u32) {
	reach := sun_nearest(distance)
	for levels = 1; levels < SUN_LEVELS && reach < distance; levels += 1 {reach *= 2}
	return
}

// Where the maps of the sun and the sky of a view are: their faces, what their
// cull takes and what the passes that light read of them. The middle of each
// is on the grid of its texels, so what it holds keeps them as the eye moves.
@(private)
maps_place :: proc(p: ^Pass, light: ^Gpu_Light_Frame, sun: bool) -> (faces: [MAP_FACES_LIGHTS]Gpu_Map_Face) {
	r := p.r
	m := &r.scene.maps
	eye := p.camera.position
	params := &m.params
	params^ = {cull = cull_params_of(p, &m.cull)}
	toward := light.sun.xyz
	right, above := map_axes(toward)
	side := f32(m.side)
	nearest, sky_side := sun_nearest(r.settings.sun_distance), f32(m.sky_side)
	texel := 2 * nearest / side
	light.sun_right = {right.x, right.y, right.z, texel if sun else 0}
	light.sun_above = {above.x, above.y, above.z, side}
	light.sun_toward = {toward.x, toward.y, toward.z, SUN_DEPTH}
	light.map_atlas = {SUN_LEVELS / 2 * side, 2 * side + sky_side, 1 / (SUN_LEVELS / 2 * side), 1 / (2 * side + sky_side)}
	for k in u32(0) ..< SUN_LEVELS {
		wide := texel * f32(u32(1) << k)
		at := Vec3{math.round(linalg.dot(eye, right) / wide) * wide, math.round(linalg.dot(eye, above) / wide) * wide, linalg.dot(eye, toward)}
		light.sun_levels[k] = {at.x, at.y, at.z, 0}
		faces[k] = map_face(right, above, toward, right * at.x + above * at.y + toward * at.z, nearest * f32(u32(1) << k), wide, atlas_square(m, k % (SUN_LEVELS / 2) * m.side, k / (SUN_LEVELS / 2) * m.side, m.side))
	}
	params.sun = light.quality.w if sun else 0
	params.sun_right, params.sun_above, params.sun_toward, params.sun_levels = light.sun_right, light.sun_above, light.sun_toward, light.sun_levels
	if m.sky_side == 0 {return}
	sky_texel := 2 * SKY_REACH / sky_side
	for k in 0 ..< SKY_TURNS {
		turn := (f32(k) + 0.5) * math.PI * 0.5
		to := linalg.normalize(Vec3{math.cos(turn) * 0.64, 0.77, math.sin(turn) * 0.64})
		across, over := map_axes(to)
		at := Vec3{math.round(linalg.dot(eye, across) / sky_texel) * sky_texel, math.round(linalg.dot(eye, over) / sky_texel) * sky_texel, linalg.dot(eye, to)}
		light.sky_right[k] = {across.x, across.y, across.z, at.x}
		light.sky_above[k] = {over.x, over.y, over.z, at.y}
		light.sky_toward[k] = {to.x, to.y, to.z, at.z}
		faces[SUN_LEVELS + k] = map_face(across, over, to, across * at.x + over * at.y + to * at.z, SKY_REACH, sky_texel, atlas_square(m, u32(k) * m.sky_side, 2 * m.side, m.sky_side))
	}
	light.sky_reach = {SKY_REACH, sky_side, SUN_DEPTH, 1}
	params.sky = {eye.x, eye.y, eye.z, SKY_ABOUT}
	params.sky_detail = {sky_texel, SKY_ERROR, SKY_KEEP * sky_texel, 0}
	return
}

// The lists of every map of the view and of what surrounds its eye.
@(private)
maps_cull :: proc(p: ^Pass) {
	r, cmd := p.r, p.cmd
	s := &r.scene
	m := &s.maps
	c := &m.cull
	params := &m.params
	params.copies = c.copies_capacity
	rhi.cmd_fill_buffer(cmd, c.state, 0, size_of(Gpu_Cull_State), 0)
	head := u64(abi.MAP_ARGUMENTS) * size_of(u32)
	rhi.cmd_fill_buffer(cmd, c.arguments, 0, head if rhi.DRAWS_COUNTED else rhi.buffer_size(r.device, c.arguments), 0)
	lists := or_dummy(r, s.local.lists)
	set_params(cmd, params)
	rhi.cmd_bind_buffer(cmd, SLOT_LIGHT_LISTS, lists)
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Map_Items])
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, c.state)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.items.buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, c.singles)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, c.chunks)
	cull_dispatch(cmd, params.items)
	for chunks in ([]bool{false, true}) {
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Map_Chunks if chunks else .Map_Copies])
		set_params(cmd, params)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS0, c.state)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.items.buffer)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS2, c.chunks if chunks else c.singles)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS3, c.picks)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS4, c.draw_counts)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS5, m.faces)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS6, s.draws.buffer)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS7, c.larges)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS8, c.moved)
		rhi.cmd_bind_buffer(cmd, SLOT_COPIES, c.copies)
		rhi.cmd_dispatch_indirect(cmd, c.state, (abi.CULL_CHUNK_DISPATCH if chunks else abi.CULL_SINGLE_DISPATCH) * size_of(u32))
	}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Map_Draws])
	set_params(cmd, params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, c.state)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.draws.buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, c.draw_counts)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, c.draw_starts)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, c.arguments)
	cull_dispatch(cmd, params.draws * abi.MAP_TARGETS)
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Map_Lists])
	set_params(cmd, params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, c.state)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.draws.buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, c.picks)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, c.draw_starts)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, c.lists)
	rhi.cmd_bind_buffer(cmd, SLOT_COPIES, c.copies)
	rhi.cmd_dispatch_indirect(cmd, c.state, u64(abi.CULL_PICK_DISPATCH) * size_of(u32))
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Map_Parts])
	set_params(cmd, params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, c.state)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.draws.buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, c.larges)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, c.lists)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, c.arguments)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS5, m.faces)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS8, c.moved)
	rhi.cmd_bind_buffer(cmd, SLOT_COPIES, c.copies)
	rhi.cmd_dispatch_indirect(cmd, c.state, u64(abi.CULL_LARGE_DISPATCH) * size_of(u32))
	rhi.cmd_copy_buffer(cmd, c.state, 0, c.readback[p.slot], 0, size_of(Gpu_Cull_State))
	m.counted[p.slot] = true
}

// The draws of a target of the cull of the maps.
@(private)
map_draws :: proc(p: ^Pass, target: u32, pipeline_first: Pipeline_Id) {
	r, cmd := p.r, p.cmd
	s := &r.scene
	c := &s.maps.cull
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, c.lists)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, c.moved)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, s.maps.faces)
	rhi.cmd_bind_buffer(cmd, SLOT_COPIES, c.copies)
	rhi.cmd_bind_index_buffer(cmd, s.geometry.indices.buffer, 0, short = true)
	draws := u32(len(s.draws.rows))
	for count, class in s.class_draws {
		if count == 0 {continue}
		rhi.cmd_bind_pipeline(cmd, r.pipelines[Pipeline_Id(int(pipeline_first) + class_pipeline(u32(class)))])
		first := abi.MAP_ARGUMENTS + (s.cull.first_draw[class] + target * draws) * abi.DRAW_WORDS
		rhi.cmd_draw_indexed_indirect_count(cmd, c.arguments, u64(first) * size_of(u32), u64(target * CLASSES + u32(class)) * size_of(u32), count, abi.DRAW_WORDS * size_of(u32))
		if target >= abi.MAP_TARGET_AROUND || class >= abi.CLASS_POSED || s.geometry.parted == 0 {continue}
		first = abi.MAP_ARGUMENTS + (abi.MAP_TARGETS * draws + (target * abi.CLASS_POSED + u32(class)) * abi.PART_DRAWS) * abi.DRAW_WORDS
		rhi.cmd_draw_indexed_indirect_count(cmd, c.arguments, u64(first) * size_of(u32), u64((abi.MAP_TARGETS + target) * CLASSES + u32(class)) * size_of(u32), abi.PART_DRAWS, abi.DRAW_WORDS * size_of(u32))
	}
}

// A pass over an atlas of maps.
@(private)
map_pass :: proc(p: ^Pass, target: u32, atlas: rhi.Texture, name: string) {
	pass := rhi.Render_Pass_Desc{name = name}
	pass.depth = {texture = atlas, load = .Clear, store = .Store, clear = 0}
	rhi.cmd_begin_render_pass(p.cmd, &pass)
	map_draws(p, target, .Map)
	rhi.cmd_end_render_pass(p.cmd)
}
