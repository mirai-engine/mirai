#include "native.slang"
// The rows of the local lights (light_lists.slang) that reach each cluster of
// the view: what lies at any depth, as a medium and what blends, takes its
// lights from them.
#include "light.slang"
#define LIGHT_LISTS_SLOT SLOT_LIGHT_LISTS
#define LIGHT_LISTS_WRITES
#include "light_lists.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

groupshared uint listed;
groupshared uint words[LIGHT_CLUSTER_LIGHTS / 2u];

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint lane : SV_GroupIndex) {
    if (lane == 0u) listed = 0u;
    if (lane < LIGHT_CLUSTER_LIGHTS / 2u) words[lane] = 0u;
    GroupMemoryBarrierWithGroupSync();
    uint3 c = uint3(group.x % LIGHT_CLUSTERS.x, group.x / LIGHT_CLUSTERS.x, group.y);
    float near = c.z == 0u ? 0.0 : light_cluster_depth(float(c.z)), far = light_cluster_depth(float(c.z) + 1.0);
    float3 low = float3(FLT_MAX), high = float3(-FLT_MAX);
    for (uint k = 0u; k < 4u; k++) {
        float2 uv = (float2(c.xy) + float2(float(k & 1u), float(k >> 1u))) / float2(LIGHT_CLUSTERS.xy);
        float3 ray = view_ray(uv), origin = view_origin(uv);
        float3 a = origin + ray * near, b = origin + ray * far;
        low = min(low, min(a, b));
        high = max(high, max(a, b));
    }
    uint rows = light_rows();
    if (rows > 0u && lights_meet(low, high)) {
        for (uint r = lane; r < rows; r += 64u) {
            if (!light_row_meets(r, low, high)) continue;
            uint at;
            InterlockedAdd(listed, 1u, at);
            if (at < LIGHT_CLUSTER_LIGHTS) InterlockedOr(words[at >> 1u], r << ((at & 1u) * 16u));
        }
    }
    GroupMemoryBarrierWithGroupSync();
    uint place = light_cluster_at((c.z * LIGHT_CLUSTERS.y + c.y) * LIGHT_CLUSTERS.x + c.x);
    if (lane < LIGHT_CLUSTER_LIGHTS / 2u) light_words[place + 1u + lane] = words[lane];
    if (lane == 0u) light_words[place] = min(listed, LIGHT_CLUSTER_LIGHTS);
}
