#ifndef MIRAI_SOLID_CUTS
#define MIRAI_SOLID_CUTS
#include "box_interval.slang"

// render.Solid_Cuts. Each room maps to a unit box.
struct Solid_Cuts {
    uint count; uint pad0; uint pad1; uint pad2;
    float4 boxes[8][3];
};

bool solid_cut_contains(Solid_Cuts cuts, float3 p) {
    for (uint i = 0u; i < cuts.count; i++)
        if (all(abs(transform_point(cuts.boxes[i], p)) <= 0.5)) return true;
    return false;
}

// Metres to the first wall along a ray starting inside the box.
float glass_box_exit(float3 origin, float3 direction, float3 low, float3 high) {
    return max(box_interval(origin - 0.5 * (low + high), direction, 0.5 * (high - low)).y, 0.0);
}

Ray_Gap solid_gap(Solid_Cuts cuts, float3 origin, float3 direction, float start, float end) {
    Ray_Gap gap = (Ray_Gap)0;
    for (uint i = 0u; i < cuts.count; i++) {
        float3 p = transform_point(cuts.boxes[i], origin);
        float3 d = transform_vector(cuts.boxes[i], direction);
        gap_add(gap, box_interval(p, d, float3(0.5)), start, end);
    }
    return gap;
}
#endif
