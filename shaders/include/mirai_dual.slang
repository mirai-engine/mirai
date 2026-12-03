// Values with their screen derivatives, dual numbers of two directions: a
// Mirai_Dual* holds a value and how much it changes to the next pixel of the
// image along x (dx) and along y (dy). What a Surface program computes from
// mirai_uv0(ctx), mirai_uv1(ctx), mirai_world_position(ctx) or
// mirai_vertex_normal(ctx) through their arithmetic (mirai_dual_ops.slang)
// carries its derivatives exactly, the chain rule applied term by term, and
// mirai_sample_texture filters by them in any branch, with no derivative
// across the pixels of a quad. Every stage that draws materials sees these
// types; only programs see the arithmetic, whose overloads of the operators
// and intrinsics Slang would otherwise check in each stage.
module mirai_dual;
public struct Mirai_Dual { public float value; public float dx; public float dy; };
public struct Mirai_Dual2 { public float2 value; public float2 dx; public float2 dy; };
public struct Mirai_Dual3 { public float3 value; public float3 dx; public float3 dy; };
public struct Mirai_Dual4 { public float4 value; public float4 dx; public float4 dy; };

// A dual of a constant, and one of a value and its derivatives.
#define MIRAI_DUAL_MAKE(D, T) \
public D mirai_dual(T value) { D r; r.value = value; r.dx = T(0.0); r.dy = T(0.0); return r; } \
public D mirai_dual(T value, T dx, T dy) { D r; r.value = value; r.dx = dx; r.dy = dy; return r; }
MIRAI_DUAL_MAKE(Mirai_Dual, float)
MIRAI_DUAL_MAKE(Mirai_Dual2, float2)
MIRAI_DUAL_MAKE(Mirai_Dual3, float3)
MIRAI_DUAL_MAKE(Mirai_Dual4, float4)
