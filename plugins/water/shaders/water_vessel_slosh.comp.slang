#include "native.slang"
// The liquid of a vessel that sloshes (water.vessels_render), a deformable copy of its solid, floor at the
// origin: each vertex raised by the wave of the physics as much as it is high in the liquid, so the free
// surface takes the wave and the floor stays; a vertex on the wall of the vessel slides along it, out where it
// widens. The free surface faces as the wave tilts it; the rest keeps its normal. The wave is the two first modes
// (physics.slosh_surface, its twin), or the sheet of shallow water of the vessel, bilinear between the middles
// of its cells (water.slosh_vertex is the twin of both).
#include "common.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

#define SLOSH_XI 1.8411838
#define SLOSH_XI2 5.3314428
#define SLOSH_TERMS 14
#define SLOSH_POINTS 16

// water.Gpu_Slosh.
struct Slosh_Params {
    uint rest;     // words of the vertex pool where the vertices at rest are, and where those of now go
    uint written;
    uint count;
    uint points;   // of the profile
    float2 wave;   // m at the wall toward +x and +z
    float radius;  // m of the free surface
    float level;   // m of the still surface over the floor
    float inset;   // m the liquid's wall lies inside the vessel's
    float half;    // m from the axis to an edge of the grid of the sheet
    uint cells;    // across the grid of the sheet; 0: the two modes
    float box;     // m half the depth along z of a box (physics.Fluid_Desc.box); 0 a solid of revolution
    float2 wave2;  // m at the wall of the second mode
    float2 pad1;
    float4 profile[SLOSH_POINTS / 2]; // (radius, height over the floor) of each point, two by two
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Slosh_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_VERTICES, 0)]] RWStructuredBuffer<uint> vertex_words : register(MIRAI_REGISTER(u, SLOT_VERTICES), space0);
#define MIRAI_POSED_STORE
#include "posed.slang"
// The surface of the sheet less the still level at each cell, row by row along z; one value without a sheet.
[[vk::binding(SLOT_PASS4, 0)]] StructuredBuffer<float> sheet : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);

// The height of the sheet over p from the axis, bilinear between the middles of its cells, and its slope.
float sheet_surface(float2 p, out float2 slope) {
    int n = int(params.cells);
    float dx = 2.0 * params.half / float(n);
    float2 f = (p + params.half) / dx - 0.5;
    int2 i0 = clamp(int2(floor(f)), int2(0, 0), int2(n - 2, n - 2));
    float2 t = saturate(f - float2(i0));
    float s00 = sheet[i0.y * n + i0.x], s10 = sheet[i0.y * n + i0.x + 1];
    float s01 = sheet[(i0.y + 1) * n + i0.x], s11 = sheet[(i0.y + 1) * n + i0.x + 1];
    float low = lerp(s00, s10, t.x), high = lerp(s01, s11, t.x);
    slope = float2(lerp(s10 - s00, s11 - s01, t.y), high - low) / dx;
    return lerp(low, high, t.y);
}

float2 profile_point(uint i) {
    float4 pair = params.profile[i >> 1];
    return (i & 1u) != 0u ? pair.zw : pair.xy;
}

// The radius of the inside at a height over the floor (water.profile_radius).
float profile_radius(float height) {
    for (uint i = 0u; i + 1u < params.points; i++) {
        float2 a = profile_point(i), b = profile_point(i + 1u);
        if (height > b.y && i + 2u < params.points) continue;
        return max(a.x + (b.x - a.x) / (b.y - a.y) * (height - a.y), 0.0);
    }
    return profile_point(0u).x;
}

// J1(u)/u as a power of s = u^2 and its derivative by s (physics.slosh_mode).
float2 slosh_mode(float s) {
    float term = 0.5, bend = -1.0 / 16.0, value = 0.0, slope = 0.0;
    for (int k = 0; k < SLOSH_TERMS; k++) {
        value += term;
        if (k > 0) {
            slope += bend;
            bend *= -0.25 * s / (float(k) * float(k + 2));
        }
        term *= -0.25 * s / (float(k + 1) * float(k + 2));
    }
    return float2(value, slope);
}

// The height of the wave of one mode over p from the axis, and its slope, added to them.
void slosh_add(float2 wave, float xi, float2 p, inout float height, inout float2 slope) {
    if (all(wave == float2(0.0))) return;
    float squeeze = xi * xi / (params.radius * params.radius);
    float rim = slosh_mode(xi * xi).x;
    float2 mode = slosh_mode(squeeze * dot(p, p));
    float norm = 1.0 / (params.radius * rim);
    float along = dot(wave, p);
    float bend = along * 2.0 * squeeze * mode.y;
    slope += (wave * mode.x + bend * p) * norm;
    height += along * mode.x * norm;
}

// The height of the wave of the two modes over p from the axis, and its slope (physics.slosh_surface).
float slosh_surface(float2 p, out float2 slope) {
    slope = float2(0.0);
    float height = 0.0;
    if (!(params.radius > 0.0)) return 0.0;
    slosh_add(params.wave, SLOSH_XI, p, height, slope);
    slosh_add(params.wave2, SLOSH_XI2, p, height, slope);
    return height;
}

// The height of the waves of a box's two modes over p from its middle, and its slope (physics.slosh_surface_box):
// of each mode n and side, the wave at the wall times sin(k x) / sin(k a / 2), k = (2n + 1) pi / a.
float box_surface(float2 p, out float2 slope) {
    slope = float2(0.0);
    float height = 0.0;
    if (!(params.radius > 0.0) || !(params.box > 0.0)) return 0.0;
    for (int n = 0; n < 2; n++) {
        float2 wave = n == 0 ? params.wave : params.wave2;
        float odd = float(2 * n + 1);
        float sign = n == 0 ? 1.0 : -1.0;
        float2 k = odd * 3.14159265358979 / (2.0 * float2(params.radius, params.box));
        height += sign * (wave.x * sin(k.x * p.x) + wave.y * sin(k.y * p.y));
        slope += sign * float2(wave.x * k.x * cos(k.x * p.x), wave.y * k.y * cos(k.y * p.y));
    }
    return height;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (id.x >= params.count) return;
    Posed_Vertex rest = posed_load(params.rest, id.x);
    float3 p = rest.position;
    bool boxed = params.box > 0.0;
    // A box's wall moves along x alone: its distance from the middle is along x.
    float away = boxed ? abs(p.x) : length(p.xz);
    // Past the free surface (the wall under a shoulder), the wave at the rim along the same way.
    float2 under = away > params.radius && away > 0.0 ? p.xz * (params.radius / away) : p.xz;
    if (boxed) under = clamp(p.xz, -float2(params.radius, params.box), float2(params.radius, params.box));
    float2 slope;
    float height = params.cells > 0u ? sheet_surface(p.xz, slope) : boxed ? box_surface(under, slope) : slosh_surface(under, slope);
    float share = params.level > 0.0 ? saturate(p.y / params.level) : 0.0;
    float3 now = p;
    now.y += share * height;
    // On the wall: along it, by as much as the wall widens between the two heights.
    float wall = max(profile_radius(p.y) - params.inset, 0.0);
    if (now.y != p.y && away > 0.0 && away >= wall - 1e-4) {
        float moved = max(away + profile_radius(now.y) - profile_radius(p.y), 0.0);
        if (boxed) now.x = p.x * (moved / away); else now.xz = p.xz * (moved / away);
    }
    float3 n = unpack_normal(rest.normal);
    float4 tangent = unpack_tangent(rest.tangent);
    if (n.y > 0.99999) { // the free surface faces up exactly; a meniscus ring keeps its own tilt
        // The free surface: the normal of the wave, and its tangent along x tilted with it.
        n = normalize(float3(-slope.x, 1.0, -slope.y));
        float3 t = float3(1.0, slope.x, 0.0);
        t -= n * dot(n, t);
        if (dot(t, t) > 1e-24) tangent.xyz = normalize(t);
    }
    Posed_Vertex written;
    written.position = now;
    written.normal = packSnorm2x16(oct_encode(n));
    written.tangent = pack_tangent(tangent.xyz, tangent.w);
    posed_store(params.written, id.x, written);
}
