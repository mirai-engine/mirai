#include "native.slang"
#include "common.slang"
// What is behind a panel of the UI, blurred, in the corner of a texture a
// quarter of the surface wide and high (render/ui.odin): first the average of
// each box of 2 * taps pixels a side (sigma 0), then a gaussian along each axis.
struct Params_Block {
    float2 texel; // of source, 1 / its size
    float2 axis;  // of the gaussian
    float2 last;  // the uv of the last texel of source that holds something
    float sigma;  // in texels; 0: the average
    uint taps;    // of the average, along each axis
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_LINEAR_SAMPLER, 0)]] SamplerState linear_sampler : register(MIRAI_REGISTER(s, SLOT_LINEAR_SAMPLER), space0);
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> source : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
struct Stage_Input { float4 pixel : SV_Position; };
struct Stage_Output { [[vk::location(0)]] float4 out_color : SV_Target0; };
float4 tap(float2 at) { return source.SampleLevel(linear_sampler, min(at * params.texel, params.last), 0.0); }
[shader("fragment")]
Stage_Output main(Stage_Input input) {
    Stage_Output output;
    float4 sum = float4(0.0);
    if (params.sigma <= 0.0) {
        // Between four texels a tap is their average.
        float2 corner = floor(input.pixel.xy) * float(2u * params.taps) + 1.0;
        [loop] for (uint y = 0u; y < params.taps; ++y)
            [loop] for (uint x = 0u; x < params.taps; ++x) sum += tap(corner + 2.0 * float2(x, y));
        output.out_color = sum / float(params.taps * params.taps);
        return output;
    }
    // Two texels a tap, where their weights put it between them.
    float scale = -0.5 / (params.sigma * params.sigma);
    int reach = int(ceil(params.sigma * 3.0));
    float total = 1.0;
    sum = tap(input.pixel.xy);
    [loop] for (int i = 1; i <= reach; i += 2) {
        float a = exp(float(i * i) * scale), b = exp(float((i + 1) * (i + 1)) * scale);
        float2 offset = params.axis * (float(i) + b / (a + b));
        sum += (tap(input.pixel.xy + offset) + tap(input.pixel.xy - offset)) * (a + b);
        total += 2.0 * (a + b);
    }
    output.out_color = sum / total;
    return output;
}
