// The kernels of a volume of fluid of a vessel on the GPU (physics.Vof_Mode Gpu_View and Gpu_Synced), over the
// fields of physics.Vof_Fixed word for word: two sets of u, v, w and F that the substeps take turns on, then p and
// the walls. One source over a number Q and its wide W: water_vof_fixed.comp.slang makes them the integers of
// physics.fluid_vof_fixed.odin, each kernel the twin of its vof_q_ procedure, rounding for rounding (the same bits
// as the CPU's); water_vof_view.comp.slang makes them floats in the same units (cells, s), the view, which plans
// each substep on the GPU from the last (Plan, its clock past the fields, the dispatches of a substep indirect),
// pours, and writes the sheet of the vessel the slosh stage draws (Pour, Columns, Dry).
#include "native.slang"
#include "common.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

// physics.VOF_CELLS, VOF_HEIGHT and the arrays of Vof_Fixed.
#define VOF_CELLS 32
#define VOF_HEIGHT 64
#define VOF_U ((VOF_CELLS + 1) * VOF_HEIGHT * VOF_CELLS)
#define VOF_V (VOF_CELLS * (VOF_HEIGHT + 1) * VOF_CELLS)
#define VOF_C (VOF_CELLS * VOF_HEIGHT * VOF_CELLS)
#define VOF_SET (2 * VOF_U + VOF_V + VOF_C)
#define VOF_P (2 * VOF_SET)
#define VOF_SOLID (2 * VOF_SET + VOF_C)
#define SHEET_CELLS 32 // physics.SHALLOW_CELLS

// physics.Vof_Kernel. Relax is one colour of one pass (extra.z), which after a pass whose largest imbalance was at
// most extra.y returns at once, as physics.vof_device_twin stops.
#define KERNEL_PREDICT 0
#define KERNEL_RELAX 1
#define KERNEL_SURFACE 2
#define KERNEL_FLUX 3
#define KERNEL_POUR 4
#define KERNEL_COLUMNS 5
#define KERNEL_DRY 6
#define KERNEL_PLAN 7

// The view's clock, in the words past the fields: the set that holds its state, the time left of the step it
// runs, the substep and the upwinding it runs it with, the fastest face of a cell with liquid and the highest row
// with liquid (cells) the last substep left, whether a substep ran since the set was taken, the passes of Relax run
// (physics.VOF_CLOCK_PASSES), the group counts of the dispatches over the corners and over the cells of the next
// substep (0 once the step is done), and the largest imbalance of each pass of Relax. physics.Vof_Fixed.clock (also
// of Gpu_Synced: its passes and their largest).
#define CLOCK (VOF_SOLID + VOF_C)
#define CLOCK_FROM 0
#define CLOCK_LEFT 1
#define CLOCK_STEP 2
#define CLOCK_ALPHA 3
#define CLOCK_FASTEST 4
#define CLOCK_TOP 5
#define CLOCK_RAN 6
#define CLOCK_PASSES 7
#define CLOCK_CORNERS 8
#define CLOCK_CELLS 12
#define CLOCK_WORST 20 // of each pass of Relax of the substep, its largest imbalance (an atomic max of its bits)
#define CLOCK_WORDS 52
#define VIEW_SUBSTEPS 16 // most substeps of a step of the view (physics VOF_SUBSTEPS): past them the rest of the step is dropped

// physics.Vof_Params.
struct Vof_Params {
    int n;
    int m;
    int kernel;
    int colour;
    int from;
    uint step;
    int alpha;
    int gravity;
    int2 push;
    uint4 extra;
    uint2 extra2;
};

[[vk::binding(SLOT_PASS0, 0)]] RWStructuredBuffer<uint> fields : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<Vof_Params> rows : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);

static Vof_Params params;

int cell(int i, int j, int k) { return (k * VOF_HEIGHT + j) * VOF_CELLS + i; }
int fu(int i, int j, int k) { return (k * VOF_HEIGHT + j) * (VOF_CELLS + 1) + i; }
int fv(int i, int j, int k) { return (k * (VOF_HEIGHT + 1) + j) * VOF_CELLS + i; }
int fw(int i, int j, int k) { return (k * VOF_HEIGHT + j) * VOF_CELLS + i; }

uint at_u(int set) { return uint(set) * VOF_SET; }
uint at_v(int set) { return uint(set) * VOF_SET + VOF_U; }
uint at_w(int set) { return uint(set) * VOF_SET + VOF_U + VOF_V; }
uint at_f(int set) { return uint(set) * VOF_SET + 2 * VOF_U + VOF_V; }

bool solid(int i, int j, int k) {
    return i < 0 || j < 0 || k < 0 || i >= params.n || j >= params.m || k >= params.n || fields[VOF_SOLID + cell(i, j, k)] != 0u;
}

#ifdef VOF_FIXED
// Q16 and its 64 bits; x / 2^s and a / b (b > 0) rounded half away from zero (vof_q_shift, vof_q_div).
typedef int Q;
typedef int64_t W;
static const W ONE = W(65536);
static const W HALF = W(32768);
static const W EMPTY = W(7);
static const W NEAREST = W(6554);
static const W OMEGA = W(111411);
Q load(uint at) { return asint(fields[at]); }
void store(uint at, Q value) { fields[at] = asuint(value); }
W shift(W x, uint s) {
    W half = W(1) << W(s - 1u);
    return x >= W(0) ? (x + half) >> W(s) : -((-x + half) >> W(s));
}
W divide(W a, W b) { return a >= W(0) ? (a + b / W(2)) / b : -((-a + b / W(2)) / b); }
Q narrow(W x) { return Q(clamp(x, W(-2147483647) - W(1), W(2147483647))); }
W over_step(W x) { return shift(x * W(params.step), 32u); }       // a rate times the substep
W times(W a, W b) { return shift(a * b, 16u); }                    // two Q16
W mean4(Q a, Q b, Q c, Q d) { return shift(W(a) + W(b) + W(c) + W(d), 2u); }
W upwind(Q speed, Q behind, Q here, Q ahead) {
    W dul = W(here) - W(behind), dur = W(ahead) - W(here);
    W sgn = speed > 0 ? W(1) : speed < 0 ? W(-1) : W(0);
    return shift(W(speed) * (dul + dur + sgn * shift(W(params.alpha) * (dul - dur), 16u)), 17u);
}
W pressure_gap(Q pa, Q pb) { return (W(pb) - W(pa)) << W(8); }        // Q8 cells2/s2 over a cell, as Q16 cells/s2
W pressure_over(Q p, W reach) { return divide(W(p) << W(24), reach); } // and over a reach of a cell
W inverse(W reach) { return divide(W(1) << W(32), reach); }
W relax_push(W divergence, W total) { return divide(-(shift(OMEGA * divergence, 16u) << W(16)), total); }
W pressure_of(W push) { return divide(push << W(24), W(params.step)); }
W rate(Q x) { return W(x); }
#else
// Floats in the same units: cells, seconds; F in [0, 1].
typedef float Q;
typedef float W;
static const W ONE = 1.0;
static const W HALF = 0.5;
static const W EMPTY = 1e-4;
static const W NEAREST = 0.1;
static const W OMEGA = 1.7;
Q load(uint at) { return asfloat(fields[at]); }
void store(uint at, Q value) { fields[at] = asuint(value); }
Q narrow(W x) { return x; }
W over_step(W x) { return x * asfloat(params.step); }
W times(W a, W b) { return a * b; }
W mean4(Q a, Q b, Q c, Q d) { return 0.25 * (a + b + c + d); }
W upwind(Q speed, Q behind, Q here, Q ahead) {
    W dul = here - behind, dur = ahead - here;
    return speed * (dul + dur + asfloat(asuint(params.alpha)) * sign(speed) * (dul - dur)) * 0.5;
}
W pressure_gap(Q pa, Q pb) { return pb - pa; }
W pressure_over(Q p, W reach) { return p / reach; }
W inverse(W reach) { return 1.0 / reach; }
W relax_push(W divergence, W total) { return -OMEGA * divergence / total; }
W pressure_of(W push) { return push / asfloat(params.step); }
#endif

W gravity() {
#ifdef VOF_FIXED
    return W(params.gravity);
#else
    return asfloat(asuint(params.gravity));
#endif
}
W push_of(int axis) {
#ifdef VOF_FIXED
    return W(params.push[axis]);
#else
    return asfloat(asuint(params.push[axis]));
#endif
}

Q f_of(int set, int i, int j, int k) { return solid(i, j, k) ? Q(0) : load(at_f(set) + uint(cell(i, j, k))); }

// vof_reach in cells.
W reach(int set, int c, int nb) {
    W fc = W(load(at_f(set) + uint(c))), fn = W(load(at_f(set) + uint(nb)));
    if (fn >= HALF) return ONE;
    return clamp(fc - HALF + fn, NEAREST, ONE);
}

// vof_gradient in cells/s2.
W gradient(int set, int a, int b) {
    bool fa = W(load(at_f(set) + uint(a))) >= HALF, fb = W(load(at_f(set) + uint(b))) >= HALF;
    Q pa = load(VOF_P + uint(a)), pb = load(VOF_P + uint(b));
    if (fa && fb) return pressure_gap(pa, pb);
    if (fa) return -pressure_over(pa, reach(set, a, b));
    if (fb) return pressure_over(pb, reach(set, b, a));
    return W(0);
}

Q advance(Q q, W accel) { return narrow(W(q) + over_step(accel)); }

// Predict: the faces u, v and w of one corner (vof_q_predict).
void predict(int i, int j, int k) {
    int n = params.n, m = params.m, s = params.from, d = 1 - params.from;
    if (j < m && k < n) {
        uint at = uint(fu(i, j, k));
        Q u = load(at_u(s) + at);
        if (i < 1 || i >= n || solid(i - 1, j, k) || solid(i, j, k)) {
            store(at_u(d) + at, u);
        } else if (W(f_of(s, i - 1, j, k)) <= EMPTY && W(f_of(s, i, j, k)) <= EMPTY) {
            store(at_u(d) + at, Q(0));
        } else {
            Q v = narrow(mean4(load(at_v(s) + uint(fv(i - 1, j, k))), load(at_v(s) + uint(fv(i - 1, j + 1, k))), load(at_v(s) + uint(fv(i, j, k))), load(at_v(s) + uint(fv(i, j + 1, k)))));
            Q ww = narrow(mean4(load(at_w(s) + uint(fw(i - 1, j, k))), load(at_w(s) + uint(fw(i - 1, j, k + 1))), load(at_w(s) + uint(fw(i, j, k))), load(at_w(s) + uint(fw(i, j, k + 1)))));
            W ux = upwind(u, load(at_u(s) + uint(fu(i - 1, j, k))), u, load(at_u(s) + uint(fu(i + 1, j, k))));
            W uy = upwind(v, j > 0 ? load(at_u(s) + uint(fu(i, j - 1, k))) : u, u, j < m - 1 ? load(at_u(s) + uint(fu(i, j + 1, k))) : u);
            W uz = upwind(ww, k > 0 ? load(at_u(s) + uint(fu(i, j, k - 1))) : u, u, k < n - 1 ? load(at_u(s) + uint(fu(i, j, k + 1))) : u);
            store(at_u(d) + at, advance(u, -gradient(s, cell(i - 1, j, k), cell(i, j, k)) - push_of(0) - ux - uy - uz));
        }
    }
    if (i < n && k < n) {
        uint at = uint(fv(i, j, k));
        Q v = load(at_v(s) + at);
        if (j < 1 || j >= m || solid(i, j - 1, k) || solid(i, j, k)) {
            store(at_v(d) + at, v);
        } else if (W(f_of(s, i, j - 1, k)) <= EMPTY && W(f_of(s, i, j, k)) <= EMPTY) {
            store(at_v(d) + at, Q(0));
        } else {
            Q u = narrow(mean4(load(at_u(s) + uint(fu(i, j - 1, k))), load(at_u(s) + uint(fu(i + 1, j - 1, k))), load(at_u(s) + uint(fu(i, j, k))), load(at_u(s) + uint(fu(i + 1, j, k)))));
            Q ww = narrow(mean4(load(at_w(s) + uint(fw(i, j - 1, k))), load(at_w(s) + uint(fw(i, j - 1, k + 1))), load(at_w(s) + uint(fw(i, j, k))), load(at_w(s) + uint(fw(i, j, k + 1)))));
            W vx = upwind(u, i > 0 ? load(at_v(s) + uint(fv(i - 1, j, k))) : v, v, i < n - 1 ? load(at_v(s) + uint(fv(i + 1, j, k))) : v);
            W vy = upwind(v, load(at_v(s) + uint(fv(i, j - 1, k))), v, load(at_v(s) + uint(fv(i, j + 1, k))));
            W vz = upwind(ww, k > 0 ? load(at_v(s) + uint(fv(i, j, k - 1))) : v, v, k < n - 1 ? load(at_v(s) + uint(fv(i, j, k + 1))) : v);
            store(at_v(d) + at, advance(v, -gradient(s, cell(i, j - 1, k), cell(i, j, k)) - gravity() - vx - vy - vz));
        }
    }
    // The largest imbalance of each pass of the substep, from nothing.
    if (i == 0 && j == 0 && k == 0) {
        for (uint q = 0u; q < uint(CLOCK_WORDS - CLOCK_WORST); ++q) fields[CLOCK + CLOCK_WORST + q] = 0u;
    }
    // Kinds: a wall or a cell under half full holds the pressure of the surface, 0.
    if (i < n && j < m && k < n) {
        int c = cell(i, j, k);
        if (fields[VOF_SOLID + uint(c)] != 0u || W(load(at_f(s) + uint(c))) < HALF) store(VOF_P + uint(c), Q(0));
    }
    if (i < n && j < m) {
        uint at = uint(fw(i, j, k));
        Q ww = load(at_w(s) + at);
        if (k < 1 || k >= n || solid(i, j, k - 1) || solid(i, j, k)) {
            store(at_w(d) + at, ww);
        } else if (W(f_of(s, i, j, k - 1)) <= EMPTY && W(f_of(s, i, j, k)) <= EMPTY) {
            store(at_w(d) + at, Q(0));
        } else {
            Q u = narrow(mean4(load(at_u(s) + uint(fu(i, j, k - 1))), load(at_u(s) + uint(fu(i + 1, j, k - 1))), load(at_u(s) + uint(fu(i, j, k))), load(at_u(s) + uint(fu(i + 1, j, k)))));
            Q v = narrow(mean4(load(at_v(s) + uint(fv(i, j, k - 1))), load(at_v(s) + uint(fv(i, j + 1, k - 1))), load(at_v(s) + uint(fv(i, j, k))), load(at_v(s) + uint(fv(i, j + 1, k)))));
            W wx = upwind(u, i > 0 ? load(at_w(s) + uint(fw(i - 1, j, k))) : ww, ww, i < n - 1 ? load(at_w(s) + uint(fw(i + 1, j, k))) : ww);
            W wy = upwind(v, j > 0 ? load(at_w(s) + uint(fw(i, j - 1, k))) : ww, ww, j < m - 1 ? load(at_w(s) + uint(fw(i, j + 1, k))) : ww);
            W wz = upwind(ww, load(at_w(s) + uint(fw(i, j, k - 1))), ww, load(at_w(s) + uint(fw(i, j, k + 1))));
            store(at_w(d) + at, advance(ww, -gradient(s, cell(i, j, k - 1), cell(i, j, k)) - push_of(1) - wx - wy - wz));
        }
    }
}

// The velocity out of a cell through a side (physics VOF_SIDES) of the set written, and a push of it outward.
uint side_face(int i, int j, int k, int side) {
    int d = 1 - params.from;
    switch (side) {
    case 0: return at_u(d) + uint(fu(i + 1, j, k));
    case 1: return at_u(d) + uint(fu(i, j, k));
    case 2: return at_v(d) + uint(fv(i, j + 1, k));
    case 3: return at_v(d) + uint(fv(i, j, k));
    case 4: return at_w(d) + uint(fw(i, j, k + 1));
    default: return at_w(d) + uint(fw(i, j, k));
    }
}
W out_of(int i, int j, int k, int side) {
    W q = W(load(side_face(i, j, k, side)));
    return (side & 1) == 0 ? q : -q;
}
void push_out(int i, int j, int k, int side, W out) {
    uint at = side_face(i, j, k, side);
    store(at, narrow(W(load(at)) + ((side & 1) == 0 ? out : -out)));
}

static const int3 SIDES[6] = { int3(1, 0, 0), int3(-1, 0, 0), int3(0, 1, 0), int3(0, -1, 0), int3(0, 0, 1), int3(0, 0, -1) };

// An over-relaxed change of the pressure of a cell of the colour at least half full (vof_q_relax); its |D| before.
W relax(int i, int j, int k, int colour) {
    if ((i + j + k) % 2 != colour) return W(0);
    int c = cell(i, j, k);
    if (fields[VOF_SOLID + uint(c)] != 0u || W(load(at_f(params.from) + uint(c))) < HALF) return W(0);
    W ws[6];
    W total = W(0), divergence = W(0);
    for (int side = 0; side < 6; ++side) {
        int3 nb = int3(i, j, k) + SIDES[side];
        ws[side] = W(0);
        if (solid(nb.x, nb.y, nb.z)) continue;
        ws[side] = inverse(reach(params.from, c, cell(nb.x, nb.y, nb.z)));
        total += ws[side];
        divergence += out_of(i, j, k, side);
    }
    if (total == W(0)) return W(0);
    W push = relax_push(divergence, total);
    store(VOF_P + uint(c), narrow(W(load(VOF_P + uint(c))) + pressure_of(push)));
    for (int side = 0; side < 6; ++side) {
        if (ws[side] != W(0)) push_out(i, j, k, side, times(ws[side], push));
    }
    return abs(divergence);
}

// The largest imbalance as bits that keep its order: of the fixed form at most 2^32 - 1, of the float one its own.
uint order_bits(W x) {
#ifdef VOF_FIXED
    return uint(min(x, W(4294967295)));
#else
    return asuint(x);
#endif
}

// Relax, one colour of pass extra.z: the cell's change, its |D| into the pass's largest. After a pass whose largest
// was at most extra.y (0 never) it returns at once: the passes vof_device_twin runs, with its bits.
void relax_pass(int i, int j, int k) {
    uint pass = params.extra.z, solved = params.extra.y;
    if (solved != 0u && pass > 0u && fields[CLOCK + CLOCK_WORST + pass - 1u] <= solved) return;
    if (params.colour == 0 && i == 0 && j == 0 && k == 0) fields[CLOCK + CLOCK_PASSES] += 1u;
    W d = relax(i, j, k, params.colour);
    if (solved == 0u) return;
    // A largest of the wave first, then one atomic a wave: a largest is the same in any order.
    uint largest = WaveActiveMax(order_bits(d));
    if (WaveIsFirstLane() && largest > 0u) InterlockedMax(fields[CLOCK + CLOCK_WORST + pass], largest);
}

// Surface: the sides toward empty cells of a cell of the colour under half full (vof_q_surface).
void surface(int i, int j, int k) {
    if ((i + j + k) % 2 != params.colour) return;
    int c = cell(i, j, k);
    W fc = W(load(at_f(params.from) + uint(c)));
    if (fields[VOF_SOLID + uint(c)] != 0u || fc <= EMPTY || fc >= HALF) return;
    bool vacuum[6];
    int count = 0;
    for (int side = 0; side < 6; ++side) {
        int3 nb = int3(i, j, k) + SIDES[side];
        vacuum[side] = false;
        if (any(nb < int3(0, 0, 0)) || nb.x >= params.n || nb.y >= params.m || nb.z >= params.n) continue;
        int b = cell(nb.x, nb.y, nb.z);
        vacuum[side] = fields[VOF_SOLID + uint(b)] == 0u && W(load(at_f(params.from) + uint(b))) <= EMPTY;
        if (vacuum[side]) count += 1;
    }
    if (count == 0 || count == 6) return;
    if (count == 1) {
        W rest = W(0);
        int open = 0;
        for (int side = 0; side < 6; ++side) {
            if (vacuum[side]) open = side; else rest += out_of(i, j, k, side);
        }
        push_out(i, j, k, open, -rest - out_of(i, j, k, open));
        return;
    }
    for (int axis = 0; axis < 3; ++axis) {
        int a = 2 * axis, b = 2 * axis + 1;
        if (vacuum[a] == vacuum[b]) continue;
        int open = vacuum[a] ? a : b, across = vacuum[a] ? b : a;
        push_out(i, j, k, open, -out_of(i, j, k, across) - out_of(i, j, k, open));
    }
}

// vof_q_through: the share of a cell that crosses a face along axis from cell a (lower) to b, at speed.
W through(int3 a, int3 b, int axis, Q speed) {
    if (speed == Q(0)) return W(0);
    int s = params.from;
    int3 donor = speed > Q(0) ? a : b, acceptor = speed > Q(0) ? b : a;
    int3 back = donor;
    back[axis] += speed > Q(0) ? -1 : 1;
    W fd = W(f_of(s, donor.x, donor.y, donor.z)), fa = W(f_of(s, acceptor.x, acceptor.y, acceptor.z));
    if (fd <= EMPTY) return W(0);
    W moved = over_step(abs(W(speed)));
    if (fd >= ONE && fa >= ONE) {
        W full = min(moved, ONE);
        return speed > Q(0) ? full : -full;
    }
    W gradient3[3];
    for (int d = 0; d < 3; ++d) {
        int3 hi = donor, lo = donor;
        hi[d] += 1;
        lo[d] -= 1;
        gradient3[d] = W(f_of(s, hi.x, hi.y, hi.z)) - W(f_of(s, lo.x, lo.y, lo.z));
    }
    W along = abs(gradient3[axis]);
    W across = max(abs(gradient3[(axis + 1) % 3]), abs(gradient3[(axis + 2) % 3]));
    bool use_acceptor = along >= across || fa <= EMPTY || W(f_of(s, back.x, back.y, back.z)) <= EMPTY;
    W fad = use_acceptor ? fa : fd;
    W cf = max(times(ONE - fad, moved) - (ONE - fd), W(0));
    W flux = min(times(fad, moved) + cf, fd);
    return speed > Q(0) ? flux : -flux;
}

// Flux: what crosses the six faces of a cell, then cut back into [0, 1] (vof_q_flux).
void flux(int i, int j, int k) {
    int c = cell(i, j, k), s = params.from, d = 1 - params.from;
    if (fields[VOF_SOLID + uint(c)] != 0u) {
        store(at_f(d) + uint(c), load(at_f(s) + uint(c)));
        return;
    }
    W total = W(load(at_f(s) + uint(c)));
    int3 here = int3(i, j, k);
    if (!solid(i + 1, j, k)) total -= through(here, int3(i + 1, j, k), 0, load(at_u(d) + uint(fu(i + 1, j, k))));
    if (!solid(i - 1, j, k)) total += through(int3(i - 1, j, k), here, 0, load(at_u(d) + uint(fu(i, j, k))));
    if (!solid(i, j + 1, k)) total -= through(here, int3(i, j + 1, k), 1, load(at_v(d) + uint(fv(i, j + 1, k))));
    if (!solid(i, j - 1, k)) total += through(int3(i, j - 1, k), here, 1, load(at_v(d) + uint(fv(i, j, k))));
    if (!solid(i, j, k + 1)) total -= through(here, int3(i, j, k + 1), 2, load(at_w(d) + uint(fw(i, j, k + 1))));
    if (!solid(i, j, k - 1)) total += through(int3(i, j, k - 1), here, 2, load(at_w(d) + uint(fw(i, j, k))));
    Q now = narrow(clamp(total, W(0), ONE));
    store(at_f(d) + uint(c), now);
#ifndef VOF_FIXED
    // What the next substep is planned by (vof_fastest): the fastest face of a cell with liquid, the highest row.
    if (now > EMPTY) {
        float fastest = 0.0;
        for (int side = 0; side < 6; ++side) fastest = max(fastest, abs(out_of(i, j, k, side)));
        InterlockedMax(fields[CLOCK + CLOCK_FASTEST], asuint(fastest));
        InterlockedMax(fields[CLOCK + CLOCK_TOP], uint(j + 1));
    }
#endif
}

#ifndef VOF_FIXED
// Plan (one thread): the next substep of the step of a drive, as physics.vof_substeps plans each of its own (a
// third of a crossing at the fastest face, a quarter of a cell's free fall, Harlow & Welch's bound, the
// upwinding), from what the last substep left; with colour 1 it starts the step, of extra.x s, and with colour 2 it
// only ends it. A substep that ran wrote the other set, which holds the state from now on.
void plan() {
    uint c = CLOCK;
    if (fields[c + CLOCK_RAN] != 0u) {
        fields[c + CLOCK_FROM] = 1u - fields[c + CLOCK_FROM];
        fields[c + CLOCK_RAN] = 0u;
    }
    float left = params.colour == 1 ? asfloat(params.extra.x) : params.colour == 2 ? 0.0 : asfloat(fields[c + CLOCK_LEFT]);
    float g = gravity(), fastest = asfloat(fields[c + CLOCK_FASTEST]), depth = max(float(fields[c + CLOCK_TOP]), 1.0);
    float step = min(left, min(0.25 * sqrt(2.0 / g), 1.0 / sqrt(g * depth)));
    if (fastest > 0.0) step = min(step, 1.0 / (3.0 * fastest));
    bool run = left > 0.0 && step > 0.0;
    uint corners = run ? (uint((params.n + 1) * (params.m + 1) * (params.n + 1)) + 63u) / 64u : 0u;
    uint cells = run ? (uint(params.n * params.m * params.n) + 63u) / 64u : 0u;
    fields[c + CLOCK_CORNERS] = corners; fields[c + CLOCK_CORNERS + 1] = 1u; fields[c + CLOCK_CORNERS + 2] = 1u;
    fields[c + CLOCK_CELLS] = cells; fields[c + CLOCK_CELLS + 1] = 1u; fields[c + CLOCK_CELLS + 2] = 1u;
    if (!run) return;
    fields[c + CLOCK_STEP] = asuint(step);
    fields[c + CLOCK_ALPHA] = asuint(min(1.3 * fastest * step, 1.0));
    fields[c + CLOCK_LEFT] = asuint(left - step);
    fields[c + CLOCK_FASTEST] = 0u;
    fields[c + CLOCK_TOP] = 0u;
    fields[c + CLOCK_RAN] = 1u;
}

// The sheet of the vessel the slosh stage draws: its surface less its still level (physics.fluid_shallow_heights),
// SHEET_CELLS across, and of each of its cells the floor less that level and whether it is wet (x 1, y wet).
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<float> sheet : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] StructuredBuffer<float2> sheet_floor : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);

// Pour (one thread a column): what a step pours into the columns within reach of the axis (physics.vof_pour), from
// the lowest cell with room, its momentum mixed into the face under each; then F over the rim cut. extra: F a
// column takes, reach (cells), the stream's speed (cells/s), the rim (cells over the floor of the grid).
void pour(int i, int k) {
    int n = params.n, m = params.m, s = params.from;
    float rise = asfloat(params.extra.x), within = asfloat(params.extra.y), speed = asfloat(params.extra.z), rim = asfloat(params.extra.w);
    float x = float(i) + 0.5 - 0.5 * float(n), z = float(k) + 0.5 - 0.5 * float(n);
    if (rise > 0.0 && x * x + z * z <= within * within && fields[VOF_SOLID + uint(cell(i, m - 1, k))] == 0u) {
        float left = rise;
        for (int j = 0; j < m && left > 0.0; ++j) {
            int c = cell(i, j, k);
            float f = load(at_f(s) + uint(c));
            if (fields[VOF_SOLID + uint(c)] != 0u || f >= 1.0) continue;
            float add = min(1.0 - f, left);
            if (speed > 0.0 && j > 0 && fields[VOF_SOLID + uint(cell(i, j - 1, k))] == 0u) {
                uint face = at_v(s) + uint(fv(i, j, k));
                store(face, max((load(face) * f - speed * add) / (f + add), -speed));
            }
            store(at_f(s) + uint(c), f + add);
            left -= add;
        }
    }
    for (int j = max(int(rim), 0); j < m; ++j) {
        int c = cell(i, j, k);
        if (fields[VOF_SOLID + uint(c)] == 0u) store(at_f(s) + uint(c), min(load(at_f(s) + uint(c)), clamp(rim - float(j), 0.0, 1.0)));
    }
}

// The liquid of a column of the grid (m over the floor of the grid) and whether it has any.
float column(int i, int k, out bool wet) {
    float sum = 0.0;
    wet = false;
    for (int j = 0; j < params.m; ++j) {
        int c = cell(i, j, k);
        if (fields[VOF_SOLID + uint(c)] == 0u) {sum += load(at_f(params.from) + uint(c)); wet = true;}
    }
    return sum * asfloat(params.extra.x);
}

// Columns (one thread a cell of the sheet): the liquid under a wet cell of the sheet, bilinear between the
// middles of the columns of the grid, as physics.vof_settle writes it. extra: dx (m), the half width (m).
void columns(int c) {
    int n = params.n;
    float dx = asfloat(params.extra.x), half = asfloat(params.extra.y);
    float2 base = sheet_floor[c];
    if (base.y == 0.0) return;
    int si = c % SHEET_CELLS, sk = c / SHEET_CELLS;
    float2 p = -half + (float2(si, sk) + 0.5) * 2.0 * half / float(SHEET_CELLS);
    float2 f = (p + half) / dx - 0.5;
    int2 i0 = clamp(int2(floor(f)), int2(0, 0), int2(n - 2, n - 2));
    float2 t = saturate(f - float2(i0));
    int2 own = clamp(int2((p + half) / dx), int2(0, 0), int2(n - 1, n - 1));
    bool wet;
    float mine = column(own.x, own.y, wet);
    for (int step = 1; !wet && step < n; ++step) {
        float share = 1.0 - float(step) / float(n);
        int2 toward = clamp(int2((p * share + half) / dx), int2(0, 0), int2(n - 1, n - 1));
        mine = column(toward.x, toward.y, wet);
    }
    float h[4];
    for (int q = 0; q < 4; ++q) {
        bool held;
        h[q] = column(i0.x + (q & 1), i0.y + (q >> 1), held);
        if (!held) h[q] = mine;
    }
    float low = lerp(h[0], h[1], t.x), high = lerp(h[2], h[3], t.x);
    sheet[c] = lerp(low, high, t.y) + base.x;
}

// Dry (one thread a cell of the sheet): a dry cell takes the mean of its wet neighbours.
void dry(int c) {
    if (sheet_floor[c].y != 0.0) return;
    int si = c % SHEET_CELLS, sk = c / SHEET_CELLS;
    float sum = 0.0, count = 0.0;
    int2 ways[4] = { int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1) };
    for (int q = 0; q < 4; ++q) {
        int2 o = int2(si, sk) + ways[q];
        if (any(o < int2(0, 0)) || any(o >= int2(SHEET_CELLS, SHEET_CELLS))) continue;
        int b = o.y * SHEET_CELLS + o.x;
        if (sheet_floor[b].y == 0.0) continue;
        sum += sheet[b];
        count += 1.0;
    }
    sheet[c] = count > 0.0 ? sum / count : 0.0;
}
#endif

[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    params = rows[0];
    int corners = params.kernel == KERNEL_PREDICT ? 1 : 0;
    int across = params.n + corners, up = params.m + corners;
    int index = int(id.x);
#ifndef VOF_FIXED
    if (params.kernel == KERNEL_PLAN) {
        if (index == 0) plan();
        return;
    }
    // The set, the substep and the upwinding are the clock's.
    params.from = int(fields[CLOCK + CLOCK_FROM]);
    params.step = fields[CLOCK + CLOCK_STEP];
    params.alpha = asint(fields[CLOCK + CLOCK_ALPHA]);
    if (params.kernel == KERNEL_POUR) {
        if (index < params.n * params.n) pour(index % params.n, index / params.n);
        return;
    }
    if (params.kernel == KERNEL_COLUMNS || params.kernel == KERNEL_DRY) {
        if (index < SHEET_CELLS * SHEET_CELLS) {
            if (params.kernel == KERNEL_COLUMNS) columns(index); else dry(index);
        }
        return;
    }
#endif
    if (index >= across * up * across) return;
    int i = index % across, j = (index / across) % up, k = index / (across * up);
    switch (params.kernel) {
    case KERNEL_PREDICT: predict(i, j, k); break;
    case KERNEL_RELAX: relax_pass(i, j, k); break;
    case KERNEL_SURFACE: surface(i, j, k); break;
    default: flux(i, j, k); break;
    }
}
