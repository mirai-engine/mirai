// The media of a view (render.Render_Resource.Media): a volume along its frustum
// whose cells hold, from the eye to their far side, the light the media turn
// towards the eye (rgb) and what they let through (a). Slices of about
// scale / slices metres near the eye grow with the distance to `distance`;
// past it each slice is further than the one before by the same ratio up to
// `reach`, and the last goes on without end. Needs scene.slang.
#ifndef MEDIA_GRID_SLANG
#define MEDIA_GRID_SLANG
#include "bspline.slang"

// render.Media_Grid.
struct Media_Grid {
    uint4 cells;    // columns, rows, slices to distance, slices past it
    float distance; // metres along the view the slices reach
    float scale;    // metres: about where slices start growing with the distance
    float reach;    // metres along the view where the last slice past them begins
    uint valid;     // 1: the view has media
};

// The depth along the view where slice coordinate s lies, and back.
float media_slice_depth(Media_Grid g, float s) {
    return g.scale * (pow(1.0 + g.distance / g.scale, s / float(g.cells.z)) - 1.0);
}
float media_depth_slice(Media_Grid g, float depth) {
    return float(g.cells.z) * log2(1.0 + max(depth, 0.0) / g.scale) / log2(1.0 + g.distance / g.scale);
}

// Past the slices to distance, the depth of the far side of slice j of those beyond.
float media_far_depth(Media_Grid g, uint j) {
    return g.distance * pow(g.reach / g.distance, float(j + 1u) / float(g.cells.w - 1u));
}

// The slice coordinate of a depth among all of them; empty: past the last.
float media_seen_slice(Media_Grid g, float depth, bool empty) {
    if (empty) return float(g.cells.z + g.cells.w);
    if (depth <= g.distance) return media_depth_slice(g, depth);
    return min(float(g.cells.z) + float(g.cells.w - 1u) * log2(depth / g.distance) / log2(g.reach / g.distance), float(g.cells.z + g.cells.w - 1u));
}

// The depth of slice coordinate s among all of them, back from media_seen_slice.
float media_cell_depth(Media_Grid g, float s) {
    if (s <= float(g.cells.z)) return media_slice_depth(g, s);
    return g.distance * pow(g.reach / g.distance, (s - float(g.cells.z)) / float(g.cells.w - 1u));
}

// The light the media turn towards the eye from it to a depth along the ray
// of uv, and what they let through: a cell holds them up to its far side.
float4 media_seen(Texture3D<float4> media, Media_Grid g, float2 uv, float depth, bool empty) {
    float s = media_seen_slice(g, depth, empty);
    // Continuous slopes across columns keep bright shafts from outlining
    // the lattice. Keep depth linear so no later slice leaks through a wall.
    float z = max(s - 0.5, 0.5) / float(g.cells.z + g.cells.w);
    float2 a, b, low, high;
    bspline_taps(uv, float2(g.cells.xy), a, b, low, high);
    float4 f = low.y * (low.x * media.SampleLevel(linear_sampler, float3(a, z), 0.0)
                     + high.x * media.SampleLevel(linear_sampler, float3(b.x, a.y, z), 0.0))
             + high.y * (low.x * media.SampleLevel(linear_sampler, float3(a.x, b.y, z), 0.0)
                      + high.x * media.SampleLevel(linear_sampler, float3(b, z), 0.0));
    return s < 1.0 ? lerp(float4(0.0, 0.0, 0.0, 1.0), f, s) : f;
}

// Below this share of the light let through from the eye to `from`, the
// media past it are laid as if this much were: what is behind is not seen.
#define MEDIA_FROM_LEAST 1e-3

// Those from the depth `from` along the ray of uv (0: the eye) to a depth:
// the light they turn towards `from` and what they let through, for what the
// media from the eye to `from` are laid over later, as glass is.
float4 media_seen_from(Texture3D<float4> media, Media_Grid g, float2 uv, float from, float depth, bool empty) {
    float4 seen = media_seen(media, g, uv, depth, empty);
    if (!(from > 0.0)) return seen;
    float4 front = media_seen(media, g, uv, from, false);
    float through = 1.0 / max(front.a, MEDIA_FROM_LEAST);
    return float4(max(seen.rgb - front.rgb, 0.0) * through, min(seen.a * through, 1.0));
}

struct Media_Between { float3 sent; float3 kept; };

// The grid has already filtered the scattered light through water. Its alpha only
// accounts for fog. Behind a window only the wet distance from the fragment
// to the pane remains. The glass pass handles the segment in front of it.
Media_Between media_over(Texture3D<float4> media, Media_Grid g, float3 position, float from, float water_from = 0.0) {
    Media_Between result = {float3(0.0), float3(1.0)};
    if (g.valid != 0u) {
        float4 clip = view_clip_unjittered(position);
        if (!(clip.w > 0.0)) return result;
        float2 uv = saturate(clip.xy / clip.w * float2(0.5, -0.5) + 0.5);
        float4 fog = media_seen_from(media, g, uv, from, view_depth(position), false);
        result.sent = fog.rgb;
        result.kept = fog.aaa;
    }
    if (frame.media.counts.x != 0u && (from == 0.0 || water_from > 0.0)) {
        float path = eye_distance(position), wet = path - media_clear();
        if (water_from > 0.0) path *= saturate(1.0 - water_from / max(view_depth(position), 1e-6));
        result.kept *= medium_through(position, to_eye(position), min(path, wet));
    }
    return result;
}
#endif
