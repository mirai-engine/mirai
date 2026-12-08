#include "native.slang"
#include "scene.slang"
#include "billboards.slang"
// The ribbons of the frame: one instance a segment between a point and the
// next of its ribbon, six corners. Across a point its width faces the eye,
// square to the line through the points before and after it, so the two
// segments that meet there share its corners; width, color and u go from one
// point to the next linearly.
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Ribbon_Point> points : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);

bool ribbon_last(Ribbon_Point p) { return (asuint(p.look.w) & BILLBOARD_RIBBON_END) != 0u; }

[shader("vertex")]
Billboard_Varyings main(uint vertex_id : SV_VulkanVertexID, uint instance_id : SV_VulkanInstanceID) {
    static const uint ends[6] = {0u, 0u, 1u, 0u, 1u, 1u};
    static const float sides[6] = {-1.0, 1.0, 1.0, -1.0, 1.0, -1.0};
    if (instance_id + 1u >= params.count || ribbon_last(points[instance_id])) return billboard_none();
    uint i = instance_id + ends[vertex_id];
    Ribbon_Point p = points[i];
    float3 here = billboard_place(p.position_width.xyz);
    float3 before = i > 0u && !ribbon_last(points[i - 1u]) ? billboard_place(points[i - 1u].position_width.xyz) : here;
    float3 after = !ribbon_last(p) && i + 1u < params.count ? billboard_place(points[i + 1u].position_width.xyz) : here;
    float3 side = cross(after - before, to_eye(here));
    // Along the eye, or of points in one place: across the view.
    side = dot(side, side) > 1e-12 ? normalize(side) : frame.view[0].xyz;
    float across = sides[vertex_id];
    float3 world = here + side * (across * p.position_width.w * 0.5);
    Billboard_Varyings o;
    o.position = view_clip(world);
    o.color = p.color;
    o.uv = float2(p.look.z, 0.5 - across * 0.5);
    o.world = world;
    o.emission_soft = p.look.xy;
    o.bits = asuint(p.look.w);
    return o;
}
