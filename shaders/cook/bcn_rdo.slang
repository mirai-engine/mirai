// Estimate the costs of the endpoint record and each independent selector
// stream. Structured rows and a constant stream need few literal bytes.
float selector_cost(uint2 stream, uint width) {
    uint4 row = uint4(stream.x, stream.x >> 16, stream.y, stream.y >> 16) & 65535u;
    if (all(row == row.x)) return row.x == (row.x & 15u) * 0x1111u ? 1 : 4 * width;
    uint4 diff = (row ^ (row >> 4)) & 4095u;
    if (!any(diff)) return 4 * width;
    uint4 equal = uint4((diff & 15u) == 0) + uint4((diff & 240u) == 0) + uint4((diff >> 8) == 0);
    return float(width) * (15 - 0.55 * float(equal.x + equal.y + equal.z + equal.w));
}

float3 literal_bits(Fit fit) {
#ifdef BC_ENCODE_7
    if (separate_alpha(fit)) {
        uint rgb = (fit.endpoints.x | fit.endpoints.y) & 0xffffffu;
        uint snapped = firstbitlow(rgb | 8);
        bool flat = ((fit.endpoints.x ^ fit.endpoints.y) & 0xffffffu) == 0;
        bool solid = all(fit.indices.xy == 0x11111111u) || (flat && !any(fit.indices.xy));
        bool opaque = (fit.endpoints.x & fit.endpoints.y) >= 0xff000000u;
        float ep = solid ? 12.0 : 37.0 - 4 * float(snapped);
        if (!opaque && any(fit.indices.zw)) ep += 10;
        return float3(ep + (fit.mode == 4 ? 7 : 0),
                      selector_cost(fit.indices.xy, 2),
                      selector_cost(fit.indices.zw, alpha_width(fit)));
    }
    return float3(fit.mode == 6 ? 42 : 66, selector_cost(fit.indices.xy, index_width(fit)), 0);
#elif defined(BC_ENCODE_6H)
    float rate = selector_cost(fit.indices.xy, index_width(fit));
    if (fit.mode >= 11) {
        uint2 q = fit.indices.xy;
        if (!any((q ^ (q >> 1)) & 0x77777777u)) rate = min(rate, 16);
        else if (!any((q ^ (q >> 2)) & 0x33333333u)) rate = min(rate, 32);
        else if (!any((q ^ (q >> 3)) & 0x11111111u)) rate = min(rate, 48);
    }
    return float3(fit.mode >= 11 ? 32 : 58, rate, 0);
#elif defined(BC_ENCODE_5)
    uint2 pair = ((fit.endpoints.x | fit.endpoints.y) >> uint2(0, 8)) & 255;
    uint2 snapped = firstbitlow(pair | 8);
    float endpoint = 28 - 2 * float(snapped.x + snapped.y);
    return float3(endpoint, selector_cost(fit.indices.xy, 3), selector_cost(fit.indices.zw, 3));
#else
    return float3(28, selector_cost(fit.indices.xy, 2), 0);
#endif
}

// Error units per estimated bit at lambda 1, calibrated on prepared levels.
// HDR is relative radiance error. Normal maps use squared chord length.
float rate_price(Fit fit) {
#ifdef BC_ENCODE_6H
    // A nearly exact HDR fit exposes quantization steps even at low contrast.
    float precision = lerp(1.0 / 32, 1, saturate(fit.distortion / 0.000010));
    return params.lambda * precision * lerp(0.00000016, 0.00000032, fit.activity);
#elif defined(BC_ENCODE_5)
    return params.lambda * lerp(0.045, 0.165, fit.activity);
#elif defined(BC_ENCODE_7)
    return params.lambda * lerp(0.094, 0.45, fit.activity);
#else
    return params.lambda * lerp(0.20, 0.56, fit.activity);
#endif
}

float total_bits(float3 bits) {
    return bits.x + bits.y + bits.z;
}

void consider(inout Fit best, inout float cost, Fit candidate, float price) {
    float goal = candidate.distortion + price * total_bits(literal_bits(candidate));
    if (goal <= cost) { cost = goal; best = candidate; }
}

#ifndef BC_COOK_RDO
#ifdef BC_ENCODE_7
// The first interpolant of a 7-bit pair can represent every byte, including
// the transition from 126 to 129 at the bit-replication boundary.
Fit constant_color(Fit fit, float3 mean) {
    uint3 value = uint3(floor(mean + 0.5));
    uint3 a = value >> 1;
    uint3 b = value - a - (a >> 6);
    fit.endpoints.x = (fit.endpoints.x & 0xff000000u) | pack_bytes(uint4(a, 0));
    fit.endpoints.y = (fit.endpoints.y & 0xff000000u) | pack_bytes(uint4(b, 0));
    fit.indices.xy = any(a != b) ? 0x11111111u : 0u;
    fit.distortion = measure(fit);
    return fit;
}
#endif

Fit seed_fit(Fit base_fit, float price) {
    Fit best = base_fit;
    float cost = best.distortion + price * total_bits(literal_bits(best));
#ifdef BC_ENCODE_7
    Fit compact = base_fit.mode == 5 ? base_fit : fit_mode(5, 0, 2);
    consider(best, cost, compact, price);
    float4 mean = 0;
    for (uint i = 0; i < 16; ++i) mean += pixels[i];
    mean *= 1.0 / 16;
    Fit exact = constant_color(compact, mean.xyz);
    if (any(compact.indices.zw)) {
        Fit flat = compact;
        uint opacity = uint(floor(mean.w + 0.5)) << 24;
        flat.endpoints.xy = (flat.endpoints.xy & 0xffffffu) | opacity;
        flat.indices.zw = 0;
        flat.distortion = measure(flat);
        consider(best, cost, flat, price);
        flat.endpoints.xy = (exact.endpoints.xy & 0xffffffu) | opacity;
        flat.indices.xy = exact.indices.xy;
        flat.distortion = measure(flat);
        consider(best, cost, flat, price);
    }
    consider(best, cost, exact, price);
    for (uint step = 2; step <= 4; step *= 2) {
        Fit snapped = compact;
        snap_endpoints(snapped, step);
        assign_indices(snapped, false);
        consider(best, cost, snapped, price);
    }
#elif defined(BC_ENCODE_5)
    // Both selector streams are already constant. Keep the exact pair
    // unless a real neighbor can supply a cheaper record.
    if (!any(base_fit.indices)) return base_fit;
    float2 mean = 0;
    for (uint i = 0; i < 16; ++i) mean += pixels[i].xy;
    for (uint step = 2; step <= 8; step *= 2) {
        Fit snapped = base_fit;
        snap_endpoints(snapped, step);
        consider(best, cost, snapped, price);
    }
    for (uint c = 0; c < 2; ++c) {
        Fit flat = best;
        uint level = uint(floor(mean[c] / 16 + 0.5));
        uint shift = c * 8;
        flat.endpoints.xy = (flat.endpoints.xy & ~(255u << shift)) | (level << shift);
        if (c == 0) flat.indices.xy = 0;
        else flat.indices.zw = 0;
        flat.distortion = measure(flat);
        consider(best, cost, flat, price);
    }
#elif defined(BC_ENCODE_6H)
    // Replicate 1-, 2- or 3-bit levels into nibbles. Refitting measures
    // the quantized endpoints against these exact surviving selectors.
    if (base_fit.mode >= 11) {
        for (uint bits = 1; bits < 4; ++bits) {
            Fit trial = base_fit;
            uint2 q = base_fit.indices.xy;
            if (bits == 1) q = ((q >> 3) & 0x11111111u) * 15;
            if (bits == 2) q = ((q >> 2) & 0x33333333u) * 5;
            if (bits == 3) q = (q & 0xeeeeeeeeu) | ((q >> 3) & 0x11111111u);
            trial.indices.xy = q;
            refit_indices(trial);
            consider(best, cost, trial, price);
        }
    }
#else
    for (uint pair = 1; pair <= 4; pair *= 4) {
        Fit grouped = base_fit;
        assign_indices(grouped, true, pair);
        refit_indices(grouped);
        consider(best, cost, grouped, price);
    }
#endif
    best.activity = base_fit.activity;
    return best;
}
#else

static const uint NONE = TILE_LANES;
groupshared Fit tile[TILE_LANES];
groupshared uint4 signatures[TILE_LANES];
groupshared uint3 popularity[TILE_LANES];
groupshared float4 centers[TILE_LANES];
groupshared uint keep[TILE_LANES];

#ifdef BC_ENCODE_7
// The local palette uses a soft count. A block can support several nearby
// colors. Frequencies model the cost of a flat color even if its nearest
// 8-bit representation occurs only once.
groupshared float4 solid[TILE_LANES];
groupshared float density[TILE_LANES];

bool solid_color(Fit f) {
    if (f.mode != 5 || any(f.indices.zw)) return false;
    if (((f.endpoints.x ^ f.endpoints.y) >> 24) != 0) return false;
    return all(f.indices.xy == 0x11111111u) ||
        (!any(f.indices.xy) && f.endpoints.x == f.endpoints.y);
}

float square_distance(float4 a, float4 b) {
    float4 d = a - b;
    return dot(d, d);
}

void cluster_solid(inout Fit seed, uint lane) {
    bool flat = solid_color(seed);
    float4 mean = centers[lane];
    float4 color = decoded_endpoints(seed, 0);
    if (flat && seed.indices.x != 0) {
        float4 b = decoded_endpoints(seed, 1);
        color = floor((43 * color + 21 * b + 32) / 64);
    }
    solid[lane] = flat ? color : -1000;
    float support = 0;
    if (flat) {
        for (uint j = 0; j < TILE_LANES; ++j) {
            float4 v = centers[j];
            float extra = square_distance(v, color) - square_distance(v, floor(v + 0.5));
            support += saturate(1 - extra);
        }
    }
    density[lane] = support;
    GroupMemoryBarrierWithGroupSync();

    // A local maximum survives even if a still busier color lies farther
    // away. Break ties by raster order so one real block anchors each peak.
    bool peak = flat;
    if (flat) {
        for (uint j = 0; j < TILE_LANES; ++j) {
            float other = density[j];
            bool higher = other > support || (other == support && j < lane);
            if (higher && square_distance(color, solid[j]) <= 1) peak = false;
        }
    }
    keep[lane] = uint(peak);
    GroupMemoryBarrierWithGroupSync();
    if (!flat || peak) return;

    float best = square_distance(mean, color);
    float price = max(params.lambda * 0.027, 0.2 * rate_price(seed));
    uint slot = lane;
    for (uint j = 0; j < TILE_LANES; ++j) {
        if (keep[j] == 0) continue;
        float credit = price * (1 + 0.15 * log2(max(density[j], 1)));
        float cost = square_distance(mean, solid[j]) - credit;
        if (cost < best) { best = cost; slot = j; }
    }
    Fit chosen = tile[slot];
    chosen.distortion = measure(chosen);
    if (chosen.distortion < INVALID_FIT) {
        chosen.activity = seed.activity;
        seed = chosen;
    }
}
#endif

uint layout_of(Fit f) {
#if !defined(BC_ENCODE_7) && !defined(BC_ENCODE_5) && !defined(BC_ENCODE_6H)
    return uint(f.endpoints.x > f.endpoints.y);
#else
    return f.mode * 64 + f.partition;
#endif
}

// Fingerprints only rank the search. Every candidate borrows the actual
// fields, and only its exact suppliers can receive a repeat credit.
uint key(uint2 v) {
    return (v.x * 0x9e3779b1u) ^ (v.y * 0x85ebca77u);
}

uint4 signature(Fit f) {
    uint a = key(f.endpoints.xy) ^ key(f.endpoints.zw) * 13u;
    return uint4(a, key(f.indices.xy), key(f.indices.zw), layout_of(f));
}

struct Choice {
    Fit fit;
    float score;
    uint3 owners;
};

void propose(inout Choice best, Fit trial, float price, uint3 from) {
    if (trial.distortion >= best.score) return;
    float3 bits = literal_bits(trial);
    float cost = 0;
    [unroll] for (uint j = 0; j < 3; ++j) {
        uint ref = from[j];
        if (ref == NONE) { cost += bits[j]; continue; }
        float overhead = max(9.0 - float(popularity[ref][j]), 3.0);
        if ((j > 0 && from.x == ref) || (j == 2 && from.y == ref)) overhead = 0;
        if (overhead >= bits[j]) from[j] = NONE;
        cost += min(bits[j], overhead);
    }
    float score = trial.distortion + price * cost;
    if (score < best.score) {
        best.fit = trial;
        best.score = score;
        best.owners = from;
    }
}

struct Pair {
    float2 distance;
    uint2 slot;
};

void shortlist(inout Pair pair, float d, uint slot) {
    if (d < pair.distance.x) {
        pair.distance.y = pair.distance.x;
        pair.slot.y = pair.slot.x;
        pair.distance.x = d;
        pair.slot.x = slot;
    } else if (d < pair.distance.y) {
        pair.distance.y = d;
        pair.slot.y = slot;
    }
}

float difference(uint2 a, uint2 b) {
    uint2 bits = countbits(a ^ b);
    return float(bits.x + bits.y);
}

Choice optimize_tile(uint lane, Fit seed, float price, uint3 first) {
    Pair ep = {float2(INVALID_FIT), uint2(NONE)};
    Pair idx = ep, aux = ep;
#ifdef BC_ENCODE_7
    Pair colors = ep;
#endif
    uint4 own = signatures[lane];
    float4 mean = centers[lane];
    for (uint j = 0; j < TILE_LANES; ++j) {
        uint4 k = signatures[j];
        if (j == lane || k.w == 0xffffffffu) continue;
        uint3 count = popularity[j];
        if (count.x > 0) {
            float4 d = mean - centers[j];
            float cost = dot(d, d) * (1.0 / min(float(count.x), 4.0));
            shortlist(ep, cost, j);
        }
        if (k.w != own.w) continue;
#ifdef BC_ENCODE_7
        if (count.x > 0 && k.x != own.x && seed.mode == 5) {
            float4 a = float4(unpack_bytes(seed.endpoints.x)) - unpack_bytes(tile[j].endpoints.x);
            float4 b = float4(unpack_bytes(seed.endpoints.y)) - unpack_bytes(tile[j].endpoints.y);
            shortlist(colors, (dot(a, a) + dot(b, b)) / min(float(count.x), 4.0), j);
        }
#endif
        if (count.y > 0 && k.y != own.y) {
            float d = difference(seed.indices.xy, tile[j].indices.xy);
            shortlist(idx, d - min(float(count.y), 10.0), j);
        }
#if defined(BC_ENCODE_5) || defined(BC_ENCODE_7)
        if (count.z > 0 && k.z != own.z) {
            float d = difference(seed.indices.zw, tile[j].indices.zw);
            shortlist(aux, d - min(float(count.z), 10.0), j);
        }
#endif
    }

    Choice best = {seed, seed.distortion + price * total_bits(literal_bits(seed)), uint3(NONE)};
    if (first.x == lane || any(tile[first.x].endpoints != seed.endpoints)) first.x = NONE;
    if (first.y == lane || any(tile[first.y].indices.xy != seed.indices.xy)) first.y = NONE;
    if (first.z == lane || any(tile[first.z].indices.zw != seed.indices.zw)) first.z = NONE;
    propose(best, seed, price, first);
    for (uint i = 0; i < 2; ++i) {
        uint e = ep.slot[i];
#ifdef BC_ENCODE_7
        if (i == 1 && colors.slot.x != NONE) e = colors.slot.x;
#endif
        if (e != NONE) {
            Fit ref = tile[e];
            ref.distortion = measure(ref);
            propose(best, ref, price, uint3(e));
            if (any(ref.endpoints != seed.endpoints)) {
                Fit fixed = ref;
                assign_indices(fixed, true);
                uint3 owners = uint3(e, NONE, NONE);
                if (signatures[e].w == own.w) {
                    if (all(fixed.indices.xy == seed.indices.xy)) owners.y = first.y;
                    if (all(fixed.indices.zw == seed.indices.zw)) owners.z = first.z;
                }
                propose(best, fixed, price, owners);
            }
        }
        uint s = idx.slot[i];
        if (s == NONE) continue;
        Fit trial = seed;
        trial.indices.xy = tile[s].indices.xy;
        refit_indices(trial);
        propose(best, trial, price, uint3(NONE, s, NONE));
        if (e != NONE && signatures[e].w == own.w) {
            trial.endpoints = tile[e].endpoints;
            trial.distortion = measure(trial);
            propose(best, trial, price, uint3(e, s, NONE));
        }
    }
#if defined(BC_ENCODE_5) || defined(BC_ENCODE_7)
    uint second = aux.slot.x;
    if (second != NONE) {
        Fit trial = seed;
        trial.indices.zw = tile[second].indices.zw;
        refit_indices(trial);
        propose(best, trial, price, uint3(NONE, NONE, second));
        if (idx.slot.x != NONE) {
            trial.indices.xy = tile[idx.slot.x].indices.xy;
            refit_indices(trial);
            propose(best, trial, price, uint3(NONE, idx.slot.x, second));
        }
    }
#endif
    return best;
}
#endif
