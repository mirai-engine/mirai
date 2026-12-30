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

@(private = "file")
edit_bytes :: proc(data: []$T) -> []u8 {return mem.slice_to_bytes(data)}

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
	testing.expect(t, r.scene.indices[record.slot_word] == 3 | 1 << 24 && r.scene.indices[record.slot_word + 1] == 1 | 2 << 24, "a slot holds the row and the source slot")
	testing.expect_value(t, record.level_count, u32(1))
	testing.expect_value(t, record.triangle_count, u32(len(indices) / 3))
	g, _ := record_decode(&r.scene, record, context.temp_allocator)
	slots: bit_set[0 ..< 32]
	triangles := 0
	for c in g.clusters {
		testing.expect(t, asset.cluster_triangle_count(c) <= asset.CLUSTER_TRIANGLES && asset.cluster_vertex_count(c) <= asset.CLUSTER_VERTICES)
		slots += {int(asset.cluster_slot(c))}
		triangles += int(asset.cluster_triangle_count(c))
	}
	testing.expect(t, slots == {0, 1} && triangles == len(indices) / 3, "the clusters hold every triangle, in one slot each")
	testing.expect_value(t, len(r.scene.materials), 4)
	far := packed[len(packed) - 6:]
	_, out_of_range := edit_add(r, far, []u32{0, 2, 9}, rows[:])
	testing.expect(t, !out_of_range, "an index past the vertices")
	_, not_triangles := edit_add(r, far, []u32{0, 2}, rows[:])
	testing.expect(t, !not_triangles, "indices that are not triangles")
	testing.expect_value(t, mesh_count(r), 1)
}

@(test)
mesh_add_geometry_takes_the_levels_a_mesh_comes_with :: proc(t: ^testing.T) {
	packed, indices := edit_grid(16, 4)
	defer delete(packed)
	defer delete(indices)
	plain := make([]Mesh_Vertex, len(packed), context.temp_allocator)
	for v, i in packed {plain[i] = edit_plain(v)}
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	// Two levels of its own after level 0: two triangles, then one.
	all := make([dynamic]u32, 0, len(indices) + 9, context.temp_allocator)
	append(&all, ..indices[:])
	append(&all, 0, 1, 2, 3, 4, 5, 0, 2, 1)
	levels := [3]Test_Level{{0, u32(len(indices)), 0}, {u32(len(indices)), 6, 0.25}, {u32(len(indices)) + 6, 3, 0.5}}
	handle, _, added := test_mesh_add(r, plain, all[:], levels[:])
	if !testing.expect(t, added) {return}
	record := r.scene.meshes[handle]
	testing.expect_value(t, record.level_count, u32(3))
	g, _ := record_decode(&r.scene, record, context.temp_allocator)
	testing.expect(t, g.levels[1].triangle_count == 2 && g.levels[1].error == 0.25 && g.levels[2].triangle_count == 1 && g.levels[2].error == 0.5, "the levels are those given, not derived ones")
	testing.expect_value(t, record.triangle_count, u32(len(indices) / 3))
	// The mesh leaves with its levels.
	testing.expect(t, mesh_remove(r, handle))
	testing.expect(t, len(r.scene.vertices) == 0 && len(r.scene.indices) == 0)
}

@(test)
mesh_remove_preserves_other_ranges_and_instances_and_reuses_the_freed_space :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	sizes := [3]int{4, 16, 20}
	handles: [3]Mesh_Handle
	for cells, i in sizes {
		vertices, indices := edit_grid(cells, f32(cells), f32(i))
		handles[i], _ = edit_add(r, vertices[:], indices[:], []u32{0, u32(i + 1)})
		delete(vertices)
		delete(indices)
	}
	s := &r.scene
	last := s.meshes[handles[2]]
	kept := make([]u32, last.vertex_span)
	defer delete(kept)
	copy(kept, s.vertices[last.vertex_word:][:last.vertex_span])
	kept_indices := make([]u32, last.index_span)
	defer delete(kept_indices)
	copy(kept_indices, s.indices[last.index_word:][:last.index_span])
	node, triangle := s.blas_nodes[last.rays[0].bvh_root], s.blas_triangles[last.rays[0].triangle_offset]
	sizes_before := [4]int{len(s.vertices), len(s.indices), len(s.blas_nodes), len(s.blas_triangles)}
	middle := s.meshes[handles[1]]
	for &ranges in s.pool_dirty {clear(&ranges)}
	clear(&s.mesh_dirty)
	// Untinted, they hold no word of the pools.
	scene_given(r,[]Instance_Desc{{object_id=1,mesh=handles[0],transform=Mat4(1),tint={1,1,1}},{object_id=2,mesh=handles[1],transform=Mat4(1),tint={1,1,1}},{object_id=3,mesh=handles[2],transform=Mat4(1),tint={1,1,1}}},nil,{},{})
	touched_settle(s);touched_settle(s)
	s.instances_dirty=false
	kept_instance:=s.instances[2]
	triangles := s.triangle_total

	testing.expect(t, mesh_remove(r, handles[1]))
	testing.expect(t, !mesh_remove(r, handles[1]), "a removed mesh is not a mesh")
	testing.expect(t, !mesh_remove(r, 99))
	moved := s.meshes[handles[2]]
	testing.expect_value(t, len(s.meshes), 3)
	testing.expect_value(t, s.meshes[handles[1]].vertex_count, u32(0))
	testing.expect_value(t, moved.vertex_word, last.vertex_word)
	testing.expect_value(t, moved.index_word, last.index_word)
	testing.expect_value(t, moved.rays[0].bvh_root, last.rays[0].bvh_root)
	testing.expect_value(t, moved.rays[0].triangle_offset, last.rays[0].triangle_offset)
	testing.expect_value(t,[4]int{len(s.vertices),len(s.indices),len(s.blas_nodes),len(s.blas_triangles)},sizes_before)
	testing.expect(t, mem.compare(edit_bytes(kept), edit_bytes(s.vertices[moved.vertex_word:][:moved.vertex_span])) == 0, "the mesh behind keeps its vertices")
	testing.expect(t, mem.compare(edit_bytes(kept_indices), edit_bytes(s.indices[moved.index_word:][:moved.index_span])) == 0, "and its clusters")
	testing.expect_value(t, s.blas_nodes[moved.rays[0].bvh_root], node)
	testing.expect_value(t, s.blas_triangles[moved.rays[0].triangle_offset], triangle)
	testing.expect(t,len(s.pool_dirty[.Vertex])==0 && len(s.pool_dirty[.Index])==0)
	testing.expect_value(t, s.triangle_total, triangles - u64(middle.triangle_count))
	testing.expect(t,s.geometry_dirty && len(s.instances)==3)
	testing.expect(t,!s.instances_dirty && s.touched_count==1 && instance_touched(s,1),"only the retired instance is staged")
	testing.expect_value(t,s.instances[2],kept_instance)
	testing.expect(t,s.instances[1].meta.w&INSTANCE_FLAG_HIDDEN!=0)
	vertices, indices := edit_grid(2, 1)
	defer delete(vertices)
	defer delete(indices)
	reused, _ := edit_add(r, vertices[:], indices[:], []u32{0, 0})
	testing.expect_value(t, reused, handles[1])
	testing.expect_value(t,len(s.free_meshes),0)
	testing.expect_value(t,s.meshes[reused].vertex_word,middle.vertex_word)
	testing.expect_value(t,s.meshes[reused].index_word,middle.index_word)
	testing.expect(t,s.instances[1].meta.w&INSTANCE_FLAG_HIDDEN!=0,"retired instances do not follow a reused handle")
	testing.expect(t, mesh_remove(r, handles[0]) && mesh_remove(r, handles[2]) && mesh_remove(r, handles[1]))
	testing.expect_value(t,mesh_count(r),0)
	testing.expect_value(t, len(s.vertices) + len(s.indices) + len(s.blas_nodes) + len(s.blas_triangles), 0)
	testing.expect_value(t, s.triangle_total, u64(0))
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
        s.changes={}
    }
    uploaded(s)
    materials_set(r,materials[:])
    testing.expect(t,!s.materials_dirty && len(s.material_ranges)==0 && !s.changes.all,"the same table changes nothing")

    materials[1].roughness=0.2
    materials_update(r,materials[:],{2})
    testing.expect(t,!s.materials_dirty && len(s.material_ranges)==1 && s.material_ranges[0]==Pool_Range{2,1},"the row that changed goes alone")
    testing.expect_value(t,s.materials[2].roughness,f32(0.2))
    testing.expect(t,!s.changes.all && s.changes.count==1,"the light of the world sees the roughness, around what shows it")
    center:=s.changes.spheres[0].xyz
    testing.expect(t,abs(center.x)<1e-4 && abs(center.z)<1e-4 && s.changes.spheres[0].w>LIGHT_CHANGE_REACH)
    uploaded(s)
    materials[1].occlusion_strength=0.25
    materials_update(r,materials[:],{2})
    testing.expect(t,len(s.material_ranges)==1 && !s.changes.all && s.changes.count==0,"nor its occlusion, which the light of the world does not see")
    uploaded(s)
    materials[1].roughness=0.9
    materials_update(r,materials[:],{2})
    uploaded(s)
    materials[2].base_color={0,0,1}
    materials_update(r,materials[:],{3})
    testing.expect(t,len(s.material_ranges)==1 && !s.changes.all && s.changes.count==0,"a row nothing shows changes no light")

    uploaded(s)
    testing.expect(t,s.instances[0].meta.w&INSTANCE_FLAG_TRANSLUCENT==0)
    materials[0].alpha_mode,materials[0].opacity=.Blend,0.5
    materials_update(r,materials[:],{1})
    testing.expect(t,s.instances[0].meta.w&INSTANCE_FLAG_TRANSLUCENT!=0 && len(s.translucent)==1,"a row that blends makes its instances translucent")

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
material_edits_follow_slots_overlays_and_batches_only_where_they_are_drawn :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.allocator = context.allocator
	if !testing.expect(t, scene_init(r)) {return}
	defer scene_destroy(r)
	s := &r.scene
	vertices, indices := edit_grid(4, 2)
	defer delete(vertices)
	defer delete(indices)
	mesh, ok := edit_add(r, vertices[:], indices[:], {1, 2})
	if !testing.expect(t, ok) {return}
	mats: [24]Material_Desc
	for &m in mats {m = DEFAULT_MATERIAL}
	if !testing.expect(t, materials_set(r, mats[:])) {return}
	a := Instance_Desc{object_id = 1, mesh = mesh, transform = Mat4(1), material = 3}
	a.slot_materials[0] = 5 // row 4, overriding row 3
	a.overlays = {count = 1, entries = {0 = {enabled = true, material = 5}}}
	b := Instance_Desc{object_id = 2, mesh = mesh, transform = Mat4(1), hidden = true}
	b.transform[0, 3] = 42
	if !testing.expect(t, scene_update(r, 0, {a, b})) {return}
	// The same user of several changes is woken once. Unused rows do not
	// expand the change, even with more than sixteen edits together.
	s.changes = {}
	for &m in mats {m.roughness = 0.32}
	testing.expect(t, materials_set(r, mats[:]))
	testing.expect(t, !s.changes.all && s.changes.count == 1 && abs(s.changes.spheres[0].x) < 0.001)
	check :: proc(t: ^testing.T, r: ^Renderer, mats: []Material_Desc, row: u32, count: int) {
		r.scene.changes = {}
		mats[row - 1].roughness += 0.01
		testing.expect(t, materials_update(r, mats, {row}))
		testing.expect(t, !r.scene.changes.all)
		testing.expect_value(t, int(r.scene.changes.count), count)
	}
	for row in u32(1) ..= 5 {check(t, r, mats[:], row, 1 if row >= 3 else 0)}
	mats[2].alpha_mode = .Blend
	s.instances_dirty = false
	testing.expect(t, materials_update(r, mats[:], {3}))
	testing.expect(t, !s.instances_dirty && len(s.translucent) == 1 && s.overlay_count == 0)
	mats[2].alpha_mode = .Opaque
	testing.expect(t, materials_update(r, mats[:], {3}))
	testing.expect(t, len(s.translucent) == 0 && s.overlay_count == 1)

	a.object_id, a.slot_materials, a.overlays = 3, {}, {}
	b.hidden = false
	testing.expect(t, scene_update(r, 0, {a, b}))
	check(t, r, mats[:], 3, 1)
	check(t, r, mats[:], 4, 0)
	check(t, r, mats[:], 5, 0)
	check(t, r, mats[:], 1, 1)
	testing.expect(t, abs(s.changes.spheres[0].x - 42) < 0.001)
	testing.expect(t, scene_update(r, 1, nil, true))
	check(t, r, mats[:], 1, 0)
	testing.expect(t, scene_update(r, 1, {b}))
	check(t, r, mats[:], 1, 1)
	_, problem := batch_set(r, 0, 0, {mesh = mesh, material = 6, flags = {.Ray_Visible}}, {batch_instance({10, 0, 0}, 1, 1)})
	if !testing.expect_value(t, problem, "") {return}
	check(t, r, mats[:], 6, 1)
	testing.expect(t, mesh_remove(r, mesh))
	for row in u32(1) ..= 6 {check(t, r, mats[:], row, 0)}
	testing.expect_value(t, s.material_link_count, 0)
}

@(test)
scene_set_changes_the_light_only_around_what_comes_goes_or_changes :: proc(t:^testing.T) {
    r:=new(Renderer);defer free(r)
    r.allocator=context.allocator
    scene_init(r)
    defer scene_destroy(r)
    vertices,indices:=edit_grid(4,2)
    defer delete(vertices);defer delete(indices)
    handle,_:=edit_add(r,vertices[:],indices[:],{0,1})
    materials_set(r,{DEFAULT_MATERIAL})
    at :: proc(x:f32) -> Mat4 {m:=Mat4(1);m[0,3]=x;return m}
    a:=Instance_Desc{object_id=1,mesh=handle,transform=at(0),tint={1,1,1}}
    b:=Instance_Desc{object_id=2,mesh=handle,transform=at(20),tint={1,1,1}}
    scene_given(r,{a,b},nil,{},{})
    s:=&r.scene
    s.changes={}
    scene_given(r,{a,b},nil,{},{})
    testing.expect(t,!s.changes.all && s.changes.count==0,"the same set changes no light")
    shown:=b
    shown.highlight=1
    scene_given(r,{a,shown},nil,{},{})
    testing.expect(t,!s.changes.all && s.changes.count==0,"nor a highlight, drawn over the image")
    c:=Instance_Desc{object_id=3,mesh=handle,transform=at(-20),tint={1,1,1}}
    scene_given(r,{a,b,c},nil,{},{})
    testing.expect(t,!s.changes.all && s.changes.count==1,"one that comes changes the light around it")
    s.changes={}
    scene_given(r,{a,b},nil,{},{})
    testing.expect(t,!s.changes.all && s.changes.count==1,"one that goes, around where it was")
    s.changes={}
    touched_settle(s);touched_settle(s)
    moved:=b
    moved.transform=at(25)
    scene_given(r,{a,moved},nil,{},{})
    testing.expect(t,!s.changes.all && s.changes.count==2,"one that moves, around where it was and where it is")
    testing.expect(t,s.touched_count==1 && instance_touched(s,1),"and it has its motion")
    s.changes={}
    small:=Instance_Desc{object_id=4,mesh=handle,transform=at(40)*Mat4{0.1,0,0,0,0,0.1,0,0,0,0,0.1,0,0,0,0,1},tint={1,1,1}}
    scene_given(r,{a,moved,small},nil,{},{})
    testing.expect(t,s.changes.count==1 && s.changes.spheres[0].w<2,"a small one that comes changes the light only within ten of its sizes")
    small.transform[0,3]=41
    scene_given(r,{a,moved,small},nil,{},{})
    s.changes={}
    small.transform[0,3]=42
    scene_given(r,{a,moved,small},nil,{},{})
    testing.expect(t,!s.changes.all && s.changes.count==0,"one that keeps moving, which the rays of the probes no longer meet, changes no light they keep")
    scene_given(r,{a,moved,small,c},nil,{},{})
    s.changes={}
    scene_given(r,{a,moved,small},nil,{},{})
    testing.expect(t,s.changes.count==1 && s.instances[2].meta.w&INSTANCE_FLAG_SMALL!=0,"nor does it come back to them as others go")
    small.shadowless=true
    scene_given(r,{a,moved,small},nil,{},{})
    s.changes={}
    glowing:=small
    glowing.emission={1,1,1}
    scene_given(r,{a,moved,glowing},nil,{},{})
    testing.expect(t,s.changes.count==2 && max(s.changes.spheres[0].w,s.changes.spheres[1].w)<2,"its glow, which the probes take nothing of, no further")
    s.changes={}
    testing.expect(t,scene_tint(r,{2},{{1,1,1}},{{2,2,2}}) && s.changes.count==0,"nor does it change their light as it blinks")
    glowing=moved
    glowing.emission={1,1,1}
    scene_given(r,{a,glowing,small},nil,{},{})
    testing.expect(t,s.changes.count>=2 && max(s.changes.spheres[0].w,s.changes.spheres[1].w)>LIGHT_CHANGE_REACH,"the glow of a large one, as far as a glow reaches")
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
    tlas_settle(&r.scene)
    r.scene.tlas_nodes_dirty,r.scene.tlas_refs_dirty=false,false
    testing.expect(t,r.scene.hw_instances[1].mask_flags&255!=0)
    replacement:=Instance_Desc{object_id=2,copy_owner=1,mesh=handle,transform=Mat4(1),material=2,tint={0,0,1}}
    r.scene.changes={}
    testing.expect(t,scene_update(r,1,{replacement}))
    testing.expect(t,!r.scene.changes.all && r.scene.changes.count==1,"the light changes around the instance before, not everywhere: the rays of the probes go through the glass it is after")
    testing.expect_value(t,r.scene.instances[0],kept)
    testing.expect(t,!r.scene.instances_dirty && r.scene.instances[1].meta.w&INSTANCE_FLAG_TRANSLUCENT!=0)
    tlas_settle(&r.scene)
    testing.expect(t,r.scene.hw_instances[1].mask_flags&255==0,"no scene ray meets an all-blended instance")
    testing.expect(t,!r.scene.tlas_refs_dirty && !r.scene.tlas_nodes_dirty,"the same boxes keep the software tree")
    testing.expect_value(t,len(r.scene.translucent),1)
    testing.expect_value(t,r.scene.overlay_count,1)
    testing.expect(t,scene_update(r,2,{original}))
    testing.expect_value(t,len(r.scene.instances),3)
    testing.expect(t,scene_update(r,1,nil,true))
    testing.expect_value(t,len(r.scene.instances),1)
    testing.expect_value(t,len(r.scene.translucent),0)
    testing.expect_value(t,r.scene.overlay_count,1)
    testing.expect(t,mesh_remove(r,handle))
    testing.expect_value(t,r.scene.overlay_count,0)
}

// A row without an instance is neither drawn, met by rays nor classed by the mesh its empty word names, and one
// that takes it later is all there: in the tree, in the counts and at rest.
@(test)
rows_without_an_instance_draw_nothing_until_one_takes_them :: proc(t:^testing.T) {
    r:=new(Renderer);defer free(r)
    r.allocator=context.allocator
    scene_init(r)
    defer scene_destroy(r)
    vertices,indices:=edit_grid(4,2)
    defer delete(vertices);defer delete(indices)
    // The first mesh of the scene is all glass: an empty row is not one of it.
    handle,_:=edit_add(r,vertices[:],indices[:],{1,1})
    testing.expect_value(t,handle,Mesh_Handle(0))
    clear_glass:=DEFAULT_MATERIAL
    clear_glass.opacity,clear_glass.alpha_mode=0.5,.Blend
    materials_set(r,{clear_glass})
    solid,_:=edit_add(r,vertices[:],indices[:],{0,0})
    desc :: proc(mesh:Mesh_Handle,object:u64,x:f32) -> Instance_Desc {
        m:=Mat4(1);m[0,3]=x
        return {object_id=object,mesh=mesh,transform=m,tint=1}
    }
    s:=&r.scene
    in_tree :: proc(s:^Scene_State,index:u32) -> bool {return slice.contains(s.tlas_refs[:],index)}
    check :: proc(t:^testing.T,s:^Scene_State,held:[]bool,loc:=#caller_location) {
        tlas_settle(s)
        absent:=0
        for there,i in held {
            if !there {absent+=1}
            testing.expectf(t,in_tree(s,u32(i))==there && instance_absent(s.instances[i])!=there && (s.hw_instances[i].mask_flags!=0)==there,"row %d holds one: %v",i,!there,loc=loc)
        }
        testing.expect(t,len(s.instances)==len(held) && s.absent_count==absent && s.hidden_count==absent && len(s.translucent)==0,loc=loc)
    }
    testing.expect(t,scene_update(r,0,{desc(solid,1,0),desc(solid,2,5)}) && scene_absent(r,2,4) && scene_update(r,4,{desc(solid,3,9)},true))
    check(t,s,{true,true,false,false,true})
    testing.expect(t,s.bounds_max.x==10 && scene_instance_at(r,1)==1 && scene_instance_at(r,2)==4)
    _,_,placed:=scene_instance_placed(r,2)
    testing.expect(t,!placed)
    // The same rows again are nothing to do.
    revision:=s.instance_revision
    s.tlas_dirty=false
    testing.expect(t,scene_absent(r,2,4) && s.instance_revision==revision && !s.tlas_dirty)
    // The classes of every row are made again, as when a mesh shows.
    mesh_visibility_changed(r)
    check(t,s,{true,true,false,false,true})
    // One takes a row, without an identity of its own, and another leaves one.
    s.instances_dirty=false
    testing.expect(t,scene_update(r,2,{desc(solid,0,30)}) && scene_absent(r,1,2))
    check(t,s,{true,false,true,false,true})
    testing.expect(t,!s.instances_dirty && s.instances[2].prev_world==s.instances[2].world && s.bounds_max.x==31)
    testing.expect(t,mesh_remove(r,solid) && scene_update(r,0,nil,true) && s.absent_count==0 && s.hidden_count==0)
}

@(test)
scene_sparse_edits_keep_the_slots_of_mixed_materials_after_view_sort :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.allocator = context.allocator
	if !testing.expect(t, scene_init(r)) {return}
	defer scene_destroy(r)
	s := &r.scene
	vertices, indices := edit_grid(2, 1)
	defer delete(vertices)
	defer delete(indices)
	coat, blend := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	coat.coat.weight = 0.5
	blend.alpha_mode, blend.opacity = .Blend, 0.5
	other := coat
	other.roughness = 0.23
	if !testing.expect(t, materials_set(r, {coat, blend, other})) {return}
	mesh, ok := edit_add(r, vertices[:], indices[:], {1, 2})
	if !testing.expect(t, ok) {return}
	rows: [8]Instance_Desc
	for &row, i in rows {
		row = {object_id = u64(i + 1), mesh = mesh, transform = Mat4(1), layers = u32(i % 2 + 1)}
		row.transform[0, 3] = f32(i)
	}
	if !testing.expect(t, scene_update(r, 0, rows[:])) {return}
	p := Pass{r = r}
	frame := Gpu_Frame{layers = 2}
	testing.expect_value(t, len(glass_visible(&p, &frame)), len(rows)/2)
	if !testing.expect(t, len(s.writers) == len(rows) && len(s.translucent) == len(rows)) {return}
	order: [len(rows)]u32
	for entry, i in s.translucent {order[i] = entry.instance}
	for &row, i in rows {
		if i % 2 == 1 {continue}
		row.slot_materials[0] = 4
		testing.expect(t, scene_update(r, u32(i), {row}))
	}
	for entry, i in s.writers {testing.expect_value(t, entry.instance, u32(i))}
	for entry, i in s.translucent {testing.expect_value(t, entry.instance, order[i])}
	// Remove both the sorted prefix and the hidden suffix in a different order.
	for i in ([len(rows)]u32{1, 6, 3, 0, 7, 2, 5, 4}) {
		rows[i].hidden = true
		testing.expect(t, scene_update(r, i, {rows[i]}))
		for entry in s.writers {testing.expect(t, !rows[entry.instance].hidden)}
		for entry in s.translucent {testing.expect(t, !rows[entry.instance].hidden)}
	}
	testing.expect(t, len(s.writers) == 0 && len(s.translucent) == 0)
	for &row in rows {row.hidden = false}
	testing.expect(t, scene_update(r, 0, rows[:]))
	testing.expect(t, materials_set(r, {coat, coat, other}) && len(s.translucent) == 0)
	testing.expect(t, materials_set(r, {coat, blend, other}) && len(s.translucent) == len(rows))
	testing.expect(t, scene_update(r, 3, nil, true))
	testing.expect(t, len(s.writers) == 3 && len(s.translucent) == 3)
	testing.expect(t, scene_update(r, 3, rows[3:]))
	scene_instances_clear(s)
	testing.expect(t, scene_update(r, 0, rows[:]))
	testing.expect(t, len(s.writers) == len(rows) && len(s.translucent) == len(rows))
	testing.expect(t, mesh_remove(r, mesh))
	testing.expect(t, len(s.writers) == 0 && len(s.translucent) == 0)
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
	for name in ([]string{"Ui_Radial_Wipe", "Ui_Dissolve", "Ui_Shine", "Ui_Gradient_Sweep", "Ui_Slant", "Ui_Radial_Gradient", "Ui_Rays", "Ui_Polygon",
		"Ui_Phosphor", "Ui_Signal_Noise", "Ui_Frosted_Glass", "Ui_Hologram"}) {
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
mesh_slab_axes_need_every_vertex_on_a_face_of_the_box :: proc(t: ^testing.T) {
	box: [8]Mesh_Vertex
	for &v, i in box {v = {position = {f32(i & 1), f32((i >> 1) & 1) * 0.1, f32(i >> 2)}, normal = {0, 1, 0}, color = {1, 1, 1}, tangent = {1, 0, 0, 1}}}
	indices := [9]u32{0, 1, 3, 4, 5, 6, 2, 7, 6}
	g, _, _, built := test_geometry(box[:], indices[:])
	if !testing.expect(t, built) {return}
	testing.expect_value(t, mesh_slab_axes(g, {0, 0, 0}, {1, 0.1, 1}), 0b111)
	// A vertex inside the box along x and y, on a face along z.
	box[0].position = {0.5, 0.05, 0}
	g, _, _, built = test_geometry(box[:], indices[:])
	if !testing.expect(t, built) {return}
	testing.expect_value(t, mesh_slab_axes(g, {0, 0, 0}, {1, 0.1, 1}), 0b100)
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
    s.changes={}
    testing.expect(t,scene_set_instance_wet(r,1,0.75))
    testing.expect_value(t,s.instances[1].wet,f32(0.75))
    testing.expect_value(t,s.instances[0].wet,f32(0))
    testing.expect(t,!s.changes.all && s.changes.count==0,"how wet it is changes no light")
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

// The programs the points run are found again when an instance shows other rows, values or mesh,
// or is hidden or shown: one that moves, is tinted or gets wet leaves them as they were.
@(test)
a_move_alone_leaves_the_programs_the_points_run :: proc(t:^testing.T) {
    r:=new(Renderer);defer free(r)
    r.allocator=context.allocator
    scene_init(r)
    defer scene_destroy(r)
    vertices,indices:=edit_grid(4,2)
    defer delete(vertices);defer delete(indices)
    handle,_:=edit_add(r,vertices[:],indices[:],{0,1})
    spare,_:=edit_add(r,vertices[:],indices[:],{0,1})
    materials_set(r,{DEFAULT_MATERIAL,DEFAULT_MATERIAL})
    a:=Instance_Desc{object_id=1,mesh=handle,transform=Mat4(1),tint={1,1,1}}
    b:=Instance_Desc{object_id=2,mesh=handle,transform=Mat4(1),tint={1,1,1}}
    scene_given(r,{a,b},nil,{},{})
    s:=&r.scene
    testing.expect(t,s.active_programs_dirty,"a scene given whole finds them")
    // Whether what was done asks for them again; they are as found either way after.
    asked :: proc(s:^Scene_State) -> bool {
        defer s.active_programs_dirty=false
        return s.active_programs_dirty
    }
    asked(s)
    moved:=Mat4(1);moved[0,3]=2
    scene_move(r,{1},{moved})
    testing.expect(t,!asked(s),"a move")
    b.transform=moved;b.transform[1,3]=1
    testing.expect(t,scene_update(r,1,{b}) && !asked(s),"given again elsewhere")
    testing.expect(t,scene_tint(r,{1},{{0.5,0.5,0.5}},{{1,0,0}}) && !asked(s),"a tint and an emission")
    b.tint,b.emission={0.5,0.5,0.5},{1,0,0}
    testing.expect(t,scene_set_instance_wet(r,1,0.5) && !asked(s),"how wet it is")
    testing.expect(t,scene_update(r,1,{b}) && !asked(s),"given again as it is")

    b.hidden=true
    testing.expect(t,scene_update(r,1,{b}) && asked(s),"hidden")
    b.hidden=false
    testing.expect(t,scene_update(r,1,{b}) && asked(s),"shown")
    b.material=2
    testing.expect(t,scene_update(r,1,{b}) && asked(s),"another material")
    b.slot_materials[0]=2
    testing.expect(t,scene_update(r,1,{b}) && asked(s),"another row in a slot")
    b.mesh=spare
    testing.expect(t,scene_update(r,1,{b}) && asked(s),"another mesh")
    faded:=[1]Instance_Material_Values{{fade=0.5}}
    testing.expect(t,scene_tint(r,{1},{b.tint},{b.emission},faded[:]) && asked(s),"other values")
    scene_move(r,{1},{Mat4{}})
    testing.expect(t,asked(s),"a transform without an inverse hides it")
    scene_move(r,{1},{moved})
    testing.expect(t,asked(s),"and one with it shows it")
    testing.expect(t,scene_update(r,2,{a}) && asked(s),"one more")
    testing.expect(t,scene_update(r,2,nil,true) && asked(s),"one less")
    testing.expect(t,mesh_remove(r,spare) && asked(s),"a mesh that goes hides its instances")
}

// The colors an instance shows over its mesh stay with its identity while
// its mesh has as many vertices, and leave every instance with the colors;
// none, colors of another number of vertices and handles the renderer does
// not have are refused.
@(test)
the_colors_of_an_instance_stay_with_its_identity_and_its_mesh :: proc(t:^testing.T) {
    r:=new(Renderer);defer free(r)
    r.allocator=context.allocator
    scene_init(r)
    defer scene_destroy(r)
    vertices,indices:=edit_grid(4,2)
    defer delete(vertices);defer delete(indices)
    handle,_:=edit_add(r,vertices[:],indices[:],{0,1})
    fewer_vertices,fewer_indices:=edit_grid(2,2)
    defer delete(fewer_vertices);defer delete(fewer_indices)
    fewer,_:=edit_add(r,fewer_vertices[:],fewer_indices[:],{0,1})
    materials_set(r,{DEFAULT_MATERIAL})
    a:=Instance_Desc{object_id=1,mesh=handle,transform=Mat4(1),tint={1,1,1}}
    b:=Instance_Desc{object_id=2,mesh=handle,transform=Mat4(1),tint={1,1,1}}
    scene_given(r,{a,b},nil,{},{})
    s:=&r.scene
    count:=s.meshes[handle].vertex_count
    red:=make([]u32,count,context.temp_allocator)
    for &color in red {color=0xff0000ff}
    reds,loaded:=colors_load(r,red)
    short,_:=colors_load(r,red[:count-1])
    _,empty:=colors_load(r,nil)
    testing.expect(t,loaded && !empty)
    cases:=[]struct{descriptor:u32,colors:Colors_Handle,why:string}{
        {1,short,"colors of another number of vertices"},
        {1,Colors_Handle(len(s.colors)+1),"colors the renderer does not have"},
        {2,reds,"a descriptor the scene does not have"},
    }
    for c in cases {testing.expect(t,!scene_set_instance_colors(r,c.descriptor,c.colors),c.why)}
    testing.expect(t,scene_set_instance_colors(r,1,reds))
    shown:=s.instances[1]
    testing.expect(t,shown.color_count==count && slice.equal(s.vertices[shown.colors:][:count],red))
    testing.expect_value(t,s.instances[0].color_count,u32(0))
    // Another order keeps them with the instance; another mesh of other vertices does not.
    testing.expect(t,scene_update(r,0,{b}) && scene_instance_was(r,0,1) && scene_update(r,1,{a}))
    testing.expect_value(t,s.instances[0].color_count,count)
    testing.expect_value(t,s.instances[1].color_count,u32(0))
    other:=b
    other.mesh=fewer
    testing.expect(t,scene_update(r,0,{other}))
    testing.expect_value(t,s.instances[0].color_count,u32(0))
    testing.expect(t,scene_update(r,0,{b}) && scene_set_instance_colors(r,0,reds) && scene_set_instance_colors(r,1,reds))
    testing.expect(t,colors_remove(r,reds))
    testing.expect(t,s.instances[0].color_count==0 && s.instances[1].color_count==0)
    testing.expect(t,!colors_remove(r,reds),"colors that are gone")
}

// What casts shadows and changed since the last frame drew the scene: each
// instance that moved, came or went with the box it covers in both frames,
// the lights that moved and a sun that turned past its radius; nothing for
// what changes no shadow.
@(test)
occluders_list_what_moved_came_or_went_and_the_lights_that_moved :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	s := &r.scene
	vertices, indices := edit_grid(2, 1, 0.5)
	defer delete(vertices)
	defer delete(indices)
	mesh, added := edit_add(r,vertices[:],indices[:],[]u32{0, 0})
	if !testing.expect(t, added) {return}
	at :: proc(x: f32) -> Mat4 {m := Mat4(1); m[0, 3] = x; return m}
	set := make([]Instance_Desc, OCCLUDER_CHANGES_MAX + 4)
	defer delete(set)
	for &desc, i in set {desc = {object_id = u64(i + 1), mesh = mesh, transform = at(f32(i) * 4)}}
	scene_given(r, set[:3], nil, {}, {})
	testing.expect_value(t, s.occluders.count, 3)
	for box, i in s.occluders.boxes[:3] {testing.expect(t, box.instance == u32(i) && box.low.x == f32(i) * 4 - 0.5 && box.high.x == f32(i) * 4 + 0.5, "an instance that came")}

	s.occluders = {}
	testing.expect(t, scene_move(r, {1}, {at(6)}))
	testing.expect(t, scene_move(r, {1}, {at(7)}))
	o := s.occluders
	testing.expect(t, o.count == 1 && o.boxes[0].instance == 1, "one box for one instance that moves twice")
	testing.expect(t, o.boxes[0].low.x == 3.5 && o.boxes[0].high.x == 7.5 && o.boxes[0].low.y == 0.5 && o.boxes[0].high.y == 0.5, "where it was and where it is")

	s.occluders = {}
	moved := set[:3]
	moved[1].transform = at(7)
	scene_given(r, moved, nil, {}, {})
	tinted := moved
	tinted[0].tint = {0.2, 0.3, 0.4}
	scene_given(r, tinted, nil, {}, {})
	testing.expect_value(t, s.occluders.count, 0)
	scene_given(r, moved[:2], nil, {}, {})
	testing.expect(t, s.occluders.count == 1 && s.occluders.boxes[0].instance == OCCLUDERS_MANY && s.occluders.boxes[0].low.x == 7.5, "an instance that went leaves its box alone")

	scene_given(r, set, nil, {}, {})
	s.occluders = {}
	descs := make([]u32, len(set))
	defer delete(descs)
	transforms := make([]Mat4, len(set))
	defer delete(transforms)
	for &desc, i in descs {desc = u32(i); transforms[i] = at(f32(i) * 4 + 1)}
	testing.expect(t, scene_move(r, descs, transforms))
	testing.expect_value(t, s.occluders.count, OCCLUDER_CHANGES_MAX)
	many := 0
	for box in s.occluders.boxes {if box.instance == OCCLUDERS_MANY {many += 1}}
	testing.expect(t, many > 0, "past the room, boxes stand for several")
	for i in 0 ..< len(set) {
		low, high := f32(i) * 4 - 0.5, f32(i) * 4 + 1.5
		inside := false
		for box in s.occluders.boxes {inside ||= box.low.x <= low && box.high.x >= high}
		testing.expectf(t, inside, "instance %d lies in a box", i)
	}

	s.occluders = {}
	batch, problem := batch_set(r, 0, r.world_key, {mesh = mesh, flags = {.Casts_Shadow, .Ray_Visible}}, {batch_instance({40, 0, 0}, 1, {1, 1, 1})})
	testing.expect_value(t, problem, "")
	testing.expect(t, s.occluders.count == 1 && s.occluders.boxes[0].instance == OCCLUDERS_MANY && s.occluders.boxes[0].low.x == 39.5, "a batch that comes casts shadows in its box")
	s.occluders = {}
	testing.expect(t, batch_remove(r, batch))
	testing.expect(t, s.occluders.count == 1 && s.occluders.boxes[0].high.x == 40.5, "and one that goes")
	_, problem = batch_set(r, 0, r.world_key, {mesh = mesh, flags = {.Ray_Visible}}, {batch_instance({40, 0, 0}, 1, {1, 1, 1})})
	testing.expect(t, problem == "" && s.occluders.count == 1, "one that casts none changes no shadow")

	s.occluders = {}
	testing.expect(t, mesh_remove(r, mesh))
	testing.expect(t, s.occluders.count > 0, "the instances of a mesh that goes")

	lights := [2]Light_Desc{{position = {0, 2, 0}, color = 1, intensity = 10, range = 5, indirect = 1, scattering = 1}, {position = {4, 2, 0}, color = 1, intensity = 10, range = 5, indirect = 1, scattering = 1}}
	sun := Sun_Desc{direction = {0, 1, 0}, color = 1, illuminance = 1000, enabled = true, indirect = 1, scattering = 1}
	scene_lights_given(r, lights[:], sun, {})
	s.occluders = {}
	lights[0].intensity = 20
	scene_lights_given(r, lights[:], sun, {})
	testing.expect(t, s.occluders.light_count == 0 && !s.occluders.sun, "a light that only grows brighter moves no shadow")
	lights[1].position.x += 0.5
	sun.direction = {0.001, 1, 0}
	scene_lights_given(r, lights[:], sun, {})
	testing.expect(t, s.occluders.light_count == 1 && s.occluders.lights[0] == 1 && !s.occluders.sun, "a light that moved; a sun that turned less than its radius")
	sun.direction = {0.2, 1, 0}
	scene_lights_given(r, lights[:], sun, {})
	testing.expect(t, s.occluders.sun, "a sun that turned past its radius")

	f: Gpu_Frame
	s.occluders.boxes[0] = {low = {1, 2, 3}, high = {4, 5, 6}, instance = 7}
	s.occluders.count = 1
	frame_occluders(&f, &s.occluders)
	testing.expect_value(t, f.moved, [4]u32{1, 1, MOVED_SUN, 3})
	testing.expect_value(t, f.scatter_changes[0], Vec4{0, 2, 0, 5})
	testing.expect_value(t, f.scatter_changes[1], Vec4{4, 2, 0, 5})
	testing.expect_value(t, f.scatter_changes[2], Vec4{4.5, 2, 0, 5})
	testing.expect(t, transmute(u32)f.moved_boxes[0][0].w == 7 && f.moved_boxes[0][0].xyz == Vec3{1, 2, 3} && f.moved_boxes[0][1].xyz == Vec3{4, 5, 6} && f.moved_lights[0][0] == 1)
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
		if !testing.expect(t, scene_lights_given(r, {light}, {}, {})) {return}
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
    s.changes={}
    descs[5].highlight=2
    testing.expect(t,scene_update(r,5,descs[5:6]))
    testing.expect(t,!s.instances_dirty && s.touched_count==1 && instance_touched(s,5) && s.highlighted==1 && s.changes.count==0 && !s.changes.all)
    touched_settle(s)
    testing.expect(t,scene_update(r,0,descs[:890]))
    testing.expect(t,!s.instances_dirty && s.touched_count==0 && s.highlighted==1 && s.changes.count==0)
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
    rows,words:=len(s.materials),len(s.indices)
    if !testing.expect(t,scene_given(r,descs,nil,{},{})) {return}
    // What a thousand entities with a roughness of their own cost: before, a row of the table each.
    block:=INSTANCE_VALUES_HEADER+INSTANCE_ROW_WORDS
    testing.expect_value(t,len(s.materials),rows)
    testing.expect_value(t,len(s.indices)-words,COUNT*block)
    testing.expect_value(t,instance_material(s,s.instances[7].material_values,1).roughness,f32(8)/(2*COUNT))

    // Another value of one instance: its words alone go to the GPU, and no light changes around it.
    for &ranges in s.pool_dirty {clear(&ranges)}
    for &word in s.touched {word=0}
    s.touched_count=0
    s.changes={}
    version:=s.material_versions[1] if len(s.material_versions)>1 else 0
    rough.roughness=0.75
    next:=held(r,rough)
    testing.expect(t,scene_tint(r,{7,8},{{1,1,1},{1,1,1}},{{},{}},{next,descs[8].material_values}))
    testing.expect(t,len(s.pool_dirty[.Index])==1 && int(s.pool_dirty[.Index][0].count)==block,"the words of that instance alone")
    testing.expect_value(t,s.touched_count,1)
    testing.expect_value(t,len(s.materials),rows)
    testing.expect_value(t,s.material_versions[1] if len(s.material_versions)>1 else 0,version)
    testing.expect_value(t,instance_material(s,s.instances[7].material_values,1).roughness,f32(0.75))
    inspected_row,inspected,_,valid:=renderer_instance_material(r,7,1)
    testing.expect(t,valid && inspected_row==1 && inspected.roughness==0.75)
    // A tint and values that change in one call: the instance takes both.
    tinted:=rough
    tinted.roughness=0.5
    testing.expect(t,scene_tint(r,{7},{{0.5,0.5,0.5}},{{}},{held(r,tinted)}))
    testing.expect_value(t,instance_own(s,s.instances[7].material_values).tint,Vec3{0.5,0.5,0.5})
    testing.expect_value(t,instance_material(s,s.instances[7].material_values,1).roughness,f32(0.5))
    // An emission is light: it changes around the instance that gives it.
    glow:=rough
    glow.emission={4,4,4}
    testing.expect(t,scene_tint(r,{7},{{1,1,1}},{{}},{held(r,glow)}) && (s.changes.all || s.changes.count>0))
    // A layer given in place puts it with what has layers, still without a row.
    coat:=rough
    coat.coat.weight=1
    testing.expect(t,len(s.writers)==0 && scene_tint(r,{7},{{1,1,1}},{{}},{held(r,coat)}))
    testing.expect(t,len(s.writers)==1 && s.writers[0].instance==u32(7) && .Layers in s.writers[0].needs && len(s.materials)==rows)
    // A fade given in place blends no row that is not blended: the raster
    // leaves its pixels out, and rays and the maps of the shadows test every
    // triangle of it.
    faded:=next
    faded.fade=0.25
    testing.expect(t,scene_tint(r,{7},{{1,1,1}},{{}},{faded}) && len(s.translucent)==0 && s.instances[7].meta.w&INSTANCE_FLAG_BLENDED==0)
    testing.expect(t,s.instances[7].meta.w&INSTANCE_FLAG_ALPHA_TESTED!=0 && s.instances[7].tested==3 && instance_material(s,s.instances[7].material_values,1).opacity==1)
    masked:=rough
    masked.alpha_mode=.Mask
    faded=held(r,masked)
    faded.fade=0.5
    testing.expect(t,scene_tint(r,{7},{{1,1,1}},{{}},{faded}) && s.instances[7].meta.w&INSTANCE_FLAG_BLENDED==0 && s.instances[7].tested==3 && len(s.materials)==rows)
    testing.expect_value(t,instance_material(s,s.instances[7].material_values,1).opacity,f32(1))
    // A blended row fades by its opacity; the opaque one beside it, by a pattern.
    glass:=rough
    glass.alpha_mode,glass.opacity=.Blend,0.8
    faded=held(r,glass)
    faded.fade=0.5
    testing.expect(t,scene_tint(r,{7},{{1,1,1}},{{}},{faded}) && len(s.translucent)==1)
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
    testing.expect(t,len(s.translucent)==1 && s.translucent[0].medium != 0,"its transmission makes it a solid of glass")

    // What goes gives its words back.
    testing.expect(t,scene_given(r,descs[:COUNT/2],nil,{},{}))
    testing.expect(t,scene_update(r,0,nil,true))
    testing.expect(t,scene_given(r,nil,nil,{},{}))
    testing.expect_value(t,len(s.indices),words)
    // Values an instance cannot hold are not there: no words past its own.
    full:=Instance_Material_Values{}
    for &entry,i in full.entries {entry={row=1,word=u32(i)|1<<INSTANCE_VALUE_COUNT_SHIFT}}
    full.count=max(u32)
    only:=Instance_Desc{object_id=1,mesh=handle,transform=Mat4(1),tint={1,1,1},material_values=full}
    testing.expect(t,scene_given(r,{only},nil,{},{}))
    testing.expect_value(t,len(s.indices)-words,INSTANCE_VALUES_HEADER+INSTANCE_ROW_WORDS)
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
    #assert(size_of(Gpu_Instance)==224)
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
    words:=len(s.indices)
    // The row each slot of the mesh shows in instance 0.
    shown :: proc(s:^Scene_State,handle:Mesh_Handle) -> (rows:[SLOTS]u32) {
        inst:=s.instances[0]
        mesh:=s.meshes[handle]
        for packed,k in s.indices[mesh.slot_word:][:mesh.slot_count] {rows[k]=instance_row(packed,inst.meta.y,instance_slots(s,inst.material_values))}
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
        for want,i in c.rows {
            row,values,tint,ok:=renderer_instance_material(r,0,i)
            testing.expectf(t,ok && row==want && values==s.materials[want].shared && tint==c.tint,
                            "%s: inspect slot %d, expected row %d, got %d",c.name,i,want,row)
        }
        testing.expectf(t,instance_own(s,s.instances[0].material_values).tint==c.tint,"%s: its tint",c.name)
        _,slots,_,_:=scene_instance_materials(r,0)
        for give in c.gives {
            kept:=give.slot<SLOTS && give.row<=u32(len(s.materials))
            testing.expectf(t,slots[give.slot]==(give.row if kept else 0),"%s: slot %d answers %d",c.name,give.slot,slots[give.slot])
        }
        // Given again as it is, it goes nowhere.
        for &ranges in s.pool_dirty {clear(&ranges)}
        touched_settle(s);touched_settle(s)
        testing.expect(t,scene_given(r,{desc},nil,{},{}) && len(s.pool_dirty[.Index])==0 && s.touched_count==0,c.name)
    }
    // Another row in a slot it gives: its words alone go, where they were.
    desc:=Instance_Desc{object_id=1,mesh=handle,transform=Mat4(1),tint={1,1,1}}
    desc.slot_materials[11]=4
    testing.expect(t,scene_given(r,{desc},nil,{},{}))
    block:=s.instances[0].material_values
    for &ranges in s.pool_dirty {clear(&ranges)}
    s.changes={}
    desc.slot_materials[11]=3
    testing.expect(t,scene_given(r,{desc},nil,{},{}) && s.instances[0].material_values==block)
    testing.expect(t,len(s.pool_dirty[.Index])==1 && s.pool_dirty[.Index][0]==Pool_Range{block-1,INSTANCE_VALUES_HEADER+12},"the words of its range")
    testing.expect(t,shown(s,handle)[11]==2 && (s.changes.all || s.changes.count>0),"what it shows changed the light around it")
    // Words that are not a range of the pool show the mesh as it is.
    for input in ([][2]int{{-1,0},{1,0},{0,-1},{0,SLOTS}}) {
        _,_,_,ok:=renderer_instance_material(r,input.x,input.y)
        testing.expect(t,!ok)
    }
    head:=s.indices[block-1]
    s.indices[block-1]=max(u32)
    testing.expect(t,len(instance_slots(s,block))==0 && shown(s,handle)==[SLOTS]u32{0..<SLOTS=1})
    s.indices[block-1]=head
    testing.expect(t,len(instance_slots(s,max(u32)))==0 && len(instance_slots(s,u32(len(s.indices))+1))==0)
    // Another instance at its place keeps none of its words, and what goes gives them back.
    other:=Instance_Desc{object_id=2,mesh=handle,transform=Mat4(1),tint={1,1,1}}
    testing.expect(t,scene_given(r,{other},nil,{},{}) && s.instances[0].material_values==0 && len(s.indices)==words)
    testing.expect(t,scene_given(r,{desc},nil,{},{}) && len(s.indices)>words && scene_given(r,nil,nil,{},{}))
    testing.expect_value(t,len(s.indices),words)
}

// With hardware ray tracing (tlas_off), tlas_settle updates scene bounds once
// when instances change and never rebuilds or dirties the software TLAS on
// steady frames.
@(test)
hardware_rt_skips_software_tlas_and_settles_bounds_once :: proc(t: ^testing.T) {
    r := new(Renderer); defer free(r)
    r.allocator, r.settings, r.hardware_rt = context.allocator, DEFAULT_SETTINGS, true
    r.scene.tlas_off = true
    testing.expect(t, scene_init(r))
    defer scene_destroy(r)
    vertices, indices := edit_grid(2, 1)
    defer delete(vertices); defer delete(indices)
    mesh, ok := edit_add(r, vertices[:], indices[:], []u32{0, 0})
    testing.expect(t, ok)
    s := &r.scene
    testing.expect(t, scene_given(r, {{object_id = 1, mesh = mesh, transform = Mat4(1), tint = {1, 1, 1}}}, nil, {}, {}))
    tlas_settle(s)
    testing.expect(t, s.has_bounds && !s.bounds_stale, "bounds settle once after scene_given")
    testing.expect(t, !s.tlas_nodes_dirty && !s.tlas_refs_dirty, "software TLAS stays clean when tlas_off")
    // On a steady frame, tlas_settle must not mark software TLAS dirty or re-scan bounds.
    s.has_bounds = false
    tlas_settle(s)
    testing.expect(t, !s.has_bounds && !s.bounds_stale && !s.tlas_nodes_dirty && !s.tlas_refs_dirty, "steady frame does not re-scan bounds or dirty software TLAS")
    // Moving an instance updates bounds once without refitting the software TLAS.
    moved := Mat4(1)
    moved[3] = {10, 0, 0, 1}
    testing.expect(t, scene_move(r, {0}, {moved}))
    testing.expect(t, s.has_bounds && !s.bounds_stale && s.bounds_min.x > 9, "scene_move updates bounds")
    testing.expect(t, !s.tlas_nodes_dirty && !s.tlas_refs_dirty, "scene_move skips software TLAS refit when tlas_off")
}

@(test)
light_changes_past_their_room_join_the_nearest_place_of_their_kind :: proc(t: ^testing.T) {
	Case :: struct {
		name:          string,
		lights, boxes: int, // changes of lights only, then of boxes
		spread:        f32, // metres across which they fall
		all, seen:     bool,
	}
	cases := []Case{
		{name = "boxes in a corner", boxes = 3 * LIGHT_CHANGES_MAX, spread = 20},
		{name = "lights, then boxes in a corner", lights = LIGHT_CHANGES_MAX, boxes = LIGHT_CHANGES_MAX, spread = 20},
		{name = "boxes over the world", boxes = 3 * LIGHT_CHANGES_MAX, spread = 8000, all = true, seen = true},
		{name = "lights over the world", lights = 3 * LIGHT_CHANGES_MAX, spread = 8000, all = true},
	}
	CORNER :: Vec3{900, 0, 900}
	FAR :: Vec3{0, 0, 0}
	place :: proc(i: int, spread: f32) -> Vec3 {
		return CORNER + spread * Vec3{f32(i * 37 % 101) / 101, f32(i * 53 % 103) / 412, f32(i * 71 % 107) / 107}
	}
	within :: proc(inner, outer: Vec4) -> bool {return linalg.length(inner.xyz - outer.xyz) + inner.w <= outer.w + 1e-3}
	s := new(Scene_State)
	defer free(s)
	for c in cases {
		s.changes = {}
		for i in 0 ..< c.lights {scene_changed_near(s, place(i, c.spread), 3)}
		for i in 0 ..< c.boxes {
			p := place(c.lights + i, c.spread)
			scene_changed_seen(s, p - 0.5, p + 0.5, 2)
		}
		got := &s.changes
		testing.expectf(t, got.all == c.all && (!c.all || got.seen == c.seen), "%s: everywhere %v (seen %v)", c.name, got.all, got.seen)
		if c.all {continue}
		testing.expectf(t, got.count <= LIGHT_CHANGES_MAX, "%s: %d places", c.name, got.count)
		for i in 0 ..< c.lights + c.boxes {
			p := place(i, c.spread)
			boxed := i >= c.lights
			sphere := Vec4{p.x, p.y, p.z, (linalg.length(Vec3{1, 1, 1}) * 0.5 + 2) if boxed else 3}
			kept := false
			for listed, n in got.spheres[:got.count] {
				low, high := got.boxes[n][0].xyz, got.boxes[n][1].xyz
				has_box := low.x <= high.x && low.y <= high.y && low.z <= high.z
				if has_box != boxed || !within(sphere, listed) {continue}
				if boxed && min(linalg.min(p - 0.5 - low), linalg.min(high - p - 0.5)) < -1e-3 {continue}
				kept = true
				break
			}
			testing.expectf(t, kept, "%s: change %d keeps a place of its kind around it", c.name, i)
		}
		for listed in got.spheres[:got.count] {
			testing.expectf(t, linalg.length(FAR - listed.xyz) > listed.w, "%s: %v reaches the far point", c.name, listed)
		}
	}
}

@(test)
opaque_materials_classify_lighting_layers_independently_of_reflectance :: proc(t: ^testing.T) {
	Case :: struct {name: string, given: Material_Desc, layered, transmits: bool}
	plain := DEFAULT_MATERIAL
	thin := DEFAULT_MATERIAL
	thin.diffuse_transmission.weight = 0.5
	metal := thin
	metal.metallic = 1
	coated := thin
	coated.coat.weight = 1
	paint := DEFAULT_MATERIAL
	paint.coat.weight = 1
	brushed := paint
	brushed.anisotropy.amount = 0.45
	grooves := brushed
	grooves.coat.weight = 0
	tinted := thin
	tinted.specular_color = {0.5, 0.8, 1}
	dense := thin
	dense.ior = 2
	fuzzy := DEFAULT_MATERIAL
	fuzzy.fuzz.weight = 1
	blend := thin
	blend.alpha_mode = .Blend
	// A specular factor of 0 reflects nothing, whatever its color and IOR: the normal target holds it.
	bare := thin
	bare.specular_factor = 0
	bare.specular_color = {0.5, 0.8, 1}
	bare.ior = 2
	unlit_bare := DEFAULT_MATERIAL
	unlit_bare.specular_factor = 0
	cases := []Case{
		{"plain", plain, false, false},
		{"thin", thin, true, true},
		{"thin metal", metal, true, true},
		{"with a coat", coated, true, true},
		{"coat alone", paint, true, false},
		{"brushed paint", brushed, true, false},
		{"anisotropy alone", grooves, true, false},
		{"with a specular color", tinted, true, true},
		{"with another IOR", dense, true, true},
		{"fuzz alone", fuzzy, true, false},
		{"blended", blend, false, false},
		{"thin without specular", bare, true, true},
		{"without specular", unlit_bare, false, false},
	}
	vertices, indices := edit_grid(2, 1)
	defer delete(vertices)
	defer delete(indices)
	for c in cases {
		r := new(Renderer)
		defer free(r)
		r.allocator = context.allocator
		scene_init(r)
		defer scene_destroy(r)
		materials_set(r, {DEFAULT_MATERIAL, c.given})
		mesh, ok := edit_add(r, vertices[:], indices[:], {1, 2})
		if !testing.expectf(t, ok, "%s: the mesh is added", c.name) {continue}
		a := instance_alpha(&r.scene, r.scene.meshes[mesh], GPU_NONE)
		testing.expect_value(t, .Contact_Layers in a.needs, c.transmits || c.given.coat.weight > 0 || c.given.anisotropy.amount != 0)
		testing.expectf(t, (.Layers in a.needs) == c.layered && (.Transmission in a.needs) == c.transmits,
			"%s: visibility pass needs %v", c.name, a.needs)
	}
}

@(test)
subsurface_writers_follow_the_surface_program_and_its_standard_model :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.allocator = context.allocator
	r.programs = {loaded = true, programs = {
		{id = 1, domain = .Surface},
		{id = 2, domain = .Surface, standard = true},
		{id = 3, domain = .Surface, layers = {.Subsurface}},
		{id = 4, domain = .Surface, layers = {.Stylized}},
		{id = 5, domain = .Surface, standard = true, layers = {.Subsurface}},
	}}
	scene_init(r)
	defer scene_destroy(r)
	vertices, indices := edit_grid(2, 1)
	defer delete(vertices)
	defer delete(indices)
	mesh, ok := edit_add(r, vertices[:], indices[:], {0, 1})
	if !testing.expect(t, ok) {return}
	if !testing.expect(t, scene_given(r, {
		{object_id = 1, mesh = mesh, transform = Mat4(1), material = 1},
	}, nil, {}, {}), r.error) {return}
	for c in ([]struct{program: u32, weight: f32, mode: asset.Alpha_Mode, expected: asset.Material_Layers}{
		{0, 0.85, .Opaque, {.Subsurface}},
		{1, 0.85, .Opaque, {}},
		{1, 0.85, .Mask,   {}},
		{2, 0.85, .Mask,   {.Subsurface}},
		{2, 0,    .Opaque, {}},
		{3, 0,    .Opaque, {.Subsurface}},
		{3, 0,    .Blend,  {.Subsurface}},
		{4, 0.85, .Opaque, {.Stylized}},
		{5, 0,    .Opaque, {.Subsurface}},
		{0, 0,    .Opaque, {}},
	}) {
		m := DEFAULT_MATERIAL
		m.program_id, m.subsurface.weight, m.alpha_mode = c.program, c.weight, c.mode
		if !testing.expect(t, materials_update(r, {m}, {1}), r.error) {return}
		row := &r.scene.materials[1]
		testing.expect_value(t, transmute(asset.Material_Layers)row.layers, c.expected)
		testing.expect_value(t, row.subsurface.weight, c.weight)
		needs := surface_needs(&r.scene, nil)
		testing.expect_value(t, .Subsurface in needs, c.mode != .Blend && .Subsurface in c.expected)
		testing.expect_value(t, .Layers in needs, c.mode != .Blend && c.expected != {})
	}
}

@(test)
subsurface_diffusion_requires_a_cinematic_view_and_a_visible_writer :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	defer delete(r.scene.instances)
	defer delete(r.scene.writers)
	needs := Surface_Needs{.Layers, .Subsurface}
	append(&r.scene.instances, Gpu_Instance{meta = {0, 0, 0, 1 << INSTANCE_LAYERS_SHIFT}})
	append(&r.scene.writers, Surface_Writer{0, needs})
	for c in ([]struct{cinematic, enabled, coarse: bool, mode: Debug_View, layers: u32, runs: bool}{
		{false, true,  false, .None,   1, false},
		{true,  true,  false, .None,   1, true},
		{true,  true,  true,  .None,   1, true},
		{true,  false, false, .None,   1, false},
		{true,  true,  false, .Direct, 1, false},
		{true,  true,  false, .None,   2, false},
		{false, true,  true,  .None,   1, false},
	}) {
		r.settings.subsurface, r.settings.subsurface_coarse = c.enabled, c.coarse
		p := Pass{r = r, camera = {cinematic = c.cinematic}, inspection = {mode = c.mode}}
		f := Gpu_Frame{layers = c.layers}
		want := needs if c.layers == 1 else Surface_Needs{}
		if !c.runs {want -= {.Subsurface}}
		testing.expect_value(t, view_surface_needs(&p, &f), want)
	}
	record :: proc(_: ^Stage_Pass, _: rawptr) {}
	p := Pass{r = r, camera = {cinematic = true}, inspection = {record = record}}
	testing.expect_value(t, view_surface_needs(&p, nil), needs - {.Subsurface})
	testing.expect_value(t, surface_needs(&r.scene, nil), needs)
}

@(test)
texture_changes_keep_the_same_lighting_layers :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	append(&r.textures.textures, 1)
	defer delete(r.textures.textures)
	r.textures.count = 1
	vertices, indices := edit_grid(2, 1)
	defer delete(vertices)
	defer delete(indices)
	mesh, ok := edit_add(r, vertices[:], indices[:], {0, 1})
	if !testing.expect(t, ok) {return}
	paint := DEFAULT_MATERIAL
	paint.coat.weight = 1
	testing.expect(t, materials_set(r, {paint}))
	testing.expect(t, scene_given(r, {{object_id = 1, mesh = mesh, transform = Mat4(1), material = 1}}, nil, {}, {}))
	base := surface_needs(&r.scene, nil)
	testing.expect(t, .Layers in base)
	for _, kind in paint.textures {
		with := paint
		with.textures[kind] = 1
		testing.expect(t, materials_update(r, {with}, {1}))
		testing.expect_value(t, surface_needs(&r.scene, nil), base)
		testing.expect(t, materials_update(r, {paint}, {1}))
		testing.expect_value(t, surface_needs(&r.scene, nil), base)
	}
}

@(test)
decal_writers_follow_camera_layers_and_material_edits :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	vertices, indices := edit_grid(2, 1)
	defer delete(vertices)
	defer delete(indices)
	mesh, ok := edit_add(r, vertices[:], indices[:], {0, 1})
	if !testing.expect(t, ok) {return}
	ink := DEFAULT_MATERIAL
	ink.alpha_mode, ink.decal.writes = .Decal, {.Color}
	glow := ink
	glow.decal.writes = {.Emission}
	if !testing.expect(t, materials_set(r, {ink, glow}), r.error) {return}
	if !testing.expect(t, scene_given(r, {
		{object_id = 1, mesh = mesh, transform = Mat4(1), material = 1, layers = 1},
		{object_id = 2, mesh = mesh, transform = Mat4(1), material = 2, layers = 2},
	}, nil, {}, {}), r.error) {return}
	for c in ([]struct{layers: u32, expected: Surface_Needs}{
		{1, {.Decals}}, {2, {.Decals, .Decal_Emission}}, {3, {.Decals, .Decal_Emission}}, {4, {}},
	}) {
		camera := Gpu_Frame{layers = c.layers}
		testing.expect_value(t, surface_needs(&r.scene, &camera), c.expected)
	}
	testing.expect(t, materials_update(r, {ink, ink}, {2}), r.error)
	testing.expect_value(t, surface_needs(&r.scene, nil), Surface_Needs{.Decals})
	testing.expect(t, materials_update(r, {DEFAULT_MATERIAL, DEFAULT_MATERIAL}, {1, 2}), r.error)
	testing.expect_value(t, surface_needs(&r.scene, nil), Surface_Needs{})
}

@(test)
opaque_writers_follow_the_camera_without_changing_the_world_set :: proc(t: ^testing.T) {
	s := new(Scene_State)
	defer free(s)
	defer delete(s.instances)
	defer delete(s.writers)
	defer delete(s.batch.rows)
	defer delete(s.batch.boxes)
	defer delete(s.batch.writers)
	sheet := Surface_Needs{.Layers, .Transmission, .Contact_Layers}
	coat := Surface_Needs{.Layers, .Contact_Layers}
	append(&s.instances, Gpu_Instance{meta = {0, 0, 0, 1 << INSTANCE_LAYERS_SHIFT | INSTANCE_FLAG_OWNED}})
	append(&s.writers, Surface_Writer{0, sheet})
	append(&s.batch.rows, Gpu_Instance{meta = {0, 0, 0, 2 << INSTANCE_LAYERS_SHIFT}})
	append(&s.batch.boxes, mm.Aabb{})
	append(&s.batch.writers, Surface_Writer{0, coat})
	for c in ([]struct{layers, own: u32, expected: Surface_Needs}{
		{1, 0, sheet}, {2, 0, coat}, {3, 0, sheet + coat}, {4, 0, {}},
		{3 | 1 << 16, 1, coat}, {3 | 1 << 16, 2, sheet + coat},
		{3, 1 | 65535 << 16, coat},
	}) {
		f := Gpu_Frame{layers = c.layers, own = c.own}
		p := Pass{surface_needs = surface_needs(s, &f)}
		testing.expect_value(t, p.surface_needs, c.expected)
		testing.expect_value(t, .Contact_Layers in p.surface_needs, c.expected != {})
	}
	testing.expect_value(t, surface_needs(s, nil), sheet + coat)
}

// Many ranges returned at once leave the pool as returning them one by one does.
@(test)
ranges_joined_at_once_are_those_released_one_by_one :: proc(t: ^testing.T) {
	pools: [2][dynamic]u32
	free: [2][dynamic]Pool_Range
	defer for i in 0..<2 {delete(pools[i]); delete(free[i])}
	for &pool in pools {resize(&pool, 100)}
	for &ranges in free {append(&ranges, Pool_Range{40, 10})}
	for range in ([]Pool_Range{{90, 10}, {10, 5}, {50, 10}, {30, 10}, {80, 10}, {0, 3}}) {
		pool_release(&pools[0], &free[0], range.first, range.count)
		append(&free[1], range)
	}
	pool_free_join(&pools[1], &free[1])
	slice.sort_by(free[0][:], proc(a, b: Pool_Range) -> bool {return a.first < b.first})
	testing.expect(t, len(pools[1]) == 80 && len(pools[0]) == 80)
	testing.expect(t, slice.equal(free[0][:], free[1][:]) && slice.equal(free[1][:], []Pool_Range{{0, 3}, {10, 5}, {30, 30}}))
}
