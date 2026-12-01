package mirai_render

import "core:math"
import "core:math/linalg"
import "mirai:asset"
import "mirai:render/abi"

// The material table: a row for each material, what it makes of how the
// instances that show it are drawn, and which Surface programs have rows.

// Row of the material table. 0 is the default material: white, rough, not
// metallic and without textures.
Material_Handle :: distinct u32

// A row of the material table: the values a material stores, of which the
// renderer reads every one but the texture ids and the name of the program,
// with what it resolved of those two.
Material_Desc :: struct {
	using info:    asset.Material_Info,
	textures:      [asset.Material_Map_Kind]Texture_Handle,
	program_id:    u32, // compiled Surface program; 0: the standard model
	custom_params: [16]Vec4,
}

DEFAULT_MATERIAL :: Material_Desc{info = asset.MATERIAL_DEFAULTS}

MATERIAL_RANGES_MAX :: 64 // rows that go to the GPU in ranges; past them the whole table goes

// Whether a row (its alpha_mode) is drawn over the lit scene by the passes of
// the blends, out of the G-buffer and the maps of the shadows.
@(private)
alpha_blended :: proc "contextless" (mode: u32) -> bool {
	return mode <= u32(max(asset.Alpha_Mode)) && asset.alpha_blended(asset.Alpha_Mode(mode))
}

// Whether a row is drawn apart from the opaque scene: blended, or a decal
// (decals.odin). Out of the G-buffer and the maps of the shadows.
@(private)
alpha_apart :: proc "contextless" (mode: u32) -> bool {
	return alpha_blended(mode) || mode == u32(asset.Alpha_Mode.Decal)
}

// A row of the table but for where its maps are placed.
@(private)
gpu_material_values :: proc(r: ^Renderer, m: Material_Desc) -> Gpu_Material_Row {
	mode, opacity := m.alpha_mode, clamp(m.opacity, 0, 1)
	// Only glass lets light through: a cut-out or an additive surface has none.
	transmission := clamp(m.transmission, 0, 1) if mode == .Opaque || mode == .Blend else 0
	// The opacity of an opaque material is not its coverage: its glass covers whole.
	if transmission > 0 && mode == .Opaque {mode, opacity = .Blend, 1}
	result := Gpu_Material_Row{
		shared = {
			base_color = m.base_color, opacity = opacity,
			emission = m.emission, normal_scale = m.normal_scale,
			roughness = clamp(m.roughness, 0, 1), metallic = clamp(m.metallic, 0, 1),
			occlusion_strength = clamp(m.occlusion_strength, 0, 1), alpha_cutoff = clamp(m.alpha_cutoff, 0, 1),
			specular_color = linalg.clamp(m.specular_color, 0, 1), specular_factor = m.specular_factor,
			transmission = transmission, ior = max(m.ior, 1), thickness = max(m.thickness, 0), attenuation_distance = max(m.attenuation_distance, 0),
			attenuation_color = {clamp(m.attenuation_color.x, 0, 1), clamp(m.attenuation_color.y, 0, 1), clamp(m.attenuation_color.z, 0, 1)},
			alpha_mode = u32(mode), emission_mode = u32(m.emission_mode), program_id = m.program_id,
			two_sided = 1 if m.two_sided else 0,
		},
		custom_params = m.custom_params,
	}
	if transmission > 0 && m.thickness > 0 {result.volume.scatter = linalg.clamp(m.scatter_color, 0, 1)}
	if mode == .Decal {
		order := u32(u16(i16(clamp(m.decal.order, i32(min(i16)), i32(max(i16))))))
		result.volume.flags |= u32(transmute(u8)(m.decal.writes & asset.DECAL_WRITES_ALL)) << abi.MATERIAL_DECAL_SHIFT | order << abi.MATERIAL_DECAL_ORDER_SHIFT
	}
	info := m.info
	layers := asset.material_layers(&info)
	// A program gives the layers its source writes; the row holds the values
	// of those it does not.
	if m.program_id != 0 {
		for program in renderer_programs(r) {
			if program.id != m.program_id || program.domain != .Surface {continue}
			layers += program.layers
			if .Time in program.reads {result.volume.flags |= abi.MATERIAL_PROGRAM_CHANGING}
		}
	}
	result.layers = transmute(u32)layers
	// The blocks of the layers it does not hold too: those an instance gives a weight take the rest from them.
	c, f, d, u := m.coat, m.fuzz, m.diffuse_transmission, m.subsurface
	result.coat = {color = linalg.clamp(c.color, 0, 1), weight = clamp(c.weight, 0, 1), roughness = clamp(c.roughness, 0, 1), ior = max(c.ior, 1), normal_scale = c.normal_scale}
	result.fuzz = {color = linalg.clamp(f.color, 0, 1), weight = clamp(f.weight, 0, 1), roughness = clamp(f.roughness, 0, 1)}
	result.anisotropy = {amount = clamp(m.anisotropy.amount, 0, 1), rotation = {math.cos(m.anisotropy.rotation), math.sin(m.anisotropy.rotation)}}
	result.diffuse_transmission = {color = linalg.clamp(d.color, 0, 1), weight = clamp(d.weight, 0, 1)}
	result.subsurface = {color = linalg.clamp(u.color, 0, 1), weight = clamp(u.weight, 0, 1), radius = clamp(u.radius, 0, asset.MATERIAL_SUBSURFACE_RADIUS_MAX)}
	result.stylized = {shade = linalg.clamp(m.stylized.shade, 0, 1), softness = clamp(m.stylized.softness, 0, 1)}
	for texture, kind in m.textures {result.textures[kind] = texture_index(r, texture)}
	if !material_mask_own(m) {result.textures[.Mask] = result.textures[.Base_Color]}
	// The usual packing of glTF: occlusion in the red of the metallic-roughness
	// texture. Placed the same way, the shader reads it from that sample.
	maps := m.maps
	placed := asset.material_maps(&maps)
	if packed := m.textures[.Occlusion]; packed != 0 && packed == m.textures[.Metallic_Roughness] && placed[.Occlusion] == placed[.Metallic_Roughness] {
		result.textures[.Occlusion] = GPU_OCCLUSION_PACKED
	}
	return result
}

// Whether a material has a mask map of its own; without one its mask is its
// base color map, placed the same way.
@(private = "file")
material_mask_own :: proc "contextless" (m: Material_Desc) -> bool {return m.textures[.Mask] != 0 || m.maps.mask.texture != {}}

@(private)
gpu_material :: proc(r: ^Renderer, m: Material_Desc) -> Gpu_Material_Row {
	result := gpu_material_values(r, m)
	maps := m.maps
	if !material_mask_own(m) {maps.mask = maps.base_color}
	for transform, kind in asset.material_maps(&maps) {
		// rotation * (scale * uv) + offset, as one matrix and one offset.
		sine, cosine := math.sin(transform.rotation), math.cos(transform.rotation)
		scale := transform.scale
		result.map_transforms[kind] = {
			linear = {cosine * scale.x, -sine * scale.y, sine * scale.x, cosine * scale.y},
			offset = transform.offset,
			uv_set = transform.uv_set,
		}
		if transform.uv_set == 1 && result.textures[kind] != GPU_NONE {result.two_sided |= MATERIAL_UV1}
	}
	return result
}

// Replaces the material table: materials[i] becomes row i + 1, and row 0 stays
// the default material. Vertices and instances name rows, so while meshes are
// resident the table only grows or changes the values of its rows. Only the
// rows whose values differ go to the GPU, with the next frame. False without
// memory for the rows: the table stays as it was.
materials_set :: proc(r: ^Renderer, materials: []Material_Desc) -> bool {
	s := &r.scene
	// Rows that vertices may still name keep existing, as the default material.
	rows := max(len(s.materials), len(materials) + 1)
	changes := materials_grow(r, rows) or_return
	for row in 1 ..< rows {
		material_store(s, u32(row), gpu_material(r, materials[row - 1] if row <= len(materials) else DEFAULT_MATERIAL), &changes)
	}
	materials_changed(s, changes)
	return true
}

// Gives some rows of the table the values they have in materials, as
// materials_set reads it: row n takes materials[n - 1]. The other rows are
// not looked at. False without memory for the rows: the table stays as it was.
materials_update :: proc(r: ^Renderer, materials: []Material_Desc, rows: []u32) -> bool {
	s := &r.scene
	last := 0
	for row in rows {if row > 0 && int(row) <= len(materials) {last = max(last, int(row))}}
	changes := materials_grow(r, last + 1) or_return
	for row in rows {
		if row == 0 || int(row) > len(materials) {continue}
		material_store(s, row, gpu_material(r, materials[row - 1]), &changes)
	}
	materials_changed(s, changes)
	return true
}

// What some rows that changed values change for the rest of the scene: how
// the instances that show them are drawn (material_class).
@(private = "file")
Material_Changes :: struct {
	class: bool,
}

// The table holds at least rows rows: the new ones are the default material.
// False without memory for them, with the error set and the table as it was.
@(private = "file")
materials_grow :: proc(r: ^Renderer, rows: int) -> (changes: Material_Changes, ok: bool) {
	s := &r.scene
	if len(s.materials) >= rows {return {}, true}
	if reserve(&s.materials, max(rows, 2 * cap(s.materials)) if rows > cap(s.materials) else rows) != nil || resize(&s.material_versions, rows) != nil {
		set_error(r, "material table of %d rows: out of memory", rows)
		return {}, false
	}
	if len(s.materials) == 0 {
		append(&s.materials, gpu_material(r, DEFAULT_MATERIAL))
		s.materials_dirty = true
	}
	for len(s.materials) < rows {
		material_range_add(s, u32(len(s.materials)))
		append(&s.materials, gpu_material(r, DEFAULT_MATERIAL))
	}
	return changes, true
}

// One row takes a value. Equal values change nothing; other ones go to the
// GPU alone, as a range of the table.
@(private = "file")
material_store :: proc(s: ^Scene_State, row: u32, value: Gpu_Material_Row, changes: ^Material_Changes) {
	held := &s.materials[row]
	if held^ == value {return}
	changes.class ||= material_class(held^) != material_class(value)
	if held.program_id != value.program_id || held.alpha_mode != value.alpha_mode {
		program_rows_count(s, held^, false)
		program_rows_count(s, value, true)
	}
	held^ = value
	if int(row) < len(s.material_versions) {s.material_versions[row] += 1}
	material_range_add(s, row)
}

@(private = "file")
program_rows_count :: proc(s: ^Scene_State, row: Gpu_Material_Row, added: bool) {
	program := row.program_id
	if program == 0 {return}
	if added {s.programmed_rows += 1} else {s.programmed_rows -= 1}
	if program >= PROGRAM_CAPACITY {return}
	if added {s.program_rows[program] += 1} else {s.program_rows[program] -= 1}
	if !alpha_apart(row.alpha_mode) {
		if added {s.program_opaque_rows[program] += 1} else {s.program_opaque_rows[program] -= 1}
	}
	if s.program_rows[program] == (1 if added else 0) {
		if added {s.programs_used += 1} else {s.programs_used -= 1}
		s.programs_arrived ||= added
	}
}

// Past MATERIAL_RANGES_MAX ranges the whole table goes, which costs less.
@(private = "file")
material_range_add :: proc(s: ^Scene_State, row: u32) {
	if s.materials_dirty {return}
	if len(s.material_ranges) == MATERIAL_RANGES_MAX {
		s.materials_dirty = true
		clear(&s.material_ranges)
		return
	}
	range_add(&s.material_ranges, {row, 1})
}

// The row of the table a material word of a mesh names in an instance: its
// slot in the palette of the instance (instance_slots), else the material
// that replaces those of the mesh (GPU_NONE: none), else the row of the word.
@(private)
instance_row :: #force_inline proc "contextless" (packed, material: u32, palette: []u32) -> u32 {
	slot := packed >> 24
	if slot > 0 && int(slot) <= len(palette) && palette[slot - 1] != 0 {return palette[slot - 1] - 1}
	if material != GPU_NONE {return material}
	return packed & 0xffffff
}

// What of a row decides how the instances that show it are drawn (instance_alpha).
@(private = "file")
Material_Class :: struct {
	alpha_mode, program_id, two_sided: u32,
	transmissive, solid:    bool,
	decal:                  u32, // what a decal writes and its order
}

@(private = "file")
material_class :: proc "contextless" (row: Gpu_Material_Row) -> Material_Class {
	return {
		alpha_mode = row.alpha_mode, program_id = row.program_id, two_sided = row.two_sided,
		transmissive = row.transmission > 0, solid = row.transmission > 0 && row.thickness > 0,
		decal = row.volume.flags >> abi.MATERIAL_DECAL_SHIFT,
	}
}

// Grows the table with the default material up to row, as the slots of a mesh that name rows past it ask.
// False without memory for them, with the error set and the table as it was.
@(private)
materials_reach :: proc(r: ^Renderer, row: u32) -> bool {
	s := &r.scene
	rows := max(len(s.materials), int(row) + 1)
	if reserve(&s.materials, max(rows, 2 * cap(s.materials)) if rows > cap(s.materials) else rows) != nil || resize(&s.material_versions, rows) != nil {
		set_error(r, "material table of %d rows: out of memory", rows)
		return false
	}
	for int(row) >= len(s.materials) {
		value := gpu_material(r, DEFAULT_MATERIAL)
		append(&s.materials, value)
		s.materials_dirty = true
	}
	return true
}

@(private = "file")
materials_changed :: proc(s: ^Scene_State, changes: Material_Changes) {
	// The alpha mode of a material decides how its instances are drawn, and its
	// program whether they move their vertices.
	if !changes.class {return}
	instances_classify(s)
	s.displaced_stale = true
	// The rows of the batches take the classes of their materials when they are built.
	s.batch.built = false
}

// How the instances are drawn, from their materials.
@(private)
instances_classify :: proc(s: ^Scene_State) {
	s.entries_stale = true
	s.program_shown_opaque = {}
	for &inst, i in s.instances {
		if int(inst.meta.x & INSTANCE_MESH_MASK) >= len(s.meshes) {continue}
		mesh := s.meshes[inst.meta.x & INSTANCE_MESH_MASK]
		a := instance_alpha(s, mesh, inst.meta.y, inst.material_values)
		instance_shown_opaque(s, &inst, mesh, a)
		flags := (inst.meta.w &~ (INSTANCE_FLAG_ALPHA_TESTED | INSTANCE_FLAG_BLENDED | INSTANCE_FLAG_TRANSLUCENT)) | alpha_flags(a)
		word := inst.meta.x &~ (INSTANCE_FLAG_GLASS | INSTANCE_FLAG_DECAL) | instance_word_flags(a)
		if flags != inst.meta.w || word != inst.meta.x {
			inst.meta.x, inst.meta.w = word, flags
			instance_touch(s, u32(i))
		}
	}
	// Their items name rows and the classes of pipelines that draw them.
	s.items_stale = true
}

// The programs of blended rows an instance shows otherwise by its values.
@(private)
instance_shown_opaque :: proc(s: ^Scene_State, inst: ^Gpu_Instance, mesh: Mesh_Record, a: Instance_Alpha) {
	if a.shown_opaque == 0 {return}
	palette := instance_slots(s, inst.material_values)
	for packed, k in s.values.rows[mesh.slot_word:][:mesh.slot_count] {
		row := instance_row(packed, inst.meta.y, palette)
		if a.shown_opaque & (1 << u32(k)) == 0 || int(row) >= len(s.materials) {continue}
		if program := s.materials[row].program_id; program < PROGRAM_CAPACITY {s.program_shown_opaque[program] = true}
	}
}

// What the materials of an instance make of how it is drawn. tested: one of its
// slots is cut by its mask or its fade; blended: some of its triangles are
// blended; apart: all of them are blended or decals (INSTANCE_FLAG_BLENDED);
// glass: one of them lets light through; decals: a bit for each slot that is a
// decal (decals.odin); shown_opaque: a bit for each slot whose row is a blended
// one with a program that its values show otherwise.
@(private)
Instance_Alpha :: struct {
	shown_opaque, decals: u32,
	tested, blended, apart, glass: bool,
}

// material is the row that replaces those of the mesh, or GPU_NONE; given:
// what the instance alone shows (Gpu_Instance.material_values): the rows of
// its slots and what it gives its rows.
@(private)
instance_alpha :: proc(s: ^Scene_State, mesh: Mesh_Record, material: u32, given: u32 = 0) -> (a: Instance_Alpha) {
	palette := instance_slots(s, given)
	a.apart = mesh.slot_count > 0
	a.tested = instance_values_fade(s, given) > 0
	for packed, k in s.values.rows[mesh.slot_word:][:mesh.slot_count] {
		row := instance_row(packed, material, palette)
		m := asset.Alpha_Mode.Opaque
		if int(row) < len(s.materials) {
			values := instance_material(s, given, row)
			m = asset.Alpha_Mode(values.alpha_mode)
			if given != 0 && !alpha_apart(values.alpha_mode) && values.program_id != 0 && alpha_apart(s.materials[row].alpha_mode) {a.shown_opaque |= 1 << u32(k)}
			a.glass ||= asset.alpha_blended(m) && values.transmission > 0
			if m == .Decal {a.decals |= 1 << u32(k)}
		}
		a.tested ||= m == .Mask
		a.blended ||= asset.alpha_blended(m)
		a.apart &&= asset.alpha_blended(m) || m == .Decal
	}
	return
}

@(private)
alpha_flags :: proc "contextless" (a: Instance_Alpha) -> u32 {
	return (INSTANCE_FLAG_ALPHA_TESTED if a.tested else 0) | (INSTANCE_FLAG_TRANSLUCENT if a.blended else 0) | (INSTANCE_FLAG_BLENDED if a.apart else 0)
}

// The flags of Gpu_Instance.meta.x its materials give an instance: a blended
// one of them lets light through; one of them is a decal.
@(private)
instance_word_flags :: proc "contextless" (a: Instance_Alpha) -> u32 {
	return (INSTANCE_FLAG_GLASS if a.glass else 0) | (INSTANCE_FLAG_DECAL if a.decals != 0 else 0)
}
