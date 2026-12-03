// The arithmetic of the dual numbers of mirai_dual.slang, for programs: the
// generated headers of the programs include it after mirai_material.slang.
// What a program computes from duals through the operators and the functions
// below carries its derivatives. A plain value mixes in as a constant: its
// derivatives are zero. Comparisons and branches read .value.
module mirai_dual_ops;
__exported import mirai_dual;

// Of each of the four types D of values T (B their comparisons): the
// arithmetic with another D or a constant, and the functions, each the
// derivative of its value times those of its argument.
#define MIRAI_DUAL_OPS(D, T, B) \
public D mirai_dual_chain(D a, T value, T slope) { return mirai_dual(value, slope * a.dx, slope * a.dy); } \
public D operator-(D a) { return mirai_dual(-a.value, -a.dx, -a.dy); } \
public D operator+(D a, D b) { return mirai_dual(a.value + b.value, a.dx + b.dx, a.dy + b.dy); } \
public D operator+(D a, T b) { return mirai_dual(a.value + b, a.dx, a.dy); } \
public D operator+(T a, D b) { return mirai_dual(a + b.value, b.dx, b.dy); } \
public D operator-(D a, D b) { return mirai_dual(a.value - b.value, a.dx - b.dx, a.dy - b.dy); } \
public D operator-(D a, T b) { return mirai_dual(a.value - b, a.dx, a.dy); } \
public D operator-(T a, D b) { return mirai_dual(a - b.value, -b.dx, -b.dy); } \
public D operator*(D a, D b) { return mirai_dual(a.value * b.value, a.dx * b.value + a.value * b.dx, a.dy * b.value + a.value * b.dy); } \
public D operator*(D a, T b) { return mirai_dual(a.value * b, a.dx * b, a.dy * b); } \
public D operator*(T a, D b) { return mirai_dual(a * b.value, a * b.dx, a * b.dy); } \
public D operator/(D a, D b) { \
    T denominator = T(1.0) / (b.value * b.value); \
    T by_a = b.value * denominator, by_b = -a.value * denominator; \
    return mirai_dual(a.value / b.value, by_a * a.dx + by_b * b.dx, by_a * a.dy + by_b * b.dy); \
} \
public D operator/(D a, T b) { return mirai_dual(a.value / b, a.dx / b, a.dy / b); } \
public D operator/(T a, D b) { return mirai_dual(a) / b; } \
public D abs(D a) { return mirai_dual_chain(a, abs(a.value), select(a.value >= T(0.0), T(1.0), T(-1.0))); } \
public D sin(D a) { return mirai_dual_chain(a, sin(a.value), cos(a.value)); } \
public D cos(D a) { return mirai_dual_chain(a, cos(a.value), -sin(a.value)); } \
public D tan(D a) { T c = cos(a.value); return mirai_dual_chain(a, tan(a.value), T(1.0) / (c * c)); } \
public D asin(D a) { return mirai_dual_chain(a, asin(a.value), rsqrt(max(T(1.0) - a.value * a.value, T(0.00001)))); } \
public D acos(D a) { return mirai_dual_chain(a, acos(a.value), -rsqrt(max(T(1.0) - a.value * a.value, T(0.00001)))); } \
public D atan(D a) { return mirai_dual_chain(a, atan(a.value), T(1.0) / (a.value * a.value + T(1.0))); } \
public D sqrt(D a) { return mirai_dual_chain(a, sqrt(a.value), T(0.5) * rsqrt(max(a.value, T(0.00001)))); } \
public D rsqrt(D a) { return mirai_dual_chain(a, rsqrt(a.value), T(-0.5) * rsqrt(a.value) / a.value); } \
public D rcp(D a) { T r = T(1.0) / a.value; return mirai_dual_chain(a, r, -r * r); } \
public D exp(D a) { T e = exp(a.value); return mirai_dual_chain(a, e, e); } \
public D exp2(D a) { T e = exp2(a.value); return mirai_dual_chain(a, e, e * T(0.693147)); } \
public D log(D a) { return mirai_dual_chain(a, log(a.value), T(1.0) / a.value); } \
public D log2(D a) { return mirai_dual_chain(a, log2(a.value), T(1.442695) / a.value); } \
public D log10(D a) { return mirai_dual_chain(a, log10(a.value), T(0.4342945) / a.value); } \
public D saturate(D a) { return mirai_dual_chain(a, saturate(a.value), select(a.value > T(0.0), select(a.value < T(1.0), T(1.0), T(0.0)), T(0.0))); } \
public D frac(D a) { return mirai_dual(frac(a.value), a.dx, a.dy); } \
public D floor(D a) { return mirai_dual(floor(a.value)); } \
public D ceil(D a) { return mirai_dual(ceil(a.value)); } \
public D round(D a) { return mirai_dual(round(a.value)); } \
public D fmod(D a, T b) { return mirai_dual(fmod(a.value, b), a.dx, a.dy); } \
public D min(D a, D b) { B lower = a.value < b.value; return mirai_dual(select(lower, a.value, b.value), select(lower, a.dx, b.dx), select(lower, a.dy, b.dy)); } \
public D min(D a, T b) { return min(a, mirai_dual(b)); } \
public D max(D a, D b) { B higher = a.value > b.value; return mirai_dual(select(higher, a.value, b.value), select(higher, a.dx, b.dx), select(higher, a.dy, b.dy)); } \
public D max(D a, T b) { return max(a, mirai_dual(b)); } \
public D clamp(D a, T low, T high) { return min(max(a, low), high); } \
public D pow(D a, D b) { \
    T p = pow(a.value, b.value); \
    return mirai_dual(p, p * (b.dx * log(a.value) + (b.value / a.value) * a.dx), p * (b.dy * log(a.value) + (b.value / a.value) * a.dy)); \
} \
public D pow(D a, T b) { return pow(a, mirai_dual(b)); } \
public D atan2(D a, D b) { \
    T denominator = T(1.0) / (a.value * a.value + b.value * b.value); \
    T by_a = b.value * denominator, by_b = -a.value * denominator; \
    return mirai_dual(atan2(a.value, b.value), by_a * a.dx + by_b * b.dx, by_a * a.dy + by_b * b.dy); \
} \
public D lerp(D a, D b, D s) { return mirai_dual(lerp(a.value, b.value, s.value), lerp(a.dx, b.dx, s.value) + s.dx * (b.value - a.value), lerp(a.dy, b.dy, s.value) + s.dy * (b.value - a.value)); } \
public D lerp(D a, D b, T s) { return lerp(a, b, mirai_dual(s)); } \
public D smoothstep(T low, T high, D x) { D t = saturate((x - low) / (high - low)); return t * t * (T(3.0) - T(2.0) * t); } \
public D select(bool c, D a, D b) { return c ? a : b; }
MIRAI_DUAL_OPS(Mirai_Dual, float, bool)
MIRAI_DUAL_OPS(Mirai_Dual2, float2, bool2)
MIRAI_DUAL_OPS(Mirai_Dual3, float3, bool3)
MIRAI_DUAL_OPS(Mirai_Dual4, float4, bool4)

// Of the vectors D of values T: with a scalar dual or value, the product,
// the quotient and lerp, and dot, length and normalize.
#define MIRAI_DUAL_VECTOR(D, T) \
public D operator*(D a, Mirai_Dual b) { return mirai_dual(a.value * b.value, a.dx * b.value + a.value * b.dx, a.dy * b.value + a.value * b.dy); } \
public D operator*(Mirai_Dual a, D b) { return b * a; } \
public D operator*(D a, float b) { return mirai_dual(a.value * b, a.dx * b, a.dy * b); } \
public D operator*(float a, D b) { return b * a; } \
public D operator/(D a, Mirai_Dual b) { return a * rcp(b); } \
public D operator/(D a, float b) { return a * (1.0 / b); } \
public D lerp(D a, D b, Mirai_Dual s) { return mirai_dual(lerp(a.value, b.value, s.value), lerp(a.dx, b.dx, s.value) + s.dx * (b.value - a.value), lerp(a.dy, b.dy, s.value) + s.dy * (b.value - a.value)); } \
public Mirai_Dual dot(D a, D b) { return mirai_dual(dot(a.value, b.value), dot(a.dx, b.value) + dot(a.value, b.dx), dot(a.dy, b.value) + dot(a.value, b.dy)); } \
public Mirai_Dual dot(D a, T b) { return mirai_dual(dot(a.value, b), dot(a.dx, b), dot(a.dy, b)); } \
public Mirai_Dual length(D a) { return sqrt(dot(a, a)); } \
public D normalize(D a) { return a * rsqrt(dot(a, a)); }
MIRAI_DUAL_VECTOR(Mirai_Dual2, float2)
MIRAI_DUAL_VECTOR(Mirai_Dual3, float3)
MIRAI_DUAL_VECTOR(Mirai_Dual4, float4)

public Mirai_Dual3 cross(Mirai_Dual3 a, Mirai_Dual3 b) {
    return mirai_dual(cross(a.value, b.value),
        a.dx.yzx * b.value.zxy + a.value.yzx * b.dx.zxy - a.dx.zxy * b.value.yzx - a.value.zxy * b.dx.yzx,
        a.dy.yzx * b.value.zxy + a.value.yzx * b.dy.zxy - a.dy.zxy * b.value.yzx - a.value.zxy * b.dy.yzx);
}

// Components, and vectors of them.
public Mirai_Dual mirai_dual_x(Mirai_Dual2 a) { return mirai_dual(a.value.x, a.dx.x, a.dy.x); }
public Mirai_Dual mirai_dual_y(Mirai_Dual2 a) { return mirai_dual(a.value.y, a.dx.y, a.dy.y); }
public Mirai_Dual mirai_dual_x(Mirai_Dual3 a) { return mirai_dual(a.value.x, a.dx.x, a.dy.x); }
public Mirai_Dual mirai_dual_y(Mirai_Dual3 a) { return mirai_dual(a.value.y, a.dx.y, a.dy.y); }
public Mirai_Dual mirai_dual_z(Mirai_Dual3 a) { return mirai_dual(a.value.z, a.dx.z, a.dy.z); }
public Mirai_Dual mirai_dual_x(Mirai_Dual4 a) { return mirai_dual(a.value.x, a.dx.x, a.dy.x); }
public Mirai_Dual mirai_dual_y(Mirai_Dual4 a) { return mirai_dual(a.value.y, a.dx.y, a.dy.y); }
public Mirai_Dual mirai_dual_z(Mirai_Dual4 a) { return mirai_dual(a.value.z, a.dx.z, a.dy.z); }
public Mirai_Dual mirai_dual_w(Mirai_Dual4 a) { return mirai_dual(a.value.w, a.dx.w, a.dy.w); }
public Mirai_Dual2 mirai_dual_xy(Mirai_Dual3 a) { return mirai_dual(a.value.xy, a.dx.xy, a.dy.xy); }
public Mirai_Dual2 mirai_dual_xy(Mirai_Dual4 a) { return mirai_dual(a.value.xy, a.dx.xy, a.dy.xy); }
public Mirai_Dual3 mirai_dual_xyz(Mirai_Dual4 a) { return mirai_dual(a.value.xyz, a.dx.xyz, a.dy.xyz); }
public Mirai_Dual2 mirai_dual2(Mirai_Dual x, Mirai_Dual y) { return mirai_dual(float2(x.value, y.value), float2(x.dx, y.dx), float2(x.dy, y.dy)); }
public Mirai_Dual2 mirai_dual2(Mirai_Dual s) { return mirai_dual2(s, s); }
public Mirai_Dual3 mirai_dual3(Mirai_Dual x, Mirai_Dual y, Mirai_Dual z) { return mirai_dual(float3(x.value, y.value, z.value), float3(x.dx, y.dx, z.dx), float3(x.dy, y.dy, z.dy)); }
public Mirai_Dual3 mirai_dual3(Mirai_Dual2 xy, Mirai_Dual z) { return mirai_dual(float3(xy.value, z.value), float3(xy.dx, z.dx), float3(xy.dy, z.dy)); }
public Mirai_Dual3 mirai_dual3(Mirai_Dual s) { return mirai_dual3(s, s, s); }
public Mirai_Dual4 mirai_dual4(Mirai_Dual x, Mirai_Dual y, Mirai_Dual z, Mirai_Dual w) { return mirai_dual(float4(x.value, y.value, z.value, w.value), float4(x.dx, y.dx, z.dx, w.dx), float4(x.dy, y.dy, z.dy, w.dy)); }
public Mirai_Dual4 mirai_dual4(Mirai_Dual3 xyz, Mirai_Dual w) { return mirai_dual(float4(xyz.value, w.value), float4(xyz.dx, w.dx), float4(xyz.dy, w.dy)); }
public Mirai_Dual4 mirai_dual4(Mirai_Dual s) { return mirai_dual4(s, s, s, s); }
