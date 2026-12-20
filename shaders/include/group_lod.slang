// How a group of instances of a batch that stand for one another thins out
// with the distance (render.Batch_Desc.group_spacing): of the instances of a
// group (Batch_Instance.scale[3]: its rank, and its size less one << 6), as
// many are kept as keep the spacing of those kept at GROUP_SPACING_PIXELS of
// the view, at least the first, from where the player is whichever way the
// view looks; the last of them grows in from nothing and the others spread
// over the ground of those left out. The includer declares frame first
// (scene.slang).
#ifndef MIRAI_GROUP_LOD_SLANG
#define MIRAI_GROUP_LOD_SLANG

#define GROUP_SPACING_PIXELS 20.0

// How many of a group are kept, fractional: count where the spacing spans
// GROUP_SPACING_PIXELS or more, down to 1, from the pivot of the group.
float group_population(float spacing, uint tag, float3 pivot) {
    float count = float((tag >> 6u) + 1u);
    if (spacing <= 0.0 || tag == 0u) return count;
    float3 delta = pivot - frame.detail_eye.xyz;
    float range = spacing * abs(frame.proj[1][1]) * (0.5 * frame.resolution.y / GROUP_SPACING_PIXELS);
    return clamp(count * range * range / max(dot(delta, delta), 1e-6), 1.0, count);
}

// Whether an instance of a group is kept, and the scale in its own space it
// takes: the kept spread across to cover the ground of those left out and
// grow a little in height, the last of them grows in with its share.
bool group_scale(float spacing, uint tag, float3 pivot, out float3 scale) {
    scale = float3(1.0);
    if (spacing <= 0.0 || tag == 0u) return true;
    float count = float((tag >> 6u) + 1u);
    float rank = float(tag & 63u);
    float target = group_population(spacing, tag, pivot);
    if (rank >= target) return false;
    if (target == count) return true;
    float share = smoothstep(0.0, 1.0, target - rank);
    float mass = count / (floor(target) + smoothstep(0.0, 1.0, frac(target)));
    // Dense patches keep the ground they cover; sparse plants widen less.
    float wide = pow(mass, lerp(0.51, 0.405, smoothstep(1.0, 2.5, spacing)));
    scale = float3(wide, pow(mass, 0.23), wide) * sqrt(share);
    return true;
}
#endif
