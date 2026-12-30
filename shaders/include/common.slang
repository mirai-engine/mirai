// Shared declarations for every Mirai shader: the module base (the scene
// data and its helpers) and what each stage configures, the frame it reads
// above all. Layouts are scalar and mirrored by render/gpu_types.odin (sizes
// are asserted there). The constants shared with the CPU come generated in
// shared_constants.slang from their Odin declarations (render/abi, asset,
// rhi): none is defined in a shader source.
#ifndef MIRAI_COMMON_SLANG
#define MIRAI_COMMON_SLANG
// What the extensions of the generation ask of the stages of the engine: empty
// for a generation without them. Frame_Data ends with the nested views
// (MIRAI_FRAME_NESTED) and the fields of the extensions (MIRAI_FRAME_EXTENSIONS)
// only in the stages that read them; the generation decides which
// (cook/shaders/extensions.odin).
#include <extensions.slang>
#include <material_schema.slang>
#include <shared_constants.slang>
#include "halves.slang"
#include "origin.slang"

import base;
#include "volume.slang"

// One entry per selected ray between probe tracing and lighting. Only surfaces
// need the packed hit, and only emissive ones need unquantized reflectance.
struct Probe_Work {
    uint action;
    uint at;
    uint words[PROBE_HIT_WORDS];
    float gate;
    float3 position;
    float3 arrived;
    float3 emission;
    float3 albedo;
    float3 through;
};

// ---------------------------------------------------------------- frame constants
#ifdef MIRAI_FRAME_NESTED
// A view drawn inside some pixels of another with the same projection: what a
// camera carried by a rigid transform sees. Its pixels have negative opaque
// depth and carry the view index in pixel_views.
struct Nested_View {
    float4 to_world[3];            // rows: carries the camera of the view, and what it would see, to those of the nested one
    float4 from_world_previous[3]; // rows: the inverse of that transform in the previous frame
    float4 eye;                    // the eye of the nested view, as Frame_Data.eye
    float4 opening;                // the plane its pixels are seen through, in the world of the view; zero: none known
    uint4 clusters;                // x its first cluster in the visible list
};
#endif

// A body of a medium the sun and other light reach points through
// (render.frame_media): water under its surface.
struct Media_Body {
    float4 surface;   // x the height of its still surface, y m its waves reach over it; z the share of diffuse light its top lets in; w the index of refraction of its top
    float4 loss;      // rgb 1/m it takes of each colour; w the share of that diffuse light coming down takes
    float4 albedo;    // rgb scattering albedo, w the share scattered forward
    float4 map_place; // of its maps: xy their lowest corner (x, z), zw 1 over their size
    uint4 maps;       // in the texture table, MEDIA_MAP_NONE without: x rgb its loss, a what the sun pattern is times; y rgb what it scatters, a what the light of the sun is times; zw 0
};

// Where a body is, or a dry room, which takes the bodies of lower priority out
// of where it is.
struct Media_Place {
    float4 to_box[3]; // rows: from the place of the frame to its box, whose sides are 1
    float4 room;      // x what it fills of its box (MEDIA_*); y the height of its still surface, of a dry room the height its air starts at; z 1 + the body, 0 a dry room; w 0
};

// A zone where the water of the frame is another (render.Media_Zone): it
// changes what the wet bodies it lies in take and scatter, by its weight.
struct Media_Zone {
    Gpu_Volume volume;
    float4 loss;    // as Media_Body
    float4 scatter; // rgb 1/m of each colour it scatters; w how much of the sun pattern it keeps, as pattern_map.w
    float4 light;   // x what the light of the sun is times in it, y the light around of the sky; zw 0
};

// The bodies of media of a frame and what the light of the sun under them
// is gathered and spread by (sun_through.slang).
struct Media_Frame {
    uint4 counts;           // x bodies, in priority order; y 1 + the body the pattern lies under, z 1 + the body of the band, 0 none; w MEDIA_SHAFTS_EVEN
    uint4 pattern_textures; // in the texture table: of the pattern its planes 0 to 3 (rgba) and 4 (r), of what scales it over a square the same
    float4 pattern_map;     // x texels a metre, yz the texel of the origin, w its strength: what it changes of the sun (media_pattern)
    float4 pattern_varied;  // of its second reading: xy the texel of the origin where the turned grid repeats, zw the origin in turns of the patches
    float4 pattern_depths;  // m under the surface of its planes 0 to 3
    float4 pattern_more;    // x of plane 4; y m of the patches of the second reading, 0 one reading; z texels across it; w m from the eye of the view the bodies are clear to it (media_clear)
    float4 pattern_local;   // of the square what scales it covers: xy its lowest corner (x, z), z m across, 0 none; w 0
    float4 band;            // of the square the band of the waves covers: xy its lowest corner (x, z), z m across, 0 none; w m the waves reach over and under the still surface
    uint4 band_texture;     // x in the texture table: r the height of the surface over its still height, gb x and z of its normal; y a bit for each zone, and over 16 bits for each the view can meet, z 1 when some body has maps; w how many places
    Media_Body bodies[MEDIA_BODIES];
    Media_Place places[MEDIA_BODIES + MEDIA_CUTS]; // of the bodies and the dry rooms, in priority order
    Media_Zone zones[MEDIA_ZONES]; // in the order they apply
};

struct Frame_Data {
    float4x4 view;                 // it and the view_proj ones take a point from the eye: camera_position, prev_eye for prev_view_proj (view_clip of scene.slang)
    float4x4 proj;
    float4x4 view_proj;
    float4x4 inv_view_proj;
    float4x4 prev_view_proj;       // previous frame, without jitter
    float4x4 view_proj_unjittered; // current frame without the TAA sub-pixel jitter
    float4 camera_position;   // xyz, w = near plane
    float4 camera_forward;    // xyz, w = far plane
    float4 sun_direction;     // xyz towards the sun, w = 0 no sun, 1 active, SUN_UNSHADOWED active and no ray goes to it
    float4 sun_color;         // rgb its illuminance over pi, render units (above the air of an atmosphere: sun_light), w = the angular radius of its disc in the sky; 0: it is not seen
    float4 sky_color;         // rgb sky luminance in render units or atmospheric tint, w = the light scale: render units per nit
    float4 background;        // rgb luminance shown where no geometry is visible, render units (with an image, what multiplies it), w = 1 to use it instead of the sky
    float4 frustum[6];        // world planes (xyz normal, w distance), inside when dot >= 0
    float4 volume_cascades[2 * VOLUME_CASCADES_MAX]; // xyz the place of the probe at the lowest corner of each cascade, relative to the origin, w its spacing
    uint4 volume_counts;    // xyz probes of a cascade along each axis, w cascades
    uint4 volume_atlas;     // x = probes per atlas row, y = irradiance tile, z = distance tile, w = first gloss row, zero without probes
    float2 resolution;
    float2 inv_resolution;
    uint frame_index;
    uint light_nodes;       // of the light tree; 0: no local light
    uint instance_count;
    uint debug_view;
    float indirect;         // what multiplies the light of the probe volume, or of the sky that stands for it without GI, where a view or a medium takes it (render.scene_set_indirect); the probes gather without it
    float exposure;         // the scene-linear value of one render unit, as a frame before exposed the view
    uint own;               // bits 0-7: 1 + the local slot whose body (INSTANCE_FLAG_OWNED) is the view's own, 0: none; bits 16-31: how much of it the view fades out, unorm
    uint flags;             // FRAME_FLAG_*
    uint shadowless_lights;  // the root of the tree of the local lights that cast no shadows (render/light_tree.odin), which ends at light_nodes; 0: none
    float3 ground;          // xy where the first chunk of the table of the color of the ground starts along x and z, relative to the origin; z chunks a metre (mirai_ground_color)
    float4 jitter;            // xy current TAA jitter in render pixels, zw previous
    float4 texturing;         // x = mip bias of rasterized material textures
    float4 screen;            // xy what the view draws of its targets at the internal resolution, resolution over their size (screen_uv of scene.slang); zw the resolution the frame before drew
    float4 time; // current, previous simulation time in seconds
    // The ray of the pixel at uv: a point at linear depth d along it is
    // (eye_origin + eye_du * uv.x + eye_dv * uv.y) + d * (ray_origin + ray_du * uv.x + ray_dv * uv.y),
    // whatever the projection.
    float4 eye_origin;
    float4 eye_du;
    float4 eye_dv;
    float4 ray_origin;
    float4 ray_du;
    float4 ray_dv;
    float4 eye;              // the eye as a point (xyz, 1), or the direction towards it (xyz, 0) for a parallel projection
    float4 depth_plane;      // the linear depth of a world point: dot(xyz, point) + w
    float4 prev_depth_plane; // the same for the previous camera
    float4 prev_eye;         // xyz the eye of the previous camera, which prev_view_proj takes points from
    float4 clip_plane;       // world plane nothing is drawn behind; zero for none
    float2 footprint;        // x width of a pixel at depth 0, y what it grows by per unit of depth
    uint layers;             // the instances the view draws: those whose layers share a bit with these
    uint ground_table;       // that table in the texture table, GROUND_TABLE chunks a side for every height and then for each slab, each the texture of its chunk in two bytes; 0: none
    float4 ground_slabs;     // x where the first slab of that table starts along y, relative to the origin; y slabs a metre, 0: none; zw 0
    float4 sky_map;          // x = the image of the sky in the texture table, y = 1 for an atmosphere lit by the sun, z = its last level, w = 1 with an image
    float4 sky_orientation;  // the turn of the sky, a quaternion (xyz, w): a direction of the world is one of the sky by its inverse
    float4 sky_from;         // rgb as sky_color, a how much of it still shows
    float4 sky_from_map;     // the image it changes from, as sky_map
    float4 background_map;   // the image of the background, as sky_map, turned as the sky; y = 1 when what reflects the sky shows the background
    float4 tint;             // rgb what the image is multiplied by before the display; w the Display_Transform of the view (display_encode_view)
    Air_Data air;            // the air of an atmosphere (sky_map.y), with sun_color the light of the sun above it
    int4 origin;             // xyz what every place of the frame is relative to (render/origin.odin), in steps of ORIGIN_STEP: what it adds to a place, origin.slang
    float4 scene_box[2];     // xyz the lowest corner of what rays meet, relative to the origin, then the highest; low above high: nothing (scene_reach)
    int4 volume_cells[2 * VOLUME_CASCADES_MAX]; // xyz world corner, w packed bytes of wrapped xyz and level
    float4 volume_split;     // bisector, positive in the second focus, zero with one focus
    float4 volume_second;    // xyz second center, w 1 when active
    float4 volume_center;    // xyz where the cascades centre, relative to the origin, which moves on smoothly as they step a cell at a time
    float4 detail_eye;       // where the levels of detail are chosen from (xyz) and its near plane (w): the eye of the view, or that of render.Frame_Detail
    float4 detail_footprint; // xy as footprint, zw mean extinction (1/m) and its reach (m)
    float4 cut;              // x the error in pixels the cut of the levels of the meshes allows (Settings.lod_error_pixels); 0 draws level 0. y the pixels across below which an instance is not rasterized (Settings.instance_min_pixels); 0 draws every one. z and w the radii in metres of ambient wind and timed vertex programs respectively, 0 disables each
    uint4 batches;           // the batches drawn (scene.slang): x their instance slots, y the first word of their group table in the u32 pool, z how many, w how many rays meet
    uint4 moved;             // what casts shadows and changed since the frame before (occluder_changed of trace.slang): x the boxes of moved_boxes, y the lights of moved_lights, z MOVED_* bits, w scattering changes
    float4 moved_boxes[OCCLUDER_CHANGES_MAX * 2]; // low (w: the instance, as bits; OCCLUDERS_MANY: several), then high, relative to the origin
    uint4 moved_lights[LIGHT_MOVES_MAX / 4];
    float4 scatter_changes[LIGHT_MOVES_MAX];
    float4 sun_shares;       // x what of the light of the sun the probes gather, y what of it media scatter (Sun_Desc.indirect and scattering), z what of the light of the sky lights the scene (1 - Environment.sky_dimmed); w 0
    float4 light_grid;       // minimum corner of the first cell, metres per side
    uint4 light_cells;       // xyz grid dimensions, w number of cells with a shadow table
    uint4 dynamic_lights;    // the lights an extension writes on the GPU (render.frame_dynamic_lights): x the index of their header in lights, 0: none; y the most of them; z the index of the first; w 0 (dynamic_light_count of lighting.slang)
    uint4 vertex_programs[VERTEX_PROGRAM_TABLE]; // of each 64 Surface programs by id, xy a bit each whose function vertex moves the batches drawn, its stages made; z how many programs before them do (vertex_program_slot of scene.slang); w 0
    uint4 mask_programs[MASK_PROGRAM_SLOTS / 4]; // the ids of the Surface programs that cut their masked materials in raster bins of their own (mask_program_slot of scene.slang), by slot, then 0
    uint4 sun_maps;          // x the levels of the sun the view drew this frame, the finest first (sun_shadow_seen of shadow_maps.slang), 0: none
    uint4 sun_map_rows[SUN_MAP_ROWS];
    Media_Frame media;       // the bodies of media of the frame (render.frame_media), relative to the origin
#ifdef MIRAI_FRAME_NESTED
    Nested_View nested[NESTED_VIEW_CAPACITY]; // nested[i - 1] for the pixels whose view index is i
#endif
#ifdef MIRAI_FRAME_EXTENSIONS
    MIRAI_FRAME_EXTENSIONS
#endif
};

// The maps of a material (MATERIAL_MAP_* of the schema, asset.Material_Maps
// says what each one holds) are the index of its texture and of its
// transform. A texture is an index into the texture table, INVALID for none;
// each one multiplies the value it belongs to.
// The occlusion texture of a material whose occlusion is the red of its
// metallic-roughness texture, placed the same way: one sample serves both.
#define MATERIAL_OCCLUSION_PACKED 0xFFFFFFFEu

// What the vertex shader tells the fragment shaders of an instance.
#define RASTER_HIGHLIGHT_MASK 31u // outline level
#define RASTER_FLAG_BACK 32u      // the fragment shows the back of its triangle: its stage sets it from its facing (raster_facing)
#define RASTER_FLAG_FADING 64u    // what fades out by the unorm16 of bits 16-31: the body the view fades out (view_body_fade), or an instance of a batch near its cull distance
#define RASTER_FLAG_TURNED 128u   // the triangle is drawn in the order of its mesh by an instance that mirrors it: its facing is the other way (raster_facing)
#define RASTER_FADE_SHIFT 16u

// Probe.cell.w flags: traced for its cell and seeing out of geometry; inside
// geometry; marked before its chosen update (ddgi_select.comp);
// what is kept of its rays is what they found from where
// it is (probe_hits.slang); the times it moved in its cell, PROBE_MOVE each;
// and one of its rays met what changes with nothing that says so (a program
// that reads the time, the gate or a light of an extension), which keeps it
// traced by turns; and the frames it waits for its next turn, 1 << this
// field (PROBE_WAIT each), longer while its turns leave its light where it
// was (ddgi_relocate.comp).
#define PROBE_VALID 1
#define PROBE_BURIED 2
#define PROBE_MARKED 4
#define PROBE_KEPT 8
#define PROBE_MOVE 16
#define PROBE_MOVES 0x70
#define PROBE_PASSING 0x80
#define PROBE_WAIT 0x100
#define PROBE_WAITS 0xF00

// Through GLSL intrinsics, which Slang expands into arithmetic in a source
// that is not a module; a module takes them by `import glsl` as the native
// instructions instead, other code than the stages have always run.
float3 unpack_normal(uint packed) { return oct_decode(unpackSnorm2x16(packed)); }
float4 unpack_rgba8(uint packed) { return unpackUnorm4x8(packed); }

// What of the light of a light the probes gather (x) and media scatter (y),
// from the halves in its axis.w (render.light_shares); a pass that writes a
// light gives them with light_shares_bits.
float2 light_shares(Light light) {
    uint bits = asuint(light.axis.w);
    return float2(half_value(bits & 0xffffu), half_value(bits >> 16u));
}
float light_shares_bits(float indirect, float scattering) {
    return asfloat(half_bits(max(indirect, 0.0)) | (half_bits(max(scattering, 0.0)) << 16u));
}

// The irradiance atlases of the probe volume and the radiance of its rays
// hold the light raised to 1/PROBE_LIGHT_GAMMA, as RTXGI: in half floats, the
// light of a room hundreds of times dimmer than the strongest light of the
// scene (whose light scale it is) stays out of the denormals, where it faded.
// The encoded value is the nearest half float: the device may store a float
// in a half by cutting it toward zero, and then a probe whose light rises by
// less than a step of the half never takes it, and settles short. A light
// that is not finite is none, not the largest half.
#define PROBE_LIGHT_GAMMA 5.0
float3 probe_light_encode(float3 light) {
    float3 e = pow(max(finite_or_zero(light), float3(0.0)), float3(1.0 / PROBE_LIGHT_GAMMA));
    return float3(half_value(half_bits(e.x)), half_value(half_bits(e.y)), half_value(half_bits(e.z)));
}
float3 probe_light_decode(float3 stored) { return pow(max(stored, float3(0.0)), float3(PROBE_LIGHT_GAMMA)); }
// The square root of the irradiance a stored value stands for, which a read blends.
float3 probe_light_root(float3 stored) { return pow(max(stored, float3(0.0)), float3(0.5 * PROBE_LIGHT_GAMMA)); }

#endif
