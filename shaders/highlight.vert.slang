#include "native.slang"
// The vertices of what the mask of the highlight draws (highlight.frag), of an
// entry each (entry.slang), without the jitter of the view.
#define MIRAI_ENTRY_VERTEX
#include "entry.slang"

[shader("vertex")]
Gbuffer_Vertex main(uint vertex_id : SV_VulkanVertexID, uint instance_id : SV_VulkanInstanceID) {
    Entry e;
    Gbuffer_Vertex output = entry_vertex(vertex_id, instance_id, e);
    output.out_clip = view_clip_unjittered(output.out_world);
    output.position = output.out_clip;
    return output;
}
