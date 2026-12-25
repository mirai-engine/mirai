//! mirai constant GAS_LAYERS int ../runtime/gas.odin
//! mirai constant SCHLIEREN_STEPS int ../runtime/schlieren.odin
#include "native.slang"
// The gas of the Gas_Columns of the frame as a schlieren or a shadowgraph sees it (fluid_media/schlieren.odin):
// along the ray of each pixel, up to what it shows, the bend of light by the vertical gradient of the index of
// refraction of each column it crosses (Settles 2001 eq. 2.4), and that of the plumes of candles (Morton, Taylor &
// Turner 1956), and its growth across the image; the image takes 1 + f2 eps / a (eq. 3.6) or 1 + g d(eps)/dy (eq.
// 6.10, across both axes: the integral of the Laplacian of n, whose part along the ray integrates to nothing).
#include "scene.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
#include <constants/plugins/fluid_media.slang>

// schlieren.Gpu_Column.
struct Schlieren_Column {
    float4 box;  // xyz the middle of its Volume, relative to the frame's origin; w the y of its bottom, relative
    float4 size; // x and y its half sizes across x and z, z its height, w its layers' thickness
    float layers[GAS_LAYERS]; // n - 1 of each, bottom first
};

// schlieren.Gpu_Plume.
struct Schlieren_Plume {
    float4 at;   // xyz its source, relative to the frame's origin; w F* (m4/s3)
    float4 look; // x n - 1 of the air around it, y its height drawn, z alpha, w the most deficiency
};

// schlieren.Gpu_Params.
struct Schlieren_Params {
    float4 image; // xy size of the image, zw its inverse
    float4 look;  // x 1 schlieren, 2 shadowgraph; y f2 / a (1/rad); z g (m); w columns
    float4 more;  // x plumes, y 1 for a vertical knife
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Schlieren_Params> schlieren : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> image : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> result : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> linear_depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] StructuredBuffer<Schlieren_Column> columns : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] StructuredBuffer<Schlieren_Plume> plumes : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);

#define PLUME_STEPS 32

// The change of n at a point d from a plume's source (gas.plume_deficit), f = -(n0 - 1) A(x) e^(-r2/b2), with its
// gradient and its Laplacian worked out in closed form: A = a x^(-5/3) (A' = -5/3 A/x, A'' = 40/9 A/x2, or 0 where it
// is held to the most), E = e^(-q), q = r2/b2 = k/x2 (E' = E 2q/x, E'' = E ((2q/x)2 - 6q/x2)), across the axis
// grad = f (-2 d_xz/b2) and its Laplacian f (4 r2/b4 - 4/b2).
struct Plume_Point { float3 gradient; float laplacian; };
Plume_Point plume_point(Schlieren_Plume q, float3 d) {
    Plume_Point o;
    o.gradient = float3(0.0);
    o.laplacian = 0.0;
    float x = d.y;
    if (x <= 1e-3) return o;
    float slope = 1.2 * q.look.z;
    float b2 = slope * slope * x * x;
    float U = pow(3.0 * q.at.w / (2.0 * slope * slope), 1.0 / 3.0);
    float free = 2.0 / 3.0 * U * U * pow(x, -5.0 / 3.0) / 9.80665;
    bool held = free > q.look.w;
    float A = -q.look.x * (held ? q.look.w : free);
    float A1 = held ? 0.0 : -5.0 / 3.0 * A / x;
    float A2 = held ? 0.0 : 40.0 / 9.0 * A / (x * x);
    float r2 = dot(d.xz, d.xz);
    float qq = r2 / b2;
    float E = exp(-qq);
    float E1 = E * 2.0 * qq / x;
    float E2 = E * (4.0 * qq * qq / (x * x) - 6.0 * qq / (x * x));
    float f = A * E;
    o.gradient = float3(f * -2.0 * d.x / b2, A1 * E + A * E1, f * -2.0 * d.z / b2);
    o.laplacian = f * (4.0 * r2 / (b2 * b2) - 4.0 / b2) + A2 * E + 2.0 * A1 * E1 + A * E2;
    return o;
}

// n - 1 of a column at height f in layers from its bottom (centres at k + 0.5), linear between them.
float column_index(Schlieren_Column c, float f) {
    float x = clamp(f - 0.5, 0.0, float(GAS_LAYERS - 1));
    int k = min(int(x), GAS_LAYERS - 2);
    return lerp(c.layers[k], c.layers[k + 1], x - float(k));
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    int2 p = int2(id.xy);
    if (any(p >= int2(schlieren.image.xy))) return;
    float2 uv = (float2(p) + 0.5) * schlieren.image.zw;
    float4 color = image.Load(int3(p, 0));
    int2 size = int2(frame.resolution);
    float depth = linear_depth.Load(int3(clamp(int2(uv * float2(size)), int2(0), size - 1), 0)).r;
    float far = depth == 0.0 ? 1e30 : abs(depth);
    float3 origin = view_origin(uv);
    float3 ray = view_ray(uv);
    float metres = length(ray); // a unit of linear depth along the ray
    // The direction the knife takes bends along: the image's up (a horizontal knife) or its right (a vertical one);
    // of a vertical gradient, the share across it; and of the ray, the share of a vertical along it.
    float3 across_dir = schlieren.more.y > 0.5 ? normalize(frame.ray_du.xyz) : -normalize(frame.ray_dv.xyz);
    float across = across_dir.y;
    float along = normalize(ray).y;
    float bend = 0.0;   // integral of dn/dy ds
    float spread = 0.0; // integral of d2n/dy2 ds
    int count = int(schlieren.look.w);
    for (int i = 0; i < count; i++) {
        Schlieren_Column c = columns[i];
        float3 lo = float3(c.box.x - c.size.x, c.box.w, c.box.z - c.size.y);
        float3 hi = float3(c.box.x + c.size.x, c.box.w + c.size.z, c.box.z + c.size.y);
        float3 inv = 1.0 / (abs(ray) > 1e-8 ? ray : float3(1e-8));
        float3 a = (lo - origin) * inv, b = (hi - origin) * inv;
        float t0 = max(max(min(a.x, b.x), min(a.y, b.y)), max(min(a.z, b.z), 0.0));
        float t1 = min(min(max(a.x, b.x), max(a.y, b.y)), min(max(a.z, b.z), far));
        if (t1 <= t0) continue;
        float dt = (t1 - t0) / float(SCHLIEREN_STEPS);
        float ds = dt * metres;
        float dz = c.size.w;
        for (int s = 0; s < SCHLIEREN_STEPS; s++) {
            float y = origin.y + ray.y * (t0 + (float(s) + 0.5) * dt);
            float f = (y - c.box.w) / dz;
            float below = column_index(c, f - 1.0), here = column_index(c, f), above = column_index(c, f + 1.0);
            bend += (above - below) / (2.0 * dz) * across * ds;
            spread += (above - 2.0 * here + below) / (dz * dz) * (1.0 - along * along) * ds;
        }
    }
    int plume_count = int(schlieren.more.x);
    for (int i = 0; i < plume_count; i++) {
        Schlieren_Plume q = plumes[i];
        float H = q.look.y;
        float R = 3.0 * 1.2 * q.look.z * H;
        float3 lo = q.at.xyz - float3(R, 0.0, R), hi = q.at.xyz + float3(R, H, R);
        float3 inv = 1.0 / (abs(ray) > 1e-8 ? ray : float3(1e-8));
        float3 a = (lo - origin) * inv, b = (hi - origin) * inv;
        float t0 = max(max(min(a.x, b.x), min(a.y, b.y)), max(min(a.z, b.z), 0.0));
        float t1 = min(min(max(a.x, b.x), max(a.y, b.y)), min(max(a.z, b.z), far));
        if (t1 <= t0) continue;
        // Where the ray passes nearest the axis across, and 3 b of the plume there each way along it: what of the ray
        // the plume bends, so the samples are as fine as the plume is thin.
        float2 flat = ray.xz;
        float flat2 = dot(flat, flat);
        if (flat2 > 1e-10) {
            float tn = clamp(dot(q.at.xz - origin.xz, flat) / flat2, t0, t1);
            float height = max(origin.y + ray.y * tn - q.at.y, 0.0);
            float reach = 3.0 * 1.2 * q.look.z * max(height, 0.02) / sqrt(flat2);
            t0 = max(t0, tn - reach);
            t1 = min(t1, tn + reach);
            if (t1 <= t0) continue;
        }
        float dt = (t1 - t0) / float(PLUME_STEPS);
        float ds = dt * metres;
        for (int s = 0; s < PLUME_STEPS; s++) {
            float3 d = origin + ray * (t0 + (float(s) + 0.5) * dt) - q.at.xyz;
            Plume_Point o = plume_point(q, d);
            bend += dot(o.gradient, across_dir) * ds;
            spread += o.laplacian * ds;
        }
    }
    float shade = 1.0;
    if (schlieren.look.x < 1.5) {
        shade = 1.0 + schlieren.look.y * bend;
    } else {
        shade = 1.0 + schlieren.look.z * spread;
    }
    color.rgb *= clamp(shade, 0.0, 2.0);
    result[p] = color;
}
