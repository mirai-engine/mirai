package mirai_render

import "core:math"
import "core:math/linalg"
import "core:mem"
import "mirai:render/abi"
import "mirai:rhi"
import "mirai:std/base"

// The maps of the shadows of a view, all in one atlas of depth, in place of
// the rays of the direct light for the sun and for the lights that light
// much of the view (shadow_maps.slang). Each is a view of its own, with its
// volume and its texel: its casters are culled against those (shadow_maps.comp,
// shadow_clusters.comp), never against what hides them from the camera, and
// drawn through the lists of the raster of the view (raster_lists.slang).
//
// The sun has a level for each octave of the distance from the eye: squares
// across the light, each twice as wide as the one before. A level does not
// turn with the view and moves by whole texels of its own, which lie on the
// world, so that its texels hold the same places while the eye moves. Levels
// are kept in the atlas across frames and drawn again only when their map,
// cull cell, cut, list capacities or a caster overlapping their ring changed,
// or when a frame asks for cost counts.
//
// A local light whose sphere covers SHADOW_LIGHT_SHARE of the view (and keeps
// SHADOW_LIGHT_KEEP once it does) takes a tile for each face of the cube
// around it that it lights through, or one along its cone, each an ordinary
// map: tiles of a size by what the light covers of the screen, placed in the
// cells under the levels. Its tiles are kept, and drawn again only when the
// light or a caster within its range changed: the boxes of what changed
// since the frame before (Scene_State.shadow_stale) against the spheres of
// the lights that hold tiles. The other lights, small on the screen, trace
// rays (direct_samples.comp).
SHADOW_SUN_LEVELS :: abi.SHADOW_SUN_MAPS
SHADOW_MAPS :: abi.SHADOW_MAPS
SHADOW_MAP_ROWS :: abi.SHADOW_MAP_ROWS
SHADOW_LIGHTS :: abi.SHADOW_LIGHTS
SHADOW_LIGHT_MAPS :: abi.SHADOW_LIGHT_MAPS
SHADOW_SPOT_FACE :: abi.SHADOW_SPOT_FACE
SHADOW_MAP_ORTHOGRAPHIC :: abi.SHADOW_MAP_ORTHOGRAPHIC
// The half width of the first level of the sun, metres: each level after it
// is twice as wide, a texel of its map as many times wider, and a point takes
// the first whose square holds it by how far from the eye it lies across the
// light (sun_pick of shadow_maps.slang). What lies wholly within the square
// of a level is drawn into none of the coarser ones, whose points lie past it
// (shadow_level_inside of shadow_cull.slang): a caster is drawn into the
// level or two around where it stands, not into every one that holds it.
SHADOW_SUN_FIRST :: f32(4)
// Metres along the light a level of the sun holds past the scene, each way.
SHADOW_SUN_MARGIN :: f32(4)
// The cosine of the half angle of the widest spot that takes one map along
// its cone instead of the faces of the cube around it.
SHADOW_SPOT_COS_MIN :: f32(0.5)
SHADOW_LIGHT_SHARE :: f32(0.02)
SHADOW_LIGHT_KEEP :: f32(0.01)
// The size of the tiles of a light, a step of abi.SHADOW_TILE_STEPS, follows
// how many pixels of the view its sphere spans, a texel of a tile about a
// pixel across where the light is as far as it reaches, and changes only
// once that passes the step it holds by SHADOW_TILE_SLACK, so that an eye
// that steps to and fro draws no tile again. The faces of a cube take a step
// less than a cone at most: six of the largest would fill the cells.
SHADOW_TILE_PIXELS :: f32(0.75)
SHADOW_TILE_SLACK :: f32(1.25)
// Metres: the side of the cells of the world the tiles take the eye from to
// leave out the instances of a batch past its cull distance, as the view
// does, and how far past its cell the eye may go before it takes another:
// while it stays, no instance comes or goes in a tile.
SHADOW_CULL_STEP :: f32(8)
SHADOW_CULL_MARGIN :: f32(2)

Gpu_Shadow_Map :: struct {
	origin:  Vec3,
	near:    f32,
	right:   Vec3,
	far:     f32,
	up:      Vec3,
	kind:    u32,
	forward: Vec3,
	skip:    f32, // nearer than this along it lies the body of the light, metres
	span:    Vec4,
	// Its first column and row of the atlas; its side, texels (0: no map); its
	// light (max(u32): the sun).
	rect:    [4]u32,
}
#assert(size_of(Gpu_Shadow_Map) == SHADOW_MAP_ROWS * 16)

// The buffers the maps of a view are drawn from, which each view writes
// before it reads them: the state of the cull of their clusters and of the
// round of the raster that draws them, and the words of the lights and the
// maps. The lists of that cull are the scene's (Cull_List.Shadow_Groups,
// Shadow_Chunks, Shadow_Entries), and those of the raster the view's.
Shadow_Buffers :: struct {
	state: rhi.Buffer, // Gpu_Cull_State
	table: rhi.Buffer, // data copied for the passes to read
}

// The tiles of a light of a view: its block of maps, kept while the light
// is chosen.
@(private)
Shadow_Light :: struct {
	light: i32,           // the light + 1; 0: none
	faces: u32,           // the faces of its cube with a tile, a bit each; SHADOW_SPOT_FACE: the one along its cone, its first
	step:  u32,           // each tile is abi.SHADOW_TILE << step texels a side
	cells: [SHADOW_LIGHT_MAPS][2]u8, // the column and the row of the first cell of each
	held:  Gpu_Light,     // the light its tiles were drawn for
	drawn: bool,          // they hold its casters
}

// What the maps of a view keep: the atlas, the tiles of its lights and the
// cells they take, and what changed under them since they were last drawn.
Shadow_Atlas :: struct {
	depth:   rhi.Texture,
	data:    rhi.Transient, // of this frame
	levels:     u32, // of the sun it drew in its last frame
	sun_maps:   [SHADOW_SUN_LEVELS]Gpu_Shadow_Map, // what the sun squares of depth hold
	sun_cached: u32, // sun levels whose squares in depth hold sun_maps
	lights:     [SHADOW_LIGHTS]Shadow_Light,
	cells:   [abi.SHADOW_TILE_ROWS]u32, // a bit a cell a tile takes
	changes: Occluder_Changes, // what casts shadows and changed since its tiles were last drawn
	forget:  bool,   // every tile is drawn again in the next frame
	cut:     f32,    // the threshold of the cut the tiles were drawn with
	cull_capacity: [3]u32, // capacities of Shadow_Groups, Shadow_Chunks, Shadow_Entries the atlas was drawn with
	cull:    [3]i32, // the cell of the world of the eye its tiles leave out the batches past their cull distance from (SHADOW_CULL_STEP)
	culled:  bool,   // its tiles were drawn from that cell
	tables:  u64,    // the tables of the batches cull_near and cull_far were found in (Batch_State.tables)
	cull_near, cull_far: f32, // the least and the greatest cull distance of the batches that cast; near above far: none
}
#assert(abi.SHADOW_TILE_COLUMNS <= 32)

// How much of the view a light lights: the share of the screen its sphere
// covers, 0 outside the frustum.
@(private)
shadow_light_share :: proc(light: Gpu_Light, eye, forward: Vec3, tan_y, aspect: f32, frustum: [6]Vec4) -> f32 {
	c, range := light.position_range.xyz, light.position_range.w
	for plane in frustum {if linalg.dot(plane.xyz, c) + plane.w < -range {return 0}}
	d := linalg.length(c - eye)
	if d <= range {return 1}
	r := range / math.sqrt(d * d - range * range) / max(tan_y, 1e-4)
	return min(math.PI * r * r / (4 * aspect), 1)
}

@(private)
shadow_face_axes :: proc(face: u32) -> (right, up, forward: Vec3) {
	axis := face >> 1
	sign := f32(-1) if face & 1 != 0 else 1
	forward = {sign if axis == 0 else 0, sign if axis == 1 else 0, sign if axis == 2 else 0}
	reference := Vec3{0, 0, 1} if axis == 1 else Vec3{0, 1, 0}
	right = linalg.normalize(linalg.cross(reference, forward))
	up = linalg.cross(forward, right)
	return
}

// The maps of a light, by the light alone, so that they stay while it does:
// of a spot no wider than a face, one along its axis that holds the whole
// cone (faces: SHADOW_SPOT_FACE, the map its first); of any other, one for
// each face of the cube around it that it lights through, its bit in faces.
// rect is left for the tiles.
@(private)
shadow_light_maps :: proc(light: Gpu_Light) -> (maps: [SHADOW_LIGHT_MAPS]Gpu_Shadow_Map, faces: u32) {
	c, range := light.position_range.xyz, light.position_range.w
	near := max(f32(0.05), light.size.x * 1.1)
	radius := linalg.length(light.size.yz) if light.direction_cone.w == GPU_LIGHT_RECT else max(light.size.x, 0.01) + light.size.y
	skip := max(near, min(3 * radius, radius + 0.3))
	spot := light.direction_cone.w > -1.5
	rect := light.direction_cone.w == GPU_LIGHT_RECT
	if spot && light.direction_cone.w >= SHADOW_SPOT_COS_MIN {
		ff := linalg.normalize(light.direction_cone.xyz)
		reference := Vec3{0, 1, 0} if abs(ff.y) < 0.99 else Vec3{1, 0, 0}
		fr := linalg.normalize(linalg.cross(reference, ff))
		cone := math.acos(clamp(light.direction_cone.w, -1, 1))
		reach := math.tan(min(cone * 1.05 + 0.02, 1.2))
		maps[0] = {origin = c, near = near, right = fr, far = range, up = linalg.cross(ff, fr), forward = ff, skip = skip, span = {-reach, -reach, reach, reach}}
		return maps, 1 << SHADOW_SPOT_FACE
	}
	for f in 0 ..< u32(SHADOW_LIGHT_MAPS) {
		fr, fu, ff := shadow_face_axes(f)
		// A spot or a rectangle lights through a face where one of its corners,
		// the middles of its edges or its middle lies in its cone or before its plane.
		lit := !spot && !rect
		for k in 0 ..< 9 {
			d := linalg.normalize(ff + fr * f32(k % 3 - 1) + fu * f32(k / 3 - 1))
			lit ||= spot && linalg.dot(d, light.direction_cone.xyz) >= light.direction_cone.w - 0.05
			lit ||= rect && linalg.dot(d, light.direction_cone.xyz) >= 0
		}
		if !lit {continue}
		maps[f] = {origin = c, near = near, right = fr, far = range, up = fu, forward = ff, skip = skip, span = {-1, -1, 1, 1}}
		faces |= 1 << f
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
// reaches a point whole.
@(private)
shadow_sun_levels :: proc(maps: []Gpu_Shadow_Map, toward: Vec3, eye, origin: Vec3, camera_far, distance: f32, scene_low, scene_high: Vec3, has_bounds: bool) -> (levels: int) {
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
		near, far = max(near, low - SHADOW_SUN_MARGIN), min(far, high + SHADOW_SUN_MARGIN)
	}
	if camera_far > 0 {extent = min(extent, camera_far)}
	if distance > 0 {extent = min(extent, distance)}
	for k in 0 ..< min(SHADOW_SUN_LEVELS, len(maps)) {
		radius := SHADOW_SUN_FIRST * f32(u32(1) << u32(k))
		texel := 2 * radius / SIDE
		x, y := math.floor(place.x / texel + 0.5) * texel, math.floor(place.y / texel + 0.5) * texel
		maps[k] = {
			origin = from, right = sr, up = su, forward = axis, near = near, far = far, skip = near, kind = SHADOW_MAP_ORTHOGRAPHIC,
			span = {x - radius, y - radius, x + radius, y + radius},
			rect = {u32(k) % (abi.SHADOW_ATLAS / abi.SHADOW_SUN_SIDE) * abi.SHADOW_SUN_SIDE, u32(k) / (abi.SHADOW_ATLAS / abi.SHADOW_SUN_SIDE) * abi.SHADOW_SUN_SIDE, abi.SHADOW_SUN_SIDE, max(u32)},
		}
		levels = k + 1
		if radius >= extent {break}
	}
	return
}

// The cells of a tile of `side` cells a side, the first free square of them
// on the grid of its size, taken; false where the cells have no room for it.
@(private)
shadow_cells_take :: proc "contextless" (cells: ^[abi.SHADOW_TILE_ROWS]u32, side: u32) -> (at: [2]u8, ok: bool) {
	mask := u32(1) << side - 1
	for y := u32(0); y + side <= abi.SHADOW_TILE_ROWS; y += side {
		for x := u32(0); x + side <= abi.SHADOW_TILE_COLUMNS; x += side {
			free := true
			for row in y ..< y + side {free &&= cells[row] & (mask << x) == 0}
			if !free {continue}
			for row in y ..< y + side {cells[row] |= mask << x}
			return {u8(x), u8(y)}, true
		}
	}
	return {}, false
}

// The cells of the tiles of a light, given back.
@(private)
shadow_cells_give :: proc "contextless" (cells: ^[abi.SHADOW_TILE_ROWS]u32, l: ^Shadow_Light) {
	side := u32(1) << l.step
	for at, face in l.cells {
		if l.faces & (1 << u32(face)) == 0 && !(face == 0 && l.faces & (1 << SHADOW_SPOT_FACE) != 0) {continue}
		for row in u32(at.y) ..< u32(at.y) + side {cells[row] &~= (u32(1) << side - 1) << u32(at.x)}
	}
	l.faces = 0
}

// Tiles of a step for the faces of a light, all or none.
@(private)
shadow_cells_fit :: proc "contextless" (cells: ^[abi.SHADOW_TILE_ROWS]u32, l: ^Shadow_Light, faces, step: u32) -> bool {
	trial := cells^
	placed: [SHADOW_LIGHT_MAPS][2]u8
	for face in 0 ..< u32(SHADOW_LIGHT_MAPS) {
		if faces & (1 << face) == 0 && !(face == 0 && faces & (1 << SHADOW_SPOT_FACE) != 0) {continue}
		placed[face] = shadow_cells_take(&trial, 1 << step) or_return
	}
	cells^, l.cells, l.faces, l.step, l.drawn = trial, placed, faces, step, false
	return true
}

// The step of the tiles of a light whose sphere spans `pixels` of the view,
// of one that holds `held` (-1: none): the step it asks for, once it passes
// the one held by SHADOW_TILE_SLACK.
@(private)
shadow_tile_step :: proc "contextless" (pixels: f32, held: int, most: int) -> int {
	want :: proc "contextless" (pixels: f32, most: int) -> int {
		return clamp(int(math.ceil(math.log2(max(pixels * SHADOW_TILE_PIXELS / f32(abi.SHADOW_TILE), 1e-6)))), 0, most)
	}
	if held < 0 {return want(pixels, most)}
	return clamp(held, want(pixels / SHADOW_TILE_SLACK, most), want(pixels * SHADOW_TILE_SLACK, most))
}

// The cell of SHADOW_CULL_STEP of the world that holds an eye relative to the origin.
@(private)
shadow_cull_cell :: proc "contextless" (eye, origin: Vec3) -> (cell: [3]i32) {
	for axis in 0 ..< 3 {cell[axis] = i32(clamp(math.floor((f64(eye[axis]) + f64(origin[axis])) / f64(SHADOW_CULL_STEP)), -2e9, 2e9))}
	return
}

// The middle of a cell relative to the origin, and how much farther than its
// cull distance an instance of a batch lies from it before the tiles leave it
// out: half the diagonal of the cell grown by its margin, so that what the
// view draws from any eye the cell holds casts.
@(private)
shadow_cull_eye :: proc "contextless" (cell: [3]i32, origin: Vec3) -> (eye: Vec4) {
	for axis in 0 ..< 3 {eye[axis] = f32((f64(cell[axis]) + 0.5) * f64(SHADOW_CULL_STEP) - f64(origin[axis]))}
	eye.w = 0.5 * (SHADOW_CULL_STEP + 2 * SHADOW_CULL_MARGIN) * math.SQRT_THREE
	return
}

// Whether a cell still holds an eye relative to the origin: within its margin past it.
@(private)
shadow_cull_holds :: proc "contextless" (cell: [3]i32, eye, origin: Vec3) -> bool {
	for axis in 0 ..< 3 {
		at := f64(eye[axis]) + f64(origin[axis]) - f64(cell[axis]) * f64(SHADOW_CULL_STEP)
		if at < -f64(SHADOW_CULL_MARGIN) || at > f64(SHADOW_CULL_STEP + SHADOW_CULL_MARGIN) {return false}
	}
	return true
}

// What changed for the shadows since the frame before (Scene_State.shadow_stale),
// given to the atlas of every view as what its tiles draw again. Once a
// frame that draws the scene.
@(private)
shadow_changes_give :: proc(r: ^Renderer) {
	stale := &r.scene.shadow_stale
	if stale.count == 0 && !stale.covers {return}
	give :: proc "contextless" (to: ^Shadow_Atlas, stale: ^Occluder_Changes) {
		to.changes.covers ||= stale.covers
		for box in stale.boxes[:stale.count] {occluder_add(&to.changes, box.instance, box.low, box.high)}
	}
	give(&r.main.targets.shadow_atlas, stale)
	for &view in r.views {give(&view.targets.shadow_atlas, stale)}
	for &view in r.texture_views {if view.texture != 0 {give(&view.targets.shadow_atlas, stale)}}
	stale^ = {}
}

// The maps of this frame and those it draws.
@(private)
Shadow_Plan :: struct {
	maps:   [SHADOW_MAPS]Gpu_Shadow_Map,
	draws:  [SHADOW_MAPS]u32,
	count:  u32, // of the draws
	levels: u32, // of the sun
	cull:   Vec4, // the eye the tiles leave out the batches past their cull distance from (shadow_cull_eye)
	any:    bool,
}

// The tiles of the lights of a view this frame, into the plan: the lights
// that light most of the view keep their block of maps while they are
// chosen, the others take a free one, the most first; each takes tiles of
// the step its share of the screen asks for, or of the largest below it the
// cells have room for, and one they have no room for at all waits without
// tiles, its light traced as before, until another gives its cells back: no
// light gives up its tiles for another, so none goes back and forth. The
// tiles of a light are drawn where they are new, the light changed, or a box
// of what changed reaches its sphere.
@(private)
shadow_light_tiles :: proc(p: ^Pass, a: ^Shadow_Atlas, plan: ^Shadow_Plan) {
	r, t := p.r, p.t
	s := &r.scene
	camera := p.camera
	eye := p.frame.camera_position.xyz
	forward := linalg.normalize(camera.forward)
	aspect := f32(t.width) / f32(max(t.height, 1))
	tan_y := math.tan(math.to_radians(camera.fov_y) * 0.5)
	chosen: [SHADOW_LIGHTS]int
	shares: [SHADOW_LIGHTS]f32
	picked := 0
	held :: proc(a: ^Shadow_Atlas, light: int) -> bool {
		for l in a.lights {if int(l.light) - 1 == light {return true}}
		return false
	}
	for light, i in s.lights {
		if camera.projection == .Orthographic {break}
		// A light turned off, with no place or without shadows casts none.
		if s.light_shadowless[i] || !light_placed(light) || !(light.color_intensity.w > 0) || !(max(light.color_intensity.x, light.color_intensity.y, light.color_intensity.z) > 0) {continue}
		share := shadow_light_share(light, eye, forward, tan_y, aspect, p.frame.frustum)
		if share < (SHADOW_LIGHT_KEEP if held(a, i) else SHADOW_LIGHT_SHARE) {continue}
		at := picked
		for at > 0 && shares[at - 1] < share {at -= 1}
		if at >= SHADOW_LIGHTS {continue}
		for k := min(picked, SHADOW_LIGHTS - 1); k > at; k -= 1 {chosen[k], shares[k] = chosen[k - 1], shares[k - 1]}
		chosen[at], shares[at] = i, share
		picked = min(picked + 1, SHADOW_LIGHTS)
	}
	// The lights no longer chosen give their cells back.
	for &l in a.lights {
		kept := false
		for k in 0 ..< picked {kept ||= chosen[k] == int(l.light) - 1}
		if l.light != 0 && !kept {
			shadow_cells_give(&a.cells, &l)
			l = {}
		}
	}
	// The cell of the eye the tiles leave out the batches past their cull
	// distance from: where it changed, the tiles of the lights about as far
	// from it as a cull distance hold instances that came or went.
	if a.tables != s.batch.tables {
		a.tables, a.cull_near, a.cull_far = s.batch.tables, max(f32), 0
		for index in s.batch.drawn {
			desc := &s.batch.records[index].desc
			if .Casts_Shadow not_in desc.flags || !(desc.cull_distance > 0) {continue}
			a.cull_near, a.cull_far = min(a.cull_near, desc.cull_distance), max(a.cull_far, desc.cull_distance)
		}
	}
	cell := shadow_cull_cell(eye, r.origin)
	if a.culled && shadow_cull_holds(a.cull, eye, r.origin) {cell = a.cull}
	moved := a.culled && cell != a.cull
	before := shadow_cull_eye(a.cull, r.origin)
	a.cull, a.culled = cell, true
	plan.cull = shadow_cull_eye(cell, r.origin)
	pixels := f32(t.width) * f32(t.height)
	for k in 0 ..< picked {
		light := s.lights[chosen[k]]
		block := -1
		for &l, j in a.lights {if int(l.light) - 1 == chosen[k] {block = j}}
		for &l, j in a.lights {if block < 0 && l.light == 0 {block = j}}
		if block < 0 {continue}
		l := &a.lights[block]
		maps, faces := shadow_light_maps(light)
		cone := faces & (1 << SHADOW_SPOT_FACE) != 0
		step := shadow_tile_step(math.sqrt(shares[k] * pixels), int(l.step) if l.light != 0 else -1, abi.SHADOW_TILE_STEPS - 1 if cone else abi.SHADOW_TILE_STEPS - 2)
		if l.light == 0 || l.faces != faces || int(l.step) != step {
			// Other tiles: one that holds tiles for these faces takes others only
			// at the step it asks for, and keeps its own where the cells have no
			// room for them; a new one takes the largest step they have room for.
			was, cells := l^, a.cells
			same := l.light != 0 && l.faces == faces
			if l.light != 0 {shadow_cells_give(&cells, l)}
			fit := false
			for size := step; size >= 0 && !fit; size -= 1 {
				fit = shadow_cells_fit(&cells, l, faces, u32(size))
				if same {break}
			}
			if !fit && same {
				l^ = was
			} else {
				a.cells = cells
				if !fit {
					l^ = {}
					continue
				}
				l.light = i32(chosen[k]) + 1
			}
		}
		c, range := light.position_range.xyz, light.position_range.w
		stale := !l.drawn || a.forget || a.changes.covers || mem.compare_ptrs(&l.held, &light, size_of(Gpu_Light)) != 0
		for box in a.changes.boxes[:a.changes.count] {
			if stale {break}
			nearest := linalg.clamp(c, box.low, box.high)
			stale = linalg.length2(nearest - c) <= range * range
		}
		if moved && !stale && a.cull_near <= a.cull_far {
			reach := range + plan.cull.w
			from, to := linalg.length(c - before.xyz), linalg.length(c - plan.cull.xyz)
			stale = min(from, to) - reach < a.cull_far && max(from, to) + reach > a.cull_near
		}
		l.held = light
		l.drawn = true
		side := abi.SHADOW_TILE << l.step
		for face in 0 ..< u32(SHADOW_LIGHT_MAPS) {
			if faces & (1 << face) == 0 && !(face == 0 && cone) {continue}
			index := SHADOW_SUN_LEVELS + block * SHADOW_LIGHT_MAPS + int(face)
			m := maps[face]
			m.rect = {u32(l.cells[face].x) * abi.SHADOW_TILE, abi.SHADOW_SUN_HEIGHT + u32(l.cells[face].y) * abi.SHADOW_TILE, side, u32(chosen[k])}
			plan.maps[index] = m
			plan.any = true
			if stale {
				plan.draws[plan.count] = u32(index)
				plan.count += 1
			}
		}
	}
	a.changes, a.forget = {}, false
}

// Whether a world-space AABB casts shadows into orthographic sun map `m` outside
// any finer cascade `inner` (when `has_inner` is true). In orthographic light
// space every sun ray is perpendicular to (right, up), so a caster whose light-
// space footprint lies strictly inside `inner` (with a margin for cascade blend)
// cannot shadow any pixel that samples `m`.
@(private)
shadow_sun_box_hits :: proc "contextless" (m: Gpu_Shadow_Map, low, high: Vec3, inner: Gpu_Shadow_Map = {}, has_inner := false) -> bool {
	c := (low + high) * 0.5
	e := (high - low) * 0.5
	d := c - m.origin
	rx := linalg.dot(d, m.right)
	ex := abs(m.right.x) * e.x + abs(m.right.y) * e.y + abs(m.right.z) * e.z
	if rx + ex < m.span.x || rx - ex > m.span.z {return false}
	ry := linalg.dot(d, m.up)
	ey := abs(m.up.x) * e.x + abs(m.up.y) * e.y + abs(m.up.z) * e.z
	if ry + ey < m.span.y || ry - ey > m.span.w {return false}
	rz := linalg.dot(d, m.forward)
	ez := abs(m.forward.x) * e.x + abs(m.forward.y) * e.y + abs(m.forward.z) * e.z
	if rz - ez > m.far {return false}
	if has_inner {
		// Leave a 4-texel border of `inner` so pixels near the cascade edge still see casters.
		pad := 4 * (inner.span.z - inner.span.x) / f32(abi.SHADOW_SUN_SIDE)
		if rx - ex >= inner.span.x + pad && rx + ex <= inner.span.z - pad &&
		   ry - ey >= inner.span.y + pad && ry + ey <= inner.span.w - pad {
			return false
		}
	}
	return true
}

// The maps of this frame: the levels of the sun whose map or casters changed,
// and the tiles of the lights whose casters changed; written to a buffer of
// this frame: a word for each light of the scene (its first map + 1, and from
// bit abi.SHADOW_LIGHT_FACES the faces it has), the rows of each map, then the
// maps the frame draws, a word each.
@(private)
shadow_atlas_plan :: proc(p: ^Pass, a: ^Shadow_Atlas, plan: ^Shadow_Plan) -> (rows: u32, ok: bool) {
	r := p.r
	s := &r.scene
	sun := s.sun
	if sun.enabled && r.settings.sun_shadows && !sun.shadowless && p.camera.projection != .Orthographic {
		plan.levels = u32(shadow_sun_levels(plan.maps[:], sun.direction, p.frame.camera_position.xyz, r.origin, p.camera.far, r.settings.sun_distance, s.bounds_min, s.bounds_max, s.has_bounds))
		eye := p.frame.camera_position.xyz
		cell := shadow_cull_cell(eye, r.origin)
		cull_moved := a.culled && !shadow_cull_holds(a.cull, eye, r.origin) && cell != a.cull && a.cull_near <= a.cull_far
		batch_sways := false
		if r.settings.wind_distance > 0 {
			for index in s.batch.drawn {
				desc := &s.batch.records[index].desc
				if .Casts_Shadow in desc.flags && desc.sway > 0 {batch_sways = true; break}
			}
		}
		for k in 0 ..< plan.levels {
			m := plan.maps[k]
			has_inner := k > 0
			inner := plan.maps[k - 1] if has_inner else Gpu_Shadow_Map{}
			texel := (m.span.z - m.span.x) / f32(abi.SHADOW_SUN_SIDE)
			// Timed wind sway only shifts shadow texels visibly on near cascades (<= 2 cm/texel).
			near_wind := texel <= 0.02
			stale := a.forget || p.cost != 0 || k >= a.sun_cached || a.changes.covers || cull_moved ||
				mem.compare_ptrs(&a.sun_maps[k], &m, size_of(Gpu_Shadow_Map)) != 0 ||
				(batch_sways && near_wind)
			for box in a.changes.boxes[:a.changes.count] {
				if stale {break}
				stale = shadow_sun_box_hits(m, box.low, box.high, inner, has_inner)
			}
			if !stale {
				for handle in s.pose_active {
					pose := pose_get(s, handle)
					if pose == nil || !(pose.dirty || pose.settle) || pose.first_instance < 0 {continue}
					if pose.sways && !near_wind {continue}
					for idx := pose.first_instance; idx >= 0; idx = s.instance_pose_next[idx] {
						inst := s.instances[idx]
						if inst.meta.x & INSTANCE_UNSHADOWED != 0 {continue}
						if shadow_sun_box_hits(m, inst.bounds_min.xyz, inst.bounds_max.xyz, inner, has_inner) {
							stale = true
							break
						}
					}
					if stale {break}
				}
			}
			a.sun_maps[k] = m
			if stale {
				plan.draws[plan.count] = k
				plan.count += 1
			}
		}
		a.sun_cached = plan.levels
		plan.any = plan.levels > 0
	} else {
		a.sun_cached = 0
	}
	a.levels = plan.levels
	shadow_light_tiles(p, a, plan)
	if !plan.any {return 0, true}
	rows = (u32(len(s.lights)) + 3) / 4
	draws := rows * 4 + SHADOW_MAPS * SHADOW_MAP_ROWS * 4
	words, data := rhi.frame_alloc_typed(r.device, u32, int(draws + plan.count))
	if words == nil {set_error(r, "transient ring exhausted with the shadow maps"); return 0, false}
	for &word in words[:rows * 4] {word = 0}
	copy(([^]Gpu_Shadow_Map)(raw_data(words[rows * 4:]))[:SHADOW_MAPS], plan.maps[:])
	for l, block in a.lights {
		if l.light != 0 {words[l.light - 1] = u32(SHADOW_SUN_LEVELS + block * SHADOW_LIGHT_MAPS + 1) | l.faces << abi.SHADOW_LIGHT_FACES}
	}
	copy(words[draws:], plan.draws[:plan.count])
	a.data = data
	return rows, true
}

// shadow_cull.slang Params_Block.
@(private)
Shadow_Params :: struct {
	rows, draws, draw_count, phase:                              u32,
	scene_groups, group_capacity, chunk_capacity, entry_capacity: u32,
	round, last, vertex_capacity, triangle_capacity:             u32,
	margin:                                                      f32,
	pad:                                                         [3]u32,
	cull:                                                        Vec4,
}

// The maps of the view this frame, drawn into its atlas; false while the
// view has none. What the passes after read of them is in the constants of
// the view (Gpu_Frame.sun_maps) and the buffer of the maps.
@(private)
shadow_atlas_pass :: proc(p: ^Pass) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	s := &r.scene
	if !p.draw {return false}
	a, d := &t.shadow_atlas, &r.shadow_buffers
	// The atlas holds nothing it can keep when new, the cut changed, or shadow list capacities changed.
	caps := [3]u32{s.cull_capacity[.Shadow_Groups], s.cull_capacity[.Shadow_Chunks], s.cull_capacity[.Shadow_Entries]}
	if a.depth == 0 || a.cut != r.settings.lod_error_pixels || a.cull_capacity != caps {a.forget = true}
	zone := render_zone_begin(r, "shadow plan")
	plan: Shadow_Plan
	rows, ok := shadow_atlas_plan(p, a, &plan)
	base.profile_end(zone)
	if !ok || !plan.any {return false}
	good := target(r, cmd, &a.depth, abi.SHADOW_ATLAS, abi.SHADOW_ATLAS_HEIGHT, .D32_Float, {.Depth_Target, .Sampled}, "shadow atlas")
	state_ok, _ := ensure_buffer(r, &d.state, size_of(Gpu_Cull_State), {.Storage, .Indirect, .Transfer_Dst}, "shadow map state")
	table_ok, _ := ensure_buffer(r, &d.table, a.data.size, {.Storage, .Transfer_Dst}, "shadow maps")
	if !good || !state_ok || !table_ok || s.shadow_groups == 0 || s.shadow_chunks == 0 || s.shadow_entries == 0 || s.shadow_raster_entries == 0 || s.raster_vertices == 0 || s.raster_indices == 0 {
		a.forget = true
		return false
	}
	a.cut = r.settings.lod_error_pixels
	a.cull_capacity = caps
	// What the passes after this one read of the maps (sun_shadow_seen): the
	// constants of the view are read when the frame runs.
	copy(p.frame.sun_map_rows[:], ([^][4]u32)(raw_data(plan.maps[:]))[:plan.levels * SHADOW_MAP_ROWS])
	p.frame.sun_maps = {plan.levels, rows, 1, 0}
	constants := (^Gpu_Frame)(p.constants.ptr)
	constants.sun_maps = p.frame.sun_maps
	constants.sun_map_rows = p.frame.sun_map_rows
	rhi.cmd_copy_buffer(cmd, a.data.buffer, a.data.offset, d.table, 0, a.data.size)
	if plan.count == 0 {return true}
	// The cull of the maps the frame draws: by batch, by instance, by cluster,
	// then the only round of the lists of the raster, which places the
	// vertices of the clusters and keeps the triangles that cover a texel.
	scene_groups := (u32(len(s.instances)) + abi.BATCH_GROUP - 1) / abi.BATCH_GROUP
	fixed := scene_groups * plan.count
	start, start_at := rhi.frame_alloc_typed(r.device, Gpu_Cull_State, 1)
	if start == nil {set_error(r, "transient ring exhausted with the cull of the shadow maps"); return true}
	start[0] = {chunk_dispatch = {0, 0, 1}, raster_dispatch = {0, 0, 1}, instance_dispatch = {min(fixed, abi.CULL_DISPATCH_X), (fixed + abi.CULL_DISPATCH_X - 1) / abi.CULL_DISPATCH_X, 1}}
	rhi.cmd_copy_buffer(cmd, start_at.buffer, start_at.offset, d.state, 0, size_of(Gpu_Cull_State))
	rhi.cmd_fill_buffer(cmd, r.stats_buffer, u64(offset_of(Gpu_Cull_Stats, shadow_rows)), size_of(Gpu_Cull_Stats{}.shadow_rows), 0)
	if drawn, drawn_at := rhi.frame_alloc_typed(r.device, u32, 1); drawn != nil {
		drawn[0] = plan.count
		rhi.cmd_copy_buffer(cmd, drawn_at.buffer, drawn_at.offset, r.stats_buffer, u64(offset_of(Gpu_Cull_Stats, shadow) + offset_of(Shadow_Stats, maps)), 4)
	}
	params := Shadow_Params{
		rows = rows, draws = rows * 4 + SHADOW_MAPS * SHADOW_MAP_ROWS * 4, draw_count = plan.count, scene_groups = scene_groups,
		group_capacity = s.cull_capacity[.Shadow_Groups], chunk_capacity = s.cull_capacity[.Shadow_Chunks], entry_capacity = s.cull_capacity[.Shadow_Entries],
		cull = plan.cull,
	}
	rhi.cmd_timestamp(cmd, "shadow cull")
	bind :: proc(p: ^Pass, pipeline: Pipeline_Id, params: ^Shadow_Params) {
		r, cmd := p.r, p.cmd
		s, d := &r.scene, &r.shadow_buffers
		rhi.cmd_bind_pipeline(cmd, r.pipelines[pipeline])
		set_params(cmd, params)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS0, d.table)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.shadow_chunks)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS2, d.state)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS3, r.stats_buffer)
	}
	if batches := u32(len(s.batch.drawn)) * plan.count; batches > 0 {
		params.phase = abi.CULL_PHASE_BATCHES
		bind(p, .Shadow_Maps, &params)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS4, s.shadow_groups)
		groups := (batches + abi.BATCH_GROUP - 1) / abi.BATCH_GROUP
		rhi.cmd_dispatch(cmd, min(groups, abi.CULL_DISPATCH_X), (groups + abi.CULL_DISPATCH_X - 1) / abi.CULL_DISPATCH_X)
	}
	params.phase = 0
	bind(p, .Shadow_Maps, &params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, s.shadow_groups)
	rhi.cmd_dispatch_indirect(cmd, d.state, u64(offset_of(Gpu_Cull_State, instance_dispatch)))
	bind(p, .Shadow_Clusters_Cost if p.cost != 0 else .Shadow_Clusters, &params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, s.shadow_entries)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS5, s.shadow_raster_entries)
	if p.cost != 0 {rhi.cmd_bind_buffer(cmd, SLOT_PASS8, p.cost)}
	rhi.cmd_dispatch_indirect(cmd, d.state, u64(offset_of(Gpu_Cull_State, chunk_dispatch)))
	// What finds no room in the lists of the raster is left out and counted.
	rhi.cmd_timestamp(cmd, "shadow lists")
	lists := Raster_Round_Lists{state = d.state, visible = s.shadow_entries, entries = s.shadow_raster_entries, shadow = &params, maps = d.table}
	raster_round_record(r, cmd, 0, true, r.stats_buffer, &lists, p.cost)
	// The depth of the maps drawn: their squares of the atlas cleared, then a
	// draw of each raster bin the cull lists into, both faces of every triangle.
	rhi.cmd_timestamp(cmd, "shadow raster")
	pass := rhi.Render_Pass_Desc{name = "shadow atlas"}
	pass.depth = {texture = a.depth, load = .Load, store = .Store}
	rhi.cmd_begin_render_pass(cmd, &pass)
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Shadow_Map_Clear])
	set_params(cmd, &params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, d.table)
	rhi.cmd_draw(cmd, 6, plan.count)
	for pipeline, i in ([2]Pipeline_Id{.Shadow_Map, .Shadow_Map_Tested}) {
		rhi.cmd_bind_pipeline(cmd, r.pipelines[pipeline])
		set_params(cmd, &params)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS0, s.shadow_entries)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.raster_vertices)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS4, d.table)
		rhi.cmd_bind_index_buffer(cmd, s.raster_indices)
		bin := RASTER_BIN_TWO_SIDED | (RASTER_BIN_TESTED if i == 1 else 0)
		rhi.cmd_draw_indexed_indirect(cmd, d.state, u64(offset_of(Gpu_Cull_State, draws)) + u64(bin) * size_of(rhi.Draw_Indexed_Indirect), 1)
	}
	rhi.cmd_end_render_pass(cmd)
	return true
}

@(private)
destroy_shadow_atlas :: proc(r: ^Renderer, t: ^Targets) {
	if t.shadow_atlas.depth != 0 {rhi.texture_destroy(r.device, t.shadow_atlas.depth)}
	t.shadow_atlas = {}
}
