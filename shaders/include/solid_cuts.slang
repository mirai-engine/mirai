#ifndef MIRAI_SOLID_CUTS
#define MIRAI_SOLID_CUTS
#include "shape_interval.slang"

// Whether a dry room holds a point.
bool place_holds(Media_Place room, float3 p) { return p.y >= room.room.y && boxed_holds(room.room.x, room.to_box, p); }

// render.Solid_Cuts: the dry rooms cut out of a solid of glass.
struct Solid_Cuts {
    uint count; uint pad0; uint pad1; uint pad2;
    Media_Place cuts[MEDIA_CUTS];
};

// Metres to the first wall along a ray starting inside the box.
float glass_box_exit(float3 origin, float3 direction, float3 low, float3 high) {
    return max(box_interval(origin - 0.5 * (low + high), direction, 0.5 * (high - low)).y, 0.0);
}

bool solid_cut_contains(Solid_Cuts cuts, float3 p) {
    [loop]
    for (uint i = 0u; i < cuts.count; i++) if (place_holds(cuts.cuts[i], p)) return true;
    return false;
}

Ray_Gap solid_gap(Solid_Cuts cuts, float3 origin, float3 direction, float start, float end) {
    Ray_Gap gap = (Ray_Gap)0;
    [loop]
    for (uint i = 0u; i < cuts.count; i++) {
        float4 room = cuts.cuts[i].room;
        float2 span = boxed_interval(room.x, cuts.cuts[i].to_box, origin, direction);
        gap_add(gap, interval_above(span, room.y, origin.y, direction.y), start, end);
    }
    return gap;
}
#endif
