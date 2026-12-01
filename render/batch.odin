package mirai_render

import "core:fmt"
import "mirai:asset"
import "core:math/linalg"
import "mirai:rhi"
import mm "mirai:std/math"
import "mirai:render/abi"
import "mirai:std/base"

// Instance batches: many instances of one mesh with its materials, drawn by
// the same cull as the instances of the scene, without a row of the instance
// table for each one.
//
// A batch keeps its instances in the pool of words of the scene, BATCH_WORDS
// words each. The batches of the world shown are drawn: each has a row of the
// instance table after the instances and BATCH_GROUP instance slots per group
// of its instances, which the group table in the pool names (scene.slang), and
// the items of the cull that draw it (cull.odin).
//
// A batch the GPU fills (batch_reserve) holds room for its instances and a
// count before them in the pool, which no CPU writes: each view zeroes the
// count before its Instances stage, where an extension writes the instances
// the view draws (pass_batch_target), and the cull reads how many it wrote
// (batch_count of scene.slang).

BATCH_GROUP :: abi.BATCH_GROUP
BATCH_WORDS :: abi.BATCH_WORDS
// Instance indices, of the scene and of the slots of batches.
BATCH_INDICES_MAX :: 1 << 24

// A batch: the index of its record + 1 in the low half, its generation in the high one.
Batch_Handle :: distinct u64

Batch_Flag :: enum u8 {
	Casts_Shadow, // the maps of the shadows draw its instances
}
Batch_Flags :: bit_set[Batch_Flag;u8]

Batch_Desc :: struct {
	mesh:           Mesh_Handle,
	material:       Material_Handle, // replaces the materials of the mesh's vertices; 0 keeps them
	slot_materials: [32]u32,         // row+1 per source slot; zero inherits
	tint:           Vec3,            // multiplies the base color
	layers:         u32,             // the layers its instances are in; 0: the first one alone
	flags:          Batch_Flags,
	fade_distance:  f32,  // metres from the eye where its instances start to fade out
	cull_distance:  f32,  // metres from the eye where they are gone; 0: never
	vertex:         Vec4, // the four numbers the vertex hook of the shaders reads of it (wind)
	reach:          f32,  // metres the vertex hook moves a point of an instance at most: the boxes the views cull its instances by grow by it
	// Metres in the space of its mesh the vertex hook moves a point of an
	// instance at most from where it is at rest, while its wind blows (batches_wind).
	sway:           f32,
	wind:           u32,  // of one of the hook that sways, the wind it sways in
	object_id:      u64,  // what its instances give as object id

	// The rotation and scale every instance takes in place of its own, as
	// given, not packed: a batch of one drawn exactly where a transform of the
	// world says. Zero: each instance its own.
	basis:          matrix[3, 3]f32,
}

// An instance of a batch as the GPU reads it, 24 bytes: where it is, its
// rotation (quat_pack of std/math, 10 bits a component, under 0.3 degrees)
// and its scale along its own x, y and z, half floats. A position of the
// world in f32, as every transform of the renderer; the pool keeps it
// relative to the anchor of its batch.
Batch_Instance :: struct {
	position: Vec3,
	rotation: u32,
	scale:    [4]u16, // x, y and z; the fourth is 0
}
#assert(size_of(Batch_Instance) == BATCH_WORDS * 4)

batch_instance :: proc "contextless" (position: Vec3, rotation: mm.Quat, scale: Vec3) -> Batch_Instance {
	return {position = position, rotation = u32(mm.quat_pack(rotation, 10)), scale = {mm.half_pack(scale.x), mm.half_pack(scale.y), mm.half_pack(scale.z), 0}}
}

// The rotation and the scale an instance holds, as the GPU reads them.
batch_instance_unpack :: proc "contextless" (b: Batch_Instance) -> (rotation: mm.Quat, scale: Vec3) {
	return mm.quat_unpack(u64(b.rotation), 10), {mm.half_unpack(b.scale[0]), mm.half_unpack(b.scale[1]), mm.half_unpack(b.scale[2])}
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
	words := s.values.rows[record.words + k * BATCH_WORDS:][:BATCH_WORDS]
	return {words[0], words[1], words[2], words[3], words[4], words[5]}
}

@(private)
Batch_Record :: struct {
	generation:             u32,
	used:                   bool,
	gone:                   bool, // its mesh was removed: nothing is drawn until the next batch_set
	world:                  u64,
	desc:                   Batch_Desc,
	count:                  u32,
	words:                  u32, // its instances in the pool of words, BATCH_WORDS each
	colors:                 u32, // with colored, a word of each of its instances in the pool of words (batch_color)
	colored:                bool,
	// The place of the world, a multiple of ORIGIN_STEP near its instances,
	// that their positions in the pool and its box are relative to: a jump of the origin moves its row alone (batch_offset).
	anchor:                 Vec3,
	bounds_min, bounds_max: Vec3,
	reach:                  f32, // half the diagonal of the box of its largest instance
	scale:                  f32, // the largest scale of its instances
	drawn:                  i32,  // its row among those drawn; -1 when it is not drawn
	slot, groups:           u32,  // while drawn: its first instance slot and its groups of BATCH_GROUP slots
	items:                  Pool_Range, // while drawn: of the cull
	counted:                u32, // its entry in Batch_State.counts, plus one; 0: none
	queued:                 bool, // in Batch_State.queue
	filled:                 bool, // the GPU fills it (batch_reserve): count is its room, and the word before words its count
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
	groups:          Pool_Range,                 // the group table in the pool of words, a word each group of slots, with room to grow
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
	counts:          [dynamic]u32,               // the words of the counts of the batches drawn the GPU fills, which each view zeroes
	counted:         [dynamic]u32,               // the record of each
}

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
	b.winds = make([dynamic]f32, a)
	b.counts = make([dynamic]u32, a)
	b.counted = make([dynamic]u32, a)
}

@(private)
batches_destroy :: proc(r: ^Renderer) {
	b := &r.scene.batch
	delete(b.records);delete(b.free);delete(b.queue);delete(b.dirty);delete(b.slots_free);delete(b.drawn);delete(b.rows);delete(b.boxes)
	delete(b.winds);delete(b.counts);delete(b.counted)
	b^ = {}
}

@(private)
batch_index :: proc "contextless" (s: ^Scene_State, handle: Batch_Handle) -> (index: int, ok: bool) {
	index = int(u64(handle) & 0xffffffff) - 1
	if index < 0 || index >= len(s.batch.records) {return}
	record := &s.batch.records[index]
	return index, record.used && record.generation == u32(u64(handle) >> 32)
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

// Where the anchor of a batch is from the origin: what takes its instances
// and box to the places the renderer keeps. Exact: both are
// multiples of ORIGIN_STEP.
@(private)
batch_offset :: #force_inline proc "contextless" (r: ^Renderer, record: ^Batch_Record) -> Vec3 {return record.anchor - r.origin}

// The words of the pool a batch holds: its instances, and of one the GPU fills its count.
@(private)
batch_pool_words :: #force_inline proc "contextless" (record: ^Batch_Record) -> u32 {
	return record.count * BATCH_WORDS + (1 if record.filled else 0)
}

@(private)
batch_release :: proc(s: ^Scene_State, record: ^Batch_Record) {
	if record.count > 0 {table_release(&s.values, record.words - (1 if record.filled else 0), batch_pool_words(record))}
	if record.count > 0 && record.colored {table_release(&s.values, record.colors, record.count)}
	record.count, record.colored, record.filled = 0, false, false
}

@(private = "file")
finite :: #force_inline proc "contextless" (v: f32) -> bool {return v - v == 0}

// What is wrong with the description of a batch and how to fix it, said by
// the procedure `by`; "" for none.
@(private)
batch_desc_problem :: proc(s: ^Scene_State, desc: Batch_Desc, by: string) -> string {
	if int(desc.mesh) >= len(s.meshes) || !s.meshes[desc.mesh].live {
		return fmt.tprintf("%s: the mesh is not one of the renderer; give it a handle that mesh_add or the assets returned", by)
	}
	if !finite(desc.fade_distance) || !finite(desc.cull_distance) || desc.fade_distance < 0 || desc.cull_distance < 0 {
		return fmt.tprintf("%s: a fade or cull distance is negative or not finite; give 0 or more metres (a cull distance of 0 never culls)", by)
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
// each instance shows of its own (batch_color), in their order. The instances
// go to the pool of words of the scene with the next frame; set to what it
// holds, nothing changes. On an error, which says what is wrong and how to
// fix it, nothing changes.
batch_set :: proc(r: ^Renderer, handle: Batch_Handle, world: u64, desc: Batch_Desc, instances: []Batch_Instance, colors: []u32 = nil) -> (Batch_Handle, string) {
	s := &r.scene
	b := &s.batch
	index := -1
	if handle != 0 {
		found, ok := batch_index(s, handle)
		if !ok {return handle, "batch_set: the handle names no batch of the renderer; pass 0 for a new batch"}
		index = found
	}
	if problem := batch_desc_problem(s, desc, "batch_set"); problem != "" {return handle, problem}
	if len(colors) != 0 && len(colors) != len(instances) {
		return handle, fmt.tprintf("batch_set: %d colors for %d instances; give one for each instance, or none", len(colors), len(instances))
	}
	if len(instances) > BATCH_INDICES_MAX {
		return handle, fmt.tprintf("batch_set: %d instances, more than the %d a batch holds; split them in several batches", len(instances), BATCH_INDICES_MAX)
	}
	for instance, i in instances {
		_, scale := batch_instance_unpack(instance)
		if !finite(instance.position.x) || !finite(instance.position.y) || !finite(instance.position.z) {
			return handle, fmt.tprintf("batch_set: instance %d has a position that is not finite", i)
		}
		if !(scale.x > 0) || !(scale.y > 0) || !(scale.z > 0) || !finite(scale.x) || !finite(scale.y) || !finite(scale.z) {
			return handle, fmt.tprintf("batch_set: instance %d has a scale of %v; give scales above 0 and below 65504", i, scale)
		}
	}
	// One that holds them already changes nothing.
	if index >= 0 && batch_holds(s, &b.records[index], world, desc, instances, colors) {return handle, ""}
	// A batch it replaces keeps its words while they hold the new ones; else it gives them back only after.
	needed := u32(len(instances) * BATCH_WORDS)
	kept := index >= 0 && !b.records[index].filled && needed > 0 && needed <= b.records[index].count * BATCH_WORDS
	words, words_ok := u32(0), true
	if kept {words = b.records[index].words} else {words, words_ok = table_take(&s.values, needed)}
	tints, tints_ok := table_take(&s.values, u32(len(colors)))
	if !words_ok || !tints_ok {
		if words_ok && !kept {table_release(&s.values, words, needed)}
		return handle, fmt.tprintf("batch_set: out of memory for %d instances", len(instances))
	}
	mesh := s.meshes[desc.mesh]
	if index < 0 {
		if len(b.free) > 0 {index = int(pop(&b.free))} else {
			append(&b.records, Batch_Record{drawn = -1})
			index = len(b.records) - 1
		}
	} else {
		old := &b.records[index]
		if kept {
			if old.colored {table_release(&s.values, old.colors, old.count)}
			table_release(&s.values, words + needed, old.count * BATCH_WORDS - needed)
			old.count, old.colored = 0, false
		}
		batch_release(s, old)
	}
	record := &b.records[index]
	record.desc = desc
	record.used, record.gone, record.world, record.count = true, false, world, u32(len(instances))
	record.colored = len(colors) > 0
	record.bounds_min, record.bounds_max, record.reach, record.scale = {}, {}, 0, 0
	record.anchor = batch_anchor(instances)
	low, high := Vec3{1e30, 1e30, 1e30}, Vec3{-1e30, -1e30, -1e30}
	for given, k in instances {
		instance := given
		instance.position = origin_point(given.position, record.anchor)
		rows := batch_rows(&record.desc, instance)
		a, z := rows_bounds(rows, mesh.bounds_min, mesh.bounds_max)
		low, high = linalg.min(low, a), linalg.max(high, z)
		reach := linalg.length(z - a) * 0.5
		record.reach = max(record.reach, reach)
		scale := Vec3{linalg.length(Vec3{rows[0].x, rows[1].x, rows[2].x}), linalg.length(Vec3{rows[0].y, rows[1].y, rows[2].y}), linalg.length(Vec3{rows[0].z, rows[1].z, rows[2].z})}
		record.scale = max(record.scale, scale.x, scale.y, scale.z)
		packed := transmute([BATCH_WORDS]u32)instance
		copy(s.values.rows[int(words) + k * BATCH_WORDS:], packed[:])
	}
	record.words, record.colors = words, tints
	if len(instances) > 0 {
		record.bounds_min, record.bounds_max = low, high
		table_touch(&s.values, words, needed)
	}
	if record.colored {
		copy(s.values.rows[tints:], colors)
		table_touch(&s.values, tints, u32(len(colors)))
	}
	batch_queue(b, index)
	b.revision += 1
	return Batch_Handle(u64(record.generation) << 32 | u64(index + 1)), ""
}

// The anchor of instances: the multiple of ORIGIN_STEP nearest the middle of their positions.
@(private)
batch_anchor :: proc "contextless" (instances: []Batch_Instance) -> Vec3 {
	if len(instances) == 0 {return {}}
	low, high := Vec3{max(f32), max(f32), max(f32)}, Vec3{min(f32), min(f32), min(f32)}
	for given in instances {low, high = linalg.min(low, given.position), linalg.max(high, given.position)}
	return origin_snap(low * 0.5 + high * 0.5)
}

// Whether a batch holds, in world, desc and instances with colors, as batch_set keeps them.
@(private)
batch_holds :: proc(s: ^Scene_State, record: ^Batch_Record, world: u64, desc: Batch_Desc, instances: []Batch_Instance, colors: []u32) -> bool {
	if record.gone || record.filled || record.world != world || record.desc != desc || int(record.count) != len(instances) || record.colored != (len(colors) > 0) {return false}
	anchor := batch_anchor(instances)
	if anchor != record.anchor {return false}
	for given, k in instances {
		instance := given
		instance.position = origin_point(given.position, anchor)
		if transmute([BATCH_WORDS]u32)instance != batch_words(s, record, u32(k)) {return false}
	}
	for color, k in colors {if s.values.rows[record.colors + u32(k)] != color {return false}}
	return true
}

// Gives a batch the GPU fills its mesh, its materials, how it is drawn, room
// for capacity instances and the box of the world every instance it is given
// stays in, as drawn: a new batch for handle 0, or the batch handle names,
// which keeps it. Each view draws the instances an extension writes into it
// in its Instances stage (pass_batch_target), none when nothing writes them,
// at most capacity; no shadow map draws them. A load transaction
// when the room changes: one of the same capacity changes only its box and
// description, without memory, and with those as they are, nothing. On an error, which says what is wrong and how
// to fix it, nothing changes.
batch_reserve :: proc(r: ^Renderer, handle: Batch_Handle, world: u64, desc: Batch_Desc, capacity: u32, low, high: Vec3) -> (Batch_Handle, string) {
	s := &r.scene
	b := &s.batch
	index := -1
	if handle != 0 {
		found, ok := batch_index(s, handle)
		if !ok {return handle, "batch_reserve: the handle names no batch of the renderer; pass 0 for a new batch"}
		index = found
	}
	if problem := batch_desc_problem(s, desc, "batch_reserve"); problem != "" {return handle, problem}
	if desc.flags != {} {
		return handle, "batch_reserve: no shadow map draws the instances of a batch the GPU fills; give it no Batch_Flags, or give its instances on the CPU with batch_set"
	}
	if capacity == 0 || capacity > BATCH_INDICES_MAX {
		return handle, fmt.tprintf("batch_reserve: room for %d instances; give between 1 and %d, or several batches", capacity, BATCH_INDICES_MAX)
	}
	if !finite(low.x) || !finite(low.y) || !finite(low.z) || !finite(high.x) || !finite(high.y) || !finite(high.z) || low.x > high.x || low.y > high.y || low.z > high.z {
		return handle, "batch_reserve: the box is not finite, or its low corner is above its high one; give the box of the world its instances stay in"
	}
	kept := index >= 0 && b.records[index].filled && b.records[index].count == capacity
	// One that holds that room, box and description already changes nothing.
	if kept {
		record := &b.records[index]
		anchor := origin_snap(low * 0.5 + high * 0.5)
		if !record.gone && record.world == world && record.desc == desc && record.anchor == anchor && record.bounds_min == origin_point(low, anchor) && record.bounds_max == origin_point(high, anchor) {return handle, ""}
	}
	// Its count, then its instances: words no CPU writes, which each view
	// zeroes and fills. A batch it replaces gives its words back only after.
	first: u32
	if !kept {
		taken: bool
		if first, taken = table_take(&s.values, capacity * BATCH_WORDS + 1); !taken {return handle, "batch_reserve: out of memory for the room of its instances"}
	}
	if index < 0 {
		if len(b.free) > 0 {index = int(pop(&b.free))} else {
			append(&b.records, Batch_Record{drawn = -1})
			index = len(b.records) - 1
		}
	} else if !kept {
		batch_release(s, &b.records[index])
	}
	record := &b.records[index]
	record.desc = desc
	record.used, record.gone, record.world = true, false, world
	record.anchor = origin_snap(low * 0.5 + high * 0.5)
	record.bounds_min, record.bounds_max = origin_point(low, record.anchor), origin_point(high, record.anchor)
	record.reach, record.scale, record.colored = linalg.length(high - low) * 0.5, 1, false
	if !kept {
		record.count, record.filled = capacity, true
		record.words = first + 1
	}
	batch_queue(b, index)
	b.revision += 1
	return Batch_Handle(u64(record.generation) << 32 | u64(index + 1)), ""
}

// Says how much of their sway the batches that sway in `wind` take now
// (Batch_Desc.sway): 0, still, to 1, the most; the vertex hook sways them as
// the wind is, and this says to the maps of the shadows how far they sway now.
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

// Takes a batch out of the renderer: its instances leave the pool. False for a handle that names none.
batch_remove :: proc(r: ^Renderer, handle: Batch_Handle) -> bool {
	s := &r.scene
	index, ok := batch_index(s, handle)
	if !ok {return false}
	record := &s.batch.records[index]
	batch_release(s, record)
	if record.drawn >= 0 {batch_unplace(s, record)}
	generation := record.generation + 1
	record^ = {generation = generation, drawn = -1}
	append(&s.batch.free, u32(index))
	s.batch.revision += 1
	return true
}

// The batches of the renderer, and the instances they hold.
batch_count :: proc(r: ^Renderer) -> (batches, instances: int) {
	for record in r.scene.batch.records {
		if !record.used {continue}
		batches += 1
		instances += int(record.count)
	}
	return
}

// Appends the material rows the live batches draw with: their material and,
// row+1, those of their slots.
batches_materials :: proc(r: ^Renderer, out: ^[dynamic]u32) {
	for &record in r.scene.batch.records {
		if !record.used {continue}
		append(out, u32(record.desc.material))
		for row in record.desc.slot_materials {if row > 0 {append(out, row - 1)}}
	}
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
	clear(&b.counts);clear(&b.counted)
	b.groups, b.slots = {}, 0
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
// materials or the meshes change. With each row go its items of the cull.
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
	changed := b.changed || instances
	b.changed = false
	b.built, b.built_instances, b.built_world = true, len(s.instances), r.world_key
	if !changed {return}
	// The rows follow the instances, wherever those end.
	if instances {batch_rows_dirty(b, 0, len(b.rows))}
	if len(b.drawn) == 0 && b.groups.count > 0 {
		table_release(&s.values, b.groups.first, b.groups.count)
		b.groups, b.slots = {}, 0
		clear(&b.slots_free)
	}
	if b.bounds_stale {
		b.bounds_min, b.bounds_max = {1e30, 1e30, 1e30}, {-1e30, -1e30, -1e30}
		for box in b.boxes {b.bounds_min, b.bounds_max = linalg.min(b.bounds_min, box.min), linalg.max(b.bounds_max, box.max)}
		b.bounds_stale = false
	}
	b.tables += 1
	s.entries_stale = true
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
// instances, of a mesh that is there.
@(private)
batch_drawable :: proc(r: ^Renderer, record: ^Batch_Record) -> bool {
	s := &r.scene
	return record.used && !record.gone && record.world == r.world_key && record.count > 0 &&
	       int(record.desc.mesh) < len(s.meshes) && s.meshes[record.desc.mesh].live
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
		first, taken := batch_slots_take(r, groups)
		if !taken {return false}
		record.slot, record.groups, record.drawn = first * BATCH_GROUP, groups, i32(len(b.drawn))
		append(&b.drawn, u32(index))
		append(&b.rows, Gpu_Instance{})
		append(&b.boxes, mm.Aabb{{1e30, 1e30, 1e30}, {-1e30, -1e30, -1e30}})
		batch_groups_write(s, record)
	}
	k := int(record.drawn)
	mesh := s.meshes[record.desc.mesh]
	desc := &record.desc
	material := u32(desc.material) if desc.material != 0 && int(desc.material) < len(s.materials) else GPU_NONE
	// Its tint and the rows of its slots, in the pool as those of an instance: without room for them it keeps what it had.
	own := Instance_Own{tint = desc.tint}
	copy(own.slots[:], desc.slot_materials[:min(int(mesh.slot_count), len(desc.slot_materials))])
	instance_own_give(r, &b.rows[k], own, nil)
	held := b.rows[k].material_values
	a := instance_alpha(s, mesh, material, held)
	layers := desc.layers & LAYERS_ALL if desc.layers & LAYERS_ALL != 0 else 1
	flags := layers << INSTANCE_LAYERS_SHIFT | alpha_flags({tested = a.tested, apart = a.apart})
	offset := batch_offset(r, record)
	low, high := record.bounds_min + offset, record.bounds_max + offset
	b.rows[k] = Gpu_Instance{
		world = {
			{bits(record.words), bits(record.count), bits(record.slot), 0},
			{0, desc.fade_distance, desc.cull_distance, desc.sway},
			{},
		},
		world_inv = {desc.vertex, {offset.x, offset.y, offset.z, desc.reach}, {bits(record.colors + 1 if record.colored else 0), batch_swayed(b, record), bits(record.words if record.filled else 0), linalg.length(mesh.bounds_max - mesh.bounds_min) * record.scale}},
		prev_world = batch_basis_rows(desc),
		meta = {u32(desc.mesh) | (0 if .Casts_Shadow in desc.flags else INSTANCE_UNSHADOWED), material, u32(desc.object_id), flags},
		bounds_min = low,
		bounds_max = {high.x, high.y, high.z, 0},
		material_values = held,
	}
	// A box that holds the one it had leaves no side of the box of all.
	if had := b.boxes[k]; linalg.min(low, had.min) != low || linalg.max(high, had.max) != high {batch_bounds_leave(b, had)}
	b.boxes[k] = {low, high}
	if !b.bounds_stale {b.bounds_min, b.bounds_max = linalg.min(b.bounds_min, low), linalg.max(b.bounds_max, high)}
	batch_count_listed(b, u32(index))
	batch_items_write(r, record, material, held)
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
	batch_slots_release(b, record.slot / BATCH_GROUP, record.groups)
	batch_bounds_leave(b, b.boxes[k])
	record.drawn, record.groups = -1, 0
	batch_count_listed(b, index)
	items_release(s, &record.items)
	instance_material_values_release(s, &b.rows[k])
	if k != last {
		// One store per value until odin-lang/Odin#7937 (see ODIN_WORKAROUNDS).
		b.drawn[k] = b.drawn[last]
		b.rows[k] = b.rows[last]
		b.boxes[k] = b.boxes[last]
		moved := &b.records[b.drawn[k]]
		moved.drawn = i32(k)
		batch_groups_write(s, moved)
		batch_row_dirty(b, k)
	}
	pop(&b.drawn);pop(&b.rows);pop(&b.boxes)
	b.changed = true
}

// The entry of a batch the GPU fills in the list of the counts each view
// zeroes: given while it is drawn, else taken out, the last one taking its place.
@(private)
batch_count_listed :: proc(b: ^Batch_State, index: u32) {
	record := &b.records[index]
	wanted := record.drawn >= 0 && record.filled
	switch {
	case wanted && record.counted > 0: b.counts[record.counted - 1] = record.words - 1
	case wanted:
		append(&b.counts, record.words - 1)
		append(&b.counted, index)
		record.counted = u32(len(b.counts))
	case record.counted > 0:
		at, last := record.counted - 1, len(b.counts) - 1
		b.counts[at], b.counted[at] = b.counts[last], b.counted[last]
		b.records[b.counted[at]].counted = at + 1
		pop(&b.counts)
		pop(&b.counted)
		record.counted = 0
	}
}

// The items of the cull that draw a batch, one for each slot of each chain of
// its mesh that is not drawn apart.
@(private)
batch_items_write :: proc(r: ^Renderer, record: ^Batch_Record, material, values: u32) {
	s := &r.scene
	items_release(s, &record.items)
	turned := record.desc.basis != {} && linalg.determinant(record.desc.basis) < 0
	record.items = items_make(r, {
		mesh = u32(record.desc.mesh), material = material, values = values, base = record.slot, count = record.count, turned = turned,
		flags = abi.ITEM_BATCH | (abi.ITEM_SHADOW if .Casts_Shadow in record.desc.flags else 0),
	})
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
	for &word in s.values.rows[first:][:record.groups] {word = u32(record.drawn)}
	table_touch(&s.values, first, record.groups)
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
		at, taken := table_take(&s.values, room)
		if !taken {return}
		if b.groups.count > 0 {
			copy(s.values.rows[at:][:b.groups.count], s.values.rows[b.groups.first:][:b.groups.count])
			table_release(&s.values, b.groups.first, b.groups.count)
		}
		b.groups = {at, room}
		table_touch(&s.values, b.groups.first, b.groups.count)
	}
	b.slots = end * BATCH_GROUP
	return first, true
}

// Gives groups of slots back; those at the end end the slots there.
@(private)
batch_slots_release :: proc(b: ^Batch_State, first, groups: u32) {
	range_add(&b.slots_free, {first, groups})
	for range, i in b.slots_free {
		if range.first + range.count != b.slots / BATCH_GROUP {continue}
		b.slots = range.first * BATCH_GROUP
		unordered_remove(&b.slots_free, i)
		return
	}
}

// The rows from low to before high go to the GPU with the next frame.
@(private)
batch_rows_dirty :: proc(b: ^Batch_State, low, high: int) {range_add(&b.dirty, {u32(low), u32(high - low)})}

@(private)
batch_row_dirty :: proc(b: ^Batch_State, k: int) {range_add(&b.dirty, {u32(k), 1})}

// The box of what the frame draws, relative to the origin: its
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
// What a batch is, as whoever goes through the batches reads it.
Batch_Info :: struct {
	handle:    Batch_Handle,
	world:     u64,
	object_id: u64,
	mesh:      Mesh_Handle,
	count:     int,
}

// The batch of a record, to go through every one from 0 to batch_records:
// false for a record that holds none.
batch_info :: proc(r: ^Renderer, index: int) -> (info: Batch_Info, ok: bool) {
	records := r.scene.batch.records[:]
	if index < 0 || index >= len(records) || !records[index].used {return}
	record := &records[index]
	return {handle = Batch_Handle(u64(record.generation) << 32 | u64(index + 1)), world = record.world, object_id = record.desc.object_id, mesh = record.desc.mesh, count = int(record.count)}, true
}

batch_records :: proc(r: ^Renderer) -> int {return len(r.scene.batch.records)}

// Raised when a batch comes, goes or is set again, or every one is forgotten.
batches_revision :: proc(r: ^Renderer) -> u64 {return r.scene.batch.revision}

// The instance of a batch of a world that a ray meets first, within
// max_distance, on the triangles of the first level of its mesh, at rest:
// what the picker of an editor asks. The batch box, then the box of each
// instance, keep the triangles of most of them out. One the GPU
// fills, whose instances the CPU does not know, is not met.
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
		if !record.used || record.gone || record.filled || record.world != world || record.count == 0 {continue}
		if int(record.desc.mesh) >= len(s.meshes) || !s.meshes[record.desc.mesh].live {continue}
		origin := origin_point(origin, record.anchor)
		if t, crossed := mm.ray_aabb_fast(origin, inverse, {record.bounds_min, record.bounds_max}, nearest); !crossed || t > nearest {continue}
		mesh := s.meshes[record.desc.mesh]
		for k in 0 ..< record.count {
			rows := batch_rows(&record.desc, batch_instance_at(s, &record, k))
			low, high := rows_bounds(rows, mesh.bounds_min, mesh.bounds_max)
			if t, crossed := mm.ray_aabb_fast(origin, inverse, {low, high}, nearest); !crossed || t > nearest {continue}
			m := Mat4{rows[0].x, rows[0].y, rows[0].z, rows[0].w, rows[1].x, rows[1].y, rows[1].z, rows[1].w, rows[2].x, rows[2].y, rows[2].z, rows[2].w, 0, 0, 0, 1}
			t, _, n, met := mesh_ray(r, record.desc.mesh, m, origin, d, nearest)
			if !met {continue}
			nearest, found = t, true
			hit = {handle = Batch_Handle(u64(record.generation) << 32 | u64(index + 1)), instance = int(k), distance = t, normal = n, object_id = record.desc.object_id}
		}
	}
	return
}
