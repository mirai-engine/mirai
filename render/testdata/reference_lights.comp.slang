#include "native.slang"
//! variant hw MIRAI_HW_RT=1
// What the direct light of each pixel approximates, which the tests compare
// it with (reference_test.odin): every pixel traces rays to REFERENCE_POINTS
// points of the sun and of every local light, others each frame, and those of
// its other side where it lets light through; the lights of extensions, each
// to a point of it at random.
#define MIRAI_BATCHES
#define MIRAI_INDEPENDENT_PIXELS
#define MATERIAL_GRADIENTS
#define MIRAI_SIMPLE_INPUTS false
#define MIRAI_VIS_SIMPLE_LAYERS false
#define MIRAI_DECALS (params.decals != 0u)
#include "raster.slang"
#include "lighting.slang"
#include "reference.slang"
#include "gbuffer.slang"
#include <extension_hooks.slang>
#include "pixel.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

// sun_radius: angular radius of the sun, radians.
struct Params_Block { float sun_radius; uint quiet; uint decals; uint pad; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS6, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);
[[vk::binding(SLOT_PASS2, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_direct : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);

#include "vis_surface.slang"

static const uint REFERENCE_POINTS = 16u;

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID) {
    uint width = uint(frame.resolution.x);
    int2 p = int2(dispatch_id.x % width, dispatch_id.x / width);
    if (p.y >= int(frame.resolution.y)) return;
    float depth = opaque_depth_at(g_depth, p);
    if (depth_empty(depth)) { out_direct[p] = float4(0.0); return; }
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    Pixel pixel = pixel_at(p, uv, depth);
    uint id = visibility.Load(int3(p, 0));
    if (id == 0u) { out_direct[p] = float4(0.0); return; }
    Raster_Input input;
    float3 plane;
    Fragment f = visibility_surface(id, float2(p) + 0.5, input, plane);
    fragment_widen(f);
    Shading s = gbuffer_shading(surface_pixel(f.values, f.normal), pixel);
    float bias = view_bias(pixel.distance);
    bool back = shading_transmits(s);
    Shading behind = shading_back(s);
    uint seed = seed_for(uint2(p), frame.frame_index, 1u);
    float3 direct = reference_lighting(s, bias, params.sun_radius, REFERENCE_POINTS, seed);
    if (back) direct += reference_lighting(behind, bias, params.sun_radius, REFERENCE_POINTS, seed);
    // The lights of extensions, each to a point of it at random: over frames, their soft shadows.
    float2 extension_point = float2(random01(seed) * 16.0, random01(seed) * 2.0 * PI);
    // One call traces both sides: the traversal of its rays is a copy in the source for each call.
    for (uint side = 0u; side < (back ? 2u : 1u); side++) {
        direct += direct_lighting(side == 0u ? s : behind, bias, 0u, LIGHTS_EXTENSION, extension_point);
    }
    out_direct[p] = float4(direct, 1.0);
}
