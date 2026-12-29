//! variant bc5 BC_ENCODE_5
//! variant bc6h BC_ENCODE_6H
//! variant bc7 BC_ENCODE_7
#define BC_COOK_RDO
#include "bcn_blocks.slang"
#include "bcn_rdo.slang"

[shader("compute")]
[numthreads(BC_COOK_GROUP, BC_COOK_GROUP, 1)]
void main(uint3 id : SV_DispatchThreadID, uint lane : SV_GroupIndex) {
    uint2 blocks = (uint2(params.width, params.height) + 3) / 4;
    bool valid = all(id.xy < blocks);
    uint index = id.y * blocks.x + id.x;
    Fit seed = {};
    float4 mean = 0;
    if (valid) {
        seed = fits[index];
        load_block(id.xy);
        for (uint i = 0; i < 16; ++i) mean += pixels[i];
#ifdef BC_ENCODE_5
        mean.zw = 0;
#elif !defined(BC_ENCODE_7)
        mean.w = 0;
#endif
    }
    tile[lane] = seed;
    centers[lane] = valid ? mean / 16 : -1000;
#ifdef BC_ENCODE_7
    GroupMemoryBarrierWithGroupSync();
    cluster_solid(seed, lane);
    GroupMemoryBarrierWithGroupSync();
    tile[lane] = seed;
#endif
    keep[lane] = 0;
    uint4 own = valid ? signature(seed) : uint4(0xffffffffu);
    signatures[lane] = own;
    GroupMemoryBarrierWithGroupSync();

    // One deterministic representative per field value. Its frequency
    // biases the shortlist toward cheap repeats without dictating the fit.
    uint3 count = 0;
    uint3 first = lane;
    for (uint j = 0; j < TILE_LANES; ++j) {
        uint4 k = signatures[j];
        bool3 match = (own.xyz == k.xyz) & bool3(own.w == k.w);
        count += uint3(match);
        first = select(match, min(first, j), first);
    }
    popularity[lane] = select(first == lane, count, uint3(0));
    GroupMemoryBarrierWithGroupSync();

    // A referenced source emits its seed even if that lane would itself
    // have preferred to borrow. Cycles and chains cannot erase a match.
    Choice chosen = {};
    if (valid) {
#ifdef BC_ENCODE_7
        if (solid_color(seed)) {
            chosen.fit = seed;
            chosen.owners = NONE;
        } else
#endif
        chosen = optimize_tile(lane, seed, rate_price(seed), first);
        for (uint j = 0; j < 3; ++j) {
            uint owner = chosen.owners[j];
            if (owner != NONE) InterlockedOr(keep[owner], 1u);
        }
    }
    GroupMemoryBarrierWithGroupSync();
    if (valid) store_block(index, keep[lane] != 0 ? seed : chosen.fit);
}
