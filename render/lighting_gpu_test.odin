package mirai_render

import "core:math"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:rhi"

// Offscreen draws hold the probes still. Asking for the direct light should
// add just that target and leave the shaded pixels and motion marks unchanged.
@(test)
lighting_with_and_without_a_direct_reader_agrees :: proc(t: ^testing.T) {
	W, H :: 103, 79
	settings := DEFAULT_SETTINGS
	settings.taa, settings.detail_rays = false, false
	settings.probe_grid, settings.probe_cascades, settings.probe_rays = 6, 1, 32
	f: Fixture
	if !fixture_init(t, &f, W, H, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	corners := [4]Vec3{{-0.5, -0.7, 0}, {0.5, -0.7, 0}, {0.5, 0.7, 0}, {-0.5, 0.7, 0}}
	vertices: [4]Mesh_Vertex
	for p, i in corners {
		vertices[i] = {position = p, normal = {0, 0, 1}, tangent = {1, 0, 0, 1}, color = {1, 1, 1}}
	}
	panel, added := mesh_add(r, vertices[:], {0, 1, 2, 0, 2, 3})
	if !testing.expect(t, added, r.error) {return}
	coat, leaf := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	coat.coat.weight, coat.coat.roughness = 1, 0.25
	leaf.diffuse_transmission = {weight = 0.6, color = {0.3, 0.9, 0.5}}
	brushed := DEFAULT_MATERIAL
	brushed.anisotropy.amount = 0.8
	if !testing.expect(t, materials_set(r, {coat, leaf, brushed}), r.error) {return}
	panels: [4]Instance_Desc
	for &instance, i in panels {
		instance = {object_id = u64(i + 1), mesh = panel, transform = 1,
		            material = Material_Handle(i), tint = {0.75, 0.55, 0.4}}
		instance.transform[0, 3] = f32(i) - 1.5
		instance.transform[2, 3] = f32(i) * 0.15
	}
	lights := []Light_Desc{
		{position = {1, 0.5, 2}, color = {1, 0.5, 0.2}, intensity = 4 * math.PI, range = 5, radius = 0.05},
		{position = {-1, 0.5, 2}, color = {0.3, 0.6, 1}, intensity = math.PI, range = 6, shadowless = true},
	}
	sun := Sun_Desc{direction = {0.2, 0.3, 1}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1}
	if !testing.expect(t, scene_given(r, panels[:], lights, sun, {sky = {0.2, 0.3, 0.5}})) {return}
	camera := Camera{position = {0, 0, 3}, forward = {0, 0, -1}, up = {0, 1, 0},
	                 fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 3 {if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}}
	testing.expect(t, r.main.targets.direct_marks == 0, "without a temporal reader no marks are written")
	read :: proc(s: ^Stage_Pass, user: rawptr) {(^bool)(user)^ = pass_resource(s, 0, .Direct)}
	Case :: struct {kind: Standard_Pipeline, gi, half: bool}
	for c in ([]Case{{.Full, true, true}, {.Full, true, false}, {.Light, true, true}, {.Full, false, false}}) {
		settings.gi_enabled, settings.direct_half_resolution = c.gi, c.half
		if !testing.expect(t, renderer_apply_settings(r, settings), r.error) {return}
		// Both draws below read the shadow changes, like a custom temporal resolve.
		_, plan := view_plan(r, renderer_standard_pipeline(r, c.kind), true)
		plan.resolve_inputs += {.Reactive}
		defer plan.resolve_inputs -= {.Reactive}
		bound := false
		Draw :: enum {Shaded, Reader}
		images: [Draw][]f16
		marks: [Draw][]u8
		lighting_writes: [Draw]u64
		for i in Draw {
			if i == .Reader {
				testing.expect(t, frame_node(r, {stage = .Lit, name = "read direct", uses = {{resource = .Direct}}, record = read, user = &bound}), r.error)
			}
			// The same moving occluder reaches a subset of the points in all draws.
			r.scene.occluders.count = 1
			r.scene.occluders.boxes[0] = {low = {-0.3, -0.3, 0.4}, high = {0.3, 0.3, 0.7}, instance = OCCLUDERS_MANY}
			testing.expect(t, renderer_main_pipeline(r, renderer_standard_pipeline(r, c.kind)))
			if !testing.expect(t, renderer_frame(r, {camera = camera, offscreen = true}), r.error) {return}
			targets := &r.main.targets
			testing.expect_value(t, targets.direct != 0, i == .Reader)
			traffic: [RENDER_PASS_CAPACITY]Pass_Traffic
			count, _ := renderer_traffic(r, traffic[:])
			for pass in traffic[:count] {
				if pass.stage == .Direct || pass.stage == .Composite {lighting_writes[i] += pass.written}
			}
			images[i] = make([]f16, W * H * 4, context.temp_allocator)
			marks[i] = make([]u8, W * H, context.temp_allocator)
			if !testing.expect(t, golden_read_texture(f.device, targets.display, slice.to_bytes(images[i]))) {return}
			if !testing.expect(t, rhi.texture_read(f.device, targets.direct_marks, marks[i])) {return}
		}
		testing.expect(t, bound, "the Lit pass can bind Direct")
		direct_bytes := rhi.texture_desc_bytes(rhi.texture_desc(f.device, r.main.targets.direct))
		testing.expect_value(t, lighting_writes[.Reader], lighting_writes[.Shaded] + direct_bytes)
		testing.expect(t, lighting_writes[.Shaded] > direct_bytes, "includes intermediate light points")
		testing.expectf(t, slice.contains(marks[.Shaded], 255) && slice.contains(marks[.Shaded], 0),
		                "%v: changed points and clear sky", c)
		testing.expectf(t, slice.equal(marks[.Shaded], marks[.Reader]), "%v: reader changed the marks", c)
		wrong := 0
		for v, i in images[.Shaded] {
			a, b := f32(v), f32(images[.Reader][i])
			if !(abs(a - b) <= 0.003 * max(abs(b), 0.01)) {wrong += 1}
		}
		testing.expectf(t, wrong == 0, "%v: reader changed %d HDR channels beyond half-float rounding", c, wrong)
	}
	// A pipeline without direct light shows none of what these lights give.
	unlit: [3][W * H * 4]f16
	for &image, i in unlit {
		if i == 2 {testing.expect(t, scene_lights_given(r, nil, {}, {sky = {0.2, 0.3, 0.5}}), r.error)}
		pipeline: Render_Pipeline_Handle
		if i > 0 {
			error: string
			pipeline, error = renderer_pipeline(r, {passes = {{stage = .Geometry}, {stage = .Composite}, {stage = .Output}}, jitter = .None})
			if !testing.expect(t, pipeline != 0, error) {return}
		}
		testing.expect(t, renderer_main_pipeline(r, pipeline))
		if !testing.expect(t, renderer_frame(r, {camera = camera, offscreen = true}), r.error) {return}
		if !testing.expect(t, golden_read_texture(f.device, r.main.targets.display, slice.to_bytes(image[:]))) {return}
	}
	testing.expect(t, unlit[0] != unlit[1] && unlit[1] == unlit[2])
	records := make([]Pipeline_Record, PIPELINE_RECORDS, context.temp_allocator)
	count, _ := renderer_pipeline_records(r, 0, renderer_pipelines_asked(r), records)
	seen := false
	for &record in records[:count] {
		seen ||= record.used != {} && strings.has_prefix(pipeline_record_name(&record), r.shader_codes[.Vis_Shade_Comp].name)
	}
	testing.expect(t, seen, "both draws use visibility shading")
	testing.expect(t, rhi.device_validation_errors(f.device) == 0, rhi.device_validation_message(f.device))
}
