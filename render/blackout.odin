package mirai_render

import "core:math"
import "core:math/linalg"

// A blackout: a change of most of the light the probe volume holds at once
// (the lights of a house turned off, the sun put out). A light whose range
// reaches no probe changes none of it. It is a change everywhere, and the
// probe volume is warmed as for a world shown anew, with GI_BLACKOUT_UPDATES
// updates over the frames after, so that the light of the scene after it
// shows from the frames it happens in.

// The share of the light of the scene whose change is a blackout.
GI_BLACKOUT_SHARE :: f32(0.5)
// Below a quarter of the previous flux, tracing against the old irradiance
// recycles more light than the warm updates can remove.
GI_BLACKOUT_RETAIN :: f32(0.25)
// The warm updates of a blackout.
GI_BLACKOUT_UPDATES :: 16
// The area around the eye the sun and the sky are weighed over against the local lights, square metres.
GI_BLACKOUT_AREA :: f32(200)

// The light a local light gives the probes, in lumens of render units: the same measure for every kind.
@(private)
light_flux :: proc "contextless" (l: Gpu_Light) -> f32 {
	solid: f32 = 4 * math.PI
	switch {
	case l.direction_cone.w == GPU_LIGHT_RECT: solid = math.PI
	case l.direction_cone.w > -1: solid = 2 * math.PI * (1 - l.direction_cone.w)
	}
	return luminance_of(l.color_intensity.xyz) * l.color_intensity.w * math.PI * solid * light_shares_of(l).x
}

// Whether the range of a light reaches the cascades of the last frame; every
// light does while there are none.
@(private)
light_in_volume :: proc "contextless" (g: ^Ddgi_State, l: Gpu_Light) -> bool {
	if !g.valid {return true}
	for set in 0 ..< g.cascades / g.levels {
		low, high := ddgi_bounds(g, set)
		away := linalg.clamp(l.position_range.xyz, low, high) - l.position_range.xyz
		if linalg.dot(away, away) <= l.position_range.w * l.position_range.w {return true}
	}
	return false
}

// The light of the sun and the sky the probes gather over GI_BLACKOUT_AREA, at `scale`.
@(private)
sky_flux :: proc "contextless" (sun: Sun_Desc, environment: Environment, scale: f32) -> f32 {
	flux := luminance_of(environment.sky) * (1 - clamp(environment.sky_dimmed, 0, 1)) * math.PI * GI_BLACKOUT_AREA
	if sun.enabled {flux += sun.illuminance * luminance_of(sun.color) * sun.indirect * GI_BLACKOUT_AREA}
	return flux * scale
}
