#include "native.slang"
// Each value through a half: as it is, the code rounds it to the nearest
// half; widened, on a device that runs halves as float (rhi.Features.fp16),
// it keeps it.
[[vk::binding(0, 0)]] RWStructuredBuffer<float> values : register(u0, space0);

[shader("compute")]
[numthreads(64, 1, 1)]
void main(uint3 dispatch_id : SV_DispatchThreadID) {
    half value = half(values[dispatch_id.x]);
    values[dispatch_id.x] = float(value * half(0.25)) * 4.0;
}
