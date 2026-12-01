package mirai_render

import "base:intrinsics"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"
import "mirai:std/base"

// The instances of the scene: their rows, what each alone shows and what of
// them goes to the GPU with the next frame.

OVERLAY_CAPACITY :: 4

Overlay_Desc :: struct {id:u32,material:Material_Handle,blend:asset.Overlay_Blend,enabled:bool}

Instance_Overlays :: struct {count:u32,entries:[OVERLAY_CAPACITY]Overlay_Desc}

Instance_Desc :: struct {
	object_id: u64,
	mesh:      Mesh_Handle,
	transform: Mat4,            // object to world, column vectors, relative to anchor
	// The place of the world transform is relative to; zero for one of the
	// world. What a camera carries comes from the place of the camera: f32
	// keeps it to the step of its size, not to that of the place of the world.
	anchor:    Vec3,
	material:  Material_Handle, // replaces the materials of the mesh's vertices; 0 keeps them
	tint:      Vec3,            // multiplies the base color
	emission:  Vec3,            // added to the emission of the material
	material_values: Instance_Material_Values, // over the rows of its materials, where it shows them
	hidden:    bool,
	highlight: u8,              // outline level: 0 none, then the editor's and the game's (HIGHLIGHT_LEVELS)
	copy_owner, copy_variant: u64, // distinguishes rendered copies; zero identifies the original
	replace_source: bool, // a visual frame instance hides the world mesh with the same object_id
	slot_materials: [32]u32, // row+1 per source slot; zero inherits global/model
	overlays: Instance_Overlays, // layers over its own surface, drawn as decals of it
	uniform_color: bool,       // use tint without the mesh's vertex colors
	outline_only: bool,        // with a highlight: only its outline is drawn, as of something that is not there
	layers: u32,               // the layers it is in (16 of them), which a view draws or not; 0: the first one alone
	owner: u8,                 // 1 + the local slot whose body it is: a view of that slot that hides its body fades it out; 0: none
	viewmodel: bool,           // with an owner: of its viewmodel, which the view of that slot alone draws (viewmodel.odin)
	shadowless: bool,          // it casts no shadow

}

// Rendered copies retain the source object id without sharing its motion history.
Instance_Key :: struct {object, owner, variant: u64}

@(private)
rows_3x4 :: proc "contextless" (m: Mat4) -> [3]Vec4 {
	return {{m[0, 0], m[0, 1], m[0, 2], m[0, 3]}, {m[1, 0], m[1, 1], m[1, 2], m[1, 3]}, {m[2, 0], m[2, 1], m[2, 2], m[2, 3]}}
}

@(private)
transform_bounds :: proc "contextless" (m: Mat4, bmin, bmax: Vec3) -> (Vec3, Vec3) {
	center := (bmin + bmax) * 0.5
	extent := (bmax - bmin) * 0.5
	world_center := Vec3{
		m[0, 0] * center.x + m[0, 1] * center.y + m[0, 2] * center.z + m[0, 3],
		m[1, 0] * center.x + m[1, 1] * center.y + m[1, 2] * center.z + m[1, 3],
		m[2, 0] * center.x + m[2, 1] * center.y + m[2, 2] * center.z + m[2, 3],
	}
	world_extent := Vec3{
		abs(m[0, 0]) * extent.x + abs(m[0, 1]) * extent.y + abs(m[0, 2]) * extent.z,
		abs(m[1, 0]) * extent.x + abs(m[1, 1]) * extent.y + abs(m[1, 2]) * extent.z,
		abs(m[2, 0]) * extent.x + abs(m[2, 1]) * extent.y + abs(m[2, 2]) * extent.z,
	}
	return world_center - world_extent, world_center + world_extent
}

// The inverse of an instance's transform and its box. Without an inverse (a
// zero scale, or a transform that is not finite) the inverse is zero and the
// box finite, and the instance is hidden.
@(private = "file")
instance_placement :: proc "contextless" (m: Mat4, low, high: Vec3) -> (inverse: Mat4, bmin, bmax: Vec3, invertible: bool) {
	finite :: proc "contextless" (v: f32) -> bool {return abs(v) <= max(f32)}
	inverse = linalg.inverse(m)
	bmin, bmax = transform_bounds(m, low, high)
	invertible = true
	for row in 0 ..< 3 {for col in 0 ..< 4 {invertible &&= finite(m[row, col]) && finite(inverse[row, col])}}
	if invertible {return}
	inverse = {}
	for axis in 0 ..< 3 {if !finite(bmin[axis]) || !finite(bmax[axis]) {bmin, bmax = {}, {}}}
	return
}

// The longest axis an instance scales the space of its mesh by.
@(private)
instance_scale :: proc "contextless" (inst: ^Gpu_Instance) -> f32 {
	w := inst.world
	x, y, z := Vec3{w[0].x, w[1].x, w[2].x}, Vec3{w[0].y, w[1].y, w[2].y}, Vec3{w[0].z, w[1].z, w[2].z}
	return max(linalg.length(x), linalg.length(y), linalg.length(z))
}

// Whether a transform turns the winding of triangles around.
@(private)
world_mirrored :: proc "contextless" (w: [3]Vec4) -> bool {return linalg.dot(w[0].xyz, linalg.cross(w[1].xyz, w[2].xyz)) < 0}

// Moves instances of the scene and nothing else: descs are their indices. A
// transform without an inverse hides the instance, and one with it shows it
// again, as scene_update would (INSTANCE_FLAG_COLLAPSED). anchors: what each
// transform is relative to (Instance_Desc.anchor), or none for the world.
// False, with nothing changed, when the lists differ in length or name an
// instance that the scene does not have.
scene_move :: proc(r: ^Renderer, descs: []u32, transforms: []Mat4, anchors: []Vec3 = nil) -> bool {
	s := &r.scene
	if len(descs) != len(transforms) || anchors != nil && len(anchors) != len(descs) {return false}
	for desc in descs {
		if int(desc) >= len(s.instances) {return false}
	}
	for index, at in descs {
		inst := &s.instances[index]
		transform := origin_matrix(transforms[at], r.origin - (anchors[at] if anchors != nil else 0))
		world := rows_3x4(transform)
		if inst.world == world {continue}
		mesh := &s.meshes[inst.meta.x & INSTANCE_MESH_MASK]
		reach := pose_reach(mesh^)
		inverse, bmin, bmax, invertible := instance_placement(transform, mesh.bounds_min - reach, mesh.bounds_max + reach)
		turned := world_mirrored(inst.world) != world_mirrored(world)
		inst.prev_world = inst.world
		inst.world = world
		inst.world_inv = rows_3x4(inverse)
		inst.bounds_min = bmin
		inst.bounds_max = {bmax.x, bmax.y, bmax.z, inst.bounds_max.w}
		if !invertible && inst.meta.w & INSTANCE_FLAG_HIDDEN == 0 {
			inst.meta.w |= INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_COLLAPSED
			s.hidden_count += 1
		} else if invertible {
			instance_uncollapse(s, u32(index))
		}
		// The pipelines that draw it follow the winding of its triangles.
		if turned {instance_items_write(r, u32(index))}
		instance_touch(s, u32(index))
		s.bounds_stale = true
	}
	return true
}

// Shows an instance hidden only because its transform had no inverse
// (INSTANCE_FLAG_COLLAPSED), once it has one. An outline-only one stays hidden.
@(private)
instance_uncollapse :: proc(s: ^Scene_State, index: u32) {
	inst := &s.instances[index]
	if inst.meta.w & INSTANCE_FLAG_COLLAPSED == 0 || inst.world_inv == {} {return}
	inst.meta.w &~= INSTANCE_FLAG_COLLAPSED
	if inst.meta.w & INSTANCE_FLAG_OUTLINE_ONLY == 0 {
		inst.meta.w &~= INSTANCE_FLAG_HIDDEN
		s.hidden_count -= 1
	}
}

// The box of the instances shown, from those of each.
@(private)
bounds_settle :: proc(s: ^Scene_State) {
	if !s.bounds_stale {return}
	s.has_bounds, s.bounds_stale = false, false
	s.bounds_min = {1e30, 1e30, 1e30}
	s.bounds_max = {-1e30, -1e30, -1e30}
	for &inst in s.instances {
		if inst.meta.w & INSTANCE_FLAG_HIDDEN != 0 {continue}
		s.bounds_min, s.bounds_max = linalg.min(s.bounds_min, inst.bounds_min), linalg.max(s.bounds_max, inst.bounds_max.xyz)
		s.has_bounds = true
	}
}

// Gives instances of the scene another tint and emission and, with values,
// other values over the rows of their materials, and nothing else: descs are
// their indices. It touches each instance alone: no row of the material
// table, no texture, no other instance. False, with nothing changed, when the
// lists differ in length or name an instance that the set did not have.
// Values that change how it is traced and drawn class every instance again.
scene_tint :: proc(r: ^Renderer, descs: []u32, tints, emissions: []Vec3, values: []Instance_Material_Values = nil) -> bool {
	s := &r.scene
	if len(descs) != len(tints) || len(descs) != len(emissions) || values != nil && len(descs) != len(values) {return false}
	for desc in descs {
		if int(desc) >= len(s.instances) {return false}
	}
	classify := false
	for index, at in descs {
		inst := &s.instances[index]
		own := instance_own(s, inst.material_values)
		own.tint, own.emission = tints[at], emissions[at]
		given: ^Instance_Material_Values
		mesh := s.meshes[inst.meta.x & INSTANCE_MESH_MASK]
		was: Instance_Alpha
		if values != nil {
			given = &values[at]
			was = instance_alpha(s, mesh, inst.meta.y, inst.material_values)
		}
		changes, _ := instance_own_give(r, inst, own, given)
		if values != nil && instance_alpha(s, mesh, inst.meta.y, inst.material_values) != was {classify = true}
		if changes == {} {continue}
		instance_touch(s, u32(index))
	}
	if classify {instances_classify(s)}
	return true
}

// What an instance alone shows in the pool of words
// (Gpu_Instance.material_values): its header, the rows of its slots and the
// rows it shows otherwise than the table holds them; none for 0.
@(private)
instance_material_values_block :: proc "contextless" (s: ^Scene_State, values: u32) -> []u32 {
	if values == 0 || int(values) + INSTANCE_VALUES_HEADER - 1 > len(s.values.rows) {return nil}
	slots, rows := instance_block_counts(s.values.rows[values - 1])
	size := INSTANCE_VALUES_HEADER + slots + rows * INSTANCE_ROW_WORDS
	if int(values) - 1 + size > len(s.values.rows) {return nil}
	return s.values.rows[values - 1:][:size]
}

// The slots and the rows a block holds, by its first word.
@(private = "file")
instance_block_counts :: #force_inline proc "contextless" (head: u32) -> (slots, rows: int) {
	return int(min(head >> abi.INSTANCE_SLOTS_SHIFT, asset.MESH_MAX_SLOTS)), int(min(head & (1 << abi.INSTANCE_SLOTS_SHIFT - 1), INSTANCE_VALUES_MAX))
}

// The row an instance shows in each slot of its mesh, plus one (0: that of
// its mesh), up to the last slot it gives one: instance_row reads them. In
// the pool: whoever holds them adds nothing to it meanwhile.
@(private)
instance_slots :: proc "contextless" (s: ^Scene_State, values: u32) -> []u32 {
	block := instance_material_values_block(s, values)
	if len(block) == 0 {return nil}
	slots, _ := instance_block_counts(block[0])
	return block[INSTANCE_VALUES_HEADER:][:slots]
}

// Of a block, the rows it shows otherwise than the table holds them, INSTANCE_ROW_WORDS each.
@(private)
instance_block_rows :: proc "contextless" (block: []u32) -> []u32 {
	if len(block) == 0 {return nil}
	slots, _ := instance_block_counts(block[0])
	return block[INSTANCE_VALUES_HEADER + slots:]
}

// The tint, the emission and the rows of the slots an instance alone shows:
// white, none and those of its mesh without a block.
@(private)
instance_own :: proc "contextless" (s: ^Scene_State, values: u32) -> (own: Instance_Own) {
	own.tint = {1, 1, 1}
	block := instance_material_values_block(s, values)
	if len(block) == 0 {return}
	own.tint = (cast(^Vec3)&block[abi.INSTANCE_TINT_WORD])^
	own.emission = (cast(^Vec3)&block[abi.INSTANCE_EMISSION_WORD])^
	copy(own.slots[:], instance_slots(s, values))
	return
}

// The light an instance adds to that of its materials.
@(private)
instance_emission :: proc "contextless" (s: ^Scene_State, values: u32) -> Vec3 {
	block := instance_material_values_block(s, values)
	return (cast(^Vec3)&block[abi.INSTANCE_EMISSION_WORD])^ if len(block) > 0 else {}
}

// The words of a row as an instance shows it, in its block: the values
// shading holds, the blocks of its layers and its parameters; none for a row
// it shows as the table holds it.
@(private)
instance_row_words :: proc "contextless" (s: ^Scene_State, values, row: u32) -> []u32 {
	rows := instance_block_rows(instance_material_values_block(s, values))
	for at := 0; at < len(rows); at += INSTANCE_ROW_WORDS {
		if rows[at] &~ abi.INSTANCE_ROW_SHARED == row {return rows[at + 1:][:INSTANCE_ROW_WORDS - 1]}
	}
	return nil
}

// The values of a row shading holds as an instance shows them, as the
// shaders read them (material_row(row, block)): its own of the row, and the
// fade of a blended one.
@(private)
instance_material :: proc "contextless" (s: ^Scene_State, values, row: u32) -> (m: Gpu_Material) {
	m = s.materials[row].shared
	if shown := instance_row_words(s, values, row); shown != nil {m = (cast(^Gpu_Material)raw_data(shown))^}
	if alpha_apart(m.alpha_mode) {m.opacity *= 1 - instance_values_fade(s, values)}
	return
}

// How much an instance fades out by its values (Instance_Material_Values.fade).
@(private)
instance_values_fade :: proc "contextless" (s: ^Scene_State, values: u32) -> f32 {
	block := instance_material_values_block(s, values)
	return transmute(f32)block[1] if len(block) > 0 else 0
}

// Holds for an instance what `given` differs in from `shown`, the values of
// the row `row` its points show, as the table holds them (gpu_material): up
// to four words of the row from each that differs. What does not fit in
// `held` is left out.
instance_material_values_hold :: proc(r: ^Renderer, held: ^Instance_Material_Values, row: u32, shown, given: Material_Desc) {
	from, to := gpu_material_values(r, shown), gpu_material_values(r, given)
	a, b := (cast([^]u32)&from)[:size_of(from) / 4], (cast([^]u32)&to)[:size_of(to) / 4]
	each: for word := 0; word < len(b); word += 1 {
		if a[word] == b[word] {continue}
		count := min(4, len(b) - word)
		entry := Instance_Material_Value{row = row, word = u32(word) | u32(count) << INSTANCE_VALUE_COUNT_SHIFT}
		copy(entry.words[:], b[word:][:count])
		word += count - 1
		// The slots that show one row give it the same once.
		for other in held.entries[:min(int(held.count), len(held.entries))] {if other == entry {continue each}}
		if int(held.count) < len(held.entries) {
			held.entries[held.count] = entry
			held.count += 1
		}
	}
}

// What an instance is given over its rows as the pool holds it, in `rows`:
// each row it changes whole, as the table holds it now with the words the
// instance gives in place of its own, so that a shader reads the row of an
// instance as it reads one of the table. Nothing for one that gives nothing.
// A row the table changes after is the instance's to be given again.
@(private = "file")
instance_material_values_rows :: proc "contextless" (s: ^Scene_State, given: ^Instance_Material_Values, rows: []u32) -> []u32 {
	size := 0
	for &entry in given.entries[:min(int(given.count), len(given.entries))] {
		if int(entry.row) >= len(s.materials) {continue}
		at := 0
		for at < size && rows[at] &~ abi.INSTANCE_ROW_SHARED != entry.row {at += INSTANCE_ROW_WORDS}
		words := rows[at + 1:][:INSTANCE_ROW_WORDS - 1]
		if at == size {
			held := cast([^]u32)&s.materials[entry.row]
			rows[at] = entry.row
			copy(words, held[:PARAMETERS_AT])
			copy(words[PARAMETERS_AT:], held[abi.MATERIAL_PARAMETERS_WORD:][:PROGRAM_PARAMETER_BYTES / 4])
			size += INSTANCE_ROW_WORDS
		}
		for word, c in entry.words[:min(entry.word >> INSTANCE_VALUE_COUNT_SHIFT, 4)] {
			// Of a row, an instance shows its own of what the shaders read of it by the point: not where its maps are placed.
			to := int(entry.word & (1 << INSTANCE_VALUE_COUNT_SHIFT - 1)) + c
			if to >= abi.MATERIAL_PARAMETERS_WORD {to -= abi.MATERIAL_PARAMETERS_WORD - PARAMETERS_AT} else if to >= PARAMETERS_AT {continue}
			if to < PARAMETERS_AT {rows[at] |= abi.INSTANCE_ROW_SHARED}
			if to < len(words) {words[to] = word}
		}
	}
	for at := 0; at < size; at += INSTANCE_ROW_WORDS {s.scatters_own ||= .Subsurface in transmute(asset.Material_Layers)(cast(^Gpu_Material)&rows[at + 1]).layers}
	return rows[:size]
}

// Where the parameters of the program of a row start in the words an instance holds of it.
@(private)
PARAMETERS_AT :: abi.MATERIAL_WORDS + abi.MATERIAL_BLOCK_WORDS

// Puts what an instance alone shows in the pool of words in place of what it
// had: over it when it is as much, else in room of its own, and nothing for
// one that shows its mesh as it is, untinted. given: what it gives over its
// rows; nil: what it gave. A slot is given a row of the table or none.
// Returns what of it changed; nothing, and refused, without room for it
// (stats.problem says what is missing): the instance keeps what it had.
@(private)
instance_own_give :: proc(r: ^Renderer, inst: ^Gpu_Instance, own: Instance_Own, given: ^Instance_Material_Values) -> (changes: Instance_Changes, refused: bool) {
	s := &r.scene
	words: [INSTANCE_VALUES_HEADER + asset.MESH_MAX_SLOTS + INSTANCE_VALUES_MAX * INSTANCE_ROW_WORDS]u32 = ---
	own := own
	for &row in own.slots {if row > u32(len(s.materials)) {row = 0}}
	slots := len(own.slots)
	for slots > 0 && own.slots[slots - 1] == 0 {slots -= 1}
	held := instance_material_values_block(s, inst.material_values)
	was := instance_own(s, inst.material_values)
	rows := words[INSTANCE_VALUES_HEADER + slots:][:0]
	fade: f32
	if given != nil {
		rows = instance_material_values_rows(s, given, words[INSTANCE_VALUES_HEADER + slots:])
		fade = min(given.fade, 1) if given.fade > 0 else 0
	} else if len(held) > 0 {
		kept := instance_block_rows(held)
		rows = words[INSTANCE_VALUES_HEADER + slots:][:len(kept)]
		copy(rows, kept)
		fade = transmute(f32)held[1]
	}
	block: []u32
	if own.tint != {1, 1, 1} || own.emission != {} || slots > 0 || len(rows) > 0 || fade != 0 {
		words[0], words[1] = u32(len(rows) / INSTANCE_ROW_WORDS) | u32(slots) << abi.INSTANCE_SLOTS_SHIFT, transmute(u32)fade
		(cast(^Vec3)&words[abi.INSTANCE_TINT_WORD])^, (cast(^Vec3)&words[abi.INSTANCE_EMISSION_WORD])^ = own.tint, own.emission
		copy(words[INSTANCE_VALUES_HEADER:], own.slots[:slots])
		block = words[:INSTANCE_VALUES_HEADER + slots + len(rows)]
	}
	if slice.equal(held, block) {return}
	if was.tint != own.tint {changes += {.Tint}}
	if was.emission != own.emission {changes += {.Emission}}
	if was.slots != own.slots {changes += {.Slots}}
	if !slice.equal(instance_block_rows(held), rows) || fade != instance_values_fade(s, inst.material_values) {changes += {.Values}}
	if len(held) == len(block) {
		copy(held, block)
		table_touch(&s.values, inst.material_values - 1, u32(len(held)))
		return
	}
	stored: u32
	if len(block) > 0 {
		first, ok := table_take(&s.values, u32(len(block)))
		if !ok {
			s.refused.values += 1
			return {}, true
		}
		copy(s.values.rows[first:], block)
		table_touch(&s.values, first, u32(len(block)))
		stored = first + 1
	}
	instance_material_values_release(s, inst)
	inst.material_values = stored
	return
}

// Gives back the words of what an instance alone shows: it shows its mesh as it is after.
@(private)
instance_material_values_release :: proc(s: ^Scene_State, inst: ^Gpu_Instance) {
	if block := instance_material_values_block(s, inst.material_values); len(block) > 0 {
		table_release(&s.values, inst.material_values - 1, u32(len(block)))
	}
	inst.material_values = 0
}

// An instance of the scene described again at another index: `descriptor`
// is what `from` was, and takes where that one was drawn as its previous
// transform, so the next frame draws its motion, and what extensions gave it
// (scene_set_instance_wet, scene_set_instance_colors). For whoever closes the
// gap an instance leaves with another, before it truncates the scene. False
// for a descriptor the scene does not have.
scene_instance_was :: proc(r: ^Renderer, descriptor, from: u32) -> bool {
	s := &r.scene
	if int(descriptor) >= len(s.instances) || int(from) >= len(s.instances) {return false}
	was, inst := s.instances[from], &s.instances[descriptor]
	inst.prev_world, inst.wet = was.world, was.wet
	if was.color_count == s.meshes[inst.meta.x & INSTANCE_MESH_MASK].vertex_count {inst.colors, inst.color_count = was.colors, was.color_count}
	instance_touch(s, descriptor)
	return true
}

// The mesh an instance of the scene shows, the one its description named,
// and where it is: its transform into the world. False for a descriptor the
// scene does not have.
scene_instance_placed :: proc(r: ^Renderer, descriptor: u32) -> (mesh: Mesh_Handle, transform: Mat4, ok: bool) {
	s := &r.scene
	if int(descriptor) >= len(s.instances) {return}
	inst := &s.instances[descriptor]
	mesh = Mesh_Handle(inst.meta.x & INSTANCE_MESH_MASK)
	// The pose of an instance whose programs move its vertices stands for the mesh it was given.
	if int(mesh) < len(s.meshes) && s.meshes[mesh].skin != nil && s.meshes[mesh].skin.displaced {mesh = s.meshes[mesh].skin.source}
	rows := origin_to_world(inst.world, -r.origin)
	transform = 1
	for row in 0 ..< 3 {for col in 0 ..< 4 {transform[row, col] = rows[row][col]}}
	return mesh, transform, true
}

// The rows of the material table an instance of the scene shows, as its
// description named them: its material, those of its slots and its layers.
// False for a descriptor the scene does not have.
scene_instance_materials :: proc(r: ^Renderer, descriptor: u32) -> (material: Material_Handle, slots: [asset.MESH_MAX_SLOTS]u32, overlays: Instance_Overlays, ok: bool) {
	s := &r.scene
	if int(descriptor) >= len(s.instances) {return}
	index := descriptor
	inst := &s.instances[index]
	if inst.meta.y != GPU_NONE {material = Material_Handle(inst.meta.y)}
	copy(slots[:], instance_slots(s, inst.material_values))
	return material, slots, s.overlays[index], true
}

// How wet an instance is, 0 dry to 1 soaked, by the descriptor of the
// instance: the materials read it (Mirai_Surface_Context.wet) and the
// renderer darkens and smooths by it what is not metal, glass or unlit. It
// stays while the instance keeps its identity. False for a descriptor the scene does not
// have or a value that is not finite; others are clamped to 0..1.
scene_set_instance_wet :: proc(r:^Renderer,descriptor:u32,wet:f32) -> bool {
    s:=&r.scene
    if int(descriptor)>=len(s.instances) || wet!=wet || wet-wet!=0 {return false}
    index:=descriptor
    inst:=&s.instances[index]
    if value:=clamp(wet,0,1);inst.wet!=value {
        inst.wet=value
        instance_touch(s, u32(index))
    }
    return true
}

// What extensions gave an instance, which it keeps with its identity, and
// the words it holds in the pool of words (Gpu_Instance.material_values), which
// what it is given next is written over.
@(private)
Instance_Given :: struct {wet:f32,colors,color_count,held:u32}

@(private)
instance_given :: proc "contextless" (inst:Gpu_Instance) -> Instance_Given {return {inst.wet,inst.colors,inst.color_count,inst.material_values}}

// Room for count instances in every table that holds one of each. False without memory.
@(private="file")
instances_reserve :: proc(s:^Scene_State,count:int) -> bool {
    return reserve(&s.instances,count)==nil && reserve(&s.instance_next,count)==nil && reserve(&s.instance_prev,count)==nil &&
           reserve(&s.overlays,count)==nil && reserve(&s.instance_keys,count)==nil && reserve(&s.instance_items,count)==nil &&
           reserve(&s.touched,(count+63)/64)==nil
}

// False when the instance is past the tables and they have no room for it
// (instances_reserve makes it): nothing is written. changes: what of what
// it alone shows is other than given.held held.
@(private)
instance_write :: proc(r:^Renderer,index:u32,desc:Instance_Desc,previous:Mat4,given:Instance_Given) -> (changes:Instance_Changes,ok:bool) {
    s:=&r.scene
    desc:=desc
    // An instance whose material programs move its vertices shows its own pose of its mesh.
    desc.mesh=displaced_mesh(r,desc)
    count:=int(index)+1
    if before:=len(s.instances);count>before {
        if resize(&s.instances,count)!=nil || resize(&s.instance_next,count)!=nil || resize(&s.instance_prev,count)!=nil || resize(&s.overlays,count)!=nil ||
           resize(&s.instance_keys,count)!=nil || resize(&s.instance_items,count)!=nil || resize(&s.touched,(count+63)/64)!=nil {
            base.truncate(&s.instances,before);base.truncate(&s.instance_next,before);base.truncate(&s.instance_prev,before);base.truncate(&s.overlays,before)
            base.truncate(&s.instance_keys,before);base.truncate(&s.instance_items,before);base.truncate(&s.touched,(before+63)/64)
            return {},false
        }
    }
    mesh:=s.meshes[desc.mesh]
    word:=u32(desc.mesh)
    if desc.shadowless {word|=INSTANCE_UNSHADOWED}
    // A viewmodel is in no layer and casts no shadow: the view of its body draws it alone (viewmodel.odin).
    viewmodel:=desc.owner!=0 && desc.viewmodel && viewmodel_keep(s,index,true)
    if !viewmodel {viewmodel_keep(s,index,false)}
    if viewmodel {word|=INSTANCE_VIEWMODEL|INSTANCE_UNSHADOWED}
    reach:=pose_reach(mesh)
    inverse,bmin,bmax,invertible:=instance_placement(desc.transform,mesh.bounds_min-reach,mesh.bounds_max+reach)
    key:=Instance_Key{desc.object_id,desc.copy_owner,desc.copy_variant}
    hidden:=desc.hidden || desc.outline_only || !invertible
    flags:u32=INSTANCE_FLAG_HIDDEN if hidden else 0
    if !desc.hidden && !invertible && !desc.outline_only {flags|=INSTANCE_FLAG_COLLAPSED}
    if desc.outline_only {flags|=INSTANCE_FLAG_OUTLINE_ONLY}
    if desc.uniform_color {flags|=INSTANCE_FLAG_UNIFORM_COLOR}
    flags|=highlight_flags(desc.highlight)
    if !viewmodel {flags|=(desc.layers&LAYERS_ALL if desc.layers&LAYERS_ALL!=0 else 1)<<INSTANCE_LAYERS_SHIFT}
    if desc.owner!=0 {flags|=(u32(desc.owner-1)&3)<<INSTANCE_OWNER_SHIFT|(0 if viewmodel else INSTANCE_FLAG_OWNED)}
    if desc.highlight!=0 {s.highlighted+=1}
    if hidden {s.hidden_count+=1}
    material:=u32(desc.material) if desc.material!=0 && int(desc.material)<len(s.materials) else GPU_NONE
    s.instances[index]=Gpu_Instance{
        world=rows_3x4(desc.transform),
        world_inv=rows_3x4(inverse),
        prev_world=rows_3x4(previous),
        meta={word,material,u32(desc.object_id),flags},
        bounds_min=bmin,
        bounds_max={bmax.x,bmax.y,bmax.z,0},
        wet=given.wet,
        material_values=given.held,
    }
    // Colors of another mesh than the one it shows now are not its own.
    if given.color_count==mesh.vertex_count {s.instances[index].colors,s.instances[index].color_count=given.colors,given.color_count}
    // Without room for what it alone shows it keeps what it held (stats.problem says what is missing).
    // A slot its mesh does not have shows nothing.
    own:=Instance_Own{tint=desc.tint,emission=desc.emission}
    copy(own.slots[:],desc.slot_materials[:min(int(mesh.slot_count),len(desc.slot_materials))])
    values_given:=desc.material_values
    changes,_=instance_own_give(r,&s.instances[index],own,&values_given)
    a:=instance_alpha(s,mesh,material,s.instances[index].material_values)
    instance_shown_opaque(s,&s.instances[index],mesh,a)
    s.instances[index].meta.x|=instance_word_flags(a)
    s.instances[index].meta.w=flags|alpha_flags(a)
    head:=s.meshes[desc.mesh].first_instance
    s.instance_next[index],s.instance_prev[index]=head,-1
    if head>=0 {s.instance_prev[head]=i32(index)}
    s.meshes[desc.mesh].first_instance=i32(index)
    layers:=desc.overlays
    layers.count=min(layers.count,OVERLAY_CAPACITY)
    for &layer in layers.entries[:layers.count] {
        if int(layer.material)>=len(s.materials) || layer.material==0 {layer.enabled=false}
    }
    s.overlays[index]=layers
    s.instance_keys[index]=key
    return changes,true
}

@(private)
instance_unlink :: proc(s:^Scene_State,index:u32) {
    inst:=s.instances[index]
    mesh:=&s.meshes[inst.meta.x&INSTANCE_MESH_MASK]
    before,after:=s.instance_prev[index],s.instance_next[index]
    if before>=0 {s.instance_next[before]=after} else if mesh.first_instance==i32(index) {mesh.first_instance=after}
    if after>=0 {s.instance_prev[after]=before}
    if inst.meta.w&INSTANCE_FLAG_HIDDEN!=0 {s.hidden_count-=1}
    if inst.meta.w&INSTANCE_HIGHLIGHT_MASK!=0 {s.highlighted-=1}
}

// Replaces a range of the instances, optionally appending or truncating its
// suffix: the index of an instance is the place it was given at. An instance
// given again as it is changes nothing and goes nowhere: whoever gives the
// same ones in every frame keeps no copy to compare them with. An instance
// given again with its identity (object, copy owner and variant) at its index
// is drawn in motion from where it was. False for a mesh the scene does not
// have, and without memory for the instances it appends: none is changed.
scene_update :: proc(r:^Renderer,first:u32,instances:[]Instance_Desc,truncate:bool=false) -> bool {
    s:=&r.scene
    old:=len(s.instances)
    if int(first)>old || len(instances)>max(int)-int(first) {return false}
    for desc in instances {if int(desc.mesh)>=len(s.meshes) || !s.meshes[desc.mesh].live {return false}}
    end:=int(first)+len(instances)
    if len(instances)==0 && (!truncate || end==old) {return true}
    if end>old && !instances_reserve(s,end) {
        set_error(r,"scene of %d instances: out of memory",end)
        return false
    }
    written,identities:=true,false
    for given,at in instances {
        desc:=given
        desc.transform=origin_matrix(given.transform,r.origin-given.anchor)
        index:=first+u32(at)
        previous:=desc.transform
        given:Instance_Given
        before:Gpu_Instance
        layers:Instance_Overlays
        if int(index)<old {
            inst:=s.instances[index]
            before=inst
            layers=s.overlays[index]
            if s.instance_keys[index]==(Instance_Key{desc.object_id,desc.copy_owner,desc.copy_variant}) {
                for row in 0..<3 {for col in 0..<4 {previous[row,col]=s.instances[index].world[row][col]}}
                given=instance_given(inst)
            } else {
                // Another instance keeps nothing of what this one held: without room for its own it shows its mesh as it is.
                identities=true
                instance_material_values_release(s,&s.instances[index])
            }
            instance_unlink(s,index)
        }
        // Only an instance past the old ones takes room, and it was reserved.
        changes,wrote:=instance_write(r,index,desc,previous,given)
        if !wrote {written=false;break}
        // What it held in the pool is written over or gone: what it showed is in `changes`.
        before.material_values=s.instances[index].material_values
        if int(index)<old && before==s.instances[index] && changes=={} && layers==s.overlays[index] {continue}
        inst:=&s.instances[index]
        if int(index)<old {
            mesh:=inst.meta.x&INSTANCE_MESH_MASK
            // A pose its instance no longer shows goes.
            if before.meta.x&INSTANCE_MESH_MASK!=mesh && mesh_displaced(s,before.meta.x&INSTANCE_MESH_MASK) {s.displaced_stale=true}
        }
        LISTED :: INSTANCE_FLAG_OWNED|INSTANCE_FLAG_ALPHA_TESTED|INSTANCE_FLAG_BLENDED|INSTANCE_FLAG_TRANSLUCENT
        if int(index)>=old || before.meta.x!=inst.meta.x || before.meta.y!=inst.meta.y || before.meta.w&LISTED!=inst.meta.w&LISTED || changes&{.Slots,.Values}!={} || world_mirrored(before.world)!=world_mirrored(inst.world) {
            instance_items_write(r,index)
        }
        if (before.meta.x|inst.meta.x)&INSTANCE_FLAG_DECAL!=0 && (before.meta.x!=inst.meta.x || before.meta.y!=inst.meta.y || changes&{.Slots,.Values}!={}) {s.entries_stale=true}
        if layers!=s.overlays[index] || layers.count>0 && before.meta.x!=inst.meta.x || (before.meta.w~inst.meta.w)&INSTANCE_HIGHLIGHT_MASK!=0 {s.entries_stale=true}
        s.bounds_stale=true
        instance_touch(s,index)
    }
    if truncate && end<old {
        for index in end..<old {
            inst:=&s.instances[index]
            if inst.meta.x&INSTANCE_FLAG_DECAL!=0 || inst.meta.w&INSTANCE_HIGHLIGHT_MASK!=0 || s.overlays[index].count>0 {s.entries_stale=true}
            if mesh_displaced(s,inst.meta.x&INSTANCE_MESH_MASK) {s.displaced_stale=true}
            if inst.meta.x&INSTANCE_VIEWMODEL!=0 {viewmodel_keep(s,u32(index),false)}
            instance_unlink(s,u32(index))
            instance_items_drop(s,u32(index))
            instance_material_values_release(s,inst)
        }
        base.truncate(&s.instances,end);base.truncate(&s.instance_next,end);base.truncate(&s.instance_prev,end);base.truncate(&s.overlays,end)
        base.truncate(&s.instance_keys,end);base.truncate(&s.instance_items,end)
        touched_trim(s,end)
    }
    if identities || len(s.instances)!=old {s.instance_revision+=1}
    if len(s.instances)!=old {s.instances_dirty,s.bounds_stale=true,true}
    return written
}

// The instances and what is built of them. Gone until the next scene_update.
@(private)
scene_instances_clear :: proc(s: ^Scene_State) {
	for &inst in s.instances {instance_material_values_release(s, &inst)}
	s.entries_stale = true
	clear(&s.instances)
	clear(&s.viewmodel_instances)
	clear(&s.instance_next)
	clear(&s.instance_prev)
	for &mesh in s.meshes {mesh.first_instance = -1}
	clear(&s.overlays)
	clear(&s.instance_keys)
	clear(&s.instance_items)
	table_clear(&s.items)
	s.highlighted = 0
	touched_trim(s, 0)
	s.hidden_count = 0
	s.has_bounds, s.bounds_stale = false, false
}

@(private)
highlight_flags :: proc "contextless" (level: u8) -> u32 {return (u32(level) << INSTANCE_HIGHLIGHT_SHIFT) & INSTANCE_HIGHLIGHT_MASK}

// Marks an instance of the table to go to the GPU alone with the next frame.
@(private)
instance_touch :: proc(s: ^Scene_State, index: u32) {
	word, bit := &s.touched[index >> 6], u64(1) << (index & 63)
	if word^ & bit != 0 {return}
	word^ |= bit
	s.touched_count += 1
}

// The next run of touched instances that starts at `from` or after it. False past the last one.
@(private)
touched_range :: proc(s: ^Scene_State, from: u32) -> (range: Pool_Range, ok: bool) {
	words := u32(len(s.touched))
	first := from
	for {
		if first >> 6 >= words {return}
		if rest := s.touched[first >> 6] >> (first & 63); rest != 0 {
			first += u32(intrinsics.count_trailing_zeros(rest))
			break
		}
		first = ((first >> 6) + 1) << 6
	}
	end := first
	for end >> 6 < words {
		// The bits the shift brings in are not of the word: without a clear one the run goes on in the next.
		if rest := ~s.touched[end >> 6] >> (end & 63); rest != 0 {
			end += u32(intrinsics.count_trailing_zeros(rest))
			break
		}
		end = ((end >> 6) + 1) << 6
	}
	return {first, end - first}, true
}

// The table keeps `count` instances: those past them are touched no more.
@(private)
touched_trim :: proc(s: ^Scene_State, count: int) {
	for range, ok := touched_range(s, u32(count)); ok; range, ok = touched_range(s, range.first + range.count) {s.touched_count -= int(range.count)}
	words := (count + 63) / 64
	base.truncate(&s.touched, words)
	if count & 63 != 0 && words <= len(s.touched) {s.touched[words - 1] &= (u64(1) << uint(count & 63)) - 1}
}

// The touched instances, each run of them to its place in the table.
@(private)
upload_touched :: proc(r: ^Renderer, cmd: ^rhi.Command_List) -> bool {
	s := &r.scene
	size := u64(size_of(Gpu_Instance))
	t := rhi.frame_alloc(r.device, u64(s.touched_count) * size, 16)
	if t.ptr == nil {set_error(r, "transient ring exhausted uploading %d instances", s.touched_count); return false}
	at := u64(0)
	for range, ok := touched_range(s, 0); ok; range, ok = touched_range(s, range.first + range.count) {
		bytes := slice_bytes(s.instances[range.first:][:range.count])
		mem.copy(rawptr(uintptr(t.ptr) + uintptr(at)), raw_data(bytes), len(bytes))
		rhi.cmd_copy_buffer(cmd, t.buffer, t.offset + at, s.instance_buffer, u64(range.first) * size, u64(len(bytes)))
		at += u64(len(bytes))
	}
	return true
}

// After an upload: what was drawn in motion is at rest in the next frame,
// previous = current, and goes once more; what was at rest is done.
@(private)
touched_settle :: proc(s: ^Scene_State) {
	for range, ok := touched_range(s, 0); ok; range, ok = touched_range(s, range.first + range.count) {
		for index in range.first ..< range.first + range.count {
			inst := &s.instances[index]
			if inst.prev_world != inst.world {
				inst.prev_world = inst.world
				continue
			}
			s.touched[index >> 6] &~= u64(1) << (index & 63)
			s.touched_count -= 1
		}
	}
}

