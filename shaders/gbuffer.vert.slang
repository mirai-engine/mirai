#include "native.slang"
// highlight: the mask of the editor's highlight, drawn without the jitter of the view.
//! constant highlight MIRAI_EDITOR_HIGHLIGHT
#include "gbuffer_draw.slang"
[shader("vertex")]
Gbuffer_Vertex main(uint vertex_id : SV_VulkanVertexID, uint instance_id : SV_VulkanInstanceID) {
    return gbuffer_draw_vertex(vertex_id, instance_id, MIRAI_EDITOR_HIGHLIGHT);
}
