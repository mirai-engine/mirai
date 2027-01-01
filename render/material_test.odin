package mirai_render

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:fmt"
import "core:testing"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/geom"
import mm "mirai:std/math"

// No temporal jitter, so a pixel center always shows the same surface point.
// Shadows are checked ray by ray, at single pixels of small images: the
// fixtures draw with the reference of the lights, whose every pixel traces
// its own rays.
@(private = "file")
material_settings :: proc() -> Settings {
	s := DEFAULT_SETTINGS
	s.gi_enabled = false
	s.taa = false
	return s
}

// A unit square on the ground facing up. u grows with +X and v with +Z, so a
// camera above it with -Z as its up shows the image upright.
@(private = "file")
ground_quad :: proc(r: ^Renderer, material: Material_Handle = 0) -> Mesh_Handle {
	corners := [4]Vec3{{-0.5, 0, -0.5}, {0.5, 0, -0.5}, {0.5, 0, 0.5}, {-0.5, 0, 0.5}}
	vertices: [4]Mesh_Vertex
	for c, i in corners {vertices[i] = {position = c, normal = {0, 1, 0}, tangent = {1, 0, 0, 1}, uv = {c.x + 0.5, c.z + 0.5}, color = {1, 1, 1}, material = material}}
	indices := [6]u32{0, 2, 1, 0, 3, 2}
	mesh, _ := mesh_add(r, vertices[:], indices[:])
	return mesh
}

@(private = "file")
OVERHEAD :: Camera{position = {0, 2, 0}, forward = {0, -2, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}

// Real UI draws exercise the material buffer and the indexed texture table in
// the UI pipeline, including materials not assigned to scene geometry.
@(test)
material_selector_thumbnails_sample_the_material_table :: proc(t: ^testing.T) {
    f: Fixture
    if !fixture_init(t, &f, 128, 64, material_settings(), reference = {.Lights}) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    pixels:=make([]u8,32*32*4,context.temp_allocator)
    for y in 0..<32 {
        for x in 0..<32 {
            at:=(y*32+x)*4
            pixels[at]=255 if x<16 else 0
            pixels[at+2]=0 if x<16 else 255
            pixels[at+3]=255
        }
    }
    texture,added:=texture_add(r,{pixels=pixels,width=32,height=32,srgb=true,name="thumbnail halves"})
    testing.expect(t,added,r.error)
    textured,glow:=DEFAULT_MATERIAL,DEFAULT_MATERIAL
    textured.textures[.Base_Color]=texture
    // Nits: as bright as a screen in the studio of previews.
    glow.base_color={0,0,0};glow.emission={0,500,0}
    materials_set(r,{textured,glow})
    ui:[18]Ui_Vertex
    backdrop:=Ui_Vertex{position={0,0,0},color={0.11,0.23,0.37,1}}
    backdrop_right:=backdrop;backdrop_right.position={128,0,0}
    backdrop_corner:=backdrop;backdrop_corner.position={128,64,0}
    backdrop_bottom:=backdrop;backdrop_bottom.position={0,64,0}
    copy(ui[:6],([]Ui_Vertex{backdrop,backdrop_right,backdrop_corner,backdrop,backdrop_corner,backdrop_bottom}))
    for id in 0..<2 {
        x:=f32(4+id*60)
        a:=Ui_Vertex{position={x,4,0},color={1,1,1,1},material=UI_MATERIAL_PREVIEW_BIT|u32(id+1),uv={0,0}}
        b:=a;b.position={x+48,4,0};b.uv={1,0}
        c:=a;c.position={x+48,52,0};c.uv={1,1}
        d:=a;d.position={x,52,0};d.uv={0,1}
        copy(ui[6+id*6:][0:6],([]Ui_Vertex{a,b,c,a,c,d}))
    }
    testing.expect(t,fixture_frame(&f, {camera=OVERHEAD,ui={{vertices=ui[:]}}}),r.error)
    shown,width,_,ok:=golden_capture(r)
    testing.expect(t,ok,r.error)
    if !ok {return}
    defer delete(shown)
    color_at :: proc(pixels:[]u8,width,x,y:int) -> [4]u8 {
        at:=(y*width+x)*4
        return {pixels[at],pixels[at+1],pixels[at+2],pixels[at+3]}
    }
    left,right,emitter:=color_at(shown,width,20,28),color_at(shown,width,36,28),color_at(shown,width,88,28)
    background:=color_at(shown,width,60,4)
    testing.expect(t,color_at(shown,width,5,5)==background,"the material preview corner leaves the surrounding UI visible")
    testing.expect(t,color_at(shown,width,65,5)==background,"material previews have no opaque checker background")
    testing.expectf(t,int(left.r)>int(left.b)+30 && int(right.b)>int(right.r)+30,"thumbnail texture is sampled by UV: %v and %v",left,right)
    testing.expectf(t,int(emitter.g)>int(emitter.r)+50 && int(emitter.g)>int(emitter.b)+50,"thumbnail uses the second material's emission: %v",emitter)
    // Editing the existing row updates its thumbnail without a preview resource.
    glow.emission={0,0,500};materials_set(r,{textured,glow})
    testing.expect(t,fixture_frame(&f, {camera=OVERHEAD,ui={{vertices=ui[:]}}}),r.error)
    updated,_,_,updated_ok:=golden_capture(r)
    testing.expect(t,updated_ok,r.error)
    if updated_ok {
        emitter=color_at(updated,width,88,28)
        testing.expectf(t,int(emitter.b)>int(emitter.g)+50,"thumbnail follows edits to its material: %v",emitter)
        delete(updated)
    }
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

@(private = "file")
scale_matrix :: proc(scale: f32) -> Mat4 {
	m := Mat4(1)
	m[0, 0], m[1, 1], m[2, 2] = scale, scale, scale
	return m
}

@(private = "file")
target_pixel :: proc(r: ^Renderer, camera: Camera, world: Vec3, output: bool = false) -> [2]int {
	view, proj, _ := camera_matrices(camera, f32(r.targets.width) / f32(r.targets.height))
	clip := (proj * view) * Vec4{world.x, world.y, world.z, 1}
	ndc := clip.xy / clip.w
	width := r.targets.output_width if output else r.targets.width
    height := r.targets.output_height if output else r.targets.height
    return {int((ndc.x * 0.5 + 0.5) * f32(width)), int((0.5 - ndc.y * 0.5) * f32(height))}
}

@(private)
debug_pixel :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, world: Vec3, mode: Debug_View) -> Vec4 {
	frames(t, f, camera, 1, mode)
	r := f.renderer
	rhi.device_wait_idle(f.device)
	pixels := make([][4]f16, int(r.targets.width * r.targets.height), context.temp_allocator)
	testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, pixels)), rhi.device_error(f.device))
	p := target_pixel(r, camera, world)
	v := pixels[p.y * int(r.targets.width) + p.x]
	return {f32(v.x), f32(v.y), f32(v.z), f32(v.w)}
}

@(private)
read_albedo :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, world: Vec3) -> [4]int {
	v := debug_pixel(t, f, camera, world, .Albedo)
	return {srgb_byte(v.x), srgb_byte(v.y), srgb_byte(v.z), int(math.round(v.w * 255))}
}

@(private)
read_normal :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, world: Vec3) -> Vec4 {
	v := debug_pixel(t, f, camera, world, .Normal)
	return {v.x * 2 - 1, v.y * 2 - 1, v.z * 2 - 1, v.w}
}

// opaque surface linear depth at a world position: 0 where nothing was drawn.
@(private = "file")
read_depth :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, world: Vec3) -> f32 {
	r := f.renderer
	rhi.device_wait_idle(f.device)
	depths := make([]f32, int(r.targets.width * r.targets.height), context.temp_allocator)
	testing.expect(t, golden_read_depth(f.device, &r.targets, depths), rhi.device_error(f.device))
	p := target_pixel(r, camera, world)
	return depths[p.y * int(r.targets.width) + p.x]
}

// The Albedo inspection in sRGB bytes, zero where nothing was drawn.
@(private)
albedo_drawn :: proc(t: ^testing.T, device: ^rhi.Device, r: ^Renderer, pixels: []u8, loc := #caller_location) -> bool {
	depths := make([]f32, int(r.targets.width * r.targets.height), context.temp_allocator)
	values := make([][4]f16, len(depths), context.temp_allocator)
	if !testing.expect(t, golden_read_texture(device, r.targets.display, mem.slice_data_cast([]u8, values), loc) && golden_read_depth(device, &r.targets, depths, loc), rhi.device_error(device), loc = loc) {return false}
	for depth, i in depths {
		if depth == 0 {mem.zero_slice(pixels[i * 4:][:4]); continue}
		for c in 0 ..< 3 {pixels[i * 4 + c] = u8(srgb_byte(f32(values[i][c])))}
		pixels[i * 4 + 3] = u8(math.round(f32(values[i].w) * 255))
	}
	return true
}

@(private = "file")
near_bytes :: proc(a, b: [4]int, tolerance: int) -> bool {
	for i in 0 ..< 4 {if abs(a[i] - b[i]) > tolerance {return false}}
	return true
}

@(private = "file")
frames :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, count: int, mode := Debug_View.None) {
	for _ in 0 ..< count {testing.expect(t, fixture_frame(f, {camera = camera, inspection = {mode = mode}}), f.renderer.error)}
}

@(test)
motion_target_follows_the_last_consumer :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 32, 32, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	for mode in ([]Debug_View{.None, .Motion, .Normal, .Motion, .None}) {
		frames(t, &f, OVERHEAD, 1, mode)
		testing.expectf(t, (r.targets.motion != 0) == (mode == .Motion), "velocity allocation for %v", mode)
	}
	settings := r.settings
	settings.taa = true
	testing.expect(t, renderer_apply_settings(r, settings), r.error)
	frames(t, &f, OVERHEAD, 1)
	testing.expect(t, r.targets.motion != 0, "TAA consumes velocity")
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A view that fades out the body of its player leaves out as many of its
// pixels as the fade, all of them at 1; the view of another player and a
// view that hides nothing draw it whole.
@(test)
a_view_fades_out_the_body_of_its_player_by_a_share_of_its_pixels :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	red := DEFAULT_MATERIAL
	red.base_color = {1, 0, 0}
	materials_set(r, {red})
	quad := ground_quad(r, 1)
	wide := Mat4{4, 0, 0, 0, 0, 1, 0, 0, 0, 0, 4, 0, 0, 0, 0, 1}
	scene_given(r, {{object_id = 1, mesh = quad, transform = wide, tint = {1, 1, 1}, owner = 1}}, nil, {}, {})
	Case :: struct {own: u8, fade: f32, drawn: int}
	ALL :: 64 * 64
	cases := [?]Case{{0, 0, ALL}, {1, 0, ALL}, {1, 0.25, ALL * 3 / 4}, {1, 0.5, ALL / 2}, {1, 1, 0}, {2, 1, ALL}}
	pixels := make([]u8, ALL * 4, context.temp_allocator)
	for c in cases {
		camera := OVERHEAD
		camera.own, camera.fade = c.own, c.fade
		frames(t, &f, camera, 2, .Albedo)
		rhi.device_wait_idle(f.device)
		albedo_drawn(t, f.device, r, pixels)
		drawn := 0
		for i in 0 ..< ALL {if pixels[i * 4] > 200 {drawn += 1}}
		testing.expectf(t, drawn == c.drawn, "own %d, fade %v: %d pixels of the body, not %d", c.own, c.fade, drawn, c.drawn)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A view leaves out the layers it does not draw of its own body only: the
// head of another body in the same view, and the own head in a view that
// leaves out nothing, are drawn; the layers it does not draw at all it does
// not draw of any body.
@(test)
a_view_hides_the_head_of_its_own_body_and_no_other :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	red := DEFAULT_MATERIAL
	red.base_color = {1, 0, 0}
	materials_set(r, {red})
	quad := ground_quad(r, 1)
	wide := Mat4{4, 0, 0, 0, 0, 1, 0, 0, 0, 0, 4, 0, 0, 0, 0, 1}
	HEAD_LAYER :: u32(1) << 15
	scene_given(r, {{object_id = 1, mesh = quad, transform = wide, tint = {1, 1, 1}, layers = HEAD_LAYER, owner = 1}}, nil, {}, {})
	ALL :: 64 * 64
	Case :: struct {own: u8, own_hidden, layers: u32, drawn: int}
	cases := [?]Case{
		{1, HEAD_LAYER, 0, 0},     // the own head, seen from the eyes
		{2, HEAD_LAYER, 0, ALL},   // another body's head in the same view
		{1, 0, 0, ALL},            // a view that leaves out nothing of its body
		{0, HEAD_LAYER, 0, ALL},   // no local body: no head to leave out
		{2, 0, 1, 0},              // a view that does not draw the layer at all
	}
	pixels := make([]u8, ALL * 4, context.temp_allocator)
	for c in cases {
		camera := OVERHEAD
		camera.own, camera.own_hidden, camera.layers = c.own, c.own_hidden, c.layers
		frames(t, &f, camera, 2, .Albedo)
		rhi.device_wait_idle(f.device)
		albedo_drawn(t, f.device, r, pixels)
		drawn := 0
		for i in 0 ..< ALL {if pixels[i * 4] > 200 {drawn += 1}}
		testing.expectf(t, drawn == c.drawn, "own %d, own_hidden %#x, layers %#x: %d pixels of the head, not %d", c.own, c.own_hidden, c.layers, drawn, c.drawn)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_texture_is_upright_and_keeps_its_colors :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// Four quadrants, from the top: red, green / blue, gray. Their centers are
	// far from any other color, whatever the filter.
	SIZE :: 8
	quadrants := [4][4]u8{{255, 0, 0, 255}, {0, 255, 0, 255}, {0, 0, 255, 255}, {128, 128, 128, 255}}
	image: [SIZE * SIZE * 4]u8
	for y in 0 ..< SIZE {
		for x in 0 ..< SIZE {
			color := quadrants[(y / (SIZE / 2)) * 2 + x / (SIZE / 2)]
			for channel, c in color {image[(y * SIZE + x) * 4 + c] = channel}
		}
	}
	texture, added := texture_add(r, {pixels = image[:], width = SIZE, height = SIZE, srgb = true, name = "quadrants"})
	testing.expect(t, added, r.error)
	material := DEFAULT_MATERIAL
	material.metallic = 0.25
	material.textures[.Base_Color] = texture
	materials_set(r, {material})
	quad := ground_quad(r, 1)
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), tint = {1, 1, 1}}}, nil, {}, {})
	frames(t, &f, OVERHEAD, 2)
	metallic := 64
	testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {-0.25, 0, -0.25}), {255, 0, 0, metallic}, 3), "top left is the first texel: %v", read_albedo(t, &f, OVERHEAD, {-0.25, 0, -0.25}))
	testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {0.25, 0, -0.25}), {0, 255, 0, metallic}, 3), "top right: %v", read_albedo(t, &f, OVERHEAD, {0.25, 0, -0.25}))
	testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {-0.25, 0, 0.25}), {0, 0, 255, metallic}, 3), "bottom left: %v", read_albedo(t, &f, OVERHEAD, {-0.25, 0, 0.25}))
	// A compressed color has 5, 6 and 5 bits per channel.
	testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {0.25, 0, 0.25}), {128, 128, 128, metallic}, 6), "an sRGB texel keeps its value: %v", read_albedo(t, &f, OVERHEAD, {0.25, 0, 0.25}))

	// The tint and the factor multiply the texture; scale and offset move it.
	material.base_color = {1, 0.5, 1}
	material.maps.base_color.scale = {0.5, 0.5}
	material.maps.base_color.offset = {0.5, 0}
	materials_set(r, {material})
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), tint = {1, 1, 0}}}, nil, {}, {})
	frames(t, &f, OVERHEAD, 2)
	// The whole quad now shows the top right quadrant: green.
	testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {-0.25, 0, 0.25}), {0, 188, 0, metallic}, 3), "half of green: %v", read_albedo(t, &f, OVERHEAD, {-0.25, 0, 0.25}))
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_instance_overrides_the_mesh_materials :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	red, blue := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	red.base_color = {1, 0, 0}
	blue.base_color = {0, 0, 1}
	blue.roughness = 0.5
	materials_set(r, {red, blue})
	quad := ground_quad(r, 1)
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), tint = {1, 1, 1}}}, nil, {}, {})
	frames(t, &f, OVERHEAD, 2)
	testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {}), {255, 0, 0, 0}, 2), "the mesh's own material: %v", read_albedo(t, &f, OVERHEAD, {}))
	testing.expectf(t, abs(read_normal(t, &f, OVERHEAD, {}).w - 1) < 0.01, "roughness of the default: %v", read_normal(t, &f, OVERHEAD, {}))
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), material = 2, tint = {1, 1, 1}}}, nil, {}, {})
	frames(t, &f, OVERHEAD, 2)
	testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {}), {0, 0, 255, 0}, 2), "the material of the instance: %v", read_albedo(t, &f, OVERHEAD, {}))
	testing.expectf(t, abs(read_normal(t, &f, OVERHEAD, {}).w - 0.5) < 0.01, "its roughness: %v", read_normal(t, &f, OVERHEAD, {}))
	// A row past the table is ignored instead of read out of bounds.
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), material = 40, tint = {1, 1, 1}}}, nil, {}, {})
	frames(t, &f, OVERHEAD, 2)
	testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {}), {255, 0, 0, 0}, 2), "an unknown row keeps the mesh's material: %v", read_albedo(t, &f, OVERHEAD, {}))
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_mips_average_light_and_follow_distance :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	SIZE :: 64
	image := make([]u8, SIZE * SIZE * 4)
	defer delete(image)
	for y in 0 ..< SIZE {
		for x in 0 ..< SIZE {
			value: u8 = 255 if (x + y) % 2 == 0 else 0
			at := (y * SIZE + x) * 4
			image[at], image[at + 1], image[at + 2], image[at + 3] = value, value, value, 255
		}
	}
	texture, added := texture_add(r, {pixels = image, width = SIZE, height = SIZE, srgb = true, name = "checker"})
	testing.expect(t, added, r.error)
	testing.expect_value(t, rhi.texture_desc(f.device, r.textures.textures[0]).mip_levels, u32(7))
	material := DEFAULT_MATERIAL
	material.textures[.Base_Color] = texture
	materials_set(r, {material})
	quad := ground_quad(r, 1)
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), tint = {1, 1, 1}}}, nil, {}, {})
	// The quad covers about 8 pixels: each one spans several texels.
	far := OVERHEAD
	far.position = {0, 7, 0}
	frames(t, &f, far, 2)
	// Half of the light is sRGB 188; averaging the encoded bytes would give 128,
	// and reading the full-size level would give black or white.
	center := read_albedo(t, &f, far, {})
	testing.expectf(t, abs(center.r - 188) <= 6 && abs(center.g - 188) <= 6 && abs(center.b - 188) <= 6, "a distant checker is its average light: %v", center)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_two_sided_card_keeps_its_authored_up_direction :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	fixture_reads(r, {.Normal})
	card := DEFAULT_MATERIAL
	card.two_sided = true
	card.alpha_mode = .Mask
	materials_set(r, {card})
	// A vertical leaf with normals along the blade, on both faces.
	vertices: [4]Mesh_Vertex
	for p, i in ([4]Vec3{{-1, -1, 0}, {1, -1, 0}, {1, 1, 0}, {-1, 1, 0}}) {
		vertices[i] = {position = p, normal = {0, 1, 0}, color = {1, 1, 1}}
	}
	mesh, ok := mesh_add(r, vertices[:], []u32{0, 1, 2, 0, 2, 3})
	testing.expect(t, ok, r.error)
	scene_given(r, {{object_id = 1, mesh = mesh, transform = Mat4(1), material = 1, tint = {1, 1, 1}}}, nil, {}, {})
	for eye in ([]Vec3{{0, 0.2, 2}, {0, -0.2, 2}, {0, -0.2, -2}, {0, 0.2, -2}}) {
		camera := Camera{position = eye, forward = -eye, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		frames(t, &f, camera, 1)
		n := read_normal(t, &f, camera, {})
		testing.expectf(t, n.y > 0.98 && linalg.dot(n.xyz, eye) > -0.03, "leaf from %v: %v", eye, n)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_normal_map_tilts_towards_its_axes :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// 30 degrees towards +X of the image, and towards its top (+Y).
	right := [4]u8{191, 128, 238, 255}
	up := [4]u8{128, 191, 238, 255}
	right_texture, ok1 := texture_add(r, {pixels = right[:], width = 1, height = 1, normal_map = true, name = "tilt right"})
	up_texture, ok2 := texture_add(r, {pixels = up[:], width = 1, height = 1, normal_map = true, name = "tilt up"})
	testing.expect(t, ok1 && ok2, r.error)
	tilt_right, tilt_up, flat := DEFAULT_MATERIAL, DEFAULT_MATERIAL, DEFAULT_MATERIAL
	tilt_right.textures[.Normal] = right_texture
	tilt_up.textures[.Normal] = up_texture
	flat.textures[.Normal] = right_texture
	flat.normal_scale = 0
	two_sided := tilt_right
	two_sided.two_sided = true
	materials_set(r, {tilt_right, tilt_up, flat, two_sided})
	quad := ground_quad(r)
	expected := [3]Vec3{{0.5, 0.866, 0}, {0, 0.866, -0.5}, {0, 1, 0}}
	for want, i in expected {
		scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), material = Material_Handle(i + 1), tint = {1, 1, 1}}}, nil, {}, {})
		frames(t, &f, OVERHEAD, 2)
		n := read_normal(t, &f, OVERHEAD, {0.2, 0, 0.1})
		testing.expectf(t, abs(n.x - want.x) < 0.03 && abs(n.y - want.y) < 0.03 && abs(n.z - want.z) < 0.03, "material %d: normal %v, expected %v", i + 1, n.xyz, want)
	}
	// Seen from below, a two-sided sheet is the same surface: its normal is the
	// opposite of the front one. A one-sided one shows nothing from there.
	below := Camera{position = {0, -2, 0}, forward = {0, 2, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), material = 4, tint = {1, 1, 1}}}, nil, {}, {})
	frames(t, &f, below, 2)
	n := read_normal(t, &f, below, {0.2, 0, 0.1})
	testing.expectf(t, abs(n.x + 0.5) < 0.03 && abs(n.y + 0.866) < 0.03 && abs(n.z) < 0.03, "back face: normal %v", n.xyz)
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), material = 1, tint = {1, 1, 1}}}, nil, {}, {})
	frames(t, &f, below, 2)
	testing.expectf(t, read_depth(t, &f, below, {0.2, 0, 0.1}) == 0, "a one-sided sheet shows nothing from behind")
	// Keep the same visible coat. Editing only its map must switch the resolve both ways.
	for with_map, i in ([3]bool{false, true, false}) {
		paint := DEFAULT_MATERIAL
		paint.coat.weight = 0.25
		if with_map {paint.textures[.Normal] = right_texture}
		testing.expect(t, materials_update(r, {paint}, {1}))
		frames(t, &f, OVERHEAD, 1)
		if i == 0 {renderer_pipelines_wait(r, all = true)}
		frames(t, &f, OVERHEAD, 1)
		x := read_normal(t, &f, OVERHEAD, {0.2, 0, 0.1}).x
		testing.expectf(t, abs(x - (0.5 if with_map else 0.0)) < 0.03, "step %d: normal x %v", i, x)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A flat polygon has one vertex normal: the bumps of its normal map alone widen
// the lobe of a smooth surface, hardly that of a rough one, and nothing widens
// it without them, nor over the outline of what lies in front. Bumps so steep
// that their two sides hardly face the same way widen it the most.
@(test)
a_normal_map_widens_the_roughness_of_a_flat_polygon :: proc(t: ^testing.T) {
	SIZE, TEXELS :: 64, 64
	f: Fixture
	if !fixture_init(t, &f, SIZE, SIZE, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	checker :: proc(t: ^testing.T, r: ^Renderer, name: string, right, left, up: u8) -> (Texture_Handle, bool) {
		pixels: [TEXELS * TEXELS * 4]u8
		for i in 0 ..< TEXELS * TEXELS {
			side := (i % TEXELS / 2 + i / TEXELS / 2) % 2 == 0
			pixels[i * 4], pixels[i * 4 + 1], pixels[i * 4 + 2], pixels[i * 4 + 3] = right if side else left, 128, up, 255
		}
		texture, added := texture_add(r, {pixels = pixels[:], width = TEXELS, height = TEXELS, normal_map = true, name = name})
		return texture, testing.expect(t, added, r.error)
	}
	bumps := checker(t, r, "bumps", 190, 65, 238) or_else 0
	steep := checker(t, r, "steep bumps", 211, 45, 224) or_else 0 // 81 degrees apart
	if bumps == 0 || steep == 0 {return}
	flat := DEFAULT_MATERIAL
	flat.roughness = 0.2
	smooth, rough, sheer := flat, flat, flat
	smooth.textures[.Normal], rough.textures[.Normal], sheer.textures[.Normal], rough.roughness = bumps, bumps, steep, 0.9
	if !testing.expect(t, materials_set(r, {flat, smooth, rough, sheer}), r.error) {return}
	quad := ground_quad(r)
	floor := Instance_Desc{object_id = 1, mesh = quad, transform = scale_matrix(2.4), tint = {1, 1, 1}}
	// In front of the floor, turned 40 degrees from it: their normals are not far apart.
	board := Instance_Desc{object_id = 2, mesh = quad, material = 1, transform = scale_matrix(0.8), tint = {1, 1, 1}}
	board.transform[0, 0], board.transform[1, 0], board.transform[0, 1], board.transform[1, 1] = 0.613, 0.514, -0.514, 0.613
	board.transform[1, 3] = 0.6
	Case :: struct {name: string, material: Material_Handle, board: bool, mean, most: [2]f32} // the least and the greatest of each
	for c in ([]Case{
		{"flat", 1, false, {0.19, 0.21}, {0.19, 0.21}},
		{"flat behind a board", 1, true, {0.19, 0.21}, {0.19, 0.21}},
		{"smooth with bumps", 2, false, {0.35, 0.7}, {0.5, 0.7}},
		{"rough with bumps", 3, false, {0.89, 0.95}, {0.89, 0.97}},
		{"smooth with steep bumps", 4, false, {0.55, 0.7}, {0.6, 0.7}},
	}) {
		floor.material = c.material
		instances := []Instance_Desc{floor, board}
		if !testing.expect(t, scene_given(r, instances if c.board else instances[:1], nil, {}, {}), r.error) {return}
		frames(t, &f, OVERHEAD, 2, .Normal)
		rhi.device_wait_idle(f.device)
		seen := make([][4]f16, SIZE * SIZE, context.temp_allocator)
		if !testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, seen)), rhi.device_error(f.device)) {return}
		mean, most: f32
		for p in seen {mean, most = mean + f32(p.w) / f32(len(seen)), max(most, f32(p.w))}
		testing.expectf(t, mean >= c.mean[0] && mean <= c.mean[1] && most >= c.most[0] && most <= c.most[1], "%s: roughness %.3f, up to %.3f", c.name, mean, most)
		// The pixels side by side in a quad whose normals are far apart.
		apart := 0
		least := f32(1)
		for y in 0 ..< SIZE {for x := 0; x < SIZE; x += 2 {
			a, b := seen[y * SIZE + x], seen[y * SIZE + x + 1]
			na, nb := Vec3{f32(a.x), f32(a.y), f32(a.z)} * 2 - 1, Vec3{f32(b.x), f32(b.y), f32(b.z)} * 2 - 1
			if linalg.dot(na, nb) <= 0.25 {apart, least = apart + 1, min(least, f32(a.w), f32(b.w))}
		}}
		if c.material == 4 {testing.expectf(t, apart >= 32 && least > 0.6, "%s: roughness %.3f at the least of %d steep steps", c.name, least, apart)}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The bumps of a material stay its own where another lies beside it on the same
// plane; and on a device without compute quads (rhi.Features.compute_quads) the
// same stages draw both, widened by the normals of their triangles alone.
@(test)
the_bumps_of_a_material_widen_no_other_with_and_without_quads :: proc(t: ^testing.T) {
	SIZE, TEXELS :: 64, 64
	device := shared_device.take_or_skip(t)
	if device == nil {return}
	features := &rhi.device_info(device).features
	had := features.compute_quads
	defer features.compute_quads = had
	for quads in ([]bool{true, false}) {
		if quads && !had || !quads && ODIN_OS == .Darwin {continue}
		features.compute_quads = quads
		f: Fixture
		if !fixture_init(t, &f, SIZE, SIZE, material_settings()) {return}
		defer fixture_destroy(&f)
		r := f.renderer
		pixels: [TEXELS * TEXELS * 4]u8
		for i in 0 ..< TEXELS * TEXELS {
			side := (i % TEXELS / 2 + i / TEXELS / 2) % 2 == 0
			pixels[i * 4], pixels[i * 4 + 1], pixels[i * 4 + 2], pixels[i * 4 + 3] = 190 if side else 65, 128, 238, 255
		}
		bumps, added := texture_add(r, {pixels = pixels[:], width = TEXELS, height = TEXELS, normal_map = true, name = "bumps"})
		if !testing.expect(t, added, r.error) {return}
		flat := DEFAULT_MATERIAL
		flat.roughness = 0.2
		bumpy := flat
		bumpy.textures[.Normal] = bumps
		if !testing.expect(t, materials_set(r, {bumpy, flat}), r.error) {return}
		// The seam is one pixel left of the center, inside the squares of (30, y) and (31, y).
		quad := ground_quad(r)
		left := Instance_Desc{object_id = 1, mesh = quad, material = 1, transform = scale_matrix(2), tint = {1, 1, 1}}
		right := Instance_Desc{object_id = 2, mesh = quad, material = 2, transform = scale_matrix(2), tint = {1, 1, 1}}
		left.transform[0, 3], right.transform[0, 3] = -1.036, 0.964
		if !testing.expect(t, scene_given(r, {left, right}, nil, {}, {}), r.error) {return}
		frames(t, &f, OVERHEAD, 2, .Normal)
		rhi.device_wait_idle(f.device)
		seen := make([][4]f16, SIZE * SIZE, context.temp_allocator)
		if !testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, seen)), rhi.device_error(f.device)) {return}
		mean, most: f32
		for y in 16 ..< 48 {
			for x in 16 ..< 30 {mean += f32(seen[y * SIZE + x].w) / (32 * 14)}
			most = max(most, f32(seen[y * SIZE + 31].w))
		}
		testing.expectf(t, mean > 0.35 if quads else abs(mean - 0.2) < 0.01, "quads %v: the bumps have roughness %.3f", quads, mean)
		testing.expectf(t, most < 0.21, "quads %v: the flat side of the seam has roughness %.3f", quads, most)
		testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
	}
}

// An uncoated stylized surface beside a smooth coated one on the same plane
// must not widen the coat across their shared 2x2 quad seam.
@(test)
an_uncoated_neighbor_does_not_widen_a_smooth_coat :: proc(t: ^testing.T) {
	SIZE :: 64
	f: Fixture
	if !fixture_init(t, &f, SIZE, SIZE, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	bare := DEFAULT_MATERIAL
	bare.base_color, bare.specular_factor = {0, 0, 0}, 0
	bare.stylized = {enabled = true, softness = 0.2, shade = {0.5, 0.25, 1}}
	coated := DEFAULT_MATERIAL
	coated.base_color, coated.specular_factor = {0, 0, 0}, 0
	coated.coat.weight, coated.coat.roughness = 1, 0.12
	if !testing.expect(t, materials_set(r, {bare, coated}), r.error) {return}
	quad := ground_quad(r)
	// Shift the seam one pixel left of center so (30, 32) and (31, 32) share a 2x2 quad.
	left := Instance_Desc{object_id = 1, mesh = quad, transform = scale_matrix(2), tint = {1, 1, 1}}
	right := Instance_Desc{object_id = 2, mesh = quad, material = 2, transform = scale_matrix(2), tint = {1, 1, 1}}
	left.transform[0, 3] = -1.036
	right.transform[0, 3] = 0.964
	sun := Sun_Desc{direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = 0.25 * math.PI, enabled = true}
	measure :: proc(t: ^testing.T, f: ^Fixture, instances: []Instance_Desc, sun: Sun_Desc) -> (f32, f32) {
		r := f.renderer
		if !testing.expect(t, scene_given(r, instances, nil, sun, {}), r.error) {return 0, 0}
		frames(t, f, OVERHEAD, 2)
		rhi.device_wait_idle(f.device)
		seen := make([][4]f16, SIZE * SIZE, context.temp_allocator)
		if !testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, seen)), rhi.device_error(f.device)) {return 0, 0}
		return f32(seen[32 * SIZE + 30].y), f32(seen[32 * SIZE + 31].y)
	}
	left.material = 2
	_, control := measure(t, &f, {left, right}, sun)
	left.material = 1
	uncoated, seam := measure(t, &f, {left, right}, sun)
	testing.expectf(t, uncoated < 0.005, "uncoated stylized pixel is dark: %.4f", uncoated)
	testing.expectf(t, control > 0.05, "smooth coat reflects overhead sun: %.4f", control)
	testing.expectf(t, abs(seam - control) <= 0.05 * control, "uncoated neighbor widened coat: seam %.4f vs control %.4f", seam, control)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_gloss_adds_a_highlight_and_metal_tints_it :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, material_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	matte, glossy, metal := DEFAULT_MATERIAL, DEFAULT_MATERIAL, DEFAULT_MATERIAL
	matte.base_color = {0.5, 0.5, 0.5}
	glossy.base_color = {0.5, 0.5, 0.5}
	glossy.roughness = 0.5
	metal.base_color = {1, 0.6, 0.1}
	metal.roughness = 0.5
	metal.metallic = 1
	materials_set(r, {matte, glossy, metal})
	quad := ground_quad(r)
	// The light, the camera and the floor point between them form a mirror path.
	camera := Camera{position = {0, 2, 4}, forward = {0, -2, -2}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	lights := []Light_Desc{{position = {0, 2, 0}, color = {1, 1, 1}, intensity = 4 * math.PI, range = 30, indirect = 1, scattering = 1}}
	shot :: proc(t: ^testing.T, f: ^Fixture, quad: Mesh_Handle, lights: []Light_Desc, camera: Camera, material: Material_Handle, world: Vec3) -> [3]f32 {
		r := f.renderer
		scene_given(r, {{object_id = 1, mesh = quad, transform = scale_matrix(20), material = material, tint = {1, 1, 1}}}, lights, {}, {})
		for _ in 0 ..< 3 {testing.expect(t, fixture_frame(f, {camera = camera}), r.error)}
		rhi.device_wait_idle(f.device)
		pixels, w, _, ok := golden_capture(r)
		testing.expect(t, ok, r.error)
		if !ok {return {}}
		defer delete(pixels)
		p := target_pixel(r, camera, world)
		i := (p.y * w + p.x) * 4
		return {f32(pixels[i]), f32(pixels[i + 1]), f32(pixels[i + 2])}
	}
	mirror := Vec3{0, 0, 2}
	aside := Vec3{2.5, 0, 0.5}
	matte_mirror := shot(t, &f, quad, lights, camera, 1, mirror)
	glossy_mirror := shot(t, &f, quad, lights, camera, 2, mirror)
	matte_aside := shot(t, &f, quad, lights, camera, 1, aside)
	glossy_aside := shot(t, &f, quad, lights, camera, 2, aside)
	metal_mirror := shot(t, &f, quad, lights, camera, 3, mirror)
	metal_aside := shot(t, &f, quad, lights, camera, 3, aside)
	testing.expectf(t, glossy_mirror.g > matte_mirror.g + 20, "a glossy floor mirrors the light: %v against %v", glossy_mirror, matte_mirror)
	testing.expectf(t, abs(glossy_aside.g - matte_aside.g) < 12, "away from the mirror path gloss changes little: %v against %v", glossy_aside, matte_aside)
	testing.expectf(t, abs(glossy_mirror.r - glossy_mirror.b) < 8, "the highlight of a dielectric has the color of the light: %v", glossy_mirror)
	testing.expectf(t, metal_mirror.r > metal_mirror.b + 60, "the highlight of a metal has its color: %v", metal_mirror)
	testing.expectf(t, metal_aside.g < matte_aside.g / 2, "a metal has no diffuse reflection: %v against %v", metal_aside, matte_aside)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_textures_color_the_bounced_light :: proc(t: ^testing.T) {
	f: Fixture
	settings := DEFAULT_SETTINGS
	// The indirect light itself: the lit floor of a room this bright goes white
	// through the display transform.
	settings.taa = false
	settings.probe_budget = 4096
	settings.probe_rays = 64
	settings.probe_grid, settings.probe_cascades = 8, 2
	settings.probe_spacing = 1.5
	if !fixture_init(t, &f, 96, 64, settings, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	red := [4]u8{255, 0, 0, 255}
	texture, added := texture_add(r, {pixels = red[:], width = 1, height = 1, srgb = true, name = "red"})
	testing.expect(t, added, r.error)
	// A white emitter whose emission texture leaves only red.
	lamp := DEFAULT_MATERIAL
	lamp.emission = {3, 3, 3}
	lamp.textures[.Emission] = texture
	materials_set(r, {lamp})
	cube_corners := [8]Vec3{{-1, -1, -1}, {1, -1, -1}, {1, 1, -1}, {-1, 1, -1}, {-1, -1, 1}, {1, -1, 1}, {1, 1, 1}, {-1, 1, 1}}
	faces := [6][4]int{{0, 3, 2, 1}, {4, 5, 6, 7}, {0, 4, 7, 3}, {1, 2, 6, 5}, {0, 1, 5, 4}, {3, 7, 6, 2}}
	normals := [6]Vec3{{0, 0, -1}, {0, 0, 1}, {-1, 0, 0}, {1, 0, 0}, {0, -1, 0}, {0, 1, 0}}
	uvs := [4]Vec2{{0, 0}, {1, 0}, {1, 1}, {0, 1}}
	vertices: [24]Mesh_Vertex
	indices: [36]u32
	for face, i in faces {
		for corner, k in face {vertices[i * 4 + k] = {position = cube_corners[corner] * 0.5, normal = normals[i], uv = uvs[k], color = {1, 1, 1}}}
		base := u32(i * 4)
		for q, k in ([6]u32{base, base + 1, base + 2, base, base + 2, base + 3}) {indices[i * 6 + k] = q}
	}
	cube, ok := mesh_add(r, vertices[:], indices[:])
	testing.expect(t, ok)
	// The second emitter selects blue with UV1 while UV0 always reads red.
	// A missing UV1 interpolation would therefore keep the bounced light red.
	for &v in vertices {v.uv = {0.25, 0.5}; v.uv1 = {0.75, 0.5}}
	secondary, secondary_ok := mesh_add(r, vertices[:], indices[:])
	testing.expect(t, secondary_ok, r.error)
	image: [16 * 16 * 4]u8
	for y in 0 ..< 16 {for x in 0 ..< 16 {
		i := (y * 16 + x) * 4
		image[i] = 255 if x < 8 else 0
		image[i + 2] = 0 if x < 8 else 255
		image[i + 3] = 255
	}}
	secondary_texture, texture_ok := texture_add(r, {pixels = image[:], width = 16, height = 16, srgb = true, name = "bounce UV halves"})
	testing.expect(t, texture_ok, r.error)
	box :: proc(position, scale: Vec3) -> Mat4 {
		m := Mat4(1)
		m[0, 0], m[1, 1], m[2, 2] = scale.x, scale.y, scale.z
		m[0, 3], m[1, 3], m[2, 3] = position.x, position.y, position.z
		return m
	}
	white := Vec3{0.9, 0.9, 0.9}
	instances := []Instance_Desc{
		{object_id = 1, mesh = cube, transform = box({0, -0.1, 0}, {6, 0.2, 6}), tint = white},
		{object_id = 2, mesh = cube, transform = box({0, 3.1, 0}, {6, 0.2, 6}), material = 1, tint = {1, 1, 1}},
		{object_id = 3, mesh = cube, transform = box({-3.1, 1.5, 0}, {0.2, 3.4, 6}), tint = white},
		{object_id = 4, mesh = cube, transform = box({3.1, 1.5, 0}, {0.2, 3.4, 6}), tint = white},
		{object_id = 5, mesh = cube, transform = box({0, 1.5, -3.1}, {6, 3.4, 0.2}), tint = white},
		{object_id = 6, mesh = cube, transform = box({0, 1.5, 3.1}, {6, 3.4, 0.2}), tint = white},
	}
	camera := Camera{position = {0, 2.5, 2.5}, forward = {0, -2.5, -2.5}, up = {0, 1, 0}, fov_y = 70, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for provider in ([]Trace_Mode{.Software, .Hardware}) {
		if !fixture_traces(r, provider) {continue}
		settings.trace_mode = provider
		testing.expect(t, renderer_apply_settings(r, settings), r.error)
		for mesh, uv_set in ([2]Mesh_Handle{cube, secondary}) {
			lamp.textures[.Emission] = texture if uv_set == 0 else secondary_texture
			lamp.maps.emission.uv_set = u32(uv_set)
			materials_set(r, {lamp})
			instances[1].mesh = mesh
			scene_given(r, instances, nil, {}, {sky = {0, 0, 0}})
			renderer_reset_history(r)
			frames(t, &f, camera, 16, .Indirect)
			rhi.device_wait_idle(f.device)
			pixels, w, _, captured := golden_capture(r)
			testing.expect(t, captured, r.error)
			if !captured {return}
			p := target_pixel(r, camera, {0, 0.001, 0})
			i := (p.y * w + p.x) * 4
			floor := [3]f32{f32(pixels[i]), f32(pixels[i + 1]), f32(pixels[i + 2])}
			selected, other := floor.r, floor.b
			if uv_set == 1 {selected, other = floor.b, floor.r}
			testing.expectf(t, selected > 40 && selected > floor.g * 2 && selected > other * 2, "%v UV%d colors the bounced light with its emission texture: %v", provider, uv_set, floor)
			delete(pixels)
		}
		// Under a black ceiling, the white light of a lamp comes back to the floor
		// from the walls: from walls a program paints red over a blue row as from
		// a red row.
		grid := program_find(r, "Grid", .Surface)
		if !testing.expect(t, grid != nil, "the tests have the Grid program") {return}
		black, row, painted := DEFAULT_MATERIAL, DEFAULT_MATERIAL, DEFAULT_MATERIAL
		black.base_color = {0, 0, 0}
		row.base_color = {1, 0, 0}
		painted.base_color = {0, 0, 1}
		painted.program_id = grid.id
		painted.custom_params = program_defaults(grid)
		for name in ([]string{"color", "line_color"}) {testing.expect(t, program_parameter_set(&painted.custom_params, program_parameter(grid, name), {1, 0, 0, 0}))}
		materials_set(r, {black, row, painted})
		lamp_light := []Light_Desc{{position = {0, 1.5, 0}, color = {1, 1, 1}, intensity = 16 * math.PI, range = 30, indirect = 1, scattering = 1}}
		floors: [2][3]f32
		for &floor, k in floors {
			room: [6]Instance_Desc
			copy(room[:], instances)
			room[1].mesh = cube
			for &wall in room[2:] {
				wall.material = Material_Handle(2 + k)
				wall.tint = {1, 1, 1}
			}
			scene_given(r, room[:], lamp_light, {}, {sky = {0, 0, 0}})
			renderer_reset_history(r)
			frames(t, &f, camera, 16, .Indirect)
			rhi.device_wait_idle(f.device)
			pixels, w, _, captured := golden_capture(r)
			testing.expect(t, captured, r.error)
			if !captured {return}
			p := target_pixel(r, camera, {0, 0.001, 0})
			i := (p.y * w + p.x) * 4
			floor = {f32(pixels[i]), f32(pixels[i + 1]), f32(pixels[i + 2])}
			delete(pixels)
		}
		red, programmed := floors[0], floors[1]
		testing.expectf(t, red.r > red.b + 12 && abs(programmed.r - red.r) < 8 && abs(programmed.b - red.b) < 8, "%v walls of the program color the bounced light as the row does: %v against %v", provider, programmed, red)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
texture_table_has_a_budget :: proc(t: ^testing.T) {
	f: Fixture
	settings := material_settings()
	settings.texture_max_size = 4
	if !fixture_init(t, &f, 32, 32, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	image: [16 * 16 * 4]u8
	for &b in image {b = 200}
	_, ok := texture_add(r, {pixels = image[:], width = 16, height = 16, name = "large"})
	testing.expect(t, ok, r.error)
	desc := rhi.texture_desc(f.device, r.textures.textures[0])
	testing.expect(t, desc.width == 4 && desc.height == 4 && desc.mip_levels == 3, "an image over the size limit starts at the level that fits")
	testing.expect_value(t, r.textures.bytes, u64((16 + 4 + 1) * 4))
	_, ok = texture_add(r, {pixels = image[:5 * 3 * 4], width = 5, height = 3, srgb = true, name = "odd"})
	testing.expect(t, ok, r.error)
	desc = rhi.texture_desc(f.device, r.textures.textures[1])
	testing.expect(t, desc.width == 2 && desc.height == 1 && desc.mip_levels == 2, "sizes that are not powers of two are reduced like the rest")
	_, ok = texture_add(r, {pixels = image[:8], width = 2, height = 2, name = "short"})
	testing.expect(t, !ok, "pixels that do not cover the image are rejected")
	// The table grows past the entries it starts with.
	for texture_count(r) < rhi.TEXTURE_TABLE_FIRST + 1 {
		_, ok = texture_add(r, {pixels = image[:4], width = 1, height = 1, name = "filler"})
		testing.expect(t, ok, r.error)
		if !ok {return}
	}
	last := Texture_Handle(texture_count(r))
	testing.expect_value(t, texture_index(r, last), u32(TEXTURE_RESERVED + rhi.TEXTURE_TABLE_FIRST))
	testing.expect_value(t, u32(sky_map(r, last, false).x), texture_index(r, last))
	testing.expect(t, texture_capacity(r) == rhi.texture_table_limit(f.device) - TEXTURE_RESERVED && texture_capacity(r) > rhi.TEXTURE_TABLE_FIRST)
	// A material that names a texture that does not exist renders without it.
	material := DEFAULT_MATERIAL
	material.textures[.Base_Color] = last + 5
	materials_set(r, {material})
	testing.expect_value(t, r.scene.materials[1].textures[.Base_Color], GPU_NONE)
	textures_clear(r)
	testing.expect_value(t, texture_count(r), 0)
	_, ok = texture_add(r, {pixels = image[:4], width = 1, height = 1, name = "after clear"})
	testing.expect(t, ok, r.error)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_changes_keep_frames_allocation_free :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	texel := [4]u8{90, 160, 220, 255}
	texture, added := texture_add(r, {pixels = texel[:], width = 1, height = 1, srgb = true, name = "texel"})
	testing.expect(t, added, r.error)
	material := DEFAULT_MATERIAL
	material.textures[.Base_Color] = texture
	materials_set(r, {material})
	quad := ground_quad(r, 1)
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), tint = {1, 1, 1}}}, nil, {}, {})
	frames(t, &f, OVERHEAD, 4)
	tlas_nodes := len(r.scene.tlas_nodes)
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	{
		context.allocator = mem.tracking_allocator(&tracker)
		for i in 0 ..< 4 {
			material.roughness = 0.2 + 0.2 * f32(i)
			materials_set(r, {material})
			testing.expect(t, !r.scene.instances_dirty && !r.scene.lights_dirty, "a change of values leaves the instances, the TLAS and the lights alone")
			testing.expect(t, fixture_frame(&f, {camera = OVERHEAD}), r.error)
		}
	}
	testing.expect_value(t, tracker.total_allocation_count, i64(0))
	testing.expect_value(t, len(r.scene.tlas_nodes), tlas_nodes)
	testing.expectf(t, abs(read_normal(t, &f, OVERHEAD, {}).w - 0.8) < 0.01, "the last roughness is on screen: %v", read_normal(t, &f, OVERHEAD, {}))
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A mirror reads the gloss of the probe volume, which holds the sky blurred
// over its lobe: under an open sky it shows the lit zenith nearly as bright as
// without the volume, and under a roof the roof, not the sky.
@(test)
material_mirror_reads_the_sky_from_the_probes_and_not_under_a_roof :: proc(t: ^testing.T) {
	f: Fixture
	settings := material_settings()
	settings.gi_enabled = true
	if !fixture_init(t, &f, 64, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// A sky lit only within 22.5 degrees of the zenith: blurred over a hemisphere, a sixth of it
	// reaches straight up.
	WIDE, TALL :: 32, 16
	image: [WIDE * TALL * 4]u8
	for i in 0 ..< WIDE * 2 * 4 {image[i] = 255}
	sky, added := texture_add(r, {pixels = image[:], width = WIDE, height = TALL, name = "zenith"})
	testing.expect(t, added, r.error)
	mirror, roof := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	mirror.base_color = {0.9, 0.9, 0.9}
	mirror.metallic = 1
	mirror.roughness = 0.05
	roof.base_color = {0.2, 0.2, 0.2}
	materials_set(r, {mirror, roof})
	quad := ground_quad(r)
	floor := Instance_Desc{object_id = 1, mesh = quad, transform = scale_matrix(20), material = 1, tint = {1, 1, 1}}
	environment := Environment{sky = {1, 1, 1}, sky_texture = sky}
	scene_given(r, {floor}, nil, {}, environment)
	settled :: proc(t: ^testing.T, f: ^Fixture, camera: Camera) -> [3]f32 {
		frames(t, f, camera, 48)
		return screen_color(t, f, camera, {0, 0, 0})
	}
	// Looking straight down, the floor mirrors the zenith.
	probed := settled(t, &f, OVERHEAD)
	settings.gi_enabled = false
	testing.expect(t, renderer_apply_settings(r, settings))
	sky_only := settled(t, &f, OVERHEAD)
	testing.expectf(t, sky_only.r > 100, "without the volume the mirror shows the lit zenith: %v", sky_only)
	testing.expectf(t, probed.r > sky_only.r * 0.7, "with the volume the mirror shows the lit zenith: %v against %v", probed, sky_only)

	// The last cascade ends before this mirror. Substituting diffuse sky
	// there would draw a dark band across the reflection.
	small := settings
	small.gi_enabled = true
	small.probe_grid, small.probe_cascades, small.probe_spacing = 8, 1, 1
	testing.expect(t, renderer_apply_settings(r, small), r.error)
	high := OVERHEAD
	high.position.y = 10
	beyond := settled(t, &f, high)
	testing.expectf(t, beyond.r > sky_only.r * 0.85,
		"zenith beyond the last cascade: %v against sky %v", beyond, sky_only)

	// A roof facing down over the floor, the eye under it.
	settings.gi_enabled = true
	testing.expect(t, renderer_apply_settings(r, settings))
	over := scale_matrix(4)
	over[1, 1], over[2, 2], over[1, 3] = -4, -4, 1.2
	scene_given(r, {floor, {object_id = 2, mesh = quad, transform = over, material = 2, tint = {1, 1, 1}}}, nil, {}, environment)
	under := OVERHEAD
	under.position = {0, 0.8, 0}
	roofed := settled(t, &f, under)
	testing.expectf(t, roofed.r < sky_only.r * 0.5, "under a roof the mirror does not show the sky: %v against %v", roofed, sky_only)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Without traced reflections a smooth metal still shows what is around it, as
// sharp as the rays of the probes tell it apart: under a panel that glows it
// is bright, and a few metres aside, where the panel is off its lobe, dark.
// From the irradiance of the probes alone it showed the mean of a hemisphere:
// a third as bright under the panel and a glow of it everywhere else.
@(test)
material_metal_without_traced_reflections_shows_what_is_around_it :: proc(t: ^testing.T) {
	f: Fixture
	settings := material_settings()
	settings.gi_enabled = true
	if !fixture_init(t, &f, 64, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	metal, dark := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	metal.base_color = {0.9, 0.9, 0.9}
	metal.metallic = 1
	metal.roughness = 0.2
	dark.base_color = {0, 0, 0}
	materials_set(r, {metal, dark})
	quad := ground_quad(r)
	floor := Instance_Desc{object_id = 1, mesh = quad, transform = scale_matrix(30), material = 1, tint = {1, 1, 1}}
	over := scale_matrix(4)
	over[1, 1], over[2, 2], over[1, 3] = -4, -4, 4
	panel := Instance_Desc{object_id = 2, mesh = quad, transform = over, material = 2, tint = {1, 1, 1}, emission = {0.5, 0.5, 0.5}}
	scene_given(r, {floor, panel}, nil, {}, {})
	frames(t, &f, OVERHEAD, 64)
	under := screen_color(t, &f, OVERHEAD, {0, 0, 0})
	aside := OVERHEAD
	aside.position = {9, 2, 0}
	frames(t, &f, aside, 64)
	away := screen_color(t, &f, aside, {9, 0, 0})
	testing.expectf(t, under.r > 110, "under the panel the metal shows it: %v", under)
	testing.expectf(t, away.r * 6 < under.r, "aside of the panel the metal does not: %v against %v", away, under)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Beyond the probe volume the light around a surface is the sky's, as much of
// it as the surface sees: under an open sky all of it, and under a roof, which
// no probe reaches there either, the little that comes in past its edges.
@(test)
beyond_the_probe_volume_a_surface_takes_the_sky_it_sees :: proc(t: ^testing.T) {
	f: Fixture
	settings := material_settings()
	settings.gi_enabled = true
	settings.probe_grid, settings.probe_cascades, settings.probe_spacing = 8, 1, 1
	if !fixture_init(t, &f, 64, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	white := DEFAULT_MATERIAL
	white.base_color = {0.8, 0.8, 0.8}
	white.roughness = 1
	materials_set(r, {white})
	quad := ground_quad(r)
	floor := Instance_Desc{object_id = 1, mesh = quad, transform = scale_matrix(60), material = 1, tint = {1, 1, 1}}
	environment := Environment{sky = {1, 1, 1}}
	// The eye, and the volume around it, 10 m over the floor it looks at.
	high := OVERHEAD
	high.position = {0, 10, 0}
	scene_given(r, {floor}, nil, {}, environment)
	frames(t, &f, high, 48)
	open := screen_color(t, &f, high, {0, 0, 0})
	testing.expectf(t, open.r > 60, "under an open sky the floor takes its light: %v", open)
	over := scale_matrix(60)
	over[1, 1], over[2, 2], over[1, 3] = -60, -60, 12
	scene_given(r, {floor, {object_id = 2, mesh = quad, transform = over, material = 1, tint = {1, 1, 1}}}, nil, {}, environment)
	frames(t, &f, high, 48)
	roofed := screen_color(t, &f, high, {0, 0, 0})
	testing.expectf(t, roofed.r < open.r * 0.5, "under a roof the floor takes the sky it sees: %v against %v", roofed, open)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A probe ray that finds a surface with a program gathers what the program
// gives there (points.odin), not the values of its row: no stage of rays runs
// it. With the program alone in the scene its stage takes the whole window of
// points; with another one the points are binned by program.
@(test)
material_program_shows_in_what_the_probes_find :: proc(t: ^testing.T) {
	f: Fixture
	settings := material_settings()
	settings.gi_enabled = true
	if !fixture_init(t, &f, 96, 64, settings, programs = true, reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	grid, pieces := program_find(r, "Grid", .Surface), program_find(r, "Pieces", .Surface)
	testing.expect(t, grid != nil && pieces != nil, "the tests have the Grid and Pieces programs")
	if grid == nil || pieces == nil {return}
	floor_mat, wall, other := DEFAULT_MATERIAL, DEFAULT_MATERIAL, DEFAULT_MATERIAL
	other.program_id = pieces.id
	other.custom_params = program_defaults(pieces)
	other.alpha_mode = .Blend
	floor_mat.base_color = {0.9, 0.9, 0.9}
	floor_mat.roughness = 0.9
	// Its row is blue; its program paints it red.
	wall.base_color = {0, 0, 1}
	wall.program_id = grid.id
	wall.custom_params = program_defaults(grid)
	testing.expect(t, program_parameter_set(&wall.custom_params, program_parameter(grid, "color"), {1, 0, 0, 0}))
	testing.expect(t, program_parameter_set(&wall.custom_params, program_parameter(grid, "line_color"), {1, 0, 0, 0}))
	quad := ground_quad(r)
	// A wall stands beside the floor, facing +z, lit from the side of the camera so it bounces red onto the floor.
	standing := scale_matrix(10)
	standing[1, 1], standing[1, 2], standing[2, 1], standing[2, 2] = 0, -10, 10, 0
	standing[2, 3] = -2
	instances := []Instance_Desc{
		{object_id = 1, mesh = quad, transform = scale_matrix(20), material = 1, tint = {1, 1, 1}},
		{object_id = 2, mesh = quad, transform = standing, material = 2, tint = {1, 1, 1}},
	}
	// Sun aims horizontally at the wall (+z -> -z), grazing the floor so floor color comes from wall bounce.
	sun := Sun_Desc{direction = linalg.normalize(Vec3{0, 0.05, 1}), color = {1, 1, 1}, illuminance = 4 * math.PI, enabled = true, indirect = 1, scattering = 1}
	camera := Camera{position = {0, 2, 2}, forward = {0, -2, -2}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for binned in ([]bool{false, true}) {
		// The other program is in a row of the table that no instance takes.
		materials_set(r, {floor_mat, wall, other if binned else DEFAULT_MATERIAL})
		scene_given(r, instances, nil, sun, {})
		testing.expect_value(t, r.scene.programs_used, u32(2 if binned else 1))
		frames(t, &f, camera, 16)
		// The points run the opaque program alone: the other one is blended, and in a row no instance takes.
		testing.expect(t, program_bit_has(&r.scene.active_opaque_programs, grid.id) && !program_bit_has(&r.scene.active_opaque_programs, pieces.id))
		testing.expect_value(t, r.scene.active_opaque_count, u32(1))
		bounced := screen_color(t, &f, camera, {0, 0, -0.5})
		testing.expectf(t, bounced.r > bounced.b + 20, "binned %v: the probes gather the wall as its program paints it: %v", binned, bounced)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// DDGI evaluates standard and non-GI Surface programs directly from the base
// material table without binning or dispatching surface_points stages, and
// dispatches only active GI-overriding programs in the scene.
@(test)
ddgi_skips_non_gi_and_inactive_program_dispatches_and_gathers_fast_bindless_bounce :: proc(t: ^testing.T) {
	f: Fixture
	settings := material_settings()
	settings.gi_enabled = true
	if !fixture_init(t, &f, 96, 64, settings, programs = true, reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	gloss := program_find(r, "Gloss", .Surface)
	grid := program_find(r, "Grid", .Surface)
	pieces := program_find(r, "Pieces", .Surface)
	if !testing.expect(t, gloss != nil && grid != nil && pieces != nil, "the tests have Gloss, Grid and Pieces") {return}
	testing.expect_value(t, gloss.gi, false)
	testing.expect_value(t, grid.gi, true)
	testing.expect_value(t, pieces.gi, true)

	floor_mat, wall_gloss, wall_grid, wall_pieces := DEFAULT_MATERIAL, DEFAULT_MATERIAL, DEFAULT_MATERIAL, DEFAULT_MATERIAL
	floor_mat.base_color = {0.9, 0.9, 0.9}
	floor_mat.roughness = 0.9
	// Gloss keeps the row's red base_color for probes without running its Surface stage in DDGI.
	wall_gloss.base_color = {1, 0, 0}
	wall_gloss.program_id = gloss.id
	wall_gloss.custom_params = program_defaults(gloss)
	// Grid overrides a blue row to red.
	wall_grid.base_color = {0, 0, 1}
	wall_grid.program_id = grid.id
	wall_grid.custom_params = program_defaults(grid)
	testing.expect(t, program_parameter_set(&wall_grid.custom_params, program_parameter(grid, "color"), {1, 0, 0, 0}))
	testing.expect(t, program_parameter_set(&wall_grid.custom_params, program_parameter(grid, "line_color"), {1, 0, 0, 0}))
	// Pieces stays uninstantiated in cases 1-2 and becomes active in case 3.
	wall_pieces.base_color = {0, 1, 0}
	wall_pieces.program_id = pieces.id
	wall_pieces.custom_params = program_defaults(pieces)
	materials_set(r, {floor_mat, wall_gloss, wall_grid, wall_pieces})

	quad := ground_quad(r)
	standing := scale_matrix(10)
	standing[1, 1], standing[1, 2], standing[2, 1], standing[2, 2] = 0, -10, 10, 0
	standing[2, 3] = -2
	sun := Sun_Desc{direction = linalg.normalize(Vec3{0, 0.05, 1}), color = {1, 1, 1}, illuminance = 4 * math.PI, enabled = true, indirect = 1, scattering = 1}
	camera := Camera{position = {0, 2, 2}, forward = {0, -2, -2}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}

	// Case 1: Only non-GI Gloss is active; Grid & Pieces exist in table but are unused -> 0 dispatches + red bounce from base table.
	scene_given(r, {
		{object_id = 1, mesh = quad, transform = scale_matrix(20), material = 1, tint = {1, 1, 1}},
		{object_id = 2, mesh = quad, transform = standing, material = 2, tint = {1, 1, 1}},
	}, nil, sun, {})
	frames(t, &f, camera, 16)
	testing.expect_value(t, r.scene.active_opaque_count, u32(1))
	testing.expect_value(t, r.scene.active_gi_count, u32(0))
	testing.expect_value(t, r.points.frame_dispatches, u32(0))
	bounced := screen_color(t, &f, camera, {0, 0, -0.5})
	testing.expectf(t, bounced.r > bounced.b + 20, "fast bindless DDGI gathers non-GI program row color: %v", bounced)

	// Case 2: Only Grid is active as a GI program; Pieces is unused -> 1 dispatch (whole path) + red bounce from Grid.
	scene_given(r, {
		{object_id = 1, mesh = quad, transform = scale_matrix(20), material = 1, tint = {1, 1, 1}},
		{object_id = 2, mesh = quad, transform = standing, material = 3, tint = {1, 1, 1}},
	}, nil, sun, {})
	frames(t, &f, camera, 16)
	testing.expect_value(t, r.scene.active_gi_count, u32(1))
	testing.expect_value(t, r.points.frame_dispatches, u32(1))
	bounced = screen_color(t, &f, camera, {0, 0, -0.5})
	testing.expectf(t, bounced.r > bounced.b + 20, "single active GI program resolves without unused programs: %v", bounced)

	// Case 3: Two active GI programs (Grid + Pieces) -> 2 dispatches (binned path), clean validation.
	side_wall := standing
	side_wall[0, 3] = 6
	scene_given(r, {
		{object_id = 1, mesh = quad, transform = scale_matrix(20), material = 1, tint = {1, 1, 1}},
		{object_id = 2, mesh = quad, transform = standing, material = 3, tint = {1, 1, 1}},
		{object_id = 3, mesh = quad, transform = side_wall, material = 4, tint = {1, 1, 1}},
	}, nil, sun, {})
	frames(t, &f, camera, 8)
	testing.expect_value(t, r.scene.active_gi_count, u32(2))
	testing.expect_value(t, r.points.frame_dispatches, u32(2))
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// With the pipeline thread a frame does not wait for the driver to make the
// pipelines of a program whose stages changed since the renderer started (an
// edit in the editor, program_stages_publish): it draws its materials as their
// rows, and the frames after they are made draw the program. A thumbnail, read
// back at once, waits for them.
@(test)
material_program_draws_as_its_rows_until_its_pipelines_are_made :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, material_settings(), desc = {pipeline_thread = true}, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	program_graphics_destroy(r)
	grid := program_find(r, "Grid", .Surface)
	if !testing.expect(t, grid != nil, "the tests have the Grid program") {return}
	floor_mat, wall := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	// Its row is blue; its program paints it red.
	wall.base_color = {0, 0, 1}
	wall.program_id = grid.id
	wall.custom_params = program_defaults(grid)
	for name in ([]string{"color", "line_color"}) {testing.expect(t, program_parameter_set(&wall.custom_params, program_parameter(grid, name), {1, 0, 0, 0}))}
	state: Thumbnail_GPU
	defer thumbnail_destroy(f.device, &state)
	positions := [6]Vec3{{-1, 0, -1}, {1, 0, 1}, {1, 0, -1}, {-1, 0, -1}, {-1, 0, 1}, {1, 0, 1}}
	vertices: [6]Thumbnail_Vertex
	for position, i in positions {vertices[i] = {position = position, normal = {0, 1, 0}, tint = {1, 1, 1}}}
	pixels := make([]u8, 64 * 64 * 4)
	defer delete(pixels)
	if testing.expect(t, renderer_thumbnail(r, &state, vertices[:], {wall}, 64, 64, pixels), r.error) {
		center := (32 * 64 + 32) * 4
		testing.expectf(t, pixels[center] > pixels[center + 2] + 70, "a thumbnail draws the program at once: %v", pixels[center:center + 4])
	}
	materials_set(r, {floor_mat, wall})
	quad := ground_quad(r)
	standing := scale_matrix(10)
	standing[1, 1], standing[1, 2], standing[2, 1], standing[2, 2] = 0, -10, 10, 0
	standing[2, 3] = -3
	scene_given(r, {
		{object_id = 1, mesh = quad, transform = scale_matrix(20), material = 1, tint = {1, 1, 1}},
		{object_id = 2, mesh = quad, transform = standing, material = 2, tint = {1, 1, 1}},
	}, nil, {direction = linalg.normalize(Vec3{0, 0.5, 1}), color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0, 0, 0.05}})
	camera := Camera{position = {0, 2, 2}, forward = {0, -2, -2}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	look :: proc(t: ^testing.T, f: ^Fixture, camera: Camera) -> [3]f32 {
		rhi.device_wait_idle(f.device)
		pixels, w, _, ok := golden_capture(f.renderer)
		testing.expect(t, ok, f.renderer.error)
		if !ok {return {}}
		defer delete(pixels)
		p := target_pixel(f.renderer, camera, {0, 0.3, -3}, true)
		i := (p.y * w + p.x) * 4
		return {f32(pixels[i]), f32(pixels[i + 1]), f32(pixels[i + 2])}
	}
	// Thumbnail preparation can also warm the compute stages. Invalidate the
	// camera program after it settles, as a subsequent surface edit would.
	renderer_pipelines_wait(r, all = true)
	program_computes_destroy(r, &r.visibility_shading.stages)
	pipeline_threads_hold(r, true)
	testing.expect(t, fixture_frame(&f, {camera = camera}), r.error)
	pipeline_threads_hold(r, false)
	// What a capture waits for until it is 0: the pipelines the frame drew without.
	asked := renderer_pipelines_pending(r)
	testing.expectf(t, asked >= 1, "the frame asked the thread for the pipelines of the program: %d pending", asked)
	late := renderer_pipelines_late(r)
	testing.expect(t, late > 0)
	seen := look(t, &f, camera)
	testing.expectf(t, seen.b > seen.r + 40, "until they are made the wall is its row: %v", seen)
	for renderer_pipelines_pending(r) > 0 {
		renderer_pipelines_wait(r)
		testing.expect_value(t, renderer_pipelines_pending(r), 0)
		renderer_reset_history(r)
		frames(t, &f, camera, 3)
	}
	seen = look(t, &f, camera)
	testing.expectf(t, seen.r > 3 * seen.b, "then it is what its program paints: %v", seen)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Ordinary programs start ready to shade. Unused attachment layouts occupy
// no per-program graphics pipelines.
@(test)
material_program_pipelines_are_made_with_the_renderer :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 48, material_settings(), desc = {pipeline_thread = true}, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	testing.expect_value(t, renderer_pipelines_pending(r), 0)
	for name in ([]string{"Grid", "Pieces", "Sampled", "Tiled"}) {
		program := program_find(r, name, .Surface)
		if !testing.expectf(t, program != nil, "the tests have the %s program", name) {return}
		code := r.visibility_shading.stages.codes[program.id]
		testing.expectf(t, r.visibility_shading.stages.pipelines[program.id] != 0, "%s shades in compute", name)
		testing.expect(t, code != nil && rhi.pipeline_bindings(code) <= rhi.MAX_PIPELINE_BINDINGS)
		testing.expectf(t, r.points.stages.pipelines[program.id] != 0, "and that of its points")
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A program with a detail (Program.detail) shows where a pixel spans less
// than its detail, its row where a pixel spans more than twice it, and
// between them both in the pattern of the fade; a program without one shows
// at every distance. Measured on the base color of a floor that faces the
// camera, every pixel at the same depth.
@(test)
material_program_gives_its_far_pixels_to_its_row :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	detailed, grid := program_find(r, "Detailed", .Surface), program_find(r, "Grid", .Surface)
	if !testing.expect(t, detailed != nil && grid != nil, "the tests have the Detailed and Grid programs") {return}
	testing.expect_value(t, detailed.detail, f32(0.01))
	testing.expect_value(t, grid.detail, f32(0))
	// Their rows are blue; their programs paint them red.
	near, everywhere := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	near.base_color, everywhere.base_color = {0, 0, 1}, {0, 0, 1}
	near.program_id, everywhere.program_id = detailed.id, grid.id
	near.custom_params, everywhere.custom_params = program_defaults(detailed), program_defaults(grid)
	for name in ([]string{"color", "line_color"}) {testing.expect(t, program_parameter_set(&everywhere.custom_params, program_parameter(grid, name), {1, 0, 0, 0}))}
	materials_set(r, {near, everywhere})
	quad := ground_quad(r)
	// The share of the pixels of the view that show the row.
	row_share :: proc(t: ^testing.T, f: ^Fixture, height: f32) -> f32 {
		r := f.renderer
		camera := OVERHEAD
		camera.position.y = height
		frames(t, f, camera, 2, .Albedo)
		rhi.device_wait_idle(f.device)
		pixels := make([]u8, int(r.targets.width * r.targets.height) * 4, context.temp_allocator)
		albedo_drawn(t, f.device, r, pixels)
		rows := 0
		for i := 0; i < len(pixels); i += 4 {
			if pixels[i + 2] > 200 && pixels[i] < 50 {rows += 1} else {testing.expectf(t, pixels[i] > 200 && pixels[i + 2] < 50, "a pixel is the program or the row: %v", pixels[i:i + 4])}
		}
		return f32(rows) / f32(len(pixels) / 4)
	}
	// A pixel spans 2 tan(30 degrees) / 64 of the height: 0.4 m is under the detail, 3 m over twice it, 0.8 m 1.44 times it.
	for material in 1 ..= 2 {
		scene_given(r, {{object_id = 1, mesh = quad, transform = scale_matrix(20), material = Material_Handle(material), tint = {1, 1, 1}}}, nil, {}, {sky = {1, 1, 1}})
		testing.expectf(t, row_share(t, &f, 0.4) == 0, "material %d: near, the program", material)
		far := row_share(t, &f, 3)
		testing.expectf(t, far == (1 if material == 1 else 0), "material %d: far, the row only past the detail of a program that has one: %v", material, far)
		between := row_share(t, &f, 0.8)
		if material == 1 {testing.expectf(t, between > 0.3 && between < 0.6, "between, the pattern of the fade: %v", between)} else {testing.expect_value(t, between, 0)}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The surfaces the camera sees show what their programs give
// (program_stages.odin), those of the opaque surface and those of the layers of
// glass, not the values of their rows.
@(test)
material_program_shows_on_what_the_camera_sees :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	grid := program_find(r, "Grid", .Surface)
	if !testing.expect(t, grid != nil, "the tests have the Grid program") {return}
	// Their rows are blue; their program paints them red.
	painted := DEFAULT_MATERIAL
	painted.base_color = {0, 0, 1}
	painted.program_id = grid.id
	painted.custom_params = program_defaults(grid)
	for name in ([]string{"color", "line_color"}) {testing.expect(t, program_parameter_set(&painted.custom_params, program_parameter(grid, name), {1, 0, 0, 0}))}
	glass := painted
	glass.alpha_mode, glass.opacity = .Blend, 0.6
	materials_set(r, {painted, glass})
	quad := ground_quad(r)
	sun := Sun_Desc{direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}
	camera := OVERHEAD
	camera.position.y = 5
	scene_given(r, {{object_id = 1, mesh = quad, transform = scale_matrix(20), material = 1, tint = {1, 1, 1}}}, nil, sun, {})
	floor := screen_color(t, &f, camera, {})
	testing.expectf(t, floor.r > 100 && floor.r > 3 * floor.b, "the floor shows its program: %v", floor)
	// A white floor under a sheet of the glass.
	scene_given(r, {
		{object_id = 1, mesh = quad, transform = scale_matrix(20), tint = {1, 1, 1}},
		{object_id = 2, mesh = quad, transform = placed(4, 1), material = 2, tint = {1, 1, 1}},
	}, nil, sun, {})
	through := screen_color(t, &f, camera, {})
	testing.expectf(t, through.r > 2 * through.b, "the glass shows its program: %v", through)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A pixel list has partial groups at both edges. Every pixel must have
// the same owner with or without a reader of the material attachments.
@(test)
visibility_shading_tracks_surface_readers :: proc(t: ^testing.T) {
	f: Fixture
	settings := material_settings()
	settings.sun_shadows, settings.detail_rays, settings.contact_shadows = true, false, false
	settings.direct_samples = 1
	if !fixture_init(t, &f, 101, 77, settings, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	grid := program_find(r, "Grid", .Surface)
	if !testing.expect(t, grid != nil) {return}
	paint := DEFAULT_MATERIAL
	paint.program_id, paint.custom_params = grid.id, program_defaults(grid)
	for name in ([]string{"color", "line_color"}) {
		testing.expect(t, program_parameter_set(&paint.custom_params, program_parameter(grid, name), {1, 0, 0, 0}))
	}
	base := DEFAULT_MATERIAL
	base.base_color = {0, 0, 1}
	red_row := DEFAULT_MATERIAL
	red_row.base_color = {1, 0, 0}
	if !testing.expect(t, materials_set(r, {red_row, base}), r.error) {return}
	mesh := halves_quad(r, 1, 2)
	scene_given(r, {{object_id = 1, mesh = mesh, transform = scale_matrix(6), tint = {1, 1, 1}}},
	            nil, {}, {sky = {1, 1, 1}})
	camera := OVERHEAD
	camera.position.y = 6
	_, plan := view_plan(r, 0, true)
	frames(t, &f, camera, 2)
	testing.expect(t, r.visibility_shading.list == 0 && r.visibility_shading.args == 0)
	testing.expect(t, r.targets.normal == 0 && r.targets.motion == 0)
	rows, _, _, captured := golden_capture(r)
	if !testing.expect(t, captured, r.error) {return}
	defer delete(rows)
	if !testing.expect(t, materials_update(r, {paint}, {1}), r.error) {return}
	frames(t, &f, camera, 2)
	pixels, _, _, ok := golden_capture(r)
	if !testing.expect(t, ok, r.error) {return}
	defer delete(pixels)
	if !testing.expect(t, len(rows) == len(pixels)) {return}
	testing.expect(t, r.visibility_shading.list != 0 && r.targets.motion == 0)
	testing.expect(t, r.targets.hiz_valid && r.targets.hiz_partial)
	plan.custom_uses += {.Hiz}
	frames(t, &f, camera, 1)
	testing.expect(t, r.targets.hiz_valid && !r.targets.hiz_partial)
	plan.custom_uses -= {.Hiz}
	plan.custom_uses += {.Normal, .Motion}
	frames(t, &f, camera, 1)
	testing.expect(t, r.targets.motion != 0 && r.targets.normal != 0)
	other, _, _, compared := golden_capture(r)
	if !testing.expect(t, compared && len(other) == len(pixels), r.error) {return}
	defer delete(other)
	red, blue, error := 0, 0, 0
	for i := 0; i < len(other); i += 4 {
		if int(pixels[i]) > int(pixels[i+2]) + 32 && int(rows[i]) > int(rows[i+2]) + 32 {red += 1}
		if int(pixels[i+2]) > int(pixels[i]) + 32 && int(rows[i+2]) > int(rows[i]) + 32 {blue += 1}
		for c in 0 ..< 3 {error = max(error, abs(int(pixels[i+c]) - int(other[i+c])))}
	}
	testing.expectf(t, red > 100 && blue > 100 && error <= 3, "red %d, blue %d, largest difference %d", red, blue, error)
	plan.custom_uses -= {.Normal, .Motion}
	frames(t, &f, camera, 1)
	testing.expect(t, r.targets.normal == 0 && r.targets.motion == 0)
	plan.custom_uses += {.Normal}
	frames(t, &f, camera, 1)
	testing.expect(t, r.targets.normal != 0 && r.targets.motion == 0)
	plan.custom_uses -= {.Normal}
	// Plain UV sampling and row shading share partial tiles at the image edges.
	sampled := program_find(r, "Sampled", .Surface)
	if !testing.expect(t, sampled != nil) {return}
	sample := DEFAULT_MATERIAL
	sample.program_id, sample.custom_params = sampled.id, program_defaults(sampled)
	// A correct mip averages the checker and keeps the two colored bands.
	// Treating the view bias as an absolute footprint loses both bands.
	side :: 256
	checker := make([]u8, side * side * 4, context.temp_allocator)
	for i in 0 ..< side * side {
		y := i / side
		v := u8(255 * ((i + y) % 2))
		checker[i*4+1], checker[i*4+3] = v, 255
		checker[i*4 + (0 if y < side / 2 else 2)] = 255
	}
	image, ok_image := texture_add(r, {pixels = checker, width = side, height = side,
	                                  srgb = true, name = "plain UV checker"})
	if !testing.expect(t, ok_image, r.error) {return}
	testing.expect(t, program_parameter_set_texture(r, &sample.custom_params,
	                                               program_parameter(sampled, "image"), image))
	if !testing.expect(t, materials_update(r, {sample}, {1}), r.error) {return}
	frames(t, &f, camera, 1)
	renderer_pipelines_wait(r, all = true)
	frames(t, &f, camera, 1)
	mixed, _, _, mixed_ok := golden_capture(r)
	if !testing.expect(t, mixed_ok, r.error) {return}
	defer delete(mixed)
	// The view has neither a medium nor a height band or a body texture.
	dry := rhi.Shader_Constants{VIS_SHADE_COMP_LIT, VIS_SHADE_COMP_DRY,
		VIS_SHADE_COMP_EVEN, VIS_SHADE_COMP_UNLAYERED, VIS_SHADE_COMP_DIRECTIONAL}
	sample_flags := dry + {VIS_SHADE_COMP_UNSHADOWED, VIS_SHADE_COMP_SIMPLE}
	slot := pipeline_slot(r, .Vis_Shade, .Any, sample_flags)
	specialized, ready := program_graphics_entry(r, slot, sampled.id)
	testing.expect(t, ready && specialized.pipeline != 0 &&
		rhi.pipeline_bound(f.device, specialized.pipeline) != {},
		"the plain UV program dispatched with the view's lighting constants")
	testing.expect(t, r.targets.normal == 0 && r.targets.hiz_partial)
	plan.custom_uses += {.Normal, .Motion}
	frames(t, &f, camera, 1)
	reference, _, _, reference_ok := golden_capture(r)
	if !testing.expect(t, reference_ok && len(mixed) == len(reference), r.error) {return}
	defer delete(reference)
	difference := 0
	for v, i in mixed {difference = max(difference, abs(int(v) - int(reference[i])))}
	testing.expectf(t, difference <= 3, "mixed program error %d", difference)
	plan.custom_uses -= {.Normal, .Motion}
	// A shared normal map is an input even when Grid never asks for UVs.
	tilt := [4]u8{191, 128, 238, 255}
	texture, added := texture_add(r, {pixels = tilt[:], width = 1, height = 1, normal_map = true, name = "tilt"})
	if !testing.expect(t, added, r.error) {return}
	for mapped in ([3]bool{false, true, false}) {
		paint.textures[.Normal] = texture if mapped else 0
		if !testing.expect(t, materials_update(r, {paint}, {1}), r.error) {return}
		frames(t, &f, camera, 1)
		renderer_pipelines_wait(r, all = true)
		testing.expect_value(t, program_bit_has(&r.scene.full_input_programs, grid.id), mapped)
		flags := dry + {VIS_SHADE_COMP_UNSHADOWED}
		if !mapped {flags += {VIS_SHADE_COMP_SIMPLE}}
		entry, found := program_graphics_entry(r, pipeline_slot(r, .Vis_Shade, .Any, flags), grid.id)
		testing.expect(t, found && entry.pipeline != 0, "the mapped surface keeps its full vertex inputs")
		plan.custom_uses += {.Normal, .Motion}
		frames(t, &f, camera, 1)
		renderer_pipelines_wait(r, all = true)
		frames(t, &f, camera, 1)
		n := read_normal(t, &f, camera, {-1, 0, 0.1})
		testing.expectf(t, abs(n.x - (0.5 if mapped else 0.0)) < 0.03, "mapped %v, normal %v", mapped, n.xyz)
		plan.custom_uses -= {.Normal, .Motion}
	}
	// The sun reaches the same material on either side of the blocker's shadow.
	sun := Sun_Desc{direction = {1, 1, 0}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true}
	if !testing.expect(t, scene_given(r, {
		{object_id = 1, mesh = mesh, transform = scale_matrix(6), tint = {1, 1, 1}},
		{object_id = 2, mesh = ground_quad(r, 2), transform = placed(0.75, 1), tint = {1, 1, 1}},
	}, nil, sun, {}), r.error) {return}
	frames(t, &f, camera, 1)
	renderer_pipelines_wait(r, all = true)
	dark := screen_color(t, &f, camera, {-1, 0, 0})
	lit := screen_color(t, &f, camera, {-1, 0, 1.2})
	testing.expectf(t, lit.r > dark.r + 40, "sun %v, shadow %v", lit, dark)
	testing.expect(t, r.targets.shadow_atlas.depth != 0 && !r.targets.hiz_partial)
	testing.expect(t, r.targets.normal == 0 && r.targets.direct_sun == 0)
	sun_flags := dry + {VIS_SHADE_COMP_SIMPLE}
	entry, found := program_graphics_entry(r, pipeline_slot(r, .Vis_Shade, .Any, sun_flags), grid.id)
	testing.expect(t, found && entry.pipeline != 0, "the program receives the view's sun shadows")
	// Only the transmitting half needs sun points. The standard program on
	// the other half inherits its coat from the row and still uses the atlas.
	gloss := program_find(r, "Gloss", .Surface)
	if !testing.expect(t, gloss != nil) {return}
	settings.detail_rays = true
	if !testing.expect(t, renderer_apply_settings(r, settings), r.error) {return}
	base.diffuse_transmission = {weight = 0.5, color = {1, 1, 1}}
	paint.program_id, paint.custom_params = gloss.id, program_defaults(gloss)
	for weight in ([2]f32{0, 0.75}) {
		paint.coat.weight = weight
		if !testing.expect(t, materials_set(r, {paint, base}), r.error) {return}
		frames(t, &f, camera, 1)
		renderer_pipelines_wait(r, all = true)
		frames(t, &f, camera, 1)
		flags := sun_flags
		if weight > 0 {flags -= {VIS_SHADE_COMP_UNLAYERED}}
		slot := pipeline_slot(r, .Vis_Shade, .Any, flags)
		shade, made := program_graphics_entry(r, slot, gloss.id)
		testing.expect(t, r.targets.direct_points != 0 && made && shade.pipeline != 0 &&
		               rhi.pipeline_bound(f.device, shade.pipeline) != {},
		               "the other half's sun points leave Gloss on its own layer specialization")
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(private = "file")
compare_visibility_outputs :: proc(t: ^testing.T, f: ^Fixture, camera: Camera) -> int {
	r := f.renderer
	testing.expect(t, r.targets.normal == 0 && r.targets.motion == 0)
	depth: [64 * 64]f32
	if !testing.expect(t, opaque_depth_read(f.device, &r.targets, depth[:])) {return 0}
	covered := 0
	for d in depth {covered += int(d > 0)}
	direct, _, _, ok := golden_capture(r, context.temp_allocator)
	if !testing.expect(t, ok, r.error) {return 0}
	_, plan := view_plan(r, 0, true)
	plan.custom_uses += {.Normal, .Motion}
	defer plan.custom_uses -= {.Normal, .Motion}
	frames(t, f, camera, 2)
	reference, _, _, captured := golden_capture(r, context.temp_allocator)
	if !testing.expect(t, captured && len(direct) == len(reference) && r.targets.normal != 0) {return 0}
	error := 0
	for value, i in direct {error = max(error, abs(int(value) - int(reference[i])))}
	testing.expectf(t, error <= 3, "optional outputs change the image by %d of 255", error)
	return covered
}

@(test)
visibility_shading_mixes_rows_and_specialized_programs :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	grid, sampled := program_find(r, "Grid", .Surface), program_find(r, "Sampled", .Surface)
	if !testing.expect(t, grid != nil && sampled != nil, "the tests have the Grid and Sampled programs") {return}
	lined, imaged := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	lined.program_id, lined.custom_params = grid.id, program_defaults(grid)
	imaged.program_id, imaged.custom_params = sampled.id, program_defaults(sampled)
	materials_set(r, {lined, imaged, DEFAULT_MATERIAL})
	quad := ground_quad(r)
	// Three squares under the camera, each of its own material, and the sky around them.
	instances: [3]Instance_Desc
	for &instance, i in instances {
		transform := scale_matrix(0.5)
		transform[0, 3] = f32(i - 1) * 0.6
		instance = {object_id = u64(i + 1), mesh = quad, transform = transform, material = Material_Handle(i + 1), tint = {1, 1, 1}}
	}
	scene_given(r, instances[:], nil, {}, {sky = {1, 1, 1}})
	testing.expect(t, renderer_frame(r, {}), r.error)
	renderer_pipelines_wait(r)
	frames(t, &f, OVERHEAD, 4)
	covered := compare_visibility_outputs(t, &f, OVERHEAD)
	testing.expect(t, covered > 0 && covered < 64 * 64 / 2)
	bins_cover_each_pixel_once(t, r, 64, 64)
	// Lights near some of the tiles alone split them by class, with sides that end within a tile.
	lights := []Light_Desc{{position = {0.6, 0.5, 0}, color = {1, 1, 1}, intensity = 5, range = 0.7, radius = 0.05}}
	testing.expect(t, scene_lights_given(r, lights, {}, {sky = {1, 1, 1}}), r.error)
	for size in ([2][2]int{{64, 64}, {61, 43}}) {
		renderer_resize(r, u32(size.x), u32(size.y))
		frames(t, &f, OVERHEAD, 4)
		classes := bins_cover_each_pixel_once(t, r, size.x, size.y)
		testing.expectf(t, classes == 2, "%v: the tiles take %d classes of light", size, classes)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The lists of vis_bin.comp hold each pixel of the view once, in a complete
// tile or by itself, and the commands dispatch what they hold. classes: those
// of render.Visibility_Lights with a pixel.
@(private = "file")
bins_cover_each_pixel_once :: proc(t: ^testing.T, r: ^Renderer, width, height: int) -> (classes: int) {
	d, w := r.device, &r.visibility_shading
	p := Pass{r = r, view = &r.main, t = &r.main.targets, camera = OVERHEAD, direct_points = r.targets.direct_points != 0, use_gi = false}
	_, p.plan = view_plan(r, 0, true)
	p.surface_needs = surface_needs(&r.scene, nil)
	modes := visibility_modes(&p)
	total := int(modes.count * modes.classes)
	if !testing.expect(t, total > 0 && w.tiles != 0) {return}
	entries := make([]u32, rhi.buffer_size(d, w.list) / 4, context.temp_allocator)
	args := make([]u32, rhi.buffer_size(d, w.args) / 4, context.temp_allocator)
	tiles := make([]u32, rhi.buffer_size(d, w.tiles) / 4, context.temp_allocator)
	if !testing.expect(t, rhi.buffer_read_slice(d, w.list, 0, entries) && rhi.buffer_read_slice(d, w.args, 0, args) &&
	                      rhi.buffer_read_slice(d, w.tiles, 0, tiles), rhi.device_error(d)) {return}
	held := make([]u8, width * height, context.temp_allocator)
	take :: proc(held: []u8, width, height: int, entry: u32, side: int) -> bool {
		x, y := int(entry & 0x3fff), int(entry >> 14 & 0x3fff)
		if x + side > width || y + side > height {return false}
		for j in y ..< y + side {for i in x ..< x + side {held[j * width + i] += 1}}
		return true
	}
	whole, single, inside := 0, 0, true
	for bin in 0 ..< total {
		complete, pixels := int(entries[bin]), int(entries[total + bin])
		if complete + pixels == 0 {continue}
		classes = max(classes, bin / int(modes.count) + 1)
		start := int(entries[4 * total + bin])
		if !testing.expect(t, start + complete + pixels <= len(entries)) {return}
		for entry in entries[start:][:complete] {inside &&= take(held, width, height, entry, 8)}
		for entry in entries[start + complete:][:pixels] {inside &&= take(held, width, height, entry, 1)}
		testing.expect_value(t, int(args[3 * (1 + bin)]), complete + (pixels + 63) / 64)
		whole += complete; single += pixels
	}
	testing.expect(t, inside, "every entry lies in the view")
	testing.expect(t, whole > 0 && single > 0)
	wrong := 0
	for count in held {if count != 1 {wrong += 1}}
	testing.expectf(t, wrong == 0, "%d pixels of %dx%d are not in one bin", wrong, width, height)
	mixed := 0
	grid := int(visibility_tiles(u32(width), u32(height)))
	for tile in tiles[1:][:grid] {if tile == 0xfffffffe {mixed += 1}}
	testing.expect(t, int(tiles[0]) == mixed && int(args[0]) == mixed && whole + mixed == grid)
	return
}

// Packed normals track material layers across program and view changes.
@(test)
material_resolve_writes_layers_only_at_pixels_that_hold_them :: proc(t: ^testing.T) {
	Side :: 64
	f: Fixture
	if !fixture_init(t, &f, Side, Side, material_settings(), programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	fixture_reads(r, {.Normal})
	gloss := program_find(r, "Gloss", .Surface)
	if !testing.expect(t, gloss != nil) {return}
	a, b := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	a.coat.weight, b.coat.weight = 0.25, 0.75
	bare := DEFAULT_MATERIAL
	bare.program_id, bare.custom_params = gloss.id, program_defaults(gloss)
	coated_program := bare
	coated_program.coat = a.coat
	camera := OVERHEAD
	camera.position.x = 0.03
	if !testing.expect(t, materials_set(r, {a, a}), r.error) {return}
	mesh := halves_quad(r, 1, 2)
	if !testing.expect(t, scene_given(r, {{object_id = 1, mesh = mesh, transform = scale_matrix(3), tint = {1, 1, 1}}}, nil, {}, {}), r.error) {return}
	payload, first: [Side * Side]u32
	previous: [Side * Side]u32
	for pair, i in ([5][2]Material_Desc{{a, a}, {bare, b}, {b, bare}, {coated_program, a}, {bare, b}}) {
		if !testing.expect(t, materials_set(r, {pair[0], pair[1]}), r.error) {return}
		frames(t, &f, camera, 2)
		testing.expect(t, .Layers in surface_needs(&r.scene, nil))
		testing.expect_value(t, r.scene.active_opaque_count > 0, i != 0)
		if !testing.expect(t, rhi.texture_read(f.device, r.targets.normal, mem.slice_data_cast([]u8, payload[:])), rhi.device_error(f.device)) {return}
		coated, wrong := 0, 0
		for n, p in payload {
			_, flags := gbuffer_normal_decode(n)
			bits := transmute(asset.Material_Layers)flags
			held := .Coat in bits
			if held {coated += 1}
			if i == 2 && previous[p] == n {wrong += 1}
		}
		full := i == 0 || i == 3
		testing.expectf(t, full && coated == len(payload) ||
		                   !full && abs(coated - len(payload) / 2) <= 2 * Side,
		                   "frame %d: %d pixels with coat", i, coated)
		testing.expectf(t, wrong == 0, "frame %d: %d pixels retained the previous coat state", i, wrong)
		if i == 0 {first = payload}
		previous = payload
	}
	scene_world(r, 2, true)
	if !testing.expect(t, materials_set(r, {bare, bare}), r.error) {return}
	frames(t, &f, camera, 2)
	testing.expect(t, r.targets.normal != 0)
	scene_world(r, 3, true)
	if !testing.expect(t, materials_set(r, {a, a}), r.error) {return}
	frames(t, &f, camera, 2)
	testing.expect(t, r.targets.normal != 0)
	if !testing.expect(t, rhi.texture_read(f.device, r.targets.normal, mem.slice_data_cast([]u8, payload[:])), rhi.device_error(f.device)) {return}
	testing.expect(t, payload == first, "a new world with the same coat reconstructs its layers")
	// A custom dielectric needs both its own reflectance and a transmission payload.
	sheet := bare
	sheet.specular_factor, sheet.specular_color = 0.5, {0.5, 1, 0.25}
	sheet.diffuse_transmission = {weight = 0.625, color = {0.25, 0.5, 0.75}}
	scene_world(r, 4, true)
	if !testing.expect(t, materials_set(r, {sheet, sheet}), r.error) {return}
	frames(t, &f, camera, 2)
	target := r.targets.normal
	if !testing.expect(t, target != 0 && rhi.texture_desc(f.device, target).format == .R32_Uint) {return}
	sheet_pixels: [Side * Side]u32
	if !testing.expect(t, rhi.texture_read(f.device, target, mem.slice_data_cast([]u8, sheet_pixels[:])), rhi.device_error(f.device)) {return}
	pixel := [2]int{Side / 2, Side / 2}
	f0 := debug_pixel(t, &f, camera, {}, .Specular)
	testing.expect(t, sheet_pixels[pixel.y * Side + pixel.x] >> 24 != 0 && abs(f0.x - 0.01) < 0.001)
	away := camera
	away.position.x += 100
	frames(t, &f, away, 1)
	testing.expect(t, r.targets.normal == target)
	if !testing.expect(t, materials_set(r, {sheet, a}), r.error) {return}
	frames(t, &f, camera, 2)
	wide := r.targets.normal
	if !testing.expect(t, wide != 0 && rhi.texture_desc(f.device, wide).format == .R32_Uint) {return}
	if !testing.expect(t, materials_set(r, {sheet, sheet}), r.error) {return}
	frames(t, &f, camera, 2)
	testing.expect_value(t, r.targets.normal, target)
	testing.expect_value(t, rhi.texture_desc(f.device, r.targets.normal).format, rhi.Format.R32_Uint)
	testing.expect(t, debug_pixel(t, &f, camera, {}, .Specular) == f0)
	if rhi.texture_desc(f.device, r.targets.normal).format == .R32_Uint {
		restored: [Side * Side]u32
		if !testing.expect(t, rhi.texture_read(f.device, r.targets.normal, mem.slice_data_cast([]u8, restored[:])), rhi.device_error(f.device)) {return}
		testing.expect(t, sheet_pixels == restored, "the same sheet restores its normal and material flags")
	}
	// Views with matching layouts still share the attachment.
	scene_world(r, 5, true)
	views := [2]Frame_View{
		{camera = camera, rect = {0, 0, Side / 2, Side}},
		{camera = camera, rect = {Side / 2, 0, Side / 2, Side}},
	}
	for expected, i in ([2]rhi.Format{.R32_Uint, .R32_Uint}) {
		if i == 1 && !testing.expect(t, materials_set(r, {sheet, a}), r.error) {return}
		if !testing.expect(t, renderer_frame(r, {views = views[:]}), r.error) {return}
		layers := r.views[0].targets.normal
		if !testing.expect(t, layers != 0 && r.views[1].targets.normal == layers) {return}
		testing.expect_value(t, rhi.texture_desc(f.device, layers).format, expected)
	}
	other := scale_matrix(3)
	other[0,3] = 100
	if !testing.expect(t, scene_given(r, {
		{object_id = 1, mesh = mesh, transform = scale_matrix(3), material = 1, tint = {1, 1, 1}},
		{object_id = 2, mesh = mesh, transform = other, material = 2, tint = {1, 1, 1}},
	}, nil, {}, {}), r.error) {return}
	shared: [2]rhi.Texture
	for turn in 0 ..< 4 {
		k := turn % 2
		views[k].camera, views[1-k].camera = camera, away
		if !testing.expect(t, renderer_frame(r, {views = views[:]}), r.error) {return}
		for view, i in r.views[:2] {
			expected := rhi.Format.R32_Uint
			testing.expect_value(t, rhi.texture_desc(f.device, view.targets.normal).format, expected)
			if turn == 0 {shared[i] = view.targets.normal}
			testing.expect_value(t, view.targets.normal, shared[(i+k)%2])
		}
	}
	_, plan := view_plan(r, 0, true)
	plan.custom_uses -= {.Normal}
	scene_world(r, 6, true)
	if !testing.expect(t, materials_set(r, {bare, bare}), r.error) {return}
	if !testing.expect(t, renderer_frame(r, {views = views[:]}), r.error) {return}
	for view in r.views[:2] {testing.expect(t, view.targets.normal == 0)}
	for texture in shared {testing.expect(t, rhi.texture_desc(f.device, texture).width == 0)}
	testing.expect(t, rhi.device_validation_errors(f.device) == 0, rhi.device_validation_message(f.device))
}

// Plain and dual UVs must preserve the reference image across a material seam.
@(test)
visibility_shading_keeps_decals_across_a_seam_with_plain_and_dual_uvs :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	pixels := [16]u8{0, 255, 0, 255, 0, 0, 255, 255, 0, 255, 0, 255, 0, 0, 255, 255}
	image, ok := texture_add(r, {pixels = pixels[:], width = 2, height = 2, srgb = true, name = "seam"})
	if !testing.expect(t, ok, r.error) {return}
	paint := DEFAULT_MATERIAL
	paint.alpha_mode, paint.base_color, paint.decal = .Decal, {1, 0, 0}, {writes = {.Color}}
	patch := ground_quad(r)
	for name in ([]string{"Sampled", "Tiled"}) {
		program := program_find(r, name, .Surface)
		if !testing.expectf(t, program != nil, "the tests have the %s program", name) {return}
		material := DEFAULT_MATERIAL
		material.program_id, material.custom_params = program.id, program_defaults(program)
		testing.expect(t, program_parameter_set_texture(r, &material.custom_params, program_parameter(program, "image"), image))
		materials_set(r, {material, material, paint})
		halves := halves_quad(r, 1, 2)
		testing.expect(t, scene_given(r, {
			{object_id = 1, mesh = halves, transform = scale_matrix(3), tint = 1},
			{object_id = 2, mesh = patch, material = 3, transform = scale_matrix(0.75), tint = 1},
		}, nil, {}, {sky = {1, 1, 1}}), r.error)
		testing.expect(t, renderer_frame(r, {}), r.error)
		renderer_pipelines_wait(r)
		camera := OVERHEAD
		// The seam off the edges of the quads of the image.
		camera.position.x = 0.03
		frames(t, &f, camera, 4)
		direct, _, _, captured := golden_capture(r, context.temp_allocator)
		if !testing.expect(t, captured, r.error) {return}
		red, blue, green := 0, 0, 0
		for i := 0; i < len(direct); i += 4 {
			r, g, b := int(direct[i]), int(direct[i+1]), int(direct[i+2])
			red += int(r > max(g, b) + 32)
			blue += int(b > max(r, g) + 32)
			green += int(g > max(r, b) + 32)
		}
		testing.expectf(t, red > 300 && green > 300 && blue > 300, "%s has %d red, %d green, %d blue pixels", name, red, green, blue)
		testing.expect(t, compare_visibility_outputs(t, &f, camera) > 0)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The parameters of the Pieces program that send its one red piece distance
// metres along +X at progress 0, without turning it.
@(private = "file")
pieces_material :: proc(t: ^testing.T, pieces: ^Program, progress: f64) -> Material_Desc {
	m := DEFAULT_MATERIAL
	m.base_color = {1, 0, 0}
	m.program_id = pieces.id
	m.custom_params = program_defaults(pieces)
	Value :: struct {name: string, value: [4]f64}
	for v in ([]Value{{"progress", {progress, 0, 0, 0}}, {"spread", {}}, {"turn", {}}, {"direction", {1, 0, 0, 0}}, {"distance", {3, 0, 0, 0}}, {"reach", {3, 0, 0, 0}}, {"color", {1, 0, 0, 0}}}) {
		testing.expectf(t, program_parameter_set(&m.custom_params, program_parameter(pieces, v.name), v.value), "Pieces takes %s", v.name)
	}
	return m
}

// A program that moves vertices (Pieces) moves what the camera sees, what
// casts the shadow a ray finds, with both tracers, and draws the motion of
// the frame its parameters move it in, and none in the next.
@(test)
material_program_moves_the_vertices_the_camera_the_rays_and_the_motion_see :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), programs = true, reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	pieces := program_find(r, "Pieces", .Surface)
	if !testing.expect(t, pieces != nil && pieces.vertex.declared, "the tests have the Pieces program, which moves vertices") {return}
	materials_set(r, {pieces_material(t, pieces, 0)})
	// One piece (uv1.x 0) whose pivot is the centre of its bounds (a grey color).
	corners := [4]Vec3{{-0.5, 0, -0.5}, {0.5, 0, -0.5}, {0.5, 0, 0.5}, {-0.5, 0, 0.5}}
	vertices: [4]Mesh_Vertex
	for c, i in corners {vertices[i] = {position = c, normal = {0, 1, 0}, tangent = {1, 0, 0, 1}, uv = {c.x + 0.5, c.z + 0.5}, color = {0.5, 0.5, 0.5}}}
	piece, added := mesh_add(r, vertices[:], []u32{0, 2, 1, 0, 3, 2})
	if !testing.expect(t, added, r.error) {return}
	floor := ground_quad(r)
	sun := Sun_Desc{direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}
	instances := []Instance_Desc{
		{object_id = 1, mesh = floor, transform = scale_matrix(20), tint = {1, 1, 1}},
		{object_id = 2, mesh = piece, transform = placed(1, 1), material = 1, tint = {1, 1, 1}},
	}
	above := Camera{position = {1.5, 6, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	side := Camera{position = {0, 3, 6}, forward = {0, -3, -6}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for provider in ([]Trace_Mode{.Software, .Hardware}) {
		if !fixture_traces(r, provider) {continue}
		settings := r.settings; settings.trace_mode = provider
		testing.expect(t, renderer_apply_settings(r, settings), r.error)
		for progress in ([]f64{0, 1}) {
			materials_set(r, {pieces_material(t, pieces, progress)})
			scene_given(r, instances, nil, sun, {})
			there, away := Vec3{3, 1, 0}, Vec3{0, 1, 0}
			if progress == 1 {there, away = away, there}
			frames(t, &f, above, 2)
			seen, left := read_albedo(t, &f, above, there), read_albedo(t, &f, above, away)
			// The pivot in its vertex color (grey) tints its red.
			testing.expectf(t, seen.r > 100 && seen.g < 30 && seen.b < 30, "%v progress %v: the camera sees the piece where its program put it: %v", provider, progress, seen)
			testing.expectf(t, near_bytes(left, {255, 255, 255, 0}, 3), "%v progress %v: and the floor where it is not: %v", provider, progress, left)
			shaded := screen_color(t, &f, side, {there.x, 0, 0})
			lit := screen_color(t, &f, side, {away.x, 0, 0})
			testing.expectf(t, lit.g > shaded.g + 40, "%v progress %v: the shadow falls under the moved piece: %v vs %v", provider, progress, lit, shaded)
		}
	}
	// Half way the piece is at 3 * 0.5^3 along X: the frame it moves in draws
	// it coming from 3, the next one at rest.
	materials_set(r, {pieces_material(t, pieces, 0)})
	scene_given(r, instances, nil, sun, {})
	frames(t, &f, above, 3)
	materials_update(r, {pieces_material(t, pieces, 0.5)}, {1})
	frames(t, &f, above, 1, .Motion)
	now := Vec3{3 * 0.125, 1, 0}
	moving := target_at(t, &f, r.targets.motion, above, now)
	half := read_albedo(t, &f, above, now)
	testing.expectf(t, half.r > 100 && half.g < 30 && half.b < 30, "the piece is half way: %v", half)
	// From 3 to 0.375 m along X, 5 m under a camera of 60 degrees: 0.45 of the image.
	testing.expectf(t, moving.x > 0.3 && moving.x < 0.6 && abs(moving.y) < 0.02, "the pixel comes from where the piece was: %v", moving)
	frames(t, &f, above, 1, .Motion)
	still := target_at(t, &f, r.targets.motion, above, now)
	testing.expectf(t, abs(still.x) < 0.01 && abs(still.y) < 0.01, "a piece that stopped draws no motion: %v", still)
	// The vertex returns to its pivot while the instance moves 1.125 m.
	// Together they move right 0.75 m across a view 2 * 5 * tan(30°) wide.
	shift := placed(1, 1)
	shift[0, 3] = 1.125
	if !testing.expect(t, scene_move(r, {1}, {shift})) {return}
	materials_update(r, {pieces_material(t, pieces, 1)}, {1})
	frames(t, &f, above, 1, .Motion)
	both := target_at(t, &f, r.targets.motion, above, {1.125, 1, 0})
	expected := -0.75 / (10 * math.tan(f32(math.PI / 6)))
	testing.expectf(t, abs(both.x - expected) < 0.005 && abs(both.y) < 0.005,
	                "motion with both the vertex and instance moving, got %v, expected %v along X", both, expected)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Color on screen at a world position, after a few frames.
@(private = "file")
screen_color :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, world: Vec3) -> [3]f32 {
	r := f.renderer
	frames(t, f, camera, 3)
	rhi.device_wait_idle(f.device)
	pixels, w, _, ok := golden_capture(r)
	testing.expect(t, ok, r.error)
	if !ok {return {}}
	defer delete(pixels)
	p := target_pixel(r, camera, world, true)
	i := (p.y * w + p.x) * 4
	return {f32(pixels[i]), f32(pixels[i + 1]), f32(pixels[i + 2])}
}

// A unit square on the ground of two halves, slot 1 at -X with row left and
// slot 2 at +X with row right, each with the whole of its uvs.
@(private = "file")
halves_quad :: proc(r: ^Renderer, left, right: Material_Handle) -> Mesh_Handle {
	vertices: [8]Mesh_Vertex
	indices: [12]u32
	for half in 0 ..< 2 {
		x := -0.5 + 0.5 * f32(half)
		corners := [4]Vec3{{x, 0, -0.5}, {x + 0.5, 0, -0.5}, {x + 0.5, 0, 0.5}, {x, 0, 0.5}}
		for c, i in corners {vertices[half * 4 + i] = {position = c, normal = {0, 1, 0}, tangent = {1, 0, 0, 1}, uv = {(c.x - x) * 2, c.z + 0.5}, color = {1, 1, 1}, material = left if half == 0 else right, slot = u32(half + 1)}}
		for corner, i in ([6]u32{0, 2, 1, 0, 3, 2}) {indices[half * 6 + i] = u32(half * 4) + corner}
	}
	mesh, _ := mesh_add(r, vertices[:], indices[:])
	return mesh
}

@(private = "file")
placed :: proc(scale: f32, height: f32) -> Mat4 {
	m := scale_matrix(scale)
	m[1, 3] = height
	return m
}

// The mask map of a masked material cuts it for the camera and for rays: the
// alpha of its base color map, or a mask map of its own, read at the uv set
// the map names, with or without a program that shades it, while the program
// sets no alpha.
@(test)
material_mask_cuts_holes_for_the_camera_and_for_rays :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, material_settings(), programs = true, reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// The left half of the image is solid and the right half is a hole.
	SIZE :: 8
	image: [SIZE * SIZE * 4]u8
	for y in 0 ..< SIZE {
		for x in 0 ..< SIZE {
			at := (y * SIZE + x) * 4
			image[at], image[at + 1], image[at + 2] = 255, 255, 255
			image[at + 3] = 255 if x < SIZE / 2 else 0
		}
	}
	texture, added := texture_add(r, {pixels = image[:], width = SIZE, height = SIZE, srgb = true, alpha_coverage = 0.5, name = "half"})
	testing.expect(t, added, r.error)
	cutout := DEFAULT_MATERIAL
	cutout.base_color = {1, 0, 0}
	cutout.alpha_mode = .Mask
	cutout.textures[.Base_Color] = texture
	quad := ground_quad(r)
	// UV1 varies across the triangle while UV0 always selects the solid half.
	corners := [4]Vec3{{-0.5, 0, -0.5}, {0.5, 0, -0.5}, {0.5, 0, 0.5}, {-0.5, 0, 0.5}}
	vertices: [4]Mesh_Vertex
	for c, i in corners {vertices[i] = {position = c, normal = {0, 1, 0}, uv = {0.25, 0.25}, uv1 = {c.x + 0.5, c.z + 0.5}, color = {1, 1, 1}}}
	secondary, added_mesh := mesh_add(r, vertices[:], []u32{0, 2, 1, 0, 3, 2})
	testing.expect(t, added_mesh, r.error)
	// Its left half opaque, its right half masked by the half image.
	mixed := halves_quad(r, 2, 1)
	solid := DEFAULT_MATERIAL
	sun := Sun_Desc{direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = 1 * math.PI, enabled = true, indirect = 1, scattering = 1}
	instances := []Instance_Desc{
		{object_id = 1, mesh = quad, transform = scale_matrix(20), tint = {1, 1, 1}},
		{object_id = 2, mesh = quad, transform = placed(2, 1), material = 1, tint = {1, 1, 1}},
	}
	above := Camera{position = {0, 4, 0}, forward = {0, -4, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	// From the side: the solid half shades the floor and the hole lets the sun through.
	side := Camera{position = {0, 3, 6}, forward = {0, -3, -6}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	grid := program_find(r, "Grid", .Surface)
	if !testing.expect(t, grid != nil, "the tests have the Grid program") {return}
	// The Grid program sets no alpha: were its map not read, the default material would cover the hole.
	Mask_Case :: struct {name: string, own, programmed: bool, mesh: Mesh_Handle, uv_set: u32}
	mask_cases := [?]Mask_Case{{"base color UV0", false, false, quad, 0}, {"base color UV1", false, false, secondary, 1}, {"mask map and program UV0", true, true, quad, 0}, {"mask map and program UV1", true, true, secondary, 1}}
	for provider in ([]Trace_Mode{.Software, .Hardware}) {
		if !fixture_traces(r, provider) {continue}
		settings := r.settings; settings.trace_mode = provider
		testing.expect(t, renderer_apply_settings(r, settings), r.error)
		for c in mask_cases {
			masked := cutout
			masked.alpha_mode, masked.opacity = .Mask, 1
			masked.textures[.Base_Color], masked.textures[.Mask] = (0 if c.own else texture), (texture if c.own else 0)
			masked.maps.base_color.uv_set, masked.maps.mask.uv_set = c.uv_set, c.uv_set
			if c.programmed {masked.program_id, masked.custom_params = grid.id, program_defaults(grid)}
			materials_set(r, {masked})
			instances[1].mesh = c.mesh
			scene_given(r, instances, nil, sun, {})
			frames(t, &f, above, 2)
			testing.expectf(t, !near_bytes(read_albedo(t, &f, above, {-0.5, 1, 0}), {255, 255, 255, 0}, 3), "%v %s: the solid half is drawn", provider, c.name)
			testing.expectf(t, near_bytes(read_albedo(t, &f, above, {0.5, 1, 0}), {255, 255, 255, 0}, 3), "%v %s: the floor shows through the hole", provider, c.name)
			testing.expect(t, r.scene.instances[1].meta.w & INSTANCE_FLAG_ALPHA_TESTED != 0 && r.scene.instances[0].meta.w & INSTANCE_FLAG_ALPHA_TESTED == 0, "only the masked instance asks its material")
			shaded := screen_color(t, &f, side, {-0.5, 0, 0.8})
			lit := screen_color(t, &f, side, {0.5, 0, 0.8})
			testing.expectf(t, lit.g > shaded.g + 40, "%v %s: the ray shadow follows the cutout: %v vs %v", provider, c.name, lit, shaded)
		}
		cutout.alpha_mode, cutout.opacity = .Mask, 1
		cutout.textures[.Base_Color] = texture
		instances[1].mesh = quad
		// A masked material without a base map reads only its uniform opacity.
		cutout.textures[.Base_Color] = 0
		cutout.opacity = 1
		materials_set(r, {cutout})
		covered := screen_color(t, &f, side, {0.5, 0, 0.8})
		frames(t, &f, above, 2)
		testing.expectf(t, near_bytes(read_albedo(t, &f, above, {0.5, 1, 0}), {255, 0, 0, 0}, 3), "%v uniform mask covers the camera", provider)
		cutout.opacity = 0
		materials_set(r, {cutout})
		open := screen_color(t, &f, side, {0.5, 0, 0.8})
		frames(t, &f, above, 2)
		testing.expectf(t, near_bytes(read_albedo(t, &f, above, {0.5, 1, 0}), {255, 255, 255, 0}, 3), "%v uniform mask opens for the camera", provider)
		testing.expectf(t, open.g > covered.g + 40, "%v uniform mask opens for rays: %v vs %v", provider, open, covered)
		// A material that turns opaque fills its holes and stops asking.
		cutout.alpha_mode = .Opaque
		materials_set(r, {cutout})
		frames(t, &f, above, 2)
		testing.expectf(t, near_bytes(read_albedo(t, &f, above, {0.5, 1, 0}), {255, 0, 0, 0}, 3), "an opaque material has no holes: %v", read_albedo(t, &f, above, {0.5, 1, 0}))
		testing.expect(t, r.scene.instances[1].meta.w & INSTANCE_FLAG_ALPHA_TESTED == 0)
		// Of a mesh with an opaque slot and a masked one, the triangles of the masked slot
		// alone ask their material: the masked BLAS geometry of the mesh, which an instance
		// that tests other slots overrides.
		cutout.alpha_mode, cutout.opacity, cutout.maps.base_color.uv_set = .Mask, 1, 0
		cutout.textures[.Base_Color] = texture
		materials_set(r, {cutout, solid})
		Case :: struct {material: Material_Handle, tested, flags: u32}
		cases := [3]Case{{0, 0b10, rhi.TLAS_ALPHA_GEOMETRY}, {1, 0b11, rhi.TLAS_ALPHA_TESTED}, {2, 0, 0}}
		for c in cases {
			instances[1] = {object_id = 2, mesh = mixed, transform = placed(2, 1), material = c.material, tint = {1, 1, 1}}
			scene_given(r, instances, nil, sun, {})
			frames(t, &f, above, 2)
			testing.expectf(t, r.scene.instances[1].tested == c.tested, "%v material %d tests slots %b", provider, c.material, r.scene.instances[1].tested)
			testing.expectf(t, r.scene.hw_instances[1].mask_flags & (rhi.TLAS_ALPHA_TESTED | rhi.TLAS_ALPHA_GEOMETRY) == c.flags, "%v material %d: TLAS flags %x", provider, c.material, r.scene.hw_instances[1].mask_flags)
		}
		instances[1].material = 0
		scene_given(r, instances, nil, sun, {})
		m := r.scene.meshes[mixed]
		testing.expectf(t, m.tested == 0b10, "the mesh tests its masked slot: %b", m.tested)
		p := record_pooled(&r.scene, m)
		if provider == .Hardware {
			frames(t, &f, above, 1)
			ray := r.scene.meshes[mixed].rays[0]
			testing.expect_value(t, ray.table_opaque, 2)
			for primitive, k in r.scene.indices[ray.table_word:][:ray.table_count] {
				testing.expectf(t, (asset.cluster_slot(p.clusters[primitive >> PRIMITIVE_TRIANGLE_BITS]) == 1) == (u32(k) >= ray.table_opaque), "the opaque triangles lead the table: %d", k)
			}
		} else {
			for tri in r.scene.blas_triangles[m.rays[0].triangle_offset:][:m.rays[0].triangle_count] {
				testing.expect_value(t, tri.slot, asset.cluster_slot(p.clusters[tri.primitive >> PRIMITIVE_TRIANGLE_BITS]))
			}
		}
		opaque := screen_color(t, &f, side, {-0.5, 0, 0.8})
		within := screen_color(t, &f, side, {0.25, 0, 0.8})
		hole := screen_color(t, &f, side, {0.75, 0, 0.8})
		testing.expectf(t, hole.g > opaque.g + 40 && hole.g > within.g + 40, "%v the opaque half and the solid of the masked half cast, its hole does not: %v %v %v", provider, opaque, within, hole)
		instances[1] = {object_id = 2, mesh = quad, transform = placed(2, 1), material = 1, tint = {1, 1, 1}}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The maps of the shadows draw the clusters of an opaque slot of an instance
// with a masked one as they draw opaque instances, and those of the masked
// slot with the coverage of its mask map, also under a program that sets no
// alpha.
@(test)
material_mask_draws_only_masked_clusters_with_their_coverage_into_the_maps :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, material_settings(), programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	grid := program_find(r, "Grid", .Surface)
	if !testing.expect(t, grid != nil, "the tests have the Grid program") {return}
	// A clear mask map: were it not read, the opacity of the default material would cover it all.
	clear_texels: [4 * 4 * 4]u8
	clear, added := texture_add(r, {pixels = clear_texels[:], width = 4, height = 4, name = "clear"})
	testing.expect(t, added, r.error)
	cutout := DEFAULT_MATERIAL
	cutout.alpha_mode, cutout.opacity = .Mask, 0
	programmed := DEFAULT_MATERIAL
	programmed.alpha_mode, programmed.program_id, programmed.custom_params = .Mask, grid.id, program_defaults(grid)
	programmed.textures[.Mask] = clear
	materials_set(r, {cutout, DEFAULT_MATERIAL, programmed})
	quad := ground_quad(r)
	mixed := halves_quad(r, 2, 1)
	sun := Sun_Desc{direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = 1 * math.PI, enabled = true, indirect = 1, scattering = 1}
	side := Camera{position = {0, 3, 6}, forward = {0, -3, -6}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	s := &r.scene
	// Its masked slot shows the cutout, then the program with its mask map.
	for row in ([2]u32{1, 3}) {
		slots: [32]u32
		slots[1] = row + 1
		scene_given(r, {{object_id = 1, mesh = quad, transform = scale_matrix(20), tint = {1, 1, 1}}, {object_id = 2, mesh = mixed, transform = placed(2, 1), tint = {1, 1, 1}, slot_materials = slots}}, nil, sun, {})
		opaque, tested, masked_opaque, opaque_tested := 0, 0, 0, 0
		// It moves each frame: the last round of the maps culls it, as what moves.
		for k in 0 ..< 4 {
			moved := placed(2, 1)
			moved[0, 3] += 0.001 * f32(k % 2)
			testing.expect(t, scene_move(r, {1}, {moved}))
			frames(t, &f, side, 1)
			if k < 2 {continue}
			rhi.device_wait_idle(f.device)
			state: [1]Gpu_Cull_State
			if !testing.expect(t, rhi.buffer_read_slice(f.device, r.shadow_state, 0, state[:])) {return}
			count := min(state[0].listed[0], s.cull_capacity[.Shadow_Entries])
			if count == 0 {continue}
			entries := make([]Gpu_Visible_Cluster, count, context.temp_allocator)
			kept := make([][abi.RASTER_ENTRY_WORDS]u32, count, context.temp_allocator)
			if !testing.expect(t, rhi.buffer_read_slice(f.device, s.shadow_entries, 0, entries)) {return}
			if !testing.expect(t, rhi.buffer_read_slice(f.device, s.shadow_raster_entries, 0, kept)) {return}
			m := s.meshes[mixed]
			p := record_pooled(s, m)
			for entry, k in entries {
				if entry.instance != 1 {continue}
				masked := asset.cluster_slot(p.clusters[(entry.cluster_word - m.cluster_word) / CLUSTER_WORDS]) == 1
				if kept[k][abi.RASTER_ENTRY_BIN] & RASTER_BIN_TESTED == 0 {opaque += 1;masked_opaque += int(masked)} else {tested += 1;opaque_tested += int(!masked)}
			}
		}
		testing.expectf(t, opaque > 0 && tested > 0 && masked_opaque == 0 && opaque_tested == 0, "row %d: the opaque cluster in the opaque bin (%d, %d masked), the masked one in the tested bin (%d, %d opaque)", row, opaque, masked_opaque, tested, opaque_tested)
		shaded := screen_color(t, &f, side, {-0.5, 0, 0.8})
		lit := screen_color(t, &f, side, {0.5, 0, 0.8})
		testing.expectf(t, lit.g > shaded.g + 40, "row %d: the opaque half casts and the masked half covers nothing: %v vs %v", row, lit, shaded)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A program that sets alpha cuts its masked material by it, in the view and
// in the maps of the shadows alike, in a raster bin of its own: a mask map
// that covers nothing does not show, and what is opaque or cut by its mask
// map keeps its bins and its look.
@(test)
material_program_alpha_cuts_the_view_and_the_maps_in_a_bin_of_its_own :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, material_settings(), programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	cutout := program_find(r, "Cutout", .Surface)
	if !testing.expect(t, cutout != nil && cutout.coverage && .Mask in cutout.uses, "the tests have the Cutout program, compiled to cut") {return}
	grid := program_find(r, "Grid", .Surface)
	if !testing.expect(t, grid != nil && .Mask not_in grid.uses, "a program that sets no alpha has no stage to cut with") {return}
	clear_texels: [4 * 4 * 4]u8
	clear, added := texture_add(r, {pixels = clear_texels[:], width = 4, height = 4, name = "clear"})
	testing.expect(t, added, r.error)
	black := DEFAULT_MATERIAL
	black.base_color = 0
	masked := black
	masked.alpha_mode = .Mask
	cut := masked
	cut.program_id, cut.custom_params, cut.textures[.Mask] = cutout.id, program_defaults(cutout), clear
	testing.expect(t, program_parameter_set(&cut.custom_params, program_parameter(cutout, "edge"), {0.5, 0, 0, 0}))
	materials_set(r, {black, cut, masked, DEFAULT_MATERIAL})
	quad := ground_quad(r)
	mixed := halves_quad(r, 1, 2)
	sun := Sun_Desc{direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = 1 * math.PI, enabled = true, indirect = 1, scattering = 1}
	side := Camera{position = {0, 3, 6}, forward = {0, -3, -6}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	above := Camera{position = {0, 4, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	apart := placed(1, 1)
	apart[0, 3] = -2
	scene_given(r, {
		{object_id = 1, mesh = quad, transform = scale_matrix(20), material = 4, tint = {1, 1, 1}},
		{object_id = 2, mesh = mixed, transform = placed(2, 1), tint = {1, 1, 1}},
		{object_id = 3, mesh = quad, transform = apart, material = 3, tint = {1, 1, 1}},
	}, nil, sun, {})
	dark, lit := f32(40), f32(120)
	for clip in ([2]bool{false, true}) {
		above := above
		// It leaves out what is below the ground alone.
		if clip {above.clip_plane = {0, 1, 0, 1}}
		opaque, within := screen_color(t, &f, above, {-0.5, 1, 0}), screen_color(t, &f, above, {0.3, 1, 0})
		hole, static := screen_color(t, &f, above, {0.8, 1, 0}), screen_color(t, &f, above, {-2, 1, 0})
		testing.expectf(t, opaque.g < dark && within.g < dark && static.g < dark, "clip %v: the opaque half, what the program keeps and the masked card show: %v %v %v", clip, opaque, within, static)
		testing.expectf(t, hole.g > lit, "clip %v: the view sees the ground through what the program cuts: %v", clip, hole)
	}
	opaque, within := screen_color(t, &f, side, {-0.5, 0, 0.8}), screen_color(t, &f, side, {0.25, 0, 0.8})
	hole, static := screen_color(t, &f, side, {0.75, 0, 0.8}), screen_color(t, &f, side, {-2, 0, 0.3})
	testing.expectf(t, hole.g > opaque.g + 40 && hole.g > within.g + 40 && hole.g > static.g + 40, "the hole of the program casts no shadow and the rest does: %v against %v %v %v", hole, opaque, within, static)
	// Of the last frame: each cluster in the bin of what cuts it.
	states: [2][1]Gpu_Cull_State
	for buffer, i in ([2]rhi.Buffer{r.scene.cull_state_buffer, r.shadow_state}) {
		if !testing.expect(t, rhi.buffer_read_slice(f.device, buffer, 0, states[i][:])) {return}
	}
	view, maps := &states[0][0], &states[1][0]
	want: [RASTER_BINS]u32
	want[0], want[RASTER_BIN_TESTED], want[abi.RASTER_ROW_BINS] = 2, 1, 1
	testing.expect_value(t, view.bin_counts[0] + view.bin_counts[1], want)
	for bin in 0 ..< RASTER_BINS {
		testing.expectf(t, (view.draws[0][bin].index_count + view.draws[1][bin].index_count > 0) == (want[bin] > 0), "the view draws the bin %d that holds clusters: %v", bin, want)
		drawn := bin == RASTER_BIN_TWO_SIDED || bin == RASTER_BIN_TWO_SIDED | RASTER_BIN_TESTED || bin == abi.RASTER_ROW_BINS
		testing.expectf(t, (maps.draws[0][bin].index_count > 0) == drawn, "the maps draw the bin %d of what they hold: %v", bin, maps.draws[0][bin])
	}
	testing.expect_value(t, r.program_problem, "")
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_selection_mask_respects_surface_alpha :: proc(t:^testing.T) {
    f:Fixture
    settings:=material_settings();settings.gi_enabled=false
    if !fixture_init(t,&f,96,64,settings) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    image:[8*8*4]u8
    for y in 0..<8 {for x in 0..<8 {
        at:=(y*8+x)*4
        image[at]=255;image[at+1]=255;image[at+2]=255;image[at+3]=255 if x<4 else 0
    }}
    texture,added:=texture_add(r,{pixels=image[:],width=8,height=8,srgb=true,alpha_coverage=0.5,name="selection cutout"})
    testing.expect(t,added,r.error)
    cutout:=DEFAULT_MATERIAL;cutout.base_color={0.1,0.1,0.1};cutout.alpha_mode=.Mask;cutout.textures[.Base_Color]=texture
    materials_set(r,{cutout})
    mesh:=ground_quad(r)
    scene_given(r,{{object_id=1,mesh=mesh,transform=Mat4(1),material=1,tint={1,1,1},highlight=1}},nil,{},{background={0,0,0},use_background=true})
    testing.expect(t,renderer_set_highlight_style(r,{colors={0={0,1,0,1}},fill={0=1},width=2}))
    camera:=Camera{position={0,4,0},forward={0,-4,0},up={0,0,-1},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE}
    // Probe inside each texture half, away from the quad silhouette where
    // bilinear Retina reconstruction intentionally softens partial coverage.
    solid:=screen_color(t,&f,camera,{-0.25,0,0});hole:=screen_color(t,&f,camera,{0.25,0,0})
    testing.expectf(t,solid.g>200 && hole.g<20,"Selection follows the visible cutout: solid%v hole%v",solid,hole)
    reference_mask:[96*64*2]f32
    testing.expect(t,golden_read_texture(f.device,r.targets.highlight,mem.slice_data_cast([]u8,reference_mask[:])))
    // Preserve the same 96x64 logical-point mask while TAA reconstructs a
    // Retina drawable from both internal resolutions. Compare mask coverage,
    // independently of the scene lighting/history beneath the editor coat.
    renderer_resize(r,192,128,2,2)
    for lines in ([]u32{32,64}) {
        settings.resolution=lines;settings.taa=true
        testing.expect(t,renderer_apply_settings(r,settings),r.error)
        solid_scaled:=screen_color(t,&f,camera,{-0.25,0,0})
        hole_scaled:=screen_color(t,&f,camera,{0.25,0,0})
        testing.expectf(t,solid_scaled.g>200 && hole_scaled.g<20,"Cutout remains covered/open under TAA and %v lines: solid%v hole%v",lines,solid_scaled,hole_scaled)
        testing.expect_value(t,r.targets.highlight_width,u32(96))
        testing.expect_value(t,r.targets.highlight_height,u32(64))
        mask:[96*64*2]f32
        testing.expect(t,golden_read_texture(f.device,r.targets.highlight,mem.slice_data_cast([]u8,mask[:])))
        changed:=0
        for pixel in 0..<96*64 {if mask[pixel*2]!=reference_mask[pixel*2] {changed+=1}}
        testing.expectf(t,changed==0,"Logical-point alpha coverage is identical across Retina/TAA/downscale: %d changed texels at %v lines",changed,lines)
    }
    cutout.alpha_mode=.Opaque;materials_set(r,{cutout})
    filled:=screen_color(t,&f,camera,{0.25,0,0})
    testing.expect(t,filled.g>200,"Opaque surfaces ignore texture alpha")
    cutout.alpha_mode=.Blend;cutout.opacity=0;materials_set(r,{cutout})
    empty:=screen_color(t,&f,camera,{-0.25,0,0})
    testing.expect(t,empty.g<20,"Fully transparent surfaces add no selection silhouette")
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

@(test)
material_mask_keeps_its_coverage_far_away :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// Leaves: the alpha of every texel is random, and 40% of them reach the
	// cutoff. Averages of a few texels gather around one half, below it.
	SIZE :: 64
	image := make([]u8, SIZE * SIZE * 4)
	defer delete(image)
	for y in 0 ..< SIZE {
		for x in 0 ..< SIZE {
			at := (y * SIZE + x) * 4
			image[at], image[at + 1], image[at + 2] = 255, 255, 255
			h := u32(x) * 374761393 + u32(y) * 668265263
			h = (h ~ (h >> 13)) * 1274126177
			image[at + 3] = u8(h >> 24)
		}
	}
	plain, ok1 := texture_add(r, {pixels = image, width = SIZE, height = SIZE, srgb = true, name = "fence"})
	kept, ok2 := texture_add(r, {pixels = image, width = SIZE, height = SIZE, srgb = true, alpha_coverage = 0.6, name = "fence with coverage"})
	testing.expect(t, ok1 && ok2, r.error)
	fence := DEFAULT_MATERIAL
	fence.base_color = {1, 0, 0}
	fence.alpha_mode = .Mask
	fence.alpha_cutoff = 0.6
	fence.textures[.Base_Color] = plain
	with_coverage := fence
	with_coverage.textures[.Base_Color] = kept
	materials_set(r, {fence, with_coverage})
	quad := ground_quad(r)
	far := Camera{position = {0, 6, 0}, forward = {0, -6, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	covered :: proc(t: ^testing.T, f: ^Fixture, quad: Mesh_Handle, camera: Camera, material: Material_Handle) -> int {
		r := f.renderer
		instances := []Instance_Desc{
			{object_id = 1, mesh = quad, transform = scale_matrix(20), tint = {1, 1, 1}},
			{object_id = 2, mesh = quad, transform = placed(2, 1), material = material, tint = {1, 1, 1}},
		}
		scene_given(r, instances, nil, {}, {})
		frames(t, f, camera, 2, .Albedo)
		rhi.device_wait_idle(f.device)
		pixels := make([]u8, int(r.targets.width * r.targets.height) * 4, context.temp_allocator)
		albedo_drawn(t, f.device, r, pixels)
		red := 0
		for i := 0; i < len(pixels); i += 4 {if pixels[i] > 200 && pixels[i + 1] < 60 {red += 1}}
		return red
	}
	// The quad is about 22 pixels across, so each pixel reads a level of a few texels.
	without := covered(t, &f, quad, far, 1)
	with := covered(t, &f, quad, far, 2)
	testing.expectf(t, without < 60, "averaged leaves fall below their cutoff and thin out: %d of 484 pixels", without)
	testing.expectf(t, with > 2 * without && with > 110 && with < 300, "with their coverage kept about 40%% of them stay: %d of 484 pixels", with)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_blend_shows_the_scene_through_and_casts_no_shadow :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, material_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	red, blue := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	red.base_color = {1, 0, 0}
	red.opacity = 0.6
	red.alpha_mode = .Blend
	blue.base_color = {0, 0, 1}
	blue.opacity = 0.6
	blue.alpha_mode = .Blend
	materials_set(r, {red, blue})
	quad := ground_quad(r)
	sun := Sun_Desc{direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = 1 * math.PI, enabled = true, indirect = 1, scattering = 1}
	floor := Instance_Desc{object_id = 1, mesh = quad, transform = scale_matrix(20), tint = {1, 1, 1}}
	glass := Instance_Desc{object_id = 2, mesh = quad, transform = placed(2, 1), material = 1, tint = {1, 1, 1}}
	scene_given(r, {floor, glass}, nil, sun, {})
	above := Camera{position = {0, 5, 0}, forward = {0, -5, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	through := screen_color(t, &f, above, {0, 1, 0})
	testing.expectf(t, through.r > through.g + 30 && through.g > 40, "the floor shows through the red sheet: %v", through)
	testing.expectf(t, near_bytes(read_albedo(t, &f, above, {0, 1, 0}), {255, 255, 255, 0}, 3), "the opaque surface remains behind the blend: %v", read_albedo(t, &f, above, {0, 1, 0}))
	testing.expect_value(t, len(r.scene.translucent), 1)
	side := Camera{position = {0, 3, 6}, forward = {0, -3, -6}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	under := screen_color(t, &f, side, {0, 0, 0.8})
	open := screen_color(t, &f, side, {3, 0, 0.8})
	testing.expectf(t, abs(under.g - open.g) < 15, "the sheet casts no shadow: %v under it, %v beside it", under, open)

	// Two sheets are drawn back to front whatever the order they were given in.
	lower := Instance_Desc{object_id = 3, mesh = quad, transform = placed(2, 0.5), material = 2, tint = {1, 1, 1}}
	scene_given(r, {floor, glass, lower}, nil, sun, {})
	first := screen_color(t, &f, above, {0, 1, 0})
	scene_given(r, {floor, lower, glass}, nil, sun, {})
	second := screen_color(t, &f, above, {0, 1, 0})
	testing.expectf(t, first.r > first.b + 30, "the red sheet, nearer the camera, is drawn over the blue one: %v", first)
	testing.expectf(t, abs(first.r - second.r) < 4 && abs(first.b - second.b) < 4, "the order of the instances does not matter: %v and %v", first, second)
	// Seen from below, sheets that show both of their sides.
	from_below := Camera{position = {0, -5, 0}, forward = {0, 5, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	sun.direction = {0, -1, 0}
	red.two_sided, blue.two_sided = true, true
	materials_set(r, {red, blue})
	scene_given(r, {glass, lower}, nil, sun, {})
	below := screen_color(t, &f, from_below, {0, 0.5, 0})
	testing.expectf(t, below.b > below.r + 30, "from the other side the blue sheet is the near one: %v", below)

	// Opaque again: it is back in the opaque surface and off the list.
	red.alpha_mode = .Opaque
	blue.alpha_mode = .Opaque
	materials_set(r, {red, blue})
	frames(t, &f, from_below, 2)
	testing.expect_value(t, len(r.scene.translucent), 0)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// An additive surface adds its emission to the scene behind it by its
// opacity and hides none of it: the lights of the scene do not light it, so
// one without emission adds nothing. It is out of the opaque surface and casts no
// shadow, lets no light through as glass and marks its coverage for TAA.
@(test)
material_additive_adds_light_and_hides_nothing :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, material_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	glow := DEFAULT_MATERIAL
	glow.base_color, glow.opacity, glow.unlit = {0, 0, 0}, 0.5, true
	glow.emission, glow.emission_mode = {0, 0.4, 0}, .Relative
	lit := DEFAULT_MATERIAL
	lit.base_color, lit.opacity, lit.roughness = {0.6, 0, 0}, 1, 1
	materials_set(r, {glow, lit})
	quad := ground_quad(r)
	sun := Sun_Desc{direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = 0.3 * math.PI, enabled = true, indirect = 1, scattering = 1}
	floor := Instance_Desc{object_id = 1, mesh = quad, transform = scale_matrix(20), tint = {1, 1, 1}}
	sheet := Instance_Desc{object_id = 2, mesh = quad, transform = placed(2, 1), material = 1, tint = {1, 1, 1}}
	above := Camera{position = {0, 5, 0}, forward = {0, -5, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	reactive := proc(t: ^testing.T, f: ^Fixture, camera: Camera, world: Vec3) -> int {
		r := f.renderer
		rhi.device_wait_idle(f.device)
		pixels := make([]u8, int(r.targets.width * r.targets.height), context.temp_allocator)
		testing.expect(t, golden_read_texture(f.device, r.targets.reactive, pixels), rhi.device_error(f.device))
		p := target_pixel(r, camera, world)
		return int(pixels[p.y * int(r.targets.width) + p.x])
	}
	scene_given(r, {floor}, nil, sun, {})
	bare := screen_color(t, &f, above, {0, 1, 0})
	testing.expectf(t, bare.r > 40 && bare.r < 200, "the floor is lit below white: %v", bare)

	Case :: struct {mode: asset.Alpha_Mode, row: Material_Handle, adds: [3]bool}
	cases := [?]Case{{.Additive, 1, {false, true, false}}, {.Additive, 2, {false, false, false}}, {.Blend, 1, {false, true, false}}}
	for c in cases {
		glow.alpha_mode, lit.alpha_mode = c.mode, c.mode
		materials_set(r, {glow, lit})
		sheet.material = c.row
		scene_given(r, {floor, sheet}, nil, sun, {})
		shown := screen_color(t, &f, above, {0, 1, 0})
		testing.expect_value(t, len(r.scene.translucent), 1)
		mark := reactive(t, &f, above, {0, 1, 0})
		testing.expectf(t, near_bytes(read_albedo(t, &f, above, {0, 1, 0}), {255, 255, 255, 0}, 3), "%v %d: the sheet leaves the opaque surface visible", c.mode, c.row)
		if c.mode == .Blend {
			testing.expectf(t, shown.r < bare.r - 20 && shown.g > bare.g, "a blend covers the floor by its opacity: %v over %v", shown, bare)
			testing.expectf(t, mark == 0, "a blend leaves the reactive target as it is: %d", mark)
			continue
		}
		for added, i in c.adds {
			if added {
				testing.expectf(t, shown[i] > bare[i] + 10, "%v %d: channel %d adds its light: %v over %v", c.mode, c.row, i, shown, bare)
			} else {
				testing.expectf(t, abs(shown[i] - bare[i]) <= 2, "%v %d: channel %d of the floor stays as it was: %v over %v", c.mode, c.row, i, shown, bare)
			}
		}
		testing.expectf(t, mark > 100, "%v %d: the sheet marks its coverage for TAA: %d", c.mode, c.row, mark)
	}

	// It casts no shadow, and a transmission does not make glass of it.
	glow.alpha_mode, glow.opacity, glow.transmission = .Additive, 1, 1
	materials_set(r, {glow, lit})
	sheet.material = 1
	scene_given(r, {floor, sheet}, nil, sun, {})
	side := Camera{position = {0, 3, 6}, forward = {0, -3, -6}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	under := screen_color(t, &f, side, {0, 0, 0.8})
	open := screen_color(t, &f, side, {3, 0, 0.8})
	testing.expectf(t, abs(under.r - open.r) < 4 && abs(under.b - open.b) < 4, "the sheet casts no shadow: %v under it, %v beside it", under, open)
	testing.expect(t, len(r.scene.translucent) == 1 && r.scene.translucent[0].forward && !r.scene.translucent[0].glass, "an additive surface is never glass")
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Read linear light before translucency and tone mapping; the camera can look
// through the filter without confusing its visible color with its shadow.
@(private="file")
read_light :: proc(t:^testing.T,f:^Fixture,camera:Camera,world:Vec3,target:rhi.Texture)->Vec3 {
    rhi.device_wait_idle(f.device)
    r:=f.renderer
    pixels:=make([]f16,int(r.targets.width*r.targets.height)*4,context.temp_allocator)
    testing.expect(t,golden_read_texture(f.device,target,mem.slice_data_cast([]u8,pixels)))
    p:=target_pixel(r,camera,world);i:=(p.y*int(r.targets.width)+p.x)*4
    return {f32(pixels[i]),f32(pixels[i+1]),f32(pixels[i+2])}
}

// Glass between a point and a light neither darkens nor colors its light: a
// shadow ray goes through it as if it were not there, with every light traced
// by rays (the reference) and in the direct light of the view, where a light
// without a map traces its samples; a solid beyond the glass still stops it.
@(test)
material_glass_casts_no_shadow_in_rays :: proc(t:^testing.T) {
    f:Fixture
    if !fixture_init(t,&f,64,64,material_settings(), reference = {.Lights}) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    fixture_reads(r, {.Direct})
    glass:=DEFAULT_MATERIAL;glass.alpha_mode=.Blend;glass.base_color={1,0,0};glass.opacity=0.9
    materials_set(r,{glass})
    quad:=ground_quad(r)
    floor:=Instance_Desc{object_id=1,mesh=quad,transform=scale_matrix(20),tint={1,1,1}}
    pane:=Instance_Desc{object_id=2,mesh=quad,transform=placed(2,1),material=1,tint={1,1,1}}
    opaque:=Instance_Desc{object_id=3,mesh=quad,transform=placed(2,2),tint={1,1,1}}
    camera:=OVERHEAD;camera.position.y=5
    sun:=Sun_Desc{direction={0,1,0},color={1,1,1},illuminance=1 * math.PI,enabled=true,indirect=1,scattering=1}
    spot:=Light_Desc{position={0,4,0},color={1,1,1},intensity=16 * math.PI,range=10,direction={0,-1,0},cone=0.7,inner=0.8,indirect=1,scattering=1}
    for provider in ([]Trace_Mode{.Software,.Hardware}) {
        if !fixture_traces(r,provider) {continue}
        for reference in ([2]bool{true,false}) {
            f.reference=Reference_Set{.Lights} if reference else {}
            // The sun, the spot, and the spot by the shadow ray of a sampled light.
            for source in 0..<3 {
                settings:=r.settings;settings.trace_mode=provider;settings.light_budget=0 if source==2 else 8
                testing.expect(t,renderer_apply_settings(r,settings))
                lights:=nil if source==0 else ([]Light_Desc{spot})
                light:=sun if source==0 else Sun_Desc{}
                scene_given(r,{floor},lights,light,{})
                frames(t, &f,camera,4)
                open:=read_light(t,&f,camera,{-0.4,0,-0.4},r.targets.direct)
                scene_given(r,{floor,pane},lights,light,{})
                frames(t, &f,camera,4)
                under:=read_light(t,&f,camera,{-0.4,0,-0.4},r.targets.direct)
                testing.expectf(t,open.r>0.05 && abs(under.r-open.r)<0.02*open.r && abs(under.g-open.g)<0.02*open.g && abs(under.b-open.b)<0.02*open.b,"%v, reference %v, source %d: the glass leaves the light as it is: %v under it, %v without it",provider,reference,source,under,open)
            }
        }
        f.reference={.Lights}
        // A blocker behind the glass still stops the light: a ray does not end
        // at the glass, nor does the glass hide what is beyond it.
        settings:=r.settings;settings.trace_mode=provider;settings.light_budget=8
        testing.expect(t,renderer_apply_settings(r,settings))
        side:=Camera{position={0,3,6},forward={0,-3,-6},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE}
        scene_given(r,{floor,pane,opaque},nil,sun,{})
        frames(t, &f,side,2)
        blocked:=read_light(t,&f,side,{-0.4,0,-0.4},r.targets.direct)
        testing.expectf(t,blocked.r+blocked.g+blocked.b<0.01,"%v: what is solid behind the glass blocks: %v",provider,blocked)
    }
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

@(test)
uniform_instance_color_overrides_vertex_colors_in_raster :: proc(t:^testing.T) {
    f:Fixture
    if !fixture_init(t,&f,64,64,material_settings()) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    vertices:=[4]Mesh_Vertex{
        {position={-0.5,0,-0.5},normal={0,1,0},color={1,0,0}},
        {position={0.5,0,-0.5},normal={0,1,0},color={1,0,0}},
        {position={0.5,0,0.5},normal={0,1,0},color={1,0,0}},
        {position={-0.5,0,0.5},normal={0,1,0},color={1,0,0}},
    }
    mesh,ok:=mesh_add(r,vertices[:],[]u32{0,2,1,0,3,2})
    testing.expect(t,ok);if !ok {return}
    source:=Instance_Desc{object_id=11,mesh=mesh,transform=Mat4(1),tint={1,1,1}}
    scene_given(r,{source},nil,{}, {})
    frames(t, &f,OVERHEAD,2)
    testing.expect(t,near_bytes(read_albedo(t,&f,OVERHEAD,{}),{255,0,0,0},2),"The source retains its authored vertex color")
    source.uniform_color=true
    scene_given(r,{source},nil,{}, {})
    frames(t, &f,OVERHEAD,2)
    testing.expect(t,near_bytes(read_albedo(t,&f,OVERHEAD,{}),{255,255,255,0},2),"Uniform white overrides red mesh vertices")
    source.tint={0,1,0}
    scene_given(r,{source},nil,{}, {})
    frames(t, &f,OVERHEAD,2)
    testing.expect(t,near_bytes(read_albedo(t,&f,OVERHEAD,{}),{0,255,0,0},2),"Uniform appearance keeps the instance tint")

    glass:=DEFAULT_MATERIAL;glass.alpha_mode=.Blend;glass.opacity=0.5
    materials_set(r,{glass})
    floor:=Instance_Desc{object_id=12,mesh=ground_quad(r),transform=scale_matrix(20),tint={1,1,1}}
    source.transform=placed(2,1);source.material=1;source.tint={1,1,1}
    camera:=OVERHEAD;camera.position.y=5
    sun:=Sun_Desc{direction={0,1,0},color={1,1,1},illuminance=1 * math.PI,enabled=true,indirect=1,scattering=1}
    scene_given(r,{floor,source},nil,sun,{})
    frames(t, &f,camera,2)
    visible:=screen_color(t,&f,camera,{0,1,0})
    testing.expectf(t,abs(visible.r-visible.g)<2 && abs(visible.r-visible.b)<2,"Blended raster uses the same uniform white appearance: %v",visible)
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

// Every level of a square BC1 texture of one color, the way a cooked
// texture arrives: 200,100,50 in 5:6:5 on both endpoints.
@(private = "file")
flat_blocks :: proc(size: int) -> (data: Texture_Data) {
	data.format, data.width, data.height = .BC1_Srgb, size, size
	for side := size; ; side = max(side / 2, 1) {
		blocks := (side + 3) / 4
		level := make([]u8, blocks * blocks * 8)
		for i := 0; i < len(level); i += 8 {level[i], level[i + 1], level[i + 2], level[i + 3] = 0x26, 0xc3, 0x26, 0xc3}
		append(&data.levels, level)
		if side == 1 {break}
	}
	return
}

@(test)
block_textures_and_the_pool_bound_memory :: proc(t: ^testing.T) {
	f: Fixture
	settings := material_settings()
	settings.texture_pool_megabytes = 1
	if !fixture_init(t, &f, 64, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	if !rhi.device_info(f.device).features.texture_bc {return}
	testing.expect(t, texture_limits(r).blocks, "the device samples blocks and the setting is on")
	SIZE :: 256
	data := flat_blocks(SIZE)
	defer texture_data_destroy(&data)
	texture, added := texture_add_data(r, data, "compressed")
	testing.expect(t, added, r.error)
	testing.expect_value(t, rhi.texture_desc(f.device, r.textures.textures[0]).format, rhi.Format.BC1_Srgb)
	// An eighth of the 349,524 bytes the levels take as RGBA8, plus the
	// blocks the levels smaller than four texels still fill.
	testing.expect_value(t, r.textures.bytes, u64(43704))
	material := DEFAULT_MATERIAL
	material.textures[.Base_Color] = texture
	materials_set(r, {material})
	quad := ground_quad(r, 1)
	scene_given(r, {{object_id = 1, mesh = quad, transform = Mat4(1), tint = {1, 1, 1}}}, nil, {}, {})
	frames(t, &f, OVERHEAD, 2)
	// What is drawn is the color of the blocks: 24, 25 and 6 widened to 8 bits.
	for point in ([]Vec3{{-0.2, 0, -0.05}, {0.3, 0, 0.45}}) {
		shown := read_albedo(t, &f, OVERHEAD, point)
		testing.expectf(t, abs(shown.r - 198) <= 2 && abs(shown.g - 101) <= 2 && abs(shown.b - 49) <= 2, "at %v the compressed texture shows %v", point, shown)
	}

	// A megabyte of pool: each texture loads with the levels that still fit.
	big := flat_blocks(1024)
	defer texture_data_destroy(&big)
	widths := [3]u32{1024, 512, 256}
	for i in 0 ..< 3 {
		_, ok := texture_add_data(r, big, "big")
		testing.expect(t, ok, r.error)
		desc := rhi.texture_desc(f.device, r.textures.textures[i + 1])
		testing.expectf(t, desc.width == widths[i], "texture %d of the pool is %d wide", i, desc.width)
	}
	testing.expect(t, r.textures.bytes <= 1024 * 1024 + 4096 && r.textures.reduced == 2, "the pool holds what the setting allows")
	// An image made while running is never compressed here.
	image: [8 * 8 * 4]u8
	_, ok := texture_add(r, {pixels = image[:], width = 8, height = 8, srgb = true, name = "plain"})
	testing.expect(t, ok, r.error)
	testing.expect_value(t, rhi.texture_desc(f.device, r.textures.textures[4]).format, rhi.Format.RGBA8_Srgb)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_slots_instance_palette_preserves_triangle_partition_and_geometry :: proc(t:^testing.T) {
    f:Fixture
    if !fixture_init(t,&f,128,128,material_settings(), reference = {.Lights}) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    red,green,blue:=DEFAULT_MATERIAL,DEFAULT_MATERIAL,DEFAULT_MATERIAL
    red.base_color={1,0,0};green.base_color={0,1,0};blue.base_color={0,0,1}
    materials_set(r,{red,green,blue})
    points:=[6]Vec3{{-.5,0,-.5},{.5,0,.5},{.5,0,-.5},{-.5,0,-.5},{-.5,0,.5},{.5,0,.5}}
    vertices:[6]Mesh_Vertex
    for p,i in points {vertices[i]={position=p,normal={0,1,0},color={1,1,1},material=Material_Handle(1 if i<3 else 2),slot=u32(1 if i<3 else 2)}}
    indices:=[6]u32{0,1,2,3,4,5}
    mesh,ok:=mesh_add(r,vertices[:],indices[:]);testing.expect(t,ok)
    desc:=Instance_Desc{object_id=1,mesh=mesh,transform=Mat4(1),tint={1,1,1}}
    desc.slot_materials[1]=4 // row 3, blue; source slot 1 stays red
    scene_given(r,{desc},nil,{},{})
    testing.expect(t,fixture_frame(&f, {camera = OVERHEAD}),r.error)
    a:=read_albedo(t,&f,OVERHEAD,{.25,0,-.25})
    b:=read_albedo(t,&f,OVERHEAD,{-.25,0,.25})
    testing.expect(t,a[0]>230 && a[1]<10 && a[2]<10,"Unassigned triangles retain source material")
    testing.expect(t,b[2]>230 && b[0]<10 && b[1]<10,"Only triangles belonging to the assigned source slot change")
    geometry_vertices,geometry_meshes:=len(r.scene.vertices),len(r.scene.meshes)
    desc.slot_materials={};desc.material=3
    scene_given(r,{desc},nil,{},{})
    testing.expect(t,fixture_frame(&f, {camera = OVERHEAD}),r.error)
    a=read_albedo(t,&f,OVERHEAD,{.25,0,-.25});b=read_albedo(t,&f,OVERHEAD,{-.25,0,.25})
    testing.expect(t,a[2]>230 && b[2]>230,"A global assignment preserves the previous whole mesh behavior")
    testing.expect(t,len(r.scene.vertices)==geometry_vertices && len(r.scene.meshes)==geometry_meshes,"Palette changes reuse the registered geometry and BLAS")
    // A mesh of twelve slots, a triangle each, red: the instance shows blue in its last slot alone, and a tint over all.
    SLOTS :: 12
    W :: f32(0.08)
    strip:[SLOTS*3]Mesh_Vertex
    strip_indices:[SLOTS*3]u32
    for k in 0..<SLOTS {
        x:=f32(k)*W-0.48
        for p,c in ([3]Vec3{{x,0,0},{x+W,0,W},{x+W,0,0}}) {
            strip[k*3+c]={position=p,normal={0,1,0},color={1,1,1},material=1,slot=u32(k+1)}
            strip_indices[k*3+c]=u32(k*3+c)
        }
    }
    many,made:=mesh_add(r,strip[:],strip_indices[:]);testing.expect(t,made,r.error)
    wide:=Instance_Desc{object_id=2,mesh=many,transform=Mat4(1),tint={1,1,1}}
    wide.slot_materials[SLOTS-1]=4
    scene_given(r,{wide},nil,{},{})
    testing.expect(t,fixture_frame(&f, {camera = OVERHEAD}),r.error)
    at :: proc(k:int) -> Vec3 {return {f32(k)*W-0.48+W*2/3,0,W/3}}
    a=read_albedo(t,&f,OVERHEAD,at(SLOTS-2));b=read_albedo(t,&f,OVERHEAD,at(SLOTS-1))
    testing.expectf(t,a[0]>230 && a[2]<10 && b[2]>230 && b[0]<10,"The twelfth slot alone shows the row its instance gives it: %v, %v",a,b)
    wide.tint={0.5,0.5,0.5}
    scene_given(r,{wide},nil,{},{})
    testing.expect(t,fixture_frame(&f, {camera = OVERHEAD}),r.error)
    a=read_albedo(t,&f,OVERHEAD,at(0));b=read_albedo(t,&f,OVERHEAD,at(SLOTS-1))
    testing.expectf(t,a[0]>150 && a[0]<220 && a[2]<10 && b[2]>150 && b[2]<220 && b[0]<10,"Its tint, in the pool with its slots, multiplies both: %v, %v",a,b)
    // Two instance rows after the slot palette. The resolve needs their different
    // offsets even though every cluster has the same program depth.
    rough,smooth:=red,blue
    rough.roughness=0.7
    smooth.roughness=0.25
    instance_material_values_hold(r,&wide.material_values,1,red,rough)
    instance_material_values_hold(r,&wide.material_values,3,blue,smooth)
    scene_given(r,{wide},nil,{},{})
    testing.expect(t,fixture_frame(&f, {camera = OVERHEAD}),r.error)
    for k in ([2]int{0,SLOTS-1}) {
        got:=read_normal(t,&f,OVERHEAD,at(k)).w
        want:=rough.roughness if k==0 else smooth.roughness
        testing.expectf(t,abs(got-want)<0.01,"slot %d: roughness %v, want %v",k,got,want)
    }
    rhi.device_wait_idle(f.device)
    state:[1]Gpu_Cull_State
    if !testing.expect(t,rhi.buffer_read_slice(f.device,r.scene.cull_state_buffer,0,state[:])) {return}
    count:=min(state[0].listed[0]+state[0].listed[1],r.scene.cull_capacity[.Visible])
    entries:=make([]Gpu_Visible_Cluster,count,context.temp_allocator)
    if !testing.expect(t,count>0 && rhi.buffer_read_slice(f.device,r.scene.visible_buffer,0,entries)) {return}
    for entry in entries {
        offset:=u32(INSTANCE_VALUES_HEADER+SLOTS)+u32(entry.material==3)*INSTANCE_ROW_WORDS
        testing.expect_value(t,entry.program>>18,offset)
        testing.expect_value(t,entry.program&0xffff,u32(0))
    }
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

// This checks map binding interpretation on the GPU, rather than only the JSON catalog.
@(test)
material_independent_uv1_bindings_rotation_and_specular_reach_the_surface :: proc(t:^testing.T) {
    f:Fixture
    if !fixture_init(t,&f,64,64,material_settings(), reference = {.Lights}) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    SIZE :: 32
    pixels:[SIZE*SIZE*4]u8
    for y in 0..<SIZE do for x in 0..<SIZE {
        at:=(y*SIZE+x)*4
        pixels[at]=255 if x<SIZE/2 else 0
        pixels[at+2]=0 if x<SIZE/2 else 255
        pixels[at+3]=255
    }
    texture,added:=texture_add(r,{pixels=pixels[:],width=SIZE,height=SIZE,srgb=true,name="per-map halves"})
    testing.expect(t,added,r.error)
    material:=DEFAULT_MATERIAL
    material.textures[.Base_Color]=texture
    material.textures[.Emission]=texture
    material.emission={1,1,1}
    material.maps.base_color.uv_set=1
    material.specular_factor=0.5
    material.specular_color={0.5,1,0.25}
    materials_set(r,{material})
    corners:=[4]Vec3{{-0.5,0,-0.5},{0.5,0,-0.5},{0.5,0,0.5},{-0.5,0,0.5}}
    vertices:[4]Mesh_Vertex
    for p,i in corners {vertices[i]={position=p,normal={0,1,0},uv={0.25,0.5},uv1={p.x+0.5,p.z+0.5},color={1,1,1},material=1}}
    mesh,ok:=mesh_add(r,vertices[:],[]u32{0,2,1,0,3,2})
    testing.expect(t,ok,r.error)
    scene_given(r,{{object_id=1,mesh=mesh,transform=Mat4(1),tint={1,1,1}}},nil,{},{})
    frames(t, &f,OVERHEAD,2)
    at:=Vec3{0.25,0,-0.25}
    testing.expectf(t,near_bytes(read_albedo(t,&f,OVERHEAD,at),{0,0,255,0},4),"Base color selects UV1: %v",read_albedo(t,&f,OVERHEAD,at))
    read_emission :: proc(t:^testing.T,f:^Fixture,world:Vec3)->Vec3 {
        return debug_pixel(t,f,OVERHEAD,world,.Emission).xyz
    }
    emission:=read_emission(t,&f,at)
    testing.expectf(t,emission.x>0.95 && emission.z<0.01,"Emission uses its independent UV0, not the base color map's UV1: %v",emission)
    specular:=debug_pixel(t,&f,OVERHEAD,at,.Specular)
    testing.expectf(t,abs(specular.x-0.01)<0.001 && abs(specular.y-0.02)<0.001 && abs(specular.z-0.005)<0.001,"IOR, dielectric specular factor and color reach deferred lighting: %v",specular)
    material.maps.base_color.rotation=3.14159265359
    material.maps.base_color.offset={1,1}
    materials_set(r,{material})
    frames(t, &f,OVERHEAD,2)
    testing.expectf(t,near_bytes(read_albedo(t,&f,OVERHEAD,at),{255,0,0,0},4),"Only the base map rotates by pi: %v",read_albedo(t,&f,OVERHEAD,at))
    emission=read_emission(t,&f,at)
    testing.expect(t,emission.x>0.95 && emission.z<0.01,"Other map transforms remain unchanged")

    // A coat adds a layer attachment and keeps the second UV set.
    material.coat.weight=1
    material.maps.emission.uv_set=1
    testing.expect(t,materials_update(r,{material},{1}))
    frames(t,&f,OVERHEAD,2)
    testing.expect(t,.Layers in surface_needs(&r.scene,nil),"the coat supplies its layer to material readers")
    emission=read_emission(t,&f,at)
    testing.expectf(t,emission.x<0.01 && emission.z>0.95,"Emission takes blue from UV1: %v",emission)
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

@(test)
material_without_specular_keeps_the_whole_diffuse_lobe :: proc(t:^testing.T) {
    f:Fixture
    settings:=material_settings()
    if !fixture_init(t,&f,64,64,settings) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    fixture_reads(r, {.Direct})
    material:=DEFAULT_MATERIAL
    material.base_color={1,1,1};material.roughness=1;material.specular_factor=0
    materials_set(r,{material})
    mesh:=ground_quad(r)
    scene_given(r,{{object_id=1,mesh=mesh,transform=scale_matrix(12),material=1,tint={1,1,1}}},nil,{direction={0,1,0},color={1,1,1},illuminance=1 * math.PI,enabled=true,indirect=1,scattering=1},{})
    direct_at_origin :: proc(t:^testing.T,f:^Fixture,camera:Camera)->Vec3 {
        frames(t,f,camera,2)
        rhi.device_wait_idle(f.device)
        values:=make([]f16,int(f.renderer.targets.width*f.renderer.targets.height)*4,context.temp_allocator)
        testing.expect(t,golden_read_texture(f.device,f.renderer.targets.direct,mem.slice_data_cast([]u8,values)),rhi.device_error(f.device))
        p:=target_pixel(f.renderer,camera,{})
        at:=(p.y*int(f.renderer.targets.width)+p.x)*4
        return {f32(values[at]),f32(values[at+1]),f32(values[at+2])}
    }
    diffuse:=direct_at_origin(t,&f,OVERHEAD)
    testing.expectf(t,abs(diffuse.x-1)<0.015 && abs(diffuse.y-1)<0.015 && abs(diffuse.z-1)<0.015,"Specular factor zero leaves full Lambert diffuse: %v",diffuse)
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

@(test)
material_reflectance_target_follows_frustum_and_preserves_plain_shading :: proc(t:^testing.T) {
    f:Fixture
    settings:=material_settings()
    if !fixture_init(t,&f,32,32,settings,programs=true) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    // A program that names no specular field reflects what its base color and metallic give.
    grid:=program_find(r,"Grid",.Surface)
    if !testing.expect(t,grid!=nil,"the tests have the Grid program") {return}
    plain,reflective:=DEFAULT_MATERIAL,DEFAULT_MATERIAL
    plain.roughness=.2
    plain.program_id=grid.id
    plain.custom_params=program_defaults(grid)
    reflective.specular_color={.2,.8,.4}
    materials_set(r,{plain,reflective})
    mesh:=ground_quad(r)
    offscreen:=scale_matrix(4);offscreen[0,3]=20
    floor:=Instance_Desc{object_id=1,mesh=mesh,transform=scale_matrix(4),material=1,tint={1,1,1}}
    other:=Instance_Desc{object_id=2,mesh=mesh,transform=offscreen,material=2,tint={1,1,1}}
    scene_given(r,{floor,other},nil,{direction={0,1,0},color={1,1,1},illuminance=1 * math.PI,enabled=true,indirect=1,scattering=1},{})
    testing.expect_value(t,len(r.scene.writers),0)
    frames(t, &f,OVERHEAD,2)
    baseline,returned:[32*32*4]f16
    testing.expect(t,golden_read_texture(f.device,r.targets.display,mem.slice_data_cast([]u8,baseline[:])),rhi.device_error(f.device))
    visible:=OVERHEAD;visible.position.x=20
    frames(t, &f,visible,2)
    {
        value:=debug_pixel(t,&f,visible,{20,0,0},.Specular)
        testing.expectf(t,abs(value.x-.008)<.004 && abs(value.y-.032)<.004 && abs(value.z-.016)<.004 && value.w>.99,"The visible surface retains its authored F0 and F90: %v",value)
    }
    frames(t, &f,OVERHEAD,2)
    testing.expect(t,golden_read_texture(f.device,r.targets.display,mem.slice_data_cast([]u8,returned[:])),rhi.device_error(f.device))
    max_error:f32
    for value,i in returned {max_error=max(max_error,abs(f32(value)-f32(baseline[i])))}
    testing.expectf(t,max_error<.001,"Returning to the plain path preserves every output channel: maximum error %g",max_error)
    materials_set(r,{plain,DEFAULT_MATERIAL})
    testing.expect(t,len(r.scene.writers)==0,"A material edit updates the cached classification")
    materials_set(r,{plain,reflective});other.hidden=true
    scene_given(r,{floor,other},nil,{},{})
    testing.expect(t,len(r.scene.writers)==0,"Hidden instances never require stored reflectance")
    meshes_clear(r)
    testing.expect(t,len(r.scene.writers)==0,"Scene geometry reset clears the cached references")
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

@(test)
opaque_forward_attachments_follow_view_consumers :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 32, 32, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	record :: proc(s: ^Stage_Pass, user: rawptr) {
		if pass_opaque_begin(s) {
			(^bool)(user)^ = true
			pass_end(s)
		}
	}
	_, plan := view_plan(r, 0, true)
	for mode in 0 ..< 5 {
		if mode & 1 != 0 {plan.custom_uses += {.Motion}}
		if mode & 2 != 0 {
			testing.expect(t, frame_node(r, {stage = .Simulate, name = "read normals", uses = {{resource = .Normal}}, record = proc(s: ^Stage_Pass, user: rawptr) {pass_resource(s, 0, .Normal)}}))
		}
		drew := false
		testing.expect(t, frame_node(r, {stage = .Lit, name = "opaque", uses = {{resource = .Depth, access = .Write}, {resource = .Shadow_Atlas}}, record = record, user = &drew}))
		frames(t, &f, OVERHEAD, 1)
		testing.expect(t, drew)
		testing.expect_value(t, r.targets.motion != 0, mode & 1 != 0)
		testing.expect_value(t, r.targets.normal != 0, mode & 2 != 0)
		plan.custom_uses -= {.Normal, .Motion}
	}
	testing.expect(t, rhi.device_validation_errors(f.device) == 0, rhi.device_validation_message(f.device))
}

// ---------------------------------------------------------------- layers

// Light reaches a pixel from the sky alone, so the specular lobes read the sky
// as the deferred passes do.
@(private = "file")
layer_settings :: proc() -> Settings {
    return material_settings()
}

@(private = "file")
OBLIQUE :: Camera{position = {0, 2, 2}, forward = {0, -2, -2}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}

// A half-float target at the pixel that shows a world point.
@(private = "file")
target_at :: proc(t:^testing.T,f:^Fixture,target:rhi.Texture,camera:Camera,world:Vec3) -> Vec3 {
    r:=f.renderer
    rhi.device_wait_idle(f.device)
    channels:=rhi.format_size(rhi.texture_desc(f.device,target).format)/size_of(f16)
    values:=make([]f16,int(r.targets.width*r.targets.height)*channels,context.temp_allocator)
    testing.expect(t,golden_read_texture(f.device,target,mem.slice_data_cast([]u8,values)),rhi.device_error(f.device))
    p:=target_pixel(r,camera,world)
    at:=(p.y*int(r.targets.width)+p.x)*channels
    return {f32(values[at]),f32(values[at+1]),f32(values[at+2]) if channels>2 else 0}
}

// The split-sum table the renderer built (dfg.comp), DFG_SIZE texels a side.
@(private = "file")
dfg_table :: proc(t:^testing.T,f:^Fixture) -> []f16 {
    table:=make([]f16,DFG_SIZE*DFG_SIZE*2,context.temp_allocator)
    testing.expect(t,golden_read_texture(f.device,f.renderer.dfg,mem.slice_data_cast([]u8,table)),rhi.device_error(f.device))
    return table
}

// The split sum of the lobe at the cosine of the view and a roughness, between
// the texels of the table as dfg_lookup samples it.
@(private = "file")
dfg_sum :: proc(table:[]f16,nov,roughness:f32) -> [2]f32 {
    texel :: proc(table:[]f16,x,y:int) -> [2]f32 {at:=(y*DFG_SIZE+x)*2;return {f32(table[at]),f32(table[at+1])}}
    x,y:=clamp(nov,0,1)*(DFG_SIZE-1),clamp(roughness,0,1)*(DFG_SIZE-1)
    x0,y0:=min(int(x),DFG_SIZE-2),min(int(y),DFG_SIZE-2)
    fx,fy:=x-f32(x0),y-f32(y0)
    low:=texel(table,x0,y0)*(1-fx)+texel(table,x0+1,y0)*fx
    high:=texel(table,x0,y0+1)*(1-fx)+texel(table,x0+1,y0+1)*fx
    return low*(1-fy)+high*fy
}

// What the specular lobe of a dielectric of `f0` reflects of light from
// everywhere, the light between its microfacets included
// (environment_reflectance): what it leaves to the diffuse lobe is the rest.
@(private = "file")
dielectric_albedo :: proc(table:[]f16,nov,roughness,f0:f32) -> f32 {
    sum:=dfg_sum(table,nov,roughness)
    return (f0*sum.x+sum.y)*(1+f0*(1/max(sum.x+sum.y,1e-3)-1))
}

@(private = "file")
Layered_Case :: struct {name:string,material:Material_Desc}

// One base under each layer alone and under all of them. The lobes are rough
// enough for a few hundred light directions to integrate them.
@(private = "file")
layered_cases :: proc(base:Vec3) -> [5]Layered_Case {
    plain:=DEFAULT_MATERIAL
    plain.base_color=base
    plain.roughness=0.5
    coat,fuzz,turned,all:=plain,plain,plain,plain
    coat.coat.weight=1
    coat.coat.roughness=0.5
    fuzz.fuzz.weight=1
    turned.anisotropy.amount=0.8
    all.coat.weight=0.6
    all.coat.roughness=0.5
    all.fuzz.weight=0.5
    all.anisotropy.amount=0.5
    return {{"plain",plain},{"coat",coat},{"fuzz",fuzz},{"anisotropy",turned},{"all layers",all}}
}

// What the camera sees of a surface under a white sky, over the sky's luminance.
@(private = "file")
sky_albedo :: proc(t:^testing.T,f:^Fixture,mesh:Mesh_Handle,material:Material_Handle,camera:Camera) -> Vec3 {
    r:=f.renderer
    scene_given(r,{{object_id=1,mesh=mesh,transform=scale_matrix(12),material=material,tint={1,1,1}}},nil,{},{sky={1,1,1}})
    frames(t, f,camera,2)
    return target_at(t,f,r.targets.display,camera,{})
}

// The same from lights alone: the integral over the hemisphere of the BSDF
// times the cosine, from suns whose directions are spread as their cosine (a
// stratified disk lifted to the hemisphere). π lux show π·f·cos, and the
// density of a direction is cos/π.
@(private = "file")
light_albedo :: proc(t:^testing.T,f:^Fixture,mesh:Mesh_Handle,material:Material_Handle,camera:Camera) -> Vec3 {
    r:=f.renderer
    fixture_reads(r, {.Direct})
    SIDE :: 12
    sum:Vec3
    for i in 0..<SIDE*SIDE {
        u:=(f32(i%SIDE)+0.5)/SIDE
        angle:=2*math.PI*(f32(i/SIDE)+0.5)/SIDE
        up:=math.sqrt(1-u)
        direction:=Vec3{math.sqrt(u)*math.cos(angle),up,math.sqrt(u)*math.sin(angle)}
        scene_given(r,{{object_id=1,mesh=mesh,transform=scale_matrix(12),material=material,tint={1,1,1}}},nil,{direction=direction,color={1,1,1},illuminance=math.PI,enabled=true,indirect=1,scattering=1},{})
        frames(t, f,camera,2)
        sum+=target_at(t,f,r.targets.direct,camera,{})/up
    }
    return sum/(SIDE*SIDE)
}

// A white surface under a white sky sends back all of it, whatever lies over
// its base: every layer takes from what is below what it reflects itself.
@(test)
material_layers_keep_a_white_furnace :: proc(t:^testing.T) {
    f:Fixture
    if !fixture_init(t,&f,32,32,layer_settings()) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    cases:=layered_cases({1,1,1})
    materials:[len(cases)]Material_Desc
    for c,i in cases {materials[i]=c.material}
    materials_set(r,materials[:])
    quad:=ground_quad(r)
    for c,i in cases {
        for camera in ([2]Camera{OVERHEAD,OBLIQUE}) {
            seen:=sky_albedo(t,&f,quad,Material_Handle(i+1),camera)
            testing.expectf(t,abs(seen.x-1)<0.02 && abs(seen.y-1)<0.02 && abs(seen.z-1)<0.02,"%s from %v: %v",c.name,camera.position,seen)
        }
    }
    // From lights the lobes lose what GGX does not scatter again, and never gain.
    white:=light_albedo(t,&f,quad,len(cases),OVERHEAD)
    testing.expectf(t,white.x<1.01 && white.x>0.9,"all layers under suns: %v",white)
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

// Wrapped cosine and view-dependent forward-scattering factor of thin-surface
// transmission (shading_transmission of brdf.slang, Lambert-normalized units).
@(private = "file")
transmission_factor :: proc(nol, vol: f32) -> f32 {
    WRAP :: f32(0.5)
    A2 :: f32(0.36)
    wrap := clamp((-nol + WRAP) / ((1 + WRAP) * (1 + WRAP)), 0, 1)
    c := clamp(-vol, 0, 1)
    d := (c * A2 - c) * c + 1
    return wrap * (A2 / (d * d))
}

// A thin surface lets through the share of the light it scatters that its
// diffuse transmission says, filtered by its color: a sun below lights it
// seen from above, by what the specular lobe leaves at the view, and none
// goes through without it. Under a sky, what it lets through of the sky
// behind takes the place of what it does not reflect.
@(test)
diffuse_transmission_lets_the_light_of_the_other_side_through :: proc(t:^testing.T) {
    f:Fixture
    if !fixture_init(t,&f,32,32,layer_settings()) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    fixture_reads(r, {.Direct})
    leaf:=DEFAULT_MATERIAL
    leaf.base_color={1,1,1}
    leaf.roughness=0.5
    leaf.diffuse_transmission={weight=0.5,color={1,0.5,0.25}}
    opaque:=leaf
    opaque.diffuse_transmission.weight=0
    materials_set(r,{leaf,opaque})
    quad:=ground_quad(r)
    below:=proc(t:^testing.T,f:^Fixture,quad:Mesh_Handle,material:Material_Handle) -> Vec3 {
        r:=f.renderer
        scene_given(r,{{object_id=1,mesh=quad,transform=scale_matrix(12),material=material,tint={1,1,1}}},nil,{direction={0,-1,0},color={1,1,1},illuminance=math.PI,enabled=true,indirect=1,scattering=1},{})
        frames(t, f,OVERHEAD,2)
        return target_at(t,f,r.targets.direct,OVERHEAD,{})
    }
    through:=below(t,&f,quad,1)
    // weight·color·(1 − E)·wrap·scatter, E the directional albedo of the lobe at
    // the view, F0 0.04 at the default IOR: π lux show π·f.
    table:=dfg_table(t,&f)
    left :: proc(table:[]f16,camera:Camera) -> f32 {return 1-dielectric_albedo(table,-linalg.normalize(camera.forward).y,0.5,0.04)}
    expected:=Vec3{0.5,0.25,0.125}*left(table,OVERHEAD)*transmission_factor(-1,-1)
    testing.expectf(t,abs(through.x-expected.x)<0.03 && abs(through.y-expected.y)<0.03 && abs(through.z-expected.z)<0.03,"the sun below through the leaf: %v, expected %v",through,expected)
    none:=below(t,&f,quad,2)
    testing.expectf(t,max(none.x,none.y,none.z)<1e-3,"an opaque surface lets nothing through: %v",none)
    white:=leaf
    white.diffuse_transmission.color={1,1,1}
    white_opaque:=white
    white_opaque.diffuse_transmission.weight=0
    materials_set(r,{white,white_opaque})
    // The sky gradient below the horizon: 0.35 of the sky (sky_gradient).
    SKY_BELOW :: 0.35
    for camera in ([2]Camera{OVERHEAD,OBLIQUE}) {
        seen:=sky_albedo(t,&f,quad,1,camera)
        reflected:=sky_albedo(t,&f,quad,2,camera)
        expected:=reflected.x+0.5*left(table,camera)*(SKY_BELOW-1)
        testing.expectf(t,abs(seen.x-expected)<0.02,"a white leaf under a white sky from %v: %v, expected %v",camera.position,seen,expected)
    }
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

// Upward-facing foliage and grass normals transmit low-angle sunlight through
// wrapped diffuse even when dot(N, L) > 0, and glow stronger when viewed into
// the sun (forward scattering) than when viewed away from it.
@(test)
diffuse_transmission_wraps_upward_normals_and_scatters_forward :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 32, 32, layer_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	fixture_reads(r, {.Direct})
	// Black base with zero specular isolates pure transmission on upward normals.
	leaf := DEFAULT_MATERIAL
	leaf.base_color = {0, 0, 0}
	leaf.specular_factor = 0
	leaf.roughness = 0.5
	leaf.diffuse_transmission = {weight = 0.5, color = {0.2, 1, 0.1}}
	opaque := leaf
	opaque.diffuse_transmission.weight = 0
	materials_set(r, {leaf, opaque})
	quad := ground_quad(r)
	sun_dir := linalg.normalize(Vec3{0, 0.25, -0.9682458})
	sun := Sun_Desc{direction = sun_dir, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}
	backlit := Camera{position = {0, 0.7, 2}, forward = {0, -0.7, -2}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	frontlit := Camera{position = {0, 0.7, -2}, forward = {0, -0.7, 2}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	measure :: proc(t: ^testing.T, f: ^Fixture, quad: Mesh_Handle, material: Material_Handle, sun: Sun_Desc, cam: Camera) -> Vec3 {
		scene_given(f.renderer, {{object_id = 1, mesh = quad, transform = scale_matrix(12), material = material, tint = {1, 1, 1}}}, nil, sun, {})
		frames(t, f, cam, 2)
		return target_at(t, f, f.renderer.targets.direct, cam, {})
	}
	back_val := measure(t, &f, quad, 1, sun, backlit)
	front_val := measure(t, &f, quad, 1, sun, frontlit)
	opaque_val := measure(t, &f, quad, 2, sun, backlit)
	back_view := -linalg.normalize(backlit.forward)
	front_view := -linalg.normalize(frontlit.forward)
	expected_back := Vec3{0.1, 0.5, 0.05} * transmission_factor(sun_dir.y, linalg.dot(back_view, sun_dir))
	expected_front := Vec3{0.1, 0.5, 0.05} * transmission_factor(sun_dir.y, linalg.dot(front_view, sun_dir))
	testing.expectf(t, opaque_val.y < 1e-3, "opaque zero-albedo surface transmits nothing: %v", opaque_val)
	testing.expectf(t, abs(back_val.y - expected_back.y) < 0.03, "backlit upward normal transmits wrapped+scattered sun: %v, expected %v", back_val, expected_back)
	testing.expectf(t, abs(front_val.y - expected_front.y) < 0.03, "frontlit upward normal transmits wrapped sun without forward peak: %v, expected %v", front_val, expected_front)
	testing.expectf(t, back_val.y > front_val.y * 2.5, "backlit forward-scatter glow exceeds frontlit transmission: %v vs %v", back_val.y, front_val.y)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A thin card that lets light through, with others of its kind between it and
// the sun, gets through each the share it lets through itself: its own light
// from behind times that share once more for each card, so it grows with the
// weight and falls with the cards stacked. Under a card that lets nothing
// through, masked as they are, it gets none, and that card lights the card
// and the probes alike whether it is two-sided or not: being two-sided opens
// only what lets light through.
@(test)
diffuse_transmission_lets_the_sun_through_the_leaves_in_its_way :: proc(t:^testing.T) {
    f:Fixture
    settings:=layer_settings()
    settings.gi_enabled=true
    if !fixture_init(t,&f,32,32,settings) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    fixture_reads(r, {.Direct})
    card :: proc(weight:f32,two_sided:=true) -> Material_Desc {
        m:=DEFAULT_MATERIAL
        m.base_color={1,1,1}
        m.roughness=0.5
        m.alpha_mode=.Mask
        m.two_sided=two_sided
        m.diffuse_transmission={weight=weight,color={1,1,1}}
        return m
    }
    materials_set(r,{card(0.5),card(0.8),card(0),card(0,false)})
    quad:=ground_quad(r)
    table:=dfg_table(t,&f)
    left:=1-dielectric_albedo(table,1,0.5,0.04)
    // blocker: the material of the cards below; 0, the card's own.
    Case :: struct {material:Material_Handle,weight:f32,stacked:int,blocker:Material_Handle}
    cases:=[?]Case{{1,0.5,1,0},{2,0.8,1,0},{1,0.5,2,0},{1,0.5,1,4},{1,0.5,1,3}}
    seen:[len(cases)]f32
    lit:[2][3]u8
    for c,i in cases {
        instances:[3]Instance_Desc
        instances[0]={object_id=1,mesh=quad,transform=scale_matrix(12),material=c.material,tint={1,1,1}}
        for k in 1..=c.stacked {
            below:=scale_matrix(12)
            below[1,3]=-0.3*f32(k)
            if c.blocker!=0 {
                // Facing the sun, 1.5 m below, with probes between: they meet its back.
                below[1,1],below[2,2],below[1,3]=-12,-12,-1.5
            }
            instances[k]={object_id=u64(k+1),mesh=quad,transform=below,material=c.blocker if c.blocker!=0 else c.material,tint={1,1,1}}
        }
        // Each case a world of its own: its probes keep nothing of the one before.
        scene_world(r,u64(i+1),true)
        // A sky above, whose light the card lets through to what is under it.
        scene_given(r,instances[:1+c.stacked],nil,{direction={0,-1,0},color={1,1,1},illuminance=math.PI,enabled=true,indirect=1,scattering=1},{sky={1,1,1}})
        frames(t,&f,OVERHEAD,4)
        seen[i]=target_at(t,&f,r.targets.direct,OVERHEAD,{}).y
        // What the point lets through: its weight as the opaque surface holds it, in 6
        // bits, under its specular lobe. Each card above attenuates by that share,
        // and the shaded card applies wrapped diffuse and forward scattering.
        through:=math.round(c.weight*63)/63*left
        expected:=0 if c.blocker!=0 else math.pow(through,f32(c.stacked+1))*transmission_factor(-1,-1)
        testing.expectf(t,abs(seen[i]-expected)<0.03,"%v: the sun through the cards %v, expected %v",c,seen[i],expected)
        if c.blocker==0 {continue}
        frames(t,&f,OVERHEAD,64,.Lighting)
        rhi.device_wait_idle(f.device)
        pixels,width,_,ok:=golden_capture(r)
        if !testing.expect(t,ok,r.error) {return}
        p:=target_pixel(r,OVERHEAD,{})
        at:=(p.y*width+p.x)*4
        lit[c.blocker-3]={pixels[at],pixels[at+1],pixels[at+2]}
        delete(pixels)
    }
    testing.expectf(t,seen[1]>seen[0] && seen[0]>seen[2] && seen[2]>0.01 && seen[3]<1e-3 && seen[4]<1e-3,"more weight lets more through, more cards less, an opaque one none: %v",seen)
    testing.expectf(t,lit[0]==lit[1],"the light of the card under an opaque one, two-sided or not: %v and %v",lit[0],lit[1])
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

// The other side of a thin card that lets light through takes a shadowed lamp
// or the sun below it from its points (direct_thin): what the card lets
// through of it, by its wrapped diffuse and forward scattering, and that share
// once more through a card between, whose rays go through it; an opaque card
// between leaves none. The sun through a card goes by the rays of the points
// where the maps hold it too (detail_rays), so the card between dims it as for
// the lamp.
@(test)
diffuse_transmission_takes_its_other_side_from_its_points :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 32, 32, layer_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	fixture_reads(r, {.Direct})
	card :: proc(weight: f32) -> Material_Desc {
		m := DEFAULT_MATERIAL
		m.base_color = {1, 1, 1}
		m.roughness = 0.5
		m.alpha_mode = .Mask
		m.two_sided = true
		m.diffuse_transmission = {weight = weight, color = {1, 1, 1}}
		return m
	}
	materials_set(r, {card(0.5), card(0)})
	quad := ground_quad(r)
	table := dfg_table(t, &f)
	// What a card lets through: its weight in the 6 bits of the opaque surface under
	// its specular lobe; the seen one sends it up as light from right below.
	share := math.round(f32(0.5) * 63) / 63 * (1 - dielectric_albedo(table, 1, 0.5, 0.04))
	// between: the material of a card 0.3 m below the one seen; 0, none.
	// light: what reaches the card's other side, Lambert-normalized.
	Case :: struct {what: string, sun: bool, between: Material_Handle, light: f32}
	cases := [?]Case{
		{"a lamp below", false, 0, 4}, {"a lamp below a card", false, 1, 4}, {"a lamp below an opaque card", false, 2, 4},
		{"the sun below", true, 0, 1}, {"the sun below a card", true, 1, 1}, {"the sun below an opaque card", true, 2, 1},
	}
	for c, i in cases {
		instances: [2]Instance_Desc
		instances[0] = {object_id = 1, mesh = quad, transform = scale_matrix(12), material = 1, tint = {1, 1, 1}}
		below := scale_matrix(12)
		below[1, 3] = -0.3
		instances[1] = {object_id = 2, mesh = quad, transform = below, material = c.between, tint = {1, 1, 1}}
		// 4π cd 1 m below: 4π lux.
		lamp := []Light_Desc{{position = {0, -1, 0}, color = {1, 1, 1}, intensity = 4 * math.PI, range = 30, indirect = 1, scattering = 1}}
		sun := Sun_Desc{direction = {0, -1, 0}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}
		scene_world(r, u64(i + 1), true)
		scene_given(r, instances[:1 if c.between == 0 else 2], nil if c.sun else lamp, sun if c.sun else {}, {})
		frames(t, &f, OVERHEAD, 4)
		// In nits: the light scale of the scene follows its strongest light.
		seen := target_at(t, &f, r.targets.direct, OVERHEAD, {}).y / r.scene.light_scale
		expected := 0 if c.between == 2 else c.light * share * transmission_factor(-1, -1) * (share if c.between == 1 else 1)
		testing.expectf(t, abs(seen - expected) <= 0.1 * expected + 1e-3, "%s: %v, expected %v", c.what, seen, expected)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A coated black floor under a white sky shows only what its coat reflects of
// the sky. The optional horizon leaves the gathered light unchanged for
// both rough and smooth coats. The floor without a coat shows none.
@(test)
material_coat_takes_the_same_light_from_its_points :: proc(t: ^testing.T) {
	f: Fixture
	settings := layer_settings()
	settings.gi_enabled = true
	settings.direct_half_resolution = false
	if !fixture_init(t, &f, 64, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	black := DEFAULT_MATERIAL
	black.base_color, black.specular_factor = {0, 0, 0}, 0
	smooth, rough := black, black
	smooth.coat.weight, smooth.coat.roughness = 1, 0.1
	rough.coat.weight, rough.coat.roughness = 1, 0.5
	materials_set(r, {black, smooth, rough})
	quad := ground_quad(r)
	seen :: proc(t: ^testing.T, f: ^Fixture, quad: Mesh_Handle, material: Material_Handle, points: bool, world: u64) -> f32 {
		r := f.renderer
		r.settings.contact_occlusion = points
		scene_world(r, world, true)
		scene_given(r, {{object_id = 1, mesh = quad, transform = scale_matrix(12), material = material, tint = {1, 1, 1}}}, nil, {}, {sky = {1, 1, 1}})
		frames(t, f, OBLIQUE, 16)
		return target_at(t, f, r.targets.display, OBLIQUE, {}).y
	}
	Case :: struct {what: string, material: Material_Handle}
	cases := []Case{{"a smooth coat", 2}, {"a rough coat", 3}}
	for c, i in cases {
		pixels := seen(t, &f, quad, c.material, false, u64(2 * i + 1))
		points := seen(t, &f, quad, c.material, true, u64(2 * i + 2))
		testing.expectf(t, pixels > 0.02, "%s reflects the sky: %v", c.what, pixels)
		testing.expectf(t, abs(points - pixels) <= 0.05 * pixels, "%s with horizon %v, without %v", c.what, points, pixels)
	}
	bare := seen(t, &f, quad, 1, true, 5)
	testing.expectf(t, bare < 0.005, "the floor without coat shows no sky: %v", bare)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The light of the probe volume a pixel takes from the 2x2 points of
// contact.comp around it, darkened at each point by the mean contact
// occlusion of the 4x4 around it, is what each pixel reads of the probes where
// nothing stands near (open ground, the top of a ball), and darker on the
// ground beside the ball resting on it, at half and full resolution, with a
// coat and without.
@(test)
render_contact_points_give_the_light_of_the_pixels :: proc(t: ^testing.T) {
	Case :: struct {what: string, half: bool, coat: f32}
	cases := []Case{{"half resolution", true, 0}, {"full resolution", false, 0}, {"half resolution, coated", true, 1}}
	places := [?]Vec3{{-1.2, 0, 0.6}, {0, 0.64, 0.32}, {0.42, 0, 0.1}}
	for c in cases {
		f: Fixture
		settings := layer_settings()
		settings.gi_enabled = true
		settings.direct_half_resolution = c.half
		if !fixture_init(t, &f, 96, 96, settings) {return}
		r := f.renderer
		grey := DEFAULT_MATERIAL
		grey.base_color, grey.roughness = {0.6, 0.6, 0.6}, 0.7
		grey.coat.weight, grey.coat.roughness = c.coat, 0.3
		materials_set(r, {grey})
		quad, ball := ground_quad(r), unit_sphere(r)
		ball_at := scale_matrix(0.4)
		ball_at[1, 3] = 0.4
		scene_world(r, 1, true)
		scene_given(r, {
			{object_id = 1, mesh = quad, transform = scale_matrix(12), material = 1, tint = {1, 1, 1}},
			{object_id = 2, mesh = ball, transform = ball_at, material = 1, tint = {1, 1, 1}},
		}, nil, {}, {sky = {1, 1, 1}})
		seen: [2][len(places)]Vec3
		for occluded, k in ([2]bool{false, true}) {
			r.settings.contact_occlusion = occluded
			frames(t, &f, OBLIQUE, 16)
			testing.expect(t, r.targets.contact != 0 && r.targets.contact_scale == transient_scale(r))
			for place, i in places {seen[k][i] = target_at(t, &f, r.targets.display, OBLIQUE, place)}
		}
		for place, i in places[:2] {
			pixels, points := seen[0][i], seen[1][i]
			testing.expectf(t, pixels.y > 0.01, "%s: %v is lit: %v", c.what, place, pixels)
			testing.expectf(t, linalg.length(points - pixels) <= 0.06 * linalg.length(pixels) + 0.002, "%s at %v: with horizon %v, without %v", c.what, place, points, pixels)
		}
		testing.expectf(t, seen[1][2].y < seen[0][2].y * 0.95, "%s: contact darkens the ground beside the ball: %v against %v", c.what, seen[1][2], seen[0][2])
		testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "%s, validation: %s", c.what, rhi.device_validation_message(f.device))
		fixture_destroy(&f)
	}
}

// The light around the specular lobe of a point of contact.comp keeps the
// share of the cone of the lobe that the cone its horizon leaves open takes
// in: beside a ball, the ground before it, which a lobe sees it from, loses
// some of the light the sky gave it without the ball, smooth or rough, and
// is never brighter; open ground away from it shows what it showed.
@(test)
render_specular_cone_hides_what_stands_near_from_the_lobe :: proc(t: ^testing.T) {
	Case :: struct {what: string, roughness, before_most: f32}
	cases := []Case{{"smooth", 0.2, 0.9}, {"rough", 0.8, 0.8}}
	// Open ground and the ground before the ball, towards the eye.
	places := [?]Vec3{{-1.2, 0, 0.6}, {0, 0, 0.5}}
	for c in cases {
		f: Fixture
		settings := layer_settings()
		settings.gi_enabled = true
		if !fixture_init(t, &f, 96, 96, settings) {return}
		r := f.renderer
		metal := DEFAULT_MATERIAL
		metal.base_color, metal.metallic, metal.roughness = {0.9, 0.9, 0.9}, 1, c.roughness
		materials_set(r, {metal})
		quad, ball := ground_quad(r), unit_sphere(r)
		ball_at := scale_matrix(0.4)
		ball_at[1, 3] = 0.4
		instances := []Instance_Desc {
			{object_id = 1, mesh = quad, transform = scale_matrix(12), material = 1, tint = {1, 1, 1}},
			{object_id = 2, mesh = ball, transform = ball_at, material = 1, tint = {1, 1, 1}},
		}
		seen: [2][len(places)]Vec3
		for count, k in ([2]int{1, 2}) {
			scene_world(r, u64(k + 1), true)
			scene_given(r, instances[:count], nil, {}, {sky = {1, 1, 1}})
			frames(t, &f, OBLIQUE, 16)
			for place, i in places {seen[k][i] = target_at(t, &f, r.targets.display, OBLIQUE, place)}
		}
		without, with := seen[0], seen[1]
		testing.expectf(t, without[0].y > 0.01 && without[1].y > 0.01, "%s: the ground is lit: %v", c.what, without)
		testing.expectf(t, linalg.length(with[0] - without[0]) <= 0.02 * linalg.length(without[0]) + 0.002, "%s: open ground shows %v beside the ball, %v without it", c.what, with[0], without[0])
		kept := with[1].y / max(without[1].y, 1e-6)
		testing.expectf(t, kept < c.before_most, "%s: the ground before the ball keeps %v of the light it had without it, at most %v", c.what, kept, c.before_most)
		testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "%s, validation: %s", c.what, rhi.device_validation_message(f.device))
		fixture_destroy(&f)
	}
}

// Screen-space directional sun contact shadows ground shadowless foliage cards
// (absent from shadow maps and shadow rays) onto the terrain behind them while
// leaving open flat terrain free of self-shadowing artifacts.
@(test)
sun_contact_shadow_grounds_unshadowed_foliage_and_avoids_flat_acne :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 128, 128, layer_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	fixture_reads(r, {.Direct})
	matte := DEFAULT_MATERIAL
	matte.base_color = {1, 1, 1}
	matte.roughness = 0.9
	matte.two_sided = true
	materials_set(r, {matte})
	floor := ground_quad(r)
	// Vertical grass card at z = 0, x in [-0.5, 0.5], y in [0, 0.35], facing the camera.
	blade_verts := [4]Mesh_Vertex {
		{position = {-0.5, 0, 0}, normal = {0, 0, 1}, tangent = {1, 0, 0, 1}, uv = {0, 0}, color = {1, 1, 1}},
		{position = {0.5, 0, 0}, normal = {0, 0, 1}, tangent = {1, 0, 0, 1}, uv = {1, 0}, color = {1, 1, 1}},
		{position = {0.5, 0.35, 0}, normal = {0, 0, 1}, tangent = {1, 0, 0, 1}, uv = {1, 1}, color = {1, 1, 1}},
		{position = {-0.5, 0.35, 0}, normal = {0, 0, 1}, tangent = {1, 0, 0, 1}, uv = {0, 1}, color = {1, 1, 1}},
	}
	blade_idx := [6]u32{0, 1, 2, 0, 2, 3}
	blade, added := mesh_add(r, blade_verts[:], blade_idx[:])
	if !testing.expect(t, added, r.error) {return}
	sun := Sun_Desc{direction = linalg.normalize(Vec3{0, 0.6, -0.8}), color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}
	cam := Camera{position = {0, 1.4, 2.2}, forward = {0, -1.4, -2.2}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	instances := [2]Instance_Desc {
		{object_id = 1, mesh = floor, transform = scale_matrix(12), material = 1, tint = {1, 1, 1}},
		{object_id = 2, mesh = blade, transform = Mat4(1), material = 1, tint = {1, 1, 1}, shadowless = true},
	}
	scene_given(r, instances[:], nil, sun, {})
	frames(t, &f, cam, 2)
	shadowed := target_at(t, &f, r.targets.direct, cam, {0, 0, 0.12})
	open := target_at(t, &f, r.targets.direct, cam, {-1.2, 0, 0.12})
	testing.expectf(t, open.y > 0.45, "open flat terrain receives full sun without self-shadowing: %v", open)
	testing.expectf(t, shadowed.y < open.y * 0.5, "shadowless card casts a grounding sun contact shadow onto terrain: shadowed %v vs open %v", shadowed, open)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Short-range contact occlusion under thin transmitting foliage canopies
// shades partially instead of leaking full sky light or crushing to opaque black.
@(test)
contact_occlusion_shades_under_canopy_foliage_partially :: proc(t: ^testing.T) {
	f: Fixture
	settings := layer_settings()
	settings.gi_enabled = true
	settings.direct_half_resolution = false
	if !fixture_init(t, &f, 64, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	ground_mat := DEFAULT_MATERIAL
	ground_mat.base_color = {0.8, 0.8, 0.8}
	ground_mat.roughness = 0.9
	canopy_mat := DEFAULT_MATERIAL
	canopy_mat.base_color = {0.3, 0.7, 0.2}
	canopy_mat.roughness = 0.6
	canopy_mat.alpha_mode = .Mask
	canopy_mat.two_sided = true
	canopy_mat.diffuse_transmission = {weight = 0.6, color = {0.5, 1, 0.3}}
	opaque_mat := canopy_mat
	opaque_mat.diffuse_transmission.weight = 0
	materials_set(r, {ground_mat, canopy_mat, opaque_mat})
	quad := ground_quad(r)
	// View the ground center from an oblique angle underneath the canopy cards.
	cam := Camera{position = {0, 0.15, 1.5}, forward = {0, -0.15, -1.5}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	// The contact occlusion: the light around the ground with it over the light without it.
	measure :: proc(t: ^testing.T, f: ^Fixture, instances: []Instance_Desc, cam: Camera, world_id: u64) -> f32 {
		r := f.renderer
		scene_world(r, world_id, true)
		scene_given(r, instances, nil, {}, {sky = {1, 1, 1}})
		light: [2]f32
		for occluded, k in ([2]bool{true, false}) {
			r.settings.contact_occlusion = occluded
			frames(t, f, cam, 16, .Indirect)
			light[k] = target_at(t, f, r.targets.display, cam, {}).y
		}
		r.settings.contact_occlusion = true
		return light[0] / max(light[1], 1e-6)
	}
	floor := Instance_Desc{object_id = 1, mesh = quad, transform = scale_matrix(12), material = 1, tint = {1, 1, 1}}
	layer_a := scale_matrix(2); layer_a[1, 3] = 0.25
	layer_b := scale_matrix(2); layer_b[1, 3] = 0.45
	open_occ := measure(t, &f, {floor}, cam, 1)
	canopy_occ := measure(t, &f, {
		floor,
		{object_id = 2, mesh = quad, transform = layer_a, material = 2, tint = {1, 1, 1}},
		{object_id = 3, mesh = quad, transform = layer_b, material = 2, tint = {1, 1, 1}},
	}, cam, 2)
	opaque_occ := measure(t, &f, {
		floor,
		{object_id = 2, mesh = quad, transform = layer_a, material = 3, tint = {1, 1, 1}},
	}, cam, 3)
	testing.expectf(t, open_occ > 0.95, "open ground has near-full contact visibility: %v", open_occ)
	testing.expectf(t, canopy_occ < open_occ - 0.15, "canopy foliage provides short-range occlusion instead of leaking full light: canopy %v vs open %v", canopy_occ, open_occ)
	testing.expectf(t, canopy_occ > opaque_occ + 0.10, "canopy foliage remains lighter than solid opaque cover: canopy %v vs opaque %v", canopy_occ, opaque_occ)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Lights and the sky go through the same layers: a coat darkens and tints
// what is under it, a fuzz takes what it scatters, by the same amounts.
@(test)
material_layers_light_alike_from_lights_and_from_the_sky :: proc(t:^testing.T) {
    f:Fixture
    if !fixture_init(t,&f,32,32,layer_settings()) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    base:=layered_cases({0.5,0.5,0.5})
    tinted:=base[1]
    tinted.name="tinted coat"
    tinted.material.coat.color={0.9,0.6,0.3}
    cases:=[?]Layered_Case{base[0],base[1],base[2],base[3],tinted}
    materials:[len(cases)]Material_Desc
    for c,i in cases {materials[i]=c.material}
    materials_set(r,materials[:])
    quad:=ground_quad(r)
    for c,i in cases {
        handle:=Material_Handle(i+1)
        for camera in ([2]Camera{OVERHEAD,OBLIQUE}) {
            sky,lights:=sky_albedo(t,&f,quad,handle,camera),light_albedo(t,&f,quad,handle,camera)
            testing.expectf(t,abs(sky.x-lights.x)<0.03 && abs(sky.y-lights.y)<0.03 && abs(sky.z-lights.z)<0.03,"%s from %v: sky %v, lights %v",c.name,camera.position,sky,lights)
        }
    }
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

// A white fuzz over black is a sheen: it scatters a little light, more
// towards grazing views, and does not turn the surface into the sky.
@(test)
material_fuzz_is_a_sheen_and_not_a_mirror :: proc(t:^testing.T) {
    f:Fixture
    if !fixture_init(t,&f,32,32,layer_settings()) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    velvet:=DEFAULT_MATERIAL
    velvet.base_color={0,0,0}
    velvet.specular_factor=0
    velvet.fuzz={weight=1,color={1,1,1},roughness=0.5}
    materials_set(r,{velvet})
    quad:=ground_quad(r)
    facing,oblique:=sky_albedo(t,&f,quad,1,OVERHEAD),sky_albedo(t,&f,quad,1,OBLIQUE)
    // Zeltner's fit at roughness 0.5: an albedo of 0.025 facing the view and 0.063 at 45 degrees.
    testing.expectf(t,abs(facing.x-0.025)<0.01 && abs(oblique.x-0.063)<0.015,"facing %v, at 45 degrees %v",facing,oblique)
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

// The highlight of an anisotropic metal follows the tangent of its mesh: it
// turns when the object spins on its normal and not when the object, the
// light and the camera turn together.
@(test)
material_anisotropy_turns_with_its_object :: proc(t:^testing.T) {
    f:Fixture
    if !fixture_init(t,&f,32,32,layer_settings()) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    fixture_reads(r, {.Direct})
    brushed:=DEFAULT_MATERIAL
    brushed.base_color={1,1,1}
    brushed.metallic=1
    brushed.roughness=0.4
    brushed.anisotropy.amount=0.8
    materials_set(r,{brushed})
    quad:=ground_quad(r)
    // Near the mirror direction of the view, off it along the tangent: the stretched lobe keeps it.
    sun:=Vec3{0.4,1,-1}
    seen :: proc(t:^testing.T,f:^Fixture,quad:Mesh_Handle,turn:mm.Quat,spin:f32,camera:Camera,sun:Vec3) -> f32 {
        transform:=mm.transform_matrix({rotation=turn*mm.quat_axis_angle({0,1,0},spin),scale={12,12,12}})
        direction:=mm.quat_rotate(turn,sun)
        scene_given(f.renderer,{{object_id=1,mesh=quad,transform=transform,material=1,tint={1,1,1}}},nil,{direction=direction,color={1,1,1},illuminance=math.PI,enabled=true,indirect=1,scattering=1},{})
        frames(t,f,camera,2)
        return target_at(t,f,f.renderer.targets.direct,camera,{}).x
    }
    identity:=mm.Quat(1)
    still:=seen(t,&f,quad,identity,0,OBLIQUE,sun)
    spun:=seen(t,&f,quad,identity,math.PI/2,OBLIQUE,sun)
    testing.expectf(t,abs(spun-still)>0.1*still,"the highlight turns with the tangent: %f and %f",still,spun)
    turn:=mm.quat_axis_angle(linalg.normalize(Vec3{1,2,3}),0.9)
    camera:=OBLIQUE
    camera.position,camera.forward,camera.up=mm.quat_rotate(turn,camera.position),mm.quat_rotate(turn,camera.forward),mm.quat_rotate(turn,camera.up)
    turned:=seen(t,&f,quad,turn,0,camera,sun)
    testing.expectf(t,abs(turned-still)<0.02*still,"turning everything together leaves the highlight: %f and %f",still,turned)
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}

// A smooth normal can point just past the silhouette on a front-facing triangle.
// Flipping the whole frame there makes a lit stripe beneath a bent jaw.
@(test)
material_one_sided_normals_stay_on_the_visible_side_of_the_silhouette :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	materials_set(r, {DEFAULT_MATERIAL})
	vertices: [4]Mesh_Vertex
	for p, i in ([4]Vec3{{-1,0,-1},{1,0,-1},{1,0,1},{-1,0,1}}) {
		vertices[i] = {position=p, normal={0.6,0.8,0}, tangent={0,0,1,1}, color=1}
	}
	mesh, ok := mesh_add(r, vertices[:], {0,2,1,0,3,2})
	if !testing.expect(t, ok) {return}
	scene_given(r, {{object_id=1,mesh=mesh,transform=scale_matrix(1),material=1,tint=1}}, nil, {}, {})
	for height in ([2]f32{0.65,0.85}) {
		camera := Camera{position={-1,height,0},forward={1,-height,0},up={0,0,-1},
		                 near=0.05,far=10,fov_y=30,exposure=UNIT_EXPOSURE}
		frames(t, &f, camera, 2)
		n := read_normal(t, &f, camera, {}).xyz
		testing.expectf(t, n.x>0.45 && n.y>0.7 && linalg.dot(n,camera.position)>=-0.02,
		                "the front keeps its authored side at height %v: %v", height, n)
	}
	testing.expect(t, rhi.device_validation_errors(f.device)==0, rhi.device_validation_message(f.device))
}

// Two halves of a quad share their uvs mirrored across x = 0, as a baker lays
// out a symmetric model. With MikkTSpace tangents a map that tilts up the
// image tilts both halves alike, and one that tilts along u mirrors.
// A material that is not two-sided loses the back faces of an open sheet and
// of a closed box; a two-sided one keeps them, lit by a normal turned to the
// viewer. An instance that mirrors its mesh still shows its front.
@(test)
material_back_faces_show_only_where_the_material_is_two_sided :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	two := DEFAULT_MATERIAL
	two.two_sided = true
	materials_set(r, {DEFAULT_MATERIAL, two})
	sheet := ground_quad(r)
	// A box around the origin, its faces wound counter-clockwise from outside.
	box_vertices: [24]Mesh_Vertex
	box_indices: [36]u32
	for n, face in ([6]Vec3{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}) {
		u := Vec3{n.y, n.z, n.x}
		v := linalg.cross(n, u)
		for c, i in ([4]Vec3{n - u - v, n + u - v, n + u + v, n - u + v}) {box_vertices[face * 4 + i] = {position = c * 2, normal = n, tangent = {u.x, u.y, u.z, 1}, color = {1, 1, 1}}}
		base := u32(face * 4)
		for q, i in ([6]u32{base, base + 1, base + 2, base, base + 2, base + 3}) {box_indices[face * 6 + i] = q}
	}
	box, added := mesh_add(r, box_vertices[:], box_indices[:])
	if !testing.expect(t, added, r.error) {return}
	UNDER :: Camera{position = {0, -2, 0}, forward = {0, 2, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	INSIDE :: Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	Case :: struct {name: string, mesh: Mesh_Handle, material: Material_Handle, scale: Vec3, camera: Camera, at: Vec3, seen: bool}
	cases := [?]Case{
		{"an open sheet from its front", sheet, 1, {1, 1, 1}, OVERHEAD, {0.2, 0, 0.1}, true},
		{"an open sheet from behind", sheet, 1, {1, 1, 1}, UNDER, {0.2, 0, 0.1}, false},
		{"a two-sided sheet from behind", sheet, 2, {1, 1, 1}, UNDER, {0.2, 0, 0.1}, true},
		{"a sheet mirrored along x from its front", sheet, 1, {-1, 1, 1}, OVERHEAD, {0.2, 0, 0.1}, true},
		{"a sheet mirrored upside down from below, its front", sheet, 1, {1, -1, 1}, UNDER, {0.2, 0, 0.1}, true},
		{"a sheet mirrored upside down from above, its back", sheet, 1, {1, -1, 1}, OVERHEAD, {0.2, 0, 0.1}, false},
		{"a closed box from inside", box, 1, {1, 1, 1}, INSIDE, {0.3, 0.2, -2}, false},
		{"a two-sided box from inside", box, 2, {1, 1, 1}, INSIDE, {0.3, 0.2, -2}, true},
	}
	for c in cases {
		transform := Mat4(1)
		transform[0, 0], transform[1, 1], transform[2, 2] = c.scale.x, c.scale.y, c.scale.z
		scene_given(r, {{object_id = 1, mesh = c.mesh, transform = transform, material = c.material, tint = {1, 1, 1}}}, nil, {}, {})
		frames(t, &f, c.camera, 2)
		depth := read_depth(t, &f, c.camera, c.at)
		testing.expectf(t, (depth > 0) == c.seen, "%s: seen %v, depth %v", c.name, c.seen, depth)
		if !c.seen || depth <= 0 {continue}
		n := read_normal(t, &f, c.camera, c.at)
		toward := linalg.normalize(c.camera.position - c.at)
		testing.expectf(t, linalg.dot(n.xyz, toward) > 0.3, "%s: its normal faces the viewer, %v", c.name, n.xyz)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
material_mirrored_uvs_share_their_bitangent :: proc(t:^testing.T) {
    f:Fixture
    if !fixture_init(t,&f,64,64,material_settings(), reference = {.Lights}) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    right:=[4]u8{191,128,238,255}
    up:=[4]u8{128,191,238,255}
    right_texture,ok1:=texture_add(r,{pixels=right[:],width=1,height=1,normal_map=true,name="tilt right"})
    up_texture,ok2:=texture_add(r,{pixels=up[:],width=1,height=1,normal_map=true,name="tilt up"})
    testing.expect(t,ok1 && ok2,r.error)
    tilt_right,tilt_up:=DEFAULT_MATERIAL,DEFAULT_MATERIAL
    tilt_right.textures[.Normal]=right_texture
    tilt_up.textures[.Normal]=up_texture
    materials_set(r,{tilt_right,tilt_up})
    // u grows away from the seam on both halves; v grows with +Z.
    positions:=[?]Vec3{{-1,0,-0.5},{0,0,-0.5},{0,0,0.5},{-1,0,0.5},{1,0,-0.5},{1,0,0.5}}
    uvs:=[?]Vec2{{0,0},{1,0},{1,1},{0,1},{0,0},{0,1}}
    indices:=[?]u32{0,2,1,0,3,2,1,2,5,1,5,4}
    normals:[len(positions)]Vec3
    for &n in normals {n={0,1,0}}
    tangents:[len(indices)]Vec4
    testing.expect(t,geom.corner_tangents(positions[:],normals[:],uvs[:],indices[:],tangents[:]),"MikkTSpace makes the tangents")
    vertices:[len(indices)]Mesh_Vertex
    corners:[len(indices)]u32
    for index,at in indices {
        vertices[at]={position=positions[index],normal={0,1,0},uv=uvs[index],uv1=uvs[index],color={1,1,1},tangent=tangents[at]}
        corners[at]=u32(at)
    }
    mesh,added:=mesh_add(r,vertices[:],corners[:])
    testing.expect(t,added,r.error)
    // Scaled: the tangent in the world keeps the length of the normal.
    left_half,right_half:=Vec3{-0.8,0,0.2},Vec3{0.8,0,0.2}
    scene_given(r,{{object_id=1,mesh=mesh,transform=scale_matrix(2),material=2,tint={1,1,1}}},nil,{},{})
    frames(t, &f,OVERHEAD,2)
    for at in ([2]Vec3{left_half,right_half}) {
        n:=read_normal(t,&f,OVERHEAD,at)
        testing.expectf(t,abs(n.x)<0.03 && abs(n.y-0.866)<0.03 && abs(n.z+0.5)<0.03,"+Y of the map is up the image on both halves, at %v: %v",at,n.xyz)
    }
    scene_given(r,{{object_id=1,mesh=mesh,transform=scale_matrix(2),material=1,tint={1,1,1}}},nil,{},{})
    frames(t, &f,OVERHEAD,2)
    left,mirrored:=read_normal(t,&f,OVERHEAD,left_half),read_normal(t,&f,OVERHEAD,right_half)
    testing.expectf(t,abs(left.x-0.5)<0.03 && abs(mirrored.x+0.5)<0.03 && abs(left.z)<0.03 && abs(mirrored.z)<0.03,"+X of the map follows u: %v and %v",left.xyz,mirrored.xyz)
    testing.expectf(t,rhi.device_validation_errors(f.device)==0,"validation: %s",rhi.device_validation_message(f.device))
}


// The colors two instances of one mesh are given are drawn over it at every
// level of detail the view chooses, each instance with its own.
@(test)
gpu_instances_of_one_mesh_draw_their_own_colors_at_every_level :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	CELLS :: 48
	vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	for z in 0 ..= CELLS {for x in 0 ..= CELLS {
		u, v := f32(x) / CELLS, f32(z) / CELLS
		p := Vec3{(u - 0.5) * 0.8, 0.05 * math.sin(f32(x) * 0.7) * math.cos(f32(z) * 0.5), (v - 0.5) * 0.8}
		append(&vertices, asset.Vertex{position = p, normal = mm.normal_pack({0, 1, 0}), uv = {u, v}, color = 0xffffffff, tangent = mm.tangent_pack({1, 0, 0}, 1)})
	}}
	for z in 0 ..< u32(CELLS) {for x in 0 ..< u32(CELLS) {
		a := z * (CELLS + 1) + x
		append(&indices, a, a + CELLS + 1, a + 1, a + 1, a + CELLS + 1, a + CELLS + 2)
	}}
	g: asset.Mesh_Geometry
	if !testing.expect(t, asset.mesh_build_dag({vertices = vertices[:]}, indices[:], &g, context.temp_allocator)) {return}
	materials_set(r, {DEFAULT_MATERIAL})
	mesh, added := mesh_add_geometry(r, g, {1})
	if !testing.expect(t, added && r.scene.meshes[mesh].level_count > 1, "a mesh of levels") {return}
	count := r.scene.meshes[mesh].vertex_count
	red := make([]u32, count, context.temp_allocator)
	blue := make([]u32, count, context.temp_allocator)
	for &color in red {color = 0xff0000ff}
	for &color in blue {color = 0xffff0000}
	reds, made_red := colors_load(r, red)
	blues, made_blue := colors_load(r, blue)
	if !testing.expect(t, made_red && made_blue) {return}
	left, right := Mat4(1), Mat4(1)
	left[0, 3], right[0, 3] = -0.5, 0.5
	scene_given(r, {{object_id = 1, mesh = mesh, transform = left, tint = 1}, {object_id = 2, mesh = mesh, transform = right, tint = 1}}, nil, {}, {})
	testing.expect(t, scene_set_instance_colors(r, 0, reds) && scene_set_instance_colors(r, 1, blues))
	clusters: [2]u32
	// Every level at 0 pixels of error, the coarsest at 100.
	for error, at in ([2]f32{0, 100}) {
		settings := r.settings
		settings.lod_error_pixels = error
		testing.expect(t, renderer_apply_settings(r, settings))
		frames(t, &f, OVERHEAD, 4)
		clusters[at] = r.stats.visible_kinds[.Static].clusters
		testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {-0.5, 0, 0}), {255, 0, 0, 0}, 3), "the left instance shows its red at %v pixels: %v", error, read_albedo(t, &f, OVERHEAD, {-0.5, 0, 0}))
		testing.expectf(t, near_bytes(read_albedo(t, &f, OVERHEAD, {0.5, 0, 0}), {0, 0, 255, 0}, 3), "the right instance shows its blue at %v pixels: %v", error, read_albedo(t, &f, OVERHEAD, {0.5, 0, 0}))
	}
	testing.expectf(t, clusters[1] < clusters[0], "a coarser level is drawn: %d clusters, %d at level 0", clusters[1], clusters[0])
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// ---------------------------------------------------------------- subsurface

// A white surface whose base spreads all its diffuse light under it sends
// back all of a white sky, as without the subsurface: the spread neither
// adds nor loses light.
@(test)
material_subsurface_keeps_a_white_furnace :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 32, 32, layer_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	skin := DEFAULT_MATERIAL
	skin.base_color = {1, 1, 1}
	skin.roughness = 0.5
	// As wide as a subsurface spreads: a few pixels of the view.
	skin.subsurface = {weight = 1, color = {1, 0.5, 0.25}, radius = asset.MATERIAL_SUBSURFACE_RADIUS_MAX}
	materials_set(r, {skin})
	quad := ground_quad(r)
	for view in ([2]Camera{OVERHEAD, OBLIQUE}) {
		camera := view
		camera.cinematic = true
		seen := sky_albedo(t, &f, quad, 1, camera)
		testing.expectf(t, abs(seen.x - 1) < 0.02 && abs(seen.y - 1) < 0.02 && abs(seen.z - 1) < 0.02, "from %v: %v", camera.position, seen)
	}
	testing.expect(t, r.targets.subsurface[0] != 0 && r.targets.subsurface[1] != 0, "the subsurface passes ran")
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A sphere of radius 1, its tangents along its turn about y.
@(private = "file")
unit_sphere :: proc(r: ^Renderer) -> Mesh_Handle {
	RINGS, SEGMENTS :: 48, 96
	vertices := make([dynamic]Mesh_Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	for i in 0 ..= RINGS {
		polar := math.PI * f32(i) / RINGS
		for j in 0 ..= SEGMENTS {
			turn := 2 * math.PI * f32(j) / SEGMENTS
			n := Vec3{math.sin(polar) * math.cos(turn), math.cos(polar), math.sin(polar) * math.sin(turn)}
			append(&vertices, Mesh_Vertex{position = n, normal = n, tangent = {-math.sin(turn), 0, math.cos(turn), 1}, uv = {f32(j) / SEGMENTS, f32(i) / RINGS}, color = {1, 1, 1}})
		}
	}
	for i in 0 ..< RINGS {
		for j in 0 ..< SEGMENTS {
			a := u32(i * (SEGMENTS + 1) + j)
			b := a + SEGMENTS + 1
			append(&indices, a, a + 1, b, a + 1, b + 1, b)
		}
	}
	mesh, _ := mesh_add(r, vertices[:], indices[:])
	return mesh
}

// A sphere 6 cm wide lit from its side by the sun alone, with no sky: with a
// subsurface 5 mm wide, light spreads over its terminator into the half the
// sun does not reach, which without it is black. A subsurface of weight 0
// draws every pixel as none does.
@(test)
material_subsurface_spreads_light_over_the_terminator :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 128, 128, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	plain := DEFAULT_MATERIAL
	plain.base_color = {0.8, 0.8, 0.8}
	plain.roughness = 0.6
	skin, none := plain, plain
	skin.subsurface = {weight = 1, color = {1, 1, 1}, radius = 0.005}
	none.subsurface = {weight = 0, color = {1, 0.5, 0.25}, radius = 0.005}
	warm := skin
	warm.subsurface.color = {1, 0.5, 0.25}
	materials_set(r, {plain, skin, none, warm})
	sphere := unit_sphere(r)
	RADIUS :: f32(0.03)
	camera := Camera{position = {0, 0, 0.12}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 30, near = 0.01, far = 10, exposure = UNIT_EXPOSURE}
	camera.cinematic = true
	sun := Sun_Desc{direction = {1, 0, 0}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}
	ALL :: 128 * 128 * 4
	seen :: proc(t: ^testing.T, f: ^Fixture, sphere: Mesh_Handle, material: Material_Handle, camera: Camera, sun: Sun_Desc) -> []f16 {
		r := f.renderer
		scene_given(r, {{object_id = 1, mesh = sphere, transform = scale_matrix(RADIUS), material = material, tint = {1, 1, 1}}}, nil, sun, {})
		frames(t, f, camera, 3)
		rhi.device_wait_idle(f.device)
		values := make([]f16, ALL, context.temp_allocator)
		testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, values)), rhi.device_error(f.device))
		return values
	}
	at :: proc(r: ^Renderer, values: []f16, camera: Camera, world: Vec3) -> f32 {
		p := target_pixel(r, camera, world)
		return f32(values[(p.y * int(r.targets.width) + p.x) * 4 + 1])
	}
	// 1.5 mm on each side of the terminator, on the side facing the camera.
	across := f32(0.0015)
	dark := Vec3{-across, 0, math.sqrt(RADIUS * RADIUS - across * across)}
	lit := Vec3{across, 0, dark.z}
	game := camera
	game.cinematic = false
	wrapped := seen(t, &f, sphere, 4, game, sun)
	p := target_pixel(r, game, dark)
	i := (p.y * int(r.targets.width) + p.x) * 4
	rgb := Vec3{f32(wrapped[i]), f32(wrapped[i+1]), f32(wrapped[i+2])}
	testing.expectf(t, rgb.r > rgb.g && rgb.g > rgb.b && rgb.b >= 0,
		"longer scattering radii carry more light past the terminator: %v", rgb)
	testing.expect(t, r.targets.subsurface == {}, "the wrapped lobe needs no screen targets")
	without := seen(t, &f, sphere, 1, camera, sun)
	with := seen(t, &f, sphere, 2, camera, sun)
	testing.expect(t, r.targets.subsurface[0] != 0, "the subsurface passes ran")
	lit_without, dark_without := at(r, without, camera, lit), at(r, without, camera, dark)
	dark_with := at(r, with, camera, dark)
	testing.expectf(t, lit_without > 0 && dark_without < lit_without * 0.01, "without a subsurface the side the sun does not reach is black: %v against %v", dark_without, lit_without)
	testing.expectf(t, dark_with > lit_without * 0.1, "the subsurface spreads light past the terminator: %v against %v lit", dark_with, lit_without)
	weightless := seen(t, &f, sphere, 3, camera, sun)
	differ := 0
	for v, i in weightless {if v != without[i] {differ += 1}}
	testing.expectf(t, differ == 0, "a subsurface of weight 0 draws as none: %d values differ", differ)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Half the emitter is still above the surface when its centre crosses the horizon.
@(test)
material_subsurface_keeps_local_lights_continuous_at_grazing_incidence :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	skin := DEFAULT_MATERIAL
	skin.base_color = {0.8, 0.8, 0.8}
	skin.subsurface = {weight = 0.5, color = {1, 0.5, 0.25}, radius = 0.005}
	materials_set(r, {skin})
	quad := ground_quad(r, 1)
	camera := Camera{position = {0, 1, 0}, forward = {0, -1, 0}, up = {0, 0, -1},
	                 near = 0.05, far = 10, fov_y = 30, exposure = UNIT_EXPOSURE}
	for lamp, i in ([]Light_Desc{
		{radius = 0.45},
		{axis = {0, 1, 0}, length = 0.8, radius = 0.1},
		{axis = {0, 0, 1}, direction = {-1, 0, 0}, size = {1, 1}},
	}) {
		light := lamp
		light.color, light.intensity, light.range, light.shadowless = 1, math.PI, 10, true
		values: [2]f32
		for y, j in ([2]f32{-0.001, 0.001}) {
			light.position = {1, y, 0}
			scene_given(r, {{object_id = 1, mesh = quad, transform = scale_matrix(1),
			                 material = 1, tint = 1}}, {light}, {}, {})
			frames(t, &f, camera, 3)
			values[j] = target_at(t, &f, r.targets.display, camera, {}).r
		}
		testing.expectf(t, values[0] > 0 && abs(values[1]-values[0]) < 0.10*values[0],
			"lamp %d, 2 mm across its horizon: %v", i, values)
	}
	testing.expect(t, rhi.device_validation_errors(f.device) == 0,
	               rhi.device_validation_message(f.device))
}

// Only a cinematic shot with a subsurface in sight needs the diffusion targets.
@(test)
material_subsurface_costs_nothing_while_none_is_in_sight :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 32, 32, layer_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	fixture_reads(r, {.Normal})
	coated, skin := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	coated.coat.weight = 1
	skin.subsurface = {weight = 1, color = {1, 0.5, 0.25}, radius = 0.01}
	materials_set(r, {coated, skin})
	quad := ground_quad(r)
	rhi.timestamps_want(f.device, true)
	defer rhi.timestamps_want(f.device, false)
	timed :: proc(r: ^Renderer) -> (ran, measured: bool) {
		timings: []rhi.Gpu_Timing
		timings, _, measured = rhi.frame_timings(r.device)
		for timing in timings {ran ||= timing.name == "subsurface"}
		return
	}
	floor := Instance_Desc{object_id = 1, mesh = quad, transform = scale_matrix(12), material = 1, tint = {1, 1, 1}}
	away := Instance_Desc{object_id = 2, mesh = quad, transform = linalg.matrix4_translate_f32({500, 0, 500}), material = 2, tint = {1, 1, 1}}
	scene_given(r, {floor, away}, nil, {}, {sky = {1, 1, 1}})
	shot := OVERHEAD
	shot.cinematic = true
	frames(t, &f, shot, 4)
	testing.expect(t, r.targets.normal != 0, "the coat is drawn with its layers")
	testing.expect(t, r.targets.subsurface == {}, "no target of the subsurface is made while none is in sight")
	ran, measured := timed(r)
	testing.expect(t, !ran, "no subsurface pass runs while none is in sight")
	away.transform = scale_matrix(4)
	scene_given(r, {floor, away}, nil, {}, {sky = {1, 1, 1}})
	frames(t, &f, OVERHEAD, 4)
	testing.expect(t, r.targets.subsurface == {}, "gameplay does not allocate diffusion targets")
	_, plan := view_plan(r, 0, true)
	plan.custom_uses -= {.Normal}
	frames(t, &f, shot, 4)
	testing.expect(t, r.targets.subsurface[0] != 0 && r.targets.subsurface[1] != 0, "the first subsurface in sight makes its targets")
	testing.expect(t, r.targets.normal == 0, "skin and coat shade directly")
	if ran, measured = timed(r); measured {testing.expect(t, ran, "and runs its passes")}
	frames(t, &f, OVERHEAD, 4)
	if ran, measured = timed(r); measured {testing.expect(t, !ran, "the shot ended")}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// ---------------------------------------------------------------- stylized

// Ground under a white sky and a sun at a cosine of 0.894, part of it in the
// shadow of a board above it, drawn as a Lambert reflector, as stylized with
// a terminator narrower than that cosine, and as unlit. In the sun, the
// stylized ground takes the sun whole where Lambert takes its cosine; in the
// shadow of the board, which the maps of the sun cast, it takes what Lambert
// takes of the sky by its shade, channel by channel; a Surface program that
// gives the same look draws the same. The unlit ground shows its emission
// alike in both. A local light reaches it across its terminator as the sun
// does, and its metallic, which it has no lobe for, leaves its base color whole.
@(test)
material_stylized_takes_the_sun_whole_and_the_sky_by_its_shade :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 128, 128, layer_settings(), programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	lambert := DEFAULT_MATERIAL
	lambert.base_color = {0.8, 0.8, 0.8}
	lambert.specular_factor = 0
	stylized, unlit := lambert, lambert
	stylized.stylized = {enabled = true, softness = 0.2, shade = {0.5, 0.25, 1}}
	unlit.base_color, unlit.unlit, unlit.emission = {0, 0, 0}, true, {0.3, 0.3, 0.3}
	painted := lambert
	if program := program_find(r, "Painted", .Surface); testing.expect(t, program != nil, "the tests have the Painted program") {
		painted.program_id = program.id
		painted.custom_params = program_defaults(program)
	}
	stylized_metal, painted_metal := stylized, painted
	stylized_metal.metallic, painted_metal.metallic = 1, 1
	materials_set(r, {lambert, stylized, unlit, painted, stylized_metal, painted_metal})
	quad := ground_quad(r)
	toward := linalg.normalize(Vec3{1, 2, 0})
	sun := Sun_Desc{direction = toward, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}
	// The board covers x and z within 0.25 at a height of 0.5: its shadow falls 0.25 towards -x.
	board := Instance_Desc{object_id = 2, mesh = quad, transform = linalg.matrix4_translate_f32({0, 0.5, 0}) * scale_matrix(0.5), material = 1, tint = {1, 1, 1}}
	shadowed, lit := Vec3{-0.4, 0, 0}, Vec3{0.6, 0, 0}
	seen :: proc(t: ^testing.T, f: ^Fixture, quad: Mesh_Handle, board: Instance_Desc, material: Material_Handle, sun: Sun_Desc, at: [2]Vec3) -> (shadowed, lit: Vec3) {
		r := f.renderer
		scene_given(r, {{object_id = 1, mesh = quad, transform = scale_matrix(12), material = material, tint = {1, 1, 1}}, board}, nil, sun, {sky = {1, 1, 1}})
		frames(t, f, OVERHEAD, 4)
		// A program draws its row until its pipelines are made.
		for renderer_pipelines_pending(r) > 0 {
			renderer_pipelines_wait(r)
			frames(t, f, OVERHEAD, 4)
		}
		return target_at(t, f, r.targets.display, OVERHEAD, at[0]), target_at(t, f, r.targets.display, OVERHEAD, at[1])
	}
	near :: proc(a, b, tolerance: f32) -> bool {return abs(a - b) <= tolerance * max(abs(b), 1e-3)}
	cosine := linalg.dot(toward, Vec3{0, 1, 0})
	lambert_dark, lambert_lit := seen(t, &f, quad, board, 1, sun, {shadowed, lit})
	stylized_dark, stylized_lit := seen(t, &f, quad, board, 2, sun, {shadowed, lit})
	unlit_dark, unlit_lit := seen(t, &f, quad, board, 3, sun, {shadowed, lit})
	painted_dark, painted_lit := seen(t, &f, quad, board, 4, sun, {shadowed, lit})
	stylized_metal_dark, stylized_metal_lit := seen(t, &f, quad, board, 5, sun, {shadowed, lit})
	painted_metal_dark, painted_metal_lit := seen(t, &f, quad, board, 6, sun, {shadowed, lit})
	testing.expect(t, r.targets.normal == 0, "the stylized ground shades its layers in registers")
	sunlit := lambert_lit.y - lambert_dark.y
	testing.expectf(t, near(sunlit, 0.8 * cosine, 0.03), "Lambert takes the cosine of the sun: %v, %v expected", sunlit, 0.8 * cosine)
	testing.expectf(t, near(stylized_lit.y - stylized_dark.y, 0.8, 0.03), "the stylized ground takes the sun whole: %v", stylized_lit.y - stylized_dark.y)
	testing.expectf(t, lambert_dark.y > 0.05 && lambert_dark.y < lambert_lit.y * 0.6, "the board shadows the ground: %v against %v", lambert_dark, lambert_lit)
	shade := Vec3{0.5, 0.25, 1}
	for c in 0 ..< 3 {
		testing.expectf(t, near(stylized_dark[c], lambert_dark[c] * shade[c], 0.04), "in the shadow it takes the sky by its shade, channel %d: %v against %v", c, stylized_dark, lambert_dark)
	}
	for c in 0 ..< 3 {
		testing.expectf(t, near(painted_dark[c], stylized_dark[c], 0.02) && near(painted_lit[c], stylized_lit[c], 0.02), "a program that gives the same look draws the same, channel %d: %v and %v against %v and %v", c, painted_dark, painted_lit, stylized_dark, stylized_lit)
	}
	for c in 0 ..< 3 {
		testing.expectf(t, near(unlit_dark[c], 0.3, 0.02) && near(unlit_lit[c], 0.3, 0.02), "the unlit ground shows its emission alone, channel %d: %v and %v", c, unlit_dark, unlit_lit)
	}
	for c in 0 ..< 3 {
		testing.expectf(t, near(stylized_metal_dark[c], stylized_dark[c], 0.02) && near(stylized_metal_lit[c], stylized_lit[c], 0.02), "a metallic stylized ground keeps its base color, channel %d: %v and %v against %v and %v", c, stylized_metal_dark, stylized_metal_lit, stylized_dark, stylized_lit)
		testing.expectf(t, near(painted_metal_dark[c], stylized_dark[c], 0.02) && near(painted_metal_lit[c], stylized_lit[c], 0.02), "a metallic program ground keeps its base color, channel %d: %v and %v against %v and %v", c, painted_metal_dark, painted_metal_lit, stylized_dark, stylized_lit)
	}
	// A point light 0.6 m over the origin meets the ground at x 0.6 at a cosine
	// of 0.707, past the terminator: the stylized ground takes it whole.
	lamp := Light_Desc{position = {0, 0.6, 0}, color = {1, 1, 1}, intensity = 4 * math.PI, range = 30, indirect = 1, scattering = 1}
	lamped :: proc(t: ^testing.T, f: ^Fixture, quad: Mesh_Handle, material: Material_Handle, lamp: Light_Desc) -> Vec3 {
		scene_given(f.renderer, {{object_id = 1, mesh = quad, transform = scale_matrix(12), material = material, tint = {1, 1, 1}}}, {lamp}, {}, {})
		frames(t, f, OVERHEAD, 4)
		for renderer_pipelines_pending(f.renderer) > 0 {
			renderer_pipelines_wait(f.renderer)
			frames(t, f, OVERHEAD, 4)
		}
		return target_at(t, f, f.renderer.targets.display, OVERHEAD, {0.6, 0, 0})
	}
	lambert_lamp := lamped(t, &f, quad, 1, lamp)
	stylized_lamp := lamped(t, &f, quad, 2, lamp)
	painted_lamp := lamped(t, &f, quad, 4, lamp)
	testing.expectf(t, lambert_lamp.y > 0.01, "the lamp lights the Lambert ground: %v", lambert_lamp)
	testing.expectf(t, near(stylized_lamp.y, lambert_lamp.y * math.SQRT_TWO, 0.05), "the stylized ground takes the lamp whole: %v against Lambert %v", stylized_lamp, lambert_lamp)
	testing.expectf(t, near(painted_lamp.y, stylized_lamp.y, 0.02), "a program that gives the same look takes the lamp the same: %v against %v", painted_lamp, stylized_lamp)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// An anisotropic metal reads the light around it along its bent reflection
// with the probe volume as without it: under a sky lit only behind the
// camera, the lobe stretched towards the camera shows it, and the one
// stretched across shows the dark sky ahead, whether the composition takes
// the light of the probes at each pixel or gathered at the points of the
// contact occlusion.
@(test)
material_anisotropy_keeps_its_bent_reflection_with_the_probe_volume :: proc(t: ^testing.T) {
	f: Fixture
	settings := material_settings()
	settings.gi_enabled = true
	if !fixture_init(t, &f, 64, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// Lit where z > 0 (u above a half): behind a camera that looks towards -z.
	WIDE, TALL :: 32, 16
	image: [WIDE * TALL * 4]u8
	for y in 0 ..< TALL {
		for x in WIDE / 2 ..< WIDE {for c in 0 ..< 4 {image[(y * WIDE + x) * 4 + c] = 255}}
		for x in 0 ..< WIDE / 2 {image[(y * WIDE + x) * 4 + 3] = 255}
	}
	sky, added := texture_add(r, {pixels = image[:], width = WIDE, height = TALL, name = "behind"})
	testing.expect(t, added, r.error)
	across, along := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	across.base_color, across.metallic, across.roughness = {1, 1, 1}, 1, 0.3
	across.anisotropy.amount = 1
	along = across
	along.anisotropy.rotation = math.PI / 2
	materials_set(r, {across, along})
	quad := ground_quad(r)
	shown :: proc(t: ^testing.T, f: ^Fixture, quad: Mesh_Handle, material: Material_Handle, sky: Texture_Handle) -> f32 {
		scene_given(f.renderer, {{object_id = 1, mesh = quad, transform = scale_matrix(20), material = material, tint = {1, 1, 1}}}, nil, {}, {sky = {1, 1, 1}, sky_texture = sky})
		frames(t, f, OBLIQUE, 48)
		return target_at(t, f, f.renderer.targets.display, OBLIQUE, {}).y
	}
	probed_across, probed_along := shown(t, &f, quad, 1, sky), shown(t, &f, quad, 2, sky)
	settings.gi_enabled = false
	testing.expect(t, renderer_apply_settings(r, settings))
	sky_across, sky_along := shown(t, &f, quad, 1, sky), shown(t, &f, quad, 2, sky)
	testing.expectf(t, sky_along > sky_across * 3, "without the volume the lobe stretched towards the camera shows the sky behind it: %v against %v", sky_along, sky_across)
	testing.expectf(t, probed_along > probed_across * 3, "with the volume too: %v against %v", probed_along, probed_across)
	testing.expectf(t, abs(probed_along - sky_along) < sky_along * 0.35, "as bright: %v against %v", probed_along, sky_along)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The yellow ground with red lines every metre that the chunks of the tests
// show, by its program, over a blue row; what stands on it, which glows with
// the color of the ground under it, or blue where the ground keeps none; and a
// ground all red.
@(private = "file")
ground_materials :: proc(t: ^testing.T, r: ^Renderer) -> bool {
	grid, grounded := program_find(r, "Grid", .Surface), program_find(r, "Grounded", .Surface)
	if !testing.expect(t, grid != nil && grounded != nil, "the tests have the Grid and Grounded programs") {return false}
	soil, grass := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	soil.base_color = {0, 0, 1}
	soil.program_id = grid.id
	soil.custom_params = program_defaults(grid)
	testing.expect(t, program_parameter_set(&soil.custom_params, program_parameter(grid, "color"), {0.9, 0.9, 0.05, 0}))
	testing.expect(t, program_parameter_set(&soil.custom_params, program_parameter(grid, "line_color"), {0.9, 0.05, 0.05, 0}))
	grass.program_id = grounded.id
	grass.custom_params = program_defaults(grounded)
	clay := soil
	testing.expect(t, program_parameter_set(&clay.custom_params, program_parameter(grid, "color"), {0.9, 0.05, 0.05, 0}))
	materials_set(r, {soil, grass, clay})
	return true
}

// A square of `size` metres on the ground whose lowest corner is at low.
@(private = "file")
ground_square :: proc(low: [2]f32, size, height: f32) -> Mat4 {
	m := scale_matrix(size)
	m[0, 3], m[1, 3], m[2, 3] = low.x + size / 2, height, low.y + size / 2
	return m
}

@(private = "file")
ground_texels :: proc(t: ^testing.T, f: ^Fixture, slot: int) -> [][4]u8 {
	texels := make([][4]u8, GROUND_TEXELS * GROUND_TEXELS, context.temp_allocator)
	rhi.device_wait_idle(f.device)
	testing.expect(t, rhi.texture_read(f.device, f.renderer.ground.slots[slot].texture, ([^]u8)(raw_data(texels))[:len(texels) * 4]), rhi.device_error(f.device))
	return texels
}

// The texel of a sample of a chunk holds the ground at that sample: a line of
// the ground every ten samples falls on every tenth texel, and two chunks hold
// the same along the edge they share. Where the instance of a chunk has no
// ground the texels cover nothing. What reads the color takes the ground under
// it over a chunk, across the edge of two, and its fallback over a hole of one
// and where no chunk is. In a cave each floor over another gives its own color
// to what stands on it, also to what of that reaches into the slab over it.
// With the rays of either tracer.
@(test)
the_color_of_the_ground_is_baked_on_its_samples_and_read_with_a_fallback :: proc(t: ^testing.T) {
	for mode in ([]Trace_Mode{.Auto, .Software}) {ground_baked_and_read(t, mode)}
}

@(private = "file")
ground_baked_and_read :: proc(t: ^testing.T, mode: Trace_Mode) {
	f: Fixture
	settings := material_settings()
	settings.trace_mode = mode
	if !fixture_init(t, &f, 64, 64, settings, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	if !ground_materials(t, r) {return}
	quad := ground_quad(r)
	SIZE :: f32(25.5) // a sample every 0.1 m
	// Two chunks side by side along x, and a third behind the first whose mesh is a quarter of it.
	chunks := [][2]f32{{0, 0}, {SIZE, 0}, {0, SIZE}}
	Spot :: struct {at: [2]f32, ground: bool}
	spots := []Spot{{{7.5, 7.5}, true}, {{SIZE + 7.5, 3.5}, true}, {{SIZE, 12.5}, true}, {{4.5, SIZE + 4.5}, true}, {{20.5, SIZE + 20.5}, false}, {{-9.5, -9.5}, false}}
	instances := make([dynamic]Instance_Desc, context.temp_allocator)
	for low, i in chunks {append(&instances, Instance_Desc{object_id = u64(i + 1), mesh = quad, transform = ground_square(low, SIZE / 2 if i == 2 else SIZE, 0), material = 1, tint = {1, 1, 1}})}
	for spot, i in spots {append(&instances, Instance_Desc{object_id = u64(i + 10), mesh = quad, transform = ground_square(spot.at - 0.2, 0.4, 0.5), material = 2, tint = {1, 1, 1}})}
	// Under them, over one square, the floors of two slabs of 8 m: yellow at -20 m, and at -10 m red over a quarter of it.
	SLAB :: f32(8)
	floors := [2]f32{-20, -10}
	first_floor := len(instances)
	for y, i in floors {append(&instances, Instance_Desc{object_id = u64(i + 30), mesh = quad, transform = ground_square(chunks[0], SIZE if i == 0 else SIZE / 2, y), material = 1 if i == 0 else 3, tint = {1, 1, 1}})}
	// The last in the slab of the red floor, past it: what reaches out of the slab under.
	Stand :: struct {x, y: f32, red: bool}
	stands := []Stand{{4.5, -19.5, false}, {7.5, -9.5, true}, {20.5, -15.5, false}}
	for stand, i in stands {append(&instances, Instance_Desc{object_id = u64(i + 40), mesh = quad, transform = ground_square({stand.x - 0.2, 4.3}, 0.4, stand.y), material = 2, tint = {1, 1, 1}})}
	testing.expect(t, scene_given(r, instances[:], nil, {}, {}), r.error)
	for low, i in chunks {testing.expect(t, ground_chunk_set(r, 0, {place = {low = {low.x, 0, low.y}}, instance = u32(i), size = SIZE, revision = 1}), r.error)}
	for y, i in floors {testing.expect(t, ground_chunk_set(r, 0, {place = {low = {0, -24 + SLAB * f32(i), 0}, height = SLAB}, instance = u32(first_floor + i), size = SIZE, revision = 1}), r.error)}
	frames(t, &f, OVERHEAD, 8)
	g := &r.ground
	for slot, i in g.slots[:len(chunks) + len(floors)] {testing.expectf(t, slot.baked && !slot.stale, "chunk %d is baked: %v", i, slot)}
	first, beside, quarter := ground_texels(t, &f, 0), ground_texels(t, &f, 1), ground_texels(t, &f, 2)
	row := 5 * GROUND_TEXELS
	for k in 1 ..< 25 {
		on, off := first[row + 10 * k], first[row + 10 * k + 5]
		testing.expectf(t, int(on.g) + 20 < int(off.g) && on.a == 255 && off.a == 255, "sample %d is on a line and sample %d is not: %v, %v", 10 * k, 10 * k + 5, on, off)
	}
	for j in 0 ..< GROUND_TEXELS {
		a, b := first[j * GROUND_TEXELS + GROUND_TEXELS - 1], beside[j * GROUND_TEXELS]
		same := a.a == 255 && b.a == 255
		for channel in 0 ..< 3 {same &&= abs(int(a[channel]) - int(b[channel])) <= 2}
		if !testing.expectf(t, same, "row %d: the edge two chunks share holds %v in one and %v in the other", j, a, b) {break}
	}
	testing.expect_value(t, quarter[50 * GROUND_TEXELS + 50].a, 255)
	testing.expect_value(t, quarter[200 * GROUND_TEXELS + 200], [4]u8{})
	for spot in spots {
		camera := OVERHEAD
		camera.position = {spot.at.x, 2.5, spot.at.y}
		seen := screen_color(t, &f, camera, {spot.at.x, 0.5, spot.at.y})
		if spot.ground {
			testing.expectf(t, seen.g > 100 && seen.r > 100 && seen.b < 60, "over %v it shows the ground: %v", spot.at, seen)
		} else {
			testing.expectf(t, seen.b > 100 && seen.g < 40, "over %v it shows its fallback: %v", spot.at, seen)
		}
	}
	for stand in stands {
		at := [3]f32{stand.x, stand.y, 4.5}
		camera := OVERHEAD
		camera.position = {at.x, at.y + 2, at.z}
		seen := screen_color(t, &f, camera, at)
		testing.expectf(t, seen.r > 100 && seen.b < 60 && (seen.g < 60 if stand.red else seen.g > 100), "at %v m it shows the floor under it: %v", stand.y, seen)
	}
	// A chunk let go reads as no ground from the next frame.
	testing.expect(t, ground_chunk_remove(r, 0, {low = {0, 0, 0}}))
	camera := OVERHEAD
	camera.position = {7.5, 2.5, 7.5}
	seen := screen_color(t, &f, camera, {7.5, 0.5, 7.5})
	testing.expectf(t, seen.b > 100 && seen.g < 40, "over a chunk let go it shows its fallback: %v", seen)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// While the pipeline of the points of a program is made, its points read as
// the rows of their materials: a chunk is not baked from them. It waits, and
// holds what its program gives once the pipeline is there.
@(test)
the_color_of_the_ground_waits_for_the_pipelines_of_its_programs :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, material_settings(), desc = {pipeline_thread = true}, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	program_graphics_destroy(r)
	points_pipelines_destroy(r)
	if !ground_materials(t, r) {return}
	testing.expect(t, scene_given(r, {{object_id = 1, mesh = ground_quad(r), transform = ground_square({0, 0}, 25.5, 0), material = 1, tint = {1, 1, 1}}}, nil, {}, {}), r.error)
	testing.expect(t, ground_chunk_set(r, 0, {instance = 0, size = 25.5, revision = 1}), r.error)
	testing.expect(t, fixture_frame(&f, {camera = OVERHEAD}), r.error)
	slot := &r.ground.slots[0]
	testing.expectf(t, renderer_pipelines_pending(r) >= 1 && slot.stale && !slot.baked, "the chunk waits while %d pipelines are made: %v", renderer_pipelines_pending(r), slot^)
	for _ in 0 ..< 8 {
		if slot.baked {break}
		renderer_pipelines_wait(r)
		frames(t, &f, OVERHEAD, 2)
	}
	testing.expect(t, slot.baked && !slot.stale)
	texel := ground_texels(t, &f, 0)[125 * GROUND_TEXELS + 125]
	testing.expectf(t, texel.g > 150 && texel.b < 80 && texel.a == 255, "the chunk holds what its program gives, not its blue row: %v", texel)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The same emitter seen through the coat head-on and along it. Rotating the
// mesh turns its tangent from +X to +Z, so the coat tilts towards +Z.
@(test)
probe_rays_see_instance_emission_through_the_mapped_coat :: proc(t: ^testing.T) {
	f: Fixture
	settings := DEFAULT_SETTINGS
	settings.probe_grid, settings.probe_cascades, settings.probe_rays = 6, 1, 256
	if !fixture_init(t, &f, 64, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	texel := [4]u8{230, 128, 204, 255}
	texture, ok := texture_add(r, {pixels = texel[:], width = 1, height = 1, normal_map = true})
	if !testing.expect(t, ok, r.error) {return}
	coat := DEFAULT_MATERIAL
	coat.textures[.Coat_Normal] = texture
	coat.coat.weight, coat.coat.ior, coat.coat.color = 1, 1.25, {0.0625, 1, 1}
	materials_set(r, {coat})
	m := Mat4(1)
	m[0, 0], m[2, 2], m[0, 2], m[2, 0] = 0, 0, -20, 20
	m[1, 3] = -0.37 // no probe starts on the plane
	lamp := Instance_Desc{object_id = 1, mesh = ground_quad(r), material = 1,
	                      transform = m, tint = {1, 1, 1}, emission = {1, 1, 1}}
	if !testing.expect(t, scene_given(r, {lamp}, nil, {}, {}), r.error) {return}
	if !testing.expect(t, fixture_frame(&f, {camera = OVERHEAD}), r.error) {return}
	g := &r.ddgi
	rays := make([][4]f16, g.rays_per_probe * g.budget, context.temp_allocator)
	if !testing.expect(t, golden_read_texture(f.device, g.rays, mem.slice_data_cast([]u8, rays)), r.error) {return}
	// The nearest hit of each probe looks nearly straight down at the plane,
	// so its cosine against the mapped normal is near 0.6, not 1.
	front, grazing, down: int
	for row in 0 ..< g.budget {
		nearest, vertical := f32(1e4), f32(0)
		for ray in rays[row*g.rays_per_probe:][:g.rays_per_probe] {
			if ray.g <= 0 || ray.a <= 0 {continue}
			ratio := math.pow(f32(ray.r) / f32(ray.g), 5)
			if ratio > 0.23 && ratio < 0.26 {front += 1}
			if ratio > 0.09 && ratio < 0.11 {grazing += 1}
			if f32(ray.a) < nearest {nearest, vertical = f32(ray.a), ratio}
		}
		if nearest < 1e4 {
			down += 1
			testing.expectf(t, vertical > 0.12 && vertical < 0.21, "vertical coat transmission %v", vertical)
		}
	}
	testing.expectf(t, front > 0 && grazing > 0 && down > 0,
		"coat hits: %d front, %d grazing, %d vertical", front, grazing, down)
	testing.expect_value(t, rhi.device_validation_errors(f.device), 0)
}

// A row without a hair program must still select the unlayered specialization.
@(test)
material_hair_is_local_to_the_program :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.programs = {loaded = true, programs = {
		{id = 1, domain = .Surface, standard = true, layers = {.Hair}},
		{id = 2, domain = .Surface, standard = true},
	}}
	for c in ([]struct{program: u32, layers: asset.Material_Layers}{
		{0, {}}, {1, {.Hair}}, {2, {}}, {0, {}},
	}) {
		m := DEFAULT_MATERIAL
		m.program_id = c.program
		row := gpu_material(r, m)
		testing.expect_value(t, transmute(asset.Material_Layers)row.layers, c.layers)
	}
}

// Use the actual plugin generation when testing render and hair_fiber together.
@(test)
material_hair_separates_white_reflection_and_pigmented_paths :: proc(t: ^testing.T) {
	GENERATION :: #directory + "/../.mirai/test-shaders/hair_fiber"
	if !os.is_file(GENERATION + "/manifest.json") {
		fmt.println("skipped hair lighting: generate the plugins/hair_fiber/runtime test shaders first")
		return
	}
	assets, problem := shader_assets_load(GENERATION)
	if !testing.expect(t, problem == "", problem) {return}
	defer shader_assets_destroy(&assets)
	f: Fixture
	if !fixture_init(t, &f, 33, 33, layer_settings(), desc = {shaders = &assets}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	fixture_reads(r, {.Direct})
	quad := ground_quad(r)
	program := program_find(r, "Hair_Fiber", .Surface)
	if !testing.expect(t, program != nil && .Hair in program.layers) {return}
	// With scatter off, differences isolate R and TT. The remaining front lobe is TRT.
	Case :: struct {direction: Vec3, specular, backlit: f32, along_u: bool}
	cases := [?]Case{
		{{0, 1, 0.2}, 0, 0, false},
		{{0, 1, -0.1}, 1, 0, false},
		{{0, 1, -0.1}, 0, 0, false},
		{{0, -1, 0.05}, 0, 1, false},
		{{0, -1, 0.05}, 0, 0, false},
		{{0.6, 1, -0.1}, 1, 0, false},
		{{0.6, 1, -0.1}, 1, 0, true},
	}
	energy: [len(cases)]Vec3
	for c, i in cases {
		m := DEFAULT_MATERIAL
		m.base_color, m.specular_factor = {0.3, 0.06, 0.01}, c.specular
		m.program_id, m.custom_params = program.id, program_defaults(program)
		for param in ([]struct{name: string, value: f64}{
			{"secondary_weight", 0}, {"backscatter", f64(c.backlit)}, {"along_u", f64(u8(c.along_u))},
		}) {
			testing.expect(t, program_parameter_set(&m.custom_params,
				program_parameter(program, param.name), {param.value, 0, 0, 0}))
		}
		testing.expect(t, materials_set(r, {m}), r.error)
		sun := Sun_Desc{direction = linalg.normalize(c.direction), color = {1, 1, 1},
		                enabled = true, shadowless = true, illuminance = math.PI}
		testing.expect(t, scene_given(r, {{object_id = 1, mesh = quad, transform = scale_matrix(4),
		                               material = 1, tint = {1, 1, 1}}}, nil, sun, {}), r.error)
		frames(t, &f, OVERHEAD, 2)
		energy[i] = target_at(t, &f, r.targets.direct, OVERHEAD, {})
	}
	trt, reflection, tt := energy[0], energy[1]-energy[2], energy[3]-energy[4]
	testing.expectf(t, reflection.x > 0.01 && abs(reflection.x-reflection.z) < 0.01, "R %v", reflection)
	for tint in ([]Vec3{trt, tt}) {
		testing.expectf(t, tint.x > tint.y && tint.y > tint.z && tint.z > 0, "pigment %v", tint)
	}
	testing.expectf(t, energy[5].x > 2*energy[6].x, "cross-strand %v vs %v", energy[5], energy[6])
}
