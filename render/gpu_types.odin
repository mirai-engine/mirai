package mirai_render

import "mirai:asset"
import mm "mirai:std/math"
import "mirai:render/abi"
import "mirai:rhi"

// CPU mirrors of shaders/include/common.slang. The generated shaders_gen.odin
// asserts the size and the offset of each field of those it shares, as Slang
// lays them out: a change on either side fails the build instead of
// corrupting GPU data.
Mat4 :: matrix[4, 4]f32
Vec2 :: [2]f32
Vec3 :: [3]f32
Vec4 :: [4]f32

Gpu_Frame :: struct {
	view, proj, view_proj, inv_view_proj, prev_view_proj: Mat4, // from the eye: camera_position, prev_eye for prev_view_proj
	view_proj_unjittered: Mat4,
	camera_position: Vec4, // w = near
	camera_forward:  Vec4, // w = far
	sun_direction:   Vec4, // w = 0: no sun; 1: active; SUN_UNSHADOWED: active, and it casts no shadows
	sun_color:       Vec4, // above the air of an atmosphere; w = the angular radius of its disc in the sky, radians; 0: it is not seen
	sky_color:       Vec4, // rgb the luminance of the sky, render units; w the light scale, render units per nit
	background:      Vec4, // rgb shown where no geometry is visible, render units (with an image, what multiplies it); w = 1: instead of the sky
	frustum:         [6]Vec4,
	resolution:      Vec2,
	inv_resolution:  Vec2,
	frame_index:     u32,
	instance_count:  u32,
	debug_view:      u32,
	indirect:        f32,  // what multiplies the light the surroundings give, where a view or a medium takes it (scene_set_indirect)
	exposure:        f32,  // the scene-linear value of one render unit, as a frame before exposed the view
	own:             u32,  // bits 0-7: 1 + the local slot whose body (INSTANCE_FLAG_OWNED) is the view's own, 0: none; FRAME_OWN_VIEWMODEL: it draws its viewmodel; bits 16-31: how much of it the view fades out, unorm
	flags:           u32,
	ground:          [3]f32, // xy where the first chunk of the table of the color of the ground starts along x and z, relative to the origin; z chunks a metre (ground.odin)
	jitter:          Vec4, // xy current jitter (render pixels), zw previous
	texturing:       Vec4, // x mip bias of rasterized material textures, y the samples of the material sampler along the longer axis of a footprint
	time: Vec4, // current seconds, previous seconds, frame dt, reserved
	// The ray of the pixel at uv: a point at linear depth d along it is
	// (eye_origin + eye_du * u + eye_dv * v) + d * (ray_origin + ray_du * u + ray_dv * v).
	eye_origin, eye_du, eye_dv: Vec4,
	ray_origin, ray_du, ray_dv: Vec4,
	eye:              Vec4, // the eye as a point (xyz, 1), or the direction towards it (xyz, 0) for a parallel projection
	depth_plane:      Vec4, // linear depth of a world point: dot(xyz, point) + w
	prev_depth_plane: Vec4,
	prev_eye:         Vec4, // xyz the eye prev_view_proj takes points from
	clip_plane:       Vec4, // world plane nothing is drawn behind; zero: none
	footprint:        Vec2, // width of a pixel at depth 0, and what it grows by per unit of depth
	layers:           u32,  // bits 0-15: the layers the view draws; bits 16-31: those of its own body it does not draw
	ground_table:     u32,  // the table of the color of the ground in the texture table; 0: none
	sky_map:          Vec4, // x = the image of the sky in the texture table, y = 1 for an atmosphere lit by the sun, z = its last level, w = 1 with an image
	sky_orientation:  Vec4, // the turn of the sky, a quaternion (xyz, w)
	sky_from:         Vec4, // rgb the luminance a change of the sky comes from (render units), a how much of it still shows
	sky_from_map:     Vec4, // the image it comes from, as sky_map
	background_map:   Vec4, // the image of the background, as sky_map; y = 1 when what reflects the sky shows the background
	tint:             Vec4, // rgb what the image is multiplied by before the display
	air:              Gpu_Air, // the air of an atmosphere (sky_map.y), with sun_color the light of the sun above it
	origin:           [4]i32, // xyz what every place of the frame is relative to (origin.odin), in steps of ORIGIN_STEP
	detail_eye:       Vec4, // where the levels of detail are chosen from (xyz) and its near plane (w): the eye of the view, or that of Frame_Detail
	detail_footprint: Vec4, // xy the footprint of a pixel of that eye, as footprint; zw 0
	cut:              Vec4, // x the pixels the error of a level may span (Settings.geometry_detail); y the pixels across below which a copy is gone (Settings.object_size); z metres within which the wind moves what sways (Settings.wind_distance); w 0
	batches:          [4]u32, // the batches drawn: x their instance slots, y the first word of their group table in the pool of words, z how many
	sun_shares:       Vec4, // x what of the light of the sun the surroundings give back, y what of it media scatter (Sun_Desc.indirect and scattering); zw 0
	pad0:             [2]u32,
	dynamic_lights:   [4]u32, // the lights an extension writes on the GPU (frame_dynamic_lights): x the index of their header in the buffer of the lights, 0: none; y the most of them; z the index of the first; w 0
}
SUN_UNSHADOWED   :: abi.SUN_UNSHADOWED

// A nested view in the constants of its view (Nested_View of common.slang),
// which follow Gpu_Frame in a generation of shaders that has them.
Gpu_Nested :: struct {
	to_world:            [3]Vec4,
	from_world_previous: [3]Vec4,
	eye:                 Vec4,
	opening:             Vec4, // the plane its pixels are seen through, in the world of the view; zero: none known
}

FRAME_FLAG_STUDIO       :: abi.FRAME_FLAG_STUDIO
FRAME_FLAG_GRID         :: abi.FRAME_FLAG_GRID
FRAME_FLAG_NESTED       :: abi.FRAME_FLAG_NESTED

// A whole vertex, which thumbnails and previews upload for themselves; the
// scene keeps its vertices in levels (Gpu_Level).
Gpu_Vertex :: struct {
	position: Vec3,
	normal:   u32, // octahedral snorm16x2
	uv:       Vec2,
	color:    u32, // rgba8
	material: u32, // row of the material table, high bits carry source slot
	uv1:      Vec2,
	tangent:  u32, // std/math tangent_pack
}

// The geometry of the scene is in three buffers (geometry.odin). The words of
// the geometry hold the streams of each level of each mesh that is there
// (geometry.slang) and the posed vertices of skinned and deformed meshes
// (Gpu_Posed_Vertex, by the number of the vertex in its mesh). The indices are
// of 16 bits, each of a vertex of its level. The pool of words holds the
// material of each slot of each mesh, what instances alone show and the
// instances of the batches.
PLACE_WORDS :: abi.PLACE_WORDS
SKIN_WORDS :: abi.SKIN_WORDS

// A vertex of a skinned or deformed mesh where it is now: in the space of
// the mesh, unquantized.
Gpu_Posed_Vertex :: abi.Gpu_Posed_Vertex
POSED_WORDS :: abi.POSED_WORDS

// A chain of levels of a mesh (asset.Mesh_Chain). A place of the mesh is
// corner + unit * span, unit what its vertices hold.
Gpu_Chain :: struct {
	corner:       Vec3,
	span:         f32, // metres of the side of its grid
	bounds_min:   Vec3, // of every level, in the space of the mesh
	first_level:  u32,
	bounds_max:   Vec3,
	level_count:  u32,
	uv:           Vec4, // the lowest corner and the size of the box of its uvs
	uv1:          Vec4,
	flags:        u32, // CHAIN_FLAG_*
	first_number: u32, // the number of its first vertex, of its finest level
	detail:       f32, // the finest level it draws, between two while one that loaded arrives
	pad0:         u32,
}
#assert(size_of(Gpu_Chain) == 96)
// A level of a chain: where its vertices and its indices are, while they are there.
Gpu_Level :: struct {
	word:         u32, // of its streams in the words of the geometry
	vertex_count: u32,
	first_index:  u32,
	index_count:  u32,
	error:        f32,
	spread:       f32,
	first_number: u32, // the number of its first vertex
	parts:        u32, // of its words, the boxes of its parts; 0: it has none
}
#assert(size_of(Gpu_Level) == 32)

// The copies of an instance (one) or of a batch, of one slot of one chain (cull.odin).
Gpu_Cull_Item :: struct {
	base:     u32, // the instance, or the slot of the first instance of the batch
	count:    u32, // of copies; 0: no item
	chain:    u32,
	draw:     u32, // of its finest level; those of the others follow
	material: u32, // the row of its slot
	flags:    u32, // ITEM_*
	pad0, pad1: u32,
}
// A run of triangles of a level drawn by one class of pipeline.
Gpu_Cull_Draw :: struct {
	level:       u32, // row of the levels
	first:       u32, // of the indices of the level
	index_count: u32,
	draw_class:  u32, // CLASS_*
}
// What the cull leaves of a copy it draws (copy.slang).
Gpu_Copy :: struct {
	world:    [3]Vec4,
	instance: u32,
	material: u32,
	chain:    u32,
	shape:    u32,
	uv:       Vec4,
	places, attributes, colors, tint: u32,
	emission, given, uv1, pad0: u32,
}
#assert(size_of(Gpu_Copy) == 112)
Gpu_Listed :: struct {
	copy, word, shape, triangle: u32,
}
// What a view draws in an order of its own (entries.odin).
Gpu_Entry :: struct {
	instance: u32,
	chain:    u32,
	draw:     u32, // of its finest level
	material: u32, // the row it is drawn with
	base:     u32, // the row its instance shows there
	flags:    u32, // ENTRY_*
	pad0, pad1: u32,
}

Gpu_Instance :: struct {
	world:      [3]Vec4,
	world_inv:  [3]Vec4,
	prev_world: [3]Vec4,
	meta:       [4]u32, // mesh (INSTANCE_MESH_MASK), material in place of the slots' (GPU_NONE: theirs), object id (low bits), flags
	bounds_min: Vec3,
	pad0:       u32,
	bounds_max: Vec4,
	wet:        f32,    // 0 dry to 1 soaked, which the materials read (scene_set_instance_wet)
	material_values: u32, // 1 + the word of the index pool where what it alone shows starts (instance_own_give): its tint, its emission, the rows of its slots and what it gives over the rows of its materials; 0: its mesh as it is, untinted
	colors:     u32,    // its own color of each vertex of its mesh in the vertex pool, by index in the mesh (scene_set_instance_colors)
	color_count: u32,   // the vertices of its mesh; 0: the colors of the mesh
}
#assert(size_of(Gpu_Instance) % 16 == 0)
GPU_NONE :: max(u32)
INSTANCE_MESH_MASK :: abi.INSTANCE_MESH_MASK
// meta.x bit 26: the instance casts no shadow (Instance_Desc.shadowless).
INSTANCE_UNSHADOWED :: abi.INSTANCE_UNSHADOWED
INSTANCE_FLAG_GLASS :: abi.INSTANCE_FLAG_GLASS
// meta.x bit 28: a slot of the instance is a decal: it is in the decals of
// the scene (decals.odin), whose order changes with its mesh and materials.
INSTANCE_FLAG_DECAL :: abi.INSTANCE_FLAG_DECAL
INSTANCE_FLAG_HIDDEN :: abi.INSTANCE_FLAG_HIDDEN
// Hidden only because it cannot be drawn yet: its transform has no inverse
// (a zero scale, or not finite) or the geometry of its mesh still goes to the
// GPU (geometry_uploads.odin). Nothing of it is drawn, outlined or traced
// until a move gives it one and its mesh is there (the CPU reads it).
INSTANCE_FLAG_COLLAPSED :: abi.INSTANCE_FLAG_COLLAPSED
// Bits 8-12: outline level (0 none; see HIGHLIGHT_LEVELS), drawn in the
// outline mask and outlined after tonemapping.
INSTANCE_HIGHLIGHT_SHIFT :: abi.INSTANCE_HIGHLIGHT_SHIFT
INSTANCE_HIGHLIGHT_MASK :: u32(31) << INSTANCE_HIGHLIGHT_SHIFT
// Some triangles of the instance have a masked or blended material.
INSTANCE_FLAG_ALPHA_TESTED :: abi.INSTANCE_FLAG_ALPHA_TESTED
// The instance tint replaces vertex colors for every material consumer.
INSTANCE_FLAG_UNIFORM_COLOR :: abi.INSTANCE_FLAG_UNIFORM_COLOR
// Every material of the instance is blended or a decal: it has nothing for
// the G-buffer and casts no shadow.
INSTANCE_FLAG_BLENDED :: abi.INSTANCE_FLAG_BLENDED

// Some of the triangles of the instance are blended: seeing it turns on the
// glass passes.
INSTANCE_FLAG_TRANSLUCENT :: abi.INSTANCE_FLAG_TRANSLUCENT
// Bit 13: the instance is of the body of a local player, whose slot is in bits 14-15: a
// view of that slot (Gpu_Frame.own) fades it out and leaves out the layers it does not draw of it.
INSTANCE_FLAG_OWNED :: abi.INSTANCE_FLAG_OWNED
INSTANCE_VIEWMODEL :: abi.INSTANCE_VIEWMODEL
OWNER_SLOTS :: 4 // the local slots the owner of an instance names, in its two bits
INSTANCE_OWNER_SHIFT :: abi.INSTANCE_OWNER_SHIFT
// Bits 16-31: the layers the instance is in. A view draws those that share one with its own.
INSTANCE_LAYERS_SHIFT :: abi.INSTANCE_LAYERS_SHIFT
LAYERS_ALL :: u32(0xffff)

// Hidden but outlined: only the highlight mask draws it (the CPU reads it).
INSTANCE_FLAG_OUTLINE_ONLY :: abi.INSTANCE_FLAG_OUTLINE_ONLY

// Whether the highlight mask draws an instance: highlighted, and shown or
// outline only and not collapsed.
highlight_drawn :: proc "contextless" (flags: u32) -> bool {
	return flags & INSTANCE_HIGHLIGHT_MASK != 0 && (flags & INSTANCE_FLAG_HIDDEN == 0 || flags & (INSTANCE_FLAG_OUTLINE_ONLY | INSTANCE_FLAG_COLLAPSED) == INSTANCE_FLAG_OUTLINE_ONLY)
}

Gpu_Mesh :: struct {
	chain_first:   u32,
	chain_count:   u32,
	slot_word:     u32, // the material word of each of its slots in the pool of words: row, and source slot << 24
	slot_count:    u32,
	posed_word:    u32, // where it is posed, POSED_WORDS a vertex, by the numbers of those of its finest levels; GPU_NONE: as its levels
	previous_word: u32, // where it was posed in the frame before
	part_word:     u32, // posed with its part collapsed, then where that was; GPU_NONE: none
	part_layers:   u32, // of its part: a view that does not draw them draws those vertices
	bounds_min:    Vec3,
	posed_level:   u32, // the level of its chains that is posed
	bounds_max:    Vec3,
	number_count:  u32, // the vertices of its finest levels
}
#assert(size_of(Gpu_Mesh) == 64)

// What an instance alone shows, which the shaders read at a point of it: its
// tint, its emission, the row of each slot of its mesh it shows another
// material in, and what it gives over the rows of its materials. It costs the
// instance its words in the index pool, none when it shows its mesh as it
// is, and no row of the material table.
INSTANCE_VALUES_MAX :: abi.INSTANCE_VALUES_MAX
INSTANCE_VALUES_HEADER :: abi.INSTANCE_VALUES_HEADER
INSTANCE_ROW_WORDS :: abi.INSTANCE_ROW_WORDS
// What an instance is given of them: the words of a row that differ from the
// table's, from which the renderer makes the row as the instance shows it.
INSTANCE_VALUE_COUNT_SHIFT :: 16
Instance_Material_Value :: struct {
	row:   u32,    // of the material table: the words are for the points of the instance that show it
	word:  u32,    // the first word of the row (Gpu_Material_Row) it gives; from INSTANCE_VALUE_COUNT_SHIFT, how many from it
	words: [4]u32, // in place of those of the row
}
Instance_Material_Values :: struct {
	count:   u32,
	fade:    f32, // how much of the instance it fades out, 0 none to 1 all: the opacity of its blended rows, by a pattern the rest
	entries: [INSTANCE_VALUES_MAX]Instance_Material_Value,
}
// What an instance alone shows beside those values: zero slots show the rows of its mesh.
Instance_Own :: struct {
	tint:     Vec3,
	emission: Vec3,
	slots:    [asset.MESH_MAX_SLOTS]u32, // row+1 per source slot; zero inherits
}
// What of it a write changed.
Instance_Change :: enum u8 {Tint, Emission, Slots, Values}
Instance_Changes :: bit_set[Instance_Change;u8]

// uv' = linear * uv + offset: the transform of the material and that of the
// map, composed.
Gpu_Material_Map_Transform :: struct {linear:Vec4,offset:Vec2,uv_set:u32,pad0:f32}
// The occlusion texture of a material whose occlusion is read from its metallic-roughness sample.
GPU_OCCLUSION_PACKED :: 0xFFFFFFFE

// The values of a row of the material table that shading holds by value.
// A texture is an index of the texture table, GPU_NONE for none.
Gpu_Material :: struct {
	base_color:           Vec3,
	opacity:              f32,
	emission:             Vec3, // by emission_mode: luminance in nits, or the exposed value
	normal_scale:         f32,
	roughness:            f32,
	metallic:             f32,
	occlusion_strength:   f32,
	alpha_cutoff:         f32,
	specular_color:       Vec3, // multiplies the dielectric F0 of its IOR
	specular_factor:      f32,
	transmission:         f32,
	ior:                  f32,
	thickness:            f32,
	attenuation_distance: f32,
	attenuation_color:    Vec3,
	alpha_mode:           u32, // asset.Alpha_Mode; a transmissive material is drawn blended unless masked or additive
	layers:               u32, // asset.Material_Layers: which blocks of the row it reads
	emission_mode:        u32, // asset.Emission_Mode
	program_id:           u32,
	textures:             [asset.Material_Map_Kind]u32,
	two_sided:            u32, // 1: seen from behind too, its normal turned to the viewer; 0: its back faces are not drawn. MATERIAL_UV1: a map of it reads the second uv set
	row:                  u32, // shaders write the index they fetched it by; the CPU leaves it zero
}

// Of Gpu_Material.two_sided.
@(private)
MATERIAL_UV1 :: u32(2)

// The blocks of a row read only when the bit of their layer is set.
Gpu_Material_Coat :: struct {
	color:        Vec3,
	weight:       f32,
	roughness:    f32,
	ior:          f32,
	normal_scale: f32,
}
Gpu_Material_Fuzz :: struct {
	color:     Vec3,
	weight:    f32,
	roughness: f32,
}
Gpu_Material_Anisotropy :: struct {
	amount:   f32,
	rotation: Vec2, // cosine and sine
}
Gpu_Material_Diffuse_Transmission :: struct {
	color:  Vec3,
	weight: f32,
}
Gpu_Material_Subsurface :: struct {
	color:  Vec3, // the share of radius each channel spreads over
	weight: f32,
	radius: f32, // metres
}
Gpu_Material_Stylized :: struct {
	shade:    Vec3, // what it takes of the light around
	softness: f32,  // the width of its terminator in the cosine
}
// What a solid of glass scatters of what it stops (asset.Material_Info.scatter_color).
Gpu_Material_Volume :: struct {
	scatter:  Vec3,
	flags:    u32, // MATERIAL_PROGRAM_* bits of what its program does (changing, abi.Program.reads: no pass keeps what a ray found of it); of a decal, what it writes and its order (MATERIAL_DECAL_SHIFT, MATERIAL_DECAL_ORDER_SHIFT)
}

Gpu_Material_Blocks :: struct {
	coat:                 Gpu_Material_Coat,
	fuzz:                 Gpu_Material_Fuzz,
	anisotropy:           Gpu_Material_Anisotropy,
	diffuse_transmission: Gpu_Material_Diffuse_Transmission,
	subsurface:           Gpu_Material_Subsurface,
	stylized:             Gpu_Material_Stylized,
}
#assert(size_of(Gpu_Material) == abi.MATERIAL_WORDS * size_of(u32))
#assert(size_of(Gpu_Material_Blocks) == abi.MATERIAL_BLOCK_WORDS * size_of(u32))
#assert(offset_of(Gpu_Material_Row, custom_params) == abi.MATERIAL_PARAMETERS_WORD * size_of(u32))

// A row of the material table: the values, then what shading fetches at
// the point that uses it.
Gpu_Material_Row :: struct {
	using shared:   Gpu_Material,
	using blocks:   Gpu_Material_Blocks,
	volume:         Gpu_Material_Volume,
	map_transforms: [asset.Material_Map_Kind]Gpu_Material_Map_Transform,
	pad0:           [abi.MATERIAL_PARAMETERS_WORD - (abi.MATERIAL_WORDS + abi.MATERIAL_BLOCK_WORDS + 4 + 8 * len(asset.Material_Map_Kind))]u32, // a device loads what follows four words at once
	custom_params:  [16]Vec4,
}

Gpu_Light :: struct {
	position_range:  Vec4,
	color_intensity: Vec4,
	direction_cone:  Vec4, // spot: direction and cos(half-angle); a rectangle: the side it lights, w = GPU_LIGHT_RECT; w = GPU_LIGHT_POINT for the others
	size:            Vec4, // x the radius of the sphere or the capsule, metres; y half the segment of a capsule, or half the width of a rectangle; z half its height, or the bits of a spot (light_spot_bits): the right of the texture it projects and the share of its half-angle it shines whole within; w the bits of its image (light_image): the texture it projects, or the material row whose emission a rectangle shows (0: none)
	axis:            Vec4, // xyz along the segment of a capsule, or the width of a rectangle; w the shares of its light (light_shares)
}
GPU_LIGHT_POINT :: abi.GPU_LIGHT_POINT
GPU_LIGHT_RECT :: abi.GPU_LIGHT_RECT
GPU_LIGHT_TEXTURE :: abi.GPU_LIGHT_TEXTURE

// The arguments of a draw indirect without indices, as Vulkan and Metal read them.
Gpu_Draw :: struct {
	vertex_count, instance_count, first_vertex, first_instance: u32,
}
#assert(size_of(Gpu_Draw) == 16)

// What the cull of a view counts, in words of the buffer of its state (CULL_* of render/abi).
Gpu_Cull_State :: struct {
	single_dispatch:    [3]u32,
	singles:            u32,
	chunk_dispatch:     [3]u32,
	chunks:             u32,
	pick_dispatch:      [3]u32,
	picks:              u32,
	late_dispatch:      [3]u32,
	late_picks:         u32,
	candidate_dispatch: [3]u32,
	candidates:         u32,
	copies:             u32, // past the capacity too
	listed:             u32,
	probe, probe_level: u32, // of the instance probed (CULL_PROBE)
	draws, drawn, triangles: u32, // of both phases: draws, copies and triangles drawn
	pad2:               u32,
	large_dispatch:     [3]u32,
	larges:             u32,
}
#assert(size_of(Gpu_Cull_State) == abi.CULL_STATE_WORDS * size_of(u32))
#assert(offset_of(Gpu_Cull_State, chunk_dispatch) == abi.CULL_CHUNK_DISPATCH * size_of(u32))
#assert(offset_of(Gpu_Cull_State, pick_dispatch) == abi.CULL_PICK_DISPATCH * size_of(u32))
#assert(offset_of(Gpu_Cull_State, late_dispatch) == abi.CULL_LATE_DISPATCH * size_of(u32))
#assert(offset_of(Gpu_Cull_State, candidate_dispatch) == abi.CULL_CANDIDATE_DISPATCH * size_of(u32))
#assert(offset_of(Gpu_Cull_State, copies) == abi.CULL_COPIES * size_of(u32))
#assert(offset_of(Gpu_Cull_State, probe) == abi.CULL_PROBE * size_of(u32))
#assert(offset_of(Gpu_Cull_State, listed) == abi.CULL_LISTED * size_of(u32))
#assert(offset_of(Gpu_Cull_State, large_dispatch) == abi.CULL_LARGE_DISPATCH * size_of(u32))
#assert(offset_of(Gpu_Cull_State, draws) == abi.CULL_STATS * size_of(u32))
DEPTH_PYRAMID_BATCH :: abi.DEPTH_PYRAMID_BATCH


// The parameters of a post-process effect (Post_Parameters of common.slang).
Gpu_Post_Parameters :: struct {program,exposed,outlined:u32,fade:f32,values:[16]Vec4}
