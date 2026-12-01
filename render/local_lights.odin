package mirai_render

import "core:math"
import "core:math/linalg"
import "core:slice"
import "mirai:render/abi"
import "mirai:rhi"

// The local lights of a view, drawn every frame. The lights it may see, and the
// clusters of them (light_clusters_build), take a row each; one that casts
// shadows takes a square of one atlas for each face of the cube around it the
// view may see through (a spot, one): as many texels a side as it spans
// pixels, so the texels of all of them follow the pixels they light. The light
// of a pixel adds the rows its tile holds (light_tiles.comp,
// local_light.slang). Nothing of the frame before.

LIGHT_ROWS :: abi.LIGHT_GROUP * abi.LIGHT_GROUPS // rows a view takes at the most, those that span the most pixels
LIGHT_FACES :: 2048          // and faces
LIGHT_ATLASES :: [3]u32{2048, 4096, 8192} // texels a side of the atlas of the faces: the first that holds them, up to Settings.light_atlas
LIGHT_FACE_SIDE :: f32(512)  // texels of the largest face
LIGHT_FACE_STEP :: f32(16)   // the sides of the faces are a multiple of this many texels
LIGHT_FILL :: f32(0.85)      // of the atlas, the share the faces are asked to take: the smaller squares leave what they do not fill
LIGHT_OFF :: f32(0.75)       // of the error the levels of the view may show, how far a lookup moves off its surface: the maps draw levels of their own
LIGHT_GUARD :: f32(6)        // texels a face of a cube draws past its neighbors, all a lookup reads there
LIGHT_CLEARANCE :: f32(1.75) // radii of a light within which nothing casts its shadow: the lamp that holds it
LIGHT_LEAST_PIXELS :: f32(0.5) // radius in pixels from which a light lights, all of it a pixel past
@(private)
LIGHT_CLUSTERS :: abi.LIGHT_CLUSTERS_X * abi.LIGHT_CLUSTERS_Y * abi.LIGHT_CLUSTERS_Z
LIGHT_WHOLE :: f32(0.8)      // of the reach of a cluster, where a place starts to take it whole (light_whole of light_lists.slang)
LIGHT_REACH :: [2]f32{1.5, 8} // of how far a cluster spreads, the least of its reach, and what of it over the square root of how many lights it holds: those of a few are apart
LIGHT_CLUSTER_LEVELS :: 8    // cells of the grid of the world whose lights form clusters, each level twice as wide as the one before
LIGHT_CELL :: f32(0.25)      // metres of a cell of the first
LIGHT_SPREAD :: f32(0.4)     // of the least range of the lights of a cluster, the most they spread about it: past it a place reached by some would not be by the cluster

// A light, or the lights of a cell of the world as one as wide as they spread
// (light_lists.slang, light_row_share): where a place takes it whole, and the
// cluster that takes its place farther.
Light_Cluster :: struct {
	light:  Gpu_Light,
	source: u32, // the light of the scene; max(u32): a cluster
	reach:  f32, // 0: of a light
	spread: f32, // of its lights about it, metres
	count:  f32, // of its lights
	over:   i32, // the cluster that holds it; -1: none
	shadowless: bool,
}

// A row of the lists (Light_Row of light_lists.slang).
Gpu_Light_Row :: struct {
	light:   Gpu_Light,
	cluster: Vec4, // where the cluster that holds it is, and its reach; 0: none does
	reach:   f32,
	faces:   u32,  // low half: those of the cube it has, or LIGHT_ONE_FACE; the other, the first of them
	extent:  f32,  // how far past its middle it is
	fades:   u32,  // two halves: of its light and of its shadow
}
#assert(size_of(Gpu_Light_Row) == abi.LIGHT_ROW_WORDS * size_of(u32))

@(private)
Light_Pick :: struct {cluster: u32, pixels: f32, code: u64}
// A light or a cluster and the code of its cell.
@(private)
Light_Keyed :: struct {at: u32, code: u64}

@(private)
Local_Lights :: struct {
	lists:    rhi.Buffer, // light_lists.slang
	atlases:  [len(LIGHT_ATLASES)]rhi.Texture,
	which:    int, // of them, the one of the view
	clusters: [dynamic]Light_Cluster, // of the scene: its lights and then their clusters
	built:    bool, // clusters are those of the lights of now
	order:    [dynamic]u32,
	keyed:    [dynamic]Light_Keyed,
	picks:    [dynamic]Light_Pick,
	rows:     [dynamic]Gpu_Light_Row,
	groups:   [dynamic]Vec4,
	faces:    [dynamic]Gpu_Map_Face,
	sides:    [dynamic]f32, // texels each face asks for
	squares:  [dynamic]Vec3, // where each is in the atlas, and its side
}

@(private)
local_lights_init :: proc(r: ^Renderer) {
	l, a := &r.scene.local, r.allocator
	l.clusters = make([dynamic]Light_Cluster, a)
	l.order = make([dynamic]u32, a)
	l.picks = make([dynamic]Light_Pick, a)
	l.rows = make([dynamic]Gpu_Light_Row, a)
	l.groups = make([dynamic]Vec4, a)
	l.faces = make([dynamic]Gpu_Map_Face, a)
	l.sides = make([dynamic]f32, a)
	l.squares = make([dynamic]Vec3, a)
	l.keyed = make([dynamic]Light_Keyed, a)
}

@(private)
local_lights_destroy :: proc(r: ^Renderer) {
	l := &r.scene.local
	for t in l.atlases {if t != 0 {rhi.texture_destroy(r.device, t)}}
	if l.lists != 0 {rhi.buffer_destroy(r.device, l.lists)}
	delete(l.clusters); delete(l.order); delete(l.picks); delete(l.rows); delete(l.groups); delete(l.faces); delete(l.sides); delete(l.squares); delete(l.keyed)
	l^ = {}
}

// A light with no place lights nothing.
@(private = "file")
light_placed :: proc "contextless" (l: Gpu_Light) -> bool {
	p := l.position_range
	return p.x - p.x == 0 && p.y - p.y == 0 && p.z - p.z == 0
}

// The bits of a cell, those of its three axes one after another, so that cells
// near one another are.
@(private = "file")
cell_code :: proc "contextless" (p: Vec3) -> (code: u64) {
	q := linalg.clamp(linalg.array_cast(linalg.floor(p), i32) + 1 << 20, [3]i32{0, 0, 0}, [3]i32{1 << 21 - 1, 1 << 21 - 1, 1 << 21 - 1})
	for b in u32(0) ..< 21 do for a in 0 ..< 3 {code |= u64(q[a] >> b & 1) << (b * 3 + u32(a))}
	return
}

// The lights of the scene and the clusters of those of a cell, of a cell twice
// as wide, and so on: which lights a cluster holds depends on where they are
// alone. Spots, rectangles and what projects an image are in none: what they
// give a place is not what one light in their place would.
@(private = "file")
light_clusters_build :: proc(r: ^Renderer) -> bool {
	s := &r.scene
	l := &s.local
	if l.built {return true}
	clear(&l.clusters)
	clear(&l.order)
	if reserve(&l.clusters, 2 * len(s.lights)) != nil || reserve(&l.order, len(s.lights)) != nil {return false}
	for light, i in s.lights {
		append(&l.clusters, Light_Cluster{light = light, source = u32(i), over = -1, count = 1, shadowless = s.light_shadowless[i]})
		if light_placed(light) && light.direction_cone.w == GPU_LIGHT_POINT && light.size.y == 0 && !s.light_shadowless[i] {append(&l.order, u32(i))}
	}
	l.built = true
	if len(l.order) < 2 {return true}
	if resize(&l.keyed, len(l.order)) != nil {return false}
	items := l.keyed[:]
	for at, k in l.order {items[k] = {at, cell_code(l.clusters[at].light.position_range.xyz / LIGHT_CELL)}}
	slice.sort_by(items, proc(a, b: Light_Keyed) -> bool {return a.code < b.code || a.code == b.code && a.at < b.at})
	count := len(items)
	for level in u32(0) ..< LIGHT_CLUSTER_LEVELS {
		kept := 0
		for first := 0; first < count; {
			end := first + 1
			key := items[first].code >> (3 * level)
			for end < count && items[end].code >> (3 * level) == key {end += 1}
			made := items[first]
			if end - first > 1 && cluster_make(l, items[first:end], u32(len(l.clusters))) {made.at = u32(len(l.clusters) - 1)} else {
				// Those that form none stay what they are, for a wider cell.
				for item in items[first:end] {
					items[kept] = item
					kept += 1
				}
				first = end
				continue
			}
			items[kept] = made
			kept += 1
			first = end
		}
		count = kept
	}
	return true
}

// The cluster of some lights and clusters, the next one; false where they
// spread too far for it.
@(private = "file")
cluster_make :: proc(l: ^Local_Lights, items: []Light_Keyed, index: u32) -> bool {
	cluster := Light_Cluster{source = max(u32), over = -1}
	place, color: Vec3
	weight, power, range, spread2: f32
	least := max(f32)
	for item in items {
		c := &l.clusters[item.at]
		w := c.light.color_intensity.w * luminance_of(c.light.color_intensity.xyz)
		place += c.light.position_range.xyz * w
		color += c.light.color_intensity.xyz * c.light.color_intensity.w
		range += c.light.position_range.w * w
		power += c.light.color_intensity.w
		weight += w
		least = min(least, c.light.position_range.w)
	}
	if !(weight > 0) {return false}
	place /= weight
	for item in items {
		c := &l.clusters[item.at]
		w := c.light.color_intensity.w * luminance_of(c.light.color_intensity.xyz)
		apart := linalg.length(c.light.position_range.xyz - place)
		cluster.spread = max(cluster.spread, apart + c.spread)
		cluster.count += c.count
		spread2 += (apart * apart + c.light.size.x * c.light.size.x) * w
		cluster.reach = max(cluster.reach, (c.reach + apart) / LIGHT_WHOLE)
	}
	if cluster.spread > LIGHT_SPREAD * least {return false}
	cluster.reach = max(cluster.reach, max(LIGHT_REACH.x, LIGHT_REACH.y / math.sqrt(cluster.count)) * cluster.spread)
	color /= power
	wide := math.sqrt(spread2 / weight)
	cluster.light = Gpu_Light{
		// What of its lights a place past the mean of their ranges is still reached by.
		position_range = {place.x, place.y, place.z, range / weight + 0.5 * wide},
		color_intensity = {color.x, color.y, color.z, power},
		direction_cone = {0, 0, 0, GPU_LIGHT_POINT},
		size = {wide, 0, 0, 0}, axis = {0, 0, 0, light_shares(1, 1)},
	}
	if _, error := append(&l.clusters, cluster); error != nil {return false}
	for item in items {l.clusters[item.at].over = i32(index)}
	return true
}

// Of a direction of a cube, in the order of light_face_of, the axes of the view along it.
@(private = "file")
cube_axes :: proc "contextless" (face: u32) -> (right, up, forward: Vec3) {
	sign := f32(-1) if face & 1 != 0 else 1
	axis := face >> 1
	forward = {sign if axis == 0 else 0, sign if axis == 1 else 0, sign if axis == 2 else 0}
	reference := Vec3{0, 0, 1} if axis == 1 else Vec3{0, 1, 0}
	right = linalg.normalize(linalg.cross(forward, reference))
	up = linalg.cross(right, forward)
	return
}

// Whether the pyramid of a face reaches into the view: no plane of it has it behind.
@(private = "file")
face_seen :: proc "contextless" (eye, right, up, forward: Vec3, tangent, range: f32, frustum: [6]Vec4) -> bool {
	points := [5]Vec3{eye, eye + (forward + (right + up) * tangent) * range, eye + (forward + (right - up) * tangent) * range, eye + (forward - (right + up) * tangent) * range, eye + (forward - (right - up) * tangent) * range}
	for plane in frustum {
		behind := true
		for q in points {behind &&= linalg.dot(plane.xyz, q) + plane.w < 0}
		if behind {return false}
	}
	return true
}

// A perspective face of a light, its square to be placed.
@(private = "file")
face_add :: proc(l: ^Local_Lights, c, right, up, forward: Vec3, tangent, near, side: f32) {
	append(&l.faces, Gpu_Map_Face{
		x = {right.x, right.y, right.z, 1 / tangent}, y = {up.x, up.y, up.z, 0}, z = {0, 0, 0, near}, w = {forward.x, forward.y, forward.z, 0},
		eye = {c.x, c.y, c.z, 0},
	})
	append(&l.sides, side)
}

// The faces of a row that casts: `reach` metres about it are what it shades.
@(private = "file")
faces_add :: proc(l: ^Local_Lights, row: ^Gpu_Light_Row, reach, pixels: f32, frustum: [6]Vec4) {
	light := row.light
	c, range := light.position_range.xyz, min(light.position_range.w, reach)
	near := min(LIGHT_CLEARANCE * light.size.x + 0.02, 0.5 * range)
	wanted := clamp(2 * pixels, LIGHT_FACE_STEP, LIGHT_FACE_SIDE)
	row.faces = u32(MAP_FACES_LIGHTS + len(l.faces)) << 16
	if light.direction_cone.w > -1.5 && light.direction_cone.w > 0.2 {
		// A spot, but a wide one, a view along it.
		forward := light.direction_cone.xyz
		reference := Vec3{0, 0, 1} if abs(forward.y) > 0.99 else Vec3{0, 1, 0}
		right := linalg.normalize(linalg.cross(forward, reference))
		up := linalg.cross(right, forward)
		tangent := math.tan(math.acos(light.direction_cone.w)) * 1.02
		if len(l.faces) >= LIGHT_FACES || !face_seen(c, right, up, forward, tangent, range, frustum) {return}
		row.faces |= abi.LIGHT_ONE_FACE
		face_add(l, c, right, up, forward, tangent, near, clamp(wanted * tangent, LIGHT_FACE_STEP, LIGHT_FACE_SIDE))
		return
	}
	for face in u32(0) ..< 6 {
		if len(l.faces) >= LIGHT_FACES {break}
		right, up, forward := cube_axes(face)
		if light.direction_cone.w == GPU_LIGHT_RECT && linalg.dot(forward, light.direction_cone.xyz) < -0.8 {continue}
		if !face_seen(c, right, up, forward, 1, range, frustum) {continue}
		row.faces |= 1 << face
		face_add(l, c, right, up, forward, 1, near, wanted)
	}
}

// The squares of the faces in the atlas, the largest first along shelves, all
// smaller by as much as they take more than fits.
@(private = "file")
faces_pack :: proc(l: ^Local_Lights, most: u32) -> bool {
	area: f32
	for side in l.sides {area += side * side}
	all := LIGHT_ATLASES
	fit := 1
	for fit < len(all) && all[fit] <= most {fit += 1}
	sizes := all[:fit]
	l.which = len(sizes) - 1
	for side, i in sizes {if area <= f32(side * side) * LIGHT_FILL {l.which = i; break}}
	atlas := f32(sizes[l.which])
	scale := min(math.sqrt(atlas * atlas * LIGHT_FILL / max(area, 1)), 1)
	if resize(&l.order, len(l.sides)) != nil || resize(&l.squares, len(l.sides)) != nil {return false}
	order, squares := l.order[:], l.squares[:]
	for &at, i in order {at = u32(i)}
	for _ in 0 ..< 8 {
		for side, i in l.sides {squares[i].z = max(math.floor(side * scale / LIGHT_FACE_STEP) * LIGHT_FACE_STEP, LIGHT_FACE_STEP)}
		context.user_ptr = raw_data(squares)
		slice.sort_by(order, proc(a, b: u32) -> bool {
			squares := ([^]Vec3)(context.user_ptr)
			return squares[a].z > squares[b].z || squares[a].z == squares[b].z && a < b
		})
		x, y, shelf: f32
		fits := true
		for i in order {
			side := squares[i].z
			if x + side > atlas {
				x, y = 0, y + shelf
				shelf = 0
			}
			if shelf == 0 {shelf = side}
			if y + side > atlas {fits = false; break}
			squares[i].xy = {x, y}
			x += side
		}
		if fits {break}
		if l.which + 1 < len(sizes) {
			l.which += 1
			atlas = f32(sizes[l.which])
		} else {scale *= 0.9}
	}
	for &face, i in l.faces {
		side := squares[i].z
		// What a face of a cube draws past it, and the metres of a texel a metre away.
		inverse := face.x.w
		if inverse == 1 {inverse = 1 / (1 + 2 * LIGHT_GUARD / side)}
		face.x, face.y = {face.x.x * inverse, face.x.y * inverse, face.x.z * inverse, 0}, {face.y.x * inverse, face.y.y * inverse, face.y.z * inverse, 0}
		face.eye.w = 2 / (inverse * side)
		face.square = {side / atlas, side / atlas, 2 * (squares[i].x + 0.5 * side) / atlas - 1, 1 - 2 * (squares[i].y + 0.5 * side) / atlas}
	}
	return true
}

// The rows of the view, their faces and their groups.
@(private = "file")
local_lights_pick :: proc(p: ^Pass) -> bool {
	r := p.r
	l := &r.scene.local
	clear(&l.rows); clear(&l.faces); clear(&l.sides); clear(&l.groups); clear(&l.picks)
	if !light_clusters_build(r) {return false}
	eye := p.camera.position
	pixel := max(p.frame.footprint.y, 1e-9)
	everywhere := p.nested_count > 0 // what a nested view shows is out of the planes of the view
	// How much of the radius a row shades by: that of its light, or what its cluster leaves it.
	shades_to :: proc(l: ^Local_Lights, c: ^Light_Cluster) -> (reach: f32) {
		reach = c.light.position_range.w
		if c.over >= 0 {
			over := &l.clusters[c.over]
			reach = min(reach, over.reach + linalg.length(over.light.position_range.xyz - c.light.position_range.xyz))
		}
		return
	}
	for &c, i in l.clusters {
		light := c.light
		if !light_placed(light) || !(light.color_intensity.w > 0) || !(max(light.color_intensity.x, light.color_intensity.y, light.color_intensity.z) > 0) {continue}
		center, reach := light.position_range.xyz, shades_to(l, &c)
		if reach <= 0 {continue}
		// A cluster that only starts to be taken past where its light ends gives none.
		if c.reach > 0 && c.reach * LIGHT_WHOLE >= light.position_range.w {continue}
		outside := false
		for plane in p.frame.frustum {outside ||= linalg.dot(plane.xyz, center) + plane.w < -reach}
		if outside && !everywhere {continue}
		d := linalg.length(center - eye)
		pixels := min(reach / math.sqrt(d * d - reach * reach) / pixel, 4096) if d > reach * 1.001 else 4096
		if pixels < LIGHT_LEAST_PIXELS {continue}
		append(&l.picks, Light_Pick{u32(i), pixels, cell_code((center - eye) / 4)})
	}
	picks := l.picks[:]
	least: f32
	if len(picks) > LIGHT_ROWS {
		slice.sort_by(picks, proc(a, b: Light_Pick) -> bool {return a.pixels > b.pixels})
		least = picks[LIGHT_ROWS].pixels
		picks = picks[:LIGHT_ROWS]
	}
	slice.sort_by(picks, proc(a, b: Light_Pick) -> bool {return a.code < b.code || a.code == b.code && a.cluster < b.cluster})
	frustum := p.frame.frustum if !everywhere else {}
	for pick in picks {
		c := &l.clusters[pick.cluster]
		shows := clamp(pick.pixels - max(LIGHT_LEAST_PIXELS, least), 0, 1)
		shades := clamp(pick.pixels / max(r.settings.light_pixels, 1) - 1, 0, 1) if !c.shadowless && r.settings.light_atlas > 0 else 0
		size := c.light.size
		row := Gpu_Light_Row{light = c.light, reach = c.reach, extent = linalg.length(size.yz) if c.light.direction_cone.w == GPU_LIGHT_RECT else size.x + size.y}
		if c.over >= 0 {
			over := &l.clusters[c.over]
			at := over.light.position_range
			row.cluster = {at.x, at.y, at.z, over.reach}
		}
		if shades > 0 {faces_add(l, &row, shades_to(l, c), pick.pixels, frustum)}
		row.fades = u32(transmute(u16)f16(shows)) | u32(transmute(u16)f16(shades)) << 16
		append(&l.rows, row)
	}
	for first := 0; first < len(l.rows); first += abi.LIGHT_GROUP {
		rows := l.rows[first:min(first + abi.LIGHT_GROUP, len(l.rows))]
		low, high := Vec3{max(f32), max(f32), max(f32)}, Vec3{min(f32), min(f32), min(f32)}
		for row in rows {low, high = linalg.min(low, row.light.position_range.xyz - row.light.position_range.w), linalg.max(high, row.light.position_range.xyz + row.light.position_range.w)}
		center := (low + high) * 0.5
		radius: f32
		for row in rows {radius = max(radius, linalg.length(row.light.position_range.xyz - center) + row.light.position_range.w)}
		append(&l.groups, Vec4{center.x, center.y, center.z, radius})
	}
	return faces_pack(l, r.settings.light_atlas)
}

// The rows of the local lights of the view, to their buffer, and the faces of
// their maps, past those of the sun and the sky; and the rows each tile takes.
@(private)
local_lights_record :: proc(p: ^Pass, light: ^Gpu_Light_Frame) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	s := &r.scene
	l := &s.local
	if !local_lights_pick(p) {set_error(r, "out of memory for the rows of the local lights"); return false}
	across, down := groups(t.width, abi.LIGHT_TILE), groups(t.height, abi.LIGHT_TILE)
	rows_at := u64(abi.LIGHT_WORDS_GROUPS + abi.LIGHT_GROUPS * 4)
	far_at := rows_at + u64(LIGHT_ROWS * abi.LIGHT_ROW_WORDS)
	shown_at := far_at + u64(LIGHT_ROWS * 6)
	words := shown_at + SUN_LEVELS * abi.SUN_SHOWN + LIGHT_CLUSTERS * (abi.LIGHT_CLUSTER_LIGHTS / 2 + 1) + u64(across * down) * (abi.LIGHT_TILE_LIGHTS / 2 + 1)
	ok, _ := ensure_buffer(r, &l.lists, words * size_of(u32), {.Storage, .Transfer_Dst}, "local lights")
	if !ok {set_error(r, "local lights: %s", rhi.device_error(r.device)); return false}
	low, high := Vec3{max(f32), max(f32), max(f32)}, Vec3{min(f32), min(f32), min(f32)}
	for g in l.groups {low, high = linalg.min(low, g.xyz - g.w), linalg.max(high, g.xyz + g.w)}
	side := u32(0)
	if len(l.faces) > 0 {
		sizes := LIGHT_ATLASES
		side = sizes[l.which]
		if l.atlases[l.which] == 0 {l.atlases[l.which] = rhi.texture_create(r.device, {width = side, height = side, format = .D32_Float, usage = {.Sampled, .Depth_Target}, name = "light maps"})}
		if l.atlases[l.which] == 0 {set_error(r, "local lights: the GPU has no memory for their maps"); return false}
	}
	// Something between the eye and what it sees takes light: what blends, and what extensions draw over the image.
	medium := len(s.blend.entries) > 0 || p.blend || stage_asked(r, .Lit)
	light.local, light.local_off = {u32(len(l.rows)), across, down, side}, {LIGHT_OFF * r.settings.geometry_detail, 0, 0, 0}
	(cast(^Gpu_Light_Frame)s.lighting.constants.ptr)^ = light^
	header := [16]u32{1 = u32(len(l.groups)), 7 = u32(medium) | u32(p.blends) << 1}
	for a in 0 ..< 3 {header[8 + a], header[12 + a] = transmute(u32)low[a], transmute(u32)high[a]}
	if !upload_transient(r, cmd, header[:], l.lists) {return false}
	s.maps.params.rows, s.maps.params.groups = u32(len(l.rows)), u32(len(l.groups))
	if !upload_transient(r, cmd, l.groups[:], l.lists, abi.LIGHT_WORDS_GROUPS * size_of(u32)) || !upload_transient(r, cmd, l.rows[:], l.lists, rows_at * size_of(u32)) {return false}
	ok, _ = ensure_buffer(r, &s.maps.faces, u64(MAP_FACES_LIGHTS + LIGHT_FACES) * size_of(Gpu_Map_Face), {.Storage, .Transfer_Dst}, "map faces")
	if !ok || !upload_transient(r, cmd, l.faces[:], s.maps.faces, MAP_FACES_LIGHTS * size_of(Gpu_Map_Face)) {return false}
	rhi.cmd_timestamp(cmd, "light tiles")
	rhi.cmd_fill_buffer(cmd, l.lists, shown_at * size_of(u32), SUN_LEVELS * abi.SUN_SHOWN * size_of(u32), 0)
	if len(l.rows) > 0 {rhi.cmd_fill_buffer(cmd, l.lists, far_at * size_of(u32), u64(len(l.rows) * 6) * size_of(u32), 0)}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Light_Tiles])
	rhi.cmd_bind_transient(cmd, SLOT_LIGHT, s.lighting.constants)
	rhi.cmd_bind_buffer(cmd, SLOT_LIGHT_LISTS, l.lists)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.linear_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.normal)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.blend_depth if p.blends else r.dummy_texture)
	rhi.cmd_dispatch(cmd, across, down)
	if medium && len(l.rows) > 0 {
		rhi.cmd_timestamp(cmd, "light clusters")
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Light_Clusters])
		rhi.cmd_bind_transient(cmd, SLOT_LIGHT, s.lighting.constants)
		rhi.cmd_bind_buffer(cmd, SLOT_LIGHT_LISTS, l.lists)
		rhi.cmd_dispatch(cmd, abi.LIGHT_CLUSTERS_X * abi.LIGHT_CLUSTERS_Y, abi.LIGHT_CLUSTERS_Z)
	}
	return true
}

// Lets go of the atlases larger than the settings take. No frame may be in flight.
@(private)
local_lights_trim :: proc(r: ^Renderer) {
	sizes := LIGHT_ATLASES
	for &atlas, i in r.scene.local.atlases {
		if atlas == 0 || sizes[i] <= r.settings.light_atlas {continue}
		rhi.texture_destroy(r.device, atlas)
		atlas = 0
	}
}

// The maps of the local lights.
@(private)
local_lights_maps :: proc(p: ^Pass) {
	l := &p.r.scene.local
	if len(l.faces) == 0 {return}
	rhi.cmd_timestamp(p.cmd, "light maps")
	map_pass(p, 1, l.atlases[l.which], "light maps")
}

// What the passes that light read of the local lights.
@(private)
local_lights_bind :: proc(r: ^Renderer, cmd: ^rhi.Command_List) {
	l := &r.scene.local
	rhi.cmd_bind_buffer(cmd, SLOT_LIGHT_LISTS, or_dummy(r, l.lists))
	rhi.cmd_bind_texture(cmd, SLOT_LIGHT_ATLAS, texture_or_dummy(r, l.atlases[l.which] if len(l.faces) > 0 else 0))
	rhi.cmd_bind_buffer(cmd, SLOT_LIGHT_FACES, or_dummy(r, r.scene.maps.faces))
}
