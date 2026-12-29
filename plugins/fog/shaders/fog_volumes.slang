// The volumes of the frame, at the slot FOG_VOLUMES_SLOT of the stage that
// includes this, and what is read of them along a ray.
#ifndef FOG_VOLUMES_SLANG
#define FOG_VOLUMES_SLANG
#include "fog.slang"

[[vk::binding(FOG_VOLUMES_SLOT, 0)]] StructuredBuffer<Fog_Volume> fog_volumes : register(MIRAI_REGISTER(t, FOG_VOLUMES_SLOT), space0);

// The rule of the dry volumes, the one of the physics (fluid_column): one takes
// out of where it is the media of lower priority.
static const float DRY_NONE = -1e30;
bool dry_takes(float dry, float priority) { return priority < dry; }

// The priority of the dry volumes a point is in; DRY_NONE in none.
float fog_dry_at(float3 position, uint2 volumes) {
    float taken = DRY_NONE;
    for (uint2 set = volumes & fog.dry; fog_set_any(set); set = fog_set_rest(set)) {
        Fog_Volume dry = fog_volumes[fog_set_first(set)];
        if (dry.carve.x > taken && fog_volume_share(dry, position) > 0.0) taken = dry.carve.x;
    }
    return taken;
}

// Intervals are in units of ray, metres for a column and fractions for
// a cell. Count overlapping dry volumes only once, even from outside.
Ray_Gap fog_gap(Fog_Volume v, float3 origin, float3 ray, float near, float far, uint2 volumes = FOG_SET_ALL) {
    Ray_Gap gap = (Ray_Gap)0;
    if (near >= far || !fog_carve(v, FOG_CARVE_CARVED)) return gap;
    for (uint2 set = fog.dry & volumes; fog_set_any(set); set = fog_set_rest(set)) {
        Fog_Volume dry = fog_volumes[fog_set_first(set)];
        if (!dry_takes(dry.carve.x, v.carve.x)) continue;
        float start, end;
        fog_volume_segment(dry, origin, origin + ray * far, start, end);
        gap_add(gap, float2(start, end) * far, near, far);
    }
    return gap;
}

// The way of a ray from the eye, or of a part of one, in a volume past where its medium begins.
// body: of the frame, whose maps change its water (media_body_at).
struct Wet_Path { float start, end; float3 loss; Ray_Gap gap; uint volume; int body; };
int wet_body(float3 position) { return frame.media.band_texture.z != 0u ? media_body_at(position) : MEDIA_AIR; }
Wet_Path wet_path(uint i, float3 origin, float3 ray, float reach = FOG_ENDLESS, uint2 volumes = FOG_SET_ALL) {
    Wet_Path path;
    Fog_Volume v = fog_volumes[i];
    fog_volume_segment(v, origin, origin + ray * reach, path.start, path.end);
    fog_start_segment(v, origin, origin + ray * reach, path.start);
    path.start *= reach;
    path.end *= reach;
    path.gap = fog_gap(v, origin, ray, path.start, path.end, volumes);
    path.volume = i;
    path.loss = v.carve.z > 0.0 ? v.shade.rgb : float3(v.medium.a);
    path.body = path.end > path.start ? wet_body(origin + ray * (0.5 * (path.start + path.end))) : MEDIA_AIR;
    return path;
}

float wet_length(Wet_Path path, float at, float3 origin, float3 ray) {
    float end = min(at, path.end);
    float wet = end - path.start;
    Ray_Gap gap = path.gap;
    wet -= max(min(end, gap.span.y) - gap.span.x, 0.0);
    for (uint i = 1u; gap.more && gap.span.y < end && i < fog.grid.w; i++) {
        gap = fog_gap(fog_volumes[path.volume], origin, ray, gap.span.y, end);
        wet -= gap.span.y - gap.span.x;
    }
    return max(wet, 0.0);
}

// ray: of length 1. Of a water that varies (media_taken), by each wet stretch.
float3 wet_depth(Wet_Path path, float near, float at, float3 origin, float3 ray) {
    path.start = max(path.start, near);
    if (path.start >= min(at, path.end)) return float3(0.0);
    // Clip the cached first dry room. Beyond it only disjoint rooms can remain.
    if (path.gap.more && path.start >= path.gap.span.y)
        path.gap = fog_gap(fog_volumes[path.volume], origin, ray, path.start, min(at, path.end));
    else
        path.gap.span.x = max(path.gap.span.x, path.start);
    if (!media_varies()) return path.loss * wet_length(path, at, origin, ray);
    float3 depth = float3(0.0);
    float from = path.start, end = min(at, path.end);
    Ray_Gap gap = path.gap;
    for (uint i = 0u; i < fog.grid.w + 1u && from < end; i++) {
        bool cut = gap.span.y > gap.span.x && gap.span.x < end;
        float stop = cut ? gap.span.x : end;
        if (stop > from) depth += media_taken(media_water(path.loss, 0.0), path.body, origin, ray, from, stop).beam;
        if (!cut) break;
        from = gap.span.y;
        gap = gap.more ? fog_gap(fog_volumes[path.volume], origin, ray, from, end) : (Ray_Gap)0;
    }
    return depth;
}

// What the water of a volume with glass scatters at a point, with its maps and the zones over it.
float3 wet_scatter(Fog_Volume v, float3 position) {
    if (!media_varies()) return v.medium.rgb;
    Media_Water w = media_water(v.shade.rgb, 0.0);
    w.scatter = v.medium.rgb;
    return media_water_at(w, wet_body(position), position).scatter;
}

// What the light of the sun (x) and the light around (y) are times under a
// volume of weight w: replaced by its own, or dimmed over what is below.
float2 fog_dims_mix(float2 dims, Fog_Volume v, float w) {
    return v.volume.kind.y != 0u ? dims * lerp(float2(1.0), v.start.yz, w) : lerp(dims, v.start.yz, w);
}

// The ray of a column of the grid from the eye, with the volumes whose glass
// takes what they stop of the view: the common case of one ocean meets its
// bounds once per column.
struct Fog_Ray {
    float3 origin, direction;
    Wet_Path first;
    uint2 others;
};

Fog_Ray fog_ray(float2 uv) {
    Fog_Ray ray;
    ray.origin = view_origin(uv);
    ray.direction = view_direction(uv);
    ray.first = (Wet_Path)0;
    ray.others = fog.glass;
    if (fog_set_any(ray.others)) {
        ray.first = wet_path(fog_set_first(ray.others), ray.origin, ray.direction);
        ray.others = fog_set_rest(ray.others);
    }
    return ray;
}

// Optical depth between two distances along the ray, in metres.
float3 glass_depth(Fog_Ray ray, float near, float far) {
    float3 depth = float3(0.0);
    Wet_Path path = ray.first;
    uint2 set = ray.others;
    [loop]
    for (uint i = 0u; i <= fog.grid.w; i++) {
        depth += wet_depth(path, near, far, ray.origin, ray.direction);
        if (!fog_set_any(set)) break;
        path = wet_path(fog_set_first(set), ray.origin, ray.direction);
        set = fog_set_rest(set);
    }
    return depth;
}

#endif
