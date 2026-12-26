#include "native.slang"
// Each lane takes what the lanes beside and below it in its square of 2x2
// hold: with rhi.Features.compute_quads the lanes in a row four at a time, and
// without them each itself.
[[vk::binding(0, 0)]] RWStructuredBuffer<float> values : register(u0, space0);

[shader("compute")]
[numthreads(64, 1, 1)]
[DerivativeGroupLinear]
void main(uint lane : SV_GroupIndex) {
    float value = values[lane];
    // As in vis_shade: ddx_fine has Slang ask for linear groups.
    values[lane] = QuadReadAcrossX(value) + 256.0 * QuadReadAcrossY(value) + 0.0 * ddx_fine(value);
}
