#include "native.slang"
// The vertices of the decals (decal.frag), of an entry each (entry.slang). The
// surfaces under a decal were drawn at their own detail and their own
// triangles: its clip depth comes nearer the eye by DECAL_SLACK pixels of
// footprint, more as it turns away from the eye, and the place its fragment
// evaluates stays where it is.
#define MIRAI_ENTRY_VERTEX
#include "entry.slang"

#define DECAL_SLACK 2.0
// The facing below which the slack grows no more.
#define DECAL_GRAZING 0.125

struct Decal_Vertex {
    Gbuffer_Vertex vertex;
    [[vk::location(15)]] nointerpolation uint2 out_base : TEXCOORD15; // the row its instance shows there, and ENTRY_*
};

[shader("vertex")]
Decal_Vertex main(uint vertex_id : SV_VulkanVertexID, uint instance_id : SV_VulkanInstanceID) {
    Decal_Vertex output;
    Entry e;
    output.vertex = entry_vertex(vertex_id, instance_id, e);
    output.out_base = uint2(e.base, e.flags);
    float3 eye = frame.camera_position.xyz;
    float3 offset = output.vertex.out_world - eye;
    float distance = length(offset);
    float depth = dot(offset, frame.camera_forward.xyz);
    float facing = abs(dot(normalize(output.vertex.out_normal), offset / max(distance, 1e-20)));
    float slack = DECAL_SLACK * (frame.footprint.x + frame.footprint.y * max(depth, 0.0)) / max(facing, DECAL_GRAZING);
    output.vertex.position = view_clip(eye + offset * max(1.0 - slack / max(distance, 1e-20), 0.5));
    return output;
}
