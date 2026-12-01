#include "native.slang"
// The view, at the depth of the class its first instance names, which
// program_depth.frag gave the pixels of it.
#include "visibility.slang"

[shader("vertex")]
float4 main(uint vertex_id : SV_VulkanVertexID, uint instance_id : SV_VulkanInstanceID) : SV_Position {
    float2 uv = float2((vertex_id << 1) & 2, vertex_id & 2);
    return float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, resolve_depth(instance_id), 1.0);
}
