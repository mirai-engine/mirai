// A vertex hook can tighten its declared bound at an instance's pivot for
// this view. A Surface vertex program can also move the point the hook
// receives, so keep the combined bound for those batches.
#ifndef MIRAI_BATCH_CULL_SLANG
#define MIRAI_BATCH_CULL_SLANG
#include <extension_vertex.slang>

float batch_cull_reach(Instance row, Instance inst, float top, float full) {
#ifdef MIRAI_BATCH_REACH
    if (full > 0.0 && batch_programmed_reach(row) == 0.0) {
        float3 pivot = float3(inst.world[0].w, inst.world[1].w, inst.world[2].w);
        float reach = MIRAI_BATCH_REACH(pivot, batch_vertex(row), top, full);
        return reach >= 0.0 && reach < full ? reach : full;
    }
#endif
    return full;
}
#endif
