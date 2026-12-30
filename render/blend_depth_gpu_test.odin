package mirai_render

import "core:mem"
import "core:testing"
import "mirai:rhi"

@(private = "file")
Layer :: struct {color: Vec4, depth: f32, pad: Vec3}

@(private = "file")
Layers :: struct {
	drawn:         []Layer, // in this order, in one pass
	depth, refused: bool,
}

@(private = "file")
layers_record :: proc(s: ^Stage_Pass, user: rawptr) {
	l := cast(^Layers)user
	pipeline := pass_stage_pipeline(s, {stage = .Blend, shader = "depth_order", blend = .Premultiplied, depth = l.depth, name = "test depth order"})
	l.refused = pipeline == 0
	if l.refused {return}
	pass_blend_begin(s, "test depth order")
	pass_pipeline(s, pipeline)
	for &layer in l.drawn {
		if pass_params(s, &layer, size_of(Layer)) {pass_draw(s, 3)}
	}
	pass_end(s)
}

// A pass of Blend whose pipeline writes depth shows the nearest of what it
// draws whatever the order; without, the last. What it wrote stays in it: a
// later blend behind it, in front of the scene, is still drawn.
@(test)
a_blend_that_writes_depth_covers_what_its_pass_draws_behind_it :: proc(t: ^testing.T) {
	f: Fixture
	settings := DEFAULT_SETTINGS
	settings.gi_enabled, settings.taa = false, false
	if !fixture_init(t, &f, 32, 32, settings, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	scene_given(r, nil, nil, {}, {})
	camera := Camera{position = {0, 2, 5}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	near, far := Layer{color = {8, 0, 0, 1}, depth = 0.5}, Layer{color = {0, 8, 0, 1}, depth = 0.2}
	after := Layers{drawn = {{color = {0, 0, 8, 0}, depth = 0.1}}}
	Case :: struct {depth: bool, drawn: []Layer, seen: Vec3}
	for c in ([]Case{
		{true, {near, far}, {8, 0, 8}},
		{true, {far, near}, {8, 0, 8}},
		{false, {near, far}, {0, 8, 8}},
		{false, {far, near}, {8, 0, 8}},
	}) {
		layers := Layers{drawn = c.drawn, depth = c.depth}
		uses: []Render_Use = {{resource = .Depth, access = .Write}} if c.depth else nil
		testing.expect(t, frame_node(r, {stage = .Blend, name = "layers", record = layers_record, user = &layers, uses = uses}), r.error)
		testing.expect(t, frame_node(r, {stage = .Blend, name = "after", record = layers_record, user = &after}), r.error)
		if !testing.expect(t, renderer_frame(r, {camera = camera}) && !layers.refused, r.error) {return}
		rhi.device_wait_idle(f.device)
		pixels := make([][4]f16, int(r.targets.width * r.targets.height), context.temp_allocator)
		if !testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, pixels)), rhi.device_error(f.device)) {return}
		p := pixels[len(pixels) / 2 + int(r.targets.width) / 2]
		seen := Vec3{f32(p.x), f32(p.y), f32(p.z)}
		testing.expectf(t, abs(seen.x - c.seen.x) < 0.1 && abs(seen.y - c.seen.y) < 0.1 && abs(seen.z - c.seen.z) < 0.1, "%v: seen %v", c, seen)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
	// A node that does not declare it draws nothing, and the renderer says why.
	silent := Layers{drawn = {near}, depth = true}
	testing.expect(t, frame_node(r, {stage = .Blend, name = "silent", record = layers_record, user = &silent}), r.error)
	renderer_frame(r, {camera = camera})
	testing.expect(t, silent.refused && r.error != "", "the depth it writes is not declared")
}
