// The depth of a pixel, as opaque_depth_at of scene.slang returns it: the distance
// along the view, 0 where nothing was drawn and, with nested views,
// negative in the pixels one of them drew. No arithmetic is done on the
// raw value: these decode it. A source that decodes depth includes this, so
// only its stages change with nested views.
#ifndef MIRAI_DEPTH_SLANG
#define MIRAI_DEPTH_SLANG
bool depth_empty(float depth) { return depth == 0.0; }
// An uncovered pixel belongs to the front pass, over the medium already applied to the scene.
bool behind_layer(float depth, float layer) { return layer > 0.0 && depth > layer * 1.0001 + 1e-4; }
// Whether the interval of a pass that ends at `far` (0 none) holds a depth. glass: of glass past the layer, which
// the layer itself, where the interval ends at it, is not.
bool before_layer(float depth, float far, bool glass) {
    return !(far > 0.0) || (glass ? behind_layer(far, depth) : !behind_layer(depth, far));
}
#ifdef MIRAI_NESTED_VIEWS
float depth_distance(float depth) { return abs(depth); }
bool depth_nested(float depth) { return depth < 0.0; }
bool depth_same_side(float a, float b) { return (a < 0.0) == (b < 0.0); }
#else
float depth_distance(float depth) { return depth; }
bool depth_nested(float depth) { return false; }
bool depth_same_side(float a, float b) { return true; }
#endif
#endif
