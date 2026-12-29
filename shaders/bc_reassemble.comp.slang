#include "native.slang"
#include "shared_constants.slang"

#define MIRAI_GROUP_X 32
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS0, 0)]] ByteAddressBuffer planes :
    register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] RWByteAddressBuffer blocks :
    register(MIRAI_REGISTER(u, SLOT_PASS1), space0);

uint read16(uint address) {
    return (planes.Load(address & ~3u) >> ((address & 2u) * 8u)) & 65535u;
}

uint read24(uint address) {
    uint2 pair = planes.Load2(address & ~3u);
    uint shift = (address & 3u) * 8u;
    return (shift == 0u ? pair.x : (pair.x >> shift) | (pair.y << (32u - shift))) & 0xffffffu;
}

uint2 read48(uint address) {
    uint2 pair = planes.Load2(address & ~3u);
    if ((address & 2u) != 0u) pair.x = (pair.x >> 16) | (pair.y << 16);
    pair.y = (pair.y >> ((address & 2u) * 8u)) & 65535u;
    return pair;
}

uint2 bc4(uint endpoint, uint indices, uint i) {
    uint2 bits = read48(indices + i * 6u);
    return uint2(read16(endpoint + i * 2u) | (bits.x << 16), (bits.x >> 16) | (bits.y << 16));
}

// Two anchor bits were inserted to restore a regular 3-bit grid. The
// selectors above the second anchor are already at their final wire bits.
static const uint partitions[64] = BC_COOK_PARTITIONS;

uint2 indices3(uint2 q, uint part) {
    uint end = 3u * (partitions[part] >> 16) + 3u;
    uint2 mask = uint2(end >= 32u ? ~0u : (1u << (end & 31u)) - 1u,
                       end > 32u ? (1u << (end & 31u)) - 1u : 0u);
    uint2 shifted = (q << 1) | uint2(0, q.x >> 31);
    uint2 value = (shifted & mask) | (q & ~mask);
    value.x = (value.x & ~15u) | ((q.x & 3u) << 2);
    return uint2(value.x << 16, (value.x >> 16) | (value.y << 16));
}

uint3 rgb(uint word, uint green, uint mask) {
    uint3 v = (word >> uint3(0, 8, 16)) & mask;
    v.xz = (v.xz + green * v.y) & mask;
    return v;
}

uint4 bc7(uint4 p, uint m, uint i, uint green) {
    if (m >= 5u) return uint4(planes.Load2(p.x + i * 8), planes.Load2(p.y + i * 8));
    if (m == 3u) {
        uint tag = (planes.Load(p.y + (i & ~3u)) >> (8u * (i & 3u))) & 255u;
        uint3 channels = 0;
        [unroll] for (uint e = 0; e < 4; e++) {
            channels |= rgb(read24(p.x + 12u * i + e * 3u), green, 63u) << (6u * e);
        }
        uint2 bits = indices3(read48(p.z + i * 6u), tag & 63u);
        return uint4(2u | ((tag & 63u) << 2) | (channels.x << 8),
                     channels.y | (channels.z << 24),
                     (channels.z >> 8) | ((tag >> 6) << 16) | bits.x, bits.y);
    }
    bool flat = m == 0u || m == 4u;
    uint at = p.x + i * (flat ? 3u : 6u);
    uint first = read24(at);
    uint3 a = rgb(first, green, 127u);
    uint3 b = flat ? a : rgb(read24(at + 3u), green, 127u);
    uint3 pair = a | (b << 7);
    if (m == 2u) {
        uint bytes = read16(p.y + i * 2u);
        uint alpha = ((bytes >> 1) & 127u) | ((bytes >> 2) & 0x3f80u) |
                     ((bytes & 1u) << 14) | ((bytes & 256u) << 7);
        uint2 idx = planes.Load2(p.z + i * 8u);
        return uint4(64u | (pair.x << 7) | (pair.y << 21),
                     (pair.y >> 11) | (pair.z << 3) | (alpha << 17),
                     (alpha >> 15) | ((idx.x & 7u) << 1) | (idx.x & ~15u), idx.y);
    }
    uint alpha;
    uint rot = 0, c = 0, opacity = 0;
    if (m == 0u) {
        uint3 v = rgb(first, green, 255u);
        a = v >> 1;
        b = v - a - (a >> 6);
        pair = a | (b << 7);
        c = any(a != b) ? 0x55555555u : 0u;
        alpha = ((planes.Load(p.y + (i & ~3u)) >> ((i & 3u) * 8u)) & 255u) * 257u;
    } else {
        rot = ((first >> 7) & 1u) | ((first >> 14) & 2u);
        alpha = read16(p.y + i * 2u);
        opacity = planes.Load(p.w + i * 4u);
        if (!flat) c = planes.Load(p.z + i * 4u);
    }
    return uint4(32u | (rot << 6) | (pair.x << 8) | (pair.y << 22),
                 (pair.y >> 10) | (pair.z << 4) | (alpha << 18),
                 (alpha >> 14) | ((c & 1u) << 2) | ((c & ~3u) << 1),
                 (c >> 31) | ((opacity & 1u) << 1) | (opacity & ~3u));
}

uint2 sum4(uint2 a, uint2 b) {
    return ((a & 0x77777777u) + (b & 0x77777777u)) ^ ((a ^ b) & 0x88888888u);
}

uint4 bc6h(uint4 p, uint4 mode, uint i) {
    uint prefix = mode.y, precision = mode.z;
    if (precision == 0u) return uint4(planes.Load2(p.x + 8u * i), planes.Load2(p.y + 8u * i));
    uint2 q = planes.Load2(p.w + i * 8u);
    if (mode.w == 0u) {
        uint3 shift = uint3(0, 8, 16);
        uint3 high = (read24(p.y + 3u * i) >> shift) & 255u;
        uint3 a = ((read24(p.x + 3u * i) >> shift) & 255u) | (high << 8);
        uint3 d = ((read24(p.z + 3u * i) >> shift) & 255u) | ((high >> (precision - 8u)) << 8);
        a.xz += a.y;
        d.xz += d.y;
        a &= (1u << precision) - 1u;
        d &= (1u << (20u - precision)) - 1u;
        d |= reversebits(a >> 10) >> 22;
        q = sum4(q, (q << 16) | uint2(0, q.x >> 16));
        q = sum4(q, uint2(0, q.x));
        return uint4(prefix | ((a.x & 1023u) << 5) | ((a.y & 1023u) << 15) | (a.z << 25),
                     ((a.z & 1023u) >> 7) | (d.x << 3) | (d.y << 13) | (d.z << 23),
                     (d.z >> 9) | ((q.x & 7u) << 1) | (q.x & ~15u), q.y);
    }
    uint part = q.x & 31u;
    uint2 bits = indices3(uint2((q.x >> 16) | (q.y << 16), q.y >> 16), part);
    uint3 ep = uint3(planes.Load(p.x + i * 4u), planes.Load(p.y + i * 4u),
                     planes.Load(p.z + i * 4u));
    uint3 roots = (ep & 255u) | (((q.x >> uint3(5, 8, 11)) & 7u) << 8);
    uint4 outv = uint4(prefix, 0, (part << 13) | bits.x, bits.y);
    for (uint j = 0; j < BC_FIELD_SPANS; ++j) {
        uint span = planes.Load(mode.w + 4u * j);
        if (span == 0u) break;
        uint c = span & 3u, e = (span >> 2) & 3u;
        uint wire = (span >> 8) & 255u, width = span >> 16;
        uint v = e == 0u ? roots[c] : ep[c] >> (8u * e);
        v = (v >> ((span >> 4) & 15u)) & ((1u << width) - 1u);
        outv[wire >> 5] |= v << (wire & 31u);
        if ((wire & 31u) + width > 32u) outv[(wire >> 5) + 1u] |= v >> (32u - (wire & 31u));
    }
    return outv;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    uint4 header = planes.Load4(0);
    uint i = id.x;
    if (i >= header.x) return;
    uint modes = header.z;
    if (modes == 0u) {
        uint4 p = planes.Load4(16);
        if (header.y == 2u) {
            blocks.Store2(i * 8u, uint2(planes.Load(p.x + i * 4u), planes.Load(p.y + i * 4u)));
        } else {
            blocks.Store4(i * 16u, uint4(bc4(p.x, p.z, i), bc4(p.y, p.w, i)));
        }
        return;
    }
    uint order = planes.Load(16u + 32u * modes + i * 4u);
    uint m = order & 15u;
    uint4 p = planes.Load4(16u + m * 32u);
    uint4 info = planes.Load4(32u + m * 32u);
    uint rank = i - info.x;
    uint4 value;
    if (modes == BC_FIELD_MODES) value = bc6h(p, info, rank);
    else value = bc7(p, m, rank, header.w);
    blocks.Store4(order & ~15u, value);
}
