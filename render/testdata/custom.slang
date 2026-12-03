//! mirai surface Custom
// A surface that glows with the four numbers the game gives the instance of
// a batch that shows it (Mirai_Surface_Context.custom), black elsewhere:
// what the custom numbers of the instances of batches are checked with.
namespace Custom {
struct Parameters {};
Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s=mirai_surface_default(ctx);
    s.base_color=float3(0.0);
    s.emission=ctx.custom.rgb;
    return s;
}
}
