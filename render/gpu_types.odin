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
	sun_direction:   Vec4, // w = 0: no sun; 1: active; SUN_UNSHADOWED: active, and no ray goes to it
	sun_color:       Vec4, // above the air of an atmosphere; w = the angular radius of its disc in the sky, radians; 0: it is not seen
	sky_color:       Vec4, // rgb sky luminance in render units or atmospheric tint; w the light scale, render units per nit
	background:      Vec4, // rgb shown where no geometry is visible, render units (with an image, what multiplies it); w = 1: instead of the sky
	frustum:         [6]Vec4,
	volume_cascades: [2 * VOLUME_CASCADES_MAX]Vec4, // xyz the place of the probe at the lowest corner of each cascade, relative to the origin, w its spacing
	volume_counts:   [4]u32, // xyz probes of a cascade along each axis, w cascades
	volume_atlas:    [4]u32, // x probes per atlas row, y irradiance tile, z distance tile, w first gloss row, zero without probes
	resolution:      Vec2,
	inv_resolution:  Vec2,
	frame_index:     u32,
	light_nodes:     u32,
	instance_count:  u32,
	debug_view:      u32,
	indirect:        f32,  // what multiplies the light of the probe volume, or of the sky without GI, where a view or a medium takes it (scene_set_indirect)
	exposure:        f32,  // the scene-linear value of one render unit, as a frame before exposed the view
	own:             u32,  // bits 0-7: 1 + the local slot whose body (INSTANCE_FLAG_OWNED) is the view's own, 0: none; bits 16-31: how much of it the view fades out, unorm
	flags:           u32,
	shadowless_lights: u32, // the root of the tree of the local lights that cast no shadows, which ends at light_nodes; 0: none (light_tree_shadowless)
	ground:          [3]f32, // xy where the first chunk of the table of the color of the ground starts along x and z, relative to the origin; z chunks a metre (ground.odin)
	jitter:          Vec4, // xy current jitter (render pixels), zw previous
	texturing:       Vec4, // x mip bias of rasterized material textures
	screen:          Vec4, // xy what the view draws of its targets at the internal resolution, resolution over their size (target_share); zw the resolution the frame before drew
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
	ground_slabs:     Vec4, // x where its first slab starts along y, relative to the origin; y slabs a metre, 0: none (ground.odin)
	sky_map:          Vec4, // x = the image of the sky in the texture table, y = 1 for an atmosphere lit by the sun, z = its last level, w = 1 with an image
	sky_orientation:  Vec4, // the turn of the sky, a quaternion (xyz, w)
	sky_from:         Vec4, // rgb as sky_color, a how much of it still shows
	sky_from_map:     Vec4, // the image it comes from, as sky_map
	background_map:   Vec4, // the image of the background, as sky_map; y = 1 when what reflects the sky shows the background
	tint:             Vec4, // rgb what the image is multiplied by before the display; w the Display_Transform of the view
	air:              Gpu_Air, // the air of an atmosphere (sky_map.y), with sun_color the light of the sun above it
	origin:           [4]i32, // xyz what every place of the frame is relative to (origin.odin), in steps of ORIGIN_STEP
	scene_box:        [2]Vec4, // xyz the lowest corner of what rays meet, relative to the origin, then the highest; low above high: nothing
	volume_cells:     [2 * VOLUME_CASCADES_MAX][4]i32, // xyz world corner, w packed bytes of wrapped xyz and level
	volume_split:     Vec4, // bisector, positive in the second focus, zero with one focus
	volume_second:    Vec4, // xyz second center, w 1 when active
	volume_center:    Vec4, // xyz where the cascades centre, relative to the origin, which moves on smoothly as they step a cell at a time
	detail_eye:       Vec4, // where the levels of detail are chosen from (xyz) and its near plane (w): the eye of the view, or that of Frame_Detail
	detail_footprint: Vec4, // xy as footprint, zw mean extinction (1/m) and its reach (m)
	cut:              Vec4, // x the error in pixels the cut of the levels of the meshes allows (Settings.lod_error_pixels); 0 draws level 0. y the pixels across below which an instance is not rasterized (Settings.instance_min_pixels); 0 draws every one. z and w the radii in metres of ambient wind and timed vertex programs respectively, 0 disables each
	batches:          [4]u32, // the batches drawn: x their instance slots, y the first word of their group table in the u32 pool, z how many, w how many rays meet
	moved:            [4]u32, // what casts shadows and changed since the frame before (Occluder_Changes): x the boxes of moved_boxes, y the lights of moved_lights, z MOVED_* bits, w scattering changes
	moved_boxes:      [OCCLUDER_CHANGES_MAX][2]Vec4, // low (w: the instance, as bits; OCCLUDERS_MANY: several) and high, relative to the origin
	moved_lights:     [LIGHT_MOVES_MAX / 4][4]u32,
	scatter_changes:  [LIGHT_MOVES_MAX]Vec4, // xyz center, w range before or after a light edit
	sun_shares:       Vec4, // x what of the light of the sun the probes gather, y what of it media scatter (Sun_Desc.indirect and scattering), z what of the light of the sky lights the scene (1 - Environment.sky_dimmed); w 0
	light_grid:       Vec4, // first cell's minimum corner in xyz, metres per cell in w
	light_cells:      [4]u32, // xyz grid dimensions, w shadowed table rows before the weights
	dynamic_lights:   [4]u32, // the lights an extension writes on the GPU (frame_dynamic_lights): x the index of their header in the buffer of the lights, 0: none; y the most of them; z the index of the first; w 0
	vertex_programs:  [abi.VERTEX_PROGRAM_TABLE][4]u32, // of each 64 Surface programs by id, xy a bit each whose function vertex moves the batches drawn, its stages made; z how many programs before them do (vertex_program_table); w 0
	mask_programs:    [abi.MASK_PROGRAM_SLOTS / 4][4]u32, // the ids of the Surface programs that cut their masked materials in raster bins of their own (mask_programs_update), by slot, then 0
	sun_maps:         [4]u32, // x the levels of the sun the view drew this frame, the finest first (shadow_atlas_pass), 0: none
	sun_map_rows:     [abi.SUN_MAP_ROWS][4]u32,
	media:            Gpu_Media, // the bodies of media of the frame (frame_media), relative to the origin
}

// A body of a medium in the constants of a view (Media_Body of common.slang).
Gpu_Media_Body :: struct {
	surface: Vec4,    // x the height of its still surface, y m its waves reach over it; z the share of diffuse light its top lets in; w the index of refraction of its top
	loss:    Vec4,    // rgb 1/m it takes of each colour; w the share of that diffuse light coming down takes
	albedo:  Vec4,    // rgb scattering albedo, w the share scattered forward
	map_place: Vec4,  // of its maps: xy their lowest corner (x, z), zw 1 over their size
	maps:    [4]u32,  // in the texture table, abi.MEDIA_MAP_NONE without: x Media_Map.loss, y Media_Map.scatter; zw 0
}
#assert(size_of(Gpu_Media_Body) == 80)

// Where a body is, or a dry room, which takes the bodies of lower priority out of where it is (Media_Place of common.slang).
Gpu_Media_Place :: struct {
	to_box: [3]Vec4, // rows: from the place of the frame to its box, whose sides are 1
	room:   Vec4,    // x media_fill; y the height of its still surface, of a dry room the height its air starts at; z 1 + the body, 0 a dry room; w 0
}
#assert(size_of(Gpu_Media_Place) == 64)

// A zone of the water in the constants of a view (Media_Zone of common.slang).
Gpu_Media_Zone :: struct {
	volume:  abi.Gpu_Volume, // from the place of the frame
	loss:    Vec4, // as Gpu_Media_Body
	scatter: Vec4, // rgb 1/m of each colour it scatters; w how much of the sun pattern it keeps
	light:   Vec4, // x what the light of the sun is times in it, y the light around of the sky; zw 0
}

// The bodies of media of a view and the pattern the sun takes under them (Media_Frame of common.slang).
Gpu_Media :: struct {
	counts:           [4]u32, // x bodies, in priority order; y 1 + the body the pattern lies under, z 1 + the body of the band, 0 none; w MEDIA_SHAFTS_EVEN
	pattern_textures: [4]u32, // in the texture table: the planes 0 to 3 and 4 of the pattern, then of what scales it over a square
	pattern_map:      Vec4,   // x texels a metre, yz the texel of the origin, w strength
	pattern_varied:   Vec4,   // of its second reading: xy the texel of the origin where the turned grid repeats, zw the origin in turns of the patches
	pattern_depths:   Vec4,   // m under the surface of its planes 0 to 3
	pattern_more:     Vec4,   // x of plane 4; y m of the patches (0 one reading); z texels across; w m from the eye of the view the bodies are clear to it (frame_eye_medium)
	pattern_local:    Vec4,   // of the square what scales it covers: xy its lowest corner, z m across (0 none)
	band:             Vec4,   // of the square of the band of the waves: xy its lowest corner, z m across (0 none); w m the waves reach
	band_texture:     [4]u32, // x in the texture table; y a bit for each zone, in the order they apply, and over 16 bits for each the view can meet; z 1 when some body has maps; w places
	bodies:           [abi.MEDIA_BODIES]Gpu_Media_Body,
	places:           [abi.MEDIA_BODIES + abi.MEDIA_CUTS]Gpu_Media_Place, // of the bodies and the dry rooms, in priority order
	zones:            [abi.MEDIA_ZONES]Gpu_Media_Zone,
}
SUN_UNSHADOWED   :: abi.SUN_UNSHADOWED
MOVED_SUN        :: abi.MOVED_SUN // the sun moved further than its radius, or came on
MOVED_LIGHTS_ALL :: abi.MOVED_LIGHTS_ALL // more lights moved than moved_lights holds: each counts as moved

// A nested view in the constants of its view (Nested_View of common.slang),
// which follow Gpu_Frame in a generation of shaders that has them.
Gpu_Nested :: struct {
	to_world:            [3]Vec4,
	from_world_previous: [3]Vec4,
	eye:                 Vec4,
	opening:             Vec4, // the plane its pixels are seen through, in the world of the view; zero: none known
	clusters:            [4]u32, // x its first cluster in the visible list (visible_region)
}

FRAME_FLAG_GI           :: abi.FRAME_FLAG_GI
FRAME_FLAG_GI_GIVEN     :: abi.FRAME_FLAG_GI_GIVEN
FRAME_FLAG_HW_RT        :: abi.FRAME_FLAG_HW_RT
FRAME_FLAG_STUDIO       :: abi.FRAME_FLAG_STUDIO
FRAME_FLAG_GRID         :: abi.FRAME_FLAG_GRID
FRAME_FLAG_MOTION       :: abi.FRAME_FLAG_MOTION
FRAME_FLAG_SWAY         :: abi.FRAME_FLAG_SWAY
FRAME_FLAG_NESTED       :: abi.FRAME_FLAG_NESTED

// A whole vertex, which thumbnails and previews upload for themselves; the
// scene keeps its vertices in clusters (Gpu_Cluster).
Gpu_Vertex :: struct {
	position: Vec3,
	normal:   u32, // octahedral snorm16x2
	uv:       Vec2,
	color:    u32, // rgba8
	material: u32, // row of the material table, high bits carry source slot
	uv1:      Vec2,
	tangent:  u32, // std/math tangent_pack
}

// The geometry of the scene is in two pools of u32 words. The vertex pool
// holds the block of each page of each mesh (asset.mesh_page_layout: the
// vertices of its clusters, VERTEX_HALVES halves of words each, then its uv1, colors and
// surfaces, then the words of its triangles, three u8 indices a triangle)
// and the posed vertices of skinned and deformed meshes (POSED_WORDS each,
// Gpu_Posed_Vertex, by the index of the vertex in its mesh). The index pool
// holds the clusters (CLUSTER_WORDS each), the page table, the levels and
// the material of each slot of each mesh, the triangles of each cut that
// rays trace with hardware, and the instances of the batches. Every vertex
// and triangle of a cluster is read through the entry of its page.
Gpu_Cluster :: asset.Cluster
CLUSTER_WORDS :: abi.CLUSTER_WORDS
VERTEX_HALVES :: abi.VERTEX_HALVES
CLUSTER_TRIANGLES :: asset.CLUSTER_TRIANGLES
// The vertices a draw gives every cluster: the corners of as many triangles as one has.
CLUSTER_DRAW_VERTICES :: abi.CLUSTER_DRAW_VERTICES
// A level of a mesh in the index pool (asset.Mesh_Level): its first cluster,
// how many, their triangles, their error and that of what replaces them.
LEVEL_WORDS :: abi.LEVEL_WORDS

// A vertex of a skinned or deformed mesh where it is now: in the space of
// the mesh, unquantized.
Gpu_Posed_Vertex :: abi.Gpu_Posed_Vertex
POSED_WORDS :: abi.POSED_WORDS

// A page of a mesh in the page table (Gpu_Mesh.page_word): where its block
// is in the vertex pool, GPU_NONE while it is not there, and the first vertex,
// the vertices and the first word of triangles of the mesh it holds.
Gpu_Mesh_Page :: abi.Gpu_Mesh_Page
PAGE_ENTRY_WORDS :: abi.PAGE_ENTRY_WORDS

Gpu_Instance :: struct {
	world:      [3]Vec4,
	world_inv:  [3]Vec4,
	prev_world: [3]Vec4,
	meta:       [4]u32, // mesh (INSTANCE_MESH_MASK) and the cut rays trace it with (INSTANCE_RAY_SHIFT), material in place of the slots' (GPU_NONE: theirs), object id (low bits), flags
	bounds_min: Vec3,
	tested:     u32, // the slots of its mesh whose materials rays and the maps of the shadows ask, a bit each (instance_alpha)
	bounds_max: Vec4,
	wet:        f32,    // 0 dry to 1 soaked, which the materials read (scene_set_instance_wet)
	material_values: u32, // 1 + the word of the index pool where what it alone shows starts (instance_own_give): its tint, its emission, the rows of its slots and what it gives over the rows of its materials; 0: its mesh as it is, untinted
	colors:     u32,    // its own color of each vertex of its mesh in the vertex pool, by index in the mesh (scene_set_instance_colors)
	color_count: u32,   // the vertices of its mesh; 0: the colors of the mesh
	pose_slot:  u32,    // word offset in the index pool of Gpu_Pose; GPU_NONE for static/unposed
	custom:     u32,    // of the row of a batch: 1 + the word in the index pool of the four numbers of its first instance (batch_set custom); 0: none, and for an instance of the scene
	pad1, pad2: u32,
}
#assert(size_of(Gpu_Instance) % 16 == 0)
GPU_NONE :: max(u32)
// meta.x: the mesh in bits 0-23 and in bits 24-25 the cut of it rays trace,
// Gpu_Mesh.rays: 0 is level 0.
INSTANCE_MESH_MASK :: abi.INSTANCE_MESH_MASK
INSTANCE_RAY_SHIFT :: abi.INSTANCE_RAY_SHIFT
// meta.x bit 26: the instance casts no shadow by ray or map (Instance_Desc.shadowless).
INSTANCE_UNSHADOWED :: abi.INSTANCE_UNSHADOWED
INSTANCE_FLAG_GLASS :: abi.INSTANCE_FLAG_GLASS
INSTANCE_WATER :: abi.INSTANCE_WATER
// meta.x bit 28: a slot of the instance is a decal: it is in the decals of
// the scene (decals.odin), whose order changes with its mesh and materials.
INSTANCE_FLAG_DECAL :: abi.INSTANCE_FLAG_DECAL
INSTANCE_FLAG_HIDDEN :: abi.INSTANCE_FLAG_HIDDEN
// Hidden only because it cannot be drawn yet: its transform has no inverse
// (a zero scale, or not finite) or the geometry of its mesh still goes to the
// GPU (geometry_uploads.odin). Nothing of it is drawn, outlined or traced
// until a move gives it one and its mesh is there (the CPU reads it).
INSTANCE_FLAG_COLLAPSED :: abi.INSTANCE_FLAG_COLLAPSED
// Within SMALL_INSTANCE_REACH of its centre, and it has moved since it came:
// rays of the RAY_SMALL class meet it, and the probe volume, which does not
// ask for that class, does not see it. One that stays where it came is solid
// to the probes at any size, since walls are made of panels, but for its
// glow (small_instance of ddgi_trace.comp). What moves of that
// size changes no light they hold: its shadow near it is the contact
// occlusion's, and what it gives off, the light inside it (light_stands_for)
// gives. A few fixed rays of a probe met a small thing that moves in some
// frames and not in others.
INSTANCE_FLAG_SMALL :: abi.INSTANCE_FLAG_SMALL
SMALL_INSTANCE_REACH :: abi.SMALL_INSTANCE_REACH
// Bits 8-12: outline level (0 none; see HIGHLIGHT_LEVELS), drawn in the
// outline mask and outlined after tonemapping.
INSTANCE_HIGHLIGHT_SHIFT :: abi.INSTANCE_HIGHLIGHT_SHIFT
INSTANCE_HIGHLIGHT_MASK :: u32(31) << INSTANCE_HIGHLIGHT_SHIFT
// Some triangles of the instance have a masked or blended material: rays ask
// the material whether they stop.
INSTANCE_FLAG_ALPHA_TESTED :: abi.INSTANCE_FLAG_ALPHA_TESTED
// The instance tint replaces vertex colors for every material consumer.
INSTANCE_FLAG_UNIFORM_COLOR :: abi.INSTANCE_FLAG_UNIFORM_COLOR
// Every material of the instance is blended or a decal: it has nothing for
// the visibility pass and no scene ray meets it.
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

// Classes of instances for rays, the mask of the instance in a native TLAS.
RAY_SOLID :: abi.RAY_SOLID
RAY_SMALL :: abi.RAY_SMALL // the solid instances of INSTANCE_FLAG_SMALL
RAY_SHADOW_ONLY :: abi.RAY_SHADOW_ONLY // the instances of a batch that casts shadows and that other rays do not see
RAY_UNSHADOWED :: abi.RAY_UNSHADOWED // what rays see and casts no shadow: the instances of a batch without Casts_Shadow, and those of INSTANCE_UNSHADOWED

// A cut of a mesh rays trace: the root of its tree and its first triangle
// (Gpu_Bvh_Triangle) by software; with hardware, where the clusters and
// triangles of the primitives of its BLAS are listed in the index pool, and
// how many of them lead, the opaque geometry of the BLAS (blas_inputs_add).
Gpu_Mesh_Ray :: struct {
	bvh_root, triangle_offset, table_word, table_opaque: u32,
}

Gpu_Mesh :: struct {
	cluster_word:    u32, // its first cluster in the index pool
	cluster_count:   u32,
	level_word:      u32, // its levels in the index pool, LEVEL_WORDS each
	level_count:     u32,
	page_word:       u32, // its first page entry in the index pool, PAGE_ENTRY_WORDS each
	page_count:      u32,
	vertex_count:    u32,
	slot_word:       u32, // the material word of each of its slots in the index pool: row, and source slot << 24
	flags:           u32, // MESH_FLAG_*
	slab_axes:       u32, // see mesh_slab_axes
	position_step:   f32, // of the grids of its clusters (asset.Mesh_Info)
	uv_step:         f32,
	uv1_step:        f32,
	lod_reach:       f32, // how far a sphere of its levels reaches past its box, in its space
	pad0, pad1:      u32,
	bounds_min:      Vec4,
	bounds_max:      Vec4,
	rays:            [asset.MESH_RAY_LEVELS]Gpu_Mesh_Ray,
}
#assert(size_of(Gpu_Mesh) % 16 == 0)

// A pose slot header stored in the index pool (Gpu_Instance.pose_slot, POSE_WORDS u32 words).
Gpu_Pose :: struct {
	posed_word:      u32, // where current posed vertices start in the vertex pool; GPU_NONE: none
	previous_word:   u32, // where previous-frame posed vertices start
	part_word:       u32, // posed with its part collapsed, then where that was; GPU_NONE: none
	part_layers:     u32, // of its part: a view that does not draw them draws those vertices
	bounds_word:     u32, // per-cluster posed AABB + normal cone (POSED_BOUNDS_WORDS each); GPU_NONE: none
	vertices_posed:  u32, // vertices in each posed stream
	first_vertex:    u32, // first vertex index in source_mesh covered by this pose
	first_cluster:   u32, // first cluster ordinal in source_mesh covered by this pose
	flags:           u32, // POSE_FLAG_* and finest level in bits 8-15 (POSE_LEVEL_SHIFT)
	lod_reach:       f32, // widened LOD reach in mesh space
	bvh_root:        u32, // software BVH root node in blas_nodes; GPU_NONE: none
	triangle_offset: u32, // software BVH first triangle in blas_triangles
}
#assert(size_of(Gpu_Pose) == abi.POSE_WORDS * size_of(u32))
POSE_WORDS       :: abi.POSE_WORDS
POSE_FLAG_LEVEL0 :: abi.POSE_FLAG_LEVEL0
POSE_FLAG_SWAYS  :: abi.POSE_FLAG_SWAYS
POSE_LEVEL_SHIFT :: abi.POSE_LEVEL_SHIFT
SKIN_DISPATCH_X  :: abi.SKIN_DISPATCH_X
// Level 0 is closed: a cluster of it seen from behind the cone of its normals is hidden.
MESH_FLAG_CLOSED :: abi.MESH_FLAG_CLOSED
// The streams of the blocks of its pages past the vertices: the surface of a
// far mesh (asset.Surface_Vertex, two words a vertex), uv1 and colors (rgba8),
// a word a vertex; without uv1 a vertex has its uv, without colors white.
MESH_FLAG_SURFACE :: abi.MESH_FLAG_SURFACE
MESH_FLAG_UV1 :: abi.MESH_FLAG_UV1
MESH_FLAG_COLORS :: abi.MESH_FLAG_COLORS
// Its pages out of the root come and go in slots (pages.odin): the cull
// draws what is in the pools and asks for what it lacks.
MESH_FLAG_STREAMED :: abi.MESH_FLAG_STREAMED
// Its vertices carry where their islands go as the cut moves between a
// cluster and its group (asset.Island_Vertex, a stream of two words a vertex
// after the surfaces): the raster grows and shrinks them so a level of
// foliage changes without a pop.
MESH_FLAG_ISLANDS :: abi.MESH_FLAG_ISLANDS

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
// map, composed. ray_lod: the texture level a ray adds for what they shrink.
Gpu_Material_Map_Transform :: struct {linear:Vec4,offset:Vec2,uv_set:u32,ray_lod:f32}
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
	two_sided:            u32, // 1: seen from behind too, its normal turned to the viewer; 0: its back faces are not drawn
	row:                  u32, // shaders write the index they fetched it by; the CPU leaves it zero
}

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
	flags:    u32, // MATERIAL_PROGRAM_* bits of what its program does (changing, abi.Program.reads: no pass keeps what a ray found of it); MATERIAL_CLEAR_EXIT; of a decal, what it writes and its order (MATERIAL_DECAL_SHIFT, MATERIAL_DECAL_ORDER_SHIFT)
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

Gpu_Bvh_Node :: struct {
	bounds_min: Vec3,
	left_first: u32,
	bounds_max: Vec3,
	count:      u32,
}

Gpu_Bvh_Triangle :: struct {
	v0:        Vec3,
	primitive: u32, // index within the mesh
	v1:        Vec3, // corners whole, so that one two triangles share is the same in both
	slot:      u32,  // of its cluster among those of the mesh
	v2:        Vec4, // w unused
}

Gpu_Probe_Work :: struct {
	action, at: u32,
	words: [abi.PROBE_HIT_WORDS]u32,
	gate: f32,
	position, arrived, emission, albedo, through: Vec3,
}

Gpu_Probe :: struct {
	offset: Vec4,   // xyz from the center of its cell, metres; w how near it is to the change that keeps it awake, 0 to 1 (ddgi_touch.comp)
	cell:   [4]i32, // xyz the cell of the world it was last traced for, w PROBE_* flags
	frames: [4]u32, // x when it was last traced, y last used by a pixel, z last reached by a change
	hits:   [4]u32, // of what it keeps of its rays (probe_hits.slang), the update, plus one, that last traced them all (x), lit them all (y) and checked them against the changes of the scene (z)
}

// The arguments of a draw indirect without indices, as Vulkan and Metal read them.
Gpu_Draw :: struct {
	vertex_count, instance_count, first_vertex, first_instance: u32,
}
#assert(size_of(Gpu_Draw) == 16)

// An entry of the visible list (Visible_Cluster of visibility.slang).
// program holds visible_program_word in a view and the level in a sun map.
Gpu_Visible_Cluster :: struct {
	instance, cluster_word, program, material: u32,
	vertices, triangles, page_word: u32,
	along: f32,
}
#assert(size_of(Gpu_Visible_Cluster) == 32)

// What the cull passes of a view count, in words of the buffer of its state
// (CULL_* of render/abi). The draws of each round and raster bin go first:
// each draws the triangles the round listed of its clusters
// (raster_lists.slang). The clusters of phase 1 follow those of phase 0 in
// the visible list. A cull of the maps of the shadows keeps its own
// (Shadow_Buffers.state): the groups of the batches it listed, its chunks,
// the clusters it listed (listed[0]) and the round of the raster that draws
// them.
Gpu_Cull_State :: struct {
	draws:              [abi.RASTER_ROUNDS][RASTER_BINS]rhi.Draw_Indexed_Indirect,
	chunk_dispatch:     [3]u32, // groups of the cluster pass over the chunks: x, y, 1
	chunk_count:        u32,
	candidate_dispatch: [3]u32, // groups of the pass of phase 1 over the clusters phase 0 found hidden
	candidate_count:    u32,
	listed:             [2]u32, // clusters each phase listed, past the capacity too
	bins_dispatch:      [2][3]u32, // groups of the pass that places the clusters of each phase in their bins
	bin_counts:         [2][RASTER_BINS]u32,
	bin_cursors:        [2][RASTER_BINS]u32,
	raster_dispatch:    [3]u32, // groups of the passes that list the triangles of a round, a group a cluster: x, y, 1
	raster_first:       u32,    // the entry of the visible list the first of them takes
	raster_count:       u32,    // and how many they take
	raster_pending:     [2]u32, // the first entry the next round takes, and one past its last
	raster_vertices:    u32,    // the vertices the round wrote
	raster_triangles:   u32,    // the triangles it listed
	raster_counts:      [RASTER_BINS]u32,
	raster_cursors:     [RASTER_BINS]u32,
	dropped:            [Cull_List]u32, // past the capacities of the lists of the cull
	raster_need:        [2]u32, // the vertices and the triangles the rounds of the view wrote and its last left out
	shadow_groups:      u32, // of a cull of the maps: the groups of slots of the batches it listed, past the capacity too
	instance_dispatch:  [3]u32, // groups of the cull by instance: of the instances of the scene, then of the batches listed
	moved_vertices:     u32, // shared across all rounds of the view, never by the shadow maps
}
#assert(offset_of(Gpu_Cull_State, moved_vertices) == abi.CULL_MOVED_VERTICES * size_of(u32))
#assert(offset_of(Gpu_Cull_State, instance_dispatch) == abi.CULL_INSTANCE_DISPATCH * size_of(u32))
#assert(offset_of(Gpu_Cull_State, shadow_groups) == abi.CULL_SHADOW_GROUPS * size_of(u32))
#assert(offset_of(Gpu_Cull_State, dropped) == abi.CULL_DROPPED * size_of(u32))
#assert(offset_of(Gpu_Cull_State, raster_need) == abi.CULL_RASTER_NEED * size_of(u32))
#assert(size_of(rhi.Draw_Indexed_Indirect) == abi.CULL_DRAW_WORDS * size_of(u32))
#assert(offset_of(Gpu_Cull_State, raster_dispatch) == abi.CULL_RASTER_DISPATCH * size_of(u32))
#assert(offset_of(Gpu_Cull_State, raster_first) == abi.CULL_RASTER_FIRST * size_of(u32))
#assert(offset_of(Gpu_Cull_State, raster_count) == abi.CULL_RASTER_COUNT * size_of(u32))
#assert(offset_of(Gpu_Cull_State, raster_pending) == abi.CULL_RASTER_PENDING * size_of(u32))
#assert(offset_of(Gpu_Cull_State, raster_vertices) == abi.CULL_RASTER_VERTICES * size_of(u32))
#assert(offset_of(Gpu_Cull_State, raster_triangles) == abi.CULL_RASTER_TRIANGLES * size_of(u32))
#assert(offset_of(Gpu_Cull_State, raster_counts) == abi.CULL_RASTER_COUNTS * size_of(u32))
#assert(offset_of(Gpu_Cull_State, raster_cursors) == abi.CULL_RASTER_CURSORS * size_of(u32))
#assert(offset_of(Gpu_Cull_State, draws) == abi.CULL_DRAWS * size_of(u32))
#assert(offset_of(Gpu_Cull_State, chunk_dispatch) == abi.CULL_CHUNK_DISPATCH * size_of(u32))
#assert(offset_of(Gpu_Cull_State, chunk_count) == abi.CULL_CHUNK_COUNT * size_of(u32))
#assert(offset_of(Gpu_Cull_State, candidate_dispatch) == abi.CULL_CANDIDATE_DISPATCH * size_of(u32))
#assert(offset_of(Gpu_Cull_State, candidate_count) == abi.CULL_CANDIDATE_COUNT * size_of(u32))
#assert(offset_of(Gpu_Cull_State, listed) == abi.CULL_LISTED * size_of(u32))
#assert(offset_of(Gpu_Cull_State, bins_dispatch) == abi.CULL_BINS_DISPATCH * size_of(u32))
#assert(offset_of(Gpu_Cull_State, bin_counts) == abi.CULL_BIN_COUNTS * size_of(u32))
#assert(offset_of(Gpu_Cull_State, bin_cursors) == abi.CULL_BIN_CURSORS * size_of(u32))
#assert(offset_of(Gpu_Cull_State, dropped) == abi.CULL_DROPPED * size_of(u32))
RASTER_BINS :: abi.RASTER_BINS
RASTER_DEPTH_BUCKETS :: abi.RASTER_DEPTH_BUCKETS
#assert(abi.RASTER_ROW_BINS == 1 << abi.RASTER_BIN_PROGRAM_SHIFT && (abi.MASK_PROGRAM_SLOTS + 1) << abi.RASTER_BIN_PROGRAM_SHIFT <= 256 && RASTER_DEPTH_BUCKETS <= 256 && abi.RASTER_SLOT_SHIFT == 16, "the bin, the depth bucket and the slot of a program share the word of an entry (raster_listed_word)")
#assert(abi.VERTEX_PROGRAM_SLOTS < 1 << (32 - abi.RASTER_SLOT_SHIFT) && abi.VERTEX_PROGRAM_TABLE * 64 == POINTS_PROGRAM_CAPACITY)
DEPTH_PYRAMID_BATCH :: abi.DEPTH_PYRAMID_BATCH
RASTER_BIN_TWO_SIDED :: abi.RASTER_BIN_TWO_SIDED
RASTER_BIN_TESTED :: abi.RASTER_BIN_TESTED

Probe_Counts :: struct {rays, hits, cut_short, visible, moving: u32}

Gpu_Cull_Stats :: struct {
	visible_instances, visible_triangles, culled_instances, occluded_instances: u32,
	probes_traced: u32, // copied at the end of the frame from the list of the probe volume
	visible_clusters: u32,
	kinds: [Draw_Kind]Visible_Kind,
	tested: [Draw_Kind]Visible_Kind, // of each kind, the instances tested, and the clusters the cuts of those visible gave to test with their triangles
	rastered: [Draw_Kind]u32, // of each kind, the triangles the raster drew
	small: [Draw_Kind]u32, // of each kind, the triangles of the clusters drawn whose box spans less than a pixel each way (raster_triangle_shows)
	late:  Visible_Kind,    // what phase 1 drew: instances and clusters the pyramid of the frame showed after all
	dropped: [Cull_List]u32, // of the maps alone. The camera keeps its drops in Gpu_Cull_State.
	raster: [3]u32, // for the raster of the visibility target: the vertices written, the triangles listed, and the clusters a round left to the next for lack of room
	probe_counts: Probe_Counts, // copied from the footer of the chosen probes
	lists: Light_List_Stats, // of the lists of the lights without shadows of the cells of the grid (light_grid.comp)
	shadow: Shadow_Stats,
	probe:  [2]u32, // how the cull treated the instance it probes (abi.CULL_PROBE_*), and the finest level of its cut + 1 (0: none)
	// Of drops and raster demand, the most any camera of the frame counted
	// (cull_stats_fold.comp), which the lists grow from, and of shadow the sum
	// of its views. The rest counts a view: the next clears it.
	most_dropped:     [Cull_List]u32,
	most_raster_need: [2]u32,
	views_shadow:     Shadow_Stats,
	shadow_need:      [2]u32, // most vertices and triangles across the rounds of one shadow atlas
	shadow_rows:      [abi.SHADOW_SUN_MAPS]Shadow_Map_Stats, // of each level of the sun, of the last view that drew maps
}
#assert(len(Cull_List) == 8)
// What the view drew into its shadow atlas: the sun levels, the
// instances that handed clusters over, once for each map, the clusters their
// cull listed, those of masked materials apart, and their triangles, the
// clusters left out for lack of room in a list, the vertices the lists of the
// raster placed and the triangles they kept, those that cover a texel of
// their map (raster_lists.slang); and by Draw_Kind those triangles, and of
// the triangles of the clusters drawn those whose box spans less than a texel
// each way (SHADOW_STATS_* of cull_stats.slang).
Shadow_Stats :: struct {
	maps, instances, clusters, clusters_masked, triangles, clusters_left, raster_vertices, raster_triangles: u32,
	rastered, small: [Draw_Kind]u32,
}
#assert(offset_of(Shadow_Stats, rastered) == 8 * size_of(u32) && size_of(Shadow_Stats) == (8 + 2 * abi.DRAW_KINDS) * size_of(u32))
// What one level of the sun drew: by
// kind the instances that handed clusters over, its clusters, and by kind
// the triangles drawn and those narrower than a texel (SHADOW_ROW_* of
// cull_stats.slang).
Shadow_Map_Stats :: struct {
	instances:                 [Draw_Kind]u32,
	clusters:                  u32,
	rastered, small:           [Draw_Kind]u32,
}
#assert(size_of(Shadow_Map_Stats) == (1 + 3 * abi.DRAW_KINDS) * size_of(u32))
// Instances, clusters and triangles that passed the cull of a frame, of one kind.
Visible_Kind :: struct {instances, clusters, triangles: u32}
// What an instance draws, for the counts of the frames: a mesh at rest, one a
// pose moves (its mesh skinned), the ground, and vegetation: its meshes, their
// far forms (impostors and crowns) and grass. Whoever draws it names it
// (Instance_Desc.kind, Batch_Desc.kind); a Static instance of a skinned mesh
// is Skinned. Gpu_Instance.bounds_max.w holds it (draw_kind of cull_stats.slang).
Draw_Kind :: enum u8 {Static, Skinned, Terrain, Foliage, Impostor, Grass}
#assert(len(Draw_Kind) == abi.DRAW_KINDS)

// The parameters of a post-process effect (Post_Parameters of common.slang).
Gpu_Post_Parameters :: struct {program,exposed,outlined:u32,fade:f32,values:[16]Vec4}

// Each signed octahedral coordinate takes 12 bits. The high byte holds material flags.
gbuffer_normal_decode :: proc "contextless" (texel: u32) -> (normal: Vec3, layers: u32) {
	x, y := i32(texel << 20) >> 20, i32(texel << 8) >> 20
	return mm.octahedral_decode(Vec2{f32(x), f32(y)} / 2047), texel >> 24
}

// The lists of the cull of a view: chunks of the instance pass, visible
// clusters of both phases, and clusters phase 0 found hidden; and of the cull
// of its maps of the shadows, the groups of slots of the batches each map
// draws, its chunks and the clusters each map draws, entries as those of the
// visible list (shadow_cull.slang). What does not
// fit is dropped and counted (Gpu_Cull_State.dropped, Gpu_Cull_Stats.dropped),
// and the renderer grows the list for the frames after, and the host keeps
// what it asked for by scene (Capacity_Marks): a frame may show holes where a
// list first overflows in a scene, never again at that size. The visible
// clusters are listed twice: as the cull finds them, and by raster bin. The
// last two are what the raster of the visibility target draws of them
// (raster_lists.slang): the vertices of the triangles that show, of
// RASTER_VERTEX_WORDS, and those triangles, three indices and a word each.
// They hold a round, not a frame: a cluster that finds no room in them is
// listed and drawn in the round after, so a view shows a hole only when it
// needs more than abi.RASTER_ROUNDS times what they hold, and they ask for
// a share of what all the rounds drew or left out. The maps reuse the
// same lists after the view.
Cull_List :: enum {Chunks, Visible, Candidates, Shadow_Groups, Shadow_Chunks, Shadow_Entries, Raster_Vertices, Raster_Triangles}
CULL_START :: [Cull_List]u32{.Chunks = 1 << 16, .Visible = 1 << 18, .Candidates = 1 << 16, .Shadow_Groups = 1 << 14, .Shadow_Chunks = 1 << 16, .Shadow_Entries = 1 << 18, .Raster_Vertices = 1 << 20, .Raster_Triangles = 1 << 20}
// The most entries a list holds, its slack included: what a mark or a frame
// asks for past it is taken at it.
// The visible clusters of every camera of a view are named in one word with their triangle.
CULL_MOST :: [Cull_List]u32{.Chunks = CULL_MARK_MAX, .Visible = CULL_MARK_MAX / (1 + NESTED_VIEW_CAPACITY), .Candidates = CULL_MARK_MAX, .Shadow_Groups = CULL_MARK_MAX, .Shadow_Chunks = CULL_MARK_MAX, .Shadow_Entries = CULL_MARK_MAX, .Raster_Vertices = CULL_MARK_MAX, .Raster_Triangles = CULL_MARK_MAX}
// The lists of the raster of the visibility target hold a third of what the
// view that needs most writes (RASTER_LIST_SHARE), and grow by an eighth past
// it (RASTER_LIST_SLACK: a view whose need creeps up by less takes no new
// buffers); the rounds of a view take the rest. Four rounds of a third hold
// a view whole but for the room a list leaves past its last cluster.
RASTER_LIST_SHARE :: 3
RASTER_LIST_SLACK :: 8
#assert(abi.RASTER_ROUNDS > RASTER_LIST_SHARE)

@(private)
raster_round_share :: proc "contextless" (need: u32) -> u32 {
	return min(need / RASTER_LIST_SHARE + u32(need % RASTER_LIST_SHARE != 0), CULL_MARK_MAX)
}

// The room of the list of the clusters of the passes that draw instances by
// themselves (Scene_State.draw_clusters) at first, 1 MB: every cluster of the
// meshes of as many blended, decal, overlaid and highlighted instances as a
// view draws. It grows to no more than keeps the first vertex of a draw,
// CLUSTER_DRAW_VERTICES a cluster, in 32 bits.
DRAW_CLUSTERS_START :: u32(1) << 18
DRAW_CLUSTERS_MAX   :: u32(1) << 23
#assert(u64(DRAW_CLUSTERS_MAX) * CLUSTER_DRAW_VERTICES < 1 << 32)
