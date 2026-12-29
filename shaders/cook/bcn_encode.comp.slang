//! variant bc5 BC_ENCODE_5
//! variant bc6h BC_ENCODE_6H
//! variant bc7 BC_ENCODE_7
#include "bcn_blocks.slang"
#include "bcn_rdo.slang"

#ifdef BC_ENCODE_7
groupshared float roughness[TILE_LANES];

// Relative high-frequency energy. The five-point Laplacian has squared
// gain 20 on white noise. Averaging over the tile distinguishes widespread
// grain from an isolated edge, even at the same neighborhood variance.
float laplacian_fraction() {
    float4 sum = 0;
    float energy = 0;
    [unroll] for (uint i = 0; i < 16; ++i) {
        sum += pixels[i];
        energy += dot(pixels[i], pixels[i]);
    }
    float variance = (energy - dot(sum, sum) / 16) / 16;
    float high = 0;
    [unroll] for (uint j = 0; j < 4; ++j) {
        uint i = 5 + (j & 1) + 4 * (j >> 1);
        float4 d = 4 * pixels[i] - pixels[i - 1] - pixels[i + 1] - pixels[i - 4] - pixels[i + 4];
        high += dot(d, d);
    }
    return high / (80 * (1 + variance));
}
#endif

[shader("compute")]
[numthreads(BC_COOK_GROUP, BC_COOK_GROUP, 1)]
void main(uint3 id : SV_DispatchThreadID, uint lane : SV_GroupIndex) {
    uint2 blocks = (uint2(params.width, params.height) + 3) / 4;
    bool valid = all(id.xy < blocks);
    if (valid) load_block(id.xy);
#ifdef BC_ENCODE_7
    float grain = 0;
    if (params.lambda > 0) {
        roughness[lane] = valid ? laplacian_fraction() : 0;
        GroupMemoryBarrierWithGroupSync();
        for (uint j = 0; j < TILE_LANES; ++j) grain += roughness[j];
        uint2 count = min(BC_COOK_GROUP, blocks - (id.xy / BC_COOK_GROUP) * BC_COOK_GROUP);
        grain = smoothstep(0.13, 0.19, grain / float(count.x * count.y));
    }
#endif
    if (!valid) return;
    uint index = id.y * blocks.x + id.x;
    Fit fit = encode_block();
    if (params.lambda > 0) {
        fit.activity = activity_of_block(index, blocks.x);
#ifdef BC_ENCODE_7
        // A smooth edge masks much less error than grain at the same local variance.
        fit.activity = lerp(0.15 * fit.activity, lerp(0.65, 1.0, fit.activity), grain);
#endif
        fit = seed_fit(fit, rate_price(fit));
        fits[index] = fit;
    } else {
        store_block(index, fit);
    }
}
