package mirai_render

import "core:math"
import "core:math/linalg"
import "mirai:render/abi"
import "mirai:rhi"

// The sun has a level for each octave of the distance from the eye: squares
// across the light, each twice as wide as the one before, all drawn again
// every frame from the camera and the sun alone. A frame holds nothing of the
// frame before, so no level shows a caster, a camera or a sun where it was:
// a view that turns, an eye that jumps and a sun that turns cost what a still
// one costs. A level does not turn with the view and moves by whole texels of
// its own, which lie on the world, so that its texels hold the same places
// while the eye moves. Of a level the frame draws only the casters whose
// footprint covers a square some receiver of the view reads this frame, by
// its depth (shadow_receivers_record), and of a level none reads, none. The
// atlas holds as many levels as the settings of the view reach
// (shadow_atlas_shape).
SHADOW_SUN_LEVELS :: abi.SHADOW_SUN_MAPS
SHADOW_MAP_ROWS :: abi.SHADOW_MAP_ROWS
// The half width of the first level of the sun, metres: each level after it
// is twice as wide, a texel of its map as many times wider, and a point takes
// the first whose square holds it by how far from the eye it lies across the
// light (sun_pick of shadow_maps.slang). A coarser level skips a caster,
// cluster or placed triangle whose entire footprint lies inside a finer
// level beyond the filter margin (shadow_inside_inner in shadow_cull.slang).
SHADOW_SUN_FIRST :: f32(4)
// Metres along the light a level of the sun holds past the scene, each way.
SHADOW_SUN_MARGIN :: f32(4)
// Texels of a level around a point of glass or of a forward blend its taps
// read at most (shadow_filter_reach of shadow_maps.slang, and one), and the
// metres what draws them may move past their box (waves, the vertex hook).
SHADOW_RECEIVER_REACH :: f32(37)
SHADOW_RECEIVER_SLACK :: f32(1)

Gpu_Shadow_Map :: struct {
	origin:  Vec3,
	near:    f32,
	right:   Vec3,
	far:     f32,
	up:      Vec3,
	pad0:    u32,
	forward: Vec3,
	pad1:    u32,
	span:    Vec4,
	// First column and row of the atlas, side in texels, the width and
	// height of the atlas in texels, 16 bits each.
	rect:    [4]u32,
}
#assert(size_of(Gpu_Shadow_Map) == SHADOW_MAP_ROWS * 16)

Shadow_Atlas :: struct {
	depth:  rhi.Texture,
	levels: u32,
}

// The levels of the sun the atlas of a view holds: as many as reach
// `distance` (Settings.sun_distance; 0: every one).
@(private)
shadow_sun_level_count :: proc "contextless" (distance: f32) -> int {
	if !(distance > 0) {return SHADOW_SUN_LEVELS}
	for k in 0 ..< SHADOW_SUN_LEVELS {
		if SHADOW_SUN_FIRST * f32(u32(1) << u32(k)) >= distance {return k + 1}
	}
	return SHADOW_SUN_LEVELS
}

// The columns and rows of squares of SHADOW_SUN_SIDE an atlas of that many
// levels takes: the fewest squares that hold them, then the most square.
@(private)
shadow_atlas_shape :: proc "contextless" (levels: int) -> (columns, rows: u32) {
	n := u32(clamp(levels, 1, SHADOW_SUN_LEVELS))
	for r in u32(1) ..= n {
		c := (n + r - 1) / r
		if columns == 0 || c * r < columns * rows || c * r == columns * rows && max(c, r) < max(columns, rows) {columns, rows = c, r}
	}
	return
}

// The levels of the sun around the eye, into maps from its first: level k is
// a square 2 SHADOW_SUN_FIRST 2^k metres wide across the light, whose middle
// is the eye placed on a texel of the level, the texels of every level lying
// on the world, not on the origin the frame draws from (origin): a scene
// shows the same shadows wherever it lies, and a level that follows the eye
// holds the same places in its texels. Along the light every level holds the
// scene, no farther from the eye than the camera sees: a point of a level
// lies anywhere along it, and a caster nearer the sun than that is drawn flat
// at the nearest depth, where it hides them as well. As many levels as reach
// as far as the scene from the eye, the camera and `distance`
// (Settings.sun_distance; 0: no nearer than those): past the last the sun
// reaches a point whole. Level k takes square k of an atlas of `columns` by
// `rows` of them, row by row, and no more levels than those.
@(private)
shadow_sun_levels :: proc(maps: []Gpu_Shadow_Map, toward: Vec3, eye, origin: Vec3, camera_far, distance: f32, scene_low, scene_high: Vec3, has_bounds: bool, columns, rows: u32) -> (levels: int) {
	axis := -linalg.normalize(toward)
	reference := Vec3{0, 1, 0} if abs(axis.y) < 0.99 else Vec3{1, 0, 0}
	sr := linalg.normalize(linalg.cross(reference, axis))
	su := linalg.cross(axis, sr)
	SIDE :: f32(abi.SHADOW_SUN_SIDE)
	// Where the origin lies on the axes of the light, past a whole number of
	// the texels of the widest level: those of each level, which divide it,
	// lie on the world from it.
	WIDEST :: f64(SHADOW_SUN_FIRST) * f64(u32(1) << (SHADOW_SUN_LEVELS - 1)) * 2 / f64(abi.SHADOW_SUN_SIDE)
	phase :: proc(origin, along: Vec3) -> f32 {
		at := f64(origin.x) * f64(along.x) + f64(origin.y) * f64(along.y) + f64(origin.z) * f64(along.z)
		return f32(at - math.floor(at / WIDEST) * WIDEST)
	}
	shift := Vec3{phase(origin, sr), phase(origin, su), 0}
	from := -sr * shift.x - su * shift.y
	place := Vec3{linalg.dot(eye, sr) + shift.x, linalg.dot(eye, su) + shift.y, linalg.dot(eye, axis)}
	extent := f32(math.F32_MAX)
	WIDEST_RADIUS :: SHADOW_SUN_FIRST * f32(u32(1) << (SHADOW_SUN_LEVELS - 1))
	reach := camera_far if camera_far > 0 else 2 * WIDEST_RADIUS
	near, far := place.z - reach, place.z + reach
	if has_bounds {
		extent = 0
		low, high := f32(math.F32_MAX), -f32(math.F32_MAX)
		for i in 0 ..< 8 {
			corner := Vec3{scene_high.x if i & 1 != 0 else scene_low.x, scene_high.y if i & 2 != 0 else scene_low.y, scene_high.z if i & 4 != 0 else scene_low.z}
			extent = max(extent, linalg.length(corner - eye))
			low, high = min(low, linalg.dot(corner, axis)), max(high, linalg.dot(corner, axis))
		}
		// A scene wholly outside the depth interval can still cast into it.
		if low - SHADOW_SUN_MARGIN < far && high + SHADOW_SUN_MARGIN > near {
			near, far = max(near, low - SHADOW_SUN_MARGIN), min(far, high + SHADOW_SUN_MARGIN)
		}
	}
	if camera_far > 0 {extent = min(extent, camera_far)}
	if distance > 0 {extent = min(extent, distance)}
	atlas := columns * abi.SHADOW_SUN_SIDE | rows * abi.SHADOW_SUN_SIDE << 16
	for k in 0 ..< min(SHADOW_SUN_LEVELS, len(maps), int(columns * rows)) {
		radius := SHADOW_SUN_FIRST * f32(u32(1) << u32(k))
		texel := 2 * radius / SIDE
		x, y := math.floor(place.x / texel + 0.5) * texel, math.floor(place.y / texel + 0.5) * texel
		maps[k] = {
			origin = from, right = sr, up = su, forward = axis, near = near, far = far,
			span = {x - radius, y - radius, x + radius, y + radius},
			rect = {u32(k) % columns * abi.SHADOW_SUN_SIDE, u32(k) / columns * abi.SHADOW_SUN_SIDE, abi.SHADOW_SUN_SIDE, atlas},
		}
		levels = k + 1
		if radius >= extent {break}
	}
	return
}

// Extrude the view toward the sun. A plane facing away is replaced by the
// planes through its silhouette edges parallel to the light. Adjacent faces
// are all pairs except the opposing sides of each axis (Frustum_Plane).
// With n retained faces there are at most n + n*(6-n) planes.
@(private)
shadow_caster_planes :: proc "contextless" (frustum: [6]Vec4, toward: Vec3, planes: ^[12]Vec4) -> (count: u32) {
	for a, i in frustum {
		da := linalg.dot(a.xyz, toward)
		if !(da >= 0) {continue}
		planes[count] = a
		count += 1
		if da == 0 {continue}
		for b, j in frustum {
			db := linalg.dot(b.xyz, toward)
			if i / 2 == j / 2 || !(db < 0) {continue}
			side := b * da - a * db
			width := linalg.length(side.xyz)
			if width < 1e-6 {continue}
			planes[count] = side / width
			count += 1
		}
	}
	return
}

// shadow_cull.slang Params_Block.
@(private)
Shadow_Params :: struct {
	draw_count, phase, plane_count, pad1:                       u32,
	scene_groups, group_capacity, chunk_capacity, entry_capacity: u32,
	round, last, vertex_capacity, triangle_capacity:             u32,
	margin:                                                      f32,
	slot:                                                        u32, // of the stage of a program with a function vertex, the slot of that program (raster_vertices.comp)
	pad:                                                         [2]u32,
	planes:                                                      [12]Vec4,
}

// shadow_receivers.comp Params_Block.
@(private)
Receiver_Params :: struct {
	phase, air, level, view: u32,
	top:                     f32,
	pad1:                    [3]f32,
}

// The level of the depth pyramid the rays of the air of a view are read from:
// texels of 32 pixels, and with those around them, 96.
SHADOW_RECEIVER_PYRAMID :: u32(4)

// The squares of the levels of the sun a box of the world (relative to the
// origin) covers on their axes, grown by what the taps of a point of it read
// and by SHADOW_RECEIVER_SLACK: what glass and forward blends read of them.
@(private)
shadow_receivers_box :: proc "contextless" (words: ^[abi.SHADOW_RECEIVER_RAYS]u32, maps: []Gpu_Shadow_Map, low, high: Vec3) {
	TILES :: abi.SHADOW_RECEIVER_TILES
	middle, half := (low + high) * 0.5, (high - low) * 0.5
	if !(half.x >= 0 && half.y >= 0 && half.z >= 0) {return}
	for m, k in maps {
		at := Vec2{linalg.dot(middle - m.origin, m.right), linalg.dot(middle - m.origin, m.up)}
		across := Vec2{linalg.dot(half, Vec3{abs(m.right.x), abs(m.right.y), abs(m.right.z)}), linalg.dot(half, Vec3{abs(m.up.x), abs(m.up.y), abs(m.up.z)})}
		width := m.span.z - m.span.x
		grow := SHADOW_RECEIVER_REACH * width / f32(m.rect.z) + SHADOW_RECEIVER_SLACK
		scale := f32(TILES) / width
		a := (at - across - grow - m.span.xy) * scale
		b := (at + across + grow - m.span.xy) * scale
		if !(b.x >= 0 && b.y >= 0 && a.x < f32(TILES) && a.y < f32(TILES)) {continue}
		first := [2]u32{u32(clamp(a.x, 0, TILES - 1)), u32(clamp(a.y, 0, TILES - 1))}
		last := [2]u32{u32(clamp(b.x, 0, TILES - 1)), u32(clamp(b.y, 0, TILES - 1))}
		for y in first.y ..= last.y {
			words[u32(k) * abi.SHADOW_RECEIVER_LEVEL + y / 2] |= ((u32(2) << last.x) - (u32(1) << first.x)) << ((y & 1) * TILES)
		}
	}
}

// Extensions that sample
// the atlas can also light points away from opaque depth, such as fog.
@(private)
shadow_receivers_air :: proc(p: ^Pass) -> bool {
	return p.nested_camera == 0 && (.Shadow_Atlas in p.r.node_uses || .Shadow_Atlas in p.plan.custom_uses)
}

// Depth and air only add bits to the squares marked by forward surfaces.
@(private)
shadow_receivers_full :: proc "contextless" (words: []u32, levels: int) -> bool {
	for word in words[:levels * abi.SHADOW_RECEIVER_LEVEL] {
		if word != max(u32) {return false}
	}
	return true
}

// What the receivers of the view read of its levels this frame
// (shadow_receivers.comp), which the cull of the maps draws the casters of
// alone: the squares the points of its surfaces read, by the depth of this
// frame; those of the boxes of its glass and forward blends; and with
// something lit through the air (shadow_receivers_air), those along its rays
// below the top of what casts. False when the transient ring has no room
// for them.
@(private)
shadow_receivers_record :: proc(p: ^Pass, maps: []Gpu_Shadow_Map) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	s := &r.scene
	SIZE :: u64(abi.SHADOW_RECEIVER_WORDS * size_of(u32))
	RAYS :: u64(abi.SHADOW_RECEIVER_RAYS * size_of(u32))
	words: [abi.SHADOW_RECEIVER_RAYS]u32
	for &entry in p.translucent {shadow_receivers_box(&words, maps, entry.box.min, entry.box.max)}
	if shadow_receivers_full(words[:], len(maps)) {
		rhi.cmd_fill_buffer(cmd, r.shadow_receivers, 0, RAYS, max(u8))
		return true
	}
	if !upload_transient(r, cmd, words[:], r.shadow_receivers) {return false}
	rhi.cmd_fill_buffer(cmd, r.shadow_receivers, RAYS, SIZE - RAYS, 0)
	air := shadow_receivers_air(p)
	low, high := scene_box(r)
	moved: f32
	for index in s.batch.drawn {
		record := &s.batch.records[index]
		moved = max(moved, record.desc.reach + record.desc.sway * record.scale)
	}
	params := Receiver_Params{air = u32(air), view = p.nested_camera, level = min(SHADOW_RECEIVER_PYRAMID, t.hiz_levels - 1), top = high.y + moved + SHADOW_SUN_MARGIN if low.y <= high.y else math.F32_MAX}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Shadow_Receivers])
	set_params(cmd, &params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.opaque_depth if p.nested_camera != 0 else t.depth)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, r.shadow_receivers)
	// Only the rays of the air read the pyramid, which holds the view alone.
	if air {rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.hiz[p.current], i32(params.level))} else {rhi.cmd_bind_texture(cmd, SLOT_PASS2, r.dummy_texture)}
	rhi.cmd_dispatch(cmd, groups(t.width, 16), groups(t.height, 16))
	if !air {return true}
	side := u32(2) << params.level
	params.phase = 1
	set_params(cmd, &params)
	rhi.cmd_dispatch(cmd, groups(groups(t.width, side), 16), groups(groups(t.height, side), 16))
	params.phase = 2
	set_params(cmd, &params)
	rhi.cmd_dispatch(cmd, u32(len(maps)), 1)
	return true
}

// Bridge two readback intervals after a spike. Multiple views and captures
// of the same frame share the deadline.
@(private)
shadow_atlas_feedback :: proc "contextless" (r: ^Renderer, need: [2]u32) {
	s := &r.scene
	for list, k in ([2]Cull_List{.Raster_Vertices, .Raster_Triangles}) {
		s.raster_shadow_wanted[k] = max(s.raster_shadow_wanted[k], need[k])
		if need[k] > s.cull_capacity[list] {
			s.raster_shadow_until = r.frame + 1 + 2 * rhi.MAX_FRAMES_IN_FLIGHT
		}
	}
}

@(private)
shadow_atlas_rounds :: proc "contextless" (r: ^Renderer) -> u32 {
	return abi.RASTER_ROUNDS if r.frame < r.scene.raster_shadow_until else 1
}

// The maps of the view this frame, drawn into its atlas; false while the
// view has none. What the passes after read of them is in the constants of
// the view (Gpu_Frame.sun_maps and Gpu_Frame.sun_map_rows). Those of a nested
// camera are around its own eye, and hold until the next one draws its own.
@(private)
shadow_atlas_pass :: proc(p: ^Pass) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	s := &r.scene
	if !p.draw {return false}
	nested := p.nested_camera != 0
	own := Shadow_Atlas{depth = t.nested_shadows}
	defer t.nested_shadows = own.depth
	a := &own if nested else &t.shadow_atlas
	a.levels = 0
	sun := s.sun
	if !sun_maps_needed(r) || p.camera.projection == .Orthographic {return false}
	maps: [SHADOW_SUN_LEVELS]Gpu_Shadow_Map
	columns, rows := shadow_atlas_shape(shadow_sun_level_count(r.settings.sun_distance))
	a.levels = u32(shadow_sun_levels(maps[:], sun.direction, p.frame.camera_position.xyz, r.origin,
	                                p.camera.far, r.settings.sun_distance, s.bounds_min, s.bounds_max, s.has_bounds, columns, rows))
	if a.levels == 0 {return false}
	good := target(r, cmd, &a.depth, columns * abi.SHADOW_SUN_SIDE, rows * abi.SHADOW_SUN_SIDE, .D32_Float, {.Depth_Target, .Sampled}, "nested shadow atlas" if nested else "shadow atlas", shared = nested)
	state_ok, _ := ensure_buffer(r, &r.shadow_state, size_of(Gpu_Cull_State), {.Storage, .Indirect, .Transfer_Dst}, "shadow map state")
	receivers_ok, _ := ensure_buffer(r, &r.shadow_receivers, abi.SHADOW_RECEIVER_WORDS * size_of(u32), {.Storage, .Transfer_Dst}, "shadow receivers")
	if !good || !state_ok || !receivers_ok || s.shadow_groups == 0 || s.shadow_chunks == 0 || s.shadow_entries == 0 || s.shadow_raster_entries == 0 || s.shadow_program_entries == 0 || s.raster_vertices == 0 || s.raster_indices == 0 {
		return false
	}
	// What the passes after this one read of the maps (sun_shadow_seen): the
	// constants of the view are read when the frame runs.
	copy(p.frame.sun_map_rows[:], ([^][4]u32)(raw_data(maps[:]))[:a.levels * SHADOW_MAP_ROWS])
	p.frame.sun_maps = {a.levels, 0, 0, 0}
	constants := (^Gpu_Frame)(p.constants.ptr)
	constants.sun_maps = p.frame.sun_maps
	constants.sun_map_rows = p.frame.sun_map_rows
	// The cull of the maps the frame draws: by batch, by instance, by cluster,
	// then the rounds of the lists of the raster, which place the
	// vertices of the clusters and keep the triangles that cover a texel.
	scene_groups := (u32(len(s.instances)) + abi.BATCH_GROUP - 1) / abi.BATCH_GROUP
	fixed := scene_groups * a.levels
	start, start_at := rhi.frame_alloc_typed(r.device, Gpu_Cull_State, 1)
	if start == nil {set_error(r, "transient ring exhausted with the cull of the shadow maps"); return true}
	start[0] = {chunk_dispatch = {0, 0, 1}, raster_dispatch = {0, 0, 1}, instance_dispatch = {min(fixed, abi.CULL_DISPATCH_X), (fixed + abi.CULL_DISPATCH_X - 1) / abi.CULL_DISPATCH_X, 1}}
	rhi.cmd_copy_buffer(cmd, start_at.buffer, start_at.offset, r.shadow_state, 0, size_of(Gpu_Cull_State))
	rhi.cmd_fill_buffer(cmd, r.stats_buffer, u64(offset_of(Gpu_Cull_Stats, shadow_rows)), size_of(Gpu_Cull_Stats{}.shadow_rows), 0)
	if drawn, drawn_at := rhi.frame_alloc_typed(r.device, u32, 1); drawn != nil {
		drawn[0] = a.levels
		rhi.cmd_copy_buffer(cmd, drawn_at.buffer, drawn_at.offset, r.stats_buffer, u64(offset_of(Gpu_Cull_Stats, shadow) + offset_of(Shadow_Stats, maps)), 4)
	}
	params := Shadow_Params{
		draw_count = a.levels, scene_groups = scene_groups,
		group_capacity = s.cull_capacity[.Shadow_Groups], chunk_capacity = s.cull_capacity[.Shadow_Chunks], entry_capacity = s.cull_capacity[.Shadow_Entries],
	}
	params.plane_count = shadow_caster_planes(p.frame.frustum, sun.direction, &params.planes)
	rhi.cmd_timestamp(cmd, "shadow receivers")
	if !shadow_receivers_record(p, maps[:a.levels]) {set_error(r, "transient ring exhausted with the receivers of the shadow maps"); return true}
	rhi.cmd_timestamp(cmd, "shadow cull")
	bind :: proc(p: ^Pass, pipeline: Pipeline_Id, params: ^Shadow_Params) {
		r, cmd := p.r, p.cmd
		s := &r.scene
		rhi.cmd_bind_pipeline(cmd, r.pipelines[pipeline])
		set_params(cmd, params)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.shadow_chunks)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS2, r.shadow_state)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS3, r.stats_buffer)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS6, r.shadow_receivers)
	}
	if batches := u32(len(s.batch.drawn)) * a.levels; batches > 0 {
		params.phase = abi.CULL_PHASE_BATCHES
		bind(p, .Shadow_Maps, &params)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS4, s.shadow_groups)
		groups := (batches + abi.BATCH_GROUP - 1) / abi.BATCH_GROUP
		rhi.cmd_dispatch(cmd, min(groups, abi.CULL_DISPATCH_X), (groups + abi.CULL_DISPATCH_X - 1) / abi.CULL_DISPATCH_X)
	}
	params.phase = 0
	bind(p, .Shadow_Maps, &params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, s.shadow_groups)
	rhi.cmd_dispatch_indirect(cmd, r.shadow_state, u64(offset_of(Gpu_Cull_State, instance_dispatch)))
	bind(p, .Shadow_Clusters_Cost if p.cost != 0 else .Shadow_Clusters, &params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, s.shadow_entries)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS5, s.shadow_raster_entries)
	cost_bind(r, cmd, SLOT_PASS8, p.cost)
	rhi.cmd_dispatch_indirect(cmd, r.shadow_state, u64(offset_of(Gpu_Cull_State, chunk_dispatch)))
	// Only large shadow draws need extra rounds. Each consumes the entries
	// the preceding one left pending, preserving the depth it drew.
	lists := Raster_Round_Lists{state = r.shadow_state, visible = s.shadow_entries,
		entries = s.shadow_raster_entries, programs = s.shadow_program_entries, shadow = &params}
	rounds := shadow_atlas_rounds(r)
	for round in u32(0) ..< rounds {
		rhi.cmd_timestamp(cmd, "shadow lists")
		raster_round_record(r, cmd, round, round + 1 == rounds, r.stats_buffer, &lists, p.cost)
		rhi.cmd_timestamp(cmd, "shadow raster")
		pass := rhi.Render_Pass_Desc{name = "shadow atlas"}
		pass.depth = {texture = a.depth, load = .Clear if round == 0 else .Load, store = .Store, clear = 0}
		rhi.cmd_begin_render_pass(cmd, &pass)
		for i in 0 ..< 2 + s.mask_program_count {
			bin, pipeline := RASTER_BIN_TWO_SIDED, r.pipelines[.Shadow_Map]
			if i == 1 {bin, pipeline = RASTER_BIN_TWO_SIDED | RASTER_BIN_TESTED, r.pipelines[.Shadow_Map_Tested]}
			if i > 1 {bin, pipeline = abi.RASTER_ROW_BINS + i - 2, program_graphics(r, &r.pipelines[.Shadow_Map_Tested], s.mask_programs[i - 2])}
			rhi.cmd_bind_pipeline(cmd, pipeline)
			set_params(cmd, &params)
			rhi.cmd_bind_buffer(cmd, SLOT_PASS0, s.shadow_entries)
			rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.raster_vertices)
			rhi.cmd_bind_index_buffer(cmd, s.raster_indices)
			draw := round * RASTER_BINS + u32(bin)
			offset := u64(offset_of(Gpu_Cull_State, draws)) + u64(draw) * size_of(rhi.Draw_Indexed_Indirect)
			rhi.cmd_draw_indexed_indirect(cmd, r.shadow_state, offset, 1)
		}
		rhi.cmd_end_render_pass(cmd)
	}
	return true
}
