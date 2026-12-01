#include "native.slang"
// The vertices of what blends over the image of a view (render/blend.odin), of
// an entry each (entry.slang). clip: of a nested view, cut by its plane.
//! variant clip MIRAI_CLIP_PLANE=1
#define MIRAI_ENTRY_VERTEX
#include "entry.slang"

[shader("vertex")]
Gbuffer_Vertex main(uint vertex_id : SV_VulkanVertexID, uint instance_id : SV_VulkanInstanceID) {
    Entry e;
    return entry_vertex(vertex_id, instance_id, e);
}
