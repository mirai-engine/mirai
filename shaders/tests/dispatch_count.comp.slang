#include "native.slang"
#define MIRAI_GROUP_X 1
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

[[vk::binding(0, 0)]] RWStructuredBuffer<uint> arguments : register(u0, space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main() {
    InterlockedAdd(arguments[0], 1u);
}
