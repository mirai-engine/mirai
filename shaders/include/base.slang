// What every Mirai shader shares and no stage configures: the constants of
// the math, the scene data the CPU lays out (mirrored by render/gpu_types.odin,
// whose sizes are asserted there) and the helpers that read and pack it. A
// module: every generation compiles it once (cook/shaders, modules_compile)
// and each stage imports it instead of checking it again. common.slang imports
// it for the stages.
module base;
#include <material_schema.slang>
#include <shared_constants.slang>

public static const float PI = 3.14159265358979;
public static const float INV_PI = 0.31830988618379;
public static const float FLT_MAX = 3.402823e+38;
public static const uint INVALID = 0xFFFFFFFFu;

// The precision of the colors, normals and terms of a BRDF a stage holds in
// its registers: half floats, which take half the registers of a float on the
// GPUs that run them. Depth, positions, world-space math, distances, light
// intensities and sums stay float. A half is only computed: buffers, textures
// and what passes between stages stay float, and its bits are never taken
// (cook/shaders refuses a stage that does). A device that runs no half float
// runs the same code with every half a float (rhi.Features.fp16,
// rhi/shader_half.odin); MIRAI_HALF_PRECISION 0 makes them float in the source.
#ifndef MIRAI_HALF_PRECISION
#define MIRAI_HALF_PRECISION 1
#endif
#if MIRAI_HALF_PRECISION
public typealias mhalf = half;
public typealias mhalf2 = half2;
public typealias mhalf3 = half3;
public typealias mhalf4 = half4;
#else
public typealias mhalf = float;
public typealias mhalf2 = float2;
public typealias mhalf3 = float3;
public typealias mhalf4 = float4;
#endif
// Past this a half is infinite: what a half holds is clamped below it first.
public static const float MHALF_MAX = 65504.0;


// The air of an atmosphere (render.Gpu_Air), in metres. Its density falls
// with altitude: Rayleigh and Mie by e every scale height, ozone as a tent
// around the middle of its layer.
public struct Air_Data {
    public float4 rayleigh;       // rgb what a metre of air at the ground scatters, w its scale height
    public float4 mie;            // rgb what a metre of haze at the ground scatters, w its scale height
    public float4 mie_absorption; // rgb what it absorbs, w the anisotropy of its phase
    public float4 ozone;          // rgb what a metre of the middle of the ozone layer absorbs, w that altitude
    public float4 planet;         // x the radius of the ground, y that of the top of the air, z the half width of the ozone layer, w the altitude of the eye over the ground
    public float4 ground;         // rgb the albedo of the ground of the planet, w the angular radius of the sun, radians
    public float4 rows;           // x the row of the sky of the eye in AIR_SKY_TEXTURE, yzw 1 over what crosses the air straight up from the ground
};

// ---------------------------------------------------------------- scene data
// A whole vertex, which thumbnails and previews upload for themselves. The
// scene keeps its vertices in clusters, read by geometry.slang alone.
public struct Vertex {
    public float3 position;
    public uint normal;       // octahedral snorm16x2
    public float2 uv;           // origin at the top left of the image, v downwards
    public uint color;        // rgba8 unorm: rgb multiplies the base color
    public uint material;     // row of the material table
    public float2 uv1;
    public uint tangent;      // pack_tangent: MikkTSpace, with the sign of its bitangent
};
// A vertex of the geometry of a thumbnail, with the emission of its instance.
public struct Thumbnail_Vertex { public Vertex vertex; public float3 emission; };
// A vertex of UI geometry in points, 40 bytes written by the engine.
public struct Ui_Vertex { public float3 position; public float4 color; public uint material; public float2 uv; };
// The parameters of a post-process effect. exposed: before the tonemap the
// effect sees the image exposed, scene-linear values where middle gray is
// 0.18, whatever the light of the scene.
// outlined: the outline mask holds this frame (mirai_outline).
public struct Post_Parameters { public uint program; public uint exposed; public uint outlined; public float fade; public float4 values[16]; };

// A chain of a mesh (render.Gpu_Chain): the levels of a part of it, from the
// finest to the empty one past its coarsest, in the index pool, CHAIN_WORDS
// each, read by geometry.slang.
public struct Chain {
    public float3 corner;       // of the grid of its places, in the space of its mesh
    public float span;          // a step of the grid
    public float3 bounds_min;   // of every level of it
    public float3 bounds_max;
    public float4 uv;           // the box of its uvs: lowest, then size
    public float4 uv1;
    public uint first_level;    // of the levels of its mesh
    public uint level_count;
    public uint flags;          // CHAIN_FLAG_*
    public uint first_number;   // of the vertices of its mesh, that of the first of its finest level
    public float detail;        // the finest level of it in the pools: no view draws it finer
    public uint wanted;         // its entry in the levels the views ask for (render/levels.odin)
};
// A level of a mesh (render.Gpu_Level): where its block is in the vertex pool
// (INVALID while it is not there), its vertices, its error and that of where
// a mask cuts it, the number of its first vertex, its clusters and its chain.
public struct Level {
    public uint base;
    public uint vertex_count;
    public float error;
    public uint first_number;
    public uint first_cluster;
    public uint cluster_count;
    public uint chain;
};
// Up to CLUSTER_TRIANGLES triangles of one slot of a level and the vertices
// they use (render.Gpu_Cluster), in the index pool, CLUSTER_WORDS each.
public struct Cluster {
    public uint level;          // of the levels of its mesh
    public uint counts;         // vertices - 1 (bits 0-7), triangles (8-15), slot (16-20), CLUSTER_CONE, cutoff of the cone (24-31, snorm8)
    public uint vertices;       // from the base of its level, its vertices as those of the level, u16 two to a word
    public uint triangles;      // from the base of its level, the corners of its triangles, a byte each
    public float3 low;          // its box over where its vertices are in its level and in the next
    public float3 high;
    public uint cone_chain;     // the axis of its cone, octahedral snorm8 (0-15), and its chain (16-31)
    public uint first_triangle; // in its level
};
// A vertex of a skinned or deformed mesh where it is now (render.Gpu_Posed_Vertex).
public struct Posed_Vertex { public float3 position; public uint normal; public uint tangent; };

public struct Instance {
    public float4 world[3];      // rows of the object-to-world 3x4 matrix
    public float4 world_inv[3];  // rows of the world-to-object 3x4 matrix
    public float4 prev_world[3];
    public uint4 meta;         // x mesh (bits 0-23) and the cut rays trace it with (24-25), y material in place of the slots' (INVALID: theirs), z object id, w flags
    public float3 bounds_min;    // world space AABB
    public uint tested;          // the slots of its mesh whose materials rays and the maps of the shadows ask, a bit each (render.instance_alpha)
    public float4 bounds_max;
    public float wet;            // 0 dry to 1 soaked (render.scene_set_instance_wet)
    public uint material_values; // 1 + the word of the index pool where what it alone shows starts: its tint, its emission, the rows of its slots and its values over the rows of its materials; 0: its mesh as it is
    public uint colors;          // its own color of each vertex of its mesh in vertex_words, by index in the mesh (render.scene_set_instance_colors)
    public uint color_count;     // 0: the colors of its mesh
    public uint pose_slot;       // word of its Gpu_Pose in the index pool; INVALID: static/unposed
    public uint custom;          // 1 + the word in the index pool of the four numbers of an instance of a batch (render.batch_set custom), of its first one in the row of its batch; 0: none
    public float group_spacing;  // of the row of a batch, its group spacing; of an instance of it (scene_instance), how much wider its group makes it (1: as given)
    public uint pad2;
};
public uint instance_mesh(Instance inst) { return inst.meta.x & INSTANCE_MESH_MASK; }
public uint instance_ray_cut(Instance inst) { return (inst.meta.x >> INSTANCE_RAY_SHIFT) & 3u; }

// A cut of a mesh rays trace (render.Gpu_Mesh_Ray): the root of its tree and
// its first triangle by software; with hardware, the table of the primitives
// of its BLAS and how many of them lead, the opaque geometry of the BLAS.
public struct Mesh_Ray { public uint bvh_root; public uint triangle_offset; public uint table_word; public uint table_opaque; };
public struct Mesh {
    public uint cluster_word;   // its first cluster in the index pool
    public uint cluster_count;
    public uint level_word;     // its levels in the index pool, LEVEL_WORDS each
    public uint level_count;
    public uint chain_word;     // its chains in the index pool, CHAIN_WORDS each
    public uint chain_count;
    public uint vertex_count;   // the numbers of its vertices: those of every level
    public uint slot_word;      // the material word of each slot in the index pool
    public uint flags;          // MESH_FLAG_*
    public uint slab_axes;      // bit per object axis across which every vertex lies on a face of the box
    public uint number_count;   // the vertices of its finest levels, numbered first
    public uint finest_clusters; // the clusters of its finest levels, first of its clusters
    public uint pad1; public uint pad2; public uint pad3; public uint pad4;
    public float4 bounds_min;   // object space
    public float4 bounds_max;
    public Mesh_Ray rays[MESH_RAY_LEVELS];
};


// Where a map reads its texture: uv' = linear * uv + offset, the transform of
// the material and the scale, rotation and offset of the map composed once on
// the CPU. ray_lod is the level a ray adds for what that transform shrinks.
public struct Material_Map_Transform {
    public float4 linear;  // xy and zw: the rows of the 2x2 matrix
    public float2 offset;
    public uint uv_set;
    public float ray_lod;
};

// The values of a material that shading holds by value (render.Gpu_Material).
public struct Material {
    public float3 base_color;          // linear
    public float opacity;
    public float3 emission;            // by emission_mode: luminance in nits, or the exposed value
    public float normal_scale;
    public float roughness;
    public float metallic;
    public float occlusion_strength;
    public float alpha_cutoff;
    public float3 specular_color;      // multiplies the dielectric F0 of its IOR
    public float specular_factor;
    public float transmission;         // share of the light that goes through instead of being diffused
    public float ior;                  // 1 and above
    public float thickness;            // 0: a sheet
    public float attenuation_distance; // 0: the solid absorbs nothing
    public float3 attenuation_color;   // what a solid leaves of white light that crosses attenuation_distance of it
    public uint alpha_mode;            // ALPHA_*
    public uint layers;                // MATERIAL_LAYER_* bits: which blocks of the row it reads
    public uint emission_mode;         // EMISSION_*
    public uint program_id;            // Surface program that replaces the values above; 0 for none
    public uint textures[MATERIAL_MAPS];
    public uint two_sided;             // 1: seen from behind too (asset.Material_Info.two_sided); 0: its back faces are not drawn
    public uint row;                   // of the material table, where the rest of it follows
};
// Whether a material is drawn over the lit scene by the passes of the blends
// (asset.alpha_blended): out of the G-buffer, the maps of the shadows and rays.
public bool material_blended(Material m) { return m.alpha_mode == ALPHA_BLEND || m.alpha_mode == ALPHA_ADDITIVE; }
// Whether a material changes the surface under it before it is lit (decal.frag).
public bool material_decal(Material m) { return m.alpha_mode == ALPHA_DECAL; }
// Whether a material is drawn apart from the opaque scene, blended or as a
// decal: out of the G-buffer, the maps of the shadows and rays.
public bool material_apart(Material m) { return material_blended(m) || material_decal(m); }
// A row of the material table. Shading code holds its Material by value; where
// a map is placed and what a program reads are fetched from the row at the
// point that uses them, so a surface without maps or program reads neither.
// The blocks of a row read only when the bit of their layer is set.
public struct Material_Coat { public float3 color; public float weight; public float roughness; public float ior; public float normal_scale; };
public struct Material_Fuzz { public float3 color; public float weight; public float roughness; };
public struct Material_Anisotropy { public float amount; public float2 rotation; }; // rotation: cosine and sine
public struct Material_Diffuse_Transmission { public float3 color; public float weight; };
public struct Material_Subsurface { public float3 color; public float weight; public float radius; }; // color: the share of radius (metres) each channel spreads over
public struct Material_Stylized { public float3 shade; public float softness; }; // shade: what it takes of the light around; softness: its terminator, in the cosine
// What a solid scatters of what it stops; MATERIAL_PROGRAM_* bits of what its
// program does and, from MATERIAL_DECAL_SHIFT, DECAL_WRITE_* of what a decal writes.
public struct Material_Volume { public float3 scatter; public uint flags; };
public struct Material_Blocks {
    public Material_Coat coat;
    public Material_Fuzz fuzz;
    public Material_Anisotropy anisotropy;
    public Material_Diffuse_Transmission diffuse_transmission;
    public Material_Subsurface subsurface;
    public Material_Stylized stylized;
};
public struct Material_Row {
    public Material shared;
    public Material_Blocks blocks;
    public Material_Volume volume;
    public Material_Map_Transform map_transforms[MATERIAL_MAPS];
    public float4 custom_params[16];
};


public struct Light {
    public float4 position_range;   // xyz, w range
    public float4 color_intensity;  // rgb color, w intensity
    public float4 direction_cone;   // spot: xyz direction, w cos(half-angle); a rectangle: xyz the side it lights, w LIGHT_RECT; w LIGHT_POINT for the others
    public float4 size;             // x the radius of the sphere, or of the capsule, metres; y half the segment of a capsule along axis, or half the width of a rectangle; z half its height, or the bits of a spot (light_spot_right, light_spot_inner): the right of the texture it projects and the share of its half-angle it shines whole within; w its image as uint bits: with LIGHT_TEXTURE the entry of the texture it projects, else the material row whose emission a rectangle shows (0: none)
    public float4 axis;             // xyz along the segment of a capsule, or the width of a rectangle; w the bits of two halves: what of its light the probes gather (low) and what media scatter (high), light_shares
};

// A node of the tree of the local lights (render/light_tree.odin): a leaf is
// a light, a group stands for the lights under it as one sphere of light.
// The first child of a group follows it.
public struct Light_Node {
    public float4 center_radius; // xyz the center of its lights, weighed by how bright each is; w the radius of the sphere around it that holds them
    public float4 power_reach;   // rgb the sum of their colors times their intensities; w how far from the center the farthest of them reaches
    public float4 cone;          // xyz the axis of the directions they face; w the half-angle around it that holds the directions they shine whole, radians; PI: any
    public uint widths;          // two 16-bit steps of PI / 65535: how far past the cone their light fades out, and how far around its own axis each shines whole (node_falloff, node_inner)
    public float range_low;      // the shortest of their ranges
    public float range_high;     // the longest of their ranges
    public float spread;         // root of the mean square of how far their light lies from the center, their sizes included
    public uint child;           // a leaf: its light; a group: its second child
    public uint flags;           // LIGHT_NODE_*, and the number of its lights
    public float indirect;       // what of their light the probes gather, the mean of their shares weighed by how bright each is; 0 only if none of it
    public float scattering;     // what of their light media scatter, the same way
};

public struct Bvh_Node {
    public float3 bounds_min;
    public uint left_first;   // inner: left child (right = left + 1); leaf: first item
    public float3 bounds_max;
    public uint count;        // 0 for inner nodes
};

public struct Bvh_Triangle {
    public float3 v0;
    public uint primitive; // index within the mesh (integer, never float bits)
    public float3 v1;
    public uint slot;      // of its cluster among those of the mesh
    public float4 v2;      // w unused
};

public struct Probe {
    public float4 offset; // xyz from the center of its cell, metres; w how near it is to the change that keeps it awake, 0 to 1 (ddgi_touch.comp)
    public int4 cell;     // xyz the cell of the world it was last traced for, w PROBE_* flags
    public uint4 frames;  // x when it was last traced, y last used by a pixel, z last reached by a change
    public uint4 hits;    // of what it keeps of its rays (probe_hits.slang), the update, plus one, that last traced them all (x), lit them all (y) and checked them against the changes of the scene (z)
};

// ---------------------------------------------------------------- helpers
public float3 transform_point(float4 m[3], float3 p) {
    return float3(dot(m[0].xyz, p) + m[0].w, dot(m[1].xyz, p) + m[1].w, dot(m[2].xyz, p) + m[2].w);
}
public float3 transform_vector(float4 m[3], float3 v) {
    return float3(dot(m[0].xyz, v), dot(m[1].xyz, v), dot(m[2].xyz, v));
}
// Normals use the inverse transpose: n_world = transpose(inv) * n.
public float3 transform_normal(float4 inv[3], float3 n) {
    return normalize(inv[0].xyz * n.x + inv[1].xyz * n.y + inv[2].xyz * n.z);
}

// A corner of the polygon polygon_projected_angle sums: the edge from the
// corner before it is summed as it comes, so no corner is kept in an array,
// which would be local memory.
public void polygon_corner(float3 p, float3 normal, inout float3 first, inout float3 last, inout uint count, inout float sum) {
    if (count == 0u) {
        first = p;
    } else {
        float3 a = normalize(last);
        float3 b = normalize(p);
        float3 edge = cross(a, b);
        float sine = length(edge);
        if (sine > 1e-7) sum += dot(normal, edge) * (atan2(sine, dot(a, b)) / sine);
    }
    last = p;
    count++;
}
// The solid angle of a convex polygon seen from a point, each direction
// weighed by its cosine to normal, of the part above the horizon of normal:
// pi when it covers that whole side. The integral along the edges of that
// part (Arvo 1995). Corners relative to the point, in order around it.
public float polygon_projected_angle<let N : int>(float3 corners[N], float3 normal) {
    float3 first = float3(0.0);
    float3 last = float3(0.0);
    uint count = 0u;
    float sum = 0.0;
    [unroll]
    for (uint i = 0u; i < uint(N); i++) {
        float3 a = corners[i];
        float3 b = corners[i + 1u < uint(N) ? i + 1u : 0u];
        float above_a = dot(normal, a);
        float above_b = dot(normal, b);
        if (above_a >= 0.0) polygon_corner(a, normal, first, last, count, sum);
        if ((above_a >= 0.0) != (above_b >= 0.0)) polygon_corner(a + (b - a) * (above_a / (above_a - above_b)), normal, first, last, count, sum);
    }
    if (count < 3u) return 0.0;
    polygon_corner(first, normal, first, last, count, sum);
    return abs(sum) * 0.5;
}

public float2 oct_wrap(float2 v) { return (1.0 - abs(v.yx)) * float2(v.x >= 0.0 ? 1.0 : -1.0, v.y >= 0.0 ? 1.0 : -1.0); }
public float2 oct_encode(float3 n) {
    n /= (abs(n.x) + abs(n.y) + abs(n.z));
    float2 p = n.z >= 0.0 ? n.xy : oct_wrap(n.xy);
    return p;
}
public float3 oct_decode(float2 p) {
    float3 n = float3(p, 1.0 - abs(p.x) - abs(p.y));
    if (n.z < 0.0) n.xy = oct_wrap(n.xy);
    return normalize(n);
}
// The tangent of a vertex (std/math tangent_pack): xyz along u, w the sign of
// its bitangent, sign * cross(normal, tangent).
public float4 unpack_tangent(uint packed) {
    float2 p = float2(float(int(packed & 0x7FFFu) - 16384), float(int((packed >> 15u) & 0x7FFFu) - 16384)) / 16383.0;
    return float4(oct_decode(p), (packed & (1u << 30u)) != 0u ? -1.0 : 1.0);
}
public uint pack_tangent(float3 tangent, float sign) {
    int2 q = int2(round(clamp(oct_encode(tangent), -1.0, 1.0) * 16383.0)) + 16384;
    return uint(q.x) | (uint(q.y) << 15u) | (sign < 0.0 ? (1u << 30u) : 0u);
}
// The tangent of a vertex of a cluster about its packed normal: its angle in
// bits 0-14 and the sign of its bitangent in bit 15 (std/math
// tangent_angle_pack). The axis the angle turns from is decided on the
// integers of the normal, as the CPU decides it.
public float4 unpack_tangent_angle(uint normal_packed, uint angle) {
    int x = max(int(normal_packed << 16u) >> 16, -32767);
    int y = max(int(normal_packed) >> 16, -32767);
    int z = 32767 - abs(x) - abs(y);
    if (z < 0) {
        int folded = (32767 - abs(y)) * (x >= 0 ? 1 : -1);
        y = (32767 - abs(x)) * (y >= 0 ? 1 : -1);
        x = folded;
    }
    uint least = abs(y) < abs(x) ? 1u : 0u;
    if (abs(z) < abs(least == 0u ? x : y)) least = 2u;
    // The normal of those integers (unpack_normal), folded already.
    float3 n = normalize(float3(x, y, z));
    float3 along = normalize(cross(float3(least == 0u ? 1.0 : 0.0, least == 1u ? 1.0 : 0.0, least == 2u ? 1.0 : 0.0), n));
    float3 across = cross(n, along);
    float turn = float(angle & 0x7fffu) * (2.0 * PI / 32768.0);
    return float4(along * cos(turn) + across * sin(turn), (angle & 0x8000u) != 0u ? -1.0 : 1.0);
}

public float luminance(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

// The bits of the half float nearest a value, from those of its float, for a
// buffer the renderer copies into a texture of half floats: f32tof16 would
// need 16-bit types the device may lack. Beyond the largest half it gives
// that, below the smallest one and for NaN zero, of its sign.
public uint half_bits(float value) {
    uint sign = (asuint(value) >> 16u) & 0x8000u;
    if (value != value) return sign;
    uint bits = asuint(min(abs(value), 65504.0));
    int exponent = int(bits >> 23) - 112;
    if (exponent <= -10) return sign;
    if (exponent <= 0) {
        // A subnormal half: the mantissa with its leading one, shifted down.
        uint mantissa = (bits & 0x7FFFFFu) | 0x800000u;
        uint shift = uint(14 - exponent);
        return sign | ((mantissa >> shift) + ((mantissa >> (shift - 1u)) & 1u));
    }
    return sign | min(((uint(exponent) << 10) | ((bits >> 13) & 0x3FFu)) + ((bits >> 12) & 1u), 0x7BFFu);
}
public uint2 half_bits(float4 value) {
    return uint2(half_bits(value.x) | (half_bits(value.y) << 16u), half_bits(value.z) | (half_bits(value.w) << 16u));
}

// Luma and two chroma axes, where a box around colors keeps their hue.
public float3 to_ycocg(float3 c) { return float3(dot(c, float3(0.25, 0.5, 0.25)), dot(c, float3(0.5, 0.0, -0.5)), dot(c, float3(-0.25, 0.5, -0.25))); }
public float3 from_ycocg(float3 c) { return float3(c.x + c.y - c.z, c.x + c.z, c.x - c.y - c.z); }

// Histories never recover from NaN/Inf, so values entering them are guarded.
public float3 finite_or_zero(float3 v) { return (any(isnan(v)) || any(isinf(v))) ? float3(0.0) : v; }

// Integer hash (PCG) and uniform random numbers in [0,1).
public uint hash_u32(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}
public float random01(inout uint seed) {
    seed = hash_u32(seed);
    return float(seed >> 8) * (1.0 / 16777216.0);
}
public uint seed_for(uint2 pixel, uint frame, uint salt) {
    return hash_u32(pixel.x * 1973u + pixel.y * 9277u + frame * 26699u + salt * 104729u);
}

// A point of the unit square for each frame that, over the frames, fills the
// square evenly: what a filter accumulates over time comes out far steadier
// than with independent random numbers. Every place starts the sequence at a
// point of its own. Neither step is close to a multiple of 1/4, so a pixel
// that takes its turn one frame in four still gets an even share.
public float2 sequence_point(uint2 place, uint salt, uint frame) {
    uint start = hash_u32(place.x * 1973u + place.y * 9277u + salt * 104729u);
    float2 offset = float2(float(start >> 8), float(hash_u32(start) >> 8)) * (1.0 / 16777216.0);
    return frac(offset + float(frame & 4095u) * float2(0.6180339887, 0.4142135624));
}

public void make_basis(float3 n, out float3 t, out float3 b) {
    // Duff et al. branchless orthonormal basis.
    float s = n.z >= 0.0 ? 1.0 : -1.0;
    float a = -1.0 / (s + n.z);
    float c = n.x * n.y * a;
    t = float3(1.0 + s * n.x * n.x * a, s * c, -s * n.x);
    b = float3(c, s + n.y * n.y * a, -n.y);
}

// Cosine-weighted hemisphere sample; the pdf cos/pi cancels a Lambert BRDF.
public float3 sample_cosine(float3 n, float2 u) {
    float r = sqrt(u.x);
    float phi = 2.0 * PI * u.y;
    float3 t, b;
    make_basis(n, t, b);
    return normalize(t * (r * cos(phi)) + b * (r * sin(phi)) + n * sqrt(max(1.0 - u.x, 0.0)));
}

// Uniformly distributed directions on the sphere (spherical Fibonacci).
public float3 spherical_fibonacci(float index, float count) {
    const float golden = 1.6180339887;
    float phi = 2.0 * PI * frac(index * (golden - 1.0));
    float cos_theta = 1.0 - (2.0 * index + 1.0) / count;
    float sin_theta = sqrt(clamp(1.0 - cos_theta * cos_theta, 0.0, 1.0));
    return float3(cos(phi) * sin_theta, sin(phi) * sin_theta, cos_theta);
}
