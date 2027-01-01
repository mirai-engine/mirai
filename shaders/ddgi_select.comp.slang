#include "native.slang"
// Chooses the probes traced this frame, params.budget of them. A probe whose
// slot holds no light of the cell it stands for comes first: one a pixel reads
// this frame, then those in view, then the rest. Changed cells and their neighbors
// follow. At least params.turns go by age, longest untraced first. A probe in
// use counts as if it had waited params.used_turns times as long.
// In the order of params.mode, over one dispatch each:
//  0. per probe: its bucket (buckets[probe]) and the count of each bucket;
//  1. one wave: how many of each bucket are taken and where each partial bucket stops;
//  2. per probe: the chosen ones, into chosen (count, then slots);
//  3. one thread: the sizes of the indirect dispatches of the update passes.
#define PROBES_WRITABLE
#include "scene.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

// The first bucket of those taken by turns, after new and changed probes.
#define PROBE_TURNS 4u
// Last word of PROBE_HISTOGRAM_WORDS, after the cutoff ranges.
#define PROBE_VISIBLE_CHANGES ((3u + PROBE_RANGES) * PROBE_BUCKETS)

struct Params_Block {
    uint mode;
    uint budget;
    uint frame_number;
    uint rays_per_probe;
    uint total;
    uint reset_light; // discard the light the volume holds
    uint turns;
    uint used_turns;
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] RWStructuredBuffer<uint> buckets : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
// Totals, quotas, cutoffs and counts per range. Only partial buckets need a cutoff.
[[vk::binding(SLOT_PASS1, 0)]] RWStructuredBuffer<uint> histogram : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<uint> chosen : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
// Groups of the trace (x, y, z), of the passes per probe and of the passes per 32 probes.
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<uint> dispatch : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);

uint probe_bucket(uint index) {
    uint cascade;
    int3 cell = probe_slot_cell(index, cascade);
    Probe probe = probes[index];
    if (!all(probe.cell.xyz == cell) || probe.frames.x == 0u) {
        // Forward blends have no depth in ddgi_mark. Fill the probes whose
        // interpolation cells reach the view before the rest of the volume.
        if (probe.frames.y == params.frame_number) return 0u;
        float3 position = probe_cell_position(cascade, cell);
        float reach = probe_spacing(cascade);
        return frustum_visible(position - reach, position + reach) ? 1u : 2u;
    }
    // A change in the same update as the trace still needs a turn: all
    // neighbors read the previous atlas. Older requests expire into normal turns.
    uint age = params.frame_number - probe.frames.z;
    bool used = probe_in_use(probe.frames.y, params.frame_number);
    // A change waiting behind unseen cells is neither traced nor counted as
    // moving. Keep it in the visible backlog until it receives its next bounce.
    if (probe.frames.z != 0u && age <= PROBE_IN_USE && age <= params.frame_number - probe.frames.x) {
        uint visible = WaveActiveCountBits(used);
        if (visible != 0u && WaveIsFirstLane()) InterlockedAdd(histogram[PROBE_VISIBLE_CHANGES], visible);
        return 3u;
    }
    float waiting = float(params.frame_number - probe.frames.x) * (used ? float(params.used_turns) : 1.0);
    return PROBE_BUCKETS - 1u - min(uint(log2(max(waiting, 1.0))), PROBE_BUCKETS - 1u - PROBE_TURNS);
}

// Find the last admitted rank. Skip whole ranges in parallel, then read just one.
void probe_cutoff(uint bucket, uint need, uint span, uint lane, uint width) {
    for (uint start = 0u; start < PROBE_RANGES; start += width) {
        uint part = start + lane;
        uint n = 0u;
        if (part < PROBE_RANGES) n = histogram[3u * PROBE_BUCKETS + bucket * PROBE_RANGES + part];
        uint total = WaveActiveSum(n);
        if (need > total) {
            need -= total;
            continue;
        }
        uint before = WavePrefixSum(n);
        bool contains = before < need && need <= before + n;
        uint first = WaveActiveMax(contains ? part : 0u) * span;
        need -= WaveActiveMax(contains ? before : 0u);
        for (uint i = first; i < first + span; i += width) {
            uint rank = i + lane;
            bool member = false;
            if (rank < params.total) member = buckets[rank] == bucket;
            uint found = WaveActiveCountBits(member);
            if (need <= found) {
                uint prior = WavePrefixCountBits(member);
                if (member && prior + 1u == need) histogram[2u * PROBE_BUCKETS + bucket] = rank;
                return;
            }
            need -= found;
        }
        return;
    }
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID) {
    uint rank = dispatch_id.x;
    uint index = rank;
    uint span = (params.total + PROBE_RANGES - 1u) / PROBE_RANGES;
    if (params.mode == 0u || params.mode == 2u) {
        if (rank >= params.total) return;
        // Rotate the first slot each frame so equal priorities get turns across cascades.
        index += hash_u32(frame.frame_index) % params.total;
        if (index >= params.total) index -= params.total;
    }
    if (params.mode == 0u) {
        // A cleared atlas alone still gives a black neighbor a full vote.
        // Refill the visible cells first and exclude each until it has light.
        if (params.reset_light != 0u) {
            probes[index].cell.w &= ~PROBE_VALID;
            probes[index].frames.x = 0u;
            probes[index].frames.z = 0u;
        }
        uint bucket = probe_bucket(index);
        buckets[rank] = bucket;
        InterlockedAdd(histogram[bucket], 1u);
        InterlockedAdd(histogram[3u * PROBE_BUCKETS + bucket * PROBE_RANGES + rank / span], 1u);
    } else if (params.mode == 1u) {
        if (!WaveActiveAnyTrue(index == 0u)) return;
        uint lane = WavePrefixCountBits(true);
        uint width = WaveActiveCountBits(true);
        uint left = params.budget;
        uint turns = 0u;
        for (uint b = PROBE_TURNS; b < PROBE_BUCKETS; b++) turns += histogram[b];
        turns = min(turns, params.turns);
        for (uint b = 0u; b < PROBE_BUCKETS; b++) {
            uint take = min(histogram[b], b < PROBE_TURNS ? left - turns : left);
            if (index == 0u) histogram[PROBE_BUCKETS + b] = take;
            if (take != 0u && take < histogram[b]) probe_cutoff(b, take, span, lane, width);
            left -= take;
        }
        if (index != 0u) return;
        chosen[0] = 0u;
        for (uint i = 1u; i <= 5u; i++) chosen[i + params.budget] = 0u;
        // New cells in view and changes still waiting in cells the view uses.
        chosen[4u + params.budget] = histogram[0] + histogram[1] + histogram[PROBE_VISIBLE_CHANGES];
    } else if (params.mode == 2u) {
        uint bucket = buckets[rank];
        uint room = histogram[PROBE_BUCKETS + bucket];
        if (room == 0u) return;
        if (room < histogram[bucket] && rank > histogram[2u * PROBE_BUCKETS + bucket]) return;
        uint at;
        InterlockedAdd(chosen[0], 1u, at);
        if (at >= params.budget) return;
        chosen[1u + at] = index;
    } else {
        if (index != 0u) return;
        uint count = min(chosen[0], params.budget);
        chosen[0] = count;
        dispatch[0] = (params.rays_per_probe + 31u) / 32u;
        dispatch[1] = count;
        dispatch[2] = 1u;
        dispatch[3] = count;
        dispatch[4] = 1u;
        dispatch[5] = 1u;
        dispatch[6] = (count + 31u) / 32u;
        dispatch[7] = 1u;
        dispatch[8] = 1u;
    }
}
