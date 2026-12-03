// How a sun pattern (fog.Sun_Pattern) keeps its repeats from lining up, shared by the fog and by whoever
// draws the same pattern on what it lights: a second reading of it turned by the angle of a 3-4-5 triangle,
// which shares its grid every 5 repeats, chosen against the first in patches.
#ifndef FOG_PATTERN_SLANG
#define FOG_PATTERN_SLANG

// The texel of the second reading, of a texel of the first.
float2 sun_pattern_turn(float2 texel) { return float2(0.6 * texel.x - 0.8 * texel.y, 0.8 * texel.x + 0.6 * texel.y); }

// The share of the second reading at a place, in turns of the period of the patches (x and z).
float sun_pattern_choice(float2 turns) {
    float2 far = turns * 6.2831853;
    return smoothstep(-0.6, 0.6, sin(21.0 * far.x + 9.0 * far.y) + sin(-8.0 * far.x + 20.0 * far.y));
}
#endif
