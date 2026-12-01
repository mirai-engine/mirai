package mirai_render

import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"

@(private = "file")
expect_clean :: proc(t: ^testing.T, d: ^rhi.Device) {
	testing.expectf(t, rhi.device_validation_errors(d) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(d), rhi.device_validation_message(d))
}

// Unit cube centered at the origin with outward face normals (24 vertices).
// Every face spans the whole texture: u along the first tangent axis, v
// against the second one, so the top of the image is where that axis ends.
@(private = "file")
cube_mesh :: proc(albedo: Vec3 = {1, 1, 1}, material: Material_Handle = 0) -> ([24]Mesh_Vertex, [36]u32) {
	vertices: [24]Mesh_Vertex
	indices: [36]u32
	normals := [6]Vec3{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
	uv_corners := [4]Vec2{{0, 1}, {1, 1}, {1, 0}, {0, 0}}
	for n, face in normals {
		// Two tangent axes so that (u x v) == n for counter-clockwise winding.
		u := Vec3{n.y, n.z, n.x}
		v := linalg.cross(n, u)
		corners := [4]Vec3{n - u - v, n + u - v, n + u + v, n - u + v}
		for c, i in corners {vertices[face * 4 + i] = {position = c * 0.5, normal = n, uv = uv_corners[i], color = albedo, material = material}}
		base := u32(face * 4)
		quad := [6]u32{base, base + 1, base + 2, base, base + 2, base + 3}
		for q, i in quad {indices[face * 6 + i] = q}
	}
	return vertices, indices
}

@(private = "file")
trs :: proc(position, scale: Vec3) -> Mat4 {
	m := Mat4(1)
	m[0, 0], m[1, 1], m[2, 2] = scale.x, scale.y, scale.z
	m[0, 3], m[1, 3], m[2, 3] = position.x, position.y, position.z
	return m
}

@(private = "file")
project :: proc(r: ^Renderer, c: Camera, p: Vec3) -> [2]int {
	view, proj, _ := camera_matrices(c, f32(r.targets.width) / f32(r.targets.height))
	clip := (proj * view) * Vec4{p.x, p.y, p.z, 1}
	ndc := clip.xy / clip.w
	return {int((ndc.x * 0.5 + 0.5) * f32(r.targets.output_width)), int((0.5 - ndc.y * 0.5) * f32(r.targets.output_height))}
}

@(private = "file")
pixel :: proc(pixels: []u8, width: int, p: [2]int) -> [3]f32 {
	i := (p.y * width + p.x) * 4
	return {f32(pixels[i]), f32(pixels[i + 1]), f32(pixels[i + 2])}
}

@(private = "file")
Cube_Fixture :: struct {
	using base: Fixture,
	cube:       Mesh_Handle,
}

@(private = "file")
cube_fixture_init :: proc(t: ^testing.T, f: ^Cube_Fixture, width, height: u32, settings: Settings, programs := false, loc := #caller_location) -> bool {
	if !fixture_init(t, f, width, height, settings, programs = programs, loc = loc) {return false}
	vertices, indices := cube_mesh()
	handle, added := mesh_add(f.renderer, vertices[:], indices[:])
	testing.expect(t, added)
	f.cube = handle
	return true
}

@(private = "file")
test_settings :: proc() -> Settings {
	s := DEFAULT_SETTINGS
	return s
}

// What each mesh and each material of the last view cost: the copies and
// triangles it drew and the pixels each owns; a mesh out of the view or behind
// a wall costs the view nothing.
@(test)
render_tells_the_cost_of_a_view_by_mesh_and_material :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.taa = false
	width, height :: 128, 96
	if !cube_fixture_init(t, &f, width, height, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	red := DEFAULT_MATERIAL
	red.base_color = {1, 0, 0}
	testing.expect(t, materials_set(r, {red}), r.error)
	red_vertices, red_indices := cube_mesh(material = 1)
	red_cube, red_added := mesh_add(r, red_vertices[:], red_indices[:])
	vertices, indices := cube_mesh()
	apart, apart_added := mesh_add(r, vertices[:], indices[:])
	hidden, hidden_added := mesh_add(r, vertices[:], indices[:])
	if !testing.expect(t, red_added && apart_added && hidden_added, r.error) {return}
	_, refused := renderer_cost(r, context.temp_allocator)
	testing.expect(t, refused != "", "before a frame there is nothing to tell")
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), tint = 1},
		{object_id = 2, mesh = red_cube, transform = trs({-1.5, 0.5, 0}, 1), tint = 1},
		{object_id = 3, mesh = red_cube, transform = trs({0, 0.5, 0}, 1), tint = 1},
		{object_id = 4, mesh = red_cube, transform = trs({1.5, 0.5, 0}, 1), tint = 1},
		{object_id = 5, mesh = apart, transform = trs({0, 0.5, 60}, 1), tint = 1},
		{object_id = 6, mesh = f.cube, transform = trs({-3.45, 1, -2.5}, {4, 4, 0.2}), tint = 1},
		{object_id = 7, mesh = hidden, transform = trs({-4, 0.5, -4}, 1), tint = 1},
	}
	sun := Sun_Desc{direction = {0.4, 1, 0.3}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true}
	testing.expect(t, scene_given(r, instances, nil, sun, {sky = {0.3, 0.4, 0.6}}))
	camera := Camera{position = {0, 4, 7}, forward = {0, -4, -7}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	cost, problem := renderer_cost(r, context.temp_allocator)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect(t, len(cost.meshes) == len(r.scene.meshes) && len(cost.materials) == len(r.scene.materials))
	floor, cubes, away, behind := cost.meshes[f.cube], cost.meshes[red_cube], cost.meshes[apart], cost.meshes[hidden]
	testing.expect_value(t, floor.copies, 2)
	testing.expect_value(t, cubes.copies, 3)
	testing.expect_value(t, away, Cost_Row{})
	testing.expectf(t, behind == {}, "the view drew the cube behind the wall: %v", behind)
	testing.expectf(t, floor.triangles == 24 && cubes.triangles == 36 && floor.pixels > 0 && cubes.pixels > 0, "the floor %v, the cubes %v", floor, cubes)
	// The red cubes alone are of the red material.
	testing.expect_value(t, cost.materials[1], cubes)
	// Every pixel of the target is of one mesh and one material, or of the sky.
	mesh_pixels, material_pixels: u32
	for row in cost.meshes {mesh_pixels += row.pixels}
	for row in cost.materials {material_pixels += row.pixels}
	testing.expectf(t, mesh_pixels == material_pixels && mesh_pixels <= width * height, "pixels of the meshes %d, of the materials %d", mesh_pixels, material_pixels)
}

@(test)
render_culls_and_keeps_steady_frames_allocation_free :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	if !cube_fixture_init(t, &f, 64, 48, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, 0, 0}, {1, 1, 1}), tint = {0.8, 0.2, 0.2}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 0, 30}, {1, 1, 1}), tint = {0.2, 0.8, 0.2}}, // behind the camera
	}
	lights := []Light_Desc{{position = {1, 2, 1}, color = {1, 0.9, 0.8}, intensity = 10 * math.PI, range = 10, indirect = 1, scattering = 1}}
	scene_given(r, instances, lights, {direction = {0.3, 1, 0.2}, color = {1, 1, 1}, illuminance = 1 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.2, 0.3, 0.5}})
	camera := Camera{position = {0, 1, 5}, forward = {0, -1, -5}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	testing.expect_value(t, r.stats.copies, u32(1))
	testing.expect_value(t, r.stats.copies_drawn, u32(1))
	c := r.stats.commands
	testing.expectf(t, c.draws + c.indirect_records > 0 && c.dispatches > 0 && c.pipeline_binds > 0, "the frame counts what it recorded: %v", c)
	testing.expectf(t, r.stats.transient_bytes > 0 && r.stats.transient_bytes <= r.stats.transient_ring_bytes, "the frame took %d bytes of its ring of %d", r.stats.transient_bytes, r.stats.transient_ring_bytes)
	// The cull reports on the instance behind the camera without allocating.
	renderer_probe_set(r, 1)
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	{
		context.allocator = mem.tracking_allocator(&tracker)
		for _ in 0 ..< 4 {renderer_frame(r, {camera = camera})}
	}
	testing.expect_value(t, tracker.total_allocation_count, i64(0))
	rhi.device_wait_idle(f.device)
	renderer_stats_of_last_frame(r)
	behind, held := renderer_instance_inspect(r, 1)
	testing.expectf(t, held && behind.cull == .Frustum && behind.level == -1 && behind.distance > 25, "the cube behind the camera is out of its frustum: %v", behind)
	expect_clean(t, f.device)
}


@(test)
render_two_phase_occlusion_culls_without_popping :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.taa = false
	if !cube_fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	camera := Camera{position = {0, 1, 6}, forward = {0, 0, -6}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	hidden_cube := Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({0, 1, -2}, {0.5, 0.5, 0.5}), tint = {0, 0.9, 0}, emission = {0, 2, 0}}
	wall := Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 1, 2}, {6, 4, 0.2}), tint = {0.5, 0.5, 0.5}}
	sun := Sun_Desc{direction = {0.2, 1, 0.3}, color = {1, 1, 1}, illuminance = 1 * math.PI, enabled = true, indirect = 1, scattering = 1}
	scene_given(r, []Instance_Desc{wall, hidden_cube}, nil, sun, {sky = {0.2, 0.2, 0.2}})
	for _ in 0 ..< 5 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	testing.expectf(t, r.stats.copies == 2 && r.stats.copies_drawn == 1, "wall hides the cube: %d in sight, %d drawn", r.stats.copies, r.stats.copies_drawn)
	// What the cull did with each, as the inspection of an instance reads it back.
	probed :: proc(t: ^testing.T, f: ^Cube_Fixture, camera: Camera, instance: int) -> Instance_Inspect {
		renderer_probe_set(f.renderer, instance)
		for _ in 0 ..< rhi.MAX_FRAMES_IN_FLIGHT + 1 {testing.expect(t, renderer_frame(f.renderer, {camera = camera}), f.renderer.error)}
		rhi.device_wait_idle(f.device)
		renderer_stats_of_last_frame(f.renderer)
		found, held := renderer_instance_inspect(f.renderer, instance)
		testing.expect(t, held)
		return found
	}
	wall_seen, cube_seen := probed(t, &f, camera, 0), probed(t, &f, camera, 1)
	renderer_probe_set(r, -1)
	testing.expectf(t, wall_seen.cull == .None && wall_seen.level >= 0 && wall_seen.distance > 0, "the wall is drawn: %v", wall_seen)
	testing.expectf(t, cube_seen.cull == .Occluded && cube_seen.level == -1, "the cube is behind it: %v", cube_seen)
	// Move the wall away: phase 0 still rejects the cube with last frame's
	// pyramid, phase 1 must rescue it in this very frame.
	wall.transform = trs({20, 1, 2}, {6, 4, 0.2})
	scene_given(r, []Instance_Desc{wall, hidden_cube}, nil, sun, {sky = {0.2, 0.2, 0.2}})
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	rhi.device_wait_idle(f.device)
	pixels, w, _, ok := golden_capture(r)
	testing.expect(t, ok, r.error)
	if !ok {return}
	defer delete(pixels)
	cube := pixel(pixels, w, project(r, camera, {0, 1, -1.74}))
	testing.expectf(t, cube[1] > 150 && cube[0] < 120, "cube visible right after the occluder moved, got %v", cube)
	expect_clean(t, f.device)
}

@(test)
render_resize_and_settings_changes_stay_valid :: proc(t: ^testing.T) {
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 64, 48, test_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	lights := []Light_Desc{{position = {0, 2, 0}, color = {1, 1, 1}, intensity = 5 * math.PI, range = 8, indirect = 1, scattering = 1}, {position = {1, 2, 1}, color = {1, 0.5, 0.2}, intensity = 5 * math.PI, range = 8, indirect = 1, scattering = 1}}
	scene_given(r, []Instance_Desc{{object_id = 1, mesh = f.cube, transform = trs({0, 0, 0}, {4, 0.2, 4}), tint = {0.8, 0.8, 0.8}}}, lights, {}, {sky = {0.2, 0.3, 0.4}})
	camera := Camera{position = {0, 3, 4}, forward = {0, -3, -4}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	renderer_resize(r, 80, 60)
	testing.expect(t, !r.targets.taa_valid && !r.targets.hiz_valid, "histories restart after a resize")
	for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	settings := r.settings
	settings.resolution = 30
	testing.expect(t, renderer_apply_settings(r, settings))
	for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	testing.expect_value(t, r.targets.width, u32(40))
	renderer_resize(r, 64, 48)
	settings.resolution = 1080
	testing.expect(t, renderer_apply_settings(r, settings))
	scene_given(r, nil, nil, {}, {}) // empty scene
	for _ in 0 ..< 2 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	// A 2x (Retina) drawable: window resolution output, scene at the point resolution.
	renderer_resize(r, 128, 96, 2, 2)
	testing.expect(t, r.targets.output_width == 128 && r.targets.width == 64 && r.targets.height == 48)
	ui := []Ui_Vertex{{position = {0, 0, 0}, color = {1, 1, 1, 1}}, {position = {64, 0, 0}, color = {1, 1, 1, 1}}, {position = {0, 48, 0}, color = {1, 1, 1, 1}}}
	for _ in 0 ..< 2 {testing.expect(t, renderer_frame(r, {camera = camera, ui = {{vertices = ui}}}), r.error)}
	rhi.device_wait_idle(f.device)
	pixels, w, _, ok := golden_capture(r)
	testing.expect(t, ok && w == 128, r.error)
	if ok {
		defer delete(pixels)
		// The triangle covers the top-left quarter of the window in points.
		testing.expect(t, pixel(pixels, w, {10, 10})[0] > 250 && pixel(pixels, w, {120, 90})[0] < 250, "UI vertices are in points")
	}
	renderer_resize(r, 128, 96, 2, 1)
	testing.expect(t, r.targets.output_width==128 && r.targets.width==128 && r.targets.height==96, "Windows content scale keeps the scene at the drawable resolution")
	for _ in 0..<2 {testing.expect(t, renderer_frame(r,{camera=camera,ui={{vertices=ui}}}),r.error)}
	expect_clean(t, f.device)
}

@(test)
a_target_of_lines_scales_the_views_of_the_window_together :: proc(t:^testing.T) {
    f:Cube_Fixture
    settings:=test_settings()
    if !cube_fixture_init(t,&f,200,100,settings) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    scene_given(r,{{object_id=1,mesh=f.cube,transform=trs({0,0,0},{1,1,1}),tint={1,1,1}}},nil,{},{use_background=true})
    camera:=Camera{position={0,0,4},forward={0,0,-4},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE}
    target:=proc(t:^testing.T,r:^Renderer,settings:^Settings,lines:u32) {
        settings.resolution=lines
        testing.expect(t,renderer_apply_settings(r,settings^))
    }
    // A target over the lines of the window keeps a pixel per point.
    target(t,r,&settings,200)
    testing.expect(t,renderer_frame(r,{camera=camera}),r.error)
    testing.expect(t,r.targets.width==200 && r.targets.height==100)
    // Under them both sides shrink alike.
    target(t,r,&settings,50)
    testing.expect(t,renderer_frame(r,{camera=camera}),r.error)
    testing.expect(t,r.targets.width==100 && r.targets.height==50 && r.targets.output_width==200)
    // Views side by side span the height of the window, and share its scale.
    views:=[2]Frame_View{{camera=camera,rect={0,0,100,100}},{camera=camera,rect={100,0,100,100}}}
    for _ in 0..<2 {testing.expect(t,renderer_frame(r,{views=views[:]}),r.error)}
    for view in r.views[:2] {testing.expect(t,view.targets.width==50 && view.targets.height==50 && view.targets.output_width==100)}
    // Never below the least render scale.
    target(t,r,&settings,1)
    testing.expect(t,renderer_frame(r,{camera=camera}),r.error)
    testing.expect(t,r.targets.width==50 && r.targets.height==25)
    // Nor above a pixel per point on a 2x drawable.
    target(t,r,&settings,1000)
    renderer_resize(r,200,100,2,2)
    testing.expect(t,renderer_frame(r,{camera=camera}),r.error)
    testing.expect(t,r.targets.width==100 && r.targets.height==50)
    // Native, 0 lines: those the views span, a pixel per point.
    target(t,r,&settings,20)
    testing.expect(t,renderer_frame(r,{camera=camera}),r.error)
    testing.expect(t,r.targets.height==20)
    target(t,r,&settings,0)
    testing.expect(t,renderer_frame(r,{camera=camera}),r.error)
    testing.expect(t,r.targets.width==100 && r.targets.height==50)
}

// A settings change starts again only what was made with the fields that
// changed, in every view: the rest keeps its targets and histories.
@(test)
a_settings_change_starts_again_only_what_depends_on_it :: proc(t:^testing.T) {
    f:Cube_Fixture
    if !cube_fixture_init(t,&f,128,64,test_settings()) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    sun:=Sun_Desc{direction={0.2,1,0.1},color={1,1,1},illuminance=math.PI,enabled=true,indirect=1,scattering=1}
    scene_given(r,{{object_id=1,mesh=f.cube,transform=trs({0,0.5,0},{1,1,1}),tint={1,1,1}}},nil,sun,{})
    camera:=Camera{position={0,3,5},forward={0,-3,-5},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE}
    views:=[2]Frame_View{{camera=camera,rect={0,0,64,64}},{camera=camera,rect={64,0,64,64}}}
    Case :: struct {field:string,change:proc(s:^Settings),histories:bool}
    cases:=[]Case{
        {"geometry_detail",proc(s:^Settings) {s.geometry_detail=1},true},
        {"object_size",proc(s:^Settings) {s.object_size=4},true},
        {"wind_distance",proc(s:^Settings) {s.wind_distance=10},true},
    }
    for c in cases {
        for _ in 0..<4 {testing.expect(t,renderer_frame(r,{views=views[:]}),r.error)}
        before:=[2]rhi.Texture{r.views[0].targets.taa[0],r.views[1].targets.taa[0]}
        settings:=r.settings
        c.change(&settings)
        testing.expect(t,renderer_apply_settings(r,settings),r.error)
        for &view,i in r.views[:2] {
            kept:=view.targets.taa_valid
            testing.expectf(t,view.targets.taa[0]==before[i] && view.has_previous,"%s keeps the targets and the camera of view %d",c.field,i)
            testing.expectf(t,kept==c.histories,"%s: view %d keeps its histories: %v, not %v",c.field,i,kept,c.histories)
        }
    }
    expect_clean(t,f.device)
}

// Views of one size share the targets that live within the frame of each
// (targets_frame) and keep their own histories: each still shows what it sees.
// The window they cover keeps no scene of its own, and draws one again
// without them.
@(test)
views_of_one_size_share_the_targets_of_a_frame :: proc(t:^testing.T) {
    f:Cube_Fixture
    settings:=test_settings()
    settings.taa=true
    if !cube_fixture_init(t,&f,128,64,settings) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    scene_given(r,{
        {object_id=1,mesh=f.cube,transform=trs({-3,0,0},{2,2,2}),tint={1,0,0},emission={2,0,0}},
        {object_id=2,mesh=f.cube,transform=trs({3,0,0},{2,2,2}),tint={0,1,0},emission={0,2,0}},
    },nil,{direction={0.2,1,0.1},color={1,1,1},illuminance=math.PI,enabled=true,indirect=1,scattering=1},{use_background=true})
    cameras:=[2]Camera{
        {position={-3,0,4},forward={0,0,-4},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE},
        {position={3,0,4},forward={0,0,-4},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE},
    }
    window:=&r.main.targets
    testing.expect(t,renderer_frame(r,{camera=cameras[0]}),r.error)
    testing.expect(t,window.taa[0]!=0 && window.depth!=0,"a window without views draws its scene")
    views:=[2]Frame_View{{camera=cameras[0],rect={0,0,64,64}},{camera=cameras[1],rect={64,0,64,64}}}
    for _ in 0..<4 {testing.expect(t,renderer_frame(r,{views=views[:]}),r.error)}
    testing.expect(t,window.ldr!=0 && window.taa[0]==0 && window.hiz[0]==0 && window.depth==0,"the window its views cover holds only what shows them")
    pixels,w,_,ok:=renderer_capture(r)
    testing.expect(t,ok)
    if ok {
        for view,index in views {
            center:=pixel(pixels,w,{int(view.rect.x+view.rect.z/2),int(view.rect.y+view.rect.w/2)})
            testing.expectf(t,center[index]>150 && center[index]-center[1-index]>100,"view %d shows %v",index,center)
        }
        delete(pixels)
    }
    a,b:=&r.views[0].targets,&r.views[1].targets
    shared,own:=targets_frame(&a.frame),targets_frame(&b.frame)
    for texture,i in shared {
        testing.expectf(t,texture==own[i],"the views share target %d of the frame",i)
        for other in shared[:i] {testing.expectf(t,texture==0 || texture!=other,"target %d of the frame of a view is one of its own",i)}
    }
    testing.expect(t,a.albedo!=0 && a.taa[0]!=b.taa[0] && a.hiz[0]!=b.hiz[0],"each view keeps its histories")
    for _ in 0..<4 {testing.expect(t,renderer_frame(r,{camera=cameras[0]}),r.error)}
    pixels,w,_,ok=renderer_capture(r)
    testing.expect(t,ok)
    if ok {
        center:=pixel(pixels,w,{64,32})
        testing.expectf(t,center[0]>150 && center[0]-center[1]>100,"the window without views shows %v",center)
        delete(pixels)
    }
    expect_clean(t,f.device)
}

@(test)
split_screen_preserves_views_and_composes_global_ui :: proc(t:^testing.T) {
    f:Cube_Fixture
    settings:=test_settings()
    settings.taa=true
    if !cube_fixture_init(t,&f,129,97,settings) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    scene_given(r,{
        {object_id=1,mesh=f.cube,transform=trs({-3,0,0},{2,2,2}),tint={1,0,0},emission={2,0,0}},
        {object_id=2,mesh=f.cube,transform=trs({3,0,0},{2,2,2}),tint={0,1,0},emission={0,2,0}},
    },nil,{}, {use_background=true})
    cameras:=[2]Camera{
        {position={-3,0,4},forward={0,0,-4},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE},
        {position={3,0,4},forward={0,0,-4},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE},
    }
    ui_vertices:=[6]Ui_Vertex{
        {position={0,0,0},color={0,0,1,1}}, {position={129,0,0},color={0,0,1,1}}, {position={0,4,0},color={0,0,1,1}},
        {position={129,0,0},color={0,0,1,1}}, {position={129,4,0},color={0,0,1,1}}, {position={0,4,0},color={0,0,1,1}},
    }
    layers:=[]Ui_Layer{{vertices=ui_vertices[:]}}
    views:[VIEW_CAPACITY]Frame_View
    for index in 0..<2 {views[index]={disabled=true,rect={i32(129*index/2),0,i32(129*(index+1)/2-129*index/2),97}}}
    testing.expect(t,renderer_frame(r,{views=views[:2],ui=layers}),r.error)
    materials_set(r,{{base_color={1,1,1},roughness=0.7}})
    for count in 2..=4 {
        columns,rows:=2,count>2?2:1
        for index in 0..<count {
            x,y:=index%columns,index/columns
            left,top:=129*x/columns,97*y/rows
            views[index]={camera=cameras[index%2],rect={i32(left),i32(top),i32(129*(x+1)/columns-left),i32(97*(y+1)/rows-top)}}
        }
        frame:=Frame_Desc{views=views[:count],ui=layers}
        for _ in 0..<4 {testing.expect(t,renderer_frame(r,frame),r.error)}
        pixels,w,_,ok:=renderer_capture(r)
        testing.expect(t,ok)
        if ok {
            for view,index in views[:count] {
                center:=pixel(pixels,w,{int(view.rect.x+view.rect.z/2),int(view.rect.y+view.rect.w/2)})
                channel:=index%2
                testing.expectf(t,center[channel]>150 && center[channel]-center[1-channel]>100,"view %d shows %v",index,center)
            }
            testing.expect_value(t,pixel(pixels,w,{100,1}),[3]f32{0,0,255})
            if count==3 {testing.expect_value(t,pixel(pixels,w,{100,75}),[3]f32{})}
            delete(pixels)
        }
        for view,index in r.views[:count] {
            testing.expect(t,view.has_previous && view.targets.taa_valid)
            for other in 0..<index {testing.expect(t,view.targets.taa[0]!=r.views[other].targets.taa[0])}
        }
        tracker:mem.Tracking_Allocator
        mem.tracking_allocator_init(&tracker,context.allocator)
        {
            context.allocator=mem.tracking_allocator(&tracker)
            for _ in 0..<3 {testing.expect(t,renderer_frame(r,frame),r.error)}
        }
        testing.expect_value(t,tracker.total_allocation_count,i64(0))
        mem.tracking_allocator_destroy(&tracker)
    }
    testing.expect(t,renderer_apply_settings(r,settings))
    for _ in 0..<4 {testing.expect(t,renderer_frame(r,{views=views[:],ui=layers}),r.error)}
    for view in r.views {
        testing.expect(t,view.targets.taa_valid)
    }
    for &view in views {view.disabled=true}
    testing.expect(t,renderer_frame(r,{views=views[:],ui=layers}),r.error)
    empty_pixels,empty_width,_,empty_ok:=renderer_capture(r)
    testing.expect(t,empty_ok)
    if empty_ok {
        testing.expect_value(t,pixel(empty_pixels,empty_width,{32,24}),[3]f32{})
        testing.expect_value(t,pixel(empty_pixels,empty_width,{100,1}),[3]f32{0,0,255})
        delete(empty_pixels)
    }
    testing.expect(t,renderer_frame(r,{camera=cameras[0]}),r.error)
    testing.expect_value(t,r.view_count,0)
    for view in r.views {testing.expect_value(t,view.targets.ldr,rhi.Texture(0))}
    expect_clean(t,f.device)
}

@(test)
camera_cuts_reset_screen_history_and_preserve_pipelines :: proc(t:^testing.T) {
    f:Cube_Fixture
    settings:=test_settings()
    settings.taa=true
    if !cube_fixture_init(t,&f,64,48,settings) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    scene_given(r,{{object_id=1,mesh=f.cube,transform=trs({},{1,1,1}),tint={0.8,0.8,0.8}}},nil,{}, {sky={0.2,0.3,0.4}})
    camera:=Camera{position={0,2,4},forward={0,-2,-4},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE}
    for _ in 0..<4 {testing.expect(t,renderer_frame(r,{camera=camera}),r.error)}
    rhi.device_wait_idle(f.device)
    pipelines:=r.pipelines
    testing.expect(t,r.has_previous && r.targets.taa_valid)
    r.targets.hiz_valid=true
    renderer_camera_cut(r)
    testing.expect(t,!r.has_previous && r.prev_jitter=={})
    testing.expect(t,!r.targets.taa_valid)
    testing.expect(t,!r.targets.hiz_valid)
    testing.expect_value(t,r.pipelines,pipelines)
    camera.position={4,1,0}
    testing.expect(t,renderer_frame(r,{camera=camera,camera_cut=true}),r.error)
    rhi.device_wait_idle(f.device)
    testing.expect(t,r.has_previous && r.targets.taa_valid)
    testing.expect_value(t,r.pipelines,pipelines)
    expect_clean(t,f.device)
}

// The depth pyramid keeps, in each texel, the farthest depth of the pixels it
// covers as the depth target holds it (the least reverse Z, 0 where nothing
// is), at sizes whose last texels cover part of their share: what lies past
// the view never takes the place of a pixel in it.
@(test)
render_the_depth_pyramid_keeps_the_farthest_depth_of_its_pixels :: proc(t: ^testing.T) {
	for size in ([3][2]u32{{250, 180}, {77, 45}, {64, 48}}) {
		f: Cube_Fixture
		settings := test_settings()
		settings.taa = false
		if !cube_fixture_init(t, &f, size.x, size.y, settings) {return}
		defer fixture_destroy(&f)
		r := f.renderer
		instances := []Instance_Desc{
			{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {12, 0.2, 8}), tint = {0.5, 0.5, 0.5}},
			{object_id = 2, mesh = f.cube, transform = trs({1, 0.6, 0}, {0.8, 1.2, 0.8}), tint = {1, 1, 1}},
			{object_id = 3, mesh = f.cube, transform = trs({-3, 6, -30}, {0.3, 0.3, 0.3}), tint = {1, 1, 1}},
		}
		scene_given(r, instances, nil, {}, {})
		camera := Camera{position = {0, 3, 9}, forward = {0, -0.25, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		rhi.device_wait_idle(f.device)
		v := &r.main.targets
		width, height := int(v.width), int(v.height)
		depth := make([]f32, width * height, context.temp_allocator)
		if !testing.expect(t, rhi.texture_read(f.device, v.depth, slice.to_bytes(depth)), rhi.device_error(f.device)) {return}
		pyramid := v.hiz[(r.main.frames - 1) % 2]
		desc := rhi.texture_desc(f.device, pyramid)
		below, below_size := depth, [2]int{width, height}
		empty := 0
		for value in depth {empty += int(value == 0)}
		testing.expectf(t, empty > 0 && empty < len(depth), "%v: the view shows the sky and surfaces: %d of %d pixels empty", size, empty, len(depth))
		for level in 0 ..< int(v.hiz_levels) {
			side := [2]int{int(max(desc.width >> u32(level), 1)), int(max(desc.height >> u32(level), 1))}
			copy := rhi.texture_create(f.device, {width = u32(side.x), height = u32(side.y), format = .R32_Float, usage = {.Sampled}, name = "pyramid level"})
			defer rhi.texture_destroy(f.device, copy)
			cmd := rhi.immediate_begin(f.device)
			rhi.cmd_copy_texture(cmd, pyramid, copy, u32(level), 0)
			if !testing.expect(t, rhi.immediate_end(f.device, cmd), rhi.device_error(f.device)) {return}
			texels := make([]f32, side.x * side.y, context.temp_allocator)
			if !testing.expect(t, rhi.texture_read(f.device, copy, slice.to_bytes(texels)), rhi.device_error(f.device)) {return}
			level_size := [2]int{(below_size.x + 1) / 2, (below_size.y + 1) / 2}
			wanted := make([]f32, level_size.x * level_size.y, context.temp_allocator)
			wrong := 0
			for y in 0 ..< level_size.y {
				for x in 0 ..< level_size.x {
					farthest := f32(1)
					for k in 0 ..< 4 {
						at := [2]int{2 * x + k % 2, 2 * y + k / 2}
						if at.x < below_size.x && at.y < below_size.y {farthest = min(farthest, below[at.y * below_size.x + at.x])}
					}
					wanted[y * level_size.x + x] = farthest
					wrong += int(texels[y * side.x + x] != farthest)
				}
			}
			testing.expectf(t, wrong == 0, "%v: %d texels of level %d of %v are not the farthest depth of their pixels", size, wrong, level, level_size)
			below, below_size = wanted, level_size
		}
		testing.expectf(t, below_size == {1, 1} && below[0] == 0, "%v: the last level is one texel, of the sky: %v %v", size, below_size, below[0])
		expect_clean(t, f.device)
	}
}

// What shows is never taken as hidden by the depth pyramid, not even by
// itself: a wall that fills the view head on, whose near face lies on its own
// box, near and a step before the far plane; cubes from a step past the near
// plane to the far one in front of such a wall, through a perspective and an
// orthographic camera; and a cube that crosses the near plane. Phase 0 tests
// against the pyramid of the frame before: in a still view it draws them all.
@(test)
render_occlusion_never_hides_what_shows :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.taa = false
	if !cube_fixture_init(t, &f, 250, 180, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	Case :: enum {Wall_Near, Wall_Far, Perspective, Orthographic, Near_Plane}
	for c in Case {
		instances := make([dynamic]Instance_Desc, context.temp_allocator)
		camera := Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		switch c {
		case .Wall_Near, .Wall_Far:
			append(&instances, Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0.3, -0.2, -3.1 if c == .Wall_Near else -99.98}, {300, 300, 0.02}), tint = {0.5, 0.5, 0.5}})
		case .Perspective:
			// Each a twentieth of the height of the view, side by side across it.
			for i in 0 ..< 10 {
				distance := 0.3 + 10.9 * f32(i) if i < 9 else 99.2
				append(&instances, Instance_Desc{object_id = u64(i + 1), mesh = f.cube, transform = trs({(f32(i) - 4.5) * 0.09 * distance, 0, -distance}, 0.05 * distance), tint = {1, 1, 1}})
			}
			append(&instances, Instance_Desc{object_id = 11, mesh = f.cube, transform = trs({0, 0, -99.7}, {200, 200, 0.2}), tint = {0.5, 0.5, 0.5}})
		case .Orthographic:
			camera.projection, camera.height = .Orthographic, 12
			for i in 0 ..< 10 {
				append(&instances, Instance_Desc{object_id = u64(i + 1), mesh = f.cube, transform = trs({(f32(i) - 4.5) * 1.5, 0, -1 - 10.8 * f32(i)}, {1, 1, 1}), tint = {1, 1, 1}})
			}
			append(&instances, Instance_Desc{object_id = 11, mesh = f.cube, transform = trs({0, 0, -99.7}, {200, 200, 0.2}), tint = {0.5, 0.5, 0.5}})
		case .Near_Plane:
			append(&instances, Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0.4, 0, -0.2}, {0.6, 0.6, 0.6}), tint = {1, 1, 1}})
			append(&instances, Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({0, 0, -6}, {12, 12, 0.2}), tint = {0.5, 0.5, 0.5}})
		}
		scene_given(r, instances[:], nil, {}, {sky = {0.2, 0.2, 0.2}})
		renderer_camera_cut(r)
		for _ in 0 ..< 6 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		rhi.device_wait_idle(f.device)
		stats := renderer_stats_of_last_frame(r)
		testing.expectf(t, stats.copies_drawn == u32(len(instances)), "%v: every instance shows: %d drawn of %d", c, stats.copies_drawn, len(instances))
		free_all(context.temp_allocator)
	}
	expect_clean(t, f.device)
}

@(test)
render_occlusion_is_conservative_at_odd_resolutions :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.taa = false
	// 250x180: pyramid level 4 has 7 texels of 32 px plus a folded remainder,
	// so mapping UVs evenly lands one texel left of the true footprint.
	if !cube_fixture_init(t, &f, 250, 180, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// The tall wall's right edge projects to pixel ~128. The box behind it is
	// visible at pixels ~130-141 and tall enough to be tested at level 5
	// (64 px texels): an even UV mapping reads only wall texels there.
	wall := Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({-2.425, 1, 2}, {5, 20, 0.2}), tint = {0.3, 0.3, 0.3}}
	box := Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({0.52, 1, -2}, {0.55, 2, 0.5}), tint = {0, 1, 0}, emission = {0, 3, 0}}
	scene_given(r, []Instance_Desc{wall, box}, nil, {}, {})
	camera := Camera{position = {0, 1, 6}, forward = {0, 0, -6}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 6 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	rhi.device_wait_idle(f.device)
	pixels, w, h, ok := golden_capture(r)
	testing.expect(t, ok, r.error)
	if !ok {return}
	defer delete(pixels)
	green := 0
	for y in 0 ..< h {for x in 0 ..< w {c := pixel(pixels, w, {x, y}); if c[1] > 150 && c[1] - c[0] > 60 {green += 1}}}
	testing.expectf(t, green > 50, "the box next to the wall edge must be drawn (%d green pixels)", green)
	testing.expect_value(t, r.stats.copies_drawn, u32(2))
	expect_clean(t, f.device)
}

@(test)
render_taa_is_stable_on_static_scenes :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.resolution = 32
	if !cube_fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {8, 0.2, 8}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 0.6, 0}, {1.2, 1.2, 1.2}), tint = {0.9, 0.2, 0.1}},
	}
	scene_given(r, instances, nil, {direction = {0.4, 1, 0.3}, color = {1, 1, 1}, illuminance = 1.5 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.2, 0.3, 0.4}})
	camera := Camera{position = {2.5, 2.5, 3.5}, forward = {-2.5, -2, -3.5}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 24 {renderer_frame(r, {camera = camera})}
	lo := make([]u8, 96 * 64 * 4)
	hi := make([]u8, 96 * 64 * 4)
	defer delete(lo)
	defer delete(hi)
	for i in 0 ..< len(lo) {lo[i] = 255}
	for _ in 0 ..< 6 {
		renderer_frame(r, {camera = camera})
		rhi.device_wait_idle(f.device)
		frame_pixels, _, _, ok := golden_capture(r)
		testing.expect(t, ok)
		if !ok {return}
		for v, i in frame_pixels {lo[i] = min(lo[i], v); hi[i] = max(hi[i], v)}
		delete(frame_pixels)
	}
	total := 0
	for i in 0 ..< len(lo) {total += int(hi[i]) - int(lo[i])}
	mean_range := f32(total) / f32(len(lo))
	testing.expectf(t, mean_range < 1, "static scene shimmers: mean temporal range %f", mean_range)
	expect_clean(t, f.device)
}

@(test)
render_highlight_outlines_silhouette_without_scene_rebuild :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	if !cube_fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	style := Highlight_Style{colors = {0={0, 1, 0, 1}, 1={0, 0, 1, 1}, 2={1, 0, 1, 1}, 3={0, 0, 1, 1}}, width = 3}
	testing.expect(t, renderer_set_highlight_style(r, style))
	testing.expect(t, !renderer_set_highlight_style(r, {colors = {0={2, 0, 0, 1}}, width = 3}), "out of range colors are rejected")
	// A dark cube on a black background: green pixels can only be the outline.
	instances := []Instance_Desc{{object_id = 7, mesh = f.cube, transform = trs({0, 0, 0}, {1, 1, 1}), tint = {0.1, 0.1, 0.1}}}
	scene_given(r, instances, nil, {}, {background = {0, 0, 0}, use_background = true})
	camera := Camera{position = {0, 0, 4}, forward = {0, 0, -4}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	count_green :: proc(r: ^Renderer, t: ^testing.T, camera: Camera) -> (green: int, center_green: bool) {
		for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		rhi.device_wait_idle(r.device)
		pixels, w, h, ok := golden_capture(r)
		testing.expect(t, ok, r.error)
		if !ok {return}
		defer delete(pixels)
		for y in 0 ..< h {for x in 0 ..< w {c := pixel(pixels, w, {x, y}); if c[1] > 150 && c[0] < 80 && c[2] < 80 {green += 1}}}
		c := pixel(pixels, w, {w / 2, h / 2})
		center_green = c[1] > 150 && c[0] < 80
		return
	}
	plain, _ := count_green(r, t, camera)
	testing.expect_value(t, plain, 0)
	instances[0].highlight = 1
	testing.expect(t, scene_update(r, 0, instances))
	outlined, center := count_green(r, t, camera)
	testing.expectf(t, outlined > 40, "the silhouette is outlined, got %d green pixels", outlined)
	testing.expect(t, !center, "the interior of the highlighted object is not tinted")
	instances[0].highlight = 0
	testing.expect(t, scene_update(r, 0, instances))
	cleared, _ := count_green(r, t, camera)
	testing.expect_value(t, cleared, 0)
	// A level with a fill coats the object in its color instead of outlining it: the fourth one, in blue.
	style.fill[3] = 0.8
	testing.expect(t, renderer_set_highlight_style(r, style))
	instances[0].highlight = 4
	testing.expect(t, scene_update(r, 0, instances))
	outlined, _ = count_green(r, t, camera)
	testing.expect_value(t, outlined, 0)
	coated, w, h, captured := golden_capture(r)
	testing.expect(t, captured, r.error)
	if captured {
		c := pixel(coated, w, {w / 2, h / 2})
		testing.expectf(t, int(c[2]) > 150 && int(c[2]) > 2 * int(c[0]) && int(c[2]) > 2 * int(c[1]), "the fourth level coats the object in blue, got %v", c)
		delete(coated)
	}
	expect_clean(t, f.device)
}

@(test)
render_extended_highlights_keep_each_agent_color_and_mirrored_winding :: proc(t:^testing.T) {
    f:Cube_Fixture
    settings:=test_settings()
    settings.taa = false
    if !cube_fixture_init(t,&f,96,64,settings) {return}
    defer fixture_destroy(&f)
    r:=f.renderer
    colors:=[6]Vec4{{121.0/255,203.0/255,178.0/255,1},{182.0/255,160.0/255,237.0/255,1},{229.0/255,181.0/255,120.0/255,1},{129.0/255,185.0/255,233.0/255,1},{236.0/255,149.0/255,177.0/255,1},{194.0/255,207.0/255,122.0/255,1}}
    style:=DEFAULT_HIGHLIGHT_STYLE
    for color,index in colors {style.colors[index+4]=color}
    testing.expect(t,renderer_set_highlight_style(r,style))
    camera:=Camera{position={0,0,4},forward={0,0,-4},up={0,1,0},fov_y=50,near=.05,far=100,exposure=UNIT_EXPOSURE}
    for color,index in colors {
        for mirrored in ([2]bool{false,true}) {
            instance:=Instance_Desc{object_id=1,mesh=f.cube,transform=trs({},{mirrored?-1:1,1,1}),tint={.1,.1,.1},emission={.12,.12,.12},highlight=u8(index+5)}
            scene_given(r,{instance},nil,{},{background={},use_background=true})
            for _ in 0..<3 {testing.expect(t,renderer_frame(r,{camera=camera}),r.error)}
            pixels,width,height,ok:=renderer_capture(r)
            testing.expect(t,ok,r.error)
            if !ok {return}
            found:=0
            for i in 0..<width*height {
                match:=true
                for channel in 0..<3 {match&&=abs(f32(pixels[i*4+channel])-color[channel]*255)<16}
                if match {found+=1}
            }
            center:=(height/2*width+width/2)*4
            testing.expectf(t,found>30,"highlight level %d has its own outline color, mirrored=%v, %d pixels",index+5,mirrored,found)
            testing.expectf(t,pixels[center]>25 && pixels[center]<110,"mirrored winding keeps the cube surface and outlines its exterior, got %d",pixels[center])
            delete(pixels)
        }
    }
    expect_clean(t,f.device)
}

@(test)
render_highlight_fill_coats_the_surface_without_an_outline :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.taa = false
	if !cube_fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	style := Highlight_Style{colors = {0={0, 1, 0, 1}, 1={0, 0, 1, 1}, 2={1, 0, 1, 1}}, width = 3, fill = {1=0.6}}
	testing.expect(t, renderer_set_highlight_style(r, style))
	testing.expect(t, !renderer_set_highlight_style(r, {colors = style.colors, width = 3, fill = {1=1.5}}), "an out of range fill is rejected")
	// A dark cube on a black background: blue pixels can only come from the highlight.
	instances := []Instance_Desc{{object_id = 7, mesh = f.cube, transform = trs({0, 0, 0}, {1, 1, 1}), tint = {0.1, 0.1, 0.1}, highlight = 2}}
	scene_given(r, instances, nil, {}, {background = {0, 0, 0}, use_background = true})
	camera := Camera{position = {0, 0, 4}, forward = {0, 0, -4}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	blue_at :: proc(r: ^Renderer, t: ^testing.T, camera: Camera, p: [2]int) -> f32 {
		for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		rhi.device_wait_idle(r.device)
		pixels, w, _, ok := golden_capture(r)
		testing.expect(t, ok, r.error)
		if !ok {return -1}
		defer delete(pixels)
		return pixel(pixels, w, p)[2]
	}
	center := project(r, camera, {0, 0, 0.5})
	edge := project(r, camera, {0.5, 0, 0.5})
	inside, outside := [2]int{edge.x - 4, edge.y}, [2]int{edge.x + 4, edge.y}
	testing.expectf(t, abs(blue_at(r, t, camera, center) - 0.6 * 255) < 30, "the whole surface takes the color at the fill opacity, got %v", blue_at(r, t, camera, center))
	testing.expectf(t, blue_at(r, t, camera, inside) > 100, "the coat reaches the edge of the silhouette, got %v", blue_at(r, t, camera, inside))
	testing.expectf(t, blue_at(r, t, camera, outside) < 20, "a filled level has no glow around it, got %v", blue_at(r, t, camera, outside))
	// The same level without a fill is an outline again.
	style.fill = {}
	testing.expect(t, renderer_set_highlight_style(r, style))
	testing.expectf(t, blue_at(r, t, camera, center) < 20, "an outlined level does not tint the interior, got %v", blue_at(r, t, camera, center))
	contour: f32
	for x in edge.x - 2 ..= edge.x + 2 {contour = max(contour, blue_at(r, t, camera, {x, edge.y}))}
	testing.expectf(t, contour > 100, "an outlined level draws its contour on the silhouette, got %v", contour)
	expect_clean(t, f.device)
}

@(test)
render_highlight_ignores_objects_in_front_of_the_selection :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.taa = false
	if !cube_fixture_init(t, &f, 96, 96, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	testing.expect(t, renderer_set_highlight_style(r, {colors = {0={0, 1, 0, 1}, 1={0, 0, 1, 1}, 2={1, 0, 1, 1}}, width = 3}))
	// A selected floor with an unselected box standing on it, seen from above,
	// unlit on black: green pixels can only be outline.
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {4, 0.2, 4}), tint = {0.1, 0.1, 0.1}, highlight = 1},
		{object_id = 2, mesh = f.cube, transform = trs({0, 0.5, 0}, {1, 1, 1}), tint = {0.1, 0.1, 0.1}},
	}
	scene_given(r, instances, nil, {}, {background = {0, 0, 0}, use_background = true})
	camera := Camera{position = {0, 7, 0.01}, forward = {0, -7, -0.01}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	rhi.device_wait_idle(f.device)
	pixels, w, _, ok := golden_capture(r)
	testing.expect(t, ok, r.error)
	if !ok {return}
	defer delete(pixels)
	green :: proc(c: [3]f32) -> bool {return c[1] > 100 && c[0] < 80 && c[2] < 80}
	// Around the box, well inside the floor: no outline.
	lo, hi := project(r, camera, {-1.3, 0.001, -1.3}), project(r, camera, {1.3, 0.001, 1.3})
	inner := 0
	for y in min(lo.y, hi.y) ..= max(lo.y, hi.y) {for x in min(lo.x, hi.x) ..= max(lo.x, hi.x) {if green(pixel(pixels, w, {x, y})) {inner += 1}}}
	testing.expectf(t, inner == 0, "the box on the selected floor is not outlined, got %d green pixels", inner)
	// The floor's own silhouette is.
	edge := 0
	for y in 0 ..< w {for x in 0 ..< w {if green(pixel(pixels, w, {x, y})) {edge += 1}}}
	testing.expectf(t, edge > 40, "the floor silhouette is outlined, got %d green pixels", edge)
	expect_clean(t, f.device)
}

@(test)
render_game_outline_shows_behind_walls_as_its_style_says :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.taa = false
	if !cube_fixture_init(t, &f, 96, 96, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	testing.expect(t, renderer_set_highlight_style(r, {colors = {0={0, 1, 0, 1}}, width = 3, behind = {0 ..< 16 = 1}}))
	style := Highlight_Style{colors = {0={1, 0, 0, 1}}, width = 3, behind = {0=1}}
	testing.expect(t, renderer_set_outline_style(r, style))
	testing.expect(t, !renderer_set_outline_style(r, {width = 3, behind = {0=2}}), "an out of range opacity is rejected")
	// A box behind a wall, both dark on black: red pixels can only be the
	// game's outline of the box, green ones the editor's.
	instances := []Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, 0, 0}, {1, 1, 1}), tint = {0.1, 0.1, 0.1}, highlight = outline_level(1)},
		{object_id = 2, mesh = f.cube, transform = trs({0, 0, 1.5}, {3, 3, 0.1}), tint = {0.1, 0.1, 0.1}},
	}
	scene_given(r, instances, nil, {}, {background = {0, 0, 0}, use_background = true})
	camera := Camera{position = {0, 0, 4}, forward = {0, 0, -4}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	count :: proc(r: ^Renderer, t: ^testing.T, camera: Camera) -> (red, green: int) {
		for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		rhi.device_wait_idle(r.device)
		pixels, w, h, ok := golden_capture(r)
		testing.expect(t, ok, r.error)
		if !ok {return}
		defer delete(pixels)
		for y in 0 ..< h {for x in 0 ..< w {
			c := pixel(pixels, w, {x, y})
			if c[0] > 150 && c[1] < 80 && c[2] < 80 {red += 1}
			if c[1] > 150 && c[0] < 80 && c[2] < 80 {green += 1}
		}}
		return
	}
	red, green := count(r, t, camera)
	testing.expectf(t, red > 40 && green == 0, "the box behind the wall shows its outline: %d red, %d green", red, green)
	style.behind[0] = 0
	testing.expect(t, renderer_set_outline_style(r, style))
	red, green = count(r, t, camera)
	testing.expectf(t, red == 0, "a style that shows nothing behind other surfaces is hidden by the wall: %d red", red)
	instances[0].highlight, instances[1].highlight = 1, 0
	testing.expect(t, scene_update(r, 0, instances))
	red, green = count(r, t, camera)
	testing.expectf(t, green > 40 && red == 0, "the editor's level is drawn in place of the game's: %d green, %d red", green, red)
	expect_clean(t, f.device)
}

// Isolated GPU regression: a static editor silhouette must not inherit TAA
// jitter, Retina texel density or scene-resolution changes. A coplanar object
// also cannot toggle its occlusion attenuation or create another silhouette.
@(test)
render_highlight_is_stable_with_retina_taa_downscale_and_coplanar_geometry :: proc(t: ^testing.T) {
    f: Cube_Fixture
    settings := test_settings()
    settings.taa = true
    settings.resolution = 40
    if !cube_fixture_init(t, &f, 256, 160, settings) {return}
    defer fixture_destroy(&f)
    r := f.renderer
    renderer_resize(r, 256, 160, 2, 2)
    testing.expect(t, renderer_set_highlight_style(r, {colors = {0={0,1,0,1}}, width = 3}))
    instances := []Instance_Desc{
        {object_id = 1, mesh = f.cube, transform = trs({0,0,0}, {1,1,1}), tint = {}, highlight = 1},
        {object_id = 2, mesh = f.cube, transform = trs({0,0,0.0001}, {1,1,1}), tint = {}},
    }
    scene_given(r, instances, nil, {}, {background = {}, use_background = true})
    camera := Camera{position = {0,0,4}, forward = {0,0,-4}, up = {0,1,0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
    reference: []u8
    defer delete(reference)
    for variant in 0 ..< 3 {
        if variant == 1 {r.settings.resolution = 1080; renderer_resize(r, 256, 160, 2, 2)}
        if variant == 2 {instances[1].hidden = true; scene_given(r, instances, nil, {}, {background = {}, use_background = true})}
        for _ in 0 ..< 8 {
            testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
            rhi.device_wait_idle(r.device)
            pixels, w, h, ok := golden_capture(r)
            testing.expect(t, ok, r.error)
            if !ok {return}
            testing.expect_value(t, r.targets.highlight_width, u32(128))
            testing.expect_value(t, r.targets.highlight_height, u32(80))
            if reference == nil {
                reference = make([]u8, w * h)
                for i in 0 ..< w * h {reference[i] = pixels[i * 4 + 1]}
            } else {
                changed := 0
                for i in 0 ..< w * h {if abs(int(reference[i]) - int(pixels[i * 4 + 1])) > 1 {changed += 1}}
                testing.expectf(t, changed == 0, "editor coat is static through jitter, downscale and coplanar occlusion: %d changed pixels in variant %d", changed, variant)
            }
            delete(pixels)
        }
    }
    expect_clean(t, f.device)
}

// ---------------------------------------------------------------- moves

MOVE_TEST_SUN :: Sun_Desc{direction = {0.05, 1, 0.02}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}
MOVE_TEST_ENVIRONMENT :: Environment{sky = {0.3, 0.4, 0.6}}
MOVE_TEST_CAMERA :: Camera{position = {0, 8, 7}, forward = {0, -8, -7}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}

// A floor and a few boxes; the second one is skipped by the renderer: its mesh does not exist.
@(private = "file")
move_scene :: proc(cube: Mesh_Handle, instances: ^[5]Instance_Desc) {
	instances^ = {
		{object_id = 1, mesh = cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = cube, transform = trs({0, 5, 0}, {1, 1, 1}), hidden = true},
		{object_id = 3, mesh = cube, transform = trs({0, 1.5, 0}, {2, 0.2, 2}), tint = {0.5, 0.5, 0.5}},
		{object_id = 4, mesh = cube, transform = trs({-3, 0.5, 1}, {1, 1, 1}), tint = {0.9, 0.2, 0.2}},
		{object_id = 5, mesh = cube, transform = trs({3, 0.5, -1}, {1, 1, 1}), tint = {0.2, 0.3, 0.9}},
	}
}

@(private = "file")
move_frames :: proc(t: ^testing.T, r: ^Renderer, count: int) {
	for _ in 0 ..< count {testing.expect(t, renderer_frame(r, {camera = MOVE_TEST_CAMERA}), r.error)}
}

@(test)
scene_move_leaves_the_scene_that_setting_it_again_would :: proc(t: ^testing.T) {
	moved, set: Cube_Fixture
	settings := test_settings()
	if !cube_fixture_init(t, &moved, 96, 64, settings, programs = true) {return}
	defer fixture_destroy(&moved)
	if !cube_fixture_init(t, &set, 96, 64, settings, programs = true) {return}
	defer fixture_destroy(&set)
	instances: [5]Instance_Desc
	move_scene(moved.cube, &instances)
	lights := []Light_Desc{{position = {2, 3, 2}, color = {1, 0.9, 0.8}, intensity = 20 * math.PI, range = 9, indirect = 1, scattering = 1}}
	for f in ([]^Cube_Fixture{&moved, &set}) {
		scene_given(f.renderer, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
		move_frames(t, f.renderer, 4)
	}
	r, expected := moved.renderer, set.renderer
	lights_before := len(r.scene.lights)

	// Wrong lists change nothing.
	testing.expect(t, !scene_move(r, {3}, {}))
	testing.expect(t, !scene_move(r, {5}, {trs({1, 1, 1}, {1, 1, 1})}))
	testing.expect(t, scene_move(r, {}, {}))
	// Instances that stay where they were move nothing.
	testing.expect(t, scene_move(r, {1, 3}, {instances[1].transform, instances[3].transform}))
	testing.expect(t, r.scene.touched_count == 0)

	for step in 1 ..= 3 {
		instances[2].transform = trs({f32(step) * 0.7, 1.5, 0}, {2, 0.2, 2})
		instances[4].transform = trs({3, 0.5 + f32(step) * 0.4, -1}, {1, 1 + f32(step) * 0.2, 1})
		testing.expect(t, scene_move(r, {2, 4}, {instances[2].transform, instances[4].transform}))
		scene_given(expected, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
		a, b := &r.scene, &expected.scene
		same := len(a.instances) == len(b.instances)
		testing.expect(t, same, "the tables are as long")
		if !same {return}
		for inst, i in a.instances {testing.expectf(t, inst == b.instances[i], "step %d: instance %d", step, i)}
		testing.expect(t, a.bounds_min == b.bounds_min && a.bounds_max == b.bounds_max && a.has_bounds == b.has_bounds)
		testing.expect_value(t, len(a.lights), lights_before)
		testing.expect(t, !a.instances_dirty, "a move does not send the whole table")
		testing.expect_value(t, a.touched_count, 2)
		// The frame that follows draws the motion; the one after it, the instances at rest.
		move_frames(t, r, 1)
		move_frames(t, expected, 1)
		testing.expect_value(t, a.touched_count, 2)
		testing.expect(t, a.instances[2].prev_world == a.instances[2].world)
		move_frames(t, r, 1)
		move_frames(t, expected, 1)
		testing.expect_value(t, a.touched_count, 0)
		for inst, i in a.instances {testing.expectf(t, inst == b.instances[i], "step %d at rest: instance %d", step, i)}
	}
	move_frames(t, r, 4)
	move_frames(t, expected, 4)
	rhi.device_wait_idle(moved.device)
	rhi.device_wait_idle(set.device)
	pixels, _, _, ok := renderer_capture(r)
	other, _, _, other_ok := renderer_capture(expected)
	defer {delete(pixels); delete(other)}
	if !testing.expect(t, ok && other_ok, r.error) {return}
	differing := 0
	for value, i in pixels {
		if value != other[i] {differing += 1}
	}
	testing.expectf(t, differing == 0, "%d of %d bytes of the image differ from the scene set again", differing, len(pixels))
	expect_clean(t, moved.device)
	expect_clean(t, set.device)
}

// A zero scale leaves nothing of an instance to draw.
@(test)
an_instance_scaled_to_zero_is_drawn_as_a_hidden_one :: proc(t: ^testing.T) {
	zero, hidden: Cube_Fixture
	settings := test_settings()
	if !cube_fixture_init(t, &zero, 96, 64, settings, programs = true) {return}
	defer fixture_destroy(&zero)
	if !cube_fixture_init(t, &hidden, 96, 64, settings, programs = true) {return}
	defer fixture_destroy(&hidden)
	instances: [5]Instance_Desc
	move_scene(zero.cube, &instances)
	lights := []Light_Desc{{position = {2, 3, 2}, color = {1, 0.9, 0.8}, intensity = 20 * math.PI, range = 9, indirect = 1, scattering = 1}}
	for f in ([]^Cube_Fixture{&zero, &hidden}) {
		scene_given(f.renderer, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
		move_frames(t, f.renderer, 4)
	}
	r, expected := zero.renderer, hidden.renderer
	a, b := &r.scene, &expected.scene
	shown := instances[2].transform
	expect_same_image :: proc(t: ^testing.T, a, b: ^Cube_Fixture, what: string) {
		move_frames(t, a.renderer, 4)
		move_frames(t, b.renderer, 4)
		rhi.device_wait_idle(a.device)
		rhi.device_wait_idle(b.device)
		pixels, _, _, ok := renderer_capture(a.renderer)
		other, _, _, other_ok := renderer_capture(b.renderer)
		defer {delete(pixels); delete(other)}
		if !testing.expect(t, ok && other_ok, a.renderer.error) {return}
		differing := 0
		for value, i in pixels {if value != other[i] {differing += 1}}
		testing.expectf(t, differing == 0, "%s: %d of %d bytes of the image differ", what, differing, len(pixels))
	}
	expect_collapsed :: proc(t: ^testing.T, s: ^Scene_State, index: i32, what: string) {
		inst := s.instances[index]
		testing.expectf(t, inst.meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_COLLAPSED) == INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_COLLAPSED, "%s: the instance is hidden by its transform", what)
		testing.expectf(t, inst.world_inv == {}, "%s: it has no inverse", what)
	}

	testing.expect(t, scene_move(r, {2}, {trs({0, 1.5, 0}, {0, 0, 0})}))
	instances[2].hidden = true
	scene_given(expected, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	expect_collapsed(t, a, 2, "moved to a zero scale")
	testing.expect_value(t, a.hidden_count, b.hidden_count)
	testing.expect(t, a.bounds_min == b.bounds_min && a.bounds_max == b.bounds_max)
	without_min, without_max := b.bounds_min, b.bounds_max
	expect_same_image(t, &zero, &hidden, "moved to a zero scale")

	// A move that gives it an inverse shows it again, as a set that shows it;
	// the images differ by the motion it grows with.
	testing.expect(t, scene_move(r, {2}, {shown}))
	instances[2].hidden = false
	scene_given(expected, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	move_frames(t, r, 2)
	move_frames(t, expected, 2)
	for inst, i in a.instances {testing.expectf(t, inst == b.instances[i], "moved back: instance %d", i)}
	testing.expect_value(t, a.hidden_count, b.hidden_count)

	// A set gives the same, and a transform that is not finite hides it too.
	instances[2].transform = trs({0, 1.5, 0}, {0, 0, 0})
	scene_given(r, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	expect_collapsed(t, a, 2, "set with a zero scale")
	instances[2].transform = trs({math.nan_f32(), 1.5, 0}, {1, 1, 1})
	scene_given(r, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	expect_collapsed(t, a, 2, "set with a position that is not a number")
	testing.expect(t, a.has_bounds && a.bounds_min == without_min && a.bounds_max == without_max)
	// One hidden by its description stays hidden whatever its transform.
	instances[2].transform = trs({0, 1.5, 0}, {0, 0, 0})
	instances[2].hidden = true
	scene_given(r, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	testing.expect(t, a.instances[2].meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_COLLAPSED) == INSTANCE_FLAG_HIDDEN)
	testing.expect(t, scene_move(r, {2}, {shown}))
	testing.expect(t, a.instances[2].meta.w & INSTANCE_FLAG_HIDDEN != 0)
	testing.expect_value(t, a.hidden_count, 2)
	expect_clean(t, zero.device)
	expect_clean(t, hidden.device)
}

@(test)
scene_tint_leaves_the_scene_that_setting_it_again_would :: proc(t: ^testing.T) {
	tinted, set: Cube_Fixture
	if !cube_fixture_init(t, &tinted, 96, 64, test_settings(), programs = true) {return}
	defer fixture_destroy(&tinted)
	if !cube_fixture_init(t, &set, 96, 64, test_settings(), programs = true) {return}
	defer fixture_destroy(&set)
	instances: [5]Instance_Desc
	move_scene(tinted.cube, &instances)
	for f in ([]^Cube_Fixture{&tinted, &set}) {
		scene_given(f.renderer, instances[:], nil, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
		move_frames(t, f.renderer, 4)
	}
	r, expected := tinted.renderer, set.renderer
	testing.expect(t, !scene_tint(r, {3}, {}, {}))
	testing.expect(t, !scene_tint(r, {9}, {{1, 1, 1}}, {{}}))
	// The same values touch nothing.
	testing.expect(t, scene_tint(r, {0, 1}, {instances[0].tint, instances[1].tint}, {instances[0].emission, instances[1].emission}))
	testing.expect_value(t, r.scene.touched_count, 0)

	instances[3].tint, instances[3].emission = {0.1, 0.9, 0.2}, {0, 3, 0}
	instances[4].emission = {2, 2, 6}
	testing.expect(t, scene_tint(r, {3, 4}, {instances[3].tint, instances[4].tint}, {instances[3].emission, instances[4].emission}))
	scene_given(expected, instances[:], nil, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	a, b := &r.scene, &expected.scene
	for inst, i in a.instances {testing.expectf(t, inst == b.instances[i], "instance %d", i)}
	testing.expect(t, !a.instances_dirty, "a tint sends its instances alone")
	testing.expect_value(t, a.touched_count, 2)
	move_frames(t, r, 1)
	testing.expect_value(t, a.touched_count, 0)
	move_frames(t, r, 5)
	move_frames(t, expected, 6)
	rhi.device_wait_idle(tinted.device)
	rhi.device_wait_idle(set.device)
	pixels, w, _, ok := renderer_capture(r)
	other, _, _, other_ok := renderer_capture(expected)
	defer {delete(pixels); delete(other)}
	if !testing.expect(t, ok && other_ok, r.error) {return}
	differing := 0
	for value, i in pixels {
		if value != other[i] {differing += 1}
	}
	testing.expectf(t, differing == 0, "%d of %d bytes of the image differ from the scene set again", differing, len(pixels))
	glow := pixel(pixels, w, project(r, MOVE_TEST_CAMERA, {-3, 1.001, 1}))
	testing.expectf(t, glow[1] > glow[0] + 40 && glow[1] > glow[2] + 40, "the box that was tinted glows green, got %v", glow)
	expect_clean(t, tinted.device)
	expect_clean(t, set.device)
}

@(test)
the_lights_given_alone_change_nothing_else :: proc(t: ^testing.T) {
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 96, 64, test_settings(), programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	s := &r.scene
	instances: [5]Instance_Desc
	move_scene(f.cube, &instances)
	scene_given(r, instances[:], {{position = {2, 3, 2}, color = {1, 1, 1}, intensity = 20 * math.PI, range = 9, indirect = 1, scattering = 1}}, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	move_frames(t, r, 3)
	testing.expect(t, scene_light_update(r, 0, {position = {2, 3, 2}, color = {1, 1, 1}, intensity = 5 * math.PI, range = 9, indirect = 1, scattering = 1}))
	testing.expect(t, scene_light_update(r, 1, {position = {-2, 3, 2}, color = {1, 0, 0}, intensity = 15 * math.PI, range = 9, indirect = 1, scattering = 1}))
	testing.expect_value(t, len(s.lights), 2)
	testing.expect(t, s.lights_dirty && !s.instances_dirty)
	testing.expect_value(t, len(s.instances), 5)
	move_frames(t, r, 2)
	testing.expect(t, !s.lights_dirty)
	expect_clean(t, f.device)
}

@(test)
a_light_that_changes_goes_alone_and_the_gpu_holds_the_lights_of_the_scene :: proc(t: ^testing.T) {
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 96, 64, test_settings(), programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	s := &r.scene
	instances: [5]Instance_Desc
	move_scene(f.cube, &instances)
	lights := make([]Light_Desc, 300)
	defer delete(lights)
	for &light, i in lights {light = {position = {f32(i % 20) * 0.6 - 6, 1, f32(i / 20) * 0.6 - 4}, color = {1, 0.8, 0.6}, intensity = 10, range = 3, radius = 0.05, indirect = 1, scattering = 1}}
	scene_given(r, instances[:], lights, MOVE_TEST_SUN, MOVE_TEST_ENVIRONMENT)
	move_frames(t, r, 2)
	for i in 0 ..< 3 {
		lights[37 + i * 50].position.y += 0.4
		lights[37 + i * 50].intensity = 12
		testing.expect(t, scene_light_update(r, u32(37 + i * 50), lights[37 + i * 50]))
		testing.expect(t, !s.lights_dirty && len(s.light_ranges) == 1, "the light that changed goes alone")
		move_frames(t, r, 1)
	}
	rhi.device_wait_idle(f.device)
	gpu_lights := make([]Gpu_Light, len(s.lights))
	defer delete(gpu_lights)
	testing.expect(t, rhi.buffer_read_slice(f.device, s.light_buffer, 0, gpu_lights))
	testing.expect(t, mem.compare(mem.slice_to_bytes(gpu_lights), mem.slice_to_bytes(s.lights[:])) == 0, "the GPU holds the lights of the scene")
	expect_clean(t, f.device)
}

@(private = "file")
Stages_Seen :: struct {
	runs:          [Frame_Stage]int,
	decal_targets: Decal_Targets,
	width, height: u32,
	eye:           Vec4,
	vertices:      bool,
	nested:        u32,
	data:          int,
	image:         bool,
	lit_image:     bool,
	kept:          [4]bool, // of the texture with history, frame by frame
	textures:      bool,    // every texture asked for was bound
	refused:       bool,    // a description no compute shader writes was refused
	worlds:        [2]u64,  // of the Simulate pass, frame by frame
	made:          [2]bool, // the buffer of the world, frame by frame
	written:       bool,    // rows went into it
	sides:         [Glass_Side]int,
	gbuffer:       bool,    // a pass over the G-buffer began and ended
	pyramid:       bool,    // the Gbuffer pass built the depth pyramid and bound it, with no previous one in the first frame; no other stage binds it
	counters:      bool,    // the counters of a name were bound
	effect:        Texture_Handle, // the texture of the effect view the Effect pass drew
	effect_size:   [2]u32,
	post:          bool,   // the Post pass read the image and wrote the next one
	post_size:     [2]u32,
	mips:          bool,   // a texture with mips bound one of them and refused one past them
	distortion:    bool,   // the Blend pass began one into the distortion target
	effect_distortion: bool, // the Effect pass, which has no image to displace, was refused one
}

// What an extension is given at each stage, with the shaders of the engine,
// which have nothing of extensions: no nested views, no constants, no stages.
@(test)
render_stages_run_once_a_frame_and_for_its_view :: proc(t: ^testing.T) {
	f: Cube_Fixture
	if !cube_fixture_init(t, &f, 96, 64, test_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	instances := []Instance_Desc{{object_id = 1, mesh = f.cube, transform = trs({0, 0, 0}, {1, 1, 1}), tint = {0.8, 0.8, 0.8}}}
	scene_given(r, instances, nil, {direction = {0.05, 1, 0.02}, color = {1, 1, 1}, illuminance = 1.2 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.3, 0.4, 0.6}})
	camera := Camera{position = {0, 2, 5}, forward = {0, -2, -5}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	record :: proc(s: ^Stage_Pass, user: rawptr) {
		seen := cast(^Stages_Seen)user
		seen.runs[s.stage] += 1
		switch s.stage {
		case .Geometry:
			seen.vertices = pass_vertices_begin(s, "test vertices") && s.width == 0 && s.height == 0
		case .Mask:
			seen.width, seen.height, seen.eye = s.width, s.height, s.eye
			seen.nested = pass_nested_add(s, {to_world = 1, previous = 1})
			seen.data = len(pass_extension_data(s, "absent"))
			if pass_mask_begin(s, "test mask") {
				pass_scissor(s, {1, 1, 4, 4})
				pass_scissor(s, {})
				pass_end(s)
			}
		case .Decal:
			seen.decal_targets = pass_decal_targets(s)
			pass_decal_begin(s, "test decals")
			pass_end(s)
		case .Lit:
			seen.lit_image = pass_image_bind(s, 0)
			at := seen.runs[.Lit] - 1
			// The texture of the third frame is another size: it is made again and keeps nothing.
			kept_ok, kept := pass_texture(s, 1, {name = "test light", format = .RGBA16_Float, width = 4, height = 4, depth = 3 if at == 2 else 2, history = true})
			previous_ok, _ := pass_texture(s, 2, {name = "test light", format = .RGBA16_Float, width = 4, height = 4, depth = 3 if at == 2 else 2, history = true}, previous = true)
			flat_ok, _ := pass_texture(s, 3, {name = "test flat", format = .R32_Float, width = 8, height = 2})
			refused, _ := pass_texture(s, 4, {name = "test depth", format = .D32_Float, width = 8, height = 2})
			seen.textures = (at == 0 || seen.textures) && kept_ok && previous_ok && flat_ok
			seen.refused = !refused
			_, pyramid := pass_depth_pyramid(s, 5)
			seen.pyramid &&= !pyramid && !pass_depth_pyramid_build(s)
			if at < len(seen.kept) {seen.kept[at] = kept}
		case .Simulate:
			at := seen.runs[.Simulate] - 1
			if at < len(seen.worlds) {seen.worlds[at] = s.world}
			// The second frame asks for it again: the renderer keeps it.
			ok, made := pass_buffer(s, 0, {name = "test state", size = 64})
			if at < len(seen.made) {seen.made[at] = ok && made}
			rows := [4]u32{1, 2, 3, 4}
			seen.written = pass_buffer_write(s, {name = "test state", size = 64}, 16, &rows, size_of(rows)) && pass_buffer_fill(s, {name = "test state", size = 64}, 0, 16, 0)
			seen.written &&= !pass_buffer_write(s, {name = "test state", size = 32}, 0, &rows, size_of(rows))
			seen.counters = pass_counters(s, 1, "test counters")
		case .Gbuffer:
			pass_gbuffer_begin(s, "test gbuffer")
			pass_end(s)
			seen.gbuffer = true
			_, before := pass_depth_pyramid(s, 1, previous = true)
			built := pass_depth_pyramid_build(s)
			levels, now := pass_depth_pyramid(s, 0)
			seen.pyramid = !before && built && now && levels == s.pass.t.hiz_levels
		case .Blend:
			seen.sides[s.glass] += 1
			pass_blend_begin(s, "test blend")
			pass_end(s)
			seen.distortion = pass_distortion_begin(s, "test distortion")
			if seen.distortion {pass_end(s)}
		case .Effect:
			seen.effect, seen.effect_size = s.texture, {s.width, s.height}
			pass_blend_begin(s, "test effect")
			pass_end(s)
			seen.effect_distortion = pass_distortion_begin(s, "test effect distortion")
			if seen.effect_distortion {pass_end(s)}
		case .Post:
			seen.post_size = {s.output_width, s.output_height}
			seen.post = pass_image_bind(s, 0) && pass_image_write(s, 0, 1) && !pass_image_write(s, 2, 2)
			chain := Pass_Texture_Desc{name = "test chain", format = .RGBA16_Float, width = 8, height = 4, mips = RENDER_MIPS_ALL}
			last, _ := pass_texture(s, 2, chain, mip = 3)
			beyond, _ := pass_texture(s, 3, chain, mip = 4)
			seen.mips = last && !beyond
		case .Instances, .Custom:
		case .Inspect:
			seen.width, seen.height = s.width, s.height
			seen.image = pass_image_bind(s, 0)
		}
	}
	seen: Stages_Seen
	for stage in ([]Frame_Stage{.Geometry, .Simulate, .Gbuffer, .Decal, .Mask, .Lit, .Blend, .Post, .Effect}) {testing.expect(t, frame_pass(r, stage, record, &seen))}
	testing.expect(t, !frame_pass(r, .Mask, nil))
	testing.expect(t, !frame_pass(r, .Custom, record, &seen), "a Custom pass goes in a render pipeline")
	testing.expect(t, !frame_pass(r, .Inspect, record, &seen), "an Inspect pass goes in the inspection of a view")
	effect, made := ui_texture_add(r, 8, 4, "test effect", effects = true)
	testing.expect(t, made)
	// The passes are of the frame they were asked for.
	testing.expect(t, renderer_frame(r, {camera = camera, effect_views = {{texture = effect, camera = camera}}}), r.error)
	// Distortion keeps its targets for the frame after one that drew it, and no longer.
	distorting := [2]bool{r.main.targets.distortion != 0 && r.main.targets.scene_copy != 0, false}
	for i in 0 ..< 2 {
		testing.expect(t, frame_pass(r, .Lit, record, &seen))
		if i == 0 {testing.expect(t, frame_pass(r, .Simulate, record, &seen))}
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		if i == 0 {distorting[1] = r.main.targets.distortion != 0}
	}
	testing.expect_value(t, distorting, [2]bool{true, true})
	testing.expect_value(t, [2]rhi.Texture{r.main.targets.distortion, r.main.targets.scene_copy}, [2]rhi.Texture{0, 0})
	testing.expect(t, seen.distortion && !seen.effect_distortion, "the Blend pass distorts; the Effect pass has no image to")
	rhi.device_wait_idle(f.device)
	expect_clean(t, f.device)
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, seen.runs, [Frame_Stage]int{.Geometry = 1, .Instances = 0, .Simulate = 2, .Gbuffer = 1, .Decal = 1, .Mask = 1, .Lit = 3, .Blend = 1, .Post = 1, .Effect = 1, .Custom = 0, .Inspect = 0})
	testing.expect(t, seen.post && seen.mips)
	testing.expect_value(t, seen.decal_targets, Decal_Targets{.Color, .Normal, .Surface})
	testing.expect_value(t, seen.post_size, [2]u32{r.main.targets.output_width, r.main.targets.output_height})
	testing.expect_value(t, seen.effect, effect)
	testing.expect_value(t, seen.effect_size, [2]u32{8, 4})
	testing.expect(t, ui_texture_remove(r, effect))
	testing.expect(t, seen.lit_image && seen.textures && seen.refused)
	// The buffer of a world is made once and kept for it.
	testing.expect_value(t, seen.worlds, [2]u64{r.world_key, r.world_key})
	testing.expect_value(t, seen.made, [2]bool{true, false})
	testing.expect(t, seen.written && seen.gbuffer && seen.counters && seen.pyramid)
	testing.expect_value(t, seen.sides, [Glass_Side]int{.All = 1, .Behind = 0, .Front = 0})
	values, counted := renderer_counters(r, "test counters")
	testing.expect(t, counted && values == {})
	testing.expect(t, buffer_release(r, r.world_key, "test state"))
	testing.expect(t, !buffer_release(r, r.world_key, "test state"))
	// The texture with history keeps the frame before, until it is made again.
	testing.expect_value(t, seen.kept, [4]bool{false, true, false, false})
	held := 0
	for entry in r.main.extension_textures {if entry.key != 0 {held += 1}}
	testing.expect_value(t, held, 2)
	testing.expect(t, seen.vertices)
	testing.expect_value(t, seen.width, r.main.targets.width)
	testing.expect_value(t, seen.height, r.main.targets.height)
	testing.expect_value(t, seen.eye, Vec4{0, 2, 5, 1})
	testing.expect_value(t, seen.nested, u32(0))
	testing.expect_value(t, seen.data, 0)
	// The pass of an inspection runs for the view that names it, in the frames that name it.
	seen.width, seen.height = 0, 0
	testing.expect(t, renderer_frame(r, {camera = camera, inspection = {record = record, user = &seen}}), r.error)
	testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, seen.runs[.Inspect], 1)
	testing.expect(t, seen.image && seen.width == r.main.targets.width && seen.height == r.main.targets.height)
	// A view that went a frame without asking for its textures has them no more; one that is inspected runs no Lit pass.
	testing.expect_value(t, seen.runs[.Lit], 3)
	for entry in r.main.extension_textures {testing.expect_value(t, entry.key, u64(0))}
	for _ in 0 ..< 2 {
		testing.expect_value(t, stage_pipeline(r, {stage = .Decal, shader = "absent", targets = {.Color}, name = "absent"}), rhi.Pipeline(0))
		testing.expect_value(t, stage_pipeline(r, {stage = .Geometry, shader = "absent", name = "absent"}), rhi.Pipeline(0))
	}
	asked := 0
	for entry in r.stage_pipelines {if entry.asked {asked += 1}}
	testing.expect_value(t, asked, 2)
	expect_clean(t, f.device)
}


// The renderer draws relative to an origin that follows the eye: a scene
// 15 km from the centre of the world looks as it does at the centre, and the
// frame after the origin jumps goes on from the one before as any other does.
@(test)
render_far_from_the_centre_looks_as_at_it_and_a_jump_keeps_the_history :: proc(t: ^testing.T) {
	W :: 96
	H :: 64
	Image :: [W * H * 4]f16
	// On the heap: six images overflow the stack of a test.
	shown :: proc(t: ^testing.T, at: Vec3, jump: bool, offscreen := false) -> (image, next: ^Image, origin: Vec3) {
		image, next = new(Image), new(Image)
		f: Cube_Fixture
		settings := test_settings()
		if !cube_fixture_init(t, &f, W, H, settings) {return}
		defer fixture_destroy(&f)
		r := f.renderer
		instances := []Instance_Desc{
			{object_id = 1, mesh = f.cube, transform = trs(at + {0, -0.1, 0}, {12, 0.2, 12}), tint = {0.8, 0.8, 0.8}},
			{object_id = 2, mesh = f.cube, transform = trs(at + {0, 0.5, 0}, {1, 1, 1}), tint = {0.9, 0.3, 0.2}},
		}
		lights := []Light_Desc{{position = at + {1.5, 2, 1}, color = {1, 0.9, 0.8}, intensity = 20, range = 10, indirect = 1, scattering = 1}}
		scene_given(r, instances, lights, {direction = {1, 1, 0}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}, {use_background = true})
		camera := Camera{position = at + {0, 2, 5}, forward = {0, -2, -5}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		for _ in 0 ..< 16 {testing.expect(t, renderer_frame(r, {camera = camera, offscreen = offscreen}), r.error)}
		testing.expect(t, golden_read_texture(f.device, r.targets.image, mem.slice_data_cast([]u8, image[:])), rhi.device_error(f.device))
		origin = renderer_origin(r)
		// The eye stays within reach of where the origin jumps to.
		if jump {renderer_origin_set(r, origin + {-ORIGIN_STEP, 0, ORIGIN_STEP})}
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		testing.expect(t, golden_read_texture(f.device, r.targets.image, mem.slice_data_cast([]u8, next[:])), rhi.device_error(f.device))
		expect_clean(t, f.device)
		return
	}
	difference :: proc(a, b: ^Image) -> (mean, most: f32) {
		for i in 0 ..< len(a) {
			if i % 4 == 3 {continue}
			d := abs(f32(a[i]) - f32(b[i]))
			mean += d
			most = max(most, d)
		}
		return mean / f32(W * H * 3), most
	}
	centre, centre_next, at_centre := shown(t, {}, false)
	far, jumped, at_far := shown(t, {15000, 0, -12000}, true)
	defer {free(centre); free(centre_next); free(far); free(jumped)}
	testing.expect_value(t, at_centre, Vec3{})
	testing.expect_value(t, at_far, Vec3{15360, 0, -12288})
	// The texels of the maps of the sun lie on the world: a scene elsewhere meets
	// them at another phase, up to half a texel, and the border of a shadow goes
	// over in about two: a pixel of it differs by a quarter of what the sun gives
	// it here, some 0.55 (BORDER), no more.
	BORDER :: 0.15
	mean, most := difference(centre, far)
	testing.expectf(t, mean < 0.002 && most < BORDER, "15 km away the image is the one at the centre: mean %v, most %v", mean, most)
	still, still_most := difference(centre, centre_next)
	mean, most = difference(far, jumped)
	testing.expectf(t, mean <= still * 1.5 + 1e-4 && most <= still_most * 1.5 + 1e-3, "the frame after a jump goes on from the one before as any other: mean %v, most %v; without a jump %v, %v", mean, most, still, still_most)
	// An offscreen frame does not move the origin: 15 km from it, its view
	// projects from its eye and looks as one at the centre.
	away, away_next, at_away := shown(t, {15000, 0, -12000}, false, offscreen = true)
	defer {free(away); free(away_next)}
	testing.expect_value(t, at_away, Vec3{})
	mean, most = difference(centre, away)
	testing.expectf(t, mean < 0.002 && most < BORDER, "a view 15 km from the origin is the one at it: mean %v, most %v", mean, most)
}

// A highlight narrower than a pixel, jittered over the frames: the resolve
// weighs it by how bright it shows, not by the light scale of the scene. Under
// a key light a thousand times stronger that lights nothing in view, the same
// exposure shows the same highlight, and it changes as much from frame to frame.
@(test)
taa_weighs_the_light_as_it_shows :: proc(t: ^testing.T) {
	WIDTH :: 64
	ROW :: 24
	FIRST :: 24
	WIDE :: 16
	settings := DEFAULT_SETTINGS
	camera := Camera{position = {0, 0, 5}, forward = {0, 0, -5}, up = {0, 1, 0}, fov_y = 40, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	change, scale: [2]f32 // change: of the highlight from frame to frame, nits
	for dim, c in ([2]bool{false, true}) {
		f: Fixture
		if !fixture_init(t, &f, WIDTH, 48, settings) {return}
		defer fixture_destroy(&f)
		r := f.renderer
		vertices, indices := cube_mesh()
		mesh, _ := mesh_add(r, vertices[:], indices[:])
		stripe := Instance_Desc{object_id = 1, mesh = mesh, transform = linalg.matrix4_translate_f32({0.01, 0, 0}) * linalg.matrix4_scale_f32({0.05, 2, 0.05}), tint = {0, 0, 0}, emission = {50, 50, 50}}
		key := []Light_Desc{{position = {0, 0, -500}, color = {1, 1, 1}, intensity = 4096, range = 1, indirect = 1, scattering = 1}}
		testing.expect(t, scene_given(r, {stripe}, key if dim else nil, {}, {}))
		pixels := make([]f16, WIDTH * 48 * 4, context.temp_allocator)
		before: [WIDE]f32
		for frame in 0 ..< 24 {
			if !testing.expect(t, renderer_frame(f.renderer, {camera = camera}), r.error) {return}
			scale[c] = r.scene.light_scale
			rhi.device_wait_idle(f.device)
			testing.expect(t, golden_read_texture(f.device, r.main.targets.taa[(r.main.frames - 1) % 2], mem.slice_data_cast([]u8, pixels)))
			for x in 0 ..< WIDE {
				v := f32(pixels[((ROW * WIDTH) + FIRST + x) * 4 + 1]) / scale[c]
				if frame > 0 {change[c] += abs(v - before[x])}
				before[x] = v
			}
		}
		expect_clean(t, f.device)
	}
	testing.expectf(t, scale[0] / scale[1] > 500, "the key light changes the light scale: %v", scale)
	testing.expectf(t, change[0] > 0 && abs(change[1] / change[0] - 1) < 0.05, "the highlight changes as much from frame to frame under either light scale: %v nits", change)
}

// A foreground object casts no shadow from lights without shadows: every
// unobstructed floor pixel inside a tile straddling the object's depth
// silhouette must receive the same direct light as without the object, where
// more lights reach the tile than it lists.
@(test)
render_light_list_tiles_agree_across_a_depth_edge :: proc(t: ^testing.T) {
	f: Cube_Fixture
	settings := test_settings()
	settings.taa = false
	if !cube_fixture_init(t, &f, 256, 192, settings, programs = true) {return}
	defer fixture_destroy(&f)
	r := f.renderer

	lights := make([dynamic]Light_Desc, context.temp_allocator)
	// Bright orange wall lights spanning the alley, mid-alley fill lights, and
	// short-range lights near the foreground post (z = 8.5) so that the tiles
	// straddling its silhouette take more than abi.LIGHT_TILE_LIGHTS.
	for i in 0 ..< 8 {
		side := f32(-1) if i % 2 == 0 else f32(1)
		append(&lights, Light_Desc{
			position   = {side * (8.0 + 2.0 * f32(i % 2)), 0.35, 0.5 + f32(i / 2) * 1.4},
			color      = {1, 0.45, 0.1},
			intensity  = 120 * math.PI,
			range      = 24,
			radius     = 0.08,
			indirect   = 1,
			scattering = 1,
			shadowless = true,
		})
	}
	for side in ([2]f32{-1, 1}) {
		append(&lights, Light_Desc{
			position   = {side * 45.0, 0.35, 2.0},
			color      = {1, 0.45, 0.1},
			intensity  = 0.1 * math.PI,
			range      = 24,
			radius     = 0.08,
			indirect   = 1,
			scattering = 1,
			shadowless = true,
		})
	}
	for i in 0 ..< 44 {
		x := (f32(i % 7) - 3.0) * 2.8 + 0.3 * math.sin(f32(i) * 1.7)
		z := 2.0 + (f32(i / 7) - 2.5) * 2.3 + 0.3 * math.cos(f32(i) * 2.3)
		rng := f32(5.5) if i % 3 == 0 else (f32(12.0) if i % 3 == 1 else f32(20.0))
		bright := (i % 11 == 0)
		inten := (f32(14.0) if bright else f32(0.25)) * math.PI
		col := Vec3{1, 0.5, 0.15} if bright else Vec3{0.3, 0.5, 1.0}
		l := Light_Desc{position = {x, 0.5 + 0.3 * f32(i % 6), z}, color = col, intensity = inten, range = rng, radius = 0.06, indirect = 1, scattering = 1, shadowless = true}
		if i % 2 == 1 {
			l.position.y += 0.4
			l.direction = linalg.normalize(Vec3{math.sin(f32(i) * 1.1) * 0.45, -1, math.cos(f32(i) * 1.3) * 0.45})
			l.cone = 0.8
			l.inner = 0.6
		}
		append(&lights, l)
	}
	for i in 0 ..< 64 {
		x := 0.35 + (f32(i % 8) - 3.5) * 0.25
		z := 8.5 + (f32(i / 8) - 3.5) * 0.25
		append(&lights, Light_Desc{
			position   = {x, 2.35 + 0.1 * f32(i % 4), z},
			color      = {0.5, 0.7, 1.0},
			intensity  = 0.2 * math.PI,
			range      = 1.6,
			radius     = 0.05,
			indirect   = 1,
			scattering = 1,
			shadowless = true,
		})
	}

	camera := Camera{position = {0, 2.2, 12}, forward = {0, -0.32, -1}, up = {0, 1, 0}, fov_y = 50, near = 0.1, far = 100, exposure = UNIT_EXPOSURE}
	post_pos := Vec3{0.35, 1.0, 8.5}
	post_size := Vec3{0.35, 2.0, 0.35}
	instances := [2]Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {32, 0.2, 32}), tint = {0.5, 0.5, 0.5}},
		{object_id = 2, mesh = f.cube, transform = trs(post_pos, post_size), tint = {0.5, 0.5, 0.5}},
	}

	// Render unobstructed floor without the foreground post.
	scene_given(r, instances[:1], lights[:], {}, {})
	renderer_camera_cut(r)
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Local_Lights}}), r.error)}
	rhi.device_wait_idle(f.device)
	without_post, w, h, ok1 := golden_capture(r)
	testing.expect(t, ok1, r.error)
	if !ok1 {return}
	defer delete(without_post)

	// Render with the foreground post creating a sharp depth silhouette.
	scene_given(r, instances[:2], lights[:], {}, {})
	renderer_camera_cut(r)
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera, inspection = {mode = .Local_Lights}}), r.error)}
	rhi.device_wait_idle(f.device)
	with_post, _, _, ok2 := golden_capture(r)
	testing.expect(t, ok2, r.error)
	if !ok2 {return}
	defer delete(with_post)

	// Project the post's 8 corners to exclude pixels covered by the post itself.
	x0, y0, x1, y1 := w, h, 0, 0
	half := 0.5 * post_size
	for sx in ([2]f32{-1, 1}) {
		for sy in ([2]f32{-1, 1}) {
			for sz in ([2]f32{-1, 1}) {
				pt := project(r, camera, post_pos + {sx * half.x, sy * half.y, sz * half.z})
				x0 = min(x0, pt.x)
				y0 = min(y0, pt.y)
				x1 = max(x1, pt.x)
				y1 = max(y1, pt.y)
			}
		}
	}
	// Margin of 2 px around the projected post; still well inside the tiles straddling x0 and x1.
	x0 -= 2; y0 -= 2; x1 += 2; y1 += 2

	max_tile_diff := 0
	checked := 0
	for y in max(y0, 0) ..< min(y1, h) {
		for x in 0 ..< w {
			if x >= x0 && x <= x1 {continue}
			// Check floor pixels in the tiles straddling the post silhouette
			// and one tile beside them.
			tx := x / abi.LIGHT_TILE
			if tx < x0 / abi.LIGHT_TILE - 1 || tx > x1 / abi.LIGHT_TILE + 1 {continue}
			idx := (y * w + x) * 4
			if max(without_post[idx], without_post[idx + 1], without_post[idx + 2]) < 4 {continue}
			checked += 1
			for c in 0 ..< 3 {
				max_tile_diff = max(max_tile_diff, abs(int(with_post[idx + c]) - int(without_post[idx + c])))
			}
		}
	}
	testing.expect(t, checked > 32, "floor pixels inside silhouette-straddling tiles were checked")
	testing.expectf(t, max_tile_diff <= 1, "unobstructed floor pixels beside the depth edge changed by %d of 255 across its tile", max_tile_diff)
	expect_clean(t, f.device)
}
