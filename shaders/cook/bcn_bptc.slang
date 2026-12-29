uint index_width(Fit fit) {
#ifdef BC_ENCODE_6H
    return fit.mode >= 11 ? 4 : 3;
#else
    return fit.mode == 6 ? 4 : (fit.mode == 1 ? 3 : 2);
#endif
}

uint partition_of(Fit fit) {
#ifdef BC_ENCODE_6H
    return fit.mode >= 11 ? 0 : partitions[fit.partition];
#else
    return (fit.mode == 1 || fit.mode == 3 || fit.mode == 7) ? partitions[fit.partition] : 0;
#endif
}

#ifdef BC_ENCODE_7
bool separate_alpha(Fit fit) { return fit.mode == 5 || fit.mode == 4; }
#else
bool separate_alpha(Fit fit) { return false; }
#endif

uint alpha_width(Fit fit) { return fit.mode == 4 ? 3 : 2; }

#ifdef BC_ENCODE_6H
uint hdr_precision(uint mode) {
    if (mode == 2) return 7;
    if (mode == 10) return 6;
    if (mode == 12) return 11;
    if (mode == 13) return 12;
    if (mode == 14) return 16;
    return 10;
}

uint hdr_delta_width(uint mode) {
    if (mode == 1) return 5;
    if (mode == 2) return 6;
    if (mode == 12) return 9;
    if (mode == 13) return 8;
    if (mode == 14) return 4;
    return 0;
}

uint3 unpack_hdr(uint ep) {
    return (ep >> uint3(0, 10, 20)) & 1023;
}

uint pack_hdr(uint3 ep) {
    return ep.x | (ep.y << 10) | (ep.z << 20);
}

uint3 hdr_endpoint(Fit fit, uint at) {
    if (fit.mode >= 11) return (fit.endpoints.xyz >> (16 * at)) & 65535;
    return unpack_hdr(fit.endpoints[at]);
}

uint3 unquant_hdr(uint3 q, uint precision) {
    if (precision == 16) return q;
    uint3 value = ((q << 16) + 32768) >> precision;
    uint top = (1u << precision) - 1;
    return uint3(q.x == 0 ? 0 : (q.x == top ? 65535 : value.x),
                 q.y == 0 ? 0 : (q.y == top ? 65535 : value.y),
                 q.z == 0 ? 0 : (q.z == top ? 65535 : value.z));
}

uint3 quant_hdr(float3 v, uint precision) {
    uint top = (1u << precision) - 1;
    if (precision == 16) return uint3(floor(v * (65535.0 / 255.0) + 0.5));
    float3 levels = clamp(v * (float(top + 1) / 255) - 0.5, 0, float(top));
    return uint3(floor(levels + 0.5));
}

bool legal_endpoints(Fit fit) {
    uint delta_width = hdr_delta_width(fit.mode);
    if (delta_width == 0) return true;
    uint range = 1u << hdr_precision(fit.mode);
    uint half_range = 1u << (delta_width - 1);
    uint3 origin = hdr_endpoint(fit, 0);
    for (uint e = 1; e < (fit.mode >= 11 ? 2u : 4u); ++e) {
        uint3 delta = (hdr_endpoint(fit, e) - origin) & (range - 1);
        if (any((delta >= half_range) & (delta < range - half_range))) return false;
    }
    return true;
}

void set_endpoints(inout Fit fit, uint at, Line line, uint parity) {
    uint precision = hdr_precision(fit.mode);
    uint3 a = quant_hdr(line.a.xyz, precision);
    uint3 b = quant_hdr(line.b.xyz, precision);
    if (fit.mode >= 11) fit.endpoints.xyz = a | (b << 16);
    else {
        fit.endpoints[at] = pack_hdr(a);
        fit.endpoints[at + 1] = pack_hdr(b);
    }
}

#else
float4 decoded_endpoints(Fit fit, uint at) {
    uint4 ep = unpack_bytes(fit.endpoints[at]);
    if (fit.mode == 1) ep = (ep << 1) | (ep >> 6);
    if (fit.mode == 4) {
        ep.xyz = (ep.xyz << 3) | (ep.xyz >> 2);
        ep.w = (ep.w << 2) | (ep.w >> 4);
    }
    if (fit.mode == 5) ep.xyz = (ep.xyz << 1) | (ep.xyz >> 6);
    if (fit.mode == 7) ep = (ep << 2) | (ep >> 4);
    if (fit.mode == 1 || fit.mode == 3) ep.w = 255;
    return float4(ep);
}

bool legal_endpoints(Fit fit) { return true; }

bool alpha_kept(float source_alpha, float decoded_alpha) {
    if ((source_alpha == 0 || source_alpha == 255) && source_alpha != decoded_alpha) {
        return false;
    }
    return cutoff_byte == 0 || (source_alpha >= cutoff_byte) == (decoded_alpha >= cutoff_byte);
}

uint4 quant_with_parity(float4 value, uint parity, uint bits) {
    float scale = float((1u << bits) - 1) / 255;
    return 2 * uint4(clamp(floor((value * scale - parity) * 0.5 + 0.5),
                                   0, float((1u << (bits - 1)) - 1))) + parity;
}

uint4 quant_partition(float4 v, uint mode) {
    uint bits = mode == 7 ? 6 : 8;
    uint4 a = quant_with_parity(v, 0, bits), b = quant_with_parity(v, 1, bits);
    if (mode == 7 && (v.w == 0 || v.w == 255)) return v.w == 0 ? a : b;
    float4 da = float4(mode == 7 ? (a << 2) | (a >> 4) : a) - v;
    float4 db = float4(mode == 7 ? (b << 2) | (b >> 4) : b) - v;
    if (mode == 3) { da.w = 0; db.w = 0; }
    return dot(da, da) < dot(db, db) ? a : b;
}

void set_endpoints(inout Fit fit, uint at, Line line, uint parity) {
    uint4 a, b;
    switch (fit.mode) {
    case 1: {
        uint4 a0 = quant_with_parity(line.a, 0, 7), b0 = quant_with_parity(line.b, 0, 7);
        uint4 a1 = quant_with_parity(line.a, 1, 7), b1 = quant_with_parity(line.b, 1, 7);
        float3 d0a = float3((a0.xyz << 1) | (a0.xyz >> 6)) - line.a.xyz;
        float3 d0b = float3((b0.xyz << 1) | (b0.xyz >> 6)) - line.b.xyz;
        float3 d1a = float3((a1.xyz << 1) | (a1.xyz >> 6)) - line.a.xyz;
        float3 d1b = float3((b1.xyz << 1) | (b1.xyz >> 6)) - line.b.xyz;
        bool odd = dot(d1a, d1a) + dot(d1b, d1b) < dot(d0a, d0a) + dot(d0b, d0b);
        a = odd ? a1 : a0;
        b = odd ? b1 : b0;
        break;
    }
    case 3: case 7:
        a = quant_partition(line.a, fit.mode);
        b = quant_partition(line.b, fit.mode);
        break;
    case 4: {
        float4 scale = float4(31, 31, 31, 63) / 255;
        a = uint4(floor(line.a * scale + 0.5));
        b = uint4(floor(line.b * scale + 0.5));
        break;
    }
    case 5:
        a = uint4(floor(line.a * float4(127.0 / 255, 127.0 / 255, 127.0 / 255, 1) + 0.5));
        b = uint4(floor(line.b * float4(127.0 / 255, 127.0 / 255, 127.0 / 255, 1) + 0.5));
        break;
    default:
        a = quant_with_parity(line.a, parity & 1, 8);
        b = quant_with_parity(line.b, parity >> 1, 8);
        break;
    }
    fit.endpoints[at] = pack_bytes(a);
    fit.endpoints[at + 1] = pack_bytes(b);
}
#endif

void reverse_subset(inout Fit fit, uint partition, uint subset, uint width, bool alpha) {
#ifdef BC_ENCODE_6H
    if (fit.mode >= 11) {
        uint3 pair = fit.endpoints.xyz;
        fit.endpoints.xyz = (pair >> 16) | (pair << 16);
    } else
#endif
    {
        uint a = fit.endpoints[subset * 2];
        uint b = fit.endpoints[subset * 2 + 1];
        uint mask = !separate_alpha(fit) ? 0xffffffffu :
            (alpha ? 0xff000000u : 0x00ffffffu);
        fit.endpoints[subset * 2] = (a & ~mask) | (b & mask);
        fit.endpoints[subset * 2 + 1] = (b & ~mask) | (a & mask);
    }
    for (uint i = 0; i < 16; ++i) {
        if (subset_of(partition, i) == subset) {
            set_index(fit, i, (1u << width) - 1 - index_at(fit, i, uint(alpha)), uint(alpha));
        }
    }
}

// Project onto the fitted segment, then compare adjacent *decoded* texels.
// Only a shared color/alpha selector with constrained alpha needs a wider search.
float evaluate(inout Fit fit, bool assign, bool fixed_endpoints) {
    uint partition = partition_of(fit), width = index_width(fit);
    uint count = 1u << width;
    float total = 0;
    bool separate = separate_alpha(fit);
    for (uint subset = 0; subset < (partition == 0 ? 1u : 2u); ++subset) {
        uint base = 2 * subset;
#ifdef BC_ENCODE_6H
        uint precision = hdr_precision(fit.mode);
        uint3 a = unquant_hdr(hdr_endpoint(fit, base), precision);
        uint3 b = unquant_hdr(hdr_endpoint(fit, base + 1), precision);
        float4 start = float4(float3((a * 31) >> 6) * (255.0 / 31743.0), 255);
        float4 end = float4(float3((b * 31) >> 6) * (255.0 / 31743.0), 255);
#else
        float4 start = decoded_endpoints(fit, base);
        float4 end = decoded_endpoints(fit, base + 1);
        uint4 a = uint4(start), b = uint4(end);
#endif
        float4 dir = end - start;
        if (separate) dir.w = 0;
        float4 projection = dir * channel_weights();
        projection *= float(count - 1) / max(dot(dir, projection), 1e-12);
        for (uint i = 0; i < 16; ++i) {
            if (partition != 0 && subset_of(partition, i) != subset) continue;
            float4 v = pixels[i];
            uint first = index_at(fit, i);
            uint limit = first + 1;
            if (assign) {
                uint last = ((fixed_endpoints && anchor_of(partition, i)) ? count / 2 : count) - 1;
                float projected = dot(v - start, projection);
                first = uint(clamp(floor(projected), 0.0, float(last)));
                limit = min(first + 2, last + 1);
#ifdef BC_ENCODE_7
                if (!separate && a.w != b.w) {
                    first = 0;
                    limit = last + 1;
                }
#endif
            }
            float error = INVALID_FIT;
            uint best = first;
            for (uint j = first; j < limit; ++j) {
                uint w = weight(width, j);
                uint3 rgb = ((64 - w) * a.xyz + w * b.xyz + 32) >> 6;
#ifdef BC_ENCODE_6H
                uint3 bits = (rgb * 31) >> 6;
                float3 decoded = float3(half_value(bits.x), half_value(bits.y), half_value(bits.z));
                float3 d = hdr_source[i].xyz - decoded;
                float e = dot(d, d) * hdr_source[i].w;
#else
                float alpha = separate ? v.w : float(((64 - w) * a.w + w * b.w + 32) >> 6);
                if (!alpha_kept(v.w, alpha)) continue;
                float e = color_error(v, float4(float3(rgb), alpha));
#endif
                if (e < error) { error = e; best = j; }
            }
            if (assign) set_index(fit, i, best);
            total += error;
#ifdef BC_ENCODE_7
            if (separate) {
                uint alpha_first = assign ? 0u : index_at(fit, i, 1);
                uint levels = 1u << alpha_width(fit);
                uint alpha_end = assign ? (fixed_endpoints && i == 0 ? levels / 2 : levels) :
                    alpha_first + 1;
                float closest = INVALID_FIT;
                uint index = 0;
                for (uint j = alpha_first; j < alpha_end; ++j) {
                    uint w = weight(alpha_width(fit), j);
                    float value = float(((64 - w) * a.w + w * b.w + 32) >> 6);
                    if (!alpha_kept(v.w, value)) continue;
                    float d = value - v.w;
                    if (d * d < closest) { closest = d * d; index = j; }
                }
                if (assign) set_index(fit, i, index, 1);
                total += closest;
            }
#endif
        }
    }
    return total;
}

void assign_indices(inout Fit fit, bool fixed_endpoints) {
    uint partition = partition_of(fit), width = index_width(fit);
    uint count = 1u << width;
    fit.distortion = evaluate(fit, true, fixed_endpoints);
    if (fixed_endpoints) return;
    if (index_at(fit, 0) >= count / 2) reverse_subset(fit, partition, 0, width, false);
    if (partition != 0 && index_at(fit, partition >> 16) >= count / 2) {
        reverse_subset(fit, partition, 1, width, false);
    }
    if (separate_alpha(fit) && index_at(fit, 0, 1) >= (1u << (alpha_width(fit) - 1))) {
        reverse_subset(fit, partition, 0, alpha_width(fit), true);
    }
    if (!legal_endpoints(fit)) fit.distortion = INVALID_FIT;
}

float measure(Fit fit) {
    if (!legal_endpoints(fit)) return INVALID_FIT;
    return evaluate(fit, false, true);
}

#ifdef BC_ENCODE_6H
// Interpolation is linear in half codes. Weight each channel's normal
// equations by the local squared slope into radiance and by the reciprocal
// source energy. Quantized candidates are scored in linear light above.
Line refine_line(Fit fit, uint partition, uint subset) {
    float3 aa = 0, ab = 0, bb = 0, av = 0, bv = 0;
    uint width = index_width(fit);
    for (uint i = 0; i < 16; ++i) {
        if (subset_of(partition, i) != subset) continue;
        float3 slope = max(asfloat(asuint(hdr_source[i].xyz) & 0x7f800000u), 0.00006103515625);
        float3 weight3 = slope * slope * hdr_source[i].w;
        float t = float(weight(width, index_at(fit, i))) / 64;
        float3 wa = (1 - t) * weight3, wb = t * weight3;
        aa += wa * (1 - t);
        ab += wa * t;
        bb += wb * t;
        av += wa * pixels[i].xyz;
        bv += wb * pixels[i].xyz;
    }
    float3 det = aa * bb - ab * ab;
    float3 center = (av + bv) / max(aa + 2 * ab + bb, 1e-30);
    float3 inv = rcp(max(det, 1e-30));
    bool3 singular = det <= 1e-5 * (aa + bb) * (aa + bb);
    float3 a = select(singular, center, (bb * av - ab * bv) * inv);
    float3 b = select(singular, center, (aa * bv - ab * av) * inv);
    Line line = {float4(clamp(a, 0, 255), 255), float4(clamp(b, 0, 255), 255)};
    return line;
}
#else
Line refine_line(Fit fit, uint partition, uint subset) {
    LeastSquares color = {}, alpha = {};
    uint width = index_width(fit);
    bool separate = separate_alpha(fit);
    for (uint i = 0; i < 16; ++i) {
        if (subset_of(partition, i) != subset) continue;
        add_sample(color, float(weight(width, index_at(fit, i))) / 64, pixels[i]);
        if (separate) {
            add_sample(alpha, float(weight(alpha_width(fit), index_at(fit, i, 1))) / 64,
                pixels[i].w);
        }
    }
    Line fallback = {decoded_endpoints(fit, subset * 2), decoded_endpoints(fit, subset * 2 + 1)};
    Line line = solve_line(color, fallback);
    if (separate) {
        Line limits = {fallback.a.w, fallback.b.w};
        Line opacity = solve_line(alpha, limits);
        line.a.w = opacity.a.w;
        line.b.w = opacity.b.w;
    }
    return line;
}

#endif

void refit_indices(inout Fit fit) {
    uint partition = partition_of(fit);
    Line first = refine_line(fit, partition, 0);
    Line second = first;
    if (partition != 0) second = refine_line(fit, partition, 1);
    uint parity = (fit.endpoints.x & 1) | ((fit.endpoints.y & 1) << 1);
    uint count = 1u << index_width(fit);
    if (index_at(fit, 0) >= count / 2 ||
        (partition != 0 && index_at(fit, partition >> 16) >= count / 2)) {
        fit.distortion = INVALID_FIT;
        return;
    }
    set_endpoints(fit, 0, first, parity);
    if (partition != 0) set_endpoints(fit, 2, second, 0);
    fit.distortion = measure(fit);
}

#ifdef BC_ENCODE_7
void snap_endpoints(inout Fit fit, uint step) {
    for (uint e = 0; e < 2; ++e) {
        uint4 ep = unpack_bytes(fit.endpoints[e]);
        uint3 rgb = min((ep.xyz + step / 2) / step * step, 127);
        fit.endpoints[e] = pack_bytes(uint4(rgb, ep.w));
    }
}

#endif

Fit fit_lines(uint mode, uint partition_id, uint rounds, Line a, Line b) {
    Fit best = {};
    best.mode = mode;
    best.partition = partition_id;
    best.distortion = INVALID_FIT;
    uint partition = partition_of(best);
#ifdef BC_ENCODE_7
    uint parities = mode == 6 ? 4 : 1;
#else
    uint parities = 1;
#endif
    for (uint round = 0; round < rounds; ++round) {
        float previous = best.distortion;
        for (uint parity = 0; parity < parities; ++parity) {
            Fit fit = best;
            set_endpoints(fit, 0, a, parity);
            if (partition != 0) set_endpoints(fit, 2, b, 0);
            assign_indices(fit, false);
            choose(best, fit);
        }
        if (best.distortion >= previous || round + 1 == rounds) break;
        a = refine_line(best, partition, 0);
        if (partition != 0) b = refine_line(best, partition, 1);
    }
    return best;
}

Fit fit_mode(uint mode, uint partition_id, uint rounds) {
    Fit spec = {};
    spec.mode = mode;
    spec.partition = partition_id;
    uint partition = partition_of(spec);
#ifdef BC_ENCODE_7
    float4 channels = float4(1, 1, 1, float(mode == 6 || mode == 7));
#else
    float4 channels = float4(1, 1, 1, 0);
#endif
    Line a = initial_line(partition, 0, channels), b = a;
    if (partition != 0) b = initial_line(partition, 1, channels);
    if (separate_alpha(spec)) {
        a.a.w = 255;
        a.b.w = 0;
        for (uint i = 0; i < 16; ++i) {
            a.a.w = min(a.a.w, pixels[i].w);
            a.b.w = max(a.b.w, pixels[i].w);
        }
    }
    return fit_lines(mode, partition_id, rounds, a, b);
}

// Rank splits by the sum of squared distances to their two subset means.
uint4 select_partitions(uint count, uint trials) {
    float4 errors = INVALID_FIT;
    uint4 best = 0;
    float4 total = 0;
    for (uint i = 0; i < 16; ++i) total += pixels[i];
    for (uint p = 0; p < count; ++p) {
        uint partition = partitions[p] & 65535;
        float4 sum = 0;
        float n = countbits(partition);
        for (uint i = 0; i < 16; ++i) if (subset_of(partition, i) != 0) sum += pixels[i];
        float4 rest = total - sum;
        float error = -dot(sum.xyz, sum.xyz) / n - dot(rest.xyz, rest.xyz) / (16 - n);
#ifdef BC_ENCODE_7
        error -= sum.w * sum.w / n + rest.w * rest.w / (16 - n);
#endif
        uint trial = p;
        for (uint j = 0; j < trials; ++j) {
            if (error < errors[j]) {
                float saved_error = errors[j]; uint saved = best[j];
                errors[j] = error; best[j] = trial;
                error = saved_error; trial = saved;
            }
        }
    }
    return best;
}

void write_indices(inout uint4 bits, inout uint at, Fit fit) {
    uint partition = partition_of(fit), width = index_width(fit);
    for (uint i = 0; i < 16; ++i) {
        put_bits(bits, at, index_at(fit, i), width - uint(anchor_of(partition, i)));
    }
    if (separate_alpha(fit)) {
        for (uint i = 0; i < 16; ++i) {
            put_bits(bits, at, index_at(fit, i, 1), alpha_width(fit) - uint(i == 0));
        }
    }
}

#ifdef BC_ENCODE_6H
static const uint spans1[BC_COOK_SPAN_COUNT_1] = BC_COOK_SPANS_1;
static const uint spans2[BC_COOK_SPAN_COUNT_2] = BC_COOK_SPANS_2;
static const uint spans10[BC_COOK_SPAN_COUNT_10] = BC_COOK_SPANS_10;

Fit encode_block() {
    uint rounds = 2;
    float3 lo = 255, hi = 0;
    for (uint i = 0; i < 16; ++i) {
        lo = min(lo, pixels[i].xyz);
        hi = max(hi, pixels[i].xyz);
    }
    float span = max(max(hi.x - lo.x, hi.y - lo.y), hi.z - lo.z);
    uint mode = span < 0.025 ? 14 : (span < 7 ? 13 : (span < 30 ? 12 : 11));
    Fit best = fit_mode(mode, 0, rounds);
    if (best.distortion < 0.00030) return best;
    if (mode >= 13 && best.distortion >= INVALID_FIT) choose(best, fit_mode(12, 0, rounds));
    if (best.distortion < 0.00030) return best;
    if (mode != 11) choose(best, fit_mode(11, 0, rounds));

    uint4 pick = select_partitions(32, 4);
    for (uint i = 0; i < 4; ++i) {
        if (best.distortion == 0 || (i >= 2 && best.distortion < 0.001)) break;
        uint partition = partitions[pick[i]];
        Line a = initial_line(partition, 0, float4(1, 1, 1, 0));
        Line b = initial_line(partition, 1, float4(1, 1, 1, 0));
        choose(best, fit_lines(10, pick[i], rounds, a, b));
        choose(best, fit_lines(2, pick[i], rounds, a, b));
        choose(best, fit_lines(1, pick[i], rounds, a, b));
    }
    return best;
}

void store_block(uint block, Fit fit) {
    uint4 bits = 0;
    uint at = 0;
    if (fit.mode >= 11) {
        put_bits(bits, at, 3 + 4 * (fit.mode - 11), 5);
        uint3 root = hdr_endpoint(fit, 0), end = hdr_endpoint(fit, 1);
        for (uint c = 0; c < 3; ++c) put_bits(bits, at, root[c] & 1023, 10);
        uint delta = hdr_delta_width(fit.mode);
        for (uint c = 0; c < 3; ++c) {
            if (delta == 0) put_bits(bits, at, end[c], 10);
            else {
                put_bits(bits, at, (end[c] - root[c]) & ((1u << delta) - 1), delta);
                put_bits(bits, at, reversebits(root[c] >> 10) >> (22 + delta), 10 - delta);
            }
        }
    } else {
        uint prefix = fit.mode == 10 ? 30 : fit.mode - 1;
        bits.x = prefix;
        uint delta = fit.mode == 1 ? 5 : 6;
        uint4 endpoints = fit.endpoints;
        if (fit.mode != 10) {
            uint3 root = hdr_endpoint(fit, 0);
            for (uint e = 1; e < 4; ++e) {
                endpoints[e] = pack_hdr((hdr_endpoint(fit, e) - root) & ((1u << delta) - 1));
            }
        }
        uint size = fit.mode == 1 ? BC_COOK_SPAN_COUNT_1 :
            (fit.mode == 2 ? BC_COOK_SPAN_COUNT_2 : BC_COOK_SPAN_COUNT_10);
        for (uint i = 0; i < size; ++i) {
            uint span = fit.mode == 1 ? spans1[i] : (fit.mode == 2 ? spans2[i] : spans10[i]);
            uint e = (span >> 2) & 3;
            uint c = span & 3;
            uint shift = (span >> 4) & 15;
            uint width = span >> 16;
            at = (span >> 8) & 255;
            put_bits(bits, at, (endpoints[e] >> (c * 10 + shift)) & ((1u << width) - 1), width);
        }
        at = 77;
        put_bits(bits, at, fit.partition, 5);
    }
    write_indices(bits, at, fit);
    output.Store4(block * 16, bits);
}

#else
Fit encode_block() {
    uint rounds = 3;
    Fit best = fit_mode(6, 0, rounds);
    if (best.distortion == 0) return best;
    bool opaque = true;
    for (uint i = 0; i < 16; ++i) opaque = opaque && pixels[i].w == 255;
    choose(best, fit_mode(5, 0, rounds));
    if (!opaque && best.distortion > 100) choose(best, fit_mode(4, 0, rounds));
    if (opaque || best.distortion > 128) {
        uint4 pick = select_partitions(64, 4);
        for (uint i = 0; i < 4; ++i) {
            choose(best, fit_mode(opaque ? 1 : 7, pick[i], rounds));
            if (opaque && best.distortion > 60) choose(best, fit_mode(3, pick[i], rounds));
        }
    }
    return best;
}

void store_block(uint block, Fit fit) {
    uint4 bits = 0;
    uint at = 0;
    put_bits(bits, at, 1u << fit.mode, fit.mode + 1);
    uint endpoints = partition_of(fit) != 0 ? 4 : 2;
    if (endpoints == 4) put_bits(bits, at, fit.partition, 6);
    if (separate_alpha(fit)) put_bits(bits, at, 0, 7 - fit.mode);
    uint components = fit.mode == 1 || fit.mode == 3 ? 3 : 4;
    for (uint c = 0; c < components; ++c) {
        uint width = fit.mode == 1 ? 6 : (fit.mode == 5 && c == 3 ? 8 : 7);
        if (fit.mode == 4) width = c == 3 ? 6 : 5;
        if (fit.mode == 7) width = 5;
        uint pbit = uint(!separate_alpha(fit));
        for (uint e = 0; e < endpoints; ++e) {
            put_bits(bits, at, ((fit.endpoints[e] >> (c * 8)) & 255) >> pbit, width);
        }
    }
    if (fit.mode == 1) {
        put_bits(bits, at, fit.endpoints[0] & 1, 1);
        put_bits(bits, at, fit.endpoints[2] & 1, 1);
    } else if (!separate_alpha(fit)) {
        for (uint e = 0; e < endpoints; ++e) put_bits(bits, at, fit.endpoints[e] & 1, 1);
    }
    write_indices(bits, at, fit);
    output.Store4(block * 16, bits);
}
#endif
