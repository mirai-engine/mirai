#include "native.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

// One link of a chain of dispatches for the tests of the hazard tracker: each
// invocation reads what the last invocations of the dispatch before wrote,
// after work that keeps its group long on the GPU, so a missing barrier reads
// the input before it is written.
struct Params { uint count; uint rounds; uint pad0; uint pad1; };
[[vk::binding(0, 0)]] ConstantBuffer<Params> params : register(b0, space0);
[[vk::binding(1, 0)]] StructuredBuffer<uint> input_data : register(t1, space0);
[[vk::binding(2, 0)]] RWStructuredBuffer<uint> output_data : register(u2, space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID) {
    uint i = dispatch_id.x;
    if (i >= params.count) return;
    // A xorshift never reaches 0 from a value other than 0.
    uint x = i | 1u;
    for (uint r = 0; r < params.rounds; r++) {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
    }
    output_data[i] = input_data[params.count - 1u - i] + (x != 0u ? 1u : 0u);
}
