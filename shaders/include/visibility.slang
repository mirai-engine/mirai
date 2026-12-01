// The visibility target: of each pixel of a view, the copy of the cull nearest
// there plus one (0: none) and its triangle of the indices, by the depth test
// of the hardware. program_depth.frag gives each pixel the depth of the class
// of its Surface program, and resolve.frag runs the material of each pixel once.
#ifndef MIRAI_VISIBILITY_SLANG
#define MIRAI_VISIBILITY_SLANG
#include "copy.slang"

[[vk::binding(SLOT_VISIBILITY, 0)]] Texture2D<uint2> visibility : register(MIRAI_REGISTER(t, SLOT_VISIBILITY), space0);

// The Surface program a pixel of a copy is resolved by, from that of its
// material; 0: none. A program
// with a detail (render.Program.detail) gives its pixels to the row where a
// pixel spans more than twice that detail, and between once and twice it in
// the pattern of the fade, which the TAA blends: what the program adds there is
// finer than a pixel. span: of a pixel at the nearest of the copy it shows.
uint pixel_program(uint program, float detail, uint2 pixel, float span) {
    if (program == 0u || detail <= 0.0) return program;
    return fade_pixel_left(pixel, saturate(span / detail - 1.0)) ? 0u : program;
}
// The depth of a class of the pixels of a program, past that of no class: a
// device that rounds to the nearest step of the depth and one that truncates
// store the same one, from what program_depth.frag writes and from what the
// resolve draws.
float resolve_depth(uint resolve_class) { return (float(resolve_class + 1u) + 0.25) * (1.0 / 65535.0); }

// How wide a pixel is at a depth the raster left.
float pixel_span(float2 pixel, float depth) {
    float2 ndc = float2(pixel.x * frame.inv_resolution.x * 2.0 - 1.0, 1.0 - pixel.y * frame.inv_resolution.y * 2.0);
    float4 from_eye = mul(frame.inv_view_proj, float4(ndc, depth, 1.0));
    return frame.footprint.x + frame.footprint.y * dot(frame.camera_forward.xyz, from_eye.xyz / from_eye.w);
}

// The edge functions of a triangle a pixel shows, from the clip positions of
// its corners as the raster had them: what gives the weights whose sum of the
// corners projects to a point of the screen, which hold for corners behind
// the eye too (homogeneous rasterization, Olano and Greer 1997), and for a
// point off the triangle, along its plane.
struct Visibility_Edges {
    float3 a, b, c;
};
Visibility_Edges visibility_edges(float4 a, float4 b, float4 c) {
    float3 ra = a.xyw, rb = b.xyw, rc = c.xyw;
    Visibility_Edges e;
    e.a = cross(rb, rc);
    e.b = cross(rc, ra);
    e.c = cross(ra, rb);
    return e;
}
// The weights of the corners at a point of the screen, in pixels.
float3 visibility_barycentrics(Visibility_Edges e, float2 pixel) {
    float3 p = float3(pixel.x * frame.inv_resolution.x * 2.0 - 1.0, 1.0 - pixel.y * frame.inv_resolution.y * 2.0, 1.0);
    float3 w = float3(dot(e.a, p), dot(e.b, p), dot(e.c, p));
    float sum = w.x + w.y + w.z;
    return abs(sum) > 1e-30 ? w / sum : float3(1.0, 0.0, 0.0);
}
// The weights at a pixel, and how they change to the next ones along x and y.
void visibility_barycentrics(Visibility_Edges e, float2 pixel, out float3 w, out float3 wx, out float3 wy) {
    float2 step = frame.inv_resolution * float2(2.0, -2.0);
    float3 p = float3(pixel * step + float2(-1.0, 1.0), 1.0);
    float3 here = float3(dot(e.a, p), dot(e.b, p), dot(e.c, p));
    float3 right = here + float3(e.a.x, e.b.x, e.c.x) * step.x;
    float3 down = here + float3(e.a.y, e.b.y, e.c.y) * step.y;
    float sum = here.x + here.y + here.z;
    bool held = abs(sum) > 1e-30;
    w = held ? here / sum : float3(1.0, 0.0, 0.0);
    wx = held ? right / (right.x + right.y + right.z) - w : float3(0.0);
    wy = held ? down / (down.x + down.y + down.z) - w : float3(0.0);
}
// Whether the triangle whose first corner is at `a` is counter-clockwise on
// the screen: the sign of the homogeneous determinant, which holds behind
// the eye too.
bool visibility_counterclockwise(Visibility_Edges e, float4 a) { return dot(a.xyw, e.a) > 0.0; }
#endif
