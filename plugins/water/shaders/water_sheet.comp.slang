#include "native.slang"
// The surface of a plane of water (water.sheet_record), a deformable copy of
// its grid around the camera: each vertex where the water that rests there is
// on the waves of the plane, and the waves a ring of the grid is too coarse to
// show fade out; that of a lake ends at its loop. Where a dry box of more priority holds the surface, its floor
// is the surface: the vertices inside it go down to its floor, and those
// within a cell or so of its walls go onto them, so the sheet ends at them.
#include "common.slang"
#include "box_interval.slang"
// The maps of the cascades of a spectral ocean (water_ocean_resolve.comp); bound only for one.
[[vk::binding(SLOT_PASS6, 0)]] StructuredBuffer<uint2> water_ocean_maps : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);
#define WATER_OCEAN_BUFFER
#include "water_waves.slang"
// The heights of the ripples of the plane (physics.fluid_ripples), row by row from the lowest cell of their
// grid (Water_Body.ripples); one value for a plane without them.
[[vk::binding(SLOT_PASS7, 0)]] StructuredBuffer<float> water_ripples : register(MIRAI_REGISTER(t, SLOT_PASS7), space0);

float ripple_cell(int2 c) {
    if (any(c < 0) || any(c >= WATER_RIPPLE_CELLS)) return 0.0;
    return water_ripples[c.y * WATER_RIPPLE_CELLS + c.x];
}

// The ripples over p, between the middles of their cells as the physics takes them (fluid_ripple_at), and
// their slope; 0 without them.
float sheet_ripple(Water_Body b, float2 p, out float2 slope) {
    slope = float2(0.0);
    if (!(b.ripples.x > 0.5) || !(b.ripples.y > 0.0)) return 0.0;
    float cell = b.ripples.y;
    float2 at = (p - b.ripples.zw) / cell - 0.5;
    int2 i0 = int2(floor(at));
    float2 f = at - floor(at);
    float a = ripple_cell(i0), c = ripple_cell(i0 + int2(1, 0)), d = ripple_cell(i0 + int2(0, 1)), e = ripple_cell(i0 + int2(1, 1));
    slope = float2(lerp(c - a, e - d, f.y), lerp(d - a, e - c, f.x)) / cell;
    return lerp(lerp(a, c, f.x), lerp(d, e, f.x), f.y);
}
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

// water.Gpu_Sheet.
struct Sheet_Params {
    uint rest;    // words of the vertex pool where the vertices at rest are, and where those of now go
    uint written;
    uint count;
    uint bodies;  // the plane, then the dry boxes
    float2 eye;   // x and z of the camera from the middle of the grid
    float cell;   // m, of the finest cells
    float half_cells; // cells of a level from its middle to its edge
    uint loop;    // points of the loop of a lake; 0 for a plane
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Sheet_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_VERTICES, 0)]] RWStructuredBuffer<uint> vertex_words : register(MIRAI_REGISTER(u, SLOT_VERTICES), space0);
#define MIRAI_POSED_STORE
#include "posed.slang"
// Relative to the middle of the grid on the still surface.
[[vk::binding(SLOT_PASS4, 0)]] StructuredBuffer<Water_Body> bodies : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
// x and z of the points of the loop of a lake (water.Sheet.loop), relative to the middle of the grid.
[[vk::binding(SLOT_PASS5, 0)]] StructuredBuffer<float2> loop_points : register(MIRAI_REGISTER(t, SLOT_PASS5), space0);

// A place onto the loop of the lake when it is outside it: the nearest point of its edges.
float2 onto_loop(float2 p) {
    bool inside = false;
    float nearest = 1e30;
    float2 onto = p;
    float2 a = loop_points[params.loop - 1u];
    for (uint i = 0u; i < params.loop; i++) {
        float2 b = loop_points[i];
        if ((a.y > p.y) != (b.y > p.y) && p.x < a.x + (b.x - a.x) * (p.y - a.y) / (b.y - a.y)) inside = !inside;
        float2 d = b - a;
        float2 q = a + d * saturate(dot(p - a, d) / max(dot(d, d), 1e-30));
        float far = dot(p - q, p - q);
        if (far < nearest) {
            nearest = far;
            onto = q;
        }
        a = b;
    }
    return inside ? p : onto;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (id.x >= params.count) return;
    Posed_Vertex rest = posed_load(params.rest, id.x);
    float3 p = rest.position;
    Water_Body plane = bodies[0];
    if (params.loop >= 3u) p.xz = onto_loop(p.xz);

    // A wave shows on cells of a quarter of its length; the cells double in each ring out from the camera.
    float far = max(abs(p.x - params.eye.x), abs(p.z - params.eye.y));
    float coarse = params.cell * max(1.0, 2.0 * far / (params.cell * params.half_cells));
    Water_Point w;
    if (water_is_ocean(plane)) {
        // Each cascade from the level of its maps whose texels are as wide as the cells of the ring, so no
        // wave shorter than two cells reaches the vertices (a band holds waves of 6 to ~35 steps of its patch).
        float lods[OCEAN_CASCADES];
        for (uint c = 0u; c < OCEAN_CASCADES; c++) lods[c] = log2(max(coarse * float(OCEAN_SIZE) / max(plane.waves[c].x, 1e-6), 1e-6));
        w = water_ocean_point(plane, p.xz, lods);
    } else {
        float weights[WATER_WAVES];
        for (uint i = 0u; i < WATER_WAVES; i++) {
            float number = i < water_wave_count(plane) ? length(plane.waves[i].xy) : 1.0;
            weights[i] = saturate(6.2831853 / max(number, 1e-6) / (4.0 * coarse) - 1.0);
        }
        w = water_wave_point(plane, p.xz, weights);
    }
    float3 moved = p + w.offset;
    float3 n = w.normal;
    // Over the waves, the ripples the bodies make: their height, and their slope tilts the normal. They are of
    // the place the water is (the physics feels them at the place it asks), not where it rests.
    float2 slope;
    moved.y += sheet_ripple(plane, moved.xz, slope);
    n = normalize(float3(n.x - slope.x * n.y, n.y, n.z - slope.y * n.y));
    // The cell of the ring of the vertex, whose triangles reach that far from it.
    float ring = params.cell * exp2(max(0.0, ceil(log2(max(max(abs(p.x), abs(p.z)), 1e-6) / (params.cell * params.half_cells)))));
    float reach = 1.5 * ring;
    bool floor_cut = false;
    for (uint i = 1u; i < params.bodies; i++) {
        Water_Body dry = bodies[i];
        if (!(dry.surface.w > plane.surface.w)) continue;
        float3 l = transform_point(dry.to_box, moved);
        float3 up = transform_vector(dry.to_box, float3(0.0, 1.0, 0.0));
        bool inside = all(abs(l) < 0.5);
        // Snap the two sides of a vertical wall together. On tilted faces
        // the water column ends at the first face below the vertex, which
        // can be a side or even the roof of a rolled room.
        float3 scale = float3(length(dry.to_box[0].xyz), length(dry.to_box[1].xyz), length(dry.to_box[2].xyz));
        bool3 sides = abs(up) <= 1e-6 * scale;
        float3 rim = select(sides, reach * scale, float3(0.0));
        if (any(abs(l) > 0.5 + rim)) continue;
        float3 wall = step(float3(0.0), l) - 0.5;
        float3 to = select(abs(l) >= 0.5 - rim, wall, l);
        float3 adjust = (to - l) / (scale * scale);
        moved += dry.to_box[0].xyz * adjust.x + dry.to_box[1].xyz * adjust.y + dry.to_box[2].xyz * adjust.z;
        if (inside) {
            floor_cut = true;
            moved.y += box_interval(to, select(sides, float3(0.0), up), float3(0.5)).x;
            n = float3(0.0, 1.0, 0.0);
        }
        break;
    }
    float4 tangent = unpack_tangent(rest.tangent);
    float3 along = float3(1.0, 0.0, 0.0) - n * n.x;
    if (dot(along, along) > 1e-12) tangent.xyz = normalize(along);
    Posed_Vertex now;
    now.position = moved;
    now.normal = packSnorm2x16(oct_encode(n));
    // The XZ grid has negative handedness. Mark the dry floor with the
    // opposite sign so a flat trough is never mistaken for a cut.
    now.tangent = pack_tangent(tangent.xyz, floor_cut ? 1.0 : -1.0);
    posed_store(params.written, id.x, now);
}
