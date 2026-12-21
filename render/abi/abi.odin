package abi

import "core:strings"
import "mirai:asset"

// What the renderer and its shaders agree on by value: binding slots, flag
// bits, the words of the layouts of the pools and the limits both size their
// arrays with. Each is written here alone. render uses them under the same
// names, where it says what each is for, and cook/shaders writes those the
// shaders read into the include they take them from (shared_constants.slang):
// a package apart from render, so that the tool that generates the shaders
// builds without the tables it generates for render.

// Binding slots: one table for all passes. Samplers stay below 16 (Metal
// limit), buffers below 30 and textures below 128, so the slot is also the
// Metal index.
SLOT_FRAME            :: 0
SLOT_PARAMS           :: 1
SLOT_LINEAR_SAMPLER   :: 2
SLOT_POINT_SAMPLER    :: 3
SLOT_INSTANCES        :: 4
SLOT_MESHES           :: 5
SLOT_VERTICES         :: 6
SLOT_INDICES          :: 7
SLOT_MATERIALS        :: 8
SLOT_LIGHTS           :: 9
SLOT_LIGHT_TREE       :: 10
SLOT_BLAS_NODES       :: 11
SLOT_BLAS_TRIANGLES   :: 12
SLOT_TLAS_NODES       :: 13
SLOT_TLAS_REFS        :: 14
SLOT_MATERIAL_SAMPLER :: 15
SLOT_PROBES           :: 16
TEXTURE_FEEDBACK_SLOT :: 17
SLOT_POINTS           :: 18
SLOT_PASS0            :: 19
SLOT_PASS1            :: 20
SLOT_PASS2            :: 21
SLOT_PASS3            :: 22
SLOT_PASS4            :: 23
SLOT_PASS5            :: 24
SLOT_PASS6            :: 25
SLOT_PASS7            :: 26
SLOT_PASS8            :: 27
SLOT_PASS9            :: 28
SLOT_TLAS             :: 29
SLOT_SURFACE          :: 30
SLOT_VIEWS            :: 31
SLOT_LAYERS           :: 32
SLOT_DISTANCE         :: 33
SLOT_IRRADIANCE       :: 34
// The lists of the lights that cast no shadows of the cells of the grid of the lights (render/light_grid.odin).
SLOT_LIGHT_LISTS      :: 36
// Where the vertex hook moved each pixel of the view from where it rests (gbuffer.slang).
SLOT_REST             :: 37
// The aerial perspective of the view (render/air.odin): what the air between the eye and each place does to its light.
SLOT_AERIAL           :: 38
// What stopped the ray of each point of the direct light of the view, as direct_samples.comp reads it (direct_rays.comp).
SLOT_DIRECT_BLOCKERS  :: 39
// The media of the view (render/media.odin) and the linear depth of its nearest layer of glass, for forward blends.
SLOT_MEDIA            :: 40
SLOT_GLASS_DEPTH      :: 41
// The clusters of the draws of the passes that draw instances by themselves (render/cluster_draws.odin).
SLOT_DRAW_CLUSTERS    :: SLOT_PASS9

// The finest level the passes that shade surfaces sample of each texture
// (render/texture_residency.odin): words before the first texture (the first
// says how many textures the passes may write), and the code of a level:
// steps of 1/TEXTURE_FEEDBACK_STEPS from TEXTURE_FEEDBACK_LOW, below
// TEXTURE_FEEDBACK_CODES. Its buffer has a slot of its own, not a SLOT_PASS
// one: the material points bind it between the dispatches of any pass.
TEXTURE_FEEDBACK_FIRST :: 1
TEXTURE_FEEDBACK_LOW   :: -32
TEXTURE_FEEDBACK_STEPS :: 16
TEXTURE_FEEDBACK_CODES :: 64 * TEXTURE_FEEDBACK_STEPS
// Of the material sampler: the samples anisotropic filtering spreads along the longer axis of a footprint.
MATERIAL_ANISOTROPY    :: 8

// The texture table: its first entries hold the tables of the renderer.
TEXTURE_RESERVED          :: 5
DFG_TEXTURE               :: 0
AIR_TRANSMITTANCE_TEXTURE :: 1
AIR_SCATTERING_TEXTURE    :: 2
AIR_SKY_TEXTURE           :: 3
LTC_TEXTURE               :: 4

// The color of the ground (render/ground.odin): the samples a chunk holds along a side, a texel
// each, and the chunks along a side of the table that names the texture of each.
GROUND_TEXELS :: 256
GROUND_TABLE  :: 32

// The image of the sky a Sky program draws (render/sky_program.odin): texels across its whole
// turn at its finest level, half as many from its zenith to its nadir, a power of two.
SKY_BAKE_WIDTH :: 2048

// The constants of a frame (Gpu_Frame).
VIEW_CAPACITY        :: 4
NESTED_VIEW_CAPACITY :: 4
VOLUME_CASCADES_MAX  :: 6
OCCLUDER_CHANGES_MAX :: 16
LIGHT_MOVES_MAX      :: 16
OCCLUDERS_MANY       :: max(u32)
SUN_UNSHADOWED       :: f32(2)
MOVED_SUN            :: 1
MOVED_LIGHTS_ALL     :: 2
ORIGIN_STEP          :: f32(1024)

// Gpu_Frame.flags.
FRAME_FLAG_GI           :: 1
FRAME_FLAG_GI_GIVEN     :: 2   // a custom pass of the pipeline wrote Gi: the composite takes it as the diffuse indirect light
FRAME_FLAG_HW_RT        :: 4
FRAME_FLAG_STUDIO       :: 8   // a preview lit by the analytic studio
FRAME_FLAG_GRID         :: 16
FRAME_FLAG_RESOLVE_COUNTED :: 32 // the resolve counts what it shades (Stats.resolved_pixels)
FRAME_FLAG_REFLECTANCE  :: 64  // the G-buffer keeps what each pixel reflects (surface_specular)
FRAME_FLAG_SWAY         :: 256 // a batch drawn gives the vertex hook values: the resolve leaves where each pixel rests (SLOT_REST)
FRAME_FLAG_NESTED       :: 512 // the view added nested views: the views target names the view of each pixel (pixel_view)

// Gpu_Instance.meta: the mesh and the cut rays trace in x, the flags in w.
INSTANCE_MESH_MASK          :: u32(0xffffff)
INSTANCE_RAY_SHIFT          :: 24
INSTANCE_UNSHADOWED         :: u32(1) << 26
// Of the viewmodel of a local body (with INSTANCE_FLAG_OWNED), which the view
// of that body alone draws, at the place render.Gpu_Frame.viewmodel gives it,
// and which casts no shadow and is in no ray structure.
INSTANCE_VIEWMODEL          :: u32(1) << 29
#assert(INSTANCE_VIEWMODEL & (INSTANCE_MESH_MASK | 3 << INSTANCE_RAY_SHIFT | INSTANCE_UNSHADOWED | INSTANCE_FLAG_GLASS | INSTANCE_FLAG_DECAL) == 0)
INSTANCE_FLAG_GLASS         :: u32(1) << 27
INSTANCE_FLAG_DECAL         :: u32(1) << 28
INSTANCE_FLAG_HIDDEN        :: 1
INSTANCE_FLAG_COLLAPSED     :: 2
INSTANCE_FLAG_SMALL         :: 4
INSTANCE_FLAG_ALPHA_TESTED  :: 8
INSTANCE_FLAG_UNIFORM_COLOR :: 16
INSTANCE_FLAG_BLENDED       :: 32
INSTANCE_FLAG_TRANSLUCENT   :: 64
INSTANCE_FLAG_OUTLINE_ONLY  :: 128
INSTANCE_HIGHLIGHT_SHIFT    :: 8
INSTANCE_FLAG_OWNED         :: u32(1) << 13
INSTANCE_OWNER_SHIFT        :: 14
INSTANCE_LAYERS_SHIFT       :: 16
HIGHLIGHT_LEVELS            :: 15
OUTLINE_STYLES              :: 15

// Gpu_Mesh.flags.
MESH_FLAG_CLOSED   :: 1 // asset.Mesh_Flag.Closed: it bounds a solid (glass walks inside it)
MESH_FLAG_STREAMED :: 32 // some of its levels come and go (levels.odin)

// Gpu_Chain.flags: the streams of the blocks of its levels (asset.mesh_level_layout).
CHAIN_FLAG_COLORS  :: 1
CHAIN_FLAG_UV1     :: 2
CHAIN_FLAG_SURFACE :: 4
CHAIN_FLAG_EXACT   :: 8  // asset.Mesh_Flag.Exact_Places: f32 pairs in place of the grid
CHAIN_FLAG_WIDE    :: 16 // asset.Mesh_Flag.Wide_Uvs
CHAIN_FLAG_CARDS   :: 32 // asset.Mesh_Chain_Kind.Cards

// A pose slot in the index pool (Gpu_Instance.pose_slot, POSE_WORDS u32 words):
// posed_word, previous_word, part_word, part_layers, bounds_word, vertices_posed,
// first_vertex, first_cluster, flags, lod_reach (f32 bits), bvh_root, triangle_offset.
POSE_WORDS            :: 12
POSE_FLAG_LEVEL0      :: 1  // only the finest levels are posed: the cut stays at them
SKIN_DISPATCH_X       :: u32(32768)

// The geometry pools, in u32 words.
Gpu_Posed_Vertex :: struct {
	position: [3]f32,
	normal:   u32, // octahedral snorm16x2
	tangent:  u32, // std/math tangent_pack
}
// A chain of a mesh in the index pool (asset.Mesh_Chain): what of it its levels
// decode by, and where the views draw it from.
Gpu_Chain :: struct {
	corner:       [3]f32, // of its grid, in the space of the mesh
	span:         f32,    // a step of the grid (asset.Mesh_Info.position_step)
	bounds_min:   [3]f32, // of every level of it
	bounds_max:   [3]f32,
	uv:           [4]f32, // the box of its uvs: lowest, then size
	uv1:          [4]f32,
	first_level:  u32,    // of the levels of its mesh
	level_count:  u32,
	flags:        u32,    // CHAIN_FLAG_*
	first_number: u32,    // of the vertices of its mesh, that of the first of its finest level
	detail:       f32,    // the finest level of it in the pools: no view draws it finer
	wanted:       u32,    // its entry in the levels the views ask for (levels.odin)
}
// A level of a mesh in the index pool (asset.Mesh_Level): where its block is
// in the vertex pool (GPU_NONE while it is not there), its vertices, its
// error, the number of its first vertex among those of its mesh, its
// clusters and its chain among those of its mesh.
Gpu_Level :: struct {
	base:          u32,
	vertex_count:  u32,
	error:         f32,
	first_number:  u32,
	first_cluster: u32,
	cluster_count: u32,
	chain:         u32,
}
// Up to CLUSTER_TRIANGLES triangles of one slot of a level and the vertices
// they use, up to CLUSTER_VERTICES, which the renderer cuts the level into as
// it registers its mesh (levels.odin), in the index pool: its level among
// those of its mesh; vertices - 1 (bits 0-7), triangles (8-15), slot (16-20),
// CLUSTER_CONE and the cutoff of its cone (24-31, snorm8); where, from the
// base of its level, its vertices are as vertices of the level (u16, two to a
// word) and its triangles as three bytes of those (four to a word); its box,
// over the places of its vertices in its level and in the next; the axis of
// its cone (octahedral snorm8, x in bits 0-7 and y in 8-15) and its chain
// among those of its mesh (16-31); and its first triangle in its level.
Gpu_Cluster :: struct {
	level:          u32,
	counts:         u32,
	vertices:       u32,
	triangles:      u32,
	low:            [3]f32,
	high:           [3]f32,
	cone_chain:     u32,
	first_triangle: u32,
}
CLUSTER_TRIANGLES       :: 128
CLUSTER_VERTICES        :: 256
CLUSTER_CONE            :: u32(1) << 21
CHAIN_WORDS             :: size_of(Gpu_Chain) / 4
LEVEL_WORDS             :: size_of(Gpu_Level) / 4
CLUSTER_WORDS           :: size_of(Gpu_Cluster) / 4
POSED_WORDS             :: size_of(Gpu_Posed_Vertex) / 4
CLUSTER_DRAW_VERTICES   :: CLUSTER_TRIANGLES * 3
// What a pass that draws instances by themselves takes of the clusters of each
// (render.Cluster_Pick, cluster_draws.comp).
CLUSTER_PICK_BLENDED    :: 0
CLUSTER_PICK_DECAL      :: 1
CLUSTER_PICK_CUT        :: 2
CLUSTER_PICK_FINEST     :: 3
// Groups of cluster_draws.comp in a row, an entry each.
CLUSTER_DRAWS_ROW       :: 32768
PRIMITIVE_TRIANGLE_BITS :: 7
// The cuts of a mesh rays trace at most: level 0 and coarser ones.
MESH_RAY_LEVELS         :: 4
// The words of a vertex in each stream of the block of a level (asset.mesh_level_layout).
PLACE_WORDS             :: size_of(asset.Vertex_Place) / 4
EXACT_PLACE_WORDS       :: 6
ATTRIBUTE_WORDS         :: size_of(asset.Vertex_Attributes) / 4
ATTRIBUTE_WORDS_WIDE    :: size_of(asset.Vertex_Attributes_Wide) / 4
UV1_WORDS               :: size_of(asset.Vertex_Uv1) / 4
UV1_WORDS_WIDE          :: size_of(asset.Vertex_Uv1_Wide) / 4
SURFACE_WORDS           :: size_of(asset.Surface_Vertex) / 4
BATCH_GROUP             :: 64
BATCH_WORDS             :: 6
// The last word of a quad or a point of a ribbon engine/render draws
// (billboards.slang): 1 + the index of its texture in the table in the low
// BILLBOARD_TEXTURE_BITS (0: none), its facing (render.Billboard_Facing) from
// BILLBOARD_FACING_SHIFT, whether it adds its light, and of a point of a
// ribbon whether it is the last of its ribbon.
BILLBOARD_TEXTURE_BITS  :: 24
BILLBOARD_FACING_SHIFT  :: 24
BILLBOARD_ADDITIVE      :: 1 << 26
BILLBOARD_RIBBON_END    :: 1 << 31
// Of a pose, from Gpu_Mesh.bounds_word, POSED_BOUNDS_WORDS for each cluster it
// poses as the skin wrote them this frame: the low corner of its box and its
// flags (POSED_BOUNDS_BOX, POSED_BOUNDS_CONE, and in bits 8-15 the cutoff of
// the cone, snorm8, as Cluster.counts holds it), then the high corner and the
// axis of the cone (octahedral snorm8), in the space of the mesh.
POSED_BOUNDS_WORDS      :: 8
POSED_BOUNDS_BOX        :: 1
POSED_BOUNDS_CONE       :: 2

// The classes of instances for rays.
RAY_SOLID       :: 1
RAY_SMALL       :: 4
RAY_SHADOW_ONLY :: 8
RAY_UNSHADOWED  :: 16

// Local lights and their tree.
GPU_LIGHT_POINT            :: -2.0
GPU_LIGHT_RECT             :: -3.0
// No sphere or capsule of light is narrower than this radius, metres: a light
// of radius 0 is one of this, in its light, its highlight and its shadow.
LIGHT_RADIUS_MIN           :: f32(0.01)
// The bit of the image word of a light (Gpu_Light.size.w) whose other bits
// are the entry of the texture table it projects; without it, those of a
// rectangle are the material row whose emission it shows.
GPU_LIGHT_TEXTURE          :: u32(1) << 31
GPU_LIGHT_NODE_LEAF        :: 1
GPU_LIGHT_NODE_COUNT_SHIFT :: 1
LIGHT_TREE_DEPTH           :: 48
LIGHT_CUT_MAX              :: 32
// The rows of the grid of the lights a light keeps for a pixel to weigh it by.
LIGHT_WEIGHT_ROWS          :: 2
// The lists of the lights that cast no shadows of the cells of the grid of
// the lights (render/light_grid.odin): the most words a list takes, its count
// and its entries; words a texel each, LIGHT_GRID_LIST_WIDTH a row; the first
// LIGHT_GRID_LIST_HEADERS hold the empty list and that of a cell whose points
// walk the tree, then a word for each cell names the first of its list.
LIGHT_LIST_WORDS           :: 65
LIGHT_GRID_LIST_WIDTH      :: 4096
LIGHT_GRID_LIST_HEADERS    :: 2
// The lights an extension writes on the GPU each frame (frame_dynamic_lights):
// at most this many, after a header in the tail of the buffer of the lights.
DYNAMIC_LIGHTS_MAX         :: 512
// The grid of those lights (dynamic_lights.comp): the buckets its cells hash
// to, the most cells a light takes, and the words of a grid: the buckets, an
// entry for each cell of each light, a sphere of four words for each light,
// then two words. A word that says which is of this frame, then two grids (of
// this frame and of the frame before), follow those lights in the buffer of
// the lights, as the 20 words of DYNAMIC_LIGHT_GRID_LIGHTS lights.
DYNAMIC_LIGHT_BUCKETS      :: 8192
DYNAMIC_LIGHT_CELLS        :: 27
DYNAMIC_LIGHT_GRID_WORDS   :: DYNAMIC_LIGHT_BUCKETS + DYNAMIC_LIGHTS_MAX * (DYNAMIC_LIGHT_CELLS + 4) + 2
DYNAMIC_LIGHT_GRID_LIGHTS  :: (1 + 2 * DYNAMIC_LIGHT_GRID_WORDS + 19) / 20

// The tiles of the direct light of a view (render/frame.odin pass_direct)
// while it draws maps: direct_maps.comp lists the tiles of DIRECT_TILE points
// a side that take samples, the tiles of twice that whose rays those read
// (direct_rays.comp) and the blocks of DIRECT_SPREAD_RUN points a side whose
// penumbrae spread (direct_spread.comp), and the passes after take only those.
// Six indirect dispatches (three words each) precede shared list storage.
// Shadows need one word per point tile in each of DIRECT_TILES_REGIONS:
// two membership maps and three lists. Each list packs x | y << 16 per tile.
DIRECT_TILE                :: 8
DIRECT_SPREAD_RUN          :: 64
DIRECT_TILES_SAMPLES       :: 0
DIRECT_TILES_RAYS          :: 3
DIRECT_TILES_SPREAD        :: 6
// After spread, simple and general tiles share a span from opposite ends.
// A second span holds coat tiles when the view can also show other lobes.
DIRECT_TILES_SIMPLE        :: 9
DIRECT_TILES_LAYERED       :: 12
DIRECT_TILES_COAT          :: 15
DIRECT_TILES_HEADER        :: 18
DIRECT_TILES_RAYS_LISTED   :: 0
DIRECT_TILES_SPREAD_LISTED :: 1
DIRECT_TILES_SAMPLES_LIST  :: 2
DIRECT_TILES_RAYS_LIST     :: 3
DIRECT_TILES_SPREAD_LIST   :: 4
DIRECT_TILES_REGIONS       :: 5

// The view constants hold one row set per sun level. The levels fill the D32
// atlas, as many squares as the settings of the view let it take
// (render.shadow_atlas_shape).
SHADOW_MAP_ROWS            :: 6
SHADOW_SUN_MAPS            :: 12
SHADOW_SUN_SIDE            :: u32(1024)
SUN_MAP_ROWS               :: SHADOW_SUN_MAPS * SHADOW_MAP_ROWS
// What the receivers of a view read of the levels of the sun
// (shadow_receivers.comp): of each level a bit for each of its
// SHADOW_RECEIVER_TILES x SHADOW_RECEIVER_TILES squares, two rows of them a
// word, then the farthest a ray of the view reaches across the light in each
// of SHADOW_RECEIVER_BINS turns around the eye, as the bits of a float.
SHADOW_RECEIVER_TILES      :: 16
SHADOW_RECEIVER_LEVEL      :: SHADOW_RECEIVER_TILES * SHADOW_RECEIVER_TILES / 32
SHADOW_RECEIVER_BINS       :: 256
SHADOW_RECEIVER_RAYS       :: SHADOW_SUN_MAPS * SHADOW_RECEIVER_LEVEL
SHADOW_RECEIVER_WORDS      :: SHADOW_RECEIVER_RAYS + SHADOW_RECEIVER_BINS
#assert(SHADOW_RECEIVER_TILES <= 16 && SHADOW_SUN_SIDE % SHADOW_RECEIVER_TILES == 0)

// The bodies of media the view constants hold (render.frame_media), and the
// depths of the pattern the sun takes under the surface of one of them.
MEDIA_BODIES         :: 8
MEDIA_PATTERN_PLANES :: 5
MEDIA_SHAFTS_EVEN    :: 1 // Media_Frame.counts.w: media take the sun without the pattern

// The levels of the depth pyramid a dispatch of hiz.comp makes.
DEPTH_PYRAMID_BATCH :: 4

// The probe volume, and the rays of its contact occlusion at each pixel.
DISTANCE_TILE :: 16
PROBE_BUCKETS :: 22
PROBE_RANGES :: 128 // contiguous parts of each priority bucket for resolving ties
// The most times a probe whose rays meet what changes with nothing that says
// so doubles the frames it waits for its next turn while its light stays:
// 1 << it is the most frames before a light that starts moving is gathered.
PROBE_WAIT_MOST :: 8
// Texels across the tile of the narrow lobes of a probe, with its border of one.
PROBE_GLOSS_TILE :: 12
// What the probes keep of their rays (probe_hits.slang): the words of a ray,
// and the changes of the scene they check it against (render.Probe_Changes):
// how many it lists, the newest first, and what each is.
PROBE_HIT_WORDS      :: 5
PROBE_CHANGES_MAX    :: 1024
PROBE_CHANGE_SEEN    :: 0 // a box in which what a ray may meet changed
PROBE_CHANGE_CASTER  :: 1 // one of what casts shadows: also the shadow the sun gives it
PROBE_CHANGE_SHADOW  :: 2 // one of what casts shadows, and a light that reaches it: the shadow that light gives it
PROBE_CHANGE_LIGHT   :: 3 // a sphere in which a light changed what it gives
PROBE_CHANGE_MEDIUM  :: 4 // only the transmission towards a light changed
CONTACT_RAYS  :: 2

// The tables of the lobe and of the air, and the display.
DFG_SIZE               :: 64
LTC_SIZE               :: 64
AIR_TRANSMITTANCE_SIZE :: [2]u32{256, 64}
AIR_SCATTERING_SIZE    :: 32
AIR_SKY_SIZE           :: [2]u32{256, 128}
AIR_SKY_ROWS           :: VIEW_CAPACITY
AIR_AERIAL_SIZE        :: 32
AIR_AERIAL_SLICES      :: 32
MIDDLE_GRAY            :: f32(0.18)
// EV a view is exposed above what its meter or its camera gives:
// log2((render.DISPLAY_GRAY + render.DISPLAY_NEUTRAL_OFFSET) / MIDDLE_GRAY).
EXPOSURE_BIAS          :: f32(0.467801064)
// The input of the AgX curve the card a view is exposed for takes, so that
// it shows as render.DISPLAY_GRAY, as with PBR Neutral (display.slang).
AGX_CARD               :: f32(0.209264323)
EXPOSURE_BINS          :: 128
// Exposure_State.source: the exposure of a view's generation is an estimate
// until a frame of it meters something.
EXPOSURE_ESTIMATED     :: 1
EXPOSURE_METERED       :: 2

// The depth the CPU reads around a pixel.
DEPTH_PROBE_CAPACITY :: 8
DEPTH_PROBE_CELLS    :: 32
DEPTH_PROBE_CELL     :: 2

// The points of the outlines of one table of volumes a shader weighs (engine/volume).
VOLUME_OUTLINE_POINTS :: 64

// The winds a shader combines (engine/volume).
WIND_VOLUMES :: 8

// What a view shows instead of its lit image (DEBUG_* in the shaders).
Debug_View :: enum u32 {
	None, Albedo, Normal, Direct, Indirect, Probes, Motion, Depth, Roughness, Metallic, Emission, Unlit, Lighting,
	Shadows, Lights,
}

// The header of the material points, in words. Points and heads go round the
// buffer: a round appends past the window the resume reads, in the larger
// room before or after it; those that do not fit are dropped.
POINTS_CAPACITY    :: 0  // points a batch holds at once; a head per point at most
POINTS_PROGRAMS    :: 1  // bins: the largest program id, plus one
POINTS_WANTED      :: 2  // the most room a round of the frame asked for: the buffer grows to it
POINTS_COUNT       :: 3  // points appended since the last resolve
POINTS_BASE        :: 4  // where they go: from the base up to the limit
POINTS_LIMIT       :: 5
POINTS_HEADS       :: 6  // and the same of heads
POINTS_HEADS_BASE  :: 7
POINTS_HEADS_LIMIT :: 8
POINTS_FROM        :: 9  // the window of points the last resolve evaluated
POINTS_TO          :: 10
POINTS_HEADS_FROM  :: 11 // and the heads of the round it ended, which the resume reads
POINTS_HEADS_TO    :: 12
POINTS_ARGS        :: 13 // three words: a thread per point of the window
POINTS_HEAD_ARGS   :: 16 // three words: a thread per head of the round, in groups of POINTS_HEAD_GROUP
POINTS_ARGS_PREFIX :: 6  // three words in material points args: 1 group when window is non-empty, else 0
POINTS_ARGS_BINS   :: 9  // three words per Surface program bin in material points args
POINTS_PROGRAM_CAPACITY :: 1024 // bins the groups of points.comp aggregate (BINS_MAX of bins.slang), and draws of the resolve of programs; Surface and Sky programs have ids below it
POINTS_HEADER      :: 20
POINT_WORDS        :: 9
RECORD_WORDS       :: 18
HEAD_WORDS         :: 8

// The raster bins of the visible clusters (render.Gpu_Cull_State.draws): a
// cluster of a two-sided material is drawn without leaving its back faces
// out, and one of a masked material or of an instance that fades is tested
// by its alpha and its fade before it writes its pixels.
RASTER_BIN_TWO_SIDED :: 1
RASTER_BIN_TESTED    :: 2
RASTER_BINS          :: 4
// The kinds of what instances draw (render.Draw_Kind), which the counts of
// the cull and of the raster split their numbers by.
DRAW_KINDS           :: 5
// The tested bins draw their clusters nearest first: by buckets of the
// logarithm of their depth from the near plane of the view to its far one.
RASTER_DEPTH_BUCKETS :: 256

// The most rounds a view lists and draws the triangles of its visible
// clusters in (raster_lists.slang): one after each phase of its cull, then
// those that take the clusters whose vertices or triangles found no room in
// their lists the round before.
RASTER_ROUNDS :: 4

// The words of render.Gpu_Cull_State.
CULL_DRAWS              :: 0  // of each round and raster bin, CULL_DRAW_WORDS: indices, instances (1), first index, first vertex (0), first instance (its first triangle)
CULL_DRAW_WORDS         :: 5
CULL_TEST_DISPATCH     :: 80
CULL_TEST_COUNT        :: 83
CULL_CANDIDATE_DISPATCH :: 84
CULL_CANDIDATE_COUNT    :: 87
CULL_LISTED             :: 88 // of each phase, the clusters the cull listed, past the capacity too
CULL_BINS_DISPATCH      :: 90 // of each phase, three words: the groups of cull_bins.comp over its clusters
CULL_BIN_COUNTS         :: 96 // of each phase, the clusters of each raster bin
CULL_BIN_CURSORS        :: 104
CULL_RASTER_DISPATCH    :: 112 // three words: the groups of the passes that list the triangles of the round, a group a cluster
CULL_RASTER_FIRST       :: 115 // the entry of the visible list the first of those groups takes
CULL_RASTER_COUNT       :: 116 // and how many entries they take
CULL_RASTER_PENDING     :: 117 // two words: the first entry the next round takes, and one past its last
CULL_RASTER_VERTICES    :: 119 // the vertices the round wrote, past the capacity too
CULL_RASTER_TRIANGLES   :: 120 // the triangles it listed, past the capacity too
CULL_RASTER_COUNTS      :: 121 // the triangles it listed of each raster bin
CULL_RASTER_CURSORS     :: 125 // where the next triangle of each raster bin goes
CULL_DROPPED            :: 129 // of each list of the cull (render.Cull_List)
CULL_RASTER_NEED        :: 137 // two words: the vertices and the triangles the rounds of the view wrote and its last left out
CULL_SHADOW_GROUPS      :: 139 // of a cull of the maps of the shadows, the groups of instances of batches it listed (shadow_maps.comp)
CULL_INSTANCE_DISPATCH  :: 140 // three words: the groups of the cull by instance, those of the instances of the scene, then those of the batches listed
// The groups in a row of a dispatch of the cull that takes more of them than a dispatch has across.
CULL_DISPATCH_X         :: u32(32768)
// The phase of cull.comp, and of shadow_maps.comp, that tests each batch by its box before phase 0.
CULL_PHASE_BATCHES      :: 2

// How cull.comp treated the instance it probes (Gpu_Cull_Stats.probe): phase 0
// tested it, the view draws its box (not hidden, in its layers, in front of its
// clip plane, in its frustum), its box is in the frustum, and a phase found it
// not hidden by the depth pyramid.
CULL_PROBE_TESTED  :: 1
CULL_PROBE_DRAWS   :: 2
CULL_PROBE_FRUSTUM :: 4
CULL_PROBE_VISIBLE :: 8

// What the raster of the visibility target draws of the visible clusters
// (raster_lists.slang): a vertex is RASTER_VERTEX_WORDS, where it is in the
// world and, in its last word, its entry of the visible list << 8 | which of
// its cluster it is; a triangle, three indices of those vertices and the word
// the visibility target names it by. An entry of the visible list keeps
// between the passes that list them RASTER_ENTRY_WORDS: where its vertices
// start, how many of its triangles show, its raster bin, depth bucket and
// vertex program slot (cull_listed_word, raster_listed_word), the round that
// listed it, plus one, << 1 (0: none yet)
// | whether its instance mirrors it, then a bit a triangle that shows and a
// bit a vertex one of them uses.
RASTER_VERTEX_WORDS    :: 4
RASTER_ENTRY_WORDS     :: 16
RASTER_ENTRY_VERTICES  :: 0
RASTER_ENTRY_TRIANGLES :: 1
RASTER_ENTRY_BIN       :: 2
RASTER_ENTRY_ROUND     :: 3
RASTER_ENTRY_SHOWN     :: 4
RASTER_ENTRY_USED      :: 8

// The programs whose function vertex moves the batches drawn in a frame, their
// stages made, take a slot each, 1 + their rank by id (Gpu_Frame.vertex_programs,
// vertex_program_slot of scene.slang); past VERTEX_PROGRAM_SLOTS they stay at
// rest. Slot 0 is the stage of the engine. A slot sits in the word of the raster
// bin of an entry from bit RASTER_SLOT_SHIFT. Each round of the raster lists
// the entries of each slot apart (raster_programs.comp): a row of
// RASTER_PROGRAM_ROW_WORDS for each slot, the dispatch of its stage, how many
// entries, where they start and the cursor and the tally of the round; the
// row of slot 0 holds the dispatch of the passes over the entries of the round.
VERTEX_PROGRAM_SLOTS      :: 64
VERTEX_PROGRAM_TABLE      :: POINTS_PROGRAM_CAPACITY / 64
RASTER_SLOT_SHIFT         :: 16
RASTER_PROGRAM_ROW_WORDS  :: 8
RASTER_PROGRAM_DISPATCH   :: 0
RASTER_PROGRAM_COUNT      :: 3
RASTER_PROGRAM_OFFSET     :: 4
RASTER_PROGRAM_CURSOR     :: 5
RASTER_PROGRAM_TALLY      :: 6
RASTER_PROGRAM_WORDS      :: (VERTEX_PROGRAM_SLOTS + 1) * RASTER_PROGRAM_ROW_WORDS

// The words of the count of a frame of a view by mesh and by material
// (render/cost.odin, cost.slang): COST_FIRST_ROW words, the first the rows
// of the meshes and the second those of the materials, then a row of
// COST_ROW_WORDS for each mesh and after them one for each material, a word
// for each count (render.Cost_Row).
COST_FIRST_ROW        :: 4
COST_ROW_WORDS        :: 10
COST_INSTANCES        :: 0
COST_CLUSTERS         :: 1
COST_TRIANGLES        :: 2
COST_RASTER_TRIANGLES :: 3
COST_PIXELS           :: 4
COST_SHADOW_CLUSTERS  :: 5
COST_SHADOW_TRIANGLES :: 6
COST_TRANSLUCENT_FRAGMENTS :: 7
COST_ACTIVE_INSTANCES :: 8
COST_ACTIVE_TRIANGLES :: 9

// What an instance alone shows, in the index pool: a word with how many rows
// it shows otherwise than the table holds them and, from INSTANCE_SLOTS_SHIFT,
// how many slots of its mesh it gives a row; how much it fades every row
// out; its tint, three floats; its emission, three more; then a word a slot,
// the row it shows there plus one (0: the row of its mesh); then
// INSTANCE_ROW_WORDS each row it shows otherwise: the row and its words as
// the instance shows them, whole: the values shading holds (MATERIAL_WORDS),
// the blocks of its layers (MATERIAL_BLOCK_WORDS) and the parameters of its
// program. A shader reads of them what it reads of a row. An instance that
// shows its mesh as it is, untinted, has no words there.
INSTANCE_VALUES_MAX    :: 16
INSTANCE_VALUES_HEADER :: 8
INSTANCE_TINT_WORD     :: 2
INSTANCE_EMISSION_WORD :: 5
INSTANCE_SLOTS_SHIFT   :: 16
INSTANCE_ROW_WORDS     :: 1 + MATERIAL_WORDS + MATERIAL_BLOCK_WORDS + PROGRAM_PARAMETER_BYTES / 4
// The words of a row of the material table (render.Gpu_Material_Row): the
// values shading holds, then the blocks of its layers, and from
// MATERIAL_PARAMETERS_WORD the parameters of its program.
MATERIAL_WORDS           :: 29 + len(asset.Material_Map_Kind)
MATERIAL_BLOCK_WORDS     :: 28
// visible_program_word: program id, two flags, instance-relative word offset.
#assert(POINTS_PROGRAM_CAPACITY <= 1 << 16)
#assert(INSTANCE_VALUES_HEADER + asset.MESH_MAX_SLOTS + INSTANCE_VALUES_MAX * INSTANCE_ROW_WORDS < 1 << 14)
MATERIAL_PARAMETERS_WORD :: MATERIAL_WORDS + MATERIAL_BLOCK_WORDS + 4 + 8 * len(asset.Material_Map_Kind)
// The bits of what the program of a row does (render.Gpu_Material_Volume.flags).
MATERIAL_PROGRAM_CHANGING    :: 1 // what it gives a point changes with nothing that says so: it reads the time
MATERIAL_PROGRAM_REFLECTANCE :: 2 // it may give a reflectance its base color and metallic do not (Program.reflectance)
MATERIAL_PROGRAM_GI          :: u32(1) << 8 // it may override diffuse albedo, emission or transmission for GI probe hits (Program.gi)
MATERIAL_PROGRAM_VERTEX       :: u32(1) << 9  // it has a function vertex (Program.vertex), which moves the vertices of the instances of batches that show it
MATERIAL_PROGRAM_VERTEX_TIMED :: u32(1) << 10 // that function reads the time
// From this bit of those flags, what a decal row writes (asset.Decal_Writes),
// and from MATERIAL_DECAL_ORDER_SHIFT its order (asset.Material_Decal.order, 16 bits).
MATERIAL_DECAL_SHIFT       :: 2
MATERIAL_DECAL_ORDER_SHIFT :: 16

// The limits of a program of the catalog.
PROGRAM_PARAMETER_BYTES  :: 256
PARTICLE_ATTRIBUTE_BYTES :: 1024
PROGRAM_RESOURCES        :: 16
PROGRAM_STAGES           :: 32

// What a generation of shaders publishes in its folder (SHADER_MANIFEST): its
// stages with their bindings and the files of their code, which the renderer
// loads and the next generation reuses.
SHADER_MANIFEST :: "manifest.json"
// The code of the stages of a shipped game, in place of a file each: how many
// entries its manifest has and the size of the code of each (u32, little
// endian; 0 for one without code), in the order of shaders, program_stages and
// extensions, then that code as one stream (asset.unpack, MDC3).
SHADER_PACK :: "stages.lz"

Shader_Manifest :: struct {
    version:int,
    compiler:string,
    engine:string, // what the engine stages bind and lay out: the renderer loads only those of its own
    catalog:string,
    shaders,program_stages,extensions,tests:[]Shader_Entry,
    failed:[]Shader_Failure, // of a generation of a project: what it was published without, the others being in it
    deferred:[]string, // of a generation of a project: the kinds of stages it left without code (DEFERRED_STAGE_NAMES)
}

// The stages a generation of a project for development compiles only when
// something asks for them (cook/build.shaders_deferred): Software_Rays,
// those of the rays traced by software, while the runs of the project trace
// them by hardware. One the shared cache holds is taken all the same; one
// left out has no code: a stage of the engine keeps the entry the engine
// builds, without its code, and the others are not in the manifest. A
// shipped game and the generation of the engine compile all.
Deferred_Stage :: enum u8 {Software_Rays}
Deferred_Stages :: bit_set[Deferred_Stage;u8]
DEFERRED_STAGE_NAMES :: [Deferred_Stage]string{.Software_Rays="software_rays"}
DEFERRED_ALL :: Deferred_Stages{.Software_Rays}

deferred_stages_parse :: proc(names:[]string) -> (kinds:Deferred_Stages) {
    for name in names {for text,kind in DEFERRED_STAGE_NAMES {if text==name {kinds+={kind}}}}
    return
}

// A program or a stage a generation of a project did without.
Shader_Failure :: struct {
    name:string,    // of the program, or of the stage as the manifest names it
    problem:string, // what the compiler said of it, or why it was left out
    kept:bool,      // the stage runs the code of the last generation that compiled it, which binds and lays out as this one does (Shader_Entry.abi); otherwise it is not in the manifest, or it is the stage the engine builds, without what the project adds
}

Shader_Stage :: enum u8 {Vertex,Fragment,Compute}
Shader_Binding :: struct {slot:int,kind:string}

// A stage of a generation.
Shader_Entry :: struct {
    id,name:string,
    stage:Shader_Stage,
    spv,msl:string,     // file names in the folder of the generation
    entry:string,       // the entry point SPIRV-Cross gave the Metal source
    bindings:[]Shader_Binding,
    constants:[]string, // the names of its constants, by id
    group:[3]int,
    fingerprint,spv_hash,msl_hash:string,
    abi:string,         // what its code was compiled to bind and lay out against: the engine, the shared structs, the frame, its constants and the parameters of its program
    staged:bool `mirai:"transient"`, // of the generator: its files are in the staging folder, to be published
}

// What a generation of shaders says of its material programs and of what it
// adds to the constants of every view, in SHADER_CATALOG of its folder. A
// material, a post-process effect, an emitter of particles or a sky names a program
// by its id and gives it up to PROGRAM_PARAMETER_BYTES of parameters, laid
// out as the program reflects them.
SHADER_CATALOG :: "catalog.json"
SHADER_CATALOG_VERSION :: 11

Shader_Catalog :: struct {
    version:int,
    fingerprint:string, // of the compiler, the shared includes and every program source
    compiler:string,
    programs:[]Program,
    frame:Frame_Catalog,
    surface_stages:[]Surface_Stage,
}

// What a Surface program is drawn as. Each use has stages of its own (a
// source marked `//! per surface program <uses>`), which a generation
// compiles for a program only when it is built for one of their uses: by the
// assets of the project that draw it so, or by `//! use <uses>` in its source.
// Opaque: the rows of opaque and masked materials; Blend: those of additive
// ones; Glass: those the layers of glass draw, transmissive ones, opaque or
// blended, and blended ones (material_features); Overlay: an overlay layer; Particle_Sprite: the sprites of an effect;
// Mesh: the mesh instances a plugin draws into the G-buffer (the meshes of an
// effect, the micro layers of a pcg graph); Preview: the previews and
// thumbnails of the editor; Impostor: the frames of a far impostor; Decal: the
// rows of decal materials.
Program_Use :: enum u8 {Opaque,Blend,Glass,Overlay,Particle_Sprite,Mesh,Preview,Impostor,Decal}
Program_Uses :: bit_set[Program_Use;u16]
PROGRAM_USE_NAMES :: [Program_Use]string{.Opaque="opaque",.Blend="blend",.Glass="glass",.Overlay="overlay",.Particle_Sprite="particle_sprite",.Mesh="mesh",.Preview="preview",.Impostor="impostor",.Decal="decal"}

program_use_named :: proc(name:string) -> (use:Program_Use,ok:bool) {
    for text,each in PROGRAM_USE_NAMES {if text==name {return each,true}}
    return
}

// The optional parts of the renderer a game may never draw. A renderer makes
// their pipelines with those it starts with, unless it is told to leave some
// for later (render.Renderer_Desc.later): the first frame or call that needs
// one then makes them and waits for the driver. Previews: the thumbnails,
// material captures and previews of an editor; Debug: its debug views and the
// counts of the cost of a frame. A shipped game leaves out the stages of both
// (TOOL_STAGES). Glass: transmissive materials; Decals: decal materials and
// the Decal stage of extensions; Nested: the nested views of extensions,
// which a generation without them (Frame_Catalog.nested) never draws;
// Distortion: what the Blend stage of extensions displaces, which no asset
// declares, so every renderer leaves it for the first frame that distorts.
Render_Feature :: enum u8 {Previews,Debug,Glass,Decals,Nested,Distortion}
Render_Features :: bit_set[Render_Feature;u8]
RENDER_FEATURE_NAMES :: [Render_Feature]string{.Previews="previews",.Debug="debug",.Glass="glass",.Decals="decals",.Nested="nested",.Distortion="distortion"}

render_feature_named :: proc(name:string) -> (feature:Render_Feature,ok:bool) {
    for text,each in RENDER_FEATURE_NAMES {if text==name {return each,true}}
    return
}

// The text of project.RENDER_FEATURES_FILE: their names, one a line.
render_features_text :: proc(features:Render_Features,allocator:=context.allocator) -> string {
    names:=RENDER_FEATURE_NAMES
    b:=strings.builder_make(allocator)
    for feature in features {
        strings.write_string(&b,names[feature])
        strings.write_byte(&b,'\n')
    }
    return strings.to_string(b)
}

// The features render_features_text names; a line that names none is skipped.
render_features_parse :: proc(text:string) -> (features:Render_Features) {
    rest:=text
    for line in strings.split_lines_iterator(&rest) {
        if feature,known:=render_feature_named(strings.trim_space(line));known {features+={feature}}
    }
    return
}

// What a material draws of the optional parts of the renderer by its values,
// as the renderer takes them (gpu_material_values): a decal is a decal, and a
// transmissive one that is opaque or blended is glass, as is a blended one,
// which the layers of glass draw too.
material_features :: proc "contextless" (m:asset.Material_Info) -> Render_Features {
    if m.alpha_mode==.Decal {return {.Decals}}
    if m.transmission>0 && m.alpha_mode==.Opaque || m.alpha_mode==.Blend {return {.Glass}}
    return {}
}

// The stages of the engine only the tools of an editor run, by their names in
// the manifest: a shipped game carries neither them nor what they were
// compiled for a Surface program as (<stem>__<program>[_<variant>]).
TOOL_STAGES :: [?]string{
    "thumbnail.frag","thumbnail_values.frag","preview_backdrop.frag","debug_views.comp","cost_pixels.comp",
}

// A stage compiled for each Surface program built for one of its uses, by
// its name in the manifest without a program (vis_resolve_plain.frag).
Surface_Stage :: struct {name:string,uses:Program_Uses}

// The constants of a view: Gpu_Frame, then the nested views when the
// generation has them, then the struct each extension declared. size 0
// without nested views: Gpu_Frame alone.
Frame_Catalog :: struct {
    size:int,
    nested:bool,
    instance_ids:bool, // the G-buffer keeps the instance that drew each pixel
    extensions:[]Frame_Extension,
}
Frame_Extension :: struct {name:string,offset,size:int}

Program_Domain :: enum u8 {Surface,Postprocess,Vfx,Ui,Sky}
Program_Kind :: enum u8 {Float,Int,Uint,Bool,Texture}
// The surface of a mesh or of what an entity draws, the births a game gives,
// a grid of the world, the bones of the skeleton an entity shows, or the
// transform of an entity.
Program_Resource_Kind :: enum u8 {Surface,Channel,Grid,Bones,Transform}
PROGRAM_STAGE_PARTICLES :: 255 // Program_Stage.over of a stage over the particles

Program :: struct {
    id:u32, // 1-based, in the order of the catalog
    name:string,
    domain:Program_Domain,
    source:string, // builtin/<file>, project/<file> or plugins/<name>/<file>, below include/programs
    size:int,
    parameters:[]Program_Parameter,
    layers:asset.Material_Layers, // of a Surface program: those of the OpenPBR model its source writes
    coverage:bool,                // of a Surface program: it sets alpha, which a masked material may not (its mask map cuts it)
    standard:bool,                // of a Surface program: it builds on the standard model of its material (mirai_surface_standard), whose maps it reads
    reflectance:bool,             // of a Surface program: its source names the specular color, factor or IOR of Mirai_Surface, so what it reflects may depart from what its base color and metallic give
    gi:bool,                      // of a Surface program: it may override diffuse albedo, emission or transmission for GI probe hits; false when standard and only altering non-GI outputs
    reads:Program_Reads,          // of a Surface program: what its evaluation reads of its context
    sun:bool,                     // of a Sky program: its evaluation reads the sun of its context, so its image is drawn again as the sun moves
    attributes:int,               // of a Vfx program: bytes of what it keeps of each particle
    attribute_fields:[]Program_Attribute, // of a Vfx program: the fields of those bytes, in the order it declares them
    resources:[]Program_Resource, // of a Vfx program, in the order it declares them
    stages:[]Program_Stage,       // of a Vfx program, in the order they run
    moves:bool,                   // of a Vfx program: it moves and ages its particles itself
    births:bool,                  // of a Vfx program: it gives how many particles its emitter starts
    prepare:bool,                 // of a Vfx program: it prepares each frame what its emitter keeps
    vertex:Program_Vertex,        // of a Surface program: its function vertex, which moves the vertices of what shows it
    uses:Program_Uses,            // of a Surface program: what it is drawn as, which its stages are compiled for
    detail:f32,                   // of a Surface program: metres of the finest thing it adds to its row; where a pixel spans more, the resolve shows the row (vis_classify.frag); 0: the program everywhere
}

// What a Surface program reads of the context of a point or of a vertex, as
// the generation finds by compiling it with stand-ins and keeping what the
// optimizer leaves: a read behind a branch a parameter turns off counts.
// Time: time, previous_time. View: screen, screen_size, depth, scene_depth,
// eye_distance, view_direction.
// Place: world_position, origin and the object. Particle: what the particle
// that draws the point gives.
Program_Read :: enum u8 {Time,View,Place,Particle}
Program_Reads :: bit_set[Program_Read;u8]

Program_Parameter :: struct {
    name:string,
    kind:Program_Kind,
    components:u8,   // 1 to 4; a texture is one word
    offset:u16,      // bytes into the parameters of the program
    defaults:[4]f64, // a texture has none
    min,max:f64,
    srgb,normal,color:bool,
    group:string, // the section of Details that shows it; empty: the first, without a title
}

// A field of the Attributes of a Vfx program: a Float, Int, Uint or Bool
// scalar or vector, at offset bytes of what it keeps of a particle.
Program_Attribute :: struct {
    name:string,
    kind:Program_Kind,
    components:u8, // 1 to 4
    offset:u16,
}

// A resource of a Vfx program, which each emitter binds by its name: its
// index is its place among those of the program. A grid that is cleared
// starts at zero each stage that writes it.
Program_Resource :: struct {
    name:string,
    kind:Program_Resource_Kind,
    cleared:bool,
}

// A stage of a Vfx program: a pass of its own each step before update, over
// the particles of its emitter or over the cells of one of its grids.
Program_Stage :: struct {
    name:string,
    over:u8,         // the resource of the grid; PROGRAM_STAGE_PARTICLES: the particles
    iterations:u8,   // each after the one before
    writes:u32,      // the grid resources it writes besides the one it goes over, one bit each
}

// The function vertex of a Surface program (`//! vertex`). reach: how far it
// moves a vertex from its rest, in the space of the mesh; with reach_offset,
// the float parameter at those bytes gives it instead.
Program_Vertex :: struct {
    declared:bool,
    reads:Program_Reads, // of the context of a vertex
    reach:f32,
    reach_offset:i32, // -1: reach
}
