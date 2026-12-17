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

// The priority of the dry boxes a point is in (dry_priority): what fog_taken reads.
float fog_dry_at(float3 position) {
    if (fog.dry == 0u) return DRY_NONE;
    Fog_Dry_Boxes boxes;
    return dry_priority(boxes, position);
}

bool fog_taken(Fog_Volume v, float taken) { return fog_carve(v, FOG_CARVE_CARVED) && dry_takes(taken, v.carve.x); }

// Intervals are in units of ray, metres for a column and fractions for
// a cell. Count overlapping dry volumes only once, even from outside.
Ray_Gap fog_gap(Fog_Volume v, float3 origin, float3 ray, float near, float far) {
    Ray_Gap gap = (Ray_Gap)0;
    if (near >= far || !fog_carve(v, FOG_CARVE_CARVED)) return gap;
    for (uint mask = fog.dry; mask != 0u; mask &= mask - 1u) {
        Fog_Volume dry = fog_volumes[firstbitlow(mask)];
        if (!dry_takes(dry.carve.x, v.carve.x)) continue;
        float start, end;
        fog_volume_segment(dry, origin, origin + ray * far, start, end);
        gap_add(gap, float2(start, end) * far, near, far);
    }
    return gap;
}

struct Wet_Path { float start, end; float3 loss; Ray_Gap gap; uint volume; };
Wet_Path wet_path(uint i, float3 origin, float3 ray, float reach = FOG_ENDLESS) {
    Wet_Path path;
    Fog_Volume v = fog_volumes[i];
    fog_volume_segment(v, origin, origin + ray * reach, path.start, path.end);
    path.start *= reach;
    path.end *= reach;
    path.gap = fog_gap(v, origin, ray, path.start, path.end);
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

// The share of each colour of the light of the sun, or with sky of that coming evenly from the sky, that the
// volumes that take the light of the sun let reach a point, from where it enters them; 1 in a dry box over them.
// taken: fog_dry_at of the point. A volume with the index of a surface over it (carve.w) also takes what that
// still surface reflects (Tessendorf eq. 61-62: light.w of the sun, start.y of the sky, once a frame), and the
// sun goes down it refracted (Snell, eq. 56-60: light.xyz), from its surface (shade.w) where the box keeps
// under the waves.
// toward: where the sun comes from at the point, bent by the surface of the medium it is in, for the phase of
// what it scatters.
float3 fog_shade_of(float3 position, float taken, bool sky, out float3 toward) {
    toward = frame.sun_direction.xyz;
    if (fog.shade == 0u) return float3(1.0);
    float3 depth = float3(0.0);
    float entering = 1.0;
    for (uint i = 0u; i < fog.grid.w; i++) {
        Fog_Volume v = fog_volumes[i];
        if (!(v.carve.z > 0.0 || v.carve.w > 1.0) || fog_taken(v, taken) || !(fog_volume_share(v, position) > 0.0)) continue;
#ifdef MIRAI_HOOK_MEDIUM
        // Probe radiance has already crossed the glass medium on the way here.
        if (sky && indirect_cached() && fog_carve(v, FOG_CARVE_GLASS)) continue;
#endif
        float3 way = sky ? float3(0.0, 1.0, 0.0) : v.light.xyz;
        if (!sky && v.carve.w > 1.0) toward = way;
        float length = fog_volume_exit(v, position, way);
        if (fog_carve(v, FOG_CARVE_SURFACE) && way.y > 1e-3) length = max(length, (v.shade.w - position.y) / way.y);
        depth += v.shade.rgb * (sky && v.glow.w > 0.0 ? v.glow.w : 1.0) * length;
        entering *= sky ? v.start.y : v.light.w;
    }
    return exp(-depth) * entering;
}
float3 fog_shade_sun(float3 position, float taken, out float3 toward) { return fog_shade_of(position, taken, false, toward); }
float3 fog_shade_sun(float3 position, float taken) {
    float3 toward;
    return fog_shade_of(position, taken, false, toward);
}
float3 fog_shade_sky(float3 position, float taken) {
    float3 toward;
    return fog_shade_of(position, taken, true, toward);
}

#endif
