#include "native.slang"
// The fills and copies of buffers a list records between dispatches on
// Metal (rhi.words_shader_set): run as a dispatch, they keep the compute
// encoder open instead of ending it for a blit. Words from target: value
// in each, or the words of source from its own first.
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

struct Params { uint count; uint value; uint source; uint target; uint copy; uint stride; uint pad0; uint pad1; };
[[vk::binding(0, 0)]] ConstantBuffer<Params> params : register(b0, space0);
[[vk::binding(1, 0)]] StructuredBuffer<uint> source : register(t1, space0);
[[vk::binding(2, 0)]] RWStructuredBuffer<uint> target : register(u2, space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    for (uint i = id.x; i < params.count; i += params.stride) {
        target[params.target + i] = params.copy != 0u ? source[params.source + i] : params.value;
    }
}
