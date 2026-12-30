#include "native.slang"
// Chooses the probes traced this frame, at most params.budget of them, the
// most urgent first. A probe whose slot holds no light of the cell it stands
// for and that a pixel reads this frame comes first. A whole update shares
// the rest between visible corrections and filling the other new cells,
// then probes kept awake by a nearby change or their own moving light. Of what
// is left of the budget, the new probes no pixel reads take PROBE_WAITING_SHARE
// at most while the volume moves (once it stops they come first, as those
// read), and as much as that share again keeps tracing by turns, the longest untraced against how much
// pixels use it, finer cascades first, while nothing changes, only the probes
// that need it: one whose rays met what changes with nothing that says so
// (PROBE_PASSING), once it has waited 1 << its PROBE_WAITS frames, and one
// whose kept rays a change everywhere left behind. A probe whose light
// moves wakes the ones beside it (ddgi_irradiance.comp), so that a change
// spreads with its bounces; any other gives back the same. The updates that
// gather the light of a world shown anew, one a frame, take the whole budget
// (params.whole), over every probe: each is a bounce more for every probe it reaches.
// A probe that is chosen takes a slot for what it keeps of its rays
// (probe_slots.slang) where it holds none and one of its two is free or left:
// its probe was not chosen for PROBE_SLOT_KEEP updates, for
// PROBE_SLOT_KEEP_USED if pixels used it then, or for twice what it waits by
// turns. What the slot held is not its own.
// In the order of params.mode, over one dispatch each:
//  0. per probe: its bucket (buckets[probe]) and the count of each bucket;
//  1. one wave: how many of each bucket are taken and where each partial bucket stops;
//  2. per probe: the chosen ones, into chosen (count, then slots);
//  3. one thread: the sizes of the indirect dispatches of the update passes.
#define PROBES_WRITABLE
#define PROBE_SLOTS_WRITABLE
#include "scene.slang"
#include "probe_slots.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

// The priority of a probe is one of PROBE_BUCKETS buckets. A probe a change
// keeps awake falls in one of PROBE_NEAR_LEVELS levels of how near it is to the
// change (ddgi_touch.comp), two buckets each. While warming up or scrolling, the same
// buckets hold new marked probes (0), visible corrections by age (1..4),
// new cells in view then outside (5..6), and unseen awake probes (7..10).
// After warm-up new probes use 0..2 while still. While scrolling, buckets
// 5..6 stay empty after warm-up and unread new probes wait behind awake ones.
#define PROBE_NEAR_LEVELS 4u
#define PROBE_WARM_NEW (1u + PROBE_NEAR_LEVELS)
#define PROBE_AWAKE_FIRST 3u
#define PROBE_NEW_UNREAD (PROBE_AWAKE_FIRST + 2u * PROBE_NEAR_LEVELS)
#define PROBE_WAITING_FIRST (PROBE_NEW_UNREAD + 1u - params.whole)
#define NO_BUCKET 0xFFFFFFFFu
// The share of the budget the new probes no pixel reads take at most, and
// that the probes waiting by turns take at most.
#define PROBE_WAITING_SHARE 8u
// Frames since a pixel used a probe for it to count as in use.
#define PROBE_IN_USE 8u
#define PROBE_VIEW_USED ((3u + PROBE_RANGES) * PROBE_BUCKETS)
// Updates a probe that is not chosen keeps its slot from another that is. One a
// change keeps awake is chosen again within a few; one the pixels use, which
// waits by turns, comes back after hundreds, and the others long after.
#define PROBE_SLOT_KEEP 16u
#define PROBE_SLOT_KEEP_USED 1024u

struct Params_Block {
    uint mode;
    uint budget;
    uint frame_number;
    uint rays_per_probe;
    uint total;
    uint reset_light; // discard radiance and its noise estimate, keeping ray hits
    uint whole;      // 1: the probes waiting by turns take all that is left of the budget (render.gi_warm)
    uint room;       // probes the list of the chosen has room for: after them, what the update passes write of each and count (probe_update.slang)
    uint slots;      // of what the probes keep of their rays
    // The update, plus one, in which what rays meet last changed everywhere,
    // and the one in which the lights did (probe_update.slang).
    uint seen_everywhere;
    uint lit_everywhere;
    uint moving;     // 1: a cascade took other cells this frame
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] RWStructuredBuffer<uint> buckets : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
// Totals, quotas, cutoffs and counts per range. Only partial buckets need a cutoff.
[[vk::binding(SLOT_PASS1, 0)]] RWStructuredBuffer<uint> histogram : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<uint> chosen : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
// Groups of the trace (x, y, z), of the passes per probe and of the passes per 32 probes.
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<uint> dispatch : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);

bool probe_in_use(uint last) {
    return last != 0u && params.frame_number - last < PROBE_IN_USE;
}

uint probe_bucket(uint index) {
    uint cascade;
    int3 cell = probe_slot_cell(index, cascade);
    Probe probe = probes[index];
    bool in_use = probe_in_use(probe.frames.y);
    if (params.whole != 0u && WaveActiveAnyTrue(in_use) && WaveIsFirstLane())
        InterlockedOr(histogram[PROBE_VIEW_USED], 1u);
    // What the slot was last read for is of the cell it held before.
    bool new_cell = !all(probe.cell.xyz == cell);
    // Once the volume settles, fill new cells before updating their neighbors.
    if (new_cell || probe.frames.x == 0u) {
        // Forward blends have no depth in ddgi_mark. Fill the probes whose
        // interpolation cells reach the view before the rest of the volume.
        if (params.whole != 0u || params.moving == 0u) {
            if (probe.frames.y == params.frame_number) return 0u;
            float3 position = probe_cell_position(cascade, cell);
            float reach = probe_spacing(cascade);
            uint first = params.whole != 0u ? PROBE_WARM_NEW : 1u;
            return frustum_visible(position - reach, position + reach) ? first : first + 1u;
        }
        bool read = new_cell ? probe.frames.y == params.frame_number : in_use;
        return read ? 0u : PROBE_NEW_UNREAD;
    }
    bool stale = probe.hits.x < params.seen_everywhere || probe.hits.y < params.lit_everywhere;
    bool awake = probe.frames.z > probe.frames.x;
    bool prioritize_visible = params.whole != 0u || params.moving != 0u;
    if (prioritize_visible && in_use && (awake || stale)) {
        // Geometry may have arrived after the first trace. A continuously
        // changing cell gives other visible corrections a turn as they age.
        uint age = firstbithigh(max(params.frame_number - probe.frames.x, 1u));
        return PROBE_NEAR_LEVELS - min(age, PROBE_NEAR_LEVELS - 1u);
    }
    if (awake) {
        // Awake only because its own light moves: the last of the awake ones.
        uint level = probe.frames.z > params.frame_number ? min(uint(probe.offset.w * float(PROBE_NEAR_LEVELS)), PROBE_NEAR_LEVELS - 1u) : 0u;
        uint rank = PROBE_NEAR_LEVELS - 1u - level;
        if (prioritize_visible) return PROBE_WARM_NEW + 2u + rank;
        return PROBE_AWAKE_FIRST + 2u * rank + (in_use ? 0u : 1u);
    }
    uint waits = uint(probe.cell.w & PROBE_WAITS) / uint(PROBE_WAIT);
    bool passing = (probe.cell.w & PROBE_PASSING) != 0 && params.frame_number - probe.frames.x >= (1u << waits);
    bool due = passing || stale;
    if (!due && params.whole == 0u) return NO_BUCKET;
    float waiting = float(params.frame_number - probe.frames.x) * (in_use ? 4.0 : 1.0) / float(probe_level(cascade) + 1u);
    return PROBE_BUCKETS - 1u - min(uint(log2(max(waiting, 1.0))), PROBE_BUCKETS - 1u - PROBE_WAITING_FIRST);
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
            probes[index].frames.w = 0u;
        }
        uint bucket = probe_bucket(index);
        buckets[rank] = bucket;
        if (bucket != NO_BUCKET) {
            InterlockedAdd(histogram[bucket], 1u);
            InterlockedAdd(histogram[3u * PROBE_BUCKETS + bucket * PROBE_RANGES + rank / span], 1u);
        }
    } else if (params.mode == 1u) {
        if (!WaveActiveAnyTrue(index == 0u)) return;
        uint lane = WavePrefixCountBits(true);
        uint width = WaveActiveCountBits(true);
        // The urgent ones take what they need; the new no pixel reads while
        // the volume moves and the waiting take a share each, or all that is
        // left in a whole update.
        uint share = params.whole != 0u ? params.budget : max(params.budget / PROBE_WAITING_SHARE, 1u);
        uint left = params.budget;
        uint waiting = share;
        uint reserve = 0u;
        // A continuous scroll can fill bucket zero every frame. Leave up to an
        // eighth for visible corrections at least two frames old, even on tiny budgets.
        uint corrections = 0u;
        if (params.moving != 0u) {
            uint aged = 0u;
            for (uint i = 1u; i < PROBE_NEAR_LEVELS; i++) aged += histogram[i];
            corrections = min(aged, (left + frame.frame_index % PROBE_WAITING_SHARE) / PROBE_WAITING_SHARE);
        }
        for (uint b = 0u; b < PROBE_BUCKETS; b++) {
            uint most = b < PROBE_NEW_UNREAD ? left : min(left, b == PROBE_NEW_UNREAD ? share : waiting);
            if (b == 0u) most -= corrections;
            // After the new cells pixels read, keep half for the rest of the
            // new cells, alternating the odd probe even with a budget of one.
            if (b == 1u && params.whole != 0u) {
                uint fresh = histogram[PROBE_WARM_NEW] + histogram[PROBE_WARM_NEW + 1u];
                reserve = min(min(fresh, left - corrections), (left + (frame.frame_index & 1u)) / 2u);
            }
            if (b < PROBE_WARM_NEW) most -= reserve;
            uint take = min(histogram[b], most);
            if (index == 0u) histogram[PROBE_BUCKETS + b] = take;
            if (take != 0u && take < histogram[b]) probe_cutoff(b, take, span, lane, width);
            left -= take;
            if (b >= PROBE_WAITING_FIRST) waiting -= take;
        }
        if (index != 0u) return;
        chosen[0] = 0u;
        chosen[1u + 2u * params.room] = 0u;
        chosen[2u + 2u * params.room] = 0u;
        chosen[3u + 2u * params.room] = 0u;
        // The four visible correction buckets alternate with unseen ones when stationary.
        uint visible = histogram[0];
        for (uint i = 0u; i < PROBE_NEAR_LEVELS; i++) {
            uint bucket = params.whole != 0u || params.moving != 0u ? 1u + i : PROBE_AWAKE_FIRST + 2u * i;
            visible += histogram[bucket];
        }
        // New cells can fill the budget before an unseen neighbor gets its next bounce.
        // Only a view that reads the volume needs to wait for those bounces.
        if (params.whole != 0u && histogram[PROBE_VIEW_USED] != 0u) {
            for (uint b = PROBE_WARM_NEW; b < PROBE_WAITING_FIRST; b++) visible += histogram[b];
        }
        chosen[4u + 2u * params.room] = visible;
        chosen[5u + 2u * params.room] = 0u;
    } else if (params.mode == 2u) {
        uint bucket = buckets[rank];
        if (bucket == NO_BUCKET) return;
        uint room = histogram[PROBE_BUCKETS + bucket];
        if (room == 0u) return;
        if (room < histogram[bucket] && rank > histogram[2u * PROBE_BUCKETS + bucket]) return;
        uint at;
        InterlockedAdd(chosen[0], 1u, at);
        if (at >= params.budget) return;
        chosen[1u + at] = index;
        chosen[1u + params.room + at] = 0u;
        uint held = probe_slot_held(index, params.slots);
        uint2 slots = probe_slots_of(index, params.slots);
        for (uint k = 0u; k < 2u && held == INVALID && params.slots != 0u; k++) {
            uint word = slots[k] * PROBE_SLOT_WORDS;
            uint owner = probe_slots[word];
            if (owner != 0u && params.frame_number <= probe_slots[word + 1u]) continue;
            uint was;
            InterlockedCompareExchange(probe_slots[word], owner, index + 1u, was);
            if (was != owner) continue;
            held = slots[k];
            probes[index].cell.w &= ~PROBE_KEPT;
        }
        bool used = probe_in_use(probes[index].frames.y);
        // One that waits by turns keeps it until a while after its next.
        uint waits = (probes[index].cell.w & PROBE_PASSING) != 0 ? uint(probes[index].cell.w & PROBE_WAITS) / uint(PROBE_WAIT) : 0u;
        uint keep = max(used ? PROBE_SLOT_KEEP_USED : PROBE_SLOT_KEEP, 2u << waits);
        if (held != INVALID) probe_slots[held * PROBE_SLOT_WORDS + 1u] = params.frame_number + keep;
        // Irradiance wakes neighbors via frames.z. Snapshot noise alongside the
        // hit stamps so even a vector load of it skips the concurrent writes.
        probes[index].hits.w = probes[index].frames.w;
        int marked = probes[index].frames.z > params.frame_number ? PROBE_MARKED : 0;
        probes[index].cell.w = (probes[index].cell.w & ~PROBE_MARKED) | marked;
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
