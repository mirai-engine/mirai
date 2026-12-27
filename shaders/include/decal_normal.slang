// How the decal targets hold what a decal turns of a normal: half of the
// difference around DECAL_NORMAL_STILL, premultiplied by the coverage as the
// other values. The bytes round what a blend leaves of it, so a turn under
// DECAL_TURN_LEAST is that rounding and none.
#ifndef MIRAI_DECAL_NORMAL_SLANG
#define MIRAI_DECAL_NORMAL_SLANG
#include "common.slang"

static const float DECAL_TURN_LEAST = 0.015;

float3 decal_turn_encode(float3 turn) { return 0.5 * turn + DECAL_NORMAL_STILL; }
float3 decal_turn_decode(float4 stored) {
    float3 turn = 2.0 * (stored.xyz - DECAL_NORMAL_STILL * stored.a);
    return dot(turn, turn) > DECAL_TURN_LEAST * DECAL_TURN_LEAST ? turn : float3(0.0);
}
#endif
