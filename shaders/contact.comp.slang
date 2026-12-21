#include "native.slang"
//! variant hw MIRAI_HW_RT=1
// screen: the points search the horizon of the depth of the view alone, with no
// ray (render.Settings.detail_rays off).
//! constant screen MIRAI_CONTACT_SCREEN
// unlayered: while no instance with layers or a thin diffuse transmission is in
// sight (gbuffer.slang).
//! constant unlayered MIRAI_GBUFFER_NO_LAYERS
//! constant coat MIRAI_GBUFFER_COAT
// The light of the probe volume at each point of the direct light (the first
// pixel of each scale x scale), darkened by its contact occlusion, which the
// composition takes to the pixels from the 2x2 points around each as the
// direct light takes its own: the probes are a metre apart and do not see the
// corner of a table or the floor under a wardrobe. A point searches the
// horizon of the depth of the view (contact_horizon), at a cost that does not
// grow with what the scene holds or how much of it lets light through, which
// sees only what the view shows but sees it all, what casts no rays too
// (grass). Unless MIRAI_CONTACT_SCREEN it also traces CONTACT_RAYS short rays
// of its hemisphere in the world, so what shadows it counts also off the
// screen or behind something nearer the eye, and keeps the darker of both. A
// point turns by a fixed pattern of 4x4 points and takes the mean of the 4x4
// around it on its surface, which hold each turn once: a group searches for
// the points of its border too. Beyond the probe volume the light of a point
// is the sky's, and its rays go as far as rays go: they leave it as much of
// that light as it sees of the sky. The probes are read as the atlases hold
// them, which before the update of the frame are those of the frame before
// (pass_contact).
#include "lighting.slang"
#include <extension_hooks.slang>
#define CONTACT_GROUP 16
#define MIRAI_GROUP_X CONTACT_GROUP
#define MIRAI_GROUP_Y CONTACT_GROUP
#define MIRAI_GROUP_Z 1
// Metres: how far from a pixel what shadows it can stand.
#define CONTACT_RADIUS 0.6
// Metres: how far what hides the sky from a point beyond the probe volume can stand.
#define SKY_REACH 1e4
// The horizon search: lines across the view a point searches, each to both
// sides, and taps of the depth on each side.
#define CONTACT_SLICES 2u
#define CONTACT_STEPS 3u
// Of the height of the view, the farthest a tap of the horizon search lands.
#define CONTACT_SCREEN_SHARE 0.06
// Of its distance, how far what hides the sky from a point beyond the probe
// volume can stand in the horizon search.
#define SKY_SCREEN_SHARE 0.05
// The sine of the rise over its tangent plane a tap needs before it hides
// anything: what a normal map tilts on a flat surface hides nothing.
#define CONTACT_RISE_BIAS 0.15
// What a tap on a surface that lets light through hides of what a solid one
// would: grass and leaves darken what stands among them, not as walls do.
#define CONTACT_THIN_SHARE 0.7

// scale: the pixels across a point, 1 or 2.
struct Params_Block { uint scale; uint pad0; uint pad1; uint pad2; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
#define GBUFFER_NORMAL SLOT_PASS0
#include "gbuffer.slang"
#include "pixel.slang"
#include "direct_samples.slang"
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
// x: the irradiance around the normal by the contact occlusion; y: the light
// around the specular lobe by its specular occlusion, packed (light_pack).
[[vk::binding(SLOT_PASS3, 0)]] [[vk::image_format("rg32f")]] RWTexture2D<float2> out_light : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
// x: the irradiance on the back side of thin surfaces; y: the light around
// the coat by its specular occlusion, or around the specular lobe where there
// is none, packed; untouched while MIRAI_GBUFFER_NO_LAYERS.
[[vk::binding(SLOT_PASS4, 0)]] [[vk::image_format("rg32f")]] RWTexture2D<float2> out_back : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);

// The points a group takes the mean of the contact occlusion over: its own
// and the 2 before and the 1 after them along each axis, from its first point
// less 2. Each holds its position and xyz, on which side of the opening of a
// nested view it is times 1 + its contact occlusion in w (0: none there), and
// its normal and the bent normal of its horizon (packSnorm2x16 of oct_encode).
#define CONTACT_TILE (CONTACT_GROUP + 3)
#define CONTACT_BORDER (CONTACT_TILE * CONTACT_TILE - CONTACT_GROUP * CONTACT_GROUP)
groupshared float4 tile_points[CONTACT_TILE * CONTACT_TILE];
groupshared uint tile_normals[CONTACT_TILE * CONTACT_TILE];
groupshared uint tile_bent[CONTACT_TILE * CONTACT_TILE];

// The contact occlusion of a point by its rays, turned by `turn` (of a turn).
// bias: by how much they leave the surface (view_bias of the distance from the
// eye, which says how well its place is known); where that takes their whole
// reach a point is wider than what could stand that near it, and nothing
// shadows it. beyond: how far past the probe volume it is (probe_volume_beyond).
float contact_occlusion(float turn, float3 position, float3 n, float bias, float beyond) {
    float3 t = normalize(abs(n.y) < 0.99 ? cross(n, float3(0.0, 1.0, 0.0)) : cross(n, float3(1.0, 0.0, 0.0)));
    float3 b = cross(n, t);
    float3 origin = offset_origin(position, n, bias);
    bool near = beyond < 1.0 && bias < CONTACT_RADIUS;
    float hidden = 0.0, covered = 0.0;
    [loop]
    for (uint i = 0u; i < CONTACT_RAYS; i++) {
        float u = (float(i) + 0.5) / float(CONTACT_RAYS);
        float phi = float(i) * 2.3999632 + turn * 6.2831853;
        float r = sqrt(u);
        float3 dir = t * (r * cos(phi)) + b * (r * sin(phi)) + n * sqrt(1.0 - u);
        if (near) {
            // Solid surfaces occlude fully by proximity; thin transmitting foliage
            // passes partial light through each layer so dense canopies still
            // produce short-range sky occlusion instead of leaking full light.
            Ray_Path path;
            ray_through = float3(1.0);
            ray_through_each = float3(0.6);
            ray_through_crossed = 0u;
            ray_through_instance = INVALID;
            Hit hit = trace_ray(origin, dir, 0.0, CONTACT_RADIUS, true, path, BLEND_PASSES | BLEND_THIN);
            // What stands nearer shadows more, so that the edge of the occlusion fades.
            float solid = hit.instance != INVALID ? 1.0 - hit.t / CONTACT_RADIUS : 0.0;
            float canopy = ray_through_crossed > 0u ? (1.0 - ray_through.r) * 0.55 : 0.0;
            hidden += max(solid, canopy);
        }
        // The sky is hidden by what casts shadows, as the sun is.
        if (beyond > 0.0 && !trace_visible(origin, dir, SKY_REACH)) covered += 1.0;
    }
    return lerp(saturate(1.0 - hidden / float(CONTACT_RAYS) * 1.5), 1.0 - covered / float(CONTACT_RAYS), beyond);
}

// The contact occlusion of a point at `position` of pixel p, of linear depth
// `depth`, from the depth of the view about it: along CONTACT_SLICES lines
// across the view, turned by `turn` (of a turn), each side keeps the highest
// rise over the tangent plane of what its taps show within the reach, which
// hides the cosine-weighted share sin^2 of that side. Near the eye what stands
// nearer hides more, as the rays weigh it; beyond the probe volume a tap hides
// the sky whole within a reach of a share of the distance. A tap off the view,
// on the sky or across the opening of a nested view hides nothing, nor does
// one past the reach: what stands far before the point (thick foreground) is
// not taken for its horizon. away: the mean over the lines of the tangent
// ways towards the highest tap of each side by what that side hides, which
// leans the normal off what hides it (the bent normal, n + away).
float contact_horizon(int2 p, float turn, float3 position, float3 n, float depth, float bias, float beyond, out float3 away) {
    away = float3(0.0);
    float linear = depth_distance(depth);
    float width = frame.footprint.x + frame.footprint.y * linear;
    float reach = lerp(CONTACT_RADIUS, max(CONTACT_RADIUS, linear * SKY_SCREEN_SHARE), beyond);
    float pixels = min(reach / width, frame.resolution.y * CONTACT_SCREEN_SHARE);
    if (pixels < 1.0) return 1.0;
    int2 size = int2(frame.resolution);
    // Where along each side the taps fall, by the point as its turn: the 4x4
    // points about a pixel take every turn and every offset once.
    float offset = frac(turn * 5.0 + 0.5 / float(CONTACT_STEPS));
    float hidden = 0.0;
    [loop]
    for (uint i = 0u; i < CONTACT_SLICES * 2u; i++) {
        float angle = (turn + float(i >> 1u) / float(CONTACT_SLICES)) * 3.14159265;
        float2 along = float2(cos(angle), sin(angle)) * ((i & 1u) != 0u ? -1.0 : 1.0);
        float side = 0.0;
        float3 towards = float3(0.0);
        [loop]
        for (uint k = 0u; k < CONTACT_STEPS; k++) {
            // Denser near the point, where contact shows.
            float f = (float(k) + offset) / float(CONTACT_STEPS);
            int2 at = int2(floor(float2(p) + 0.5 + along * max(pixels * f * f, float(k) + 1.0)));
            if (any(at < 0) || any(at >= size)) break;
            float d = g_depth.Load(int3(at, 0)).r;
            if (depth_empty(d) || !depth_same_side(d, depth)) continue;
            float3 to = pixel_at(at, (float2(at) + 0.5) * frame.inv_resolution, d).position - position;
            float apart = length(to);
            if (apart <= bias || apart >= reach) continue;
            float rise = saturate((dot(n, to) / apart - CONTACT_RISE_BIAS) / (1.0 - CONTACT_RISE_BIAS));
            float hides = rise * rise * lerp(1.0 - apart / reach, 1.0, beyond);
            // Even thin transmission in the reflectance target alone selects
            // the general pipeline (pass_lets_through, pass_coat_only).
            if (!MIRAI_GBUFFER_NO_LAYERS && !MIRAI_GBUFFER_COAT) {
                uint bits = gbuffer_bits_unpack(gbuffer_normal_texel(at));
                if (direct_thin(bits)) hides *= CONTACT_THIN_SHARE;
            }
            if (hides > side) {
                side = hides;
                towards = to - n * dot(n, to);
            }
        }
        hidden += side;
        away -= towards * (side * rsqrt(max(dot(towards, towards), 1e-12)));
    }
    hidden /= float(CONTACT_SLICES * 2u);
    away /= float(CONTACT_SLICES);
    return lerp(saturate(1.0 - hidden * 1.5), 1.0 - hidden, beyond);
}

// The contact occlusion of point q, at pixel p of linear depth `depth`, where
// `pixel` is and with that normal, and the bent normal of its horizon.
float contact_point(int2 q, int2 p, float depth, Pixel pixel, float3 normal, out float3 bent) {
    // The 4x4 pattern a point turns by, in sixteenths of a turn: by the point, not by
    // where it is, which the jitter of the view moves a little in every frame.
    const uint turns[16] = {0u, 8u, 2u, 10u, 12u, 4u, 14u, 6u, 3u, 11u, 1u, 9u, 15u, 7u, 13u, 5u};
    float turn = float(turns[(uint(q.x) & 3u) + 4u * (uint(q.y) & 3u)]) / 16.0;
    float bias = view_bias(pixel.distance);
    float beyond = probe_volume_beyond(pixel.position);
    float contact = 1.0;
    float3 away = float3(0.0);
    if (beyond > 0.0 || bias < CONTACT_RADIUS) {
        contact = contact_horizon(p, turn, pixel.position, normal, depth, bias, beyond, away);
        // Its rays leave from where the point rests: what they meet rests there.
        if (!MIRAI_CONTACT_SCREEN) contact = min(contact, contact_occlusion(turn, pixel.position - pixel_rest(p, depth), normal, bias, beyond));
    }
    bent = normalize(normal + away);
    return contact;
}

// The cell of the tile of border point k: the 2 rows above, the row below,
// then the 2 columns before and the column after between them.
int2 contact_border_cell(uint k) {
    uint n = uint(CONTACT_TILE), inner = uint(CONTACT_GROUP);
    if (k < 2u * n) return int2(int(k % n), int(k / n));
    k -= 2u * n;
    if (k < n) return int2(int(k), CONTACT_TILE - 1);
    k -= n;
    if (k < 2u * inner) return int2(int(k & 1u), 2 + int(k >> 1u));
    return int2(CONTACT_TILE - 1, 2 + int(k - 2u * inner));
}

// How much a point of the tile weighs in the mean of one at `position` with
// normal `n`, `apart` pixels away, where a pixel is `width` metres wide: 0 off
// its surface or on the other side of the opening of a nested view.
float contact_weight(uint cell, float3 position, float3 n, float depth, float width, int apart) {
    float4 point = tile_points[cell];
    if (point.w == 0.0 || !depth_same_side(point.w, depth)) return 0.0;
    float facing = dot(unpack_normal(tile_normals[cell]), n);
    if (facing < 0.5) return 0.0;
    float facing2 = facing * facing;
    facing2 *= facing2;
    return exp(-abs(dot(point.xyz - position, n)) / (width * float(apart + 1))) * facing2 * facing2;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID, uint index : SV_GroupIndex) {
    int scale = int(params.scale);
    int2 points = direct_points(scale);
    int2 q = int2(group.xy) * CONTACT_GROUP + int2(local.xy);
    // First the border of the tile, by the first threads, then each its own
    // point, which also reads the probes: that read waits on no tap of the
    // horizon, nor they on it.
    int2 corner = int2(group.xy) * CONTACT_GROUP - 2;
    float3 irradiance = float3(0.0), radiance = float3(0.0), coat_radiance = float3(0.0);
    float back = 0.0, depth = 0.0;
    // Of the own point: the dominant directions and the perceptual roughness
    // of its specular lobe (xyz, w) and of its coat, which the light around
    // each is read about, for their specular occlusion.
    float4 lobe = float4(0.0, 0.0, 1.0, 1.0), coat_lobe = float4(0.0, 0.0, 1.0, -1.0);
    [loop]
    for (uint job = 0u; job < 2u; job++) {
        bool mine = job == 1u;
        if (!mine && index >= uint(CONTACT_BORDER)) continue;
        int2 cell = mine ? int2(local.xy) + 2 : contact_border_cell(index);
        int2 at = corner + cell;
        int2 p = at * scale;
        bool inside = all(at >= 0) && all(at < points);
        float d = inside ? g_depth.Load(int3(p, 0)).r : 0.0;
        float4 point = float4(0.0);
        uint packed = 0u, bent_packed = 0u;
        if (!depth_empty(d)) {
            Pixel pixel = pixel_at(p, (float2(p) + 0.5) * frame.inv_resolution, d);
            float4 normal = gbuffer_normal_roughness(p);
            if (mine) {
                Shading s = shading_surface(pixel.position, normal.xyz, -pixel.view, float3(0.0), 0.0, normal.w);
                // The light around an anisotropic lobe comes from its bent reflection; thin surfaces also gather back-side irradiance here.
                Material_Layers layers = gbuffer_layers(p, gbuffer_bits_unpack(gbuffer_normal_texel(p)));
                layers.bits &= MATERIAL_LAYER_ANISOTROPY | MATERIAL_LAYER_DIFFUSE_TRANSMISSION | MATERIAL_LAYER_COAT;
                shading_layers(s, layers, 0.0);
                uint wants = INDIRECT_DIFFUSE | INDIRECT_SPECULAR | (s.coat > 0.0 ? INDIRECT_COAT : 0u);
                // Read where the point rests: the probes see what rests around it.
                Indirect light = indirect_lobes(pixel.position - pixel_rest(p, d), normal.xyz, -pixel.view, s, wants, 1.0);
                irradiance = light.irradiance;
                radiance = light.radiance;
                coat_radiance = light.coat_radiance;
                back = light_pack(light.back_irradiance);
                lobe = float4(dominant_direction(s), s.roughness);
                if (s.coat > 0.0) coat_lobe = float4(coat_dominant_direction(s), s.coat_roughness);
            }
            float3 bent;
            float contact = contact_point(at, p, d, pixel, normal.xyz, bent);
            point = float4(pixel.position, (d < 0.0 ? -1.0 : 1.0) * (1.0 + contact));
            packed = packSnorm2x16(oct_encode(normal.xyz));
            bent_packed = packSnorm2x16(oct_encode(bent));
        } else if (mine && inside && !MIRAI_GBUFFER_NO_LAYERS) {
            out_back[at] = float2(0.0);
        }
        uint i = uint(cell.x + cell.y * CONTACT_TILE);
        tile_points[i] = point;
        tile_normals[i] = packed;
        tile_bent[i] = bent_packed;
        if (mine) depth = d;
    }
    GroupMemoryBarrierWithGroupSync();
    if (any(q >= points)) return;
    uint own = uint(int(local.x) + 2 + (int(local.y) + 2) * CONTACT_TILE);
    float4 point = tile_points[own];
    if (point.w == 0.0) {
        out_light[q] = float2(0.0);
        return;
    }
    float3 n = unpack_normal(tile_normals[own]);
    float width = frame.footprint.x + frame.footprint.y * depth_distance(depth);
    float contact = 0.0, weights = 0.0;
    float3 bent = float3(0.0);
    [loop]
    for (int y = 0; y < 4; y++) {
        [loop]
        for (int x = 0; x < 4; x++) {
            uint cell = uint(int(local.x) + x + (int(local.y) + y) * CONTACT_TILE);
            float w = contact_weight(cell, point.xyz, n, depth, width, max(abs(x - 2), abs(y - 2)) * scale);
            contact += (abs(tile_points[cell].w) - 1.0) * w;
            if (w > 0.0) bent += unpack_normal(tile_bent[cell]) * w;
            weights += w;
        }
    }
    contact /= weights;
    // The light around each lobe keeps the share of its cone within the cone
    // the contact occlusion leaves open about the bent normal: the probes see
    // past what stands this near, and a lobe reads them at least as wide as
    // their narrow lobes (PROBE_GLOSS_ROUGHNESS).
    bent = normalize(bent);
    radiance *= specular_cone_occlusion(n, bent, contact, lobe.xyz, max(lobe.w, PROBE_GLOSS_ROUGHNESS));
    if (coat_lobe.w >= 0.0) coat_radiance *= specular_cone_occlusion(n, bent, contact, coat_lobe.xyz, max(coat_lobe.w, PROBE_GLOSS_ROUGHNESS));
    out_light[q] = float2(light_pack(irradiance * contact), light_pack(radiance));
    // A coated pixel next to a point without coat takes its specular light,
    // which is around the same mirror direction, rather than none.
    if (!MIRAI_GBUFFER_NO_LAYERS) out_back[q] = float2(back, light_pack(coat_lobe.w >= 0.0 ? coat_radiance : radiance));
}
