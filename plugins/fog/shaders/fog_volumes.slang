// The volumes of the frame, at the slot FOG_VOLUMES_SLOT of the stage that
// includes this, and what is read of them along a ray.
#ifndef FOG_VOLUMES_SLANG
#define FOG_VOLUMES_SLANG
#include "fog.slang"
#include "fog_dry.slang"

[[vk::binding(FOG_VOLUMES_SLOT, 0)]] StructuredBuffer<Fog_Volume> fog_volumes : register(MIRAI_REGISTER(t, FOG_VOLUMES_SLOT), space0);

struct Fog_Dry_Boxes : IDry_Boxes {
    uint dry_count() { return fog.grid.w; }
    float dry_priority_of(uint i) { Fog_Volume v = fog_volumes[i]; return fog_carve(v, FOG_CARVE_DRY) ? v.carve.x : DRY_NONE; }
    bool dry_holds(uint i, float3 position) { return fog_volume_share(fog_volumes[i], position) > 0.0; }
};

// The priority of the dry boxes a point is in (dry_priority).
float fog_dry_at(float3 position, uint volumes) {
    if ((volumes & fog.dry) == 0u) return DRY_NONE;
    Fog_Dry_Boxes boxes;
    return dry_priority(boxes, position);
}

// Intervals are in units of ray, metres for a column and fractions for
// a cell. Count overlapping dry volumes only once, even from outside.
Ray_Gap fog_gap(Fog_Volume v, float3 origin, float3 ray, float near, float far, uint volumes = 0xffffffffu) {
    Ray_Gap gap = (Ray_Gap)0;
    if (near >= far || !fog_carve(v, FOG_CARVE_CARVED)) return gap;
    for (uint mask = fog.dry & volumes; mask != 0u; mask &= mask - 1u) {
        Fog_Volume dry = fog_volumes[firstbitlow(mask)];
        if (!dry_takes(dry.carve.x, v.carve.x)) continue;
        float start, end;
        fog_volume_segment(dry, origin, origin + ray * far, start, end);
        gap_add(gap, float2(start, end) * far, near, far);
    }
    return gap;
}

struct Wet_Path { float start, end; float3 loss; Ray_Gap gap; uint volume; };
Wet_Path wet_path(uint i, float3 origin, float3 ray, float reach = FOG_ENDLESS, uint volumes = 0xffffffffu) {
    Wet_Path path;
    Fog_Volume v = fog_volumes[i];
    fog_volume_segment(v, origin, origin + ray * reach, path.start, path.end);
    path.start *= reach;
    path.end *= reach;
    path.gap = fog_gap(v, origin, ray, path.start, path.end, volumes);
    path.volume = i;
    path.loss = v.carve.z > 0.0 ? v.shade.rgb : float3(v.medium.a);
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

float3 wet_depth(Wet_Path path, float at, float3 origin, float3 ray) {
    return path.loss * wet_length(path, at, origin, ray);
}

// The ray of a column of the grid from the eye, with the volumes whose glass
// takes what they stop of the view: the common case of one ocean meets its
// bounds once per column.
struct Fog_Ray {
    float3 origin, direction;
    Wet_Path first;
    uint others;
};

Fog_Ray fog_ray(float2 uv) {
    Fog_Ray ray;
    ray.origin = view_origin(uv);
    ray.direction = view_direction(uv);
    ray.first = (Wet_Path)0;
    ray.others = fog.glass;
    if (ray.others != 0u) {
        ray.first = wet_path(firstbitlow(ray.others), ray.origin, ray.direction);
        ray.others &= ray.others - 1u;
    }
    return ray;
}

// What the glass of those volumes stops of each colour along the ray, to
// `at` metres from its origin.
float3 glass_depth_to(Fog_Ray ray, float at) {
    float3 depth = wet_depth(ray.first, at, ray.origin, ray.direction);
    for (uint mask = ray.others; mask != 0u; mask &= mask - 1u)
        depth += wet_depth(wet_path(firstbitlow(mask), ray.origin, ray.direction), at, ray.origin, ray.direction);
    return depth;
}

#endif
