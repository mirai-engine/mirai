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
SLOT_VERTICES         :: 6  // the words of the geometry
SLOT_VALUES           :: 7  // the pool of words of the scene
SLOT_MATERIALS        :: 8
SLOT_LIGHTS           :: 9
SLOT_CHAINS           :: 10
SLOT_LEVELS           :: 11
SLOT_INDICES          :: 12
SLOT_COPIES           :: 13 // what the cull of the view leaves of each copy it draws
SLOT_LIGHT            :: 14 // the constants of the light of a view (light.slang)
SLOT_MATERIAL_SAMPLER :: 15
SLOT_LIGHT_LISTS      :: 16 // the local lights of a view and which of them each place takes
TEXTURE_FEEDBACK_SLOT :: 17
SLOT_SKY_LIGHT        :: 18 // the light of the sun and the Sky at the eye, and of what surrounds it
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
SLOT_LIGHT_FACES      :: 29 // the faces of the maps of the local lights
SLOT_EXTRA            :: 30 // what a pixel of the G-buffer has past its color, normal and surface (gbuffer.slang)
SLOT_VIEWS            :: 31
SLOT_VISIBILITY       :: 32
SLOT_SUN_MAPS         :: 33
SLOT_MEDIUM           :: 34 // what lies of the medium of the view before each depth (medium.slang)
SLOT_LIGHT_ATLAS      :: 35 // the maps of the local lights
SLOT_AROUND           :: 36 // what surrounds the eye, lit
SLOT_AROUND_NEAR      :: 37 // and how near each of its texels is
// The aerial perspective of the view (render/air.odin): what the air between the eye and each place does to its light.
SLOT_AERIAL           :: 38
SLOT_AMBIENT          :: 39 // the share of the sky that reaches each pixel and the light that comes back to it
SLOT_SUN_TINT         :: 40 // what glass lets through of the sun
SLOT_DRAW             :: SLOT_PASS9

// The finest level the passes that shade surfaces sample of each texture
// (render/texture_residency.odin): words before the first texture (the first
// says how many textures the passes may write), and the code of a level:
// steps of 1/TEXTURE_FEEDBACK_STEPS from TEXTURE_FEEDBACK_LOW, below
// TEXTURE_FEEDBACK_CODES.
TEXTURE_FEEDBACK_FIRST :: 1
TEXTURE_FEEDBACK_LOW   :: -32
TEXTURE_FEEDBACK_STEPS :: 16
TEXTURE_FEEDBACK_CODES :: 64 * TEXTURE_FEEDBACK_STEPS

// The texture table: its first entries hold the tables of the renderer.
TEXTURE_RESERVED          :: 4
DFG_TEXTURE               :: 0
AIR_TRANSMITTANCE_TEXTURE :: 1
AIR_SCATTERING_TEXTURE    :: 2
AIR_SKY_TEXTURE           :: 3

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
SUN_UNSHADOWED       :: f32(2)
ORIGIN_STEP          :: f32(1024)

// Gpu_Frame.flags.
FRAME_FLAG_STUDIO :: 8   // a preview lit by the analytic studio
FRAME_FLAG_GRID   :: 16
FRAME_OWN_VIEWMODEL :: u32(1) << 8 // of Gpu_Frame.own: the view draws the viewmodel of its body
FRAME_FLAG_NESTED :: 512 // the view added nested views: the views target names the view of each pixel (pixel_view)

// Gpu_Instance.meta: the mesh in x, the flags in w.
INSTANCE_MESH_MASK          :: u32(0xffffff)
INSTANCE_UNSHADOWED         :: u32(1) << 26
// Of the viewmodel of a local body (with INSTANCE_FLAG_OWNED), which the view
// of that body alone draws, at the place render.Gpu_Frame.viewmodel gives it,
// and which casts no shadow.
INSTANCE_VIEWMODEL          :: u32(1) << 29
INSTANCE_FLAG_GLASS         :: u32(1) << 27
INSTANCE_FLAG_DECAL         :: u32(1) << 28
#assert(INSTANCE_VIEWMODEL & (INSTANCE_MESH_MASK | INSTANCE_UNSHADOWED | INSTANCE_FLAG_GLASS | INSTANCE_FLAG_DECAL) == 0)
INSTANCE_FLAG_HIDDEN        :: 1
INSTANCE_FLAG_COLLAPSED     :: 2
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

// The streams of the blocks of the levels of a chain (Gpu_Chain.flags): those
// of asset.Mesh_Flag, and what moves it.
CHAIN_FLAG_COLORS  :: 1
CHAIN_FLAG_UV1     :: 2
CHAIN_FLAG_SURFACE :: 4
CHAIN_FLAG_WIDE    :: 8  // its uvs are f32

// The words of the geometry.
Gpu_Posed_Vertex :: struct {
	position: [3]f32,
	normal:   u32, // octahedral snorm16x2
	tangent:  u32, // std/math tangent_pack
}
PLACE_WORDS      :: size_of(asset.Vertex_Place) / 4
ATTRIBUTE_WORDS  :: size_of(asset.Vertex_Attributes) / 4
ATTRIBUTE_WORDS_WIDE :: size_of(asset.Vertex_Attributes_Wide) / 4
UV1_WORDS        :: size_of(asset.Vertex_Uv1) / 4
UV1_WORDS_WIDE   :: size_of(asset.Vertex_Uv1_Wide) / 4
SURFACE_WORDS    :: size_of(asset.Surface_Vertex) / 4
SKIN_WORDS       :: size_of(asset.Skin_Vertex) / 4
POSED_WORDS      :: size_of(Gpu_Posed_Vertex) / 4
LEVELS_MAX       :: asset.MESH_MAX_LEVELS // of a chain
BATCH_GROUP      :: 64
BATCH_WORDS      :: 6

// The cull (render/cull.odin). A copy is an instance or an instance of a
// batch, of one slot of one chain of its mesh: an item is the copies of an
// instance or of a batch. A draw is a run of triangles of one level drawn by
// one pipeline: the items of one slot, chain and class share the draws of
// their levels, one after another.
CLASS_FRONT   :: 1 // drawn by its back faces: of copies that mirror their mesh
CLASS_BOTH    :: 2 // seen from both sides; with neither, its back faces are left out
CLASS_TESTED  :: 4 // its pixels are cut, by its mask or by what fades it
CLASS_POSED   :: 8 // its vertices are where a pose put them
CLASSES       :: 16
// Gpu_Cull_Item.flags.
ITEM_BATCH    :: 1 // the copies of a batch: base is the slot of its first instance
ITEM_POSED    :: 2 // it draws the level its pose is of
ITEM_SHADOW   :: 4 // it casts shadows
ITEM_MASKED   :: 8 // its material cuts its triangles by a mask
// The word of a copy that holds its instance, and the words of its morph and level.
COPY_MIRRORED     :: u32(1) << 31 // its transform turns its triangles around
COPY_INSTANCE     :: u32(0x7fffffff)
COPY_LEVEL_SHIFT  :: 16 // its level, over its morph (unorm16)
COPY_POSED        :: u32(1) << 20
COPY_RICH         :: u32(1) << 21 // the resolve of its pixels takes all it may have (resolve.frag)
COPY_COLORED      :: u32(1) << 22 // the colors of its vertices count
COPY_WIDE         :: u32(1) << 23 // its uvs are of 32 bits
COPY_SWAYED       :: u32(1) << 24 // the vertex hook moves it
COPY_WET_SHIFT    :: 25 // unorm7
CULL_GROUP        :: 64 // copies or items a group of the cull takes
CULL_FEW          :: 16 // the copies of a batch of no more are taken alone, each a single
CULL_SINGLE_COPY  :: 27 // of a single, the bit its copy starts at; below, its item
CULL_DISPATCH_X   :: u32(32768) // the groups in a row of a dispatch of the cull that takes more of them than a dispatch has across
// The words of the state of a cull (render.Gpu_Cull_State).
CULL_SINGLE_DISPATCH    :: 0
CULL_SINGLES            :: 3
CULL_CHUNK_DISPATCH     :: 4
CULL_CHUNKS             :: 7
CULL_PICK_DISPATCH      :: 8  // of the early and of the late picks, three words and their count
CULL_PICKS              :: 11
CULL_LATE_DISPATCH      :: 12
CULL_LATE_PICKS         :: 15
CULL_CANDIDATE_DISPATCH :: 16
CULL_CANDIDATES         :: 19
CULL_COPIES             :: 20
CULL_LISTED             :: 21
CULL_PROBE              :: 22 // of the instance probed: CULL_PROBE_* bits
CULL_PROBE_LEVEL        :: 23 // and LEVELS_MAX less its finest level drawn
CULL_PROBE_TESTED       :: 1
CULL_PROBE_SHOWN        :: 2 // not hidden, and in the layers of the view
CULL_PROBE_INSIDE       :: 4 // in its planes
CULL_PROBE_DRAWN        :: 8
CULL_STATS              :: 24 // of both phases: draws, copies and triangles drawn
CULL_LARGE_DISPATCH     :: 28
CULL_LARGES             :: 31
CULL_STATE_WORDS        :: 32
// The words of the arguments of a view: the draws of each class, of the early
// phase and of the late one, then the draws, DRAW_WORDS each: indices,
// instances, first index, first vertex, first instance.
DRAWS_FIRST             :: 2 * CLASSES
DRAW_WORDS              :: 5

// Gpu_Entry.flags: an entry is a layer its instance shows over its own surface; it adds what it gives;
// its instance draws its triangles there cut by a mask, at the level of those.
ENTRY_LAYER             :: 1
ENTRY_ADDS              :: 2
ENTRY_MASKED            :: 4

// The classes of the pixels of a Surface program (program_depth.frag).
RESOLVE_CLASSES         :: 3
RESOLVE_PLAIN           :: 0
RESOLVE_SWAYED          :: 1 // plain but for the vertex hook
RESOLVE_RICH            :: 2

// The maps of the lights (render/maps.odin): the levels of the sun, the
// directions of the sky, and what their cull draws into: the atlas of both, that
// of the local lights, and two faces of what surrounds the eye.
SUN_LEVELS              :: 8
SKY_TURNS               :: 4
MAP_TARGETS             :: 4
MAP_TARGET_AROUND       :: 2
// What a map draws of a copy of many triangles: the parts of its level that
// meet its face, each PART_TRIANGLES of its triangles one after the other.
PART_TRIANGLES          :: 128
PARTS_LEAST             :: 1024    // triangles of the levels that have parts
PART_WORDS              :: 3       // the box of a part in the grid of its chain, the corners of 16 bits
PARTS_LARGE             :: 64      // parts a thread tests
PART_DRAWS              :: 8192    // of each class that is not posed, of a target
MAP_ARGUMENTS           :: (MAP_TARGETS + MAP_TARGET_AROUND) * CLASSES // words before the draws of the maps: how many of each class of each target, then of their parts
PART_FACE_BITS          :: 12      // of the last word of a large pick: its face; above, its parts by PARTS_LARGE
// What surrounds the eye (render/around.odin): texels a side of a face of its
// cube, and the levels of each, each half the one before.
SHADE_TILES_HEAD        :: 20 // words of the dispatches of the lists of the tiles of the shade (shade_tiles.comp)
// What a machine draws of the light of a view (Light_Frame.quality.x of light.slang).
QUALITY_SOFT            :: 1  // shadows of the sun with a penumbra
QUALITY_CONTACT         :: 2  // and those of the image
QUALITY_BOUNCE          :: 4  // light comes back from what surrounds the eye and from the ground
QUALITY_AROUND          :: 8  // reflections show what surrounds the eye
QUALITY_REFRACT         :: 16 // glass bends and spreads what shows through it
AROUND_SIDE             :: 128
AROUND_LEVELS           :: 5

// The local lights of a view (light_lists.slang, render/local_lights.odin), in
// words of their buffer.
LIGHT_TILE              :: 16 // pixels a side of a tile of the view
LIGHT_TILE_LIGHTS       :: 64 // rows a half of a tile takes
LIGHT_TILE_WORDS        :: 1 + 2 * (LIGHT_TILE_LIGHTS / 2 + 1) // how far from the eye its far half begins, then of each half the list
LIGHT_GROUP             :: 16 // rows of a group
LIGHT_GROUPS            :: 256
LIGHT_ROW_WORDS         :: 28
LIGHT_WORDS_GROUPS      :: 16
LIGHT_ONE_FACE          :: u32(256)    // of the mask of a row: its one face stands for every direction
LIGHT_CLUSTERS_X        :: 16          // columns, rows and slices of the clusters of a view
LIGHT_CLUSTERS_Y        :: 9
LIGHT_CLUSTERS_Z        :: 24
LIGHT_CLUSTER_LIGHTS    :: 64          // rows a cluster takes
SUN_SHOWN               :: 32          // cells a side of a level of the sun the view may read, a bit each
LIGHT_DYNAMIC           :: u32(0x8000) // of an entry of a tile: a light an extension wrote (Gpu_Frame.dynamic_lights)

// The levels of the depth pyramid a dispatch of hiz.comp makes.
DEPTH_PYRAMID_BATCH :: 4

// Local lights.
GPU_LIGHT_POINT            :: -2.0
GPU_LIGHT_RECT             :: -3.0
// No sphere or capsule of light is narrower than this radius, metres: a light
// of radius 0 is one of this, in its light, its highlight and its shadow.
LIGHT_RADIUS_MIN           :: f32(0.01)
// The bit of the image word of a light (Gpu_Light.size.w) whose other bits
// are the entry of the texture table it projects; without it, those of a
// rectangle are the material row whose emission it shows.
GPU_LIGHT_TEXTURE          :: u32(1) << 31
// The lights an extension writes on the GPU each frame (frame_dynamic_lights):
// at most this many, after a header in the tail of the buffer of the lights.
DYNAMIC_LIGHTS_MAX         :: 512

// The tables of the lobe and of the air, and the display.
DFG_SIZE               :: 64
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
	None, Albedo, Normal, Motion, Depth, Roughness, Metallic, Emission, Occlusion, Unlit, Levels,
	Sun, Local_Lights, Ambient, Around, // the light of each pixel on a white surface there
}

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
INSTANCE_ROW_SHARED    :: u32(1) << 31 // of the word that says a row: the instance shows otherwise more of it than the parameters of its program
INSTANCE_ROW_WORDS     :: 1 + MATERIAL_WORDS + MATERIAL_BLOCK_WORDS + PROGRAM_PARAMETER_BYTES / 4
// The words of a row of the material table (render.Gpu_Material_Row): the
// values shading holds, then the blocks of its layers, and from
// MATERIAL_PARAMETERS_WORD the parameters of its program.
MATERIAL_WORDS           :: 29 + len(asset.Material_Map_Kind)
MATERIAL_BLOCK_WORDS     :: 28
MATERIAL_PARAMETERS_WORD :: (MATERIAL_WORDS + MATERIAL_BLOCK_WORDS + 4 + 8 * len(asset.Material_Map_Kind) + 3) &~ 3
// The bits of what the program of a row does (render.Gpu_Material_Volume.flags).
MATERIAL_PROGRAM_CHANGING    :: 1 // what it gives a point changes with nothing that says so: it reads the time
// From this bit of those flags, what a decal row writes (asset.Decal_Writes),
// and from MATERIAL_DECAL_ORDER_SHIFT its order (asset.Material_Decal.order, 16 bits).
MATERIAL_DECAL_SHIFT       :: 2
MATERIAL_DECAL_ORDER_SHIFT :: 16

// The limits of a program of the catalog, and how many programs a view draws.
PROGRAM_CAPACITY         :: 1024
PROGRAM_PARAMETER_BYTES  :: 256
PARTICLE_ATTRIBUTE_BYTES :: 1024
PROGRAM_RESOURCES        :: 16
PROGRAM_STAGES           :: 32

// What a generation of shaders publishes in its folder (SHADER_MANIFEST): its
// stages with their bindings and the files of their code, which the renderer
// loads and the next generation reuses.
SHADER_MANIFEST :: "manifest.json"

Shader_Manifest :: struct {
    version:int,
    compiler:string,
    engine:string, // what the engine stages bind and lay out: the renderer loads only those of its own
    catalog:string,
    shaders,program_stages,extensions,tests:[]Shader_Entry,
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
    staged:bool `mirai:"transient"`, // of the generator: its files are in the staging folder, to be published
}

// What a generation of shaders says of its material programs and of what it
// adds to the constants of every view, in SHADER_CATALOG of its folder. A
// material, a post-process effect, an emitter of particles or a sky names a program
// by its id and gives it up to PROGRAM_PARAMETER_BYTES of parameters, laid
// out as the program reflects them.
SHADER_CATALOG :: "catalog.json"
SHADER_CATALOG_VERSION :: 10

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
// Opaque: the rows of opaque and masked materials; Blend: those of blended
// ones; Particle_Sprite: the sprites of an effect;
// Mesh: the mesh instances a plugin draws into the G-buffer (the meshes of an
// effect, the micro layers of a pcg graph); Preview: the previews and
// thumbnails of the editor; Impostor: the frames of a far impostor; Decal: the
// rows of decal materials, and those an instance shows over its own.
Program_Use :: enum u8 {Opaque,Blend,Particle_Sprite,Mesh,Preview,Impostor,Decal}
Program_Uses :: bit_set[Program_Use;u8]
PROGRAM_USE_NAMES :: [Program_Use]string{.Opaque="opaque",.Blend="blend",.Particle_Sprite="particle_sprite",.Mesh="mesh",.Preview="preview",.Impostor="impostor",.Decal="decal"}

program_use_named :: proc(name:string) -> (use:Program_Use,ok:bool) {
    for text,each in PROGRAM_USE_NAMES {if text==name {return each,true}}
    return
}

// The optional parts of the renderer a game may never draw. A renderer makes
// their pipelines with those it starts with, unless it is told to leave some
// for later (render.Renderer_Desc.later): the first frame or call that needs
// one then makes them and waits for the driver. Previews: the thumbnails,
// material captures and previews of an editor, whose stages a shipped game
// leaves out (TOOL_STAGES); Decals: decal materials, the layers of instances and
// the Decal stage of extensions; Nested: the nested views of extensions,
// which a generation without them (Frame_Catalog.nested) never draws;
// Distortion: what the Blend stage of extensions displaces, which no asset
// declares, so every renderer leaves it for the first frame that distorts.
Render_Feature :: enum u8 {Previews,Decals,Nested,Distortion}
Render_Features :: bit_set[Render_Feature;u8]
RENDER_FEATURE_NAMES :: [Render_Feature]string{.Previews="previews",.Decals="decals",.Nested="nested",.Distortion="distortion"}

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
// as the renderer takes them (gpu_material_values).
material_features :: proc "contextless" (m:asset.Material_Info) -> Render_Features {
    return {.Decals} if m.alpha_mode==.Decal else {}
}

// The stages of the engine only the tools of an editor run, by their names in
// the manifest: a shipped game carries neither them nor what they were
// compiled for a Surface program as (<stem>__<program>[_<variant>]).
TOOL_STAGES :: [?]string{
    "thumbnail.frag","thumbnail_values.frag","preview_backdrop.frag",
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
