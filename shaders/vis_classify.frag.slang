#include "native.slang"
// The depth of the Surface program of each pixel of the visibility target
// (visibility_program_depth; 0 for a material without one), as the cull
// listed it with its cluster: the resolve of each program draws where this
// depth is its own, so the pixels of the others are rejected before its
// fragments run. A pixel without a triangle keeps the depth the pass clears
// to, which no program has.
//
// A program with a detail (render.Program.detail) gives its pixels to the
// resolve of its row where a pixel spans more than twice that detail, and
// between once and twice it in the pattern of the fade (fade_pixel_left),
// which the TAA blends: what the program adds there is finer than a pixel.
//
// lean: of the rows, those whose materials hold a layer but unlit, as the
// instance shows them, take the depth of PROGRAM_ROWS_LAYERED, and the others
// keep that of no program, which a resolve without the code of the layers
// draws (vis_resolve.frag lean).
#include "visibility.slang"

// detailed: the depth is that of the raster of the view, and programs take their detail.
struct Params_Block { uint detailed; uint lean; uint pad1; uint pad2; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
// The visible clusters (cull_bins.comp).
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Visible_Cluster> visible : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<uint> visibility : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
// The detail of each Surface program by its id, metres; 0: none (render.program_details).
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<float> program_details : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
// The reversed depth the raster of the visibility target left.
[[vk::binding(SLOT_PASS3, 0)]] Texture2D<float> depth : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);

[shader("fragment")]
float main(float4 pixel : SV_Position) : SV_Depth {
    int2 at = int2(pixel.xy);
    uint id = visibility.Load(int3(at, 0));
    if (id == 0u) discard;
    Visible_Cluster entry = visible[visibility_entry(id)];
    uint program = entry.program;
    float detail = params.detailed != 0u && program != 0u ? program_details[program] : 0.0;
    if (detail > 0.0) {
        // The point of the pixel from the eye, which the matrices of the view take points from.
        float2 ndc = float2(pixel.x * frame.inv_resolution.x * 2.0 - 1.0, 1.0 - pixel.y * frame.inv_resolution.y * 2.0);
        float4 from_eye = mul(frame.inv_view_proj, float4(ndc, depth.Load(int3(at, 0)), 1.0));
        float distance = dot(frame.camera_forward.xyz, from_eye.xyz / from_eye.w);
        float span = frame.footprint.x + frame.footprint.y * distance;
        if (fade_pixel_left(uint2(at), saturate(span / detail - 1.0))) program = 0u;
    }
    if (program == 0u && params.lean != 0u) {
        Material m = material_row(entry.material, instance_material_values(entry.instance));
        if ((m.layers & ~MATERIAL_LAYER_UNLIT) != 0u) program = PROGRAM_ROWS_LAYERED;
    }
    return visibility_program_depth(program);
}
