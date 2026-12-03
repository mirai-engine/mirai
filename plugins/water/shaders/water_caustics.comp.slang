#include "native.slang"
// The caustic pattern of the frame (water.under_record): the light of the
// sun the waves of a surface gather and spread over planes at the depths
// WATER_CAUSTIC_DEPTHS under it, one a layer, as the area each part of the
// surface sends it to: what lands on a smaller one is brighter, I A constant
// along a bundle (Tessendorf §7.2.1), so the light focuses and spreads again
// with depth. One repeat
// of the waves across the texture, 1 where the surface is flat: of the small
// detail waves (WATER_DETAIL_SIZE), or of a cascade of a spectral ocean
// (water.caustic_side), whose slopes are those its surface draws. The sun is a disc: a point at a depth
// takes its light from crossings as far apart as the depth times the tangent of its angular radius in the
// water, so each plane is the mean over that disc (a centre and two rings of six), unless
// WATER_CAUSTICS_SHARP or the disc is within a texel, which the reading between texels already blurs. Under
// a spectral ocean the cascades finer than the pattern's bend the light too, at random: by refraction a
// slope s turns it by (1 - 1/n) s, so at a depth d they spread it over a gaussian of d (1 - 1/n) sqrt(S / 2)
// along each axis, S their mean square slope over both. The disc grows to twice that, in quadrature with
// the sun's, unless WATER_CAUSTICS_SHARP.
#define WATER_STAGE
#include "scene.slang"
#include "water.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("r16f")]] RWTexture2DArray<float> pattern : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);

// Where the light that crosses the surface at xz lands on the plane under it.
float2 caustic_slope(float2 xz) {
    if (water.caustic_body < 0) return water_detail_slope(xz, frame.time.x);
    return water_ocean_map(bodies[water.caustic_body], water.caustic_cascade, 1u, xz / water.caustic_side, 0.0).xy;
}

float2 landing(float2 xz, float3 sun, float depth) {
    float2 slope = caustic_slope(xz);
    float3 normal = normalize(float3(-slope.x, 1.0, -slope.y));
    float3 under = refract(-sun, normal, 1.0 / water.ior);
    return xz + under.xz * (depth / max(-under.y, 0.2));
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= uint2(water.texels)) || id.z >= WATER_CAUSTIC_PLANES) return;
    float depth = WATER_CAUSTIC_DEPTHS[id.z];
    float3 sun = frame.sun_direction.w > 0.5 ? frame.sun_direction.xyz : float3(0.0, 1.0, 0.0);
    float step = (water.caustic_body < 0 ? WATER_DETAIL_SIZE : water.caustic_side) / float(water.texels);
    float2 xz = (float2(id.xy) + 0.5) * step;
    // The radius of the disc of the sun at this depth: its angular radius shrinks by the index going in.
    float way = depth / max(-water_sun_under(water.ior).y, 0.2);
    float radius = way * tan(water.sun_radius / water.ior);
    if (water.caustic_body >= 0) {
        float finer = 0.0;
        for (uint c = water.caustic_cascade + 1u; c < 4u; c++) finer += max(bodies[water.caustic_body].waves[c].w, 0.0);
        float spread = 2.0 * way * (1.0 - 1.0 / water.ior) * sqrt(0.5 * finer);
        radius = sqrt(radius * radius + spread * spread);
    }
    uint taps = (water.flags & WATER_CAUSTICS_SHARP) == 0u && radius > step ? 13u : 1u;
    float sum = 0.0;
    for (uint t = 0u; t < taps; t++) {
        // The centre, then six at half the radius and six at the radius turned half a step from them.
        float2 off = float2(0.0, 0.0);
        if (t > 0u) {
            uint ring = (t - 1u) / 6u;
            float angle = (float((t - 1u) % 6u) + 0.5 * float(ring)) * 1.0471976;
            off = float2(cos(angle), sin(angle)) * radius * (ring == 0u ? 0.5 : 1.0);
        }
        float2 at = xz + off;
        float2 dx = landing(at + float2(0.5 * step, 0.0), sun, depth) - landing(at - float2(0.5 * step, 0.0), sun, depth);
        float2 dz = landing(at + float2(0.0, 0.5 * step), sun, depth) - landing(at - float2(0.0, 0.5 * step), sun, depth);
        float area = abs(dx.x * dz.y - dx.y * dz.x) / (step * step);
        sum += clamp(1.0 / max(area, 1e-3), 0.0, 6.0);
    }
    pattern[id] = sum / float(taps);
}
