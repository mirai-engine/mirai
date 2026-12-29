//! mirai surface Half_Unlit
// The standard model of its material, unlit over the first half of its u
// alone: what a program that says it of a point is checked with.
namespace Half_Unlit {
struct Parameters {};
Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s=mirai_surface_standard(ctx);
    if (ctx.uv0.x<0.5) s.unlit=true;
    return s;
}
}
