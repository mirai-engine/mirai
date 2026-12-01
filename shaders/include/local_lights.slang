// The light of the local lights of a view on a place (render/local_lights.odin):
// the rows its tile holds, each with the shadow of its map.
#ifndef MIRAI_LOCAL_LIGHTS_SLANG
#define MIRAI_LOCAL_LIGHTS_SLANG
#include "light.slang"
#include "local_light.slang"
#include "maps.slang"
#define LIGHT_LISTS_SLOT SLOT_LIGHT_LISTS
#include "light_lists.slang"

// The maps of the local lights: the depth from each light of what its faces hold, 1 nearest it.
[[vk::binding(SLOT_LIGHT_ATLAS, 0)]] Texture2D<float> light_maps : register(MIRAI_REGISTER(t, SLOT_LIGHT_ATLAS), space0);
[[vk::binding(SLOT_LIGHT_FACES, 0)]] StructuredBuffer<Map_Face> map_faces : register(MIRAI_REGISTER(t, SLOT_LIGHT_FACES), space0);

// The share of the four texels about a point of the atlas, in texels, that a depth there is not behind.
float light_map_lit(float2 at, float z) {
    float2 corner = at - 0.5;
    float2 f = frac(corner);
    float4 d = light_maps.Gather(linear_sampler, (floor(corner) + 1.0) / light_atlas());
    float4 lit = float4(d <= z);
    return lerp(lerp(lit.w, lit.z, f.x), lerp(lit.x, lit.y, f.x), f.y);
}

static const float LIGHT_SOFT_MOST = 8.0; // texels, the widest penumbra to each side
static const uint LIGHT_SOFT_TAPS = 12u;

// What of a light its map lets reach a place of a face, on the side of it the
// light is on: as soft as the light is large and what blocks it far from the
// place. off: how far the surface may be off those of the maps, metres.
float light_shadow(uint r, Light_Row row, float3 world, float3 face, float extent, float off) {
    uint mask = row.faces & 511u;
    if (!(light_atlas() > 0.0) || mask == 0u) return 1.0;
    float3 away = world - row.light.position_range.xyz;
    uint id = 0u, k = 0u;
    if ((mask & LIGHT_ONE_FACE) == 0u) {
        id = light_face_of(away);
        if ((mask >> id & 1u) == 0u) return 1.0;
        k = countbits(mask & ((1u << id) - 1u));
    }
    if (light_words[light_far_at(r, id)] == 0u) return 1.0;
    Map_Face f = map_faces[(row.faces >> 16u) + k];
    float near = f.z.w, distance = length(away);
    float texel = f.eye.w * max(dot(away, f.w.xyz), near);
    float3 direction = away / max(distance, 1e-6);
    float cosine = dot(direction, face);
    float3 p = world + face * ((1.0 + 1.5 * sqrt(saturate(1.0 - cosine * cosine))) * texel + off) - direction * texel - f.eye.xyz;
    float z = dot(p, f.w.xyz);
    if (z <= near) return 1.0;
    float2 at = float2(dot(p, f.x.xyz), dot(p, f.y.xyz)) / z; // of its square, -1 to 1
    float side = f.square.x * light_atlas();
    float2 corner = (float2(f.square.z, -f.square.w) * 0.5 + 0.5) * light_atlas() - 0.5 * side;
    float2 texels = clamp(float2(at.x * 0.5 + 0.5, 0.5 - at.y * 0.5) * side, 2.0, side - 2.0) + corner;
    float depth = near / z;
    float large = extent / (f.eye.w * z); // of the light, in texels where the place is
    float lit = 0.0;
    if (large > 0.75) {
        // What blocks it: the mean of what is nearer the light, as wide about as what is half way to it and hides some of the light.
        float search = min(large, LIGHT_SOFT_MOST);
        float blocks = 0.0, sum = 0.0;
        for (uint j = 0u; j < 7u; j++) {
            float turn = float(j) * 1.04719755;
            float4 d = light_maps.Gather(linear_sampler, (floor(texels + (j < 6u ? float2(cos(turn), sin(turn)) * search : float2(0.0)) - 0.5) + 1.0) / light_atlas());
            float4 nearer = float4(d > depth);
            blocks += dot(nearer, float4(1.0));
            sum += dot(nearer, near / max(d, 1e-6));
        }
        if (blocks <= 0.0) return 1.0;
        float before = sum / blocks;
        float soft = min(large * (z - before) / max(before, 1e-4), LIGHT_SOFT_MOST);
        if (soft > 1.0) {
            float back = near / max(z + dot(face, f.w.xyz) * soft * texel, near);
            for (uint i = 0u; i < LIGHT_SOFT_TAPS; i++) {
                float turn = float(i) * 2.39996323, out_to = sqrt((float(i) + 0.5) / float(LIGHT_SOFT_TAPS)) * soft;
                lit += light_map_lit(texels + float2(cos(turn), sin(turn)) * out_to, max(back, depth));
            }
            return lit / float(LIGHT_SOFT_TAPS);
        }
    }
    for (uint i = 0u; i < 4u; i++) lit += light_map_lit(texels + float2((i & 1u) != 0u ? 0.75 : -0.75, i > 1u ? 0.75 : -0.75), depth);
    return lit * 0.25;
}

// The lights an extension writes on the GPU each frame
// (render.frame_dynamic_lights), in the tail of lights, after a header whose
// first word says how many there are.
uint dynamic_light_count() { return frame.dynamic_lights.x == 0u ? 0u : min(asuint(lights[frame.dynamic_lights.x].position_range.x), frame.dynamic_lights.y); }
Light dynamic_light(uint k) { return lights[frame.dynamic_lights.z + k]; }

// What row r sends from a place to its viewer, in render units: the share the
// place takes of it, and its shadow. What tells that it sends nothing is read
// first: a tile holds rows that reach some of its places alone.
float3 light_row_sends(uint r, Shading s, float3 face, float off, float least) {
    float4 sphere = light_row_sphere(r);
    float3 to = sphere.xyz - s.position;
    float distance2 = dot(to, to);
    if (distance2 >= sphere.w * sphere.w) return float3(0.0);
    uint at = LIGHT_WORDS_ROWS + r * LIGHT_ROW_WORDS;
    if (dot(s.normal, to) < -light_row_extent(r)) return float3(0.0);
    float4 cluster = light_row_cluster(r);
    float reach = light_row_reach(r);
    uint fades = light_words[at + 27u];
    float share = light_share_at(sphere.xyz, reach, cluster, s.position) * half_value(fades & 0xffffu);
    if (!(share > 0.0)) return float3(0.0);
    Light_Row row = light_row(r);
    float3 direction;
    float distance;
    float3 irradiance = light_contribution(row.light, s.position, s.normal, direction, distance, shading_footprint(s)) * share;
    float gives = luminance(irradiance);
    if (!(gives > least)) return float3(0.0);
    // Of a tile with more lights than it takes, those that give the least go to nothing.
    if (least > 0.0) irradiance *= saturate(gives / least - 1.0);
    float3 diffuse, specular;
    light_lobes_of(row.light, s, irradiance, direction, distance, diffuse, specular);
    float shaded = half_value(fades >> 16u);
    float lit = shaded > 0.0 ? lerp(1.0, light_shadow(r, row, s.position, dot(face, direction) < 0.0 ? -face : face, row.extent, off), shaded) : 1.0;
    return (diffuse + specular) * lit;
}

// What gives at least where a tile leaves lights out (light_tiles.comp), between those of the tiles about a pixel `away` from the eye.
float light_tile_least(uint2 tile, float away) { return half_value(light_words[light_half_of(light_tile_at(min(tile, light.local.yz - 1u)), away)] >> 16u); }
float light_least(uint2 pixel, float away) {
    float2 at = max((float2(pixel) + 0.5) / float(LIGHT_TILE) - 0.5, float2(0.0));
    uint2 corner = uint2(at);
    float2 f = at - float2(corner);
    float2 top = float2(light_tile_least(corner, away), light_tile_least(corner + uint2(1u, 0u), away));
    float2 bottom = float2(light_tile_least(corner + uint2(0u, 1u), away), light_tile_least(corner + uint2(1u, 1u), away));
    float2 side = lerp(top, bottom, f.y);
    return lerp(side.x, side.y, f.x);
}

// What the local lights a tile holds send from a place to its viewer, in render units. width: of a pixel there, metres.
float3 local_lights_send(Shading s, float3 face, uint2 pixel, float width) {
    float3 sum = float3(0.0);
    float away = length(s.position - frame.camera_position.xyz);
    uint tile = light_half_of(light_tile_at(pixel / LIGHT_TILE), away);
    uint count = light_words[tile] & 0xffffu;
    if (count == 0u) return sum;
    // Tiles leave lights out only where there are more than one takes.
    float least = light_rows() > LIGHT_TILE_LIGHTS || frame.dynamic_lights.x != 0u ? light_least(pixel, away) : 0.0, off = light.local_off.x * width;
    for (uint i = 0u; i < count; i++) {
        uint entry = (light_words[tile + 1u + (i >> 1u)] >> ((i & 1u) * 16u)) & 0xffffu;
        if ((entry & LIGHT_DYNAMIC) != 0u) {
            float3 diffuse, specular;
            light_lobes(dynamic_light(entry & ~LIGHT_DYNAMIC), s, diffuse, specular);
            sum += diffuse + specular;
        } else {
            sum += light_row_sends(entry, s, face, off, least);
        }
    }
    return sum;
}

// What the local lights of a cluster of the view (light_cluster_of) send from a
// place at any depth to its viewer: of the first `most` that reach it, their
// shadow; all as of lights without size. face: zero where there is none.
float3 local_lights_cluster(Shading s, float3 face, uint cluster, uint most) {
    float3 sum = float3(0.0);
    uint at = light_cluster_at(cluster);
    uint count = light_rows() == 0u ? 0u : light_words[at];
    for (uint i = 0u; i < count; i++) {
        uint r = (light_words[at + 1u + (i >> 1u)] >> ((i & 1u) * 16u)) & 0xffffu;
        Light_Row row = light_row(r);
        float4 sphere = row.light.position_range;
        float3 to = sphere.xyz - s.position;
        if (dot(to, to) >= sphere.w * sphere.w) continue;
        float share = light_row_share(row, s.position) * half_value(row.fades & 0xffffu);
        if (!(share > 0.0)) continue;
        float3 direction;
        float distance;
        float3 sent = light_contribution(row.light, s.position, s.normal, direction, distance, shading_footprint(s)) * share;
        if (s.medium) sent *= light_shares(row.light).y;
        if (!(luminance(sent) > 0.0)) continue;
        float shaded = half_value(row.fades >> 16u);
        if (shaded > 0.0 && most > 0u) {
            sent *= lerp(1.0, light_shadow(r, row, s.position, dot(face, direction) < 0.0 ? -face : face, 0.0, 0.0), shaded);
            most--;
        }
        sum += shading_response(s, direction) * sent;
    }
    for (uint k = 0u; k < dynamic_light_count(); k++) {
        float3 direction;
        float distance;
        float3 sent = light_contribution(dynamic_light(k), s.position, s.normal, direction, distance, shading_footprint(s));
        if (luminance(sent) > 0.0) sum += shading_response(s, direction) * sent;
    }
    return sum;
}
#endif
