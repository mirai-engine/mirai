//! mirai hook medium water_transmission
#include "box_interval.slang"

// Light rays see the mean surface, stable while a cached hit survives a wave.
float2 water_interval(Water_Medium body, float3 origin, float3 direction) {
    if (body.surface.y > 0.0) {
        float height = body.surface.x - origin.y;
        if (abs(direction.y) < 1e-12) return float2(0.0, height > 0.0 ? 1e30 : 0.0);
        float t = height / direction.y;
        return direction.y > 0.0 ? float2(0.0, t) : float2(t, 1e30);
    }
    return box_interval(transform_point(body.to_box, origin),
                        transform_vector(body.to_box, direction), float3(0.5));
}

// A segment can enter and leave each volume once. The highest priority
// volume at each point applies until its exit or the next higher entry.
float3 water_transmission(float3 origin, float3 direction, float reach, bool ambient) {
    uint count = frame.water_media.count;
    if (count == 0u) return float3(1.0);
    // A local ambient estimate stands in for missing probes. It belongs
    // to the medium at the shading point, including the air in a dry room.
    // A traced ray, in contrast, can cross the walls of that room.
    if (ambient) {
        for (uint i = 0u; i < count; i++) {
            Water_Medium body = frame.water_media.volumes[i];
            float2 span = water_interval(body, origin, direction);
            if (span.x <= 0.0 && span.y > 0.0)
                return body.surface.z * exp(-body.loss.rgb * (body.loss.w * span.y));
        }
        return float3(1.0);
    }
    float3 optical = 0.0;
    float at = 0.0;
    float entering = 1.0;
    for (uint step = 0u; step <= count * 2u && at < reach; step++) {
        float end = reach;
        for (uint i = 0u; i < count; i++) {
            Water_Medium body = frame.water_media.volumes[i];
            float2 span = water_interval(body, origin, direction);
            if (span.y <= max(span.x, at) || span.x >= end) continue;
            if (span.x > at) {
                end = span.x;
                continue;
            }
            end = min(end, span.y);
            if (reach == FLT_MAX && end == span.y) entering *= body.surface.z;
            optical += body.loss.rgb * (end - at);
            break;
        }
        at = end;
    }
    return entering * exp(-optical);
}
