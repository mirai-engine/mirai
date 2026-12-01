//! mirai hook lights portal_light_count portal_light
// The lights of the place behind a gate, which reach what is in front of it
// through its opening alone.
#ifndef PORTALS_HOOKS_SLANG
#define PORTALS_HOOKS_SLANG
#include "portal.slang"

uint portal_light_count() { return frame.portals.light_count; }

// The share of a disc of light the opening leaves in sight: `at` is where the
// center of the disc shows in the plane of the gate, `spread` its radius there.
float portal_share(Portal_Gate gate, float2 at, float2 spread) {
    float2 width = max(spread, float2(1e-5));
    if (gate.shape.x > 0.5) {
        float soft = max(width.x, width.y);
        return smoothstep(-soft, soft, 0.5 - length(at));
    }
    float2 inside = 0.5 - abs(at);
    return smoothstep(-width.x, width.x, inside.x) * smoothstep(-width.y, width.y, inside.y);
}

bool portal_light(uint index, float3 position, float3 normal, out Extension_Light light) {
    light = (Extension_Light)0;
    Portal_Light source = frame.portals.lights[index];
    Portal_Gate gate = frame.portals.gates[uint(source.extra.y)];
    float height = portal_height(gate, position);
    if (height <= 0.0) return false;
    // The way to the light, all of it 1: a sun is as far as needs be.
    bool sun = source.position_range.w <= 0.0;
    float3 way = sun ? source.position_range.xyz * 1e4 : source.position_range.xyz - position;
    float distance2 = dot(way, way);
    if (!sun && distance2 >= source.position_range.w * source.position_range.w) return false;
    // The light is behind the opening: the way to it crosses the plane of the gate.
    float approach = dot(gate.to_local[2].xyz, way);
    if (height + approach >= 0.0) return false;
    float share = -height / approach, distance = sqrt(distance2);
    // The radius the disc of the light has where the way to it crosses the plane, wider the more the way leans.
    float radius = source.extra.x * share * (sun ? distance : 1.0) / max(-approach / distance, 0.2);
    light.share = portal_share(gate, portal_point(gate, position + way * share), radius * float2(length(gate.to_local[0].xyz), length(gate.to_local[1].xyz)));
    if (light.share <= 0.0) return false;
    light.light.position_range = source.position_range;
    light.light.color_intensity = source.color_intensity;
    light.light.direction_cone = source.direction_cone;
    light.light.size = source.size;
    light.light.axis = source.axis;
    // In render units, as the scene turns its own lights (gpu_light, frame_sun_sky).
    float power = source.color_intensity.w / PI * light_scale();
    if (!sun && light_is_rect(light.light)) power *= 4.0 * source.size.y * source.size.z;
    light.light.color_intensity.w = power;
    return true;
}

#endif
