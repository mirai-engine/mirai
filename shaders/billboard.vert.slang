#include "native.slang"
#include "scene.slang"
#include "billboards.slang"
// The quads of the frame: one instance a quad, six corners, turned to the
// view as each asks (render.Billboard_Facing: 0 Eye, 1 Axis, 2 Plane).
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Billboard> billboards : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);

[shader("vertex")]
Billboard_Varyings main(uint vertex_id : SV_VulkanVertexID, uint instance_id : SV_VulkanInstanceID) {
    static const float2 corners[6] = {float2(-1.0, -1.0), float2(1.0, -1.0), float2(1.0, 1.0), float2(-1.0, -1.0), float2(1.0, 1.0), float2(-1.0, 1.0)};
    if (instance_id >= params.count) return billboard_none();
    Billboard b = billboards[instance_id];
    float2 corner = corners[vertex_id];
    float3 center = billboard_place(b.center_width.xyz);
    float2 size = float2(b.center_width.w, b.axis_height.w);
    uint bits = asuint(b.look.w);
    uint facing = (bits >> BILLBOARD_FACING_SHIFT) & 3u;
    // The corner turned by its roll, in metres from the center.
    float s = sin(b.look.z), c = cos(b.look.z);
    float2 half_size = corner * size * 0.5;
    float2 turned = float2(c * half_size.x - s * half_size.y, s * half_size.x + c * half_size.y);
    float3 world;
    if (facing == 1u) {
        world = mirai_billboard_axial(center, b.axis_height.xyz, corner, size);
    } else if (facing == 2u) {
        float3 axis = b.axis_height.xyz;
        float3 normal = dot(axis, axis) > 1e-12 ? normalize(axis) : float3(0.0, 1.0, 0.0);
        float3 t, u;
        make_basis(normal, t, u);
        world = center + t * turned.x + u * turned.y;
    } else {
        world = mirai_billboard_screen(center, turned, float2(2.0));
    }
    Billboard_Varyings o;
    o.position = view_clip(world);
    o.color = b.color;
    // v grows down the texture: the top of the quad (corner y +1) shows its low v.
    o.uv = lerp(b.uv.xy, b.uv.zw, float2(corner.x * 0.5 + 0.5, 0.5 - corner.y * 0.5));
    o.world = world;
    o.emission_soft = b.look.xy;
    o.bits = bits;
    return o;
}
