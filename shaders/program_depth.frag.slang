#include "native.slang"
// The class of each pixel of the visibility target, as the depth its resolve
// draws at (resolve_depth): the program that resolves it and which of its
// resolves does (RESOLVE_*), by what its copy has. A class with a pixel leaves the draw of its resolve, over the view (resolve.vert).
#include "visibility.slang"

// classes: how many. detailed: the depth is that of the raster of the view, and programs take their detail. rich: of every pixel, RESOLVE_RICH.
struct Params_Block { uint classes; uint detailed; uint rich; uint pad0; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
// Of each class, four words: vertices, instances, first vertex, first instance.
[[vk::binding(SLOT_PASS0, 0)]] RWStructuredBuffer<uint> class_draws : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
// The detail of each Surface program by its id, metres; 0: none (render.program_details).
[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<float> program_details : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float> depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);

[shader("fragment")]
float main(float4 pixel : SV_Position) : SV_Depth {
    int2 at = int2(pixel.xy);
    uint2 id = visibility.Load(int3(at, 0));
    if (id.x == 0u) discard;
    Copy c = copies[id.x - 1u];
    uint program = materials[c.material].shared.program_id;
    float detail = params.detailed != 0u && program != 0u ? program_details[program] : 0.0;
    if (detail > 0.0) program = pixel_program(program, detail, uint2(at), pixel_span(pixel.xy, depth.Load(int3(at, 0))));
    uint shown = program * RESOLVE_CLASSES + (params.rich != 0u || copy_rich(c) ? RESOLVE_RICH : copy_swayed(c) ? RESOLVE_SWAYED : RESOLVE_PLAIN);
    if (shown < params.classes && class_draws[shown * 4u] == 0u) {
        class_draws[shown * 4u + 1u] = 1u;
        class_draws[shown * 4u + 3u] = shown;
        class_draws[shown * 4u] = 3u;
    }
    return resolve_depth(shown);
}
