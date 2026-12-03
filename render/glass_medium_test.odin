package mirai_render

import "core:testing"

// The surface an extension gives over an eye (frame_solid_top) holds the camera of a pass at that eye in the
// solid while under it, measured from the origin of the frame: far from the centre of the world, after the
// origin jumped, as near it. A pass of another camera (another view of the screen) keeps the top of the box:
// it is not under the waves over the first eye.
@(test)
glass_medium_takes_the_top_of_its_eye_from_the_origin_of_the_frame :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	defer {delete(r.scene.translucent);delete(r.scene.instances);delete(r.scene.instance_keys)}
	// A sheet of water whose box reaches from 590 to 601 m (crests over a still surface at 600), in the world.
	for origin in ([]Vec3{{}, {0, 1024, 0}, {-2048, 0, 3072}}) {
		clear(&r.scene.translucent);clear(&r.scene.instances);clear(&r.scene.instance_keys)
		r.origin = origin
		inst: Gpu_Instance
		inst.bounds_min = origin_point({-50, 590, -50}, origin)
		inst.bounds_max.xyz = origin_point({50, 601, 50}, origin)
		append(&r.scene.instances, inst)
		append(&r.scene.instance_keys, Instance_Key{object = 7, owner = 9})
		append(&r.scene.translucent, Translucent{instance = 0, medium = 3})
		r.solid_top_count = 0
		// The eye at 599.6 m, over a trough whose surface is at 599.2 there (more than GLASS_MEDIUM_NEAR under it): in the air.
		eye := Vec3{3, 599.6, -4}
		frame_solid_top(r, 7, 9, eye, 599.2)
		medium, _, top := glass_medium(r, origin_point(eye, origin))
		testing.expectf(t, medium == 0, "origin %v: the eye over the trough is in the air (top %v)", origin, top)
		// The same eye under a crest at 599.9: in the water, the top where the extension said, from the origin.
		r.solid_top_count = 0
		frame_solid_top(r, 7, 9, eye, 599.9)
		medium, _, top = glass_medium(r, origin_point(eye, origin))
		testing.expectf(t, medium == 1 && abs(top - origin_point({0, 599.9, 0}, origin).y) < 1e-3, "origin %v: the eye under the crest is in the water at its top (%v, top %v)", origin, medium, top)
		// Another view, 20 m away at the same height: not at the eye the top was given for, so the box's top
		// holds it (in the water, under 601), not the trough of the first eye.
		medium, _, top = glass_medium(r, origin_point({23, 599.95, -4}, origin))
		testing.expectf(t, medium == 1 && abs(top - origin_point({0, 601, 0}, origin).y) < 1e-3, "origin %v: another view keeps the top of the box (%v, top %v)", origin, medium, top)
	}
}
