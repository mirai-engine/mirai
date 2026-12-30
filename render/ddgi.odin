package mirai_render

import "core:math"
import "core:math/linalg"
import "mirai:rhi"
import "mirai:render/abi"

// The probe volume: cascades around the primary focus and, on demand,
// a distant view, each twice as far apart as the one before (Settings.probe_spacing the
// first), probe_grid of them along x and z and half that along y. A cell of
// the world keeps its probe while the cascades scroll. Each frame traces at
// most probe_budget probes (ddgi_select.comp): those a new cell took that a
// pixel reads, those a change reached and, within a share each, the new ones
// no pixel reads and, by turns, the longest untraced against how much the
// pixels use them of those a change everywhere left behind or whose rays met
// what changes with nothing that says so (a program that reads the time),
// which wait longer for each turn that leaves their light where it was. A
// probe traces the same directions every time, whole and without
// hysteresis: one of a scene that did not change gives what it gave, and one
// that did follows at once. One whose light moved
// by more than a hundredth is traced again the next frame, until what its
// rays find (the probes around) settles.
//
// A probe keeps what each of its rays found (Probe_Hits): an update traces a
// ray again only where what it may meet changed and lights its hit again only
// where its lights did, and of the others it reads the bounces again.

IRRADIANCE_TILE :: abi.IRRADIANCE_TILE
DISTANCE_TILE   :: abi.DISTANCE_TILE
VOLUME_CASCADES_MAX :: abi.VOLUME_CASCADES_MAX
PROBE_GRID_MAX :: 32
// A total, quota, cutoff and counts by range per priority, then whether the view reads any probe.
PROBE_BUCKETS :: abi.PROBE_BUCKETS
PROBE_HISTOGRAM_WORDS :: (3 + abi.PROBE_RANGES) * PROBE_BUCKETS + 1
// The indirect dispatches of the update passes, in words: the trace, the
// passes per probe and the passes per 32 probes.
PROBE_DISPATCH_WORDS :: 12
// The probes each update that gathers the light of a world shown anew takes.
PROBE_WARM_BUDGET :: 2048
// Seconds a change keeps the probes it reaches traced.
PROBE_AWAKE :: f32(1)

// Bytes what the probes keep of their rays takes at most: where every probe
// does not fit them, they share the slots (probe_slots.slang).
PROBE_HITS_BYTES :: 128 << 20

// What the probes of the volume shown keep of their rays between updates
// (probe_hits.slang): PROBE_HIT_WORDS a ray of the probe that holds each slot,
// and the changes of the scene a probe checks it against when it is updated,
// the newest first, each with the update, plus one, that listed it. A probe
// last updated before a change that left the list (`lost`) traces all its rays.
Probe_Hits :: struct {
	records: rhi.Buffer,
	work:    rhi.Buffer, // one Gpu_Probe_Work per ray in the update budget
	slots:   rhi.Buffer, // a Probe_Slot each
	changes: rhi.Buffer,
	count:   u32,        // slots
	rays:    u32,        // of each
	budget:  u32,        // probes in work
	clear:   bool,       // the slots were made: no probe holds one
	listed:  [abi.PROBE_CHANGES_MAX]Probe_Change,
	listed_instances: [abi.PROBE_CHANGES_MAX]u32, // whose change each is; OCCLUDERS_MANY: of none, or several
	listed_count: int,
	lost:    u32,  // the update, plus one, of the newest change that left the list
	dirty:   bool, // the list is not the one the GPU has
}
// A change as the shaders read it: a box, low then high, with its kind
// (abi.PROBE_CHANGE_*) and the update that listed it, plus one; and the light
// of a shadow, or the sphere of a light that changed (xyz, w its reach).
Probe_Change :: struct {
	low:   Vec3,
	kind:  u32,
	high:  Vec3,
	stamp: u32,
	light: Vec4,
}
#assert(size_of(Probe_Change) == 48)
// A slot as the shaders read it (probe_slots.slang).
Probe_Slot :: struct {
	owner:      u32, // the probe that holds it, plus one; 0: none
	kept_until: u32, // the update until which a probe that is chosen leaves it to it
}
// Changes of one frame the list takes: every box, and as many of the lights and
// the shadows as fit. With more of these, the lights changed everywhere.
PROBE_CHANGES_FRAME :: abi.PROBE_CHANGES_MAX / 2
#assert(PROBE_CHANGES_FRAME >= PROBE_OCCLUDERS_MAX + LIGHT_CHANGES_MAX)
// How many times the size of a box the one that joins it to those of its
// instance in the updates before may have: larger, the ray that crosses where
// the instance no longer is costs more than the entry it saves.
PROBE_CHANGE_GROWS :: f32(1.5)

Ddgi_Clear :: enum u8 {None, Light, All}
Ddgi_Atlas :: struct {
	total:              u32,
	per_row:            u32,    // probes per row of the atlases
	probes:             rhi.Buffer,
	buckets:            rhi.Buffer,
	irradiance:         rhi.Texture,
	kept:               rhi.Texture, // the irradiance of each probe after its last trace, which the filter reads its neighbors from
	distance:           rhi.Texture,
}

Ddgi_State :: struct {
	using atlas:        Ddgi_Atlas,
	levels:             u32, // cascades per focus
	primary:            u32, // set nearest the primary camera
	centers:            [2]Vec3,
	other:              Vec3, // requested center of a distant view
	requested:          bool,
	other_nested:       bool, // it is of a nested view of the window, not of a camera that draws into a texture
	other_frame:        u64,  // the last frame such a view asked for it
	// The place of the cascades the atlases hold, of their last update: what
	// a pass that reads them before the update of a frame reads them with
	// (pass_contact), and what a distant view stepped back into takes again.
	prev_centers:       [2]Vec3,
	prev_corners:       [2 * VOLUME_CASCADES_MAX]Vec4,
	prev_cells:         [2 * VOLUME_CASCADES_MAX][4]i32,
	prev_cascades:      u32, // 0: the atlases hold no update yet
	counts:             [3]u32, // probes of a cascade along each axis
	cascades:           u32,
	spacing:            f32,    // of the first cascade
	rays_per_probe:     u32,
	budget:             u32,
	corners:            [2 * VOLUME_CASCADES_MAX]Vec4, // of this frame: the place of the lowest probe of each cascade, relative to the origin, w its spacing
	cells:              [2 * VOLUME_CASCADES_MAX][4]i32, // and its cell of the world
	quiet:              u32, // consecutive updates with no visible backlog or changing light
	pending:            [rhi.MAX_FRAMES_IN_FLIGHT]bool, // slots holding an update of this volume
	moved:              bool,   // a cascade took other cells this frame
	// The update, plus one, in which what rays meet last changed everywhere
	// and the one in which the lights did: what a probe keeps of its rays
	// from before is traced or lit again (probe_hits.slang).
	seen_everywhere:    u32,
	lit_everywhere:     u32,
	histogram:          rhi.Buffer,
	chosen:             rhi.Buffer, // count, then slots
	dispatch:           rhi.Buffer,
	rays:               rhi.Texture,
	needs_clear:        Ddgi_Clear,
	valid:              bool,
}

@(private)
ddgi_release :: proc(r: ^Renderer) {
	g := &r.ddgi
	d := r.device
	for b in ([]rhi.Buffer{g.histogram, g.chosen, g.dispatch}) {if b != 0 {rhi.buffer_destroy(d, b)}}
	if g.rays != 0 {rhi.texture_destroy(d, g.rays)}
	ddgi_atlas_release(d, &g.atlas)
	g^ = {}
}

@(private)
ddgi_atlas_release :: proc(d: ^rhi.Device, g: ^Ddgi_Atlas) {
	for b in ([]rhi.Buffer{g.probes, g.buckets}) {if b != 0 {rhi.buffer_destroy(d, b)}}
	for t in ([]rhi.Texture{g.irradiance, g.kept, g.distance}) {if t != 0 {rhi.texture_destroy(d, t)}}
	g^ = {}
}

@(private)
ddgi_rows :: proc "contextless" (g: ^Ddgi_Atlas) -> u32 {return (g.total + g.per_row - 1) / g.per_row}

@(private)
ddgi_atlas_make :: proc(r: ^Renderer, g: ^Ddgi_Atlas, total: u32) -> bool {
	d := r.device
	g.total, g.per_row = total, u32(math.ceil(math.sqrt(f32(total))))
	rows := ddgi_rows(g)
	g.probes = rhi.buffer_create(d, {size = u64(g.total) * size_of(Gpu_Probe), usage = {.Storage}, name = "probes"})
	g.buckets = rhi.buffer_create(d, {size = u64(g.total) * 4, usage = {.Storage}, name = "probe buckets"})
	// Under the tiles of the irradiance, those of the light around the narrow lobes, in the same rows and columns.
	g.irradiance = rhi.texture_create(d, {width = g.per_row * max(IRRADIANCE_TILE, abi.PROBE_GLOSS_TILE), height = rows * (IRRADIANCE_TILE + abi.PROBE_GLOSS_TILE), format = .RGBA16_Float, usage = {.Sampled, .Storage, .Color_Target}, name = "probe irradiance"})
	g.kept = rhi.texture_create(d, {width = g.per_row * IRRADIANCE_TILE, height = rows * IRRADIANCE_TILE, format = .RGBA16_Float, usage = {.Sampled, .Storage, .Color_Target}, name = "probe irradiance kept"})
	g.distance = rhi.texture_create(d, {width = g.per_row * DISTANCE_TILE, height = rows * DISTANCE_TILE, format = .RG16_Float, usage = {.Sampled, .Storage, .Color_Target}, name = "probe distance"})
	if g.probes != 0 && g.buckets != 0 && g.irradiance != 0 && g.kept != 0 && g.distance != 0 {return true}
	set_error(r, "probe atlas: %s", rhi.device_error(d))
	ddgi_atlas_release(d, g)
	return false
}

// One surface record per scheduled ray must fit a storage buffer binding.
@(private)
ddgi_budget :: proc "contextless" (asked, total, rays: u32, storage_range: u64) -> u32 {
	room := storage_range / (u64(rays) * size_of(Gpu_Probe_Work))
	return u32(min(u64(clamp(asked, 1, total)), room))
}

// Creates the volume the settings ask for, once: a frame that already has it
// creates nothing.
@(private)
ddgi_ensure :: proc(r: ^Renderer) -> bool {
	g := &r.ddgi
	settings := &r.settings
	if g.valid {return true}
	grid := clamp(settings.probe_grid / 2 * 2, 4, PROBE_GRID_MAX)
	g.counts = {grid, grid / 2, grid}
	g.levels = clamp(settings.probe_cascades, 1, VOLUME_CASCADES_MAX)
	g.cascades = g.levels
	g.spacing = max(settings.probe_spacing, 0.1)
	if !ddgi_atlas_make(r, &g.atlas, g.counts[0] * g.counts[1] * g.counts[2] * g.levels) {return false}
	g.rays_per_probe = clamp(settings.probe_rays / 32 * 32, 32, 256)
	g.budget = ddgi_budget(settings.probe_budget, g.total, g.rays_per_probe,
	                       rhi.device_info(r.device).max_storage_range)
	if g.budget == 0 {
		set_error(r, "probe volume: surface hits of one probe exceed the storage buffer range")
		ddgi_release(r)
		return false
	}
	room := g.budget
	d := r.device
	g.histogram = rhi.buffer_create(d, {size = PROBE_HISTOGRAM_WORDS * 4, usage = {.Storage}, name = "probe histogram"})
	// After the count and the probes: whether each traced a ray, then the rays the update traced, the hits it lit
	// and cut short, the visible backlog and the probes whose light moved.
	g.chosen = rhi.buffer_create(d, {size = u64(1 + 2 * room) * 4 + size_of(Probe_Counts), usage = {.Storage}, name = "chosen probes"})
	g.dispatch = rhi.buffer_create(d, {size = PROBE_DISPATCH_WORDS * 4, usage = {.Storage, .Indirect}, name = "probe dispatch"})
	g.rays = rhi.texture_create(d, {width = g.rays_per_probe, height = room, format = .RGBA16_Float, usage = {.Sampled, .Storage}, name = "probe rays"})
	// No probe holds light: every slot stands for a cell it was not traced for.
	initial := make([]Gpu_Probe, g.total, context.temp_allocator)
	for &p in initial {p.cell = {min(i32), min(i32), min(i32), 0}}
	ok := g.histogram != 0 && g.chosen != 0 && g.dispatch != 0 && g.rays != 0
	if !ok || !rhi.buffer_upload(d, g.probes, 0, slice_bytes(initial)) || !probe_hits_ensure(r) {
		set_error(r, "probe volume: %s", rhi.device_error(d))
		ddgi_release(r)
		return false
	}
	g.needs_clear = .All
	g.prev_cascades = 0
	g.valid = true
	return true
}

// The frames that take `updates` warm updates within the budget of each.
@(private)
ddgi_warm_frames :: proc "contextless" (g: ^Ddgi_State, updates: u32) -> u32 {
	if !g.valid {return updates}
	probes := updates * min(PROBE_WARM_BUDGET, g.total)
	return (probes + g.budget - 1) / g.budget
}

// A full trace budget can be entirely background work in an open sky.
@(private)
ddgi_feedback :: proc(r: ^Renderer, counts: Probe_Counts) {
	g := &r.ddgi
	if counts.visible != 0 || counts.moving != 0 {g.quiet = 0; return}
	g.quiet = min(g.quiet + 1, 2)
	if g.quiet == 2 {r.gi_warm_spread = 0}
}

renderer_gi_settling :: proc "contextless" (r: ^Renderer) -> bool {
	if r == nil || !r.settings.gi_enabled {return false}
	g := &r.ddgi
	if !g.valid || g.needs_clear != .None || r.gi_warm || r.gi_warm_spread > 0 || g.moved {return true}
	return g.quiet < 2
}

// Probes the list of the chosen has room for: those of an update.
@(private)
ddgi_room :: proc "contextless" (g: ^Ddgi_State) -> u32 {return g.budget}

// Where the list of the chosen counts the rays an update traced and the hits it lit, in bytes.
@(private)
ddgi_counts_offset :: proc "contextless" (g: ^Ddgi_State) -> u64 {return u64(1 + 2 * ddgi_room(g)) * 4}

// Room for what the probes of the volume keep of their rays: a slot for each
// while they fit PROBE_HITS_BYTES. It is made again only for a volume of
// other rays or another number of slots: what it holds of another volume, no
// probe counts on (Ddgi_State.seen_everywhere).
@(private)
probe_hits_ensure :: proc(r: ^Renderer) -> bool {
	g, h := &r.ddgi, &r.probe_hits
	bytes := u64(g.rays_per_probe) * abi.PROBE_HIT_WORDS * 4
	count := u32(min(u64(g.total), PROBE_HITS_BYTES / bytes))
	if h.records != 0 && h.count == count && h.rays == g.rays_per_probe && h.budget == g.budget {
		return true
	}
	probe_hits_release(r)
	d := r.device
	h.work = rhi.buffer_create(d, {
		size = u64(g.budget) * u64(g.rays_per_probe) * size_of(Gpu_Probe_Work),
		usage = {.Storage}, name = "probe surface hits",
	})
	h.records = rhi.buffer_create(d, {size = u64(count) * bytes, usage = {.Storage}, name = "probe hits"})
	h.slots = rhi.buffer_create(d, {size = u64(count) * size_of(Probe_Slot), usage = {.Storage}, name = "probe hit slots"})
	h.changes = rhi.buffer_create(d, {size = abi.PROBE_CHANGES_MAX * size_of(Probe_Change), usage = {.Storage}, name = "probe changes"})
	if h.work == 0 || h.records == 0 || h.slots == 0 || h.changes == 0 {
		probe_hits_release(r)
		return false
	}
	h.count, h.rays, h.budget, h.clear = count, g.rays_per_probe, g.budget, true
	return true
}

@(private)
probe_hits_release :: proc(r: ^Renderer) {
	h := &r.probe_hits
	for b in ([]rhi.Buffer{h.work, h.records, h.slots, h.changes}) {if b != 0 {rhi.buffer_destroy(r.device, b)}}
	h.work, h.records, h.slots, h.changes, h.count, h.rays, h.budget = 0, 0, 0, 0, 0, 0, 0
}

// The classes of instances the rays of the probe volume meet (MIRAI_TRACE_PROBES
// of trace.slang): what their rays see (RAY_SEEN) and what stops the shadow rays
// of the lights at their hits (RAY_SHADOWS), neither small nor glass. A change
// of anything else leaves what they keep.
PROBE_RAYS :: RAY_SOLID | RAY_UNSHADOWED | RAY_SHADOW_ONLY

@(private)
probes_see_ray_class :: #force_inline proc "contextless" (classes: u32) -> bool {return classes & PROBE_RAYS != 0}

// Lists what changed since the last update for what the probes keep of their
// rays, with `stamp`: the boxes in which what a ray may meet changed and the
// spheres of the lights that did (Light_Changes), and what casts shadows and
// changed (Occluder_Changes), with the shadow the sun gives it and the one
// each light that reaches it does. The boxes go first and always fit; `lit`
// false when the lights and the shadows do not, and the lights changed
// everywhere. An instance that changes update after update joins its entries of
// before while the box around them stays near its size, so the list reaches as
// far back with many of them as with few.
@(private)
probe_changes_list :: proc(r: ^Renderer, changes: ^Light_Changes, moved: ^Occluder_Changes, stamp: u32) -> (lit: bool) {
	h := &r.probe_hits
	s := &r.scene
	fresh: [PROBE_CHANGES_FRAME]Probe_Change
	instances: [PROBE_CHANGES_FRAME]u32
	count := 0
	add :: proc(fresh: ^[PROBE_CHANGES_FRAME]Probe_Change, instances: ^[PROBE_CHANGES_FRAME]u32, count: ^int, change: Probe_Change, instance := OCCLUDERS_MANY) -> bool {
		if count^ == len(fresh) {return false}
		fresh[count^], instances[count^] = change, instance
		count^ += 1
		return true
	}
	// A global relight covers every older hit. Keep only changes that can move
	// the hit itself, so redundant light paths cannot evict geometry history.
	relit := r.ddgi.lit_everywhere == stamp
	lit = true
	for box in moved.probe_boxes[:moved.probe_count] {
		if !box.probes_see && (!box.medium || relit) {continue}
		kind := u32(abi.PROBE_CHANGE_CASTER if box.probes_see else abi.PROBE_CHANGE_MEDIUM)
		add(&fresh, &instances, &count, {low = box.low, high = box.high, kind = kind, stamp = stamp}, box.instance)
	}
	each: for i in 0 ..< changes.count {
		low, high := changes.boxes[i][0].xyz, changes.boxes[i][1].xyz
		if !(low.x <= high.x && low.y <= high.y && low.z <= high.z) {continue}
		// What casts shadows and changed is listed with its shadows.
		for caster in moved.probe_boxes[:moved.probe_count] {
			if !caster.probes_see {continue}
			if low.x >= caster.low.x && low.y >= caster.low.y && low.z >= caster.low.z && high.x <= caster.high.x && high.y <= caster.high.y && high.z <= caster.high.z {continue each}
		}
		add(&fresh, &instances, &count, {low = low, high = high, kind = abi.PROBE_CHANGE_SEEN, stamp = stamp})
	}
	boxes := count
	for sphere, i in changes.spheres[:changes.count] {
		if relit {break}
		low, high := changes.boxes[i][0].xyz, changes.boxes[i][1].xyz
		if !(low.x <= high.x && low.y <= high.y && low.z <= high.z) {
			lit &&= add(&fresh, &instances, &count, {kind = abi.PROBE_CHANGE_LIGHT, stamp = stamp, light = sphere})
		}
	}
	shadows: for box in moved.probe_boxes[:moved.probe_count] {
		if relit {break}
		for light, i in s.lights {
			// A shadowless lamp still sees changes in the medium along its path.
			if !box.medium && (!r.settings.local_shadows || s.light_shadowless[i]) {continue}
			// The box is within the reach of the light: the rays to it of what it lights may cross the box.
			reach := light.position_range.w
			nearest := linalg.clamp(light.position_range.xyz, box.low, box.high)
			if linalg.length2(nearest - light.position_range.xyz) >= reach * reach {continue}
			// A ray to a point of a light that has a size passes that far from its center.
			size := max(light.size.x, light.size.y, light.size.z if light_rect(light) else 0)
			lit &&= add(&fresh, &instances, &count, {low = box.low - size, high = box.high + size, kind = abi.PROBE_CHANGE_SHADOW, stamp = stamp, light = light.position_range}, box.instance)
			if !lit {break shadows}
		}
	}
	if !lit {count = boxes}
	if count == 0 {return}
	sizes: [PROBE_CHANGES_FRAME]f32
	for change, i in fresh[:count] {sizes[i] = linalg.length(change.high - change.low)}
	left := 0
	old: for i in 0 ..< h.listed_count {
		was, instance := h.listed[i], h.listed_instances[i]
		if instance != OCCLUDERS_MANY {
			for of, j in instances[:count] {
				change := &fresh[j]
				if of != instance || change.kind != was.kind || change.light != was.light {continue}
				low, high := linalg.min(change.low, was.low), linalg.max(change.high, was.high)
				if linalg.length(high - low) > PROBE_CHANGE_GROWS * sizes[j] {break}
				change.low, change.high = low, high
				continue old
			}
		}
		h.listed[left], h.listed_instances[left] = was, instance
		left += 1
	}
	kept := min(left, len(h.listed) - count)
	if kept < left {h.lost = h.listed[kept].stamp}
	copy(h.listed[count:count + kept], h.listed[:kept])
	copy(h.listed_instances[count:count + kept], h.listed_instances[:kept])
	copy(h.listed[:count], fresh[:count])
	copy(h.listed_instances[:count], instances[:count])
	h.listed_count = count + kept
	h.dirty = true
	return
}

// Bounds of the coarsest cascade of each focus.
@(private)
ddgi_bounds :: proc "contextless" (g: ^Ddgi_State, set: u32) -> (low, high: Vec3) {
	corner := g.corners[(set + 1) * g.levels - 1]
	low = corner.xyz
	high = low + Vec3{f32(g.counts[0]), f32(g.counts[1]), f32(g.counts[2])} * corner.w
	return
}

// Frames the second set waits for the view that asked for it: the camera of a
// texture leaves some out between its images, and an opening goes out of sight
// for a moment. Released or lent to another view in them, it would lose its light.
PROBE_FOCUS_KEEP :: 8

// Whether the inner cascades around a center hold another: the first for a
// nested view, whose place the eye may take in the next frame and find its
// finest light there, and the second for the camera of a texture.
@(private)
ddgi_near :: proc "contextless" (g: ^Ddgi_State, center, around: Vec3, nested: bool) -> bool {
	spacing := g.spacing * (1 if nested || g.levels == 1 else 2)
	for n, i in g.counts {if abs(center[i] - around[i]) > f32(n / 2) * spacing {return false}}
	return true
}

// Only one distant view needs another set: the first of the nested views of
// the window, which is drawn every frame, or else the first of the cameras
// that draw into textures, for as long as it draws. Views near a set already
// see local light from it.
@(private)
ddgi_request :: proc "contextless" (g: ^Ddgi_State, focus: Vec3, nested: bool, frame: u64) {
	center := focus - Vec3{0, g.spacing, 0}
	if ddgi_near(g, center, g.centers[g.primary], nested) {return}
	// The first nested view of each frame takes the set along as the eye moves.
	if g.requested && (g.other_nested && (!nested || g.other_frame == frame) || !g.other_nested && !nested) {
		if !g.other_nested && ddgi_near(g, center, g.other, nested) {g.other_frame = frame}
		return
	}
	g.other, g.requested, g.other_nested, g.other_frame = center, true, nested, frame
}

// The grids stay in their physical slots when the eye moves between them.
// A world cell therefore keeps its light, distance and ray history.
@(private)
ddgi_place :: proc(r: ^Renderer, focus: Vec3, views: []Frame_View) {
	g := &r.ddgi
	center := focus - Vec3{0, g.spacing, 0}
	if g.cascades > g.levels {
		nearest := u32(1) if linalg.length2(center - g.centers[1]) < linalg.length2(center - g.centers[0]) else 0
		// The eye went into the set of the distant view.
		if nearest != g.primary {g.requested = false}
		g.primary = nearest
	}
	g.requested &&= r.frame - g.other_frame <= PROBE_FOCUS_KEEP
	g.moved = false
	ddgi_grid(r, g.primary, center)
	for view in views {
		if !view.disabled {ddgi_request(g, camera_focus(view.camera), false, r.frame)}
	}
}

// One fine spacing below the focus to hold the floor under the eye. Each
// corner stays on the world grid through a change of rendering origin.
@(private)
ddgi_grid :: proc(r: ^Renderer, set: u32, center: Vec3) {
	g := &r.ddgi
	g.centers[set] = center
	for level in 0 ..< g.levels {
		c := set * g.levels + level
		spacing := f64(g.spacing) * f64(u32(1) << level)
		cell: [4]i32
		// One byte per wrapped axis and the level, shared by reads and updates.
		cell.w = i32(level) << 24
		for axis in 0 ..< 3 {
			cell[axis] = i32(math.round((f64(center[axis]) + f64(r.origin[axis])) / spacing)) - i32(g.counts[axis] / 2)
			cell.w |= (cell[axis] %% i32(g.counts[axis])) << (8 * u32(axis))
		}
		corner := origin_cell(cell.xyz, spacing, r.origin)
		g.moved ||= g.cells[c] != cell
		g.corners[c], g.cells[c] = {corner.x, corner.y, corner.z, f32(spacing)}, cell
	}
}

// Only a change in the number of foci replaces the atlas. Keep the trace
// budget, scratch and hit cache bounded by those of one view.
@(private)
ddgi_resize :: proc(p: ^Pass) -> bool {
	r, cmd := p.r, p.cmd
	g := &r.ddgi
	count := g.counts[0] * g.counts[1] * g.counts[2] * g.levels
	next: Ddgi_Atlas
	if !ddgi_atlas_make(r, &next, 2 * count if g.requested else count) {return false}
	// One focus held before, not cleared since: where its cascades stood.
	held := g.prev_cascades == g.levels && g.needs_clear != .All
	keep_secondary := g.requested && g.cascades == g.levels && held && linalg.length2(g.other - g.prev_centers[0]) < linalg.length2(g.centers[0] - g.prev_centers[0])
	first := u32(0) if keep_secondary else g.primary * count
	dst_first := count if keep_secondary else u32(0)
	bytes := u64(count) * size_of(Gpu_Probe)
	if g.requested {
		if g.needs_clear != .All {clear_textures(cmd, next.irradiance, next.kept, next.distance)}
		rhi.cmd_fill_buffer(cmd, next.probes, 0 if keep_secondary else bytes, bytes, 0)
	}
	rhi.cmd_copy_buffer(cmd, g.probes, u64(first) * size_of(Gpu_Probe), next.probes, u64(dst_first) * size_of(Gpu_Probe), bytes)
	if g.needs_clear != .All {
		Transfer :: struct {first, count, old_width, new_width, old_gloss, new_gloss, tile, dst_first: u32}
		params := Transfer{first, count, g.per_row, next.per_row, ddgi_rows(&g.atlas) * IRRADIANCE_TILE, ddgi_rows(&next) * IRRADIANCE_TILE, IRRADIANCE_TILE, dst_first}
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Ddgi_Transfer])
		set_params(cmd, &params)
		for texture, i in ([6]rhi.Texture{g.irradiance, g.kept, g.distance, next.irradiance, next.kept, next.distance}) {
			rhi.cmd_bind_texture(cmd, SLOT_PASS0 + u32(i), texture)
		}
		rhi.cmd_dispatch(cmd, groups(next.per_row * DISTANCE_TILE, 8), groups(groups(count, next.per_row) * DISTANCE_TILE, 8))
	}
	if keep_secondary {
		g.centers[1] = g.prev_centers[0]
		copy(g.corners[g.levels:2 * g.levels], g.prev_corners[:g.levels])
		copy(g.cells[g.levels:2 * g.levels], g.prev_cells[:g.levels])
		r.probe_hits.clear = true
	} else if g.primary != 0 {
		g.centers[0] = g.centers[1]
		copy(g.corners[:g.levels], g.corners[g.levels:2 * g.levels])
		copy(g.cells[:g.levels], g.cells[g.levels:2 * g.levels])
		g.primary = 0
		// Kept hits are addressed by absolute slot, unlike the transferred tiles.
		r.probe_hits.clear = true
	}
	ddgi_atlas_release(r.device, &g.atlas)
	g.atlas = next
	g.cascades = 2 * g.levels if g.requested else g.levels
	bind_scene_table(p)
	return true
}

@(private)
ddgi_focus_views :: proc(p: ^Pass) -> bool {
	r := p.r
	g := &r.ddgi
	for &view in p.nested[:p.nested_count] {
		ddgi_request(g, point_carried(view.to_world, camera_focus(p.camera)), true, r.frame)
	}
	if !g.requested && g.cascades == g.levels {return true}
	if g.requested != (g.cascades > g.levels) && !ddgi_resize(p) {return false}
	if g.requested {ddgi_grid(r, 1 - g.primary, g.other)}
	ddgi_frame_constants(r, &p.frame)
	ddgi_frame_constants(r, (^Gpu_Frame)(p.constants.ptr))
	return true
}

// The constants of the probe volume of a view: with the place of the
// cascades this frame, or `held`, the one the atlases hold (prev_corners),
// none before their first update.
@(private)
ddgi_frame_constants :: proc(r: ^Renderer, f: ^Gpu_Frame, held := false) {
	g := &r.ddgi
	if !g.valid {return}
	centers, cascades := g.centers, g.cascades
	f.volume_cascades, f.volume_cells = g.corners, g.cells
	if held {
		centers, cascades = g.prev_centers, g.prev_cascades
		f.volume_cascades, f.volume_cells = g.prev_corners, g.prev_cells
	}
	f.volume_center.xyz = centers[0]
	f.volume_split, f.volume_second = {}, {}
	if cascades > g.levels {
		f.volume_second.xyz, f.volume_second.w = centers[1], 1
		n := centers[1] - centers[0]
		f.volume_split = {n.x, n.y, n.z, -linalg.dot(n, (centers[0] + centers[1]) * 0.5)}
	}
	f.volume_counts = {g.counts[0], g.counts[1], g.counts[2], g.levels}
	f.volume_atlas = {g.per_row, IRRADIANCE_TILE, DISTANCE_TILE, ddgi_rows(&g.atlas) * IRRADIANCE_TILE}
	// Nothing to read, nor cascades to be beyond.
	if held && cascades == 0 {f.volume_atlas, f.volume_counts.w = {}, 0}
}

// The rendering origin moved by d: the cascades and the place the atlases
// hold stay where they are in the world.
@(private)
ddgi_origin_moved :: proc "contextless" (g: ^Ddgi_State, d: Vec3) {
	for &corner in g.corners[:g.cascades] {corner.xyz -= d}
	for &center in g.centers {center -= d}
	g.other -= d
	for &corner in g.prev_corners[:g.prev_cascades] {corner.xyz -= d}
	for &center in g.prev_centers {center -= d}
}

// The atlases hold the place of the cascades of this update.
@(private)
ddgi_hold :: proc "contextless" (g: ^Ddgi_State) {
	g.prev_centers, g.prev_corners, g.prev_cells, g.prev_cascades = g.centers, g.corners, g.cells, g.cascades
}

// The probes of the frame: marked by the changes the scene lists and the
// pixels of the view, chosen by priority, traced, and their atlases and
// places updated, with what changed since the last update. `warm`: one of
// the updates that gather the light of a world shown anew, which take every
// probe in turn, as after a change everywhere.
@(private)
ddgi_update :: proc(p: ^Pass, warm := false) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	g := &r.ddgi
	h := &r.probe_hits
	settings := &r.settings
	reset_light := g.needs_clear == .Light
	fresh := g.needs_clear == .All
	if fresh {clear_textures(cmd, g.irradiance, g.kept, g.distance)}
	g.needs_clear = .None
	frame_number := u32(r.light_frame)
	// Frames a change keeps the probes it reaches traced: until the bounces
	// their rays read from the volume around have settled.
	awake := u32(math.ceil(PROBE_AWAKE / max(r.delta_time, 1.0 / 240)))
	changes := &r.scene.changes
	budget := g.budget
	room := ddgi_room(g)
	if h.clear {
		rhi.cmd_fill_buffer(cmd, h.slots, 0, u64(h.count) * size_of(Probe_Slot), 0)
		h.clear = false
	}
	{
		stamp := frame_number + 1
		// The sun that turned gives every caster another shadow.
		if changes.all || r.frame_occluders.sun || reset_light {g.lit_everywhere = stamp}
		if changes.all && changes.seen {
			g.seen_everywhere = stamp
		} else {
			if !probe_changes_list(r, changes, &r.frame_occluders, stamp) {g.lit_everywhere = stamp}
		}
		if h.dirty {
			if !upload_transient(r, cmd, h.listed[:h.listed_count], h.changes) {return false}
			h.dirty = false
		}
	}
	// A new volume has no earlier samples for local scene changes to invalidate.
	if !fresh && changes.count > 0 && !changes.all {
		if !upload_transient(r, cmd, changes.spheres[:changes.count], r.light_changes) {return false}
		Params :: struct {count, frame_number, total, awake: u32}
		params := Params{count = u32(changes.count), frame_number = frame_number, total = g.total, awake = awake}
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Ddgi_Touch])
		set_params(cmd, &params)
		rhi.cmd_bind_buffer(cmd, SLOT_PROBES, g.probes)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS0, r.light_changes)
		rhi.cmd_dispatch(cmd, groups(g.total, 64))
	}
	{
		Params :: struct {frame_number, pad0, pad1, pad2: u32}
		params := Params{frame_number = frame_number}
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Ddgi_Mark])
		set_params(cmd, &params)
		rhi.cmd_bind_buffer(cmd, SLOT_PROBES, g.probes)
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.opaque_depth)
		rhi.cmd_dispatch(cmd, groups(groups(t.width, 8), 8), groups(groups(t.height, 8), 8))
	}
	rhi.cmd_timestamp(cmd, "ddgi select")
	rhi.cmd_fill_buffer(cmd, g.histogram, 0, PROBE_HISTOGRAM_WORDS * 4, 0)
	Select :: struct {mode, budget, frame_number, rays_per_probe, total, reset_light, whole, room, slots, seen_everywhere, lit_everywhere, moving: u32}
	select := Select{budget = budget, frame_number = frame_number, rays_per_probe = g.rays_per_probe, total = g.total, reset_light = u32(reset_light), whole = 1 if warm else 0, room = room, slots = h.count, seen_everywhere = g.seen_everywhere, lit_everywhere = g.lit_everywhere, moving = 1 if g.moved else 0}
	for mode in u32(0) ..< 4 {
		select.mode = mode
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Ddgi_Select])
		set_params(cmd, &select)
		rhi.cmd_bind_buffer(cmd, SLOT_PROBES, g.probes)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS0, g.buckets)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS1, g.histogram)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS2, g.chosen)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS3, g.dispatch)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS4, h.slots)
		rhi.cmd_dispatch(cmd, groups(g.total, 64) if mode % 2 == 0 else 1)
	}
	Update :: struct {rays_per_probe, light_budget: u32, max_distance: f32, frame_number, resume, room, changes, changes_lost, seen_everywhere, lit_everywhere, slots, pad0: u32}
	update := Update{
		rays_per_probe = g.rays_per_probe, light_budget = min(settings.light_budget, PROBE_LIGHT_BUDGET), max_distance = 1e4, frame_number = frame_number,
		room = room, changes = u32(h.listed_count), changes_lost = h.lost, seen_everywhere = g.seen_everywhere, lit_everywhere = g.lit_everywhere, slots = h.count,
	}
	// The rays, then what waits for the GI-overriding programs of what they hit.
	rhi.cmd_timestamp(cmd, "ddgi trace")
	batch := points_begin(p, .Gi)
	trace := pipeline_of(r, .Ddgi_Trace)^
	rhi.cmd_bind_pipeline(cmd, trace)
	set_params(cmd, &update)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, g.rays)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, h.records)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, g.chosen)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, h.changes)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, h.slots)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS5, h.work)
	rhi.cmd_bind_buffer(cmd, SLOT_PROBES, g.probes)
	points_bind(p)
	textures_feedback_bind(r, cmd)
	rhi.cmd_dispatch_indirect(cmd, g.dispatch, 0)
	if batch {rhi.cmd_timestamp(cmd, "ddgi programs")}
	points_rounds(p, batch, trace, &update, 1, .Gi)
	rhi.cmd_timestamp(cmd, "ddgi light")
	rhi.cmd_bind_pipeline(cmd, pipeline_of(r, .Ddgi_Light)^)
	rhi.cmd_bind_texture(cmd, SLOT_LIGHT_LISTS, light_grid_lists(r))
	set_params(cmd, &update)
	rhi.cmd_dispatch_indirect(cmd, g.dispatch, 0)
	for pipeline, i in ([2]Pipeline_Id{.Ddgi_Irradiance, .Ddgi_Distance}) {
		rhi.cmd_timestamp(cmd, "ddgi irradiance" if i == 0 else "ddgi distance")
		rhi.cmd_bind_pipeline(cmd, r.pipelines[pipeline])
		set_params(cmd, &update)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, g.rays)
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, g.irradiance if i == 0 else g.distance)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS2, g.chosen)
		rhi.cmd_bind_texture(cmd, SLOT_PASS3, g.kept)
		rhi.cmd_bind_buffer(cmd, SLOT_PROBES, g.probes)
		rhi.cmd_dispatch_indirect(cmd, g.dispatch, 12)
	}
	rhi.cmd_timestamp(cmd, "ddgi keep")
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Ddgi_Keep])
	set_params(cmd, &update)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, g.irradiance)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, g.chosen)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, g.kept)
	rhi.cmd_dispatch_indirect(cmd, g.dispatch, 12)
	rhi.cmd_timestamp(cmd, "ddgi relocate")
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Ddgi_Relocate])
	set_params(cmd, &update)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, g.rays)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, g.chosen)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, h.slots)
	rhi.cmd_bind_buffer(cmd, SLOT_PROBES, g.probes)
	rhi.cmd_dispatch_indirect(cmd, g.dispatch, 24)
	return true
}
