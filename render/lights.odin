package mirai_render

import "core:math"
import "core:math/linalg"
import "mirai:render/abi"
import "mirai:rhi"
import mm "mirai:std/math"

// The lights of the scene: the local ones, the sun and the sky, as a scene
// gives them, in the render units of its light scale.

// A local light: a sphere, a capsule (a sphere drawn along a segment) or a
// rectangle that glows on one side. A sphere or a capsule gives its
// intensity, in candela, as a point light would: the illuminance far along
// its axis is the intensity over the square of the distance. A rectangle
// glows with a luminance, in nits, so a larger one gives more light.
Light_Desc :: struct {
	position:  Vec3,
	color:     Vec3,
	intensity: f32,  // candela; a rectangle: the luminance of its face, nits
	range:     f32,
	direction: Vec3, // spot lights: where the cone points; a rectangle: the side it lights
	cone:      f32,  // spot lights: half-angle in radians; 0 for point lights
	inner:     f32,  // spot lights: the share of cone it shines whole within, fading from there to its edge; 1 a hard edge, 0 from its axis
	radius:    f32,  // of the sphere, or of the capsule, that gives the light, metres
	axis:      Vec3, // a capsule: along its segment; a rectangle: along its width
	length:    f32,  // a capsule: of its segment, metres; 0: a sphere
	size:      Vec2, // a rectangle: its width and height, metres; zero: not one
	material:  Material_Handle, // a rectangle: the material whose emission colors it across, its texture mapped to it as to a unit quad (0: its color alone)
	texture:   Texture_Handle,  // a spot or a rectangle: the image its color is multiplied by across its cone or its face, in place of the emission of material (0: none)
	texture_axis: Vec3,         // a spot: the way the width of its texture runs across the cone, its right seen from the light
	indirect:  f32,  // what of its light the surroundings give back: 1 all of it, 0 none
	scattering: f32, // what of its light media scatter (fog, the volumes of particles): 1 all of it
	shadowless: bool, // it casts no shadows: its light goes through everything
}

Sun_Desc :: struct {
	direction:   Vec3, // towards the sun
	color:       Vec3,
	illuminance: f32,  // lux, on a surface that faces it
	enabled:   bool,
	disc:      bool, // it is seen in the sky
	indirect:  f32,  // what of its light the surroundings give back, as Light_Desc.indirect
	scattering: f32, // what of its light media scatter, as Light_Desc.scattering
	shadowless: bool, // it casts no shadows, as Light_Desc.shadowless
}

Environment :: struct {
	sky:            Vec3, // luminance of the sky, nits; with an image, what multiplies its values
	sky_texture:    Texture_Handle, // an image of the whole sky, twice as wide as tall; 0: a gradient of `sky`
	sky_program:    Sky_Program, // a Sky program that draws the image of the sky in place of sky_texture (sky_program.odin)
	sky_orientation: quaternion128, // the turn of the sky, that of its entity; zero is none
	sky_from:       Vec3, // a change on its way: the luminance the sky changes from, nits
	sky_from_texture: Texture_Handle, // and the image it changes from; 0: a gradient
	sky_from_program: Sky_Program, // or the Sky program that draws it, as sky_program
	sky_from_weight: f32, // how much of what it changes from still shows, 0 to 1
	sky_atmosphere: bool, // the sky is the air lit by the sun (air.odin), whose light it crosses: sky does not apply
	sky_from_atmosphere: bool, // and what it changes from, of the same air
	air:            Air,  // of an atmosphere
	background:     Vec3, // luminance behind the scene, nits; with an image, what multiplies its values
	background_texture: Texture_Handle, // an image behind the scene, as sky_texture, turned as the sky; 0: background alone
	use_background: bool, // the view, mirrors and glass show the background in place of the sky, which keeps lighting the scene; false: they show the sky
	background_behind: bool, // the background shows only behind the scene, not in what reflects the sky: a studio, whose reflections show the light that shapes what it shows
	ground_grid:    bool, // display-only reference plane; never geometry or lighting
}

// Lighting runs in render units: a luminance in nits by the light scale of
// the scene, with the irradiance of a light as the luminance of the white
// Lambert surface it lights (lux over pi), and every light enters them here:
// local lights in scene_light_update, the sun, the sky and the background in the
// constants of each frame, emission in the shaders (frame.sky_color.w). The
// scale is a power of two that brings the strongest light near one, so the
// half floats of the targets hold a sunlit scene and a night one alike.
LIGHT_SCALE_KEEP :: f32(16) // the scale holds while the strongest light stays within this factor of one

@(private)
luminance_of :: proc "contextless" (c: Vec3) -> f32 {return c.x * 0.2126 + c.y * 0.7152 + c.z * 0.0722}

// The light scale for the strongest light of the scene, `key`, given the one
// in use; one without lights.
light_scale_of :: proc "contextless" (current, key: f32) -> f32 {
	if !(key > 0) || key > 1e30 {return 1}
	if current > 0 && key * current >= 1 / LIGHT_SCALE_KEEP && key * current <= LIGHT_SCALE_KEEP {return current}
	return math.pow(2, -math.round(math.log2(key)))
}

// Whether a local light gives light: a strength, a color and a range.
light_gives :: proc "contextless" (l: Light_Desc) -> bool {
	return l.intensity > 0 && luminance_of(l.color) > 0 && l.range > 0
}

// The shares of the light of a light that comes back from what it lights and that media scatter, as
// the GPU keeps them in the w of the axis of its Gpu_Light: two halves, the
// first in the low bits (light_shares of common.slang).
light_shares :: proc "contextless" (indirect, scattering: f32) -> f32 {
	half :: proc "contextless" (share: f32) -> u32 {return u32(transmute(u16)f16(light_share(share)))}
	return transmute(f32)(half(indirect) | half(scattering) << 16)
}

// A share as the renderer takes it: from 0 to the largest half, 0 for NaN.
@(private)
light_share :: proc "contextless" (share: f32) -> f32 {return clamp(share, 0, 65504) if share == share else 0}

// The shares a light keeps: what comes back (x) and media scatter (y).
light_shares_of :: proc "contextless" (l: Gpu_Light) -> Vec2 {
	bits := transmute(u32)l.axis.w
	return {f32(transmute(f16)u16(bits & 0xffff)), f32(transmute(f16)u16(bits >> 16))}
}

// The image word of a light (Gpu_Light.size.w): the entry of the texture it
// projects with GPU_LIGHT_TEXTURE, or else the material row whose emission a
// rectangle shows; 0: none.
light_image :: proc "contextless" (texture: Texture_Handle, material: Material_Handle) -> u32 {
	if texture != 0 {return GPU_LIGHT_TEXTURE | texture_entry(int(texture) - 1)}
	return u32(material)
}

// The bits of size.z of a spot: the right of the texture it projects across
// its cone (octahedral, 12 bits an axis; 0 without one) and, in the top
// byte, the share of its half-angle it shines whole within
// (Light_Desc.inner), as light_spot_inner and lighting.slang read them.
light_spot_bits :: proc "contextless" (right: Vec3, inner: f32) -> u32 {
	share := u32(math.round(clamp(inner, 0, 1) * 255)) if inner == inner else 0
	if right == {} {return share << 24}
	p := mm.octahedral_encode(right)
	axis :: proc "contextless" (v: f32) -> u32 {return u32(math.round((clamp(v, -1, 1) * 0.5 + 0.5) * 4095))}
	return axis(p.x) | axis(p.y) << 12 | share << 24
}

// The share of its half-angle a spot shines whole within.
light_spot_inner :: proc "contextless" (l: Gpu_Light) -> f32 {return f32(transmute(u32)l.size.z >> 24) / 255}

// The material row whose emission a rectangle that projects no texture
// shows (0: none); false for the other lights.
light_emission_row :: proc "contextless" (l: Gpu_Light) -> (row: u32, rect: bool) {
	image := transmute(u32)l.size.w
	return image, l.direction_cone.w == GPU_LIGHT_RECT && image & GPU_LIGHT_TEXTURE == 0
}

// A local light that gives light in render units.
@(private = "file")
gpu_light :: proc(l: Light_Desc, scale: f32) -> Gpu_Light {
	power := l.intensity / math.PI * scale
	if l.size.x > 0 && l.size.y > 0 {power *= l.size.x * l.size.y}
	shares := light_shares(l.indirect, l.scattering)
	light := Gpu_Light{position_range = {l.position.x, l.position.y, l.position.z, l.range}, color_intensity = {l.color.x, l.color.y, l.color.z, power}, direction_cone = {0, 0, 0, GPU_LIGHT_POINT}, size = {max(l.radius, abi.LIGHT_RADIUS_MIN), 0, 0, 0}, axis = {0, 0, 0, shares}}
	facing := linalg.length(l.direction) > 1e-6
	along := l.axis - linalg.dot(l.axis, l.direction) / max(linalg.dot(l.direction, l.direction), 1e-12) * l.direction
	switch {
	case l.size.x > 0 && l.size.y > 0 && facing && linalg.length(along) > 1e-6:
		normal, width := linalg.normalize(l.direction), linalg.normalize(along)
		light.direction_cone = {normal.x, normal.y, normal.z, GPU_LIGHT_RECT}
		light.size = {0, l.size.x * 0.5, l.size.y * 0.5, transmute(f32)light_image(l.texture, l.material)}
		light.axis = {width.x, width.y, width.z, shares}
	case l.cone > 0 && facing:
		direction := linalg.normalize(l.direction)
		light.direction_cone = {direction.x, direction.y, direction.z, math.cos(clamp(l.cone, 0.001, math.PI * 0.5))}
		// The right of its texture across the cone: without one, no texture.
		right := l.texture_axis - linalg.dot(l.texture_axis, direction) * direction
		projects := l.texture != 0 && linalg.length(right) > 1e-6
		light.size.z = transmute(f32)light_spot_bits(linalg.normalize(right) if projects else {}, l.inner)
		if projects {light.size.w = transmute(f32)light_image(l.texture, 0)}
	}
	if l.length > 0 && linalg.length(l.axis) > 1e-6 && light.direction_cone.w != GPU_LIGHT_RECT {
		axis := linalg.normalize(l.axis)
		light.size.y = l.length * 0.5
		light.axis = {axis.x, axis.y, axis.z, shares}
	}
	return light
}

// Ranges of lights that go to the GPU one by one; with more, the whole table goes.
LIGHT_RANGES_MAX :: 64

// One local light of the scene at index: one past the last is added, any
// other is replaced. A light keeps its index until it is removed, when the
// last takes its place (scene_light_remove). False for an index past the last,
// a light that gives none (light_gives) or without memory for it: nothing
// changes.
scene_light_update :: proc(r: ^Renderer, index: u32, desc: Light_Desc) -> bool {
	s := &r.scene
	added := int(index) == len(s.lights)
	if int(index) > len(s.lights) || !light_gives(desc) {return false}
	if added && (reserve(&s.lights, len(s.lights) + 1) != nil || reserve(&s.light_shadowless, len(s.lights) + 1) != nil) {
		set_error(r, "%d lights: out of memory", len(s.lights) + 1)
		return false
	}
	l := desc
	l.position = origin_point(l.position, r.origin)
	light := gpu_light(l, s.lights_scale)
	if added {
		append(&s.lights, light)
		append(&s.light_shadowless, desc.shadowless)
		s.light_revision += 1
		s.lights_dirty = true
	} else {
		before := s.lights[index]
		Bits :: [size_of(Gpu_Light) / 4]u32
		if transmute(Bits)before == transmute(Bits)light && s.light_shadowless[index] == desc.shadowless {return true}
		s.lights[index] = light
		s.light_shadowless[index] = desc.shadowless
		if !s.lights_dirty {range_add(&s.light_ranges, {index, 1})}
		if len(s.light_ranges) > LIGHT_RANGES_MAX {s.lights_dirty = true}
	}
	s.lights_changed = true
	return true
}

// Takes out the light at index: the last takes its place. Nothing for an
// index past the last.
scene_light_remove :: proc(r: ^Renderer, index: u32) {
	s := &r.scene
	if int(index) >= len(s.lights) {return}
	unordered_remove(&s.lights, int(index))
	unordered_remove(&s.light_shadowless, int(index))
	s.light_revision += 1
	s.lights_dirty, s.lights_changed = true, true
}

// The lights once a frame, whatever the updates before it were: the units of
// the strongest (scene_light_scale).
@(private)
scene_lights_settle :: proc(r: ^Renderer) {
	s := &r.scene
	if s.lights_changed {
		s.light_key = 0
		for l in s.lights {s.light_key = max(s.light_key, l.color_intensity.w * luminance_of(l.color_intensity.xyz) / s.lights_scale)}
		scene_light_scale(r, s.sun, s.environment)
		s.lights_changed = false
	}
	if s.lights_dirty {clear(&s.light_ranges)}
}

// The light scale for the local lights of the scene with a sun and an
// environment. A new one, which only a change of many times in the strongest
// light gives, is a change of units: what the histories hold of light is
// brought to it in the next frame (histories_rescale), and none starts over.
@(private)
scene_light_scale :: proc(r: ^Renderer, sun: Sun_Desc, environment: Environment) -> f32 {
	s := &r.scene
	key := max(s.light_key, luminance_of(environment.sky))
	if sun.enabled {key = max(key, sun.illuminance * luminance_of(sun.color) / math.PI)}
	scale := light_scale_of(s.light_scale, key)
	if scale != s.lights_scale {
		ratio := scale / s.lights_scale
		for &l in s.lights {l.color_intensity.w *= ratio}
		s.lights_dirty = true
	}
	if s.light_scale > 0 && scale != s.light_scale {r.light_rescale = (r.light_rescale if r.light_rescale > 0 else 1) * scale / s.light_scale}
	s.light_scale, s.lights_scale = scale, scale
	return scale
}

// What multiplies the light the surroundings give, where the views and media take it.
scene_set_indirect :: proc(r: ^Renderer, scale: f32) {r.scene.indirect = light_share(scale)}

// Changes the view environment. A preview lighting toggle can discard radiance history in-place.
scene_set_environment :: proc(r: ^Renderer, sun: Sun_Desc, environment: Environment, reset_history: bool = false) {
	scene_light_scale(r, sun, environment)
	normalized := sun
	if linalg.length(normalized.direction) > 1e-6 {normalized.direction = linalg.normalize(normalized.direction)} else {normalized.enabled = false}
	normalized.indirect, normalized.scattering = light_share(sun.indirect), light_share(sun.scattering)
	r.scene.sun = normalized
	r.scene.environment = environment
	if reset_history {renderer_reset_history(r)}
}

// Discard temporal radiance after a document reset or an environment change.
// A reset camera also discards the previous motion-vector matrices.
renderer_reset_history :: proc(r: ^Renderer, reset_camera: bool = false) {
	for view in views_all(r) {
		view.targets.taa_valid = false
		view.targets.hiz_valid = false
		if reset_camera {view.has_previous = false}
	}
}

// The lights that changed, with the next frame.
@(private)
lights_upload :: proc(r: ^Renderer, cmd: ^rhi.Command_List) -> bool {
	s := &r.scene
	if s.lights_dirty || len(s.light_ranges) > 0 {s.local.built = false}
	if s.lights_dirty {
		if !upload_transient(r, cmd, s.lights[:], s.light_buffer) {return false}
		s.lights_dirty = false
		clear(&s.light_ranges)
	} else if len(s.light_ranges) > 0 {
		if !upload_ranges(r, cmd, s.lights[:], s.light_ranges[:], s.light_buffer) {return false}
		clear(&s.light_ranges)
	}
	return true
}
