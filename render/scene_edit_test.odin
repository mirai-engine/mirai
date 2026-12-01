package mirai_render

import "core:fmt"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:testing"
import "mirai:asset"
import "mirai:render/abi"
import mm "mirai:std/math"

// A catalog of the version the parser reads, holding programs (a JSON array).
@(private)
catalog_text :: proc(programs: string) -> []u8 {
	return transmute([]u8)fmt.tprintf(`{{"version":%d,"programs":%s}}`, abi.SHADER_CATALOG_VERSION, programs)
}

// A square grid on the ground, two triangles per cell, the far half in slot 1.
@(private)
edit_grid :: proc(cells: int, size: f32, height: f32 = 0) -> (vertices: [dynamic]Gpu_Vertex, indices: [dynamic]u32) {
	for z in 0 ..= cells {
		for x in 0 ..= cells {
			u, v := f32(x) / f32(cells), f32(z) / f32(cells)
			append(&vertices, Gpu_Vertex{
				position = {(u - 0.5) * size, height, (v - 0.5) * size}, normal = mm.normal_pack({0, 1, 0}), uv = {u, v}, uv1 = {u, v}, tangent = mm.tangent_pack({1, 0, 0}, 1),
				color = mm.rgba8_pack({u, 1, v, 1}), material = 1 if z > cells / 2 else 0,
			})
		}
	}
	row := u32(cells + 1)
	for z in 0 ..< u32(cells) {
		for x in 0 ..< u32(cells) {
			a := z * row + x
			append(&indices, a, a + row, a + 1, a + 1, a + row, a + row + 1)
		}
	}
	return
}

// The vertex mesh_add takes for a packed one.
@(private = "file")
edit_plain :: proc(v: Gpu_Vertex) -> Mesh_Vertex {
	tangent, sign := mm.tangent_unpack(v.tangent)
	return {
		position = v.position, normal = mm.normal_unpack(v.normal), uv = v.uv, uv1 = v.uv1, tangent = {tangent.x, tangent.y, tangent.z, sign},
		color = {f32(v.color & 0xff) / 255, f32(v.color >> 8 & 0xff) / 255, f32(v.color >> 16 & 0xff) / 255},
	}
}

// Registers a grid of edit_grid as mesh_add does: the material of a vertex
// is the row its slot (Gpu_Vertex.material) names in rows.
@(private)
edit_add :: proc(r: ^Renderer, packed: []Gpu_Vertex, indices: []u32, rows: []u32) -> (Mesh_Handle, bool) {
	plain := make([]Mesh_Vertex, len(packed), context.temp_allocator)
	for v, i in packed {
		if int(v.material) >= len(rows) {return 0, false}
		plain[i] = edit_plain(v)
		plain[i].material = Material_Handle(rows[v.material])
		plain[i].slot = v.material + 1
	}
	return mesh_add(r, plain, indices)
}

@(test)
mesh_add_makes_a_slot_of_each_material_and_refuses_what_it_cannot_store :: proc(t: ^testing.T) {
	packed, indices := edit_grid(16, 4)
	defer delete(packed)
	defer delete(indices)
	rows := [2]u32{3, 1}
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	handle, added := edit_add(r, packed[:], indices[:], rows[:])
	if !testing.expect(t, added) {return}
	record := r.scene.meshes[handle]
	testing.expect_value(t, record.slot_count, u32(2))
	testing.expect(t, r.scene.values.rows[record.slot_word] == 3 | 1 << 24 && r.scene.values.rows[record.slot_word + 1] == 1 | 2 << 24, "a slot holds the row and the source slot")
	testing.expect_value(t, record.triangle_count, u32(len(indices) / 3))
	g := record.geometry
	covered := [2]u32{}
	for run in g.runs[g.levels[0].first_run:][:g.levels[0].run_count] {covered[run.slot] += run.index_count}
	testing.expect(t, len(g.chains) == 1 && covered[0] > 0 && covered[1] > 0 && covered[0] + covered[1] == u32(len(indices)), "the runs of the finest level hold every triangle, by slot")
	testing.expect_value(t, len(r.scene.materials), 4)
	far := packed[len(packed) - 6:]
	_, out_of_range := edit_add(r, far, []u32{0, 2, 9}, rows[:])
	testing.expect(t, !out_of_range, "an index past the vertices")
	_, not_triangles := edit_add(r, far, []u32{0, 2}, rows[:])
	testing.expect(t, !not_triangles, "indices that are not triangles")
	testing.expect_value(t, mesh_count(r), 1)
}

@(test)
material_rows_go_to_the_gpu_alone_and_only_when_their_values_change :: proc(t:^testing.T) {
    r:=new(Renderer);defer free(r)
    r.allocator=context.allocator
    scene_init(r)
    defer scene_destroy(r)
    s:=&r.scene
    vertices,indices:=edit_grid(4,2)
    defer delete(vertices);defer delete(indices)
    handle,_:=edit_add(r,vertices[:],indices[:],{1,2})
    materials:=[3]Material_Desc{DEFAULT_MATERIAL,DEFAULT_MATERIAL,DEFAULT_MATERIAL}
    materials_set(r,materials[:])
    scene_given(r,{Instance_Desc{object_id=1,mesh=handle,transform=Mat4(1)}},nil,{},{})
    uploaded :: proc(s:^Scene_State) {
        s.materials_dirty=false
        clear(&s.material_ranges)
    }
    uploaded(s)
    materials_set(r,materials[:])
    testing.expect(t,!s.materials_dirty && len(s.material_ranges)==0,"the same table changes nothing")

    materials[1].roughness=0.2
    materials_update(r,materials[:],{2})
    testing.expect(t,!s.materials_dirty && len(s.material_ranges)==1 && s.material_ranges[0]==Pool_Range{2,1},"the row that changed goes alone")
    testing.expect_value(t,s.materials[2].roughness,f32(0.2))
    uploaded(s)
    materials[1].occlusion_strength=0.25
    materials_update(r,materials[:],{2})
    testing.expect(t,len(s.material_ranges)==1)
    uploaded(s)
    materials[1].roughness=0.9
    materials_update(r,materials[:],{2})
    uploaded(s)
    materials[2].base_color={0,0,1}
    materials_update(r,materials[:],{3})
    testing.expect(t,len(s.material_ranges)==1)

    uploaded(s)
    testing.expect(t,s.instances[0].meta.w&INSTANCE_FLAG_TRANSLUCENT==0)
    materials[0].alpha_mode,materials[0].opacity=.Blend,0.5
    materials_update(r,materials[:],{1})
    testing.expect(t,s.instances[0].meta.w&INSTANCE_FLAG_TRANSLUCENT!=0,"a row that blends makes its instances blended")

    uploaded(s)
    more:=[5]Material_Desc{materials[0],materials[1],materials[2],DEFAULT_MATERIAL,DEFAULT_MATERIAL}
    more[4].base_color={1,0,0}
    materials_update(r,more[:],{5})
    testing.expect_value(t,len(s.materials),6)
    testing.expect(t,!s.materials_dirty && s.materials[5].base_color=={1,0,0},"a row past the table grows it")

    many:=make([]Material_Desc,2*MATERIAL_RANGES_MAX+2)
    defer delete(many)
    for &m in many {m=DEFAULT_MATERIAL}
    materials_set(r,many)
    uploaded(s)
    rows:=make([]u32,MATERIAL_RANGES_MAX+1)
    defer delete(rows)
    for &row,i in rows {
        row=u32(2*i+1)
        many[row-1].roughness=0.5
    }
    materials_update(r,many,rows)
    testing.expect(t,s.materials_dirty && len(s.material_ranges)==0,"past the ranges the whole table goes")
}

@(test)
scene_update_replaces_geometry_and_classification_and_keeps_other_rows :: proc(t:^testing.T) {
    r:=new(Renderer);defer free(r)
    r.allocator=context.allocator
    scene_init(r)
    defer scene_destroy(r)
    vertices,indices:=edit_grid(4,2)
    defer delete(vertices);defer delete(indices)
    handle,_:=edit_add(r,vertices[:],indices[:],{0,1})
    blend:=DEFAULT_MATERIAL
    blend.opacity,blend.alpha_mode=0.5,.Blend
    materials_set(r,{DEFAULT_MATERIAL,blend})
    original:=Instance_Desc{object_id=1,mesh=handle,transform=Mat4(1),tint={1,0,0},overlays={count=1,entries={0={material=1,enabled=true}}}}
    scene_given(r,{original,Instance_Desc{object_id=2,mesh=handle,transform=Mat4(1),tint={0,1,0}}},nil,{},{})
    kept:=r.scene.instances[0]
    r.scene.instances_dirty=false
    replacement:=Instance_Desc{object_id=2,copy_owner=1,mesh=handle,transform=Mat4(1),material=2,tint={0,0,1}}
    testing.expect(t,scene_update(r,1,{replacement}))
    testing.expect_value(t,r.scene.instances[0],kept)
    testing.expect(t,!r.scene.instances_dirty && r.scene.instances[1].meta.w&INSTANCE_FLAG_TRANSLUCENT!=0)
    testing.expect(t,scene_update(r,2,{original}))
    testing.expect_value(t,len(r.scene.instances),3)
    testing.expect(t,scene_update(r,1,nil,true))
    testing.expect_value(t,len(r.scene.instances),1)
    testing.expect(t,mesh_remove(r,handle))
}

@(test)
program_catalog_names_the_programs_and_packs_their_parameters :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	defer program_catalog_destroy(&r.programs)
	if !fixture_catalog(t, r) {return}
	grid := program_find(r, "Grid", .Surface)
	if !testing.expect(t, grid != nil) {return}
	testing.expect(t, grid.id != 0 && grid.domain == .Surface)
	testing.expect(t, program_find(r, "Grid", .Postprocess) == nil && program_find(r, "Nothing", .Surface) == nil)
	testing.expect_value(t, program_find(r, "ColorGrade", .Postprocess).id, u32(1))
	params := program_defaults(grid)
	color := program_parameter(grid, "color")
	testing.expect(t, color != nil && color.color && color.components == 3 && color.offset == 0)
	testing.expect_value(t, params[0].xyz, Vec3{0.42, 0.42, 0.42})
	testing.expect(t, program_parameter_set(&params, color, {0.5, 0.25, 1, 0}))
	testing.expect_value(t, params[0].xyz, Vec3{0.5, 0.25, 1})
	testing.expect(t, !program_parameter_set(&params, color, {2, 0, 0, 0}), "a value outside the range of the parameter is refused")
	testing.expect_value(t, params[0].xyz, Vec3{0.5, 0.25, 1})
	testing.expect(t, program_parameter(grid, "nothing") == nil)

	text := `[{"id":3,"name":"Paint","domain":"Surface","size":24,"parameters":[
		{"name":"image","kind":"Texture","components":1,"offset":0,"srgb":true},
		{"name":"steps","kind":"Int","components":2,"offset":4,"defaults":[-2,5,0,0],"min":-8,"max":8,"group":"Pattern"},
		{"name":"on","kind":"Bool","components":1,"offset":12,"defaults":[1,0,0,0],"min":0,"max":1},
		{"name":"mask","kind":"Uint","components":1,"offset":16,"defaults":[7,0,0,0],"min":0,"max":4294967295}]}]`
	catalog, parsed := program_catalog_parse(catalog_text(text))
	if !testing.expect(t, parsed) {return}
	defer program_catalog_destroy(&catalog)
	paint := &catalog.programs[0]
	words := transmute([64]u32)program_defaults(paint)
	testing.expect_value(t, words[0], GPU_NONE)
	testing.expect_value(t, transmute(i32)words[1], i32(-2))
	testing.expect_value(t, words[2], u32(5))
	testing.expect_value(t, words[3], u32(1))
	testing.expect_value(t, words[4], u32(7))
	testing.expect(t, paint.parameters[1].group == "Pattern" && paint.parameters[0].group == "", "a parameter keeps its group")
	values := transmute([16]Vec4)words
	testing.expect_value(t, program_parameter_get(&values, &paint.parameters[1]), [4]f64{-2, 5, 0, 0})
	testing.expect_value(t, program_parameter_get(&values, &paint.parameters[2]), [4]f64{1, 0, 0, 0})
	testing.expect_value(t, program_parameter_get(&values, &paint.parameters[3]), [4]f64{7, 0, 0, 0})
	testing.expect_value(t, program_parameter_get(&values, &paint.parameters[0]), [4]f64{})
	testing.expect_value(t, program_parameter_get(&params, color), [4]f64{0.5, 0.25, 1, 0})
	testing.expect(t, !program_parameter_set(&values, &paint.parameters[1], {1.5, 0, 0, 0}), "an integer parameter takes whole numbers")
	testing.expect(t, !program_parameter_set(&values, &paint.parameters[0], {1, 0, 0, 0}), "a texture is not a number")
	testing.expect(t, paint.parameters[0].srgb && program_parameter_set_texture(r, &values, &paint.parameters[0], 0))
	testing.expect(t, !program_parameter_set_texture(r, &values, &paint.parameters[1], 0))
	broken := `[{"id":1,"name":"Wide","domain":"Surface","size":8,"parameters":[{"name":"far","kind":"Float","components":4,"offset":248}]}]`
	_, wide := program_catalog_parse(catalog_text(broken))
	testing.expect(t, !wide, "a parameter past the 256 bytes of a row makes the catalog invalid")
	at_limit, at_limit_ok := program_catalog_parse(catalog_text(`[{"id":1023,"name":"Last","domain":"Surface","size":0,"parameters":[]}]`))
	testing.expect(t, at_limit_ok, "Surface program id 1023 fits within POINTS_PROGRAM_CAPACITY")
	if at_limit_ok {program_catalog_destroy(&at_limit)}
	_, over_limit := program_catalog_parse(catalog_text(`[{"id":1024,"name":"TooFar","domain":"Surface","size":0,"parameters":[]}]`))
	testing.expect(t, !over_limit, "Surface program id 1024 exceeds POINTS_PROGRAM_CAPACITY")
	vfx_over, vfx_over_ok := program_catalog_parse(catalog_text(`[{"id":1024,"name":"Particle","domain":"Vfx","size":0,"parameters":[]}]`))
	testing.expect(t, vfx_over_ok, "the Surface program ceiling applies to Surface programs alone")
	if vfx_over_ok {program_catalog_destroy(&vfx_over)}
	Detail :: struct {text: string, valid: bool}
	for c in ([]Detail{
		{`[{"id":1,"name":"Fine","domain":"Surface","size":0,"parameters":[],"detail":0.02}]`, true},
		{`[{"id":1,"name":"Inside","domain":"Surface","size":0,"parameters":[],"detail":-1}]`, false},
		{`[{"id":1,"name":"Graded","domain":"Postprocess","size":0,"parameters":[],"detail":0.02}]`, false},
	}) {
		detailed, valid := program_catalog_parse(catalog_text(c.text))
		testing.expectf(t, valid == c.valid, "%s: a detail is metres of a Surface program", c.text)
		if valid {
			testing.expect_value(t, detailed.programs[0].detail, f32(0.02))
			program_catalog_destroy(&detailed)
		}
	}
}

@(test)
program_catalog_keeps_the_ui_programs_apart :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	defer program_catalog_destroy(&r.programs)
	for name in ([]string{"Ui_Radial_Wipe", "Ui_Dissolve", "Ui_Shine", "Ui_Gradient_Sweep", "Ui_Slant", "Ui_Radial_Gradient", "Ui_Rays", "Ui_Polygon"}) {
		program := program_find(r, name, .Ui)
		testing.expectf(t, program != nil && program.size <= 16, "%s is a ui program of the engine", name)
		testing.expectf(t, program_find(r, name, .Postprocess) == nil && program_find(r, name, .Surface) == nil, "%s is of the ui domain alone", name)
	}
	testing.expect(t, program_find(r, "ColorGrade", .Ui) == nil)
	text := `[{"id":4,"name":"Wipe","domain":"Ui","size":8,"parameters":[
		{"name":"fill","kind":"Float","components":1,"offset":0,"defaults":[1,0,0,0],"min":0,"max":1},
		{"name":"start","kind":"Float","components":1,"offset":4,"min":-1,"max":1}]}]`
	catalog, parsed := program_catalog_parse(catalog_text(text))
	if !testing.expect(t, parsed) {return}
	defer program_catalog_destroy(&catalog)
	wipe := &catalog.programs[0]
	testing.expect(t, wipe.domain == .Ui && wipe.id == 4 && len(wipe.parameters) == 2)
	testing.expect_value(t, program_defaults(wipe)[0], Vec4{1, 0, 0, 0})
	unknown := `[{"id":1,"name":"Fog","domain":"Volume","size":0,"parameters":[]}]`
	_, known := program_catalog_parse(catalog_text(unknown))
	testing.expect(t, !known, "a domain the renderer does not know makes the catalog invalid")
}

@(test)
how_wet_an_instance_is_stays_with_its_identity_and_changes_no_light :: proc(t:^testing.T) {
    r:=new(Renderer);defer free(r)
    r.allocator=context.allocator
    scene_init(r)
    defer scene_destroy(r)
    vertices,indices:=edit_grid(4,2)
    defer delete(vertices);defer delete(indices)
    handle,_:=edit_add(r,vertices[:],indices[:],{0,1})
    materials_set(r,{DEFAULT_MATERIAL})
    a:=Instance_Desc{object_id=1,mesh=handle,transform=Mat4(1),tint={1,1,1}}
    b:=Instance_Desc{object_id=2,mesh=handle,transform=Mat4(1),tint={1,1,1}}
    scene_given(r,{a,b},nil,{},{})
    s:=&r.scene
    testing.expect(t,scene_set_instance_wet(r,1,0.75))
    testing.expect_value(t,s.instances[1].wet,f32(0.75))
    testing.expect_value(t,s.instances[0].wet,f32(0))
    testing.expect(t,!scene_set_instance_wet(r,2,1),"a descriptor the scene does not have")
    testing.expect(t,!scene_set_instance_wet(r,1,max(f32)*2),"a value that is not finite")
    testing.expect(t,scene_set_instance_wet(r,0,4))
    testing.expect_value(t,s.instances[0].wet,f32(1))
    testing.expect(t,scene_set_instance_wet(r,0,0))
    moved:=Mat4(1);moved[0,3]=2
    scene_move(r,{1},{moved})
    testing.expect(t,scene_tint(r,{1},{{0.5,0.5,0.5}},{{0,0,0}}))
    testing.expect_value(t,s.instances[1].wet,f32(0.75))
    // Moved to another index, as the sync closes a gap with the last, it keeps it.
    testing.expect(t,scene_update(r,0,{b}) && scene_instance_was(r,0,1) && scene_update(r,1,nil,true))
    testing.expect_value(t,s.instances[0].wet,f32(0.75))
    testing.expect(t,scene_update(r,0,{b}))
    testing.expect_value(t,s.instances[0].wet,f32(0.75))
    other:=b
    other.object_id=3
    testing.expect(t,scene_update(r,0,{other}))
    testing.expect_value(t,s.instances[0].wet,f32(0))
}

// A spot or a rectangle keeps the texture it projects in the image word of
// its record, a spot also the right of it across its cone, and a rectangle
// shows it in place of the emission of its material. A light without one
// keeps the record it has without the field; a point light projects none.
@(test)
a_light_keeps_the_texture_it_projects_in_its_record :: proc(t: ^testing.T) {
	r := new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	spot := Light_Desc{position = {0, 2, 0}, color = 1, intensity = 10, range = 5, radius = 0.1, direction = {0, -1, 0}, cone = 0.5, inner = 0.8, texture_axis = {1, 0.5, 0}, indirect = 1, scattering = 1}
	rect := Light_Desc{position = {0, 2, 0}, color = 1, intensity = 10, range = 5, direction = {0, -1, 0}, axis = {1, 0, 0}, size = {1, 2}, material = 4, indirect = 1, scattering = 1}
	point := Light_Desc{position = {0, 2, 0}, color = 1, intensity = 10, range = 5, radius = 0.1, texture_axis = {1, 0, 0}, indirect = 1, scattering = 1}
	projected := GPU_LIGHT_TEXTURE | texture_entry(2)
	cases := [?]struct {name: string, light: Light_Desc, texture: Texture_Handle, size: Vec3, image: u32}{
		{"a spot without a texture", spot, 0, {0.1, 0, 0}, 0},
		{"a spot with one", spot, 3, {0.1, 0, 0}, projected},
		{"a rectangle that shows its material", rect, 0, {0, 0.5, 1}, 4},
		{"a rectangle that shows its texture", rect, 3, {0, 0.5, 1}, projected},
		{"a point light", point, 3, {0.1, 0, 0}, 0},
	}
	for c in cases {
		light := c.light
		light.texture = c.texture
		if !testing.expect(t, scene_given(r, nil, {light}, {}, {})) {return}
		l := r.scene.lights[0]
		testing.expectf(t, l.size.xy == c.size.xy && transmute(u32)l.size.w == c.image, "%s: size %v, image %x", c.name, l.size, transmute(u32)l.size.w)
		if c.size.z != 0 {testing.expectf(t, l.size.z == c.size.z, "%s: the half height %v", c.name, l.size.z)}
		// The right of the texture of a spot lies across its cone, along the right
		// given, next to the share of its angle it shines whole within (light_spot_bits).
		bits := transmute(u32)l.size.z
		if c.light.cone > 0 {
			testing.expectf(t, abs(light_spot_inner(l) - 0.8) < 1e-6, "%s: it shines whole within %v of its angle", c.name, light_spot_inner(l))
			if c.texture != 0 {
				axis :: proc(bits: u32) -> f32 {return f32(bits & 0xfff) / 4095 * 2 - 1}
				right := mm.octahedral_decode({axis(bits), axis(bits >> 12)})
				testing.expectf(t, abs(right.x - 1) < 1e-3 && abs(right.y) < 1e-3 && abs(right.z) < 1e-3, "%s: its right %v", c.name, right)
			} else {
				testing.expectf(t, bits & 0xffffff == 0, "%s: no right of a texture, %x", c.name, bits)
			}
		} else if c.size.z == 0 {
			testing.expectf(t, l.size.z == 0, "%s: no right of a texture, %v", c.name, l.size.z)
		}
	}
}

@(private)
instance_touched :: proc(s:^Scene_State,index:u32) -> bool {return s.touched[index>>6]&(u64(1)<<(index&63))!=0}

// The instances that changed go to the GPU alone, in runs of the table,
// however many they are: the others are neither sent nor walked. What moved
// is drawn in motion by the frame that sends it and goes once more, at rest.
@(test)
touched_instances_go_in_runs_of_the_table_however_many_they_are :: proc(t:^testing.T) {
    r:=new(Renderer);defer free(r)
    r.allocator=context.allocator
    scene_init(r)
    defer scene_destroy(r)
    vertices,indices:=edit_grid(1,1)
    defer delete(vertices);defer delete(indices)
    handle,_:=edit_add(r,vertices[:],indices[:],{0,0})
    at :: proc(i:int,y:f32=0) -> Mat4 {m:=Mat4(1);m[0,3],m[1,3],m[2,3]=f32(i%40)*2,y,f32(i/40)*2;return m}
    descs:=make([]Instance_Desc,1000);defer delete(descs)
    for &desc,i in descs {desc={object_id=u64(i+1),mesh=handle,transform=at(i),tint={1,1,1}}}
    testing.expect(t,scene_given(r,descs,nil,{},{}))
    s:=&r.scene
    // The table goes whole once.
    touched_settle(s);touched_settle(s)
    testing.expect_value(t,s.touched_count,0)
    s.instances_dirty=false
    rest:=make([]Gpu_Instance,len(s.instances));defer delete(rest)
    copy(rest,s.instances[:])

    // 300 move: a run of 250 that crosses words of the set, and 50 apart from each other.
    moved:=make([dynamic]u32);defer delete(moved)
    places:=make([dynamic]Mat4);defer delete(places)
    for i in 100..<350 {append(&moved,u32(i));append(&places,at(i,1))}
    for i in 0..<50 {append(&moved,u32(500+i*3));append(&places,at(500+i*3,1))}
    testing.expect(t,scene_move(r,moved[:],places[:]))
    // Given the same places again, none moves and each still goes once.
    testing.expect(t,scene_move(r,moved[:10],places[:10]))
    testing.expect(t,!s.instances_dirty,"the table does not go whole")
    testing.expect_value(t,s.touched_count,300)
    runs,rows:=0,0
    for range,ok:=touched_range(s,0);ok;range,ok=touched_range(s,range.first+range.count) {
        if runs==0 {testing.expect_value(t,range,Pool_Range{100,250})}
        else {testing.expect_value(t,range,Pool_Range{u32(500+(runs-1)*3),1})}
        runs+=1
        rows+=int(range.count)
    }
    testing.expect_value(t,runs,51)
    testing.expect_value(t,rows,300)

    // The frame that sends them draws their motion: they go once more, at rest, and then no more.
    touched_settle(s)
    testing.expect_value(t,s.touched_count,300)
    for index in moved {testing.expect(t,s.instances[index].prev_world==s.instances[index].world)}
    touched_settle(s)
    testing.expect_value(t,s.touched_count,0)
    _,any:=touched_range(s,0)
    testing.expect(t,!any)
    still:=true
    for inst,i in s.instances {if i<100 || i>=350 && (i<500 || i>=650 || (i-500)%3!=0) {still&&=inst==rest[i]}}
    testing.expect(t,still,"what did not move was not written")

    // A set that moves some marks those alone to go again at rest.
    for index,i in moved {descs[index].transform=places[i]}
    descs[7].transform,descs[64].transform,descs[999].transform=at(7,2),at(64,2),at(999,2)
    testing.expect(t,scene_given(r,descs,nil,{},{}))
    testing.expect(t,s.touched_count==3 && instance_touched(s,7) && instance_touched(s,64) && instance_touched(s,999))
    // An instance the table no longer has is touched no more.
    testing.expect(t,scene_update(r,900,nil,true))
    testing.expect(t,s.touched_count==2 && len(s.instances)==900)
    testing.expect(t,scene_tint(r,{899,898},{{1,0,0},{1,1,1}},{{},{}}))
    testing.expect(t,s.touched_count==3 && instance_touched(s,899) && !instance_touched(s,898),"the tint it had touches nothing")
    // An instance given again with another highlight goes alone, and changes no light; given again as they are, none goes.
    touched_settle(s);touched_settle(s)
    s.instances_dirty=false
    descs[5].highlight=2
    testing.expect(t,scene_update(r,5,descs[5:6]))
    testing.expect(t,!s.instances_dirty && s.touched_count==1 && instance_touched(s,5) && s.highlighted==1)
    touched_settle(s)
    testing.expect(t,scene_update(r,0,descs[:890]))
    testing.expect(t,!s.instances_dirty && s.touched_count==0 && s.highlighted==1)
}

// What the scene answers of an instance it was given: the rows of the
// material table it shows, its mesh and where it is in the world, whatever
// the origin of the renderer.
@(test)
the_scene_answers_what_an_instance_shows_and_where_it_is :: proc(t:^testing.T) {
    r:=new(Renderer);defer free(r)
    r.allocator=context.allocator
    scene_init(r)
    defer scene_destroy(r)
    vertices,indices:=edit_grid(1,1)
    defer delete(vertices);defer delete(indices)
    handle,_:=edit_add(r,vertices[:],indices[:],{0,0})
    materials_set(r,{DEFAULT_MATERIAL,DEFAULT_MATERIAL,DEFAULT_MATERIAL})
    r.origin={2048,0,-4096}
    desc:=Instance_Desc{object_id=1,mesh=handle,transform=Mat4(1),material=2,tint={1,1,1},overlays={count=1,entries={0={material=1,enabled=true}}}}
    desc.transform[0,3],desc.transform[1,3],desc.transform[2,3]=2050.5,3,-4000.25
    desc.slot_materials[0]=3
    testing.expect(t,scene_given(r,{desc},nil,{},{}))
    material,slots,overlays,shown:=scene_instance_materials(r,0)
    testing.expect(t,shown && material==2 && slots[0]==3 && slots[1]==0 && overlays.count==1 && overlays.entries[0].material==1)
    mesh,transform,placed:=scene_instance_placed(r,0)
    testing.expect(t,placed && mesh==handle)
    testing.expect_value(t,transform,desc.transform)
    // Described again in another place of the list, it keeps the motion from where it was.
    other:=desc
    other.object_id=5
    testing.expect(t,scene_update(r,1,{other}))
    was:=r.scene.instances[1].world
    other.transform[1,3]=4
    testing.expect(t,scene_update(r,0,{other}) && scene_instance_was(r,0,1) && !scene_instance_was(r,0,9))
    testing.expect(t,r.scene.instances[0].prev_world==was && r.scene.instances[0].world!=was)
    // A mesh the scene does not have is refused, and the scene stays as it was.
    testing.expect(t,!scene_update(r,0,{desc,Instance_Desc{object_id=2,mesh=Mesh_Handle(99),transform=Mat4(1)}},true) && len(r.scene.instances)==2)
    testing.expect(t,scene_update(r,1,nil,true))
    for missing in ([2]u32{1,7}) {
        _,_,_,shown=scene_instance_materials(r,missing)
        _,_,placed=scene_instance_placed(r,missing)
        testing.expect(t,!shown && !placed)
    }
}

// The values an instance gives over the rows of its materials are words of
// its own in the index pool: another value touches that instance alone, no
// row of the material table, and what goes gives its words back.
@(test)
the_values_of_an_instance_cost_words_of_the_pool_and_no_material_row :: proc(t:^testing.T) {
    r:=new(Renderer);defer free(r)
    r.allocator=context.allocator
    scene_init(r)
    defer scene_destroy(r)
    vertices,indices:=edit_grid(4,2)
    defer delete(vertices);defer delete(indices)
    handle,_:=edit_add(r,vertices[:],indices[:],{0,1})
    materials_set(r,{DEFAULT_MATERIAL,DEFAULT_MATERIAL})
    s:=&r.scene
    COUNT :: 1000
    descs:=make([]Instance_Desc,COUNT,context.temp_allocator)
    // The row with other values, as an instance holds what it differs in.
    held :: proc(r:^Renderer,given:Material_Desc) -> (values:Instance_Material_Values) {
        instance_material_values_hold(r,&values,1,DEFAULT_MATERIAL,given)
        return
    }
    rough:=DEFAULT_MATERIAL
    for &desc,i in descs {
        desc={object_id=u64(i+1),mesh=handle,transform=Mat4(1),tint={1,1,1}}
        rough.roughness=f32(i+1)/(2*COUNT)
        desc.material_values=held(r,rough)
    }
    rows,words:=len(s.materials),len(s.values.rows)
    if !testing.expect(t,scene_given(r,descs,nil,{},{})) {return}
    // What a thousand entities with a roughness of their own cost: before, a row of the table each.
    block:=INSTANCE_VALUES_HEADER+INSTANCE_ROW_WORDS
    testing.expect_value(t,len(s.materials),rows)
    testing.expect_value(t,len(s.values.rows)-words,COUNT*block)
    testing.expect_value(t,instance_material(s,s.instances[7].material_values,1).roughness,f32(8)/(2*COUNT))

    // Another value of one instance: its words alone go to the GPU, and no light changes around it.
    clear(&s.values.dirty)
    for &word in s.touched {word=0}
    s.touched_count=0
    version:=s.material_versions[1] if len(s.material_versions)>1 else 0
    rough.roughness=0.75
    next:=held(r,rough)
    testing.expect(t,scene_tint(r,{7,8},{{1,1,1},{1,1,1}},{{},{}},{next,descs[8].material_values}))
    testing.expect(t,len(s.values.dirty)==1 && int(s.values.dirty[0].count)==block,"the words of that instance alone")
    testing.expect_value(t,s.touched_count,1)
    testing.expect_value(t,len(s.materials),rows)
    testing.expect_value(t,s.material_versions[1] if len(s.material_versions)>1 else 0,version)
    testing.expect_value(t,instance_material(s,s.instances[7].material_values,1).roughness,f32(0.75))
    // A tint and values that change in one call: the instance takes both.
    tinted:=rough
    tinted.roughness=0.5
    testing.expect(t,scene_tint(r,{7},{{0.5,0.5,0.5}},{{}},{held(r,tinted)}))
    testing.expect_value(t,instance_own(s,s.instances[7].material_values).tint,Vec3{0.5,0.5,0.5})
    testing.expect_value(t,instance_material(s,s.instances[7].material_values,1).roughness,f32(0.5))
    glow:=rough
    glow.emission={4,4,4}
    testing.expect(t,scene_tint(r,{7},{{1,1,1}},{{}},{held(r,glow)}))
    // A fade given in place blends no row that is not blended: the raster
    // leaves its pixels out, and the maps of the shadows test every triangle.
    faded:=next
    faded.fade=0.25
    testing.expect(t,scene_tint(r,{7},{{1,1,1}},{{}},{faded}) && s.instances[7].meta.w&INSTANCE_FLAG_TRANSLUCENT==0)
    testing.expect(t,s.instances[7].meta.w&INSTANCE_FLAG_ALPHA_TESTED!=0 && instance_material(s,s.instances[7].material_values,1).opacity==1)
    masked:=rough
    masked.alpha_mode=.Mask
    faded=held(r,masked)
    faded.fade=0.5
    testing.expect(t,scene_tint(r,{7},{{1,1,1}},{{}},{faded}) && s.instances[7].meta.w&INSTANCE_FLAG_TRANSLUCENT==0 && len(s.materials)==rows)
    testing.expect_value(t,instance_material(s,s.instances[7].material_values,1).opacity,f32(1))
    // A blended row fades by its opacity; the opaque one beside it, by a pattern.
    glass:=rough
    glass.alpha_mode,glass.opacity=.Blend,0.8
    faded=held(r,glass)
    faded.fade=0.5
    testing.expect(t,scene_tint(r,{7},{{1,1,1}},{{}},{faded}) && s.instances[7].meta.w&INSTANCE_FLAG_TRANSLUCENT!=0)
    testing.expect_value(t,instance_material(s,s.instances[7].material_values,1).opacity,f32(0.4))
    testing.expect(t,!scene_tint(r,{COUNT},{{1,1,1}},{{}},{next}) && !scene_tint(r,{1},{{1,1,1}},{{}},{next,next}),"a descriptor the scene does not have, lists that differ")
    // Whatever an instance gives a row, it shows the row as the table would hold it with that.
    other:=DEFAULT_MATERIAL
    other.base_color,other.metallic,other.emission,other.specular_factor={0.2,0.4,0.6},2,{3,2,1},0.25
    other.transmission,other.ior,other.thickness,other.unlit,other.emission_mode=0.5,1.7,0.1,true,.Relative
    other.coat,other.fuzz={color={2,0.5,0.5},weight=0.5,roughness=0.25,ior=0.5},{color={0.5,0.25,1},weight=1,roughness=0.5}
    other.anisotropy,other.diffuse_transmission={amount=0.75,rotation=1},{color={0.5,1,0.25},weight=0.5}
    other.custom_params[0],other.custom_params[15]={1,2,3,4},{5,6,7,8}
    testing.expect(t,scene_tint(r,{7},{{1,1,1}},{{}},{held(r,other)}))
    want:=gpu_material(r,other)
    testing.expect_value(t,instance_material(s,s.instances[7].material_values,1),want.shared)

    // What goes gives its words back.
    testing.expect(t,scene_given(r,descs[:COUNT/2],nil,{},{}))
    testing.expect(t,scene_update(r,0,nil,true))
    testing.expect(t,scene_given(r,nil,nil,{},{}))
    testing.expect_value(t,len(s.values.rows),words)
    // Values an instance cannot hold are not there: no words past its own.
    full:=Instance_Material_Values{}
    for &entry,i in full.entries {entry={row=1,word=u32(i)|1<<INSTANCE_VALUE_COUNT_SHIFT}}
    full.count=max(u32)
    only:=Instance_Desc{object_id=1,mesh=handle,transform=Mat4(1),tint={1,1,1},material_values=full}
    testing.expect(t,scene_given(r,{only},nil,{},{}))
    testing.expect_value(t,len(s.values.rows)-words,INSTANCE_VALUES_HEADER+INSTANCE_ROW_WORDS)
}

// The rows an instance shows in place of those of its mesh are a range of the
// index pool, as long as the last slot it gives one: none for an instance
// that gives none, and any slot its mesh has, past the eighth too. A slot the
// mesh does not have and a row the table does not have give nothing.
@(test)
the_slots_of_an_instance_are_a_range_of_the_pool_and_none_without_overrides :: proc(t:^testing.T) {
    r:=new(Renderer);defer free(r)
    r.allocator=context.allocator
    scene_init(r)
    defer scene_destroy(r)
    // What every instance costs the instance table, whatever it shows.
    #assert(size_of(Gpu_Instance)==208)
    // A triangle a slot, every slot with row 1.
    SLOTS :: 12
    vertices:[SLOTS*3]Mesh_Vertex
    indices:[SLOTS*3]u32
    for &v,i in vertices {
        v={position={f32(i/3)+f32(i%3)*0.5,0,f32(i%3%2)},normal={0,1,0},color={1,1,1},material=1,slot=u32(i/3+1)}
        indices[i]=u32(i)
    }
    handle,added:=mesh_add(r,vertices[:],indices[:])
    if !testing.expect(t,added,r.error) {return}
    materials_set(r,{DEFAULT_MATERIAL,DEFAULT_MATERIAL,DEFAULT_MATERIAL,DEFAULT_MATERIAL})
    s:=&r.scene
    if !testing.expect(t,s.meshes[handle].slot_count==SLOTS && len(s.materials)==5) {return}
    words:=len(s.values.rows)
    // The row each slot of the mesh shows in instance 0.
    shown :: proc(s:^Scene_State,handle:Mesh_Handle) -> (rows:[SLOTS]u32) {
        inst:=s.instances[0]
        mesh:=s.meshes[handle]
        for packed,k in s.values.rows[mesh.slot_word:][:mesh.slot_count] {rows[k]=instance_row(packed,inst.meta.y,instance_slots(s,inst.material_values))}
        return
    }
    Give :: struct {slot:int,row:u32} // row+1, as Instance_Desc.slot_materials takes it
    cases:=[]struct{name:string,gives:[]Give,material:Material_Handle,tint:Vec3,words:int,rows:[SLOTS]u32}{
        {"no override costs no word",nil,0,{1,1,1},0,{0..<SLOTS=1}},
        {"the first slot is a range of one",{{0,3}},0,{1,1,1},INSTANCE_VALUES_HEADER+1,{0=2,1..<SLOTS=1}},
        {"a slot past the eighth is one of its mesh",{{11,4}},0,{1,1,1},INSTANCE_VALUES_HEADER+12,{0..<11=1,11=3}},
        {"two slots, as long as the last",{{2,3},{9,4}},0,{1,1,1},INSTANCE_VALUES_HEADER+10,{0..<2=1,2=2,3..<9=1,9=3,10..<SLOTS=1}},
        {"a slot wins over the material of the instance",{{1,4}},2,{1,1,1},INSTANCE_VALUES_HEADER+2,{0=2,1=3,2..<SLOTS=2}},
        {"a slot its mesh does not have is not kept",{{SLOTS,3},{31,4}},0,{1,1,1},0,{0..<SLOTS=1}},
        {"a row the table does not have is not kept",{{5,6},{6,max(u32)}},0,{1,1,1},0,{0..<SLOTS=1}},
        {"a tint alone has no slots",nil,0,{0.5,0.25,1},INSTANCE_VALUES_HEADER,{0..<SLOTS=1}},
    }
    for c in cases {
        desc:=Instance_Desc{object_id=1,mesh=handle,transform=Mat4(1),tint=c.tint,material=c.material}
        for give in c.gives {desc.slot_materials[give.slot]=give.row}
        if !testing.expect(t,scene_given(r,{desc},nil,{},{}),c.name) {return}
        held:=len(instance_material_values_block(s,s.instances[0].material_values))
        testing.expectf(t,held==c.words && (held>0)==(s.instances[0].material_values!=0),"%s: %d words of the pool, not %d",c.name,held,c.words)
        testing.expectf(t,shown(s,handle)==c.rows,"%s: it shows %v",c.name,shown(s,handle))
        testing.expectf(t,instance_own(s,s.instances[0].material_values).tint==c.tint,"%s: its tint",c.name)
        _,slots,_,_:=scene_instance_materials(r,0)
        for give in c.gives {
            kept:=give.slot<SLOTS && give.row<=u32(len(s.materials))
            testing.expectf(t,slots[give.slot]==(give.row if kept else 0),"%s: slot %d answers %d",c.name,give.slot,slots[give.slot])
        }
        // Given again as it is, it goes nowhere.
        clear(&s.values.dirty)
        touched_settle(s);touched_settle(s)
        testing.expect(t,scene_given(r,{desc},nil,{},{}) && len(s.values.dirty)==0 && s.touched_count==0,c.name)
    }
    // Another row in a slot it gives: its words alone go, where they were.
    desc:=Instance_Desc{object_id=1,mesh=handle,transform=Mat4(1),tint={1,1,1}}
    desc.slot_materials[11]=4
    testing.expect(t,scene_given(r,{desc},nil,{},{}))
    block:=s.instances[0].material_values
    clear(&s.values.dirty)
    desc.slot_materials[11]=3
    testing.expect(t,scene_given(r,{desc},nil,{},{}) && s.instances[0].material_values==block)
    testing.expect(t,len(s.values.dirty)==1 && s.values.dirty[0]==Pool_Range{block-1,INSTANCE_VALUES_HEADER+12},"the words of its range")
    testing.expect(t,shown(s,handle)[11]==2)
    // Words that are not a range of the pool show the mesh as it is.
    head:=s.values.rows[block-1]
    s.values.rows[block-1]=max(u32)
    testing.expect(t,len(instance_slots(s,block))==0 && shown(s,handle)==[SLOTS]u32{0..<SLOTS=1})
    s.values.rows[block-1]=head
    testing.expect(t,len(instance_slots(s,max(u32)))==0 && len(instance_slots(s,u32(len(s.values.rows))+1))==0)
    // Another instance at its place keeps none of its words, and what goes gives them back.
    other:=Instance_Desc{object_id=2,mesh=handle,transform=Mat4(1),tint={1,1,1}}
    testing.expect(t,scene_given(r,{other},nil,{},{}) && s.instances[0].material_values==0 && len(s.values.rows)==words)
    testing.expect(t,scene_given(r,{desc},nil,{},{}) && len(s.values.rows)>words && scene_given(r,nil,nil,{},{}))
    testing.expect_value(t,len(s.values.rows),words)
}

