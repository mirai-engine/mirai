package mirai_render

import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:mem"
import "mirai:asset"
import "core:math/linalg"
import "core:slice"
import "mirai:rhi"
import mm "mirai:std/math"
import "mirai:render/abi"
import "mirai:std/base"

// Instance batches: many instances of one mesh with its materials, drawn by
// the same culling and visibility passes as the instances of the scene and met by the
// same rays, without a row of the instance table for each one.
//
// A batch keeps its instances in the u32 pool of the scene, BATCH_WORDS words
// each, as ranges of the same allocator as the indices of the meshes,
// published with the geometry. The batches of the world shown are drawn: each
// has a row of the instance table after the instances and BATCH_GROUP
// instance slots per group of its instances, which the group table in the
// pool names (scene.slang). The cull runs a thread per slot, which hands the
// clusters of its instance to the cluster pass as an instance of the scene
// does: they share its visible list and its draw. Those that rays meet have a
// tree of their instances in the BLAS nodes while rays are traced by
// software, an item of the software TLAS each, and their instances are
// instances of a native TLAS.
//
// A batch the GPU fills (batch_reserve) holds room for its instances and a
// count before them in the pool, which no CPU writes: each view zeroes the
// count before its Instances stage, where an extension writes the instances
// the view draws (pass_batch_target), and the cull reads how many it wrote
// (batch_count of scene.slang). The maps of the sun, drawn after that stage,
// take the shadow of those of a batch that casts. No ray meets them: a tree
// or a TLAS would need them on the CPU. One that moves (Batch_Flag.Moving)
// has as much room again after its instances, for where each was in the frame
// before, which the same stage writes and its motion vectors read.

BATCH_GROUP :: abi.BATCH_GROUP
BATCH_WORDS :: abi.BATCH_WORDS
// Instance indices, of the scene and of the slots of batches, that a native
// TLAS tells apart by its custom index.
BATCH_INDICES_MAX :: 1 << 24

// A batch: the index of its record + 1 in the low half, its generation in the high one.
Batch_Handle :: distinct u64

Batch_Flag :: enum u8 {
	Casts_Shadow, // the shadow rays of lights meet its instances
	Ray_Visible,  // the rays of reflections, of the indirect light and of the probe volume see them
	Rays_Only,    // no view draws its instances: only the rays of the flags above meet them
	Moving,       // of batch_reserve alone: its stage also writes where each instance was in the frame before (Batch_Target.previous)
}
Batch_Flags :: bit_set[Batch_Flag;u8]

Batch_Desc :: struct {
	mesh:           Mesh_Handle,
	pose:           Pose_Handle,     // optional pose slot over mesh; 0: static/unposed
	material:       Material_Handle, // replaces the materials of the mesh's vertices; 0 keeps them
	slot_materials: [32]u32,         // row+1 per source slot; zero inherits
	tint:           Vec3,            // multiplies the base color
	layers:         u32,             // the layers its instances are in; 0: the first one alone
	flags:          Batch_Flags,
	fade_distance:  f32,  // metres from the eye where its instances start to fade out
	cull_distance:  f32,  // metres from the eye where they are gone; 0: never
	vertex:         Vec4, // the four numbers the vertex hook of the shaders reads of it (wind)
	// Metres the vertex hook moves a point of an instance at most: the boxes
	// the views cull its instances by grow by it, and by the reach of the
	// function vertex of the programs of its rows (`//! vertex`) times the
	// largest scale of its instances.
	reach:          f32,
	// Metres in the space of its mesh the vertex hook moves a point of an
	// instance at most from where it is at rest: the levels of the sun whose
	// texel is narrower than it sways now draw it as it sways while its wind
	// blows (batches_wind). Rays meet it at rest. 0: it casts at rest.
	sway:           f32,
	wind:           u32,  // of one of the hook that sways, the wind it sways in
	object_id:      u64,  // what its instances give as object id
	kind:           Draw_Kind, // what its instances are, for the counts of the frames
	// The rotation and scale every instance takes in place of its own, as
	// given, not packed: a batch of one drawn exactly where a transform of the
	// world says. Zero: each instance its own.
	basis:          matrix[3, 3]f32,
	stands_in:      bool, // it draws instances of the scene as they were (stand_in.odin): it comes and goes without a change of the light, and picking meets the entities of those
	moved:          bool, // with stands_in: they had moved since they came, and the small ones stay out of what the probes meet (INSTANCE_FLAG_SMALL)
}

// An instance of a batch as the GPU reads it, 24 bytes: where it is, its
// rotation (quat_pack of std/math, 10 bits a component, under 0.3 degrees,
// which batch_instance brings under 0.01 with 5 more bits each) and its scale
// along its own x, y and z, half floats. A position of the
// world in f32, as every transform of the renderer; the pool keeps it
// relative to the anchor of its batch. A scale of 0 along an axis hides it
// (batch_instance_hidden).
Batch_Instance :: struct {
	position: Vec3,
	rotation: u32,
	scale:    [4]u16, // x, y and z; the fourth is what rotation leaves out (batch_rotation_fine), 0 for nothing
}
#assert(size_of(Batch_Instance) == BATCH_WORDS * 4)

batch_instance :: proc "contextless" (position: Vec3, rotation: mm.Quat, scale: Vec3) -> Batch_Instance {
	packed := u32(mm.quat_pack(rotation, 10))
	return {position = position, rotation = packed, scale = {mm.half_pack(scale.x), mm.half_pack(scale.y), mm.half_pack(scale.z), batch_rotation_fine(rotation, packed)}}
}

// What the 10 bits of each component of a packed rotation leave out of it, in
// 32nds of a level, 5 bits each with a sign, in their order.
@(private = "file")
batch_rotation_fine :: proc "contextless" (q: mm.Quat, packed: u32) -> (fine: u16) {
	components := [4]f32{q.x, q.y, q.z, q.w}
	largest := packed >> 30
	sign: f32 = -1 if components[largest] < 0 else 1
	for c, i in components {
		if u32(i) == largest {continue}
		level := clamp(c * sign * math.SQRT_TWO, -1, 1) * 511
		fine = fine << 5 | u16(i32(clamp(math.round((level - math.round(level)) * 32), -16, 15)) & 31)
	}
	return
}

// Whether an instance has a scale of 0 along an axis, which a game gives one
// to hide it while the others of its batch stay: the pool keeps it as a
// point, of a scale of 0 along every axis, which covers no pixel, meets no
// ray and keeps its index (Batch_Hit.instance, its color and custom numbers).
// A batch with a basis draws its instances with the basis, not their scale.
batch_instance_hidden :: proc "contextless" (b: Batch_Instance) -> bool {
	return b.scale[0] & 0x7fff == 0 || b.scale[1] & 0x7fff == 0 || b.scale[2] & 0x7fff == 0
}

// An instance as the pool of a batch keeps it: relative to the anchor, and
// a hidden one as a point.
@(private)
batch_instance_stored :: proc "contextless" (given: Batch_Instance, anchor: Vec3) -> Batch_Instance {
	instance := given
	instance.position = origin_point(given.position, anchor)
	if batch_instance_hidden(given) {instance.scale = {}}
	return instance
}

// The rotation and the scale an instance holds, as the GPU reads them.
batch_instance_unpack :: proc "contextless" (b: Batch_Instance) -> (rotation: mm.Quat, scale: Vec3) {
	components: [4]f32
	sum: f32
	largest, shift := b.rotation >> 30, uint(3)
	for &c, i in components {
		if u32(i) == largest {continue}
		shift -= 1
		fine := i32(u32(b.scale[3]) >> (shift * 5) << 27) >> 27
		c = (f32(b.rotation >> (shift * 10) & 1023) - 511 + f32(fine) / 32) / 511 * (1 / f32(math.SQRT_TWO))
		sum += c * c
	}
	components[largest] = math.sqrt(max(1 - sum, 0))
	q := mm.Quat(quaternion(w = components[3], x = components[0], y = components[1], z = components[2]))
	return linalg.normalize(q) if sum > 1 else q, {mm.half_unpack(b.scale[0]), mm.half_unpack(b.scale[1]), mm.half_unpack(b.scale[2])}
}

// The transform of an instance, the rows of a 3x4 matrix, as the shaders make it (batch_placement).
batch_instance_rows :: proc "contextless" (b: Batch_Instance) -> [3]Vec4 {
	q, scale := batch_instance_unpack(b)
	m := mm.quat_to_mat3(q)
	return {
		{m[0, 0] * scale.x, m[0, 1] * scale.y, m[0, 2] * scale.z, b.position.x},
		{m[1, 0] * scale.x, m[1, 1] * scale.y, m[1, 2] * scale.z, b.position.y},
		{m[2, 0] * scale.x, m[2, 1] * scale.y, m[2, 2] * scale.z, b.position.z},
	}
}

// The transform of instance b of a batch of desc: its own, or its position
// with the basis of the batch.
batch_rows :: proc "contextless" (desc: ^Batch_Desc, b: Batch_Instance) -> [3]Vec4 {
	rows := batch_instance_rows(b)
	if desc.basis == {} {return rows}
	for &row, i in rows {row.xyz = {desc.basis[i, 0], desc.basis[i, 1], desc.basis[i, 2]}}
	return rows
}

// The rows of the basis of a batch as its row of the instance table keeps
// them (batch_basis of scene.slang): w of the first is 1 while it has one.
@(private)
batch_basis_rows :: proc "contextless" (desc: ^Batch_Desc) -> (rows: [3]Vec4) {
	if desc.basis == {} {return}
	for &row, i in rows {row = {desc.basis[i, 0], desc.basis[i, 1], desc.basis[i, 2], 0}}
	rows[0].w = 1
	return
}

// The largest scale the rows of a transform give along an axis of the mesh.
@(private)
rows_scale :: proc "contextless" (rows: [3]Vec4) -> f32 {
	return max(
		linalg.length(Vec3{rows[0].x, rows[1].x, rows[2].x}),
		linalg.length(Vec3{rows[0].y, rows[1].y, rows[2].y}),
		linalg.length(Vec3{rows[0].z, rows[1].z, rows[2].z}),
	)
}

// What an instance of a batch shows of its own (batch_set): a tint, which
// multiplies that of its batch, and how wet it is, 0 dry to 1 soaked, as an
// instance of the scene is (scene_set_instance_wet); a byte each.
BATCH_COLOR_PLAIN :: u32(0x00ffffff) // batch_color({1, 1, 1}, 0): the tint of its batch alone, dry

batch_color :: proc "contextless" (tint: Vec3, wet: f32) -> u32 {
	unorm :: proc "contextless" (v: f32) -> u32 {return u32(clamp(v, 0, 1) * 255 + 0.5)}
	return unorm(tint.x) | unorm(tint.y) << 8 | unorm(tint.z) << 16 | unorm(wet) << 24
}

// Instance k of a batch, as its words in the pool hold it.
@(private)
batch_instance_at :: #force_inline proc "contextless" (s: ^Scene_State, record: ^Batch_Record, k: u32) -> Batch_Instance {
	return transmute(Batch_Instance)batch_words(s, record, k)
}

@(private)
batch_words :: #force_inline proc "contextless" (s: ^Scene_State, record: ^Batch_Record, k: u32) -> [BATCH_WORDS]u32 {
	words := s.indices[record.words + k * BATCH_WORDS:][:BATCH_WORDS]
	return {words[0], words[1], words[2], words[3], words[4], words[5]}
}

@(private)
Batch_Record :: struct {
	generation:             u32,
	used:                   bool,
	staged:                 bool,
	gone:                   bool, // its mesh was removed: nothing is drawn until the next batch_set
	world:                  u64,
	desc:                   Batch_Desc,
	count:                  u32,
	words:                  u32, // its instances in the u32 pool, BATCH_WORDS each
	colors:                 u32, // with colored, a word of each of its instances in the u32 pool (batch_color)
	colored:                bool,
	custom:                 u32, // with customized, four words of each of its instances in the u32 pool: the numbers of Surface_Context.custom
	customized:             bool,
	order:                  u32, // the instances of the leaves of its tree, in the pool
	tree, tree_nodes:       u32, // the tree of its instances in the BLAS nodes; no nodes when no ray meets it, or rays are traced by hardware
	// The place of the world, a multiple of ORIGIN_STEP near its instances,
	// that their positions in the pool, its box and its tree are relative to: a jump of the origin moves its row alone (batch_offset).
	anchor:                 Vec3,
	bounds_min, bounds_max: Vec3,
	reach:                  f32, // half the diagonal of the box of its largest instance
	scale:                  f32, // the largest scale of its instances; of one the GPU fills, max_scale of batch_reserve
	small:                  bool, // every instance within SMALL_INSTANCE_REACH of its centre, and none that stands in for one that never moved
	drawn:                  i32,  // its row among those drawn; -1 when it is not drawn
	reserved_values:        u32,  // material values before the first draw
	slot, groups:           u32,  // while prepared or drawn: its first instance slot and its groups of BATCH_GROUP slots
	classes, tested:        u32,  // while drawn: the rays that meet it (batch_classes) and Gpu_Instance.tested of its row
	needs:                  Surface_Needs, // targets of its opaque materials and decals
	// While drawn: some of its slots blend (Blend, Additive) without
	// transmission, which the forward pass draws an instance at a time, sorted
	// with the other blended instances of each view (batches_translucent) as
	// translucent says.
	blended:                bool,
	translucent:            Translucent,
	hooked:                 bool, // while drawn: it gives the vertex hook values
	programmed:             bool, // while drawn: the function vertex of the program of a row it shows moves its vertices
	listed:                 [Batch_List]u32, // its entry in each list of Batch_State, plus one; 0: none
	queued:                 bool, // in Batch_State.queue
	filled:                 bool, // the GPU fills it (batch_reserve): count is its room, the word before words its count, and one that moves has as many words after them (batch_previous)
}

// The batches of the renderer and the tables of those drawn: the next frame
// writes the row of a batch that comes, goes or changes, and every row when
// another world is shown or the origin, materials or meshes change.
Batch_State :: struct {
	records:         [dynamic]Batch_Record,
	free:            [dynamic]u32,
	queue:           [dynamic]u32,               // records that came, went or changed since the tables were built
	drawn:           [dynamic]u32,               // the record of each batch drawn
	rows:            [dynamic]Gpu_Instance,      // the row of each, after the instances of the instance table
	dirty:           [dynamic]Pool_Range,        // the rows that go to the GPU with the next frame
	boxes:           [dynamic]mm.Aabb,           // its box
	traced:          [dynamic]u32,               // the batches drawn that rays meet with a tree, an item of the software TLAS each
	hw:              [dynamic]Batch_Hw,          // the batches drawn that rays meet, whose instances a native TLAS holds
	reserved_rays:   int,                        // ray instances with slots but no row yet
	hw_count:        int,                        // those instances
	hw_buffer:       rhi.Buffer,                 // where the last dispatch wrote their TLAS rows
	writers:         [dynamic]Surface_Writer, // drawn batches that affect lighting or decals
	owners:          [Batch_List][dynamic]u32,   // the record of each entry of traced, hw, writers and counts
	groups:          Pool_Range,                 // the group table in the u32 pool, a word each group of slots, with room to grow
	slots:           u32,                        // instance slots: past the last one held
	slots_free:      [dynamic]Pool_Range,        // groups of slots below them that no batch holds
	built:           bool,                       // the rows are those of the records: false writes every row again
	built_instances: int,                        // for this many instances of the scene
	built_world:     u64,                        // and this world
	bounds_min, bounds_max: Vec3,                // the box of the batches drawn; low above high: none
	bounds_stale:    bool,                       // a box on its side went: it is made again from the boxes
	epoch:           u64,                        // what meshes_clear raises: every batch is gone
	revision:        u64,                        // raised when a batch comes, goes or is set again: what extensions that give batches values compare
	tables:          u64,                        // counts the changes of the tables of the batches drawn
	changed:         bool,                       // a batch left the tables since they were built
	winds:           [dynamic]f32,               // by wind, the share of their sway the batches that sway in it take now (batches_wind)
	hooked:          bool,                       // a batch drawn gives the vertex hook values (Batch_Desc.vertex): rest.comp records where its pixels rest
	hooks:           int,                        // the batches drawn that give them
	programmed:      int,                        // the batches drawn that the function vertex of a program moves (Batch_Record.programmed)
	programs:        [POINTS_PROGRAM_WORDS]u64,  // those programs, whose stages place their vertices (raster_vertices__<program>)
	programs_stale:  bool,                       // a batch drawn that they move came, went or changed: programs is made again
	ready:           [abi.VERTEX_PROGRAM_SLOTS]u32, // of the frame, those of programs whose stages are made, by id: ready[i] takes slot i + 1 (batch_programs_ready)
	ready_count:     int,
	counts:          [dynamic]u32,               // the words of the counts of the batches drawn the GPU fills, which each view zeroes
	blended:         int,                        // the instances of the batches drawn that blend (Batch_Record.blended)
	visible:         [dynamic]Translucent,       // scratch of a view: its blended instances of the scene and of the batches, sorted (glass_visible)
}

// A batch drawn whose instances a native TLAS holds: their first custom
// index past the instances of the scene, how many, the rays that meet them
// and whether their materials are tested.
@(private)
Batch_Hw :: struct {
	record: u32,
	slot:   u32,
	count:  u32,
	mask:   u8,
	dirty:  bool, // placement can change without a change in TLAS membership
	tested: u32, // Gpu_Instance.tested of its rows
}

// The lists of the batches drawn that rays and targets read.
@(private)
Batch_List :: enum u8 {Traced, Hw, Writers, Counts}

@(private)
batches_init :: proc(r: ^Renderer) {
	b := &r.scene.batch
	a := r.allocator
	b.records = make([dynamic]Batch_Record, a)
	b.free = make([dynamic]u32, a)
	b.queue = make([dynamic]u32, a)
	b.dirty = make([dynamic]Pool_Range, a)
	b.slots_free = make([dynamic]Pool_Range, a)
	b.drawn = make([dynamic]u32, a)
	b.rows = make([dynamic]Gpu_Instance, a)
	b.boxes = make([dynamic]mm.Aabb, a)
	b.traced = make([dynamic]u32, a)
	b.hw = make([dynamic]Batch_Hw, a)
	b.writers = make([dynamic]Surface_Writer, a)
	for &owners in b.owners {owners = make([dynamic]u32, a)}
	b.winds = make([dynamic]f32, a)
	b.counts = make([dynamic]u32, a)
	b.visible = make([dynamic]Translucent, a)
}

@(private)
batches_destroy :: proc(r: ^Renderer) {
	b := &r.scene.batch
	delete(b.records);delete(b.free);delete(b.queue);delete(b.dirty);delete(b.slots_free);delete(b.drawn);delete(b.rows);delete(b.boxes)
	delete(b.traced);delete(b.hw);delete(b.writers);delete(b.winds);delete(b.counts);delete(b.visible)
	for owners in b.owners {delete(owners)}
	b^ = {}
}

@(private)
batch_index :: proc "contextless" (s: ^Scene_State, handle: Batch_Handle) -> (index: int, ok: bool) {
	index = int(u64(handle) & 0xffffffff) - 1
	if index < 0 || index >= len(s.batch.records) {return}
	record := &s.batch.records[index]
	return index, record.used && record.generation == u32(u64(handle) >> 32)
}

// The classes of rays that meet the instances of a batch (RAY_* of trace.slang).
@(private)
batch_classes :: proc "contextless" (flags: Batch_Flags, small: bool) -> u32 {
	switch {
	case flags >= {.Casts_Shadow, .Ray_Visible}: return RAY_SMALL if small else RAY_SOLID
	case .Casts_Shadow in flags:                 return RAY_SHADOW_ONLY
	case .Ray_Visible in flags:                  return RAY_UNSHADOWED
	}
	return 0
}

// The box in the world of a mesh box under the rows of a transform.
@(private)
rows_bounds :: proc "contextless" (rows: [3]Vec4, low, high: Vec3) -> (Vec3, Vec3) {
	center := (low + high) * 0.5
	half := (high - low) * 0.5
	world, extent: Vec3
	for i in 0 ..< 3 {
		world[i] = rows[i].x * center.x + rows[i].y * center.y + rows[i].z * center.z + rows[i].w
		extent[i] = abs(rows[i].x) * half.x + abs(rows[i].y) * half.y + abs(rows[i].z) * half.z
	}
	return world - extent, world + extent
}

// The light changes around what the instances of a batch block and reflect,
// as around an instance that comes or goes: none for one the rays of the
// probes do not meet (probes_see_ray_class). One that casts shadows changes
// them in its box (occluder_changed). One the GPU fills changes neither: no
// ray meets it, and the maps of the sun, drawn every frame, keep no history.
@(private)
batch_changed_near :: proc(r: ^Renderer, record: ^Batch_Record) {
	if record.count == 0 || record.filled || record.desc.stands_in || record.world != r.world_key {return}
	offset := batch_offset(r, record)
	probes_see := probes_see_ray_class(batch_classes(record.desc.flags, record.small))
	if probes_see {scene_changed_seen(&r.scene, record.bounds_min + offset, record.bounds_max + offset, min(LIGHT_CHANGE_REACH, LIGHT_CHANGE_SIZES * record.reach))}
	sway := record.desc.sway * record.scale
	if .Casts_Shadow in record.desc.flags {occluder_changed(&r.scene, OCCLUDERS_MANY, record.bounds_min + offset - sway, record.bounds_max + offset + sway, probes_see)}
}

// Where the anchor of a batch is from the origin: what takes its instances,
// box and tree to the places the renderer keeps. Exact: both are
// multiples of ORIGIN_STEP.
@(private)
batch_offset :: #force_inline proc "contextless" (r: ^Renderer, record: ^Batch_Record) -> Vec3 {return record.anchor - r.origin}

// The words of the pool a batch holds: its instances, and of one the GPU fills its room (batch_room_words).
@(private)
batch_pool_words :: #force_inline proc "contextless" (record: ^Batch_Record) -> u32 {
	return batch_room_words(record.count, record.desc.flags) if record.filled else record.count * BATCH_WORDS
}

// The words of the room of a batch the GPU fills: its count, its instances
// and, of one that moves, those of the frame before.
@(private)
batch_room_words :: #force_inline proc "contextless" (capacity: u32, flags: Batch_Flags) -> u32 {
	return 1 + capacity * BATCH_WORDS * (2 if .Moving in flags else 1)
}

// The first word of where the instances of a batch that moves were in the
// frame before; 0: it stays where it is.
@(private)
batch_previous :: #force_inline proc "contextless" (record: ^Batch_Record) -> u32 {
	return record.words + record.count * BATCH_WORDS if .Moving in record.desc.flags else 0
}

@(private)
batch_release :: proc(s: ^Scene_State, record: ^Batch_Record) {
	if record.drawn < 0 && record.groups > 0 {
		if batch_classes(record.desc.flags, false) != 0 {s.batch.reserved_rays -= int(record.count)}
		batch_slots_release(s, record.slot / BATCH_GROUP, record.groups)
		record.groups = 0
	}
	if record.reserved_values != 0 {
		row := Gpu_Instance{material_values = record.reserved_values}
		if record.staged {
			block := instance_material_values_block(s, row.material_values)
			range_remove(&s.pool_dirty[.Index], {row.material_values - 1, u32(len(block))})
		}
		instance_material_values_release(s, &row)
		record.reserved_values = 0
	}
	if record.staged {
		dirty := &s.pool_dirty[.Index]
		range_remove(dirty, {record.words, batch_pool_words(record)})
		if record.colored {range_remove(dirty, {record.colors, record.count})}
		if record.customized {range_remove(dirty, {record.custom, record.count * 4})}
		if record.tree_nodes > 0 {
			range_remove(dirty, {record.order, record.count})
			range_remove(&s.pool_dirty[.Node], {record.tree, record.tree_nodes})
		}
	}
	if record.count > 0 {pool_release(&s.indices, &s.pool_free[.Index], record.words - (1 if record.filled else 0), batch_pool_words(record))}
	if record.count > 0 && record.colored {pool_release(&s.indices, &s.pool_free[.Index], record.colors, record.count)}
	if record.count > 0 && record.customized {pool_release(&s.indices, &s.pool_free[.Index], record.custom, record.count * 4)}
	batch_tree_release(s, record)
	record.count, record.colored, record.customized, record.filled = 0, false, false, false
}

@(private)
batch_tree_release :: proc(s: ^Scene_State, record: ^Batch_Record) {
	if record.tree_nodes == 0 {return}
	pool_release(&s.indices, &s.pool_free[.Index], record.order, record.count)
	pool_release(&s.blas_nodes, &s.pool_free[.Node], record.tree, record.tree_nodes)
	record.tree_nodes = 0
}

// The row of the instance table of an instance index: its own, or of an
// instance of a batch drawn, that of its batch.
@(private)
scene_row :: proc "contextless" (s: ^Scene_State, index: u32) -> ^Gpu_Instance {
	if int(index) < len(s.instances) {return &s.instances[index]}
	b := &s.batch
	return &b.rows[s.indices[b.groups.first + (index - u32(len(s.instances))) / BATCH_GROUP]]
}

// Appends to visible the blended instances of the batches drawn that the
// view of frame sees, each with its distance from the eye squared: in its
// layers, in the frustum, nearer than the cull distance of its batch and not lost (blend_lost).
@(private)
batches_translucent :: proc(r: ^Renderer, frame: ^Gpu_Frame, visible: ^[dynamic]Translucent, faint: f32) {
	s := &r.scene
	b := &s.batch
	if b.blended == 0 {return}
	frustum := transmute(mm.Frustum)frame.frustum
	eye := frame.camera_position.xyz
	for index in b.drawn {
		record := &b.records[index]
		if !record.blended {continue}
		row := &b.rows[record.drawn]
		if (row.meta.w >> INSTANCE_LAYERS_SHIFT) & frame.layers & LAYERS_ALL == 0 {continue}
		offset := batch_offset(r, record)
		if !mm.frustum_overlaps_aabb(frustum, {record.bounds_min + offset, record.bounds_max + offset}) {continue}
		mesh := s.meshes[record.desc.mesh]
		cull := record.desc.cull_distance
		entry := record.translucent
		for k in 0 ..< record.count {
			low, high := rows_bounds(batch_rows(&record.desc, batch_instance_at(s, record, k)), mesh.bounds_min, mesh.bounds_max)
			low, high = low + offset, high + offset
			if cull > 0 && linalg.length(eye - linalg.clamp(eye, low, high)) >= cull {continue}
			if !mm.frustum_overlaps_aabb(frustum, {low, high}) || blend_lost(s, frame, entry, {low, high}, row.material_values, faint) {continue}
			between := (low + high) * 0.5 - eye
			entry.instance, entry.distance, entry.box = u32(len(s.instances)) + record.slot + k, linalg.dot(between, between), {low, high}
			entry.mirrored = rows_mirrored(batch_rows(&record.desc, batch_instance_at(s, record, k)))
			if _, error := append(visible, entry); error != nil {return}
		}
	}
}

// The tree of the instances of a batch rays meet, for rays traced by
// software: a SAH tree of their boxes in the BLAS nodes, whose leaves name
// them through the order it keeps in the u32 pool.
@(private)
batch_tree_build :: proc(r: ^Renderer, record: ^Batch_Record) {
	s := &r.scene
	if record.count == 0 || record.filled || record.tree_nodes > 0 || batch_classes(record.desc.flags, false) == 0 {return}
	mesh := s.meshes[record.desc.mesh]
	items, items_error := make([]mm.Aabb, record.count, r.allocator)
	if items_error != nil {set_error(r, "batch tree of %d instances: out of memory", record.count);return}
	defer delete(items, r.allocator)
	for &item, k in items {
		a, z := rows_bounds(batch_rows(&record.desc, batch_instance_at(s, record, u32(k))), mesh.bounds_min, mesh.bounds_max)
		item = {a, z}
	}
	nodes := make([dynamic]Gpu_Bvh_Node, 0, 0, r.allocator)
	order := make([dynamic]u32, 0, 0, r.allocator)
	defer delete(nodes)
	defer delete(order)
	if !bvh_build(items, 2, &nodes, &order) {set_error(r, "batch tree of %d instances: out of memory", record.count);return}
	if !pool_room(r, .Index, len(order)) || !pool_room(r, .Node, len(nodes)) ||
	   !pool_reserve(&s.indices, len(order)) || !pool_reserve(&s.blas_nodes, len(nodes)) {
		s.refused.batches += 1
		return
	}
	first := u32(len(s.indices))
	append(&s.indices, ..order[:])
	record.order = pool_store(&s.indices, &s.pool_free[.Index], &s.pool_dirty[.Index], first)
	node_first := u32(len(s.blas_nodes))
	append(&s.blas_nodes, ..nodes[:])
	record.tree_nodes = u32(len(nodes))
	record.tree = pool_store(&s.blas_nodes, &s.pool_free[.Node], &s.pool_dirty[.Node], node_first)
	if !record.staged {s.geometry_dirty = true}
}

// The trees of the batches rays meet, once rays are traced by software.
@(private)
batches_trees_build :: proc(r: ^Renderer) {
	for &record in r.scene.batch.records {
		if record.used && !record.gone {batch_tree_build(r, &record)}
	}
	r.scene.batch.built = false
}

@(private = "file")
finite :: #force_inline proc "contextless" (v: f32) -> bool {return v - v == 0}

// What is wrong with the description of a batch and how to fix it, said by
// the procedure `by`; "" for none.
@(private)
batch_desc_problem :: proc(s: ^Scene_State, desc: Batch_Desc, by: string) -> string {
	if int(desc.mesh) >= len(s.meshes) || s.meshes[desc.mesh].vertex_count == 0 {
		return fmt.tprintf("%s: the mesh is not one of the renderer; give it a handle that mesh_add or the assets returned", by)
	}
	if desc.pose != 0 {
		p := pose_get(s, desc.pose)
		if p == nil || p.source != desc.mesh {
			return fmt.tprintf("%s: the pose does not belong to the batch's mesh", by)
		}
	} else if s.meshes[desc.mesh].retired {
		return fmt.tprintf("%s: the mesh is retired", by)
	}
	if !finite(desc.fade_distance) || !finite(desc.cull_distance) || desc.fade_distance < 0 || desc.cull_distance < 0 {
		return fmt.tprintf("%s: a fade or cull distance is negative or not finite; give 0 or more metres (a cull distance of 0 never culls)", by)
	}
	if .Rays_Only in desc.flags && desc.flags & {.Casts_Shadow, .Ray_Visible} == {} {
		return fmt.tprintf("%s: no ray meets a batch of Rays_Only and no view draws it; give it Casts_Shadow or Ray_Visible, or take Rays_Only out", by)
	}
	for value in desc.vertex {if !finite(value) {return fmt.tprintf("%s: a number of Batch_Desc.vertex is not finite", by)}}
	if desc.basis != {} {
		determinant := linalg.determinant(desc.basis)
		if !finite(determinant) || abs(determinant) < 1e-12 {return fmt.tprintf("%s: Batch_Desc.basis is not finite or flattens its instances; give a rotation times a scale above 0, or zero for none", by)}
	}
	if !finite(desc.reach) || desc.reach < 0 {return fmt.tprintf("%s: Batch_Desc.reach is negative or not finite; give the metres the vertex hook moves a point at most, or 0", by)}
	if !finite(desc.sway) || desc.sway < 0 {return fmt.tprintf("%s: Batch_Desc.sway is negative or not finite; give the metres the vertex hook sways a point at most in its wind, or 0", by)}
	return ""
}

// Gives a batch its mesh, its materials, how it is drawn and traced, and its
// instances: a new batch for handle 0, or the batch handle names, which
// keeps it. world: the key of the world it belongs to, as scene_world names
// it; a frame draws the batches of the world shown. colors: none, or what
// each instance shows of its own (batch_color), in their order; custom:
// none, or four numbers of each, as the game means them, which the Surface
// programs of its materials read (Mirai_Surface_Context.custom). A load
// transaction: the instances go to the u32 pool of the scene with the
// geometry, and those rays meet get the tree rays walk. The light changes
// around the instances rays met and those they meet now; set to what it
// holds, nothing changes. On an error, which says what is wrong and how to
// fix it, nothing changes.
batch_set :: proc(r: ^Renderer, handle: Batch_Handle, world: u64, desc: Batch_Desc, instances: []Batch_Instance, colors: []u32 = nil, custom: [][4]f32 = nil) -> (Batch_Handle, string) {
	return batch_write(r, handle, world, desc, instances, colors, custom, false)
}

// A new block in the same pools as a live batch. Only publication makes a
// change to the visible scene, including the revision observed by extensions.
batch_stage :: proc(r: ^Renderer, world: u64, desc: Batch_Desc, instances: []Batch_Instance, colors: []u32 = nil, custom: [][4]f32 = nil) -> (Batch_Handle, string) {
	if len(instances) == 0 {return 0, "batch_stage: give at least one instance"}
	return batch_write(r, 0, world, desc, instances, colors, custom, true)
}

Batch_Status :: enum u8 {Pending, Ready, Failed}

// Like batch_set, the block's dirty ranges go before the draw in the same
// command list. Only the first version can use a mesh whose mandatory BLAS
// that list will build. A replacement keeps the old version until it exists.
batch_status :: proc(r: ^Renderer, handle: Batch_Handle, initial := false) -> Batch_Status {
	s := &r.scene
	index, ok := batch_index(s, handle)
	if !ok {return .Failed}
	record := &s.batch.records[index]
	if !record.staged || record.gone {return .Failed}
	if record.desc.pose != 0 && pose_get(s, record.desc.pose) == nil {return .Failed}
	if !r.hardware_rt && record.tree_nodes == 0 && batch_classes(record.desc.flags, false) != 0 {
		return .Failed
	}
	if u64(len(s.instances)) + u64(record.slot) + u64(record.count) > BATCH_INDICES_MAX {return .Failed}
	if r.device != nil {
		if failure, _ := rhi.device_failure(r.device); failure != .None {return .Failed}
		mesh := &s.meshes[record.desc.mesh]
		cut := ray_cut_always(mesh^)
		if r.hardware_rt && !ray_cut_traceable(mesh^, cut, true) {
			if mesh.blas_retry > s.released {return .Failed}
			if !initial || !native_cut_available(mesh, cut) {return .Pending}
		}
	}
	if mesh_uploading(r, record.desc.mesh) {return .Pending}
	if r.device != nil && r.hardware_rt && batch_classes(record.desc.flags, false) != 0 &&
	   len(s.instances) + s.batch.hw_count + s.batch.reserved_rays > int(s.tlas_capacity) {
		return .Failed
	}
	return .Ready
}

batch_publish :: proc(r: ^Renderer, handle: Batch_Handle, initial := false) {
	if batch_status(r, handle, initial) != .Ready {return}
	index, _ := batch_index(&r.scene, handle)
	b := &r.scene.batch
	record := &b.records[index]
	record.staged = false
	batch_changed_near(r, record)
	batch_queue(b, index)
	b.revision += 1
}

@(private)
batch_write :: proc(r: ^Renderer, handle: Batch_Handle, world: u64, desc: Batch_Desc, instances: []Batch_Instance, colors: []u32, custom: [][4]f32, staged: bool) -> (Batch_Handle, string) {
	s := &r.scene
	b := &s.batch
	index := -1
	if handle != 0 {
		found, ok := batch_index(s, handle)
		if !ok || b.records[found].staged {return handle, "batch_set: the handle names no batch of the renderer; pass 0 for a new batch"}
		index = found
	}
	if problem := batch_desc_problem(s, desc, "batch_set"); problem != "" {return handle, problem}
	if .Moving in desc.flags {
		return handle, "batch_set: only the GPU writes where the instances of a batch were in the frame before; take Moving out, or fill the batch in the Instances stage with batch_reserve"
	}
	if len(colors) != 0 && len(colors) != len(instances) {
		return handle, fmt.tprintf("batch_set: %d colors for %d instances; give one for each instance, or none", len(colors), len(instances))
	}
	if len(custom) != 0 && len(custom) != len(instances) {
		return handle, fmt.tprintf("batch_set: %d custom numbers for %d instances; give four for each instance, or none", len(custom), len(instances))
	}
	for numbers, i in custom {
		for v in numbers {if !finite(v) {return handle, fmt.tprintf("batch_set: the custom numbers of instance %d are not finite", i)}}
	}
	if len(instances) > BATCH_INDICES_MAX {
		return handle, fmt.tprintf("batch_set: %d instances, more than the %d a batch holds; split them in several batches", len(instances), BATCH_INDICES_MAX)
	}
	for instance, i in instances {
		_, scale := batch_instance_unpack(instance)
		if !finite(instance.position.x) || !finite(instance.position.y) || !finite(instance.position.z) {
			return handle, fmt.tprintf("batch_set: instance %d has a position that is not finite", i)
		}
		// -0 is 0; NaN and the infinities are not at or above it.
		if !(scale.x >= 0) || !(scale.y >= 0) || !(scale.z >= 0) || !finite(scale.x) || !finite(scale.y) || !finite(scale.z) {
			return handle, fmt.tprintf("batch_set: instance %d has a scale of %v; give scales above 0 and below 65504, or 0 to hide it", i, scale)
		}
	}
	// The instances, their colors and, at most, their order for the tree; a
	// batch it replaces gives its words back only after.
	// One that holds them already changes nothing, nor the light around it.
	if index >= 0 && batch_holds(s, &b.records[index], world, desc, instances, colors, custom) {return handle, ""}
	words_needed := len(instances) * (BATCH_WORDS + 1) + len(colors) + len(custom) * 4
	if !pool_room(r, .Index, words_needed) || !pool_reserve(&s.indices, words_needed) {
		s.refused.batches += 1
		return handle, fmt.tprintf("batch_set: the GPU has no memory for %d instances (renderer_stats().problem says what it holds); fewer sections loaded at once or fewer instances avoid it", len(instances))
	}
	mesh := s.meshes[desc.mesh]
	if staged && !batch_table_room(s) {return 0, "batch_stage: out of memory for batch tables"}
	if index < 0 {
		if len(b.free) > 0 {index = int(pop(&b.free))} else {
			if _, err := append(&b.records, Batch_Record{drawn = -1}); err != nil {return 0, "out of memory for batch records"}
			index = len(b.records) - 1
		}
	} else {
		record := &b.records[index]
		batch_changed_near(r, record)
		batch_release(s, record)
	}
	record := &b.records[index]
	record.desc = desc
	record.used, record.gone, record.world, record.count = true, false, world, u32(len(instances))
	record.colored, record.customized = len(colors) > 0, len(custom) > 0
	record.bounds_min, record.bounds_max, record.reach, record.small, record.scale = {}, {}, 0, !desc.stands_in || desc.moved, 0
	record.anchor = batch_anchor(instances, desc.basis)
	// A hidden instance stretches the box only when every one is hidden.
	low, high := Vec3{1e30, 1e30, 1e30}, Vec3{-1e30, -1e30, -1e30}
	hidden_low, hidden_high := low, high
	first := u32(len(s.indices))
	for given in instances {
		instance := batch_instance_stored(given, record.anchor)
		rows := batch_rows(&record.desc, instance)
		a, z := rows_bounds(rows, mesh.bounds_min, mesh.bounds_max)
		if desc.basis == {} && batch_instance_hidden(given) {
			hidden_low, hidden_high = linalg.min(hidden_low, a), linalg.max(hidden_high, z)
		} else {
			low, high = linalg.min(low, a), linalg.max(high, z)
		}
		reach := linalg.length(z - a) * 0.5
		record.reach = max(record.reach, reach)
		record.scale = max(record.scale, rows_scale(rows))
		record.small &&= reach <= SMALL_INSTANCE_REACH
		words := transmute([BATCH_WORDS]u32)instance
		append(&s.indices, ..words[:])
	}
	record.words = 0
	if len(instances) > 0 {
		if low.x > high.x {low, high = hidden_low, hidden_high}
		record.bounds_min, record.bounds_max = low, high
		record.words = pool_store(&s.indices, &s.pool_free[.Index], &s.pool_dirty[.Index], first)
	}
	if record.colored {
		first = u32(len(s.indices))
		append(&s.indices, ..colors)
		record.colors = pool_store(&s.indices, &s.pool_free[.Index], &s.pool_dirty[.Index], first)
	}
	if record.customized {
		first = u32(len(s.indices))
		append(&s.indices, ..mem.slice_data_cast([]u32, custom))
		record.custom = pool_store(&s.indices, &s.pool_free[.Index], &s.pool_dirty[.Index], first)
	}
	record.staged = staged
	if !r.hardware_rt {batch_tree_build(r, record)}
	result := Batch_Handle(u64(record.generation) << 32 | u64(index + 1))
	if staged {
		if !batch_prepare(r, record) {
			batch_discard(r, result, false)
			return 0, "batch_stage: no room for the tree, materials or groups of the batch"
		}
	} else {
		batch_changed_near(r, record)
		s.geometry_dirty = true
		batch_queue(b, index)
		b.revision += 1
	}
	return result, ""
}

// Reserve one row in every list a material or tracer change can select.
// The lists themselves still contain only the batches of the world drawn.
@(private)
batch_table_room :: proc(s: ^Scene_State) -> bool {
	b := &s.batch
	n := mm.next_pow2(max(16, len(b.records) + (1 if len(b.free) == 0 else 0)))
	for &list in b.owners {if reserve(&list, n) != nil {return false}}
	// Instances, colors, custom, order, material values and the group table.
	for pool in ([]Mesh_Pool{.Index, .Node}) {
		room := 6 if pool == .Index else 1
		if !pool_reserve(&s.pool_dirty[pool], room) || !pool_reserve(&s.pool_free[pool], room) {
			return false
		}
	}
	return reserve(&b.queue, n) == nil && reserve(&b.free, n) == nil &&
	       reserve(&b.rows, n) == nil && reserve(&b.drawn, n) == nil &&
	       reserve(&b.boxes, n) == nil && reserve(&b.dirty, n) == nil &&
	       reserve(&b.slots_free, n) == nil && reserve(&b.traced, n) == nil &&
	       reserve(&b.hw, n) == nil && reserve(&b.writers, n) == nil &&
	       reserve(&b.counts, n) == nil
}

@(private)
batch_prepare :: proc(r: ^Renderer, record: ^Batch_Record) -> bool {
	if !r.hardware_rt && record.tree_nodes == 0 && batch_classes(record.desc.flags, false) != 0 {
		return false
	}
	row: Gpu_Instance
	if !batch_values(r, &row, &record.desc) {return false}
	record.reserved_values = row.material_values
	groups := (record.count + BATCH_GROUP - 1) / BATCH_GROUP
	first, taken := batch_slots_take(r, groups)
	if !taken {return false}
	record.slot, record.groups = first * BATCH_GROUP, groups
	if batch_classes(record.desc.flags, false) != 0 {
		b := &r.scene.batch
		b.reserved_rays += int(record.count)
		if r.hardware_rt && r.device != nil && !tlas_room(r, b.reserved_rays) {return false}
	}
	return r.device == nil || instance_tables_room(r, true)
}

// The anchor of instances: the multiple of ORIGIN_STEP nearest the middle of
// the positions of those shown, or of all of them when none is. basis: that
// of their batch, with which a hidden one is drawn (batch_instance_hidden).
@(private)
batch_anchor :: proc "contextless" (instances: []Batch_Instance, basis: matrix[3, 3]f32) -> Vec3 {
	if len(instances) == 0 {return {}}
	low, high := Vec3{max(f32), max(f32), max(f32)}, Vec3{min(f32), min(f32), min(f32)}
	for given in instances {
		if basis == {} && batch_instance_hidden(given) {continue}
		low, high = linalg.min(low, given.position), linalg.max(high, given.position)
	}
	if low.x > high.x {
		for given in instances {low, high = linalg.min(low, given.position), linalg.max(high, given.position)}
	}
	return origin_snap(low * 0.5 + high * 0.5)
}

// Whether a batch holds, in world, desc and instances with colors and custom numbers, as batch_set keeps them.
@(private)
batch_holds :: proc(s: ^Scene_State, record: ^Batch_Record, world: u64, desc: Batch_Desc, instances: []Batch_Instance, colors: []u32, custom: [][4]f32) -> bool {
	if record.gone || record.filled || record.world != world || record.desc != desc || int(record.count) != len(instances) || record.colored != (len(colors) > 0) || record.customized != (len(custom) > 0) {return false}
	anchor := batch_anchor(instances, desc.basis)
	if anchor != record.anchor {return false}
	for given, k in instances {
		instance := batch_instance_stored(given, anchor)
		if transmute([BATCH_WORDS]u32)instance != batch_words(s, record, u32(k)) {return false}
	}
	for color, k in colors {if s.indices[record.colors + u32(k)] != color {return false}}
	for numbers, k in custom {if transmute([4]u32)numbers != ([^][4]u32)(&s.indices[record.custom])[k] {return false}}
	return true
}

// Gives a batch the GPU fills its mesh, its materials, how it is drawn, room
// for capacity instances and the box of the world every instance it is given
// stays in, as drawn: a new batch for handle 0, or the batch handle names,
// which keeps it. Each view draws the instances an extension writes into it
// in its Instances stage (pass_batch_target), none when nothing writes them,
// at most capacity. No ray meets them: of the flags it takes Casts_Shadow,
// for the maps of the sun alone, which draw what the stage of the view wrote
// (write too what stands out of the view and casts into it), and Moving,
// which holds as much room again for where each was in the frame before.
// max_scale: the largest scale its stage writes along an axis of an instance,
// of one without a basis. It bounds how wide an instance is, and so the levels
// of the sun that draw it, and how far its sway and its programs move it: one
// written larger loses its shadow in the far levels.
// A load transaction when the room changes: one of the same capacity, that
// moves or not as before, changes only its box, scale and description,
// without memory, and with those as they are, nothing. On an error, which
// says what is wrong and how to fix it, nothing changes.
batch_reserve :: proc(r: ^Renderer, handle: Batch_Handle, world: u64, desc: Batch_Desc, capacity: u32, low, high: Vec3, max_scale: f32 = 1) -> (Batch_Handle, string) {
	s := &r.scene
	b := &s.batch
	index := -1
	if handle != 0 {
		found, ok := batch_index(s, handle)
		if !ok || b.records[found].staged {return handle, "batch_reserve: the handle names no batch of the renderer; pass 0 for a new batch"}
		index = found
	}
	if problem := batch_desc_problem(s, desc, "batch_reserve"); problem != "" {return handle, problem}
	if desc.flags & {.Ray_Visible, .Rays_Only} != {} {
		return handle, "batch_reserve: no ray meets the instances of a batch the GPU fills; take Ray_Visible and Rays_Only out, or give its instances on the CPU with batch_set"
	}
	if capacity == 0 || capacity > BATCH_INDICES_MAX {
		return handle, fmt.tprintf("batch_reserve: room for %d instances; give between 1 and %d, or several batches", capacity, BATCH_INDICES_MAX)
	}
	if !finite(low.x) || !finite(low.y) || !finite(low.z) || !finite(high.x) || !finite(high.y) || !finite(high.z) || low.x > high.x || low.y > high.y || low.z > high.z {
		return handle, "batch_reserve: the box is not finite, or its low corner is above its high one; give the box of the world its instances stay in"
	}
	if !finite(max_scale) || max_scale <= 0 {
		return handle, fmt.tprintf("batch_reserve: a largest scale of %v; give the largest its stage writes along an axis of an instance, above 0", max_scale)
	}
	desc := desc
	scale := rows_scale(batch_basis_rows(&desc)) if desc.basis != {} else max_scale
	words := batch_room_words(capacity, desc.flags)
	kept := index >= 0 && b.records[index].filled && b.records[index].count == capacity && batch_pool_words(&b.records[index]) == words
	// One that holds that room, box, scale and description already changes nothing.
	if kept {
		record := &b.records[index]
		anchor := origin_snap(low * 0.5 + high * 0.5)
		if !record.gone && record.world == world && record.desc == desc && record.scale == scale && record.anchor == anchor && record.bounds_min == origin_point(low, anchor) && record.bounds_max == origin_point(high, anchor) {return handle, ""}
	}
	if !kept && !pool_room(r, .Index, int(words)) {
		s.refused.batches += 1
		return handle, fmt.tprintf("batch_reserve: the GPU has no memory for %d instances (renderer_stats().problem says what it holds); give less room", capacity)
	}
	// Its record before its room: without memory for one, the other is not taken.
	made := index < 0 && len(b.free) == 0
	if made {
		if _, err := append(&b.records, Batch_Record{drawn = -1}); err != nil {return handle, "batch_reserve: out of memory for batch records"}
	}
	// Its count, then its instances: words no CPU writes, which each view
	// zeroes and fills. A batch it replaces gives its words back only after.
	first: u32
	if !kept {
		taken: bool
		if first, taken = pool_take(&s.indices, &s.pool_free[.Index], words); !taken {
			if made {pop(&b.records)}
			return handle, "batch_reserve: out of memory for the room of its instances"
		}
	}
	if index < 0 {
		index = len(b.records) - 1 if made else int(pop(&b.free))
	} else if !kept {
		record := &b.records[index]
		batch_changed_near(r, record)
		batch_release(s, record)
	}
	record := &b.records[index]
	record.desc = desc
	record.used, record.gone, record.world = true, false, world
	record.anchor = origin_snap(low * 0.5 + high * 0.5)
	record.bounds_min, record.bounds_max = origin_point(low, record.anchor), origin_point(high, record.anchor)
	mesh := s.meshes[desc.mesh]
	record.reach, record.small, record.scale = linalg.length(mesh.bounds_max - mesh.bounds_min) * 0.5 * scale, false, scale
	record.colored, record.customized = false, false
	if !kept {
		record.count, record.filled = capacity, true
		record.words = first + 1
	}
	s.geometry_dirty = true
	batch_queue(b, index)
	b.revision += 1
	return Batch_Handle(u64(record.generation) << 32 | u64(index + 1)), ""
}

// Says how much of their sway the batches that sway in `wind` take now
// (Batch_Desc.sway): 0, still, to 1, the most; the vertex hook sways them as
// the wind is, and this says to the levels of the sun how far they sway now.
// Grows the winds known: a load transaction for a wind not given before.
batches_wind :: proc(r: ^Renderer, wind: u32, share: f32) -> bool {
	b := &r.scene.batch
	if !(share >= 0) || !(share <= 1) || wind >= BATCH_INDICES_MAX {return false}
	if int(wind) >= len(b.winds) && resize(&b.winds, int(wind) + 1) != nil {return false}
	if b.winds[wind] == share {return true}
	b.winds[wind] = share
	swayed := false
	for index, k in b.drawn {
		record := &b.records[index]
		if record.desc.sway > 0 && record.desc.wind == wind {
			b.rows[k].world_inv[2].y = batch_swayed(b, record)
			swayed = true
		}
	}
	// Their rows, which a wind sways many of, go together.
	if swayed {batch_rows_dirty(b, 0, len(b.rows))}
	return true
}

// Metres of the world the largest instance of a batch sways as its wind
// blows now: what the maps grow its boxes by.
@(private)
batch_swayed :: proc "contextless" (b: ^Batch_State, record: ^Batch_Record) -> f32 {
	if !(record.desc.sway > 0) || int(record.desc.wind) >= len(b.winds) {return 0}
	return record.desc.sway * record.scale * b.winds[record.desc.wind]
}

// Takes a batch out of the renderer: its instances leave the pool and the
// light changes around those rays met. False for a handle that names none.
batch_remove :: proc(r: ^Renderer, handle: Batch_Handle) -> bool {
	return batch_discard(r, handle, true)
}

@(private)
batch_discard :: proc(r: ^Renderer, handle: Batch_Handle, count_released: bool) -> bool {
	s := &r.scene
	index, ok := batch_index(s, handle)
	if !ok {return false}
	record := &s.batch.records[index]
	staged := record.staged
	if !staged {batch_changed_near(r, record)}
	if count_released {
		words := batch_pool_words(record) + (record.count if record.tree_nodes > 0 else 0) +
		         (record.count if record.colored else 0) + (record.count * 4 if record.customized else 0)
		geometry_released(s, u64(words) * 4 + u64(record.tree_nodes) * size_of(Gpu_Bvh_Node))
	}
	batch_release(s, record)
	if record.drawn >= 0 {batch_unplace(s, record)}
	generation := record.generation + 1
	record^ = {generation = generation, drawn = -1, queued = record.queued}
	append(&s.batch.free, u32(index))
	if !staged {s.geometry_dirty = true;s.batch.revision += 1}
	return true
}

// The batches of the renderer, and the instances they hold.
batch_count :: proc(r: ^Renderer) -> (batches, instances: int) {
	for record in r.scene.batch.records {
		if !record.used || record.staged {continue}
		batches += 1
		instances += int(record.count)
	}
	return
}

// The material and slot overrides of each live batch.
batches_materials :: proc(r: ^Renderer, cursor: ^int) -> (material: Material_Handle, slots: [32]u32, ok: bool) {
	records := r.scene.batch.records[:]
	for cursor^ >= 0 && cursor^ < len(records) {
		record := &records[cursor^]
		cursor^ += 1
		if record.used {return record.desc.material, record.desc.slot_materials, true}
	}
	return
}

// Raised by meshes_clear, which forgets every batch: whoever set them sets them again.
batches_epoch :: proc(r: ^Renderer) -> u64 {return r.scene.batch.epoch}

// The batches of a mesh that is removed draw nothing until they are set again.
@(private)
batches_mesh_removed :: proc(s: ^Scene_State, mesh: Mesh_Handle) {
	for &record in s.batch.records {
		if record.used && record.desc.mesh == mesh {record.gone = true;s.batch.built = false}
	}
}

// Every batch is forgotten along with the pools (meshes_clear).
@(private)
batches_clear :: proc(s: ^Scene_State) {
	b := &s.batch
	for &record in b.records {record = {generation = record.generation + 1, drawn = -1}}
	clear(&b.free)
	#reverse for _, i in b.records {append(&b.free, u32(i))}
	clear(&b.queue);clear(&b.dirty);clear(&b.drawn);clear(&b.rows);clear(&b.boxes);clear(&b.slots_free)
	clear(&b.traced);clear(&b.hw);clear(&b.writers);clear(&b.counts)
	for &owners in b.owners {clear(&owners)}
	b.groups, b.slots, b.hw_count, b.reserved_rays = {}, 0, 0, 0
	b.hooks, b.hooked, b.blended = 0, false, 0
	b.bounds_min, b.bounds_max, b.bounds_stale = {1e30, 1e30, 1e30}, {-1e30, -1e30, -1e30}, false
	b.built = false
	b.epoch += 1
	b.revision += 1
}

// The tables of the batches drawn: for each, a row of the instance table
// after the instances, a box and BATCH_GROUP instance slots a group of its
// instances, which the group table in the pool names. A batch that comes,
// goes or changes writes its own row and the words of its groups alone (the
// last row takes the place of one that goes); every row is written again,
// in the slots each held, when another world is shown or the origin, the
// materials or the meshes change. Then the lists of the rows rays and
// targets read, the native TLAS instances of those rays meet and the
// software TLAS with their trees.
@(private)
batches_build :: proc(r: ^Renderer) {
	s := &r.scene
	b := &s.batch
	instances := b.built_instances != len(s.instances)
	if b.built && !instances && b.built_world == r.world_key && len(b.queue) == 0 && !b.changed {return}
	if !b.built || b.built_world != r.world_key {
		for _, index in b.records {batch_queue(b, index)}
		batch_rows_dirty(b, 0, len(b.rows))
		b.bounds_stale = true
	}
	// Those that go first, so that those that come take their slots.
	for index in b.queue {
		record := &b.records[index]
		if record.drawn >= 0 && !batch_drawable(r, record) {batch_unplace(s, record)}
	}
	waiting := 0
	for index in b.queue {
		record := &b.records[index]
		record.queued = false
		if !batch_drawable(r, record) || batch_place(r, int(index)) {continue}
		// Without room it waits for the next frame.
		record.queued = true
		b.queue[waiting] = index
		waiting += 1
	}
	base.truncate(&b.queue, waiting)
	if waiting > 0 {s.refused.batches = max(s.refused.batches, waiting)}
	changed := b.changed || instances
	b.changed = false
	b.built, b.built_instances, b.built_world = true, len(s.instances), r.world_key
	if !changed {return}
	s.active_programs_dirty = true
	// The rows follow the instances, wherever those end.
	if instances {batch_rows_dirty(b, 0, len(b.rows))}
	if b.bounds_stale {
		b.bounds_min, b.bounds_max = {1e30, 1e30, 1e30}, {-1e30, -1e30, -1e30}
		for box in b.boxes {b.bounds_min, b.bounds_max = linalg.min(b.bounds_min, box.min), linalg.max(b.bounds_max, box.max)}
		b.bounds_stale = false
	}
	b.hooked = b.hooks > 0
	b.blended = 0
	for index in b.drawn {if record := &b.records[index]; record.blended {b.blended += int(record.count)}}
	s.geometry_dirty = true
	b.tables += 1
	tlas_build(s)
	s.tlas_nodes_dirty, s.tlas_refs_dirty, s.tlas_dirty = true, true, true
}

// A batch the next frame looks at: it came, went or changed.
@(private)
batch_queue :: proc(b: ^Batch_State, index: int) {
	record := &b.records[index]
	if record.queued {return}
	record.queued = true
	append(&b.queue, u32(index))
}

// Whether a batch has a row among those drawn: of the world shown, with
// instances, of a mesh whose geometry is on the GPU (mesh_shown).
@(private)
batch_drawable :: proc(r: ^Renderer, record: ^Batch_Record) -> bool {
	s := &r.scene
	return record.used && !record.staged && !record.gone && record.world == r.world_key && record.count > 0 &&
	       int(record.desc.mesh) < len(s.meshes) && s.meshes[record.desc.mesh].vertex_count > 0 && !mesh_pending(s, u32(record.desc.mesh))
}

@(private)
batch_values :: proc(r: ^Renderer, row: ^Gpu_Instance, desc: ^Batch_Desc) -> bool {
	own := Instance_Own{tint = desc.tint}
	slots := int(r.scene.meshes[desc.mesh].slot_count)
	copy(own.slots[:], desc.slot_materials[:min(slots, len(desc.slot_materials))])
	_, refused := instance_own_give(r, row, own, nil)
	return !refused
}

// Writes the row, the box and what the lists take of a batch drawn, which
// keeps its slots while their number stays; false without room for them.
@(private)
batch_place :: proc(r: ^Renderer, index: int) -> bool {
	s := &r.scene
	b := &s.batch
	record := &b.records[index]
	groups := (record.count + BATCH_GROUP - 1) / BATCH_GROUP
	if record.drawn >= 0 && record.groups != groups {batch_unplace(s, record)}
	if record.drawn < 0 {
		if record.groups == 0 {
			first, taken := batch_slots_take(r, groups)
			if !taken {return false}
			record.slot, record.groups = first * BATCH_GROUP, groups
		} else if batch_classes(record.desc.flags, false) != 0 {
			b.reserved_rays -= int(record.count)
		}
		record.drawn = i32(len(b.drawn))
		append(&b.drawn, u32(index))
		append(&b.rows, Gpu_Instance{material_values = record.reserved_values})
		record.reserved_values = 0
		append(&b.boxes, mm.Aabb{{1e30, 1e30, 1e30}, {-1e30, -1e30, -1e30}})
		batch_groups_write(s, record)
	}
	k := int(record.drawn)
	mesh := s.meshes[record.desc.mesh]
	desc := &record.desc
	material := u32(desc.material) if desc.material != 0 && int(desc.material) < len(s.materials) else GPU_NONE
	// Its tint and the rows of its slots, in the pool as those of an instance: without room for them it keeps what it had.
	batch_values(r, &b.rows[k], desc)
	held := b.rows[k].material_values
	a := instance_alpha(s, mesh, material, held)
	// A batch draws no glass: blended triangles leave the visibility pass, and
	// one all of glass is neither drawn nor traced.
	classes := batch_classes(desc.flags, record.small) if !a.glass else 0
	layers := desc.layers & LAYERS_ALL if desc.layers & LAYERS_ALL != 0 else 1
	// In no layer, no view draws them: rays alone meet a batch of Rays_Only.
	if .Rays_Only in desc.flags {layers = 0}
	flags := layers << INSTANCE_LAYERS_SHIFT | alpha_flags({tested = a.tested, glass = a.glass})
	offset := batch_offset(r, record)
	low, high := record.bounds_min + offset, record.bounds_max + offset
	// The function vertex of the program of a row moves its vertices up to its
	// reach in the space of the mesh, which its largest instance scales.
	slots := desc.slot_materials
	for &row in slots {if row > u32(len(s.materials)) {row = 0}}
	moved := instance_vertex(r, mesh, material, slots[:], held)
	programmed := moved.moves && layers != 0 && !a.glass
	reach := moved.reach * record.scale if programmed else 0
	basis := batch_basis_rows(desc)
	basis[1].w = reach
	widest := linalg.length(mesh.bounds_max - mesh.bounds_min) * record.scale
	b.rows[k] = Gpu_Instance{
		world = {
			{bits(record.words), bits(record.count), bits(record.slot), bits(record.tree)},
			{bits(record.order), desc.fade_distance, desc.cull_distance, desc.sway},
			{bits(batch_previous(record)), 0, 0, bits(classes)},
		},
		world_inv = {desc.vertex, {offset.x, offset.y, offset.z, desc.reach + reach}, {bits(record.colors + 1 if record.colored else 0), batch_swayed(b, record), bits(record.words if record.filled else 0), widest}},
		prev_world = basis,
		// Rays meet the instances of a batch in the cut its mesh always has.
		meta = {u32(desc.mesh) | (u32(ray_cut_always(mesh)) << INSTANCE_RAY_SHIFT), material, u32(desc.object_id), flags},
		bounds_min = low,
		tested = a.tested,
		bounds_max = {high.x, high.y, high.z, bits(u32(desc.kind))},
		material_values = held,
		pose_slot = pose_header_word(r, desc.pose) if desc.pose != 0 else GPU_NONE,
		custom = record.custom + 1 if record.customized else 0,
	}
	// A box that holds the one it had leaves no side of the box of all.
	if had := b.boxes[k]; linalg.min(low, had.min) != low || linalg.max(high, had.max) != high {batch_bounds_leave(b, had)}
	b.boxes[k] = {low, high}
	if !b.bounds_stale {b.bounds_min, b.bounds_max = linalg.min(b.bounds_min, low), linalg.max(b.bounds_max, high)}
	// The row of one the GPU fills gives its class to the maps of the sun alone.
	record.classes, record.tested = classes if !record.filled else 0, a.tested
	record.needs = a.needs if layers != 0 else {}
	// Its blends are drawn as those of an instance; glass, which needs the layers of a solid, is not.
	record.blended = a.translucent.forward && layers != 0 && !record.filled
	record.translucent = a.translucent
	record.translucent.mesh = u32(desc.mesh)
	record.translucent.glass, record.translucent.medium = false, 0
	batch_hooked(b, record, desc.vertex != {})
	batch_programmed(b, record, programmed)
	batch_lists(b, u32(index), r.hardware_rt)
	batch_row_dirty(b, k)
	b.changed = true
	return true
}

// Takes a batch out of the rows drawn: the last row takes its place, and the
// words of the groups of that one name it there.
@(private)
batch_unplace :: proc(s: ^Scene_State, record: ^Batch_Record) {
	b := &s.batch
	k, last := int(record.drawn), len(b.drawn) - 1
	index := b.drawn[k]
	batch_slots_release(s, record.slot / BATCH_GROUP, record.groups)
	batch_bounds_leave(b, b.boxes[k])
	batch_hooked(b, record, false)
	batch_programmed(b, record, false)
	record.drawn, record.groups, record.blended = -1, 0, false
	batch_lists(b, index, false)
	instance_material_values_release(s, &b.rows[k])
	if k != last {
		b.drawn[k] = b.drawn[last]
		b.rows[k] = b.rows[last]
		b.boxes[k] = b.boxes[last]
		moved := &b.records[b.drawn[k]]
		moved.drawn = i32(k)
		batch_groups_write(s, moved)
		batch_lists(b, b.drawn[k], moved.listed[.Hw] > 0)
		batch_row_dirty(b, k)
	}
	pop(&b.drawn);pop(&b.rows);pop(&b.boxes)
	b.changed = true
	// A move can refit the tree before batches_build replaces its old row indices.
	s.tlas_stale = true
}

// Gives the entries of a batch in the lists rays and targets read what it
// is now, at its row: in each it belongs to while drawn, those of the
// native TLAS while hardware traces rays.
@(private)
batch_lists :: proc(b: ^Batch_State, index: u32, hardware: bool) {
	record := &b.records[index]
	drawn := record.drawn >= 0
	k := u32(record.drawn)
	ray := drawn && record.classes != 0
	batch_listed(b, &b.traced, .Traced, index, k, ray && record.tree_nodes > 0)
	if at := record.listed[.Hw]; at > 0 {b.hw_count -= int(b.hw[at - 1].count)}
	hw := Batch_Hw{record = index, slot = record.slot, count = record.count,
	               mask = u8(record.classes), tested = record.tested, dirty = true}
	batch_listed(b, &b.hw, .Hw, index, hw, ray && hardware)
	if ray && hardware {b.hw_count += int(record.count)}
	batch_listed(b, &b.writers, .Writers, index, Surface_Writer{k, record.needs}, drawn && record.needs != {})
	batch_listed(b, &b.counts, .Counts, index, record.words - 1, drawn && record.filled)
}

// The entry of a batch in a list: given, written in its place or taken
// out, the last one taking its place.
@(private)
batch_listed :: proc(b: ^Batch_State, list: ^[dynamic]$T, which: Batch_List, index: u32, entry: T, wanted: bool) {
	record := &b.records[index]
	owners := &b.owners[which]
	at := record.listed[which]
	switch {
	case wanted && at > 0: list[at - 1] = entry
	case wanted:
		append(list, entry)
		append(owners, index)
		record.listed[which] = u32(len(list))
	case at > 0:
		last := len(list) - 1
		list[at - 1], owners[at - 1] = list[last], owners[last]
		b.records[owners[at - 1]].listed[which] = at
		pop(list)
		pop(owners)
		record.listed[which] = 0
	}
}

@(private)
batch_hooked :: proc "contextless" (b: ^Batch_State, record: ^Batch_Record, hooked: bool) {
	if record.hooked == hooked {return}
	record.hooked = hooked
	b.hooks += 1 if hooked else -1
}

// Whether the function vertex of a program moves a batch drawn: the set of
// those programs is made again before the next frame (batch_programs_update),
// also when one that it moves is placed again, whose rows may have changed.
@(private)
batch_programmed :: proc "contextless" (b: ^Batch_State, record: ^Batch_Record, programmed: bool) {
	b.programs_stale ||= programmed || record.programmed
	if record.programmed == programmed {return}
	record.programmed = programmed
	b.programmed += 1 if programmed else -1
}

// The Surface programs whose function vertex moves the batches drawn
// (Batch_State.programs), made again only when one of those batches came,
// went or changed.
@(private)
batch_programs_update :: proc(r: ^Renderer) {
	s := &r.scene
	b := &s.batch
	if !b.programs_stale {return}
	b.programs_stale, b.programs = false, {}
	if b.programmed == 0 {return}
	for index in b.drawn {
		record := &b.records[index]
		if !record.programmed {continue}
		mesh := s.meshes[record.desc.mesh]
		material := u32(record.desc.material) if record.desc.material != 0 && int(record.desc.material) < len(s.materials) else GPU_NONE
		slots := record.desc.slot_materials
		for &row in slots {if row > u32(len(s.materials)) {row = 0}}
		for packed in s.indices[mesh.slot_word:][:mesh.slot_count] {
			row := instance_row(packed, material, slots[:])
			if int(row) >= len(s.materials) || s.materials[row].volume.flags & abi.MATERIAL_PROGRAM_VERTEX == 0 {continue}
			program_bit_set(&b.programs, s.materials[row].program_id)
		}
	}
}

// Move a batch only when its raster, shadow and shading stages agree on the vertex hook.
@(private)
batch_programs_ready :: proc(r: ^Renderer) -> [abi.VERTEX_PROGRAM_TABLE][4]u32 {
	b := &r.scene.batch
	batch_programs_update(r)
	b.ready_count = 0
	if b.programmed == 0 {return {}}
	for program in renderer_programs(r) {
		if program.domain != .Surface || !program_bit_has(&b.programs, program.id) {continue}
		view, shadow := raster_program(r, program, .View), raster_program(r, program, .Shadow)
		if view == 0 || shadow == 0 || b.ready_count == len(b.ready) {continue}
		if r.visibility_shading.stages.pipelines[program.id] == 0 {continue}
		b.ready[b.ready_count] = program.id
		b.ready_count += 1
	}
	slice.sort(b.ready[:b.ready_count])
	return vertex_program_table(b.ready[:b.ready_count])
}

// The table of the frame of the programs of `ready` (Gpu_Frame.vertex_programs):
// of each 64 programs by id, a bit each in x and y, and in z how many of those
// before them are ready. The slot of one (vertex_program_slot of scene.slang)
// is 1 + its rank by id; ready holds VERTEX_PROGRAM_SLOTS at most.
@(private)
vertex_program_table :: proc "contextless" (ready: []u32) -> (table: [abi.VERTEX_PROGRAM_TABLE][4]u32) {
	for id in ready {
		if id >= abi.VERTEX_PROGRAM_TABLE * 64 {continue}
		table[id / 64][id % 64 / 32] |= 1 << (id % 32)
	}
	before: u32
	for &row in table {
		row.z = before
		before += u32(intrinsics.count_ones(row.x) + intrinsics.count_ones(row.y))
	}
	return
}

// A box of a row that goes: on a side of the box of all of them, that is made again.
@(private)
batch_bounds_leave :: proc "contextless" (b: ^Batch_State, box: mm.Aabb) {
	for axis in 0 ..< 3 {b.bounds_stale ||= box.min[axis] <= b.bounds_min[axis] || box.max[axis] >= b.bounds_max[axis]}
}

// The words of the group table that name the row of a batch drawn.
@(private)
batch_groups_write :: proc(s: ^Scene_State, record: ^Batch_Record) {
	first := s.batch.groups.first + record.slot / BATCH_GROUP
	for &word in s.indices[first:][:record.groups] {word = u32(record.drawn)}
	range_add(&s.pool_dirty[.Index], {first, record.groups})
	s.geometry_dirty = true
}

// Groups of slots for a batch: the first free ones that hold them, or past
// the last, with room in the group table for their words.
@(private)
batch_slots_take :: proc(r: ^Renderer, groups: u32) -> (first: u32, ok: bool) {
	s := &r.scene
	b := &s.batch
	for &range, i in b.slots_free {
		if range.count < groups {continue}
		first = range.first
		range.first += groups;range.count -= groups
		if range.count == 0 {unordered_remove(&b.slots_free, i)}
		return first, true
	}
	first = b.slots / BATCH_GROUP
	end := first + groups
	if u64(len(s.instances)) + u64(end) * BATCH_GROUP > BATCH_INDICES_MAX {return}
	// The group table grows by half again what it needs, its words moved.
	if end > b.groups.count {
		room := end + end / 2
		if !pool_room(r, .Index, int(room)) {return}
		at, taken := pool_take(&s.indices, &s.pool_free[.Index], room)
		if !taken {return}
		if b.groups.count > 0 {
			copy(s.indices[at:][:b.groups.count], s.indices[b.groups.first:][:b.groups.count])
			range_remove(&s.pool_dirty[.Index], b.groups)
			pool_release(&s.indices, &s.pool_free[.Index], b.groups.first, b.groups.count)
		}
		b.groups = {at, room}
		range_add(&s.pool_dirty[.Index], b.groups)
	}
	b.slots = end * BATCH_GROUP
	return first, true
}

// Gives groups of slots back; those at the end end the slots there.
@(private)
batch_slots_release :: proc(s: ^Scene_State, first, groups: u32) {
	b := &s.batch
	// A row moved during compaction may itself leave before this frame uploads.
	range_remove(&s.pool_dirty[.Index], {b.groups.first + first, groups})
	range_add(&b.slots_free, {first, groups})
	for range, i in b.slots_free {
		if range.first + range.count != b.slots / BATCH_GROUP {continue}
		b.slots = range.first * BATCH_GROUP
		unordered_remove(&b.slots_free, i)
		if b.slots == 0 {
			range_remove(&s.pool_dirty[.Index], b.groups)
			pool_release(&s.indices, &s.pool_free[.Index], b.groups.first, b.groups.count)
			b.groups = {}
		}
		return
	}
}

// The rows from low to before high go to the GPU with the next frame.
@(private)
batch_rows_dirty :: proc(b: ^Batch_State, low, high: int) {range_add(&b.dirty, {u32(low), u32(high - low)})}

@(private)
batch_row_dirty :: proc(b: ^Batch_State, k: int) {range_add(&b.dirty, {u32(k), 1})}

// The box of what the frame draws and rays meet, relative to the origin: its
// instances and the batches drawn. Low above high: nothing.
@(private)
scene_box :: proc "contextless" (r: ^Renderer) -> (low, high: Vec3) {
	s := &r.scene
	low, high = s.batch.bounds_min, s.batch.bounds_max
	if s.has_bounds {low, high = linalg.min(low, s.bounds_min), linalg.max(high, s.bounds_max)}
	return
}

@(private = "file")
bits :: #force_inline proc "contextless" (v: u32) -> f32 {return transmute(f32)v}

// The box of a reference of the software TLAS: an instance, or past them a batch drawn.
@(private)
tlas_item :: proc "contextless" (s: ^Scene_State, ref: u32) -> ^mm.Aabb {
	index := int(ref)
	if index < len(s.tlas_items) {return &s.tlas_items[index]}
	return &s.batch.boxes[index - len(s.instances)]
}

// The rows of the batches drawn go after the instances in the instance
// table: those that changed, or all of them with the instances.
@(private)
batches_upload :: proc(r: ^Renderer, cmd: ^rhi.Command_List, with_instances: bool) -> bool {
	s := &r.scene
	b := &s.batch
	if with_instances {
		clear(&b.dirty)
		return upload_transient(r, cmd, b.rows[:], s.instance_buffer, u64(len(s.instances)) * size_of(Gpu_Instance))
	}
	// Of those, the ones a batch that went took past the last row are gone.
	for i := 0; i < len(b.dirty); {
		range := &b.dirty[i]
		range.count = min(range.count, u32(max(len(b.rows) - int(range.first), 0)))
		if range.count == 0 {unordered_remove(&b.dirty, i)} else {i += 1}
	}
	if !upload_ranges(r, cmd, b.rows[:], b.dirty[:], s.instance_buffer, len(s.instances)) {return false}
	clear(&b.dirty)
	return true
}
// The mask and the flags of an instance of the native TLAS: tested, the
// slots whose materials it asks (Gpu_Instance.tested). Those its mesh tests
// are the masked geometry of each BLAS of the mesh, which decides alone;
// others make every triangle a candidate, and none every triangle opaque.
@(private)
tlas_mask_flags :: #force_inline proc "contextless" (mask: u8, tested, mesh_tested: u32) -> u32 {
	if tested == 0 {return u32(mask)}
	return u32(mask) | (rhi.TLAS_ALPHA_GEOMETRY if tested == mesh_tested else rhi.TLAS_ALPHA_TESTED)
}

// A batch rays meet, as the compute that writes the instances of the native
// TLAS reads it (tlas_batches.comp).
@(private)
Gpu_Tlas_Batch :: struct {
	words, first, custom, blas, mask_flags: u32,
	pad:                                    [3]u32,
	anchor:                                 Vec4,
	basis:                                  [3]Vec4, // batch_basis_rows
}
#assert(size_of(Gpu_Tlas_Batch) == 96)
@(private)
Tlas_Batches_Params :: struct {jobs, first, total, pad: u32}

// One key per CPU instance or GPU batch. Batch starts and the total instance
// count fix each run length. The RHI checks the total and native BLAS table.
@(private)
Tlas_Member :: struct {first, custom, source, mask_flags: u32}

@(private)
tlas_member_same :: #force_inline proc "contextless" (previous: []Tlas_Member, i: int,
                                                      key: Tlas_Member) -> bool {
	if i >= len(previous) {return false}
	if previous[i] == key {return true}
	previous[i] = key
	return false
}

@(private)
tlas_batch_member :: proc(r: ^Renderer, hw: Batch_Hw, at: u32) -> Tlas_Member {
	s := &r.scene
	desc := &s.batch.records[hw.record].desc
	mesh := &s.meshes[desc.mesh]
	blas := mesh.rays[ray_cut_always(mesh^)].blas
	if desc.pose != 0 {
		if p := pose_get(s, desc.pose); p != nil && p.blas != 0 {blas = p.blas}
	}
	return {at, u32(len(s.instances)) + hw.slot, rhi.accel_id(r.device, blas),
	        tlas_mask_flags(hw.mask, hw.tested, mesh.tested)}
}

// The neutral TLAS buffer survives native builds. Keep one dispatch covering
// the changed batches, including any whose starts shifted after a resize.
// A failed build clears tlas_members, forcing a full write on the next try.
@(private)
tlas_batch_changes :: proc(r: ^Renderer, same_count: bool) -> (
	start: int, params: Tlas_Batches_Params, same: bool,
) {
	s := &r.scene
	scene := len(s.hw_instances)
	retained := same_count && s.batch.hw_buffer == s.tlas_instance_buffer
	at := u32(scene)
	same = true
	for &hw, k in s.batch.hw {
		key := tlas_batch_member(r, hw, at)
		match := tlas_member_same(s.tlas_members[:], scene + k, key)
		same &&= match
		if !retained || hw.dirty || !match {
			if params.jobs == 0 {start, params.first = k, at}
			params.jobs = u32(k - start + 1)
			params.total = at + hw.count - params.first
			hw.dirty = false
		}
		at += hw.count
	}
	return
}

// The instances of the native TLAS in its buffer: those of the scene, each
// with the BLAS of the cut its rays trace, from the CPU; then those of the
// batches drawn that rays meet, written on the GPU from their places in the
// pool. How many (-1 on failure) and whether the ordered members match.
@(private)
tlas_instances_record :: proc(r: ^Renderer, cmd: ^rhi.Command_List) -> (int, bool) {
	s := &r.scene
	d := r.device
	scene := len(s.hw_instances)
	total := scene + s.batch.hw_count
	if total > int(s.tlas_capacity) || s.tlas_instance_buffer == 0 {return -1, false}
	n := scene + len(s.batch.hw)
	same_count := len(s.tlas_members) == n
	if !same_count && resize(&s.tlas_members, n) != nil {clear(&s.tlas_members)}
	same := same_count
	members := s.tlas_members[:]
	for &h, i in s.hw_instances {
		blas: rhi.Accel
		if instance_absent(s.instances[i]) {
			// Without a BLAS it is inactive.
		} else if i < len(s.instance_pose) && s.instance_pose[i] != 0 {
			if p := pose_get(s, s.instance_pose[i]); p != nil {blas = p.blas}
		} else {
			mesh := s.instances[i].meta.x
			rays := &s.meshes[mesh & INSTANCE_MESH_MASK].rays
			blas = rays[mesh >> INSTANCE_RAY_SHIFT & 3].blas
			if blas == 0 {blas = rays[ray_cut_always(s.meshes[mesh & INSTANCE_MESH_MASK])].blas}
		}
		built: bool
		h.blas, built = rhi.accel_id(d, blas)
		// The instance still names the same mesh when only its ray cut changes.
		// Upload the new BLAS id, but rebuild only if its activity or mesh changes.
		source := s.instances[i].meta.x & INSTANCE_MESH_MASK if built else GPU_NONE
		same = tlas_member_same(members, i, {GPU_NONE, h.custom_index, source, h.mask_flags}) && same
	}
	if !upload_transient(r, cmd, s.hw_instances[:], s.tlas_instance_buffer) {return -1, false}
	if len(s.batch.hw) == 0 {return scene, same}
	start, params, batches_same := tlas_batch_changes(r, same_count)
	same &&= batches_same
	if params.jobs == 0 {return total, same}
	jobs := rhi.frame_alloc(d, u64(params.jobs) * size_of(Gpu_Tlas_Batch), 16)
	if jobs.ptr == nil {return -1, false}
	rows := ([^]Gpu_Tlas_Batch)(jobs.ptr)[:params.jobs]
	at := params.first
	for hw, k in s.batch.hw[start:][:params.jobs] {
		record := &s.batch.records[hw.record]
		offset := batch_offset(r, record)
		key := members[scene + start + k] if len(members) == n else tlas_batch_member(r, hw, at)
		rows[k] = Gpu_Tlas_Batch{
			words = record.words, first = key.first, custom = key.custom,
			blas = key.source, mask_flags = key.mask_flags,
			anchor = {offset.x, offset.y, offset.z, 0},
			basis = batch_basis_rows(&record.desc),
		}
		at += hw.count
	}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Tlas_Batches])
	rhi.cmd_bind_transient(cmd, SLOT_PASS0, jobs)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.tlas_instance_buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_INDICES, s.index_buffer)
	set_params(cmd, &params)
	batch_groups := groups(params.total, 64)
	rhi.cmd_dispatch(cmd, min(batch_groups, rhi.TLAS_DISPATCH_X), (batch_groups + rhi.TLAS_DISPATCH_X - 1) / rhi.TLAS_DISPATCH_X)
	s.batch.hw_buffer = s.tlas_instance_buffer
	return total, same
}

// What a batch is, as whoever goes through the batches reads it.
Batch_Info :: struct {
	handle: Batch_Handle,
	world:  u64,
	desc:   Batch_Desc,
	count:  int,
}

// The batch of a record, to go through every one from 0 to batch_records:
// false for a record that holds none.
batch_info :: proc(r: ^Renderer, index: int) -> (info: Batch_Info, ok: bool) {
	records := r.scene.batch.records[:]
	if index < 0 || index >= len(records) || !records[index].used || records[index].staged {return}
	record := &records[index]
	return {handle = Batch_Handle(u64(record.generation) << 32 | u64(index + 1)), world = record.world, desc = record.desc, count = int(record.count)}, true
}

batch_records :: proc(r: ^Renderer) -> int {return len(r.scene.batch.records)}

// Raised when a batch comes, goes or is set again, or every one is forgotten.
batches_revision :: proc(r: ^Renderer) -> u64 {return r.scene.batch.revision}

// The instance of a batch of a world that a ray meets first, within
// max_distance, on the triangles of the first level of its mesh, at rest:
// what the picker of an editor asks. The batch box, then the box of each
// instance, keep the triangles of most of them out. A batch of Rays_Only,
// which no view draws, and one the GPU fills, whose instances the CPU does
// not know, are not met.
Batch_Hit :: struct {
	handle:    Batch_Handle,
	instance:  int,
	distance:  f32,
	normal:    Vec3, // in the world, against the ray
	object_id: u64,
}

batch_ray :: proc(r: ^Renderer, world: u64, origin, direction: Vec3, max_distance: f32) -> (hit: Batch_Hit, found: bool) {
	s := &r.scene
	d := linalg.normalize0(direction)
	if d == {} {return}
	inverse := Vec3{1 / d.x, 1 / d.y, 1 / d.z}
	nearest := max_distance
	for &record, index in s.batch.records {
		if !record.used || record.staged || record.gone || record.filled || record.world != world || record.count == 0 || record.desc.stands_in || .Rays_Only in record.desc.flags {continue}
		if int(record.desc.mesh) >= len(s.meshes) || s.meshes[record.desc.mesh].vertex_count == 0 || mesh_pending(s, u32(record.desc.mesh)) {continue}
		origin := origin_point(origin, record.anchor)
		if t, crossed := mm.ray_aabb_fast(origin, inverse, {record.bounds_min, record.bounds_max}, nearest); !crossed || t > nearest {continue}
		mesh := s.meshes[record.desc.mesh]
		for k in 0 ..< record.count {
			instance := batch_instance_at(s, &record, k)
			if record.desc.basis == {} && batch_instance_hidden(instance) {continue}
			rows := batch_rows(&record.desc, instance)
			low, high := rows_bounds(rows, mesh.bounds_min, mesh.bounds_max)
			if t, crossed := mm.ray_aabb_fast(origin, inverse, {low, high}, nearest); !crossed || t > nearest {continue}
			m := Mat4{rows[0].x, rows[0].y, rows[0].z, rows[0].w, rows[1].x, rows[1].y, rows[1].z, rows[1].w, rows[2].x, rows[2].y, rows[2].z, rows[2].w, 0, 0, 0, 1}
			to_local := linalg.inverse(m)
			local := mm.Ray{(to_local * Vec4{origin.x, origin.y, origin.z, 1}).xyz, (to_local * Vec4{d.x, d.y, d.z, 0}).xyz}
			p := record_pooled(s, mesh)
			_, level0 := record_level(s, mesh, 0)
			for ordinal in 0 ..< level0 {
				g, cluster, resident := pooled_cluster(p, ordinal)
				if !resident {continue}
				for triangle in 0 ..< asset.cluster_triangle_count(cluster) {
					a, b, c := cluster_triangle_positions(g, cluster, triangle)
					// t along the local ray is the distance in the world: its direction is the world's, unscaled.
					t, _, crossed := mm.ray_triangle(local, {a, b, c})
					if !crossed || t >= nearest || t < 0 {continue}
					nearest, found = t, true
					face := linalg.cross(b - a, c - a)
					n := linalg.normalize0((linalg.transpose(to_local) * Vec4{face.x, face.y, face.z, 0}).xyz)
					if linalg.dot(n, d) > 0 {n = -n}
					hit = {handle = Batch_Handle(u64(record.generation) << 32 | u64(index + 1)), instance = int(k), distance = t, normal = n, object_id = record.desc.object_id}
				}
			}
		}
	}
	return
}
