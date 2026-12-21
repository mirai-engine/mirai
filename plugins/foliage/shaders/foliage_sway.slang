//! mirai constant SWAY_TURBULENCE float ../runtime/wind.odin
//! mirai constant SWAY_TURBULENCE_LEAN float ../runtime/wind.odin
//! mirai constant SWAY_TURBULENCE_HEIGHT float ../runtime/wind.odin
//! mirai constant WIND_SPEED_MAX float ../runtime/wind.odin
// How the wind sways foliage, the one way of the hook of the vertices of its
// batches (foliage_vertex.slang).
// Gusts cross the ground along two directions, each plant a little apart from
// those beside it and swung across the wind as well as along it; a plant
// bends in an arc, more the higher a point stands, and its blades and leaves
// stir each on their own. Whatever moves in time does so by the time it is
// given, so the frame before is found by the same functions.
#ifndef FOLIAGE_SWAY_SLANG
#define FOLIAGE_SWAY_SLANG
#include "origin.slang"
#include <constants/plugins/foliage.slang>
// Radians a metre along x and z of the world, of the waves of the gusts: two
// across each other some 8 and 10 m long, and the lulls, 60 m long.
#define FOLIAGE_GUST_WAVE float2(0.37, 0.71)
#define FOLIAGE_GUST_CROSS float2(-0.53, 0.29)
#define FOLIAGE_GUST_LULL float2(0.09, -0.05)
// Of the two waves half a metre long that tell a plant from those beside it.
#define FOLIAGE_APART_WAVE float2(13.7, 7.3)
#define FOLIAGE_APART_CROSS float2(-6.1, 11.9)
#define FOLIAGE_GUST_ACROSS 0.24 // of the lean of the strongest gust, the most a plant swings across the wind
#define FOLIAGE_BEAT_RATE 0.5 // cycles a second of the beat of a plant: what stirs in it does so 1, 2 or 3 times a beat
#define FOLIAGE_FLUTTER_WAVE float3(4.1, 3.3, 3.7) // radians a metre of the plant: leaves a hand apart flutter apart
#define FOLIAGE_FLUTTER_ROOT 0.25 // metres over where its plant stands from which a leaf flutters whole
// Radians a metre of the plant, of the waves its blades stir by: blades a
// hand apart stir apart, and one stirs nearly as a whole along its height.
#define FOLIAGE_STIR_ALONG float3(23.0, 3.1, 11.0)
#define FOLIAGE_STIR_ACROSS float3(-9.0, 2.3, 27.0)
#define FOLIAGE_STIR_UP float3(17.0, 4.7, -19.0)
#define FOLIAGE_STIR_FINE float3(-31.0, 5.3, 14.0)
#define FOLIAGE_BEND_ROOT 0.3 // of the lean of its plant, what a point at the ground turns by
#define FOLIAGE_BEND_WHOLE 0.7 // metres over the ground from which a point turns by all of it

// Where a plant stands in the waves of the wind, radians.
struct Foliage_Wave {
    float3 gust;  // in the two waves of the gusts and that of the lulls
    float2 apart; // in the two waves that tell it from the plants beside it
};

// The phase of a wave of `wave` radians a metre along x and z at a place
// relative to an origin: what the origin adds to it is taken in whole turns,
// so no one may take a part of it.
float foliage_wave_phase(float3 at, int3 origin, float2 wave) {
    return origin_phase(origin, float3(wave.x, 0.0, wave.y) / 6.2831853) * 6.2831853 + dot(at.xz, wave);
}

Foliage_Wave foliage_wave(float3 at, int3 origin) {
    Foliage_Wave w;
    w.gust = float3(foliage_wave_phase(at, origin, FOLIAGE_GUST_WAVE), foliage_wave_phase(at, origin, FOLIAGE_GUST_CROSS), foliage_wave_phase(at, origin, FOLIAGE_GUST_LULL));
    w.apart = float2(foliage_wave_phase(at, origin, FOLIAGE_APART_WAVE), foliage_wave_phase(at, origin, FOLIAGE_APART_CROSS));
    return w;
}

// How much of its lean a plant takes where it stands in the waves at `time`
// seconds, in a wind of `gusts` cycles a second: x along the wind, from 0.14
// to 0.97, and y across it, up to FOLIAGE_GUST_ACROSS either way; never
// longer than 1. Each plant is up to a quarter of a cycle apart from the
// gust that crosses it and takes from 0.76 to all of it, by where it stands.
float2 foliage_gust(float gusts, Foliage_Wave w, float time) {
    float t = time * gusts * 6.2831853;
    float apart = 0.9 * sin(w.apart.x) + 0.6 * sin(w.apart.y);
    float along = 0.45 * sin(w.gust.x + t + apart) + 0.3 * sin(w.gust.y + t * 1.31 + 1.7 - 0.7 * apart) + 0.25 * sin(w.gust.z + t * 0.43);
    float across = 0.6 * sin(w.gust.y - w.gust.x + t * 0.77 + 2.0 * apart) + 0.4 * sin(w.apart.x + w.apart.y + t * 1.9);
    return float2((0.58 + 0.39 * along) * (0.88 + 0.12 * sin(w.apart.x - w.apart.y)), FOLIAGE_GUST_ACROSS * across);
}

// The beat of a plant at `time` seconds, radians past a whole turn: what
// stirs in it reads it a whole number of times, so the turns it drops as the
// time goes move nothing. Plants beside each other beat apart.
float foliage_beat(Foliage_Wave w, float time) {
    return (1.0 + frac(time * FOLIAGE_BEAT_RATE) + frac((w.apart.y + w.gust.x) / 6.2831853)) * 6.2831853;
}

// How much of what the wind does a plant standing at `pivot` takes: all of it
// near the eye, falling to none over the last quarter of the metres the wind
// reaches from it (Frame.cut.z: render.Settings.wind_distance); none where
// that is 0, the wind off.
float foliage_wind_fade(float3 pivot) {
    float reach = frame.cut.z;
    if (!(reach > 0.0)) return 0.0;
    return 1.0 - smoothstep(0.75 * reach, reach, length(pivot - frame.camera_position.xyz));
}

// The lean of a plant in a wind of velocity `wind` (m/s), radians along x and
// z of the space its up is +y in: by `weight` and `amount` (radians per m/s:
// foliage.sway_amount of its type), as much of it as `gust` says
// (foliage_gust) along the wind and across it. A vertical wind leans nothing,
// and one past foliage.WIND_SPEED_MAX leans as much as it.
float2 foliage_wind_lean(float3 wind, float2 gust, float weight, float amount) {
    float speed = length(wind);
    if (speed > WIND_SPEED_MAX) wind *= WIND_SPEED_MAX / speed;
    return (wind.xz * gust.x + float2(-wind.z, wind.x) * gust.y) * (amount * weight);
}

// The metres the leaves of a plant flutter in that wind, by `amount` (metres
// per m/s: foliage.flutter_amount of its type): as much more in a gust as the
// plant leans. None for a type that does not flutter, or in a calm.
float foliage_wind_flutter(float3 wind, float2 gust, float amount) {
    return amount * min(length(wind.xz), WIND_SPEED_MAX) * gust.x;
}

// Where a leaf `rest` metres from where its plant stands goes as it
// flutters by `flutter` (x: metres, foliage_wind_flutter weighed by its
// vertex color; y: the beat of its plant), from where its plant bends it:
// round a loop up and down and along the lean, three times a beat, and from
// side to side across it twice a beat, apart from the leaves a hand away;
// never farther than those metres. What is at the ground or under it stays.
float3 foliage_flutter(float3 rest, float2 lean, float2 flutter) {
    float s, c;
    sincos(3.0 * flutter.y + dot(rest, FOLIAGE_FLUTTER_WAVE), s, c);
    float across = sin(2.0 * flutter.y + dot(rest, FOLIAGE_FLUTTER_WAVE.zxy) + 2.1);
    float2 side = lean * rsqrt(max(dot(lean, lean), 1e-12));
    float3 loop = float3(side.x * c, s, side.y * c) * 0.8 + float3(-side.y, 0.0, side.x) * (0.6 * across);
    return loop * (flutter.x * saturate(rest.y / FOLIAGE_FLUTTER_ROOT));
}

// How a point `rest` metres from where its plant stands stirs on its own in
// the wind that leans its plant by `lean`, at the `beat` of the plant: along
// the lean, across it and up and down, each by waves of its own across the
// plant, so that blades a hand apart of one tuft move apart, in metres
// SWAY_TURBULENCE of the lean (SWAY_TURBULENCE_LEAN at most) by its height,
// which comes near SWAY_TURBULENCE_HEIGHT however high it stands: a blade
// stirs as much as it sways, a trunk hardly. Never farther than that
// (foliage.turbulence_reach); what is at the ground or under it stays.
float3 foliage_turbulence(float3 rest, float2 lean, float beat) {
    float angle = length(lean);
    float height = max(rest.y, 0.0);
    float metres = SWAY_TURBULENCE * min(angle, SWAY_TURBULENCE_LEAN) * height / (1.0 + height / SWAY_TURBULENCE_HEIGHT);
    if (!(metres > 1e-6)) return float3(0.0);
    float2 side = lean / angle;
    float along = 0.5 * sin(dot(rest, FOLIAGE_STIR_ALONG) + beat) + 0.2 * sin(dot(rest, FOLIAGE_STIR_FINE) + 3.0 * beat + 2.7);
    float across = 0.6 * sin(dot(rest, FOLIAGE_STIR_ACROSS) + 2.0 * beat + 1.3);
    float up = 0.3 * sin(dot(rest, FOLIAGE_STIR_UP) + 3.0 * beat + 4.1);
    return float3(side.x * along - side.y * across, up, side.y * along + side.x * across) * metres;
}

// A point `p` from where its plant stands, up +y, bent by a lean: how high
// it stands turns about the place toward the lean, by FOLIAGE_BEND_ROOT of
// its length at the ground to all of it from FOLIAGE_BEND_WHOLE metres up, so
// that a blade curves over from a root that holds and a tree leans whole; how
// far it spreads level stays. A point keeps how far it is from the place,
// and what lies level does not move.
float3 foliage_bend(float3 p, float2 lean) {
    float length_ = length(lean);
    if (!(length_ > 1e-5)) return p;
    float height = max(p.y, 0.0);
    float2 side = lean / length_;
    float s, c;
    sincos(length_ * lerp(FOLIAGE_BEND_ROOT, 1.0, smoothstep(0.0, FOLIAGE_BEND_WHOLE, height)), s, c);
    return p + float3(side.x * s, c - 1.0, side.y * s) * height;
}
#endif
