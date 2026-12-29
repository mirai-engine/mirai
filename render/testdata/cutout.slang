//! mirai surface Cutout
//! parameter edge {"default":0,"min":-100,"max":100}
// A black surface that ends where the world passes edge metres along X: what
// a program cuts its masked materials by, for the view and for the maps of
// the shadows, whatever their mask map covers.
namespace Cutout {
struct Parameters {float edge;};
Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s=mirai_surface_default(ctx);
    s.base_color=float3(0.0);
    s.alpha=ctx.world_position.x<p.edge?1.0:0.0;
    return s;
}
}
