#include "native.slang"
//! constant screen MIRAI_CONTACT_SCREEN
//! constant gather_only MIRAI_GATHER_ONLY
//! constant unlayered MIRAI_GATHER_UNLAYERED
//! constant coarse MIRAI_CONTACT_COARSE
// The light of the probe volume at each lighting point, by the contact
// occlusion contact_ao.comp left around it. MIRAI_GATHER_ONLY: no occlusion,
// nor what filters it.
#include "lighting.slang"
#include <extension_hooks.slang>
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

// scale: the pixels across a point, 1 or 2.
struct Params_Block { uint scale; uint layers; uint transmission; uint geometry; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
#include "pixel.slang"
#include "direct_samples.slang"
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
#define VIS_ID_SLOT SLOT_PASS0
#define VIS_CLUSTERS_SLOT SLOT_PASS2
#define VIS_IDS_VALID (params.geometry != 0u)
#include "vis_geometry.slang"
#include "gbuffer.slang"
// The normal, bent normal and hidden share of each point (contact_ao.comp).
[[vk::binding(SLOT_PASS5, 0)]] Texture2D<uint2> contact_raw : register(MIRAI_REGISTER(t, SLOT_PASS5), space0);
// x: the irradiance around the normal by the contact occlusion; y: the light
// around the specular lobe by its specular occlusion, packed (light_pack).
[[vk::binding(SLOT_PASS3, 0)]] [[vk::image_format("rg32f")]] RWTexture2D<float2> out_light : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
// x: the irradiance on the back side of thin surfaces; y: the light around
// the coat by its specular occlusion, or around the specular lobe where there
// is none, packed; untouched while MIRAI_GATHER_UNLAYERED.
[[vk::binding(SLOT_PASS4, 0)]] [[vk::image_format("rg32f")]] RWTexture2D<float2> out_back : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);

// The points of a group and one around them, which the mean of each reads.
#define CONTACT_TILE (MIRAI_GROUP_X + 2)
groupshared float tile_depth[CONTACT_TILE * CONTACT_TILE]; // empty outside the view
groupshared mhalf3 tile_normal[CONTACT_TILE * CONTACT_TILE];
groupshared mhalf4 tile_bent_hidden[CONTACT_TILE * CONTACT_TILE];

// Project the increments of vis_geometry_offset onto the plane once per receiver.
// Each tap then needs only the signed depth to recover its height above the plane.
struct Contact_Plane {
    float dz;
    float2 eye, ray;
    float falloff;
};

// What a point gives the mean around another: its bent normal and hidden share.
mhalf4 contact_bent_hidden(uint2 raw) {
    uint hidden = (raw.x >> 24u) | ((raw.y >> 24u) << 8u);
    return mhalf4(float4(gbuffer_normal_unpack(raw.y), float(hidden) / 65535.0));
}

// Leaves point q, at `cell` of the tile, to the group. Returns its texel.
uint2 contact_tile_load(int2 q, int2 cell, int2 points, int scale) {
    float d = 0.0;
    uint2 raw = uint2(0u);
    if (all(uint2(q) < uint2(points))) {
        d = opaque_depth_at(g_depth, q * scale);
        raw = contact_raw.Load(int3(q, 0));
    }
    uint i = uint(cell.x + cell.y * CONTACT_TILE);
    tile_depth[i] = d;
    tile_normal[i] = mhalf3(gbuffer_normal_unpack(raw.x));
    tile_bent_hidden[i] = contact_bent_hidden(raw);
    return raw;
}

// Each of the 36 cells around the points of a group.
int2 contact_tile_edge(int i) {
    const int last = CONTACT_TILE - 1;
    if (i < 2 * CONTACT_TILE) return int2(i % CONTACT_TILE, i < CONTACT_TILE ? 0 : last);
    i -= 2 * CONTACT_TILE;
    return int2((i & 1) != 0 ? last : 0, 1 + (i >> 1));
}

// The weight of a tap of linear depth `d`, `offset` pixels from p.
mhalf contact_weight(mhalf3 normal, float d, int2 p, int2 offset, float3 position, float3 n,
                     float depth, Contact_Plane plane) {
    if (depth_empty(d) || !depth_same_side(d, depth)) return mhalf(0.0);
    mhalf facing = mhalf(saturate(dot(normal, mhalf3(n))));
    if (facing < 0.5) return mhalf(0.0);
    float height = plane.dz * (d - depth) + dot(float2(offset), plane.eye + plane.ray * d);
#ifdef MIRAI_NESTED_VIEWS
    if (depth_nested(depth)) {
        int2 tap = p + offset;
        height = dot(n, vis_geometry_offset(p, depth, position, tap, d, tap));
    }
#endif
    mhalf facing2 = facing * facing;
    mhalf facing4 = facing2 * facing2;
    return mhalf(exp2(-abs(height) * plane.falloff)) * facing4 * facing4;
}

// The grooves of a point along the tangent of its mesh, without sampling normal maps.
float3 contact_anisotropy_axis(float4 tangent, float3 normal, float2 rotation) {
    float3 axis = rotation.x * tangent.xyz + rotation.y * tangent.w * cross(normal, tangent.xyz);
    return axis - normal * dot(normal, axis);
}

// The mean occlusion around point q (own: its cell) of the points on its
// plane, and its bent normal. It is of the hidden share, so that open ground stays exactly open.
float filter_contact(int2 q, int2 own, int scale, float3 position, float3 n,
                     float depth, out float3 bent) {
    int2 p = q * scale;
    Vis_Geometry_Steps steps = vis_geometry_steps(p);
    Contact_Plane plane;
    plane.dz = dot(n, steps.ray);
    plane.eye = float2(dot(n, steps.eye_dx), dot(n, steps.eye_dy));
    plane.ray = float2(dot(n, steps.ray_dx), dot(n, steps.ray_dy));
    // Screen: the 3x3 around the point, a turn each. Rays: the 4x4 around the
    // 2x2 square the point is in, which its four points share: sixteen turns.
    int2 direction = MIRAI_CONTACT_SCREEN ? int2(1) : 1 - 2 * (q & 1);
    float width = frame.footprint.x + frame.footprint.y * depth_distance(depth);
    plane.falloff = 1.44269504 / (width * float(scale + 1)); // log2(e) per kernel width
    float far_falloff = 1.44269504 / (width * float(2 * scale + 1));
    mhalf4 sum = tile_bent_hidden[own.x + own.y * CONTACT_TILE];
    mhalf weights = mhalf(1.0);
    [ForceUnroll]
    for (int y = -1; y <= 2; y++) {
        [ForceUnroll]
        for (int x = -1; x <= 2; x++) {
            if (MIRAI_CONTACT_SCREEN && (x == 2 || y == 2)) continue;
            if (x == 0 && y == 0) continue;
            int2 delta = int2(x, y) * direction;
            int2 tap = own + delta;
            uint i = uint(tap.x + tap.y * CONTACT_TILE);
            Contact_Plane kernel = plane;
            if (x == 2 || y == 2) kernel.falloff = far_falloff;
            mhalf w = contact_weight(tile_normal[i], tile_depth[i], p, delta * scale, position, n, depth, kernel);
            sum += tile_bent_hidden[i] * w;
            weights += w;
        }
    }
    bent = normalize(float3(sum.xyz));
    return saturate(1.0 - float(sum.w) / float(weights));
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 thread : SV_DispatchThreadID, uint3 local : SV_GroupThreadID,
          uint index : SV_GroupIndex) {
    int scale = int(params.scale);
    bool layered = !MIRAI_GATHER_UNLAYERED && params.layers != 0u;
    int2 points = direct_points(scale);
    int2 q = int2(thread.xy);
    int2 cell = int2(local.xy) + 1;
    uint2 raw = uint2(0u);
    // Before any return: every thread fills the tile and meets the barrier.
    if (!MIRAI_GATHER_ONLY) {
        raw = contact_tile_load(q, cell, points, scale);
        if (index < 4u * (CONTACT_TILE - 1)) {
            int2 edge = contact_tile_edge(int(index));
            contact_tile_load(q - int2(local.xy) + edge - 1, edge, points, scale);
        }
        GroupMemoryBarrierWithGroupSync();
    }
    if (any(q >= points)) return;
    int2 p = q * scale;
    float depth = opaque_depth_at(g_depth, p);
    if (depth_empty(depth)) {
        out_light[q] = float2(0.0);
        if (layered) out_back[q] = float2(0.0);
        return;
    }
    Pixel hit = pixel_at(p, (float2(p) + 0.5) * frame.inv_resolution, depth);
    float3 position = hit.position, view = -hit.view;
    float3 rest = position - pixel_rest(p, depth);
    uint id = vis_geometry_id(p, depth);
    float contact = 1.0;
    float3 plane, bent;
    if (MIRAI_GATHER_ONLY) {
        plane = bent = vis_geometry_plane(p, depth, hit, id);
    } else {
        plane = gbuffer_normal_unpack(raw.x);
        contact = filter_contact(q, cell, scale, position, plane, depth, bent);
    }
    // Only scalar lobe widths and presence come from the row. Maps, programs
    // and layer response are evaluated once at the receiving pixel.
    uint row = vis_geometry_row(id);
    float roughness = 0.5;
    uint bits = 0u;
    if (row != INVALID) {
        roughness = materials[row].shared.roughness;
        if (layered) {
            bits = materials[row].shared.layers & (MATERIAL_LAYER_DIFFUSE_TRANSMISSION
                                                 | MATERIAL_LAYER_COAT | MATERIAL_LAYER_ANISOTROPY);
        }
    } else if (layered && params.transmission != 0u) {
        bits = MATERIAL_LAYER_DIFFUSE_TRANSMISSION;
    }
    // What is near stands over the plane. The light around is that of the
    // smooth normal, from which the bent one leans as it does from the plane.
    Vis_Geometry_Frame smooth = vis_geometry_frame(id, rest, hit.view, plane, (bits & MATERIAL_LAYER_ANISOTROPY) != 0u);
    float3 n = smooth.normal;
    bent = turn_between(bent, plane, n);
    // Only the layers use BRDF albedo here. Zero reflectance skips its lookup
    // while still setting up the same mirror direction and width for the probes.
    Shading s;
    if (bits == 0u) {
        s = shading_surface(position, n, view, float3(0.0), 0.0, roughness, float3(0.0), 0.0);
    } else {
        s = shading_surface(position, n, view, float3(0.0), 0.0, roughness);
        Material_Layers layers = material_layers_none();
        layers.bits = bits & (MATERIAL_LAYER_DIFFUSE_TRANSMISSION | MATERIAL_LAYER_COAT);
        if ((bits & MATERIAL_LAYER_ANISOTROPY) != 0u) {
            Material_Anisotropy grooves = materials[row].blocks.anisotropy;
            if (grooves.amount > 0.0) {
                float3 axis = contact_anisotropy_axis(smooth.tangent, n, grooves.rotation);
                if (dot(axis, axis) > 1e-8) {
                    layers.bits |= MATERIAL_LAYER_ANISOTROPY;
                    layers.tangent = normalize(axis);
                    layers.anisotropy = grooves.amount;
                }
            }
        }
        if ((bits & MATERIAL_LAYER_COAT) != 0u) {
            layers.coat = 1.0;
            layers.coat_normal = n;
            layers.coat_roughness = materials[row].blocks.coat.roughness;
        }
        layers.diffuse_transmission = 1.0;
        shading_layers(s, layers, 0.0);
    }
    uint wants = INDIRECT_DIFFUSE | INDIRECT_SPECULAR | (s.coat > 0.0 ? INDIRECT_COAT : 0u);
    bool thin = direct_thin(bits);
    if (!thin) wants |= INDIRECT_NO_BACK;
    Indirect light = indirect_lobes(rest, n, view, s, wants, 1.0);
    // The light around each lobe keeps the share of its cone within the cone
    // the contact occlusion leaves open about the bent normal: the probes see
    // past what stands this near, and a lobe reads them at least as wide as
    // their narrow lobes (PROBE_GLOSS_ROUGHNESS).
    bool occlude = !MIRAI_GATHER_ONLY && contact < 1.0;
    if (occlude) {
        light.radiance *= specular_cone_occlusion(n, bent, contact, dominant_direction(s),
                                                 max(s.roughness, PROBE_GLOSS_ROUGHNESS));
    }
    float specular = light_pack(light.radiance);
    out_light[q] = float2(light_pack(light.irradiance * contact), specular);
    // A coated pixel next to a point without coat takes its specular light,
    // which is around the same mirror direction, rather than none.
    if (layered) {
        if (s.coat > 0.0) {
            if (occlude) light.coat_radiance *= specular_cone_occlusion(n, bent, contact,
                coat_dominant_direction(s), max(s.coat_roughness, PROBE_GLOSS_ROUGHNESS));
            specular = light_pack(light.coat_radiance);
        }
        float back = thin ? light_pack(light.back_irradiance) : light_pack(float3(0.0));
        out_back[q] = float2(back, specular);
    }
}
