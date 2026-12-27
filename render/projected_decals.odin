package mirai_render

import "core:math"
import "core:math/linalg"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"

// Decals projected into a box: what an extension gives each frame
// (frame_projected_decals), in the order they go over each other and over the
// mesh decals. Each view keeps those its frustum meets, a tile pass lists for
// each tile of the screen those that reach a surface of it (decal_tiles.comp)
// and the visibility shading evaluates them at each pixel, on the surface it
// already has (projected_decals.slang). They take no target of the view, and
// one that sees none runs nothing.
//
// The lists and the rows go after the bins of the view in the buffer of
// Visibility_Shading: vis_shade.comp has no slot left for one of their own.

// The box is the unit cube of to_world, without shear: the image lies across
// its Y axis, x along X and y along Z.
Projected_Decal :: struct {
	to_world:   Mat4,
	color:      Vec4, // multiplies the image; its alpha is the opacity
	emission:   Vec3, // nits
	fade:       f32,  // facing below which it fades; 0: it never does
	texture:    u32,  // of the texture table (texture_index); max(u32): the plain color
	normal_map: u32,  // the same
	roughness, metallic: f32,
	writes:     asset.Decal_Writes,
	_:          [3]u8,
}

// projected_decals.slang and decal_tiles.comp read it, relative to the origin.
@(private)
Gpu_Projected_Decal :: struct {
	to_box:              [3]Vec4,
	color:               Vec4,
	emission:            Vec4, // rgb nits, a the fade
	texture, normal_map: u32,
	writes, pad:         u32,
	roughness, metallic: f32,
	tiles_low, tiles_high: u32, // of the view, x under y << 16: the last ones left out
}
#assert(size_of(Gpu_Projected_Decal) == abi.PROJECTED_DECAL_WORDS * size_of(u32))

// Those a view draws, and where the buffer of the bins has what the tile pass
// makes of them: their rows, a counter, a word for each tile of the rectangle
// low to low + size, and the lists those words point at. In words.
@(private)
Projected_View :: struct {
	rows:      rhi.Transient,
	count:     u32,
	low, size: [2]u32, // tiles
	entries:   u64, // the most words the lists of all the tiles take
	first, end: u32,
}

// The decals the next frame projects, the lower ones first. Ask in each frame they last.
frame_projected_decals :: proc(r: ^Renderer, decals: []Projected_Decal) {
	clear(&r.projected_decals)
	if _, error := append(&r.projected_decals, ..decals); error != nil {set_error(r, "projected decals: out of memory")}
}

// The rows from the world into the box of a decal, relative to an origin; false without one.
@(private)
projected_placement :: proc "contextless" (m: Mat4, origin: Vec3) -> (rows: [3]Vec4, center: Vec3, axes: [3]Vec3, ok: bool) {
	center = origin_point({m[0, 3], m[1, 3], m[2, 3]}, origin)
	if center - center != {} {return}
	for &axis, i in axes {
		axis = {m[0, i], m[1, i], m[2, i]}
		length := linalg.dot(axis, axis)
		if !(length > 1e-16) || length - length != 0 {return}
		row := axis / length
		rows[i] = {row.x, row.y, row.z, -linalg.dot(row, center)}
	}
	return rows, center, axes, true
}

@(private)
projected_in_frustum :: proc "contextless" (frustum: [6]Vec4, center: Vec3, axes: [3]Vec3) -> bool {
	for plane in frustum {
		reach: f32
		for axis in axes {reach += 0.5 * abs(linalg.dot(plane.xyz, axis))}
		if linalg.dot(plane.xyz, center) + plane.w < -reach {return false}
	}
	return true
}

// The tiles of a view of a size in pixels that a box covers, from low to
// before high: all of them with a corner behind the eye.
@(private)
projected_tiles :: proc "contextless" (view_proj: Mat4, eye, center: Vec3, axes: [3]Vec3, pixels: [2]u32) -> (low, high: [2]u32) {
	TILE :: f32(abi.PROJECTED_DECAL_TILE)
	extent := Vec2{f32(pixels.x), f32(pixels.y)}
	least, most := extent, Vec2{}
	for corner in 0 ..< 8 {
		p := center - eye
		for axis, i in axes {p += axis * (0.5 if corner >> uint(i) & 1 != 0 else -0.5)}
		clip := view_proj * Vec4{p.x, p.y, p.z, 1}
		if clip.w <= 1e-3 {least, most = {}, extent; break}
		at := Vec2{0.5 + 0.5 * clip.x / clip.w, 0.5 - 0.5 * clip.y / clip.w} * extent
		// A pixel around it: what a projection rounds.
		least, most = linalg.min(least, at - 1), linalg.max(most, at + 1)
	}
	least, most = linalg.max(least, Vec2{}), linalg.min(most, extent)
	if least.x >= most.x || least.y >= most.y {return}
	return {u32(least.x / TILE), u32(least.y / TILE)}, {u32(math.ceil(most.x / TILE)), u32(math.ceil(most.y / TILE))}
}

// The decals the view sees, into rows of the frame. Past PROJECTED_DECALS_MAX the lower ones go.
@(private)
projected_decals_view :: proc(p: ^Pass, f: ^Gpu_Frame) {
	r := p.r
	p.projected = {}
	if !p.draw || len(r.projected_decals) == 0 {return}
	view := Projected_View{low = max(u32)}
	high: [2]u32
	rows: []Gpu_Projected_Decal
	at := min(len(r.projected_decals), abi.PROJECTED_DECALS_MAX)
	#reverse for &d in r.projected_decals {
		to_box, center, axes, ok := projected_placement(d.to_world, r.origin)
		if !ok || d.writes == {} || !projected_in_frustum(f.frustum, center, axes) {continue}
		from, to := projected_tiles(f.view_proj, f.camera_position.xyz, center, axes, {p.t.width, p.t.height})
		if from == to {continue}
		if at == 0 {r.stats.projected_decals_dropped += 1; continue}
		if rows == nil {
			// The first one asks for what draws them.
			if !renderer_feature(r, .Decals) {return}
			rows, view.rows = rhi.frame_alloc_typed(r.device, Gpu_Projected_Decal, at)
			if rows == nil {set_error(r, "projected decals: %s", rhi.device_error(r.device)); return}
		}
		at -= 1
		rows[at] = {
			to_box = to_box, color = d.color, emission = {d.emission.x, d.emission.y, d.emission.z, d.fade},
			texture = d.texture, normal_map = d.normal_map, writes = u32(transmute(u8)d.writes),
			roughness = d.roughness, metallic = d.metallic,
			tiles_low = from.x | from.y << 16, tiles_high = to.x | to.y << 16,
		}
		view.low, high = linalg.min(view.low, from), linalg.max(high, to)
		view.entries += u64(to.x - from.x) * u64(to.y - from.y)
	}
	if rows == nil {return}
	view.count = u32(len(rows) - at)
	view.rows.offset += u64(at) * size_of(Gpu_Projected_Decal)
	view.rows.size = u64(view.count) * size_of(Gpu_Projected_Decal)
	view.size = high - view.low
	p.projected = view
}

// The words the lists of a view take at most, whatever it sees of its decals.
@(private)
PROJECTED_WORDS_MAX :: 1 << 22

// The words after first a view needs for its decals: rounded up, so that a
// camera that moves does not make the buffer again.
@(private)
projected_words :: proc "contextless" (v: ^Projected_View, first: u64) -> u64 {
	if v.count == 0 {return 0}
	tiles := u64(v.size.x) * u64(v.size.y)
	fixed := u64(v.count) * abi.PROJECTED_DECAL_WORDS + 1 + tiles
	// Each list starts with its count, and none is at 0.
	words := u64(math.next_power_of_two(int(fixed + min(v.entries + tiles, PROJECTED_WORDS_MAX))))
	v.first, v.end = u32(first), u32(first + words)
	return words
}

// The words of the tiles of a view: the counter of the lists is the one before.
@(private)
projected_lists :: proc "contextless" (v: ^Projected_View) -> u32 {
	return v.first + v.count * abi.PROJECTED_DECAL_WORDS + 1
}

@(private)
projected_decals_pass :: proc(p: ^Pass) {
	r, cmd, v := p.r, p.cmd, &p.projected
	render_zone(r, "decal tiles")
	rhi.cmd_timestamp(cmd, "decal tiles")
	words, lists := r.visibility_shading.list, projected_lists(v)
	rhi.cmd_copy_buffer(cmd, v.rows.buffer, v.rows.offset, words, u64(v.first) * size_of(u32), v.rows.size)
	rhi.cmd_fill_buffer(cmd, words, u64(lists - 1) * size_of(u32), size_of(u32), 0)
	Params :: struct {low, size: [2]u32, count, lists, entries, end: u32}
	params := Params{low = v.low, size = v.size, count = v.count, lists = lists, entries = lists + v.size.x * v.size.y, end = v.end}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Decal_Tiles])
	set_params(cmd, &params)
	rhi.cmd_bind_transient(cmd, SLOT_PASS0, v.rows)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, p.t.depth)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, words)
	rhi.cmd_dispatch(cmd, v.size.x, v.size.y)
}
