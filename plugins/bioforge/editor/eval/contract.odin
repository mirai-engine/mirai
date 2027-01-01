package eval

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "mirai:std/geom"

Eval_Error :: enum {
	None,
	Invalid_Model,
	Version_Mismatch,
	Invalid_Recipe,
	Invalid_Target,
	Invalid_Geometry,
	Out_Of_Memory,
	IO,
}

V3 :: [3]f32
V2 :: [2]f32
Tri :: [3]u32

unit :: proc(v: V3) -> V3 {
	d := linalg.dot(v, v)
	if d < 1e-20 {return {0, 1, 0}}
	return v / math.sqrt(d)
}

bounded :: proc(v: [$N]f32, limit: f32 = 100) -> bool {
	for x in v {if !(abs(x) <= limit) {return false}}
	return true
}

prepare_mesh :: proc(mesh: ^geom.Mesh_Buffer, nv, nt: int) -> bool {
	geom.mesh_buffer_init(mesh)
	return reserve(&mesh.positions, nv) == nil && reserve(&mesh.normals, nv) == nil &&
		reserve(&mesh.uvs, nv) == nil && reserve(&mesh.indices, nt * 3) == nil &&
		reserve(&mesh.materials, nt) == nil
}

valid_surface :: proc(pos: []V3, uv: []V2, tris, uv_tris: []Tri, bones: []u8, count: u32) -> bool {
	for p in pos {if !bounded(p) {return false}}
	for t in uv {if !bounded(t, 8) {return false}}
	for tri, i in tris {
		for v, k in tri {
			if int(v) >= len(pos) || int(uv_tris[i][k]) >= len(uv) {return false}
		}
	}
	for b in bones {if u32(b) >= count {return false}}
	return true
}

piece_read_stream :: proc(bytes: []u8, at: ^int, out: ^[]$T, n: int) -> Eval_Error {
	if at^ < 0 || n < 0 || n * size_of(T) > len(bytes) - at^ {return .Invalid_Model}
	v, e := make([]T, n, context.temp_allocator)
	if e != nil {return .Out_Of_Memory}
	copy(mem.slice_to_bytes(v), bytes[at^:][:n * size_of(T)])
	at^ += n * size_of(T)
	out^ = v
	return .None
}

external_bytes :: proc(path: string, limit: int) -> ([]u8, Eval_Error) {
	file, e := os.open(path, {.Read})
	if e != nil {return nil, .IO}
	defer os.close(file)
	size, se := os.file_size(file)
	if se != nil || size < 12 || size > i64(limit) {return nil, .Invalid_Model}
	data, err := make([]u8, int(size), context.temp_allocator)
	if err != nil {return nil, .Out_Of_Memory}
	n, re := os.read_full(file, data)
	if re != nil || n != len(data) {return nil, .IO}
	return data, .None
}

Species_Kind :: enum u8 {
	Human = 0,
	Quadruped = 1,
	Humanoid_Hybrid = 2,
}

Archetype_Kind :: enum u8 {
	Grounded = 0,        // Uncharted 4 / Ghost of Tsushima semi-realistic proportions
	Fortnite_Heroic = 1, // Modern Fortnite Ch. 5/6 heroic stylized proportions
}

Hair_Kind :: enum u8 {
	None = 0,
	Sculpted_Short = 1, // Solid stylized mesh locks (default for Fortnite_Heroic)
	Cards_Swept = 2,    // Alpha-masked Hair_Fiber cards + opaque scalp cap
}

// Shared human + creature-ready declarative recipe.
Part_Slot :: struct {
	slot: string,     // e.g. "hair", "outfit", "cape", "limbs"
	asset: string,    // asset path or built-in preset name
	mode: string,     // "built_in", "reuse", "refit"
}

Socket_Def :: struct {
	name: string,     // e.g. "hat", "cape", "Backpack_BR", "hand_r_grip"
	bone: string,     // Epic/Mirai bone name
	offset: [3]f32,
}

Trait_Entry :: struct {
	name: string,
	value: f32,
}

Skin_Params :: struct {
	melanin: f32,           // 0..1 (light to deep skin tone)
	redness: f32,           // 0..1 (rosy facial zones)
	freckles: f32,          // 0..1
	age_tint: f32,          // 0..1 (subtle tonal variation)
	roughness_base: f32,    // ~0.42..0.58
	stylize_ao_opacity: f32, // 0..0.35 subtle Painter-style AO/curvature lift
	lip_tint: [3]f32,
	hair_color: [3]f32,
	eye_color: [3]f32,
}

Recipe :: struct {
	version: u32,
	name: string,
	species: Species_Kind,
	archetype: Archetype_Kind,
	seed: u32,
	stature_mm: f32, // default 1740 (0 = use archetype default)
	hair: Hair_Kind,
	reuse_outfit_prefab: string, // optional native Mirai prefab/mesh path (e.g. Jonesy)
	skin: Skin_Params,
	traits: [dynamic]Trait_Entry,
	parts: [dynamic]Part_Slot,
	sockets: [dynamic]Socket_Def,
}

Evaluated_Joint :: struct {
	name: string,
	parent: i32,
	head: [3]f32,
	tail: [3]f32,
}

Evaluated_Morph :: struct {
	name: string,
	// Sparse deltas over the render mesh vertices (after UV split)
	vertices: [dynamic]u32,
	positions: [dynamic][3]f32,
}

Evaluated_Texture :: struct {
	width: u32,
	height: u32,
	rgba8: [dynamic]u8, // width * height * 4
}

Evaluated_Alpha_Mode :: enum u8 { Opaque, Mask, Blend }

Evaluated_Material :: struct {
	name: string,
	base_color: [3]f32, // linear RGB multiplying albedo and optional vertex tint
	opacity: f32,
	roughness: f32,
	metallic: f32,
	alpha_mode: Evaluated_Alpha_Mode,
	alpha_cutoff: f32,
	two_sided: bool,
	use_vertex_color: bool,
	iris_uv: [3]f32, // atlas center and radius, zero radius on surfaces without a cornea
	iris_gain: [3]f32, // tint relative to the source iris in linear light
	albedo: Evaluated_Texture, // sRGB with linear alpha, width zero for absent maps
	orm: Evaluated_Texture,    // linear AO, roughness and metallic
	normal: Evaluated_Texture, // linear tangent space
	normal_scale: f32,
}

Actor_Measurements :: struct {
	stature_mm: f32,
	shoulder_breadth_mm: f32,
	chest_girth_mm: f32,
	waist_girth_mm: f32,
	hip_girth_mm: f32,
	head_height_mm: f32,
	eye_spacing_mm: f32,
}

Eval_Report :: struct {
	valid: bool,
	vertex_count: int,
	triangle_count: int,
	bone_count: int,
	morph_count: int,
	measurements: Actor_Measurements,
	warnings: [dynamic]string,
}

Evaluated_Actor :: struct {
	name: string,
	species: Species_Kind,
	archetype: Archetype_Kind,
	body_mesh: geom.Mesh_Buffer, // skinned render mesh (skin + eyes + oral sub-slots)
	body_skin_joints: [dynamic][4]u8,
	body_skin_weights: [dynamic][4]u8,
	body_joints8: [dynamic][8]u16,
	body_weights8: [dynamic][8]u8,
	hair_mesh: geom.Mesh_Buffer, // optional sculpted or hair-card mesh (empty if Hair_Kind.None)
	hair_color: [3]f32, // linear tint of untextured hair
	hair_is_cards: bool,
	hair_albedo: Evaluated_Texture, // populated for card hair (alpha mask in A) or 2K PBR sculpted hair
	hair_normal: Evaluated_Texture, // optional tangent-space normal for sculpted hair
	hair_orm: Evaluated_Texture,    // optional ORM for sculpted hair
	joints: [dynamic]Evaluated_Joint,
	morphs: [dynamic]Evaluated_Morph,
	sockets: [dynamic]Socket_Def,
	skin_albedo: Evaluated_Texture,    // 2K (or configurable size) sRGB RGBA8
	skin_roughness: Evaluated_Texture, // linear roughness in G, AO in R
	skin_normal: Evaluated_Texture,    // tangent-space normal RGBA8
	report: Eval_Report,
	materials: [dynamic]Evaluated_Material, // indexed by body_mesh.materials when present
}

evaluated_materials_destroy :: proc(materials: ^[dynamic]Evaluated_Material) {
	for mat in materials^ {
		delete(mat.name, materials^.allocator)
		delete(mat.albedo.rgba8)
		delete(mat.orm.rgba8)
		delete(mat.normal.rgba8)
	}
	delete(materials^)
	materials^ = nil
}

evaluated_actor_destroy :: proc(a: ^Evaluated_Actor) {
	if a == nil {return}
	evaluated_materials_destroy(&a.materials)
	allocator := a.joints.allocator
	if allocator.procedure != nil {
		delete(a.name, allocator)
		for j in a.joints {delete(j.name, allocator)}
		for s in a.sockets {delete(s.name, allocator); delete(s.bone, allocator)}
		for m in a.morphs {delete(m.name, allocator); delete(m.positions); delete(m.vertices)}
	}
	delete(a.morphs); delete(a.joints); delete(a.sockets); delete(a.report.warnings)
	delete(a.body_skin_joints); delete(a.body_skin_weights)
	delete(a.body_joints8); delete(a.body_weights8)
	geom.mesh_buffer_destroy(&a.body_mesh); geom.mesh_buffer_destroy(&a.hair_mesh)
	delete(a.hair_albedo.rgba8); delete(a.hair_normal.rgba8); delete(a.hair_orm.rgba8)
	delete(a.skin_albedo.rgba8)
	delete(a.skin_roughness.rgba8); delete(a.skin_normal.rgba8)
	a^ = {}
}
