package host

import "core:mem"
import "core:testing"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/geom"

@(test)
generated_collision_and_heightfield_survive_source_changes_and_retire_together :: proc(t:^testing.T) {
    assets:Assets
    if !testing.expect(t,assets_init(&assets,{root="assets",capacity=4})) {return}
    defer assets_destroy(&assets)
    positions:=[4]geom.Vec3{{0,0,0},{1,1,0},{0,2,1},{1,3,1}}
    indices:=[6]u32{0,2,1,1,2,3}
    uvs:=[4]geom.Vec2{{0,0},{1,0},{0,1},{1,1}}
    heights:=[4]f32{0,1,2,3}
    borders:=[4]u8{1,0,1,0}
    materials:=[2]base.Asset_Id{{1,0},{2,0}}
    surfaces:=[1]u8{1}
    field:=Assets_Heightfield{heights[:],2,2,{1,1,1},{-1,2,-3},borders[:],nil,materials[:],surfaces[:]}
    edges:=[2]u8{1,4}
    mesh:=geom.Mesh{positions=positions[:],indices=indices[:],uvs=uvs[:]}
    id,created:=assets_mesh_generate(&assets,mesh,options={collision=true,heightfield=&field,no_lods=true,disabled_edges=edges[:]})
    if !testing.expect(t,created && assets_mesh_generated(&assets,id)) {return}
    positions[0],indices[0],uvs[0],heights[0]={9,9,9},3,{9,9},9
    edges[0]=0
    borders[0]=0
    materials[1],surfaces[0]={},0
    held,found:=assets_heightfield(&assets,id)
    testing.expect(t,found)
    testing.expect_value(t,held.heights[0],f32(0))
    testing.expect_value(t,held.origin,[3]f32{-1,2,-3})
    testing.expect_value(t,held.disabled_borders[0],u8(1))
    testing.expect(t,len(held.materials)==2 && held.materials[1]==base.Asset_Id{2,0} && len(held.surfaces)==1 && held.surfaces[0]==1,"the material of each cell is the generator's copy")
    testing.expect_value(t,assets_mesh_disabled_edges(&assets,id)[0],u8(1))
    buffer:geom.Mesh_Buffer
    geom.mesh_buffer_init(&buffer)
    defer geom.mesh_buffer_destroy(&buffer)
    append(&buffer.positions,geom.Vec3{10,10,10})
    append(&buffer.normals,geom.Vec3{0,1,0});append(&buffer.uvs,geom.Vec2{})
    testing.expect(t,assets_geometry(&assets,id,.None,&buffer,true))
    testing.expect_value(t,buffer.positions[1],geom.Vec3{0,0,0})
    testing.expect_value(t,buffer.indices[0],u32(1))
    testing.expect_value(t,buffer.uvs[1],geom.Vec2{0,0})
    testing.expect_value(t,len(buffer.normals),len(buffer.positions))
    testing.expect(t,buffer.normals[1].y>0.2,"missing normals are usable for generated geometry")
    geom.mesh_buffer_clear(&buffer)
    stored,colliding:=assets_collision(&assets,id,.None,.Mesh,&buffer)
    testing.expect(t,stored && colliding && len(buffer.indices)==6)
    revision:=assets.structure
    testing.expect(t,assets_mesh_release(&assets,id))
    testing.expect(t,!assets_mesh_generated(&assets,id))
    testing.expect_value(t,len(assets_mesh_disabled_edges(&assets,id)),0)
    _,found=assets_heightfield(&assets,id)
    testing.expect(t,!found && assets.structure>revision)
    geom.mesh_buffer_clear(&buffer)
    testing.expect(t,!assets_geometry(&assets,id,.None,&buffer))
    testing.expect_value(t,len(buffer.positions),0)
    next,added:=assets_mesh_generate(&assets,mesh)
    testing.expect(t,added && next!=id && assets_mesh_generated(&assets,next))
    testing.expect(t,!assets_geometry(&assets,next,.None,&buffer),"preview geometry is not retained on the CPU by default")
}

@(test)
collision_only_heights_own_their_samples_and_reuse_a_released_mesh_slot :: proc(t:^testing.T) {
    assets:Assets
    if !testing.expect(t,assets_init(&assets,{root="assets",capacity=1})) {return}
    defer assets_destroy(&assets)
    heights:=[6]f32{1,2,-2,4,5,9}
    field:=Assets_Heightfield{heights=heights[:],columns=3,rows=2,cell={2,3,4},origin={1,1,1}}
    id,ok:=assets_heightfield_generate(&assets,field)
    if !testing.expect(t,ok) {return}
    heights[2]=0
    m:=&assets.meshes[assets.index[id].index]
    testing.expect(t,m.handle==ASSETS_MESH_NONE && m.vertex_count==0 && m.index_count==0)
    testing.expect_value(t,m.bounds_min,geom.Vec3{1,-5,1})
    testing.expect_value(t,m.bounds_max,geom.Vec3{5,28,5})
    held,found:=assets_heightfield(&assets,id)
    testing.expect(t,found && held.heights[2]==-2)
    testing.expect(t,assets_mesh_release(&assets,id))
    next,added:=assets_heightfield_generate(&assets,field)
    testing.expect(t,added && next!=id && len(assets.meshes)==1 && !assets_mesh_generated(&assets,id))
}

@(test)
collision_only_triangles_own_their_copy_and_never_reach_a_renderer :: proc(t:^testing.T) {
    assets:Assets
    if !testing.expect(t,assets_init(&assets,{root="assets",capacity=2})) {return}
    defer assets_destroy(&assets)
    positions:=[4]geom.Vec3{{0,0,0},{1,0,0},{0,0,1},{1,0,1}}
    indices:=[6]u32{0,2,1,1,2,3}
    disabled:=[2]u8{4,1}
    id,ok:=assets_collision_generate(&assets,{positions=positions[:],indices=indices[:]},disabled[:],"ground")
    if !testing.expect(t,ok) {return}
    positions[3],disabled[0]={9,9,9},0
    m:=&assets.meshes[assets.index[id].index]
    testing.expect(t,m.handle==ASSETS_MESH_NONE && assets_mesh_generated(&assets,id) && assets_mesh_collision_only(&assets,id))
    testing.expect_value(t,m.bounds_max,geom.Vec3{1,0,1})
    testing.expect_value(t,assets_mesh_disabled_edges(&assets,id)[0],u8(4))
    buffer:geom.Mesh_Buffer
    geom.mesh_buffer_init(&buffer)
    defer geom.mesh_buffer_destroy(&buffer)
    stored,colliding:=assets_collision(&assets,id,.None,.Mesh,&buffer)
    testing.expect(t,stored && colliding && len(buffer.indices)==6 && buffer.positions[3]==geom.Vec3{1,0,1})
    drawn,made:=assets_mesh_generate(&assets,{positions=positions[:],indices=indices[:]},options={collision=true})
    testing.expect(t,made && !assets_mesh_collision_only(&assets,drawn),"a mesh that shows is no collision of its own")
    testing.expect(t,assets_mesh_release(&assets,id) && !assets_mesh_collision_only(&assets,id))
    hostile:=[?]struct{positions:[]geom.Vec3,indices:[]u32,disabled:[]u8}{
        {positions[:2],indices[:3],nil},
        {positions[:],indices[:5],nil},
        {positions[:],{0,1,4},nil},
        {positions[:],indices[:],{1}},
        {positions[:],indices[:],{8,0}},
        {{{0,0,0},{1,0,0},{transmute(f32)u32(0x7f800000),0,0}},indices[:3],nil},
    }
    for bad,at in hostile {
        _,accepted:=assets_collision_generate(&assets,{positions=bad.positions,indices=bad.indices},bad.disabled)
        testing.expectf(t,!accepted,"case %d is refused",at)
    }
    testing.expect_value(t,assets.stats.generated,1)
}

@(test)
generated_heightfield_rejects_invalid_samples_without_registering_an_asset :: proc(t:^testing.T) {
    assets:Assets
    if !testing.expect(t,assets_init(&assets,{root="assets",capacity=4})) {return}
    defer assets_destroy(&assets)
    mesh:=geom.Mesh{positions={{0,0,0},{1,0,0},{0,0,1}},indices={0,2,1}}
    heights:=[4]f32{0,0,0,0}
    cases:=[?]Assets_Heightfield{
        {heights[:],1,4,{1,1,1},{},nil,nil,nil,nil},
        {heights[:],2,3,{1,1,1},{},nil,nil,nil,nil},
        {heights[:],max(int),2,{1,1,1},{},nil,nil,nil,nil},
        {heights[:],2,2,{1,0,1},{},nil,nil,nil,nil},
        {{0,0,0,max(f32)},2,2,{1,2,1},{},nil,nil,nil,nil},
        {{0,0,0,max(f32)},2,2,{1,1,1},{0,max(f32),0},nil,nil,nil,nil},
        {heights[:],2,2,{max(f32),1,1},{max(f32),0,0},nil,nil,nil,nil},
        {heights[:],2,2,{1,1,1},{transmute(f32)u32(0x7f800000),0,0},nil,nil,nil,nil},
        {heights[:],2,2,{1,1,1},{},{0,0},nil,nil,nil},
        {heights[:],2,2,{1,1,1},{},{0,2,0,0},nil,nil,nil},
        {heights[:],2,2,{1,1,1},{},nil,{0,0},nil,nil},
        {heights[:],2,2,{1,1,1},{},nil,{2},nil,nil},

        {heights[:],2,2,{1,1,1},{},nil,nil,nil,{0}},
        {heights[:],2,2,{1,1,1},{},nil,nil,{base.Asset_Id{1,0},base.Asset_Id{2,0}},{2}},
        {heights[:],2,2,{1,1,1},{},nil,nil,{base.Asset_Id{1,0}},{0,0}},
    }
    for &field in cases {
        _,created:=assets_mesh_generate(&assets,mesh,options={heightfield=&field})
        testing.expect(t,!created)
        _,created=assets_heightfield_generate(&assets,field)
        testing.expect(t,!created)
    }
    heights[1]=transmute(f32)u32(0x7fc00000)
    field:=Assets_Heightfield{heights[:],2,2,{1,1,1},{},nil,nil,nil,nil}
    _,created:=assets_mesh_generate(&assets,mesh,options={heightfield=&field})
    testing.expect(t,!created)
    testing.expect_value(t,assets.stats.generated,0)
    _,created=assets_mesh_generate(&assets,mesh,options={collision=true,disabled_edges={8}})
    testing.expect(t,!created)
    _,created=assets_mesh_generate(&assets,mesh,options={collision=true,disabled_edges={0,0}})
    testing.expect(t,!created)
}

@(test)
generated_releases_log_invalidates_only_known_ids_and_falls_back_when_outdated :: proc(t:^testing.T) {
    assets:Assets
    if !testing.expect(t,assets_init(&assets,{root="assets",capacity=4})) {return}
    defer assets_destroy(&assets)
    mesh:=geom.Mesh{positions={{0,0,0},{1,0,0},{0,0,1}},indices={0,2,1}}
    first:=assets.structure
    id,created:=assets_mesh_generate(&assets,mesh)
    if !testing.expect(t,created && assets_mesh_release(&assets,id)) {return}
    changes,local:=assets_structure_changes(&assets,first)
    testing.expect(t,local && len(changes)==1 && changes[0]=={id,.Mesh,true})
    solid,ok:=assets_mesh_generate(&assets,mesh,options={collision=true})
    if !testing.expect(t,ok && assets_mesh_release(&assets,solid)) {return}
    changes,local=assets_structure_changes(&assets,first)
    testing.expect(t,local && len(changes)==2 && changes[1].id==solid && !changes[1].draw_only)
    assets.structure+=1
    assets_structure_changed(&assets,id)
    _,local=assets_structure_changes(&assets,first)
    testing.expect(t,!local,"a gap before the newest changes requires a complete refresh")
    first=assets.structure
    for _ in 0..<ASSETS_STRUCTURE_LOG {
        id,created=assets_mesh_generate(&assets,mesh)
        testing.expect(t,created && assets_mesh_release(&assets,id))
    }
    changes,local=assets_structure_changes(&assets,first)
    testing.expect(t,local && len(changes)==ASSETS_STRUCTURE_LOG)
    assets_structure_changed(&assets,id)
    _,local=assets_structure_changes(&assets,first)
    testing.expect(t,!local,"a stale consumer refreshes after the bounded log was overwritten")
    previous:=assets.structure
    assets_structure_changed(&assets)
    changes,local=assets_structure_changes(&assets,previous)
    testing.expect(t,local && len(changes)==1 && changes[0].id=={},"a general asset change explicitly asks consumers to rebuild")
    // Each says what kind of asset it is of, once it is gone too.
    previous=assets.structure
    material,made:=assets_material_generate(&assets,asset.MATERIAL_DEFAULTS)
    texture,shown:=assets_texture_generate(&assets,{255,255,255,255},1,1)
    if !testing.expect(t,made && shown && assets_material_release(&assets,material) && assets_texture_release(&assets,texture)) {return}
    changes,local=assets_structure_changes(&assets,previous)
    testing.expect(t,local && len(changes)==2 && changes[0]=={material,.Material,true} && changes[1]=={texture,.Texture,true})
}

@(test)
generated_mesh_collides_with_the_collision_mesh_it_is_given :: proc(t:^testing.T) {
    assets:Assets
    if !testing.expect(t,assets_init(&assets,{root="assets",capacity=4})) {return}
    defer assets_destroy(&assets)
    drawn:=[4]geom.Vec3{{0,0,0},{2,0,0},{0,0,2},{2,0,2}}
    drawn_indices:=[6]u32{0,2,1,1,2,3}
    fine:geom.Mesh_Buffer;geom.mesh_buffer_init(&fine);defer geom.mesh_buffer_destroy(&fine)
    geom.plane_build(&fine,{2,2},2,2)
    edges:=make([]u8,len(fine.indices)/3);defer delete(edges)
    edges[1]=2
    mesh:=geom.Mesh{positions=drawn[:],indices=drawn_indices[:]}
    _,refused:=assets_mesh_generate(&assets,mesh,options={collision=true,collision_mesh=geom.mesh_buffer_view(&fine),disabled_edges={1,0}})
    testing.expect(t,!refused,"disabled edges are those of the collision mesh")
    id,created:=assets_mesh_generate(&assets,mesh,options={collision=true,collision_mesh=geom.mesh_buffer_view(&fine),disabled_edges=edges})
    if !testing.expect(t,created) {return}
    testing.expect_value(t,assets_mesh_disabled_edges(&assets,id)[1],u8(2))
    buffer:geom.Mesh_Buffer;geom.mesh_buffer_init(&buffer);defer geom.mesh_buffer_destroy(&buffer)
    stored,colliding:=assets_collision(&assets,id,.None,.Mesh,&buffer)
    testing.expect(t,stored && colliding)
    testing.expect_value(t,len(buffer.indices),len(fine.indices))
    testing.expect_value(t,len(buffer.positions),len(fine.positions))
}

// A far mesh a job encoded is published as any generated mesh, its box with
// it, and released with it.
@(test)
a_far_mesh_made_ahead_is_published_and_released :: proc(t:^testing.T) {
    assets:Assets
    if !testing.expect(t,assets_init(&assets,{root="assets",capacity=4})) {return}
    defer assets_destroy(&assets)
    positions:=[4]geom.Vec3{{0,0,0},{2,0,0},{0,0,2},{2,0,2}}
    indices:=[6]u32{0,2,1,1,2,3}
    made:Mesh_Render_Geometry
    assets_render_geometry_init(&made)
    defer assets_render_geometry_destroy(&made)
    normals:=[4]geom.Vec3{{0,1,0},{0,1,0},{0,1,0},{0,1,0}}
    testing.expect(t,assets_render_geometry_make({positions=positions[:],normals=normals[:],indices=indices[:]},nil,0,&made,assets_limits(&assets)))
    testing.expect(t,assets_render_geometry_rays(&made,assets_limits(&assets)))
    id,published:=assets_mesh_publish(&assets,&made)
    if !testing.expect(t,published && assets_mesh_generated(&assets,id)) {return}
    entry:=assets_mesh(&assets,id)
    testing.expect(t,entry!=nil && entry.bounds_max==[3]f32{2,0,2} && entry.index_count==6 && entry.vertex_count>=4)
    testing.expect(t,assets_mesh_release(&assets,id) && !assets_mesh_generated(&assets,id))
}

// The render geometry of a mesh, cleared once taken, holds no more than after
// a small one, however large it was; it is made again as before. With room it
// keeps that much at most, and makes a mesh of the size of the last in it.
@(test)
cleared_render_geometry_gives_its_lists_back_past_its_room :: proc(t:^testing.T) {
    track:mem.Tracking_Allocator
    mem.tracking_allocator_init(&track,context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    made:Mesh_Render_Geometry
    assets_render_geometry_init(&made,mem.tracking_allocator(&track))
    defer assets_render_geometry_destroy(&made)
    baseline:i64
    ROOM :: 1<<20
    sides:=[?]int{4,160,4,160,60,60,60,60,60,60,160,60}
    for side,at in sides {
        if at==4 {
            assets_render_geometry_destroy(&made)
            assets_render_geometry_init(&made,mem.tracking_allocator(&track),ROOM)
        }
        before:=track.total_allocation_count
        positions:=make([]geom.Vec3,side*side,context.temp_allocator)
        normals:=make([]geom.Vec3,side*side,context.temp_allocator)
        tangents:=make([][4]f32,side*side,context.temp_allocator)
        indices:=make([dynamic]u32,context.temp_allocator)
        for z in 0..<side {for x in 0..<side {
            i:=x+side*z
            positions[i],normals[i],tangents[i]={f32(x),0,f32(z)},{0,1,0},{1,0,0,1}
            if x+1<side && z+1<side {append(&indices,u32(i),u32(i+side),u32(i+1),u32(i+1),u32(i+side),u32(i+side+1))}
        }}
        testing.expect(t,assets_render_geometry_make({positions=positions,normals=normals,indices=indices[:]},nil,1,&made,{renderer=true},tangents))
        testing.expect_value(t,int(made.geometry.levels[0].triangle_count),len(indices)/3)
        held,asked:=track.current_memory_allocated,track.total_allocation_count
        assets_render_geometry_clear(&made)
        testing.expect(t,len(made.geometry.levels)==0 && len(made.ahead.positions)==0)
        if at>=4 {
            room:=assets_render_geometry_room(&made)
            testing.expectf(t,room<=ROOM && track.current_memory_allocated<=i64(room)+(4<<10),"%d: %d bytes stay in a room of %d",at,track.current_memory_allocated,room)
            testing.expectf(t,at!=9 || asked==before,"the mesh of the size of the last asks %d times",asked-before)
            continue
        }
        // The first makes the list of the blocks it keeps.
        testing.expect(t,at==0 || track.total_allocation_count==asked)
        if at==0 {baseline=track.current_memory_allocated+(128<<10)}
        testing.expectf(t,track.current_memory_allocated<=baseline,"a mesh of side %d leaves %d of %d bytes",side,track.current_memory_allocated,held)
    }
}

// A writable generated texture is refused for what no renderer would make,
// a block format or srgb past RGBA8, whether or not a renderer is there.
@(test)
generated_writable_textures_refuse_what_a_renderer_refuses :: proc(t:^testing.T) {
    assets:Assets
    if !testing.expect(t,assets_init(&assets,{root="assets",capacity=4})) {return}
    defer assets_destroy(&assets)
    cases:=[?]struct{format:asset.Texture_Format,srgb:bool,made:bool}{
        {.RGBA8,true,true},{.R8,false,true},{.RGBA16F,false,true},
        {.BC7,false,false},{.R8,true,false},{.RGBA16F,true,false},
    }
    for c in cases {
        _,made:=assets_texture_generate(&assets,nil,4,4,srgb=c.srgb,format=c.format,writable=true)
        testing.expectf(t,made==c.made,"a writable %v texture with srgb %v is made: %v",c.format,c.srgb,made)
    }
}

// A generated mesh or texture made again keeps its id and takes the new
// content; one refused, or an id that is no generated asset of its kind,
// leaves everything as it was.
@(test)
generated_assets_made_again_keep_their_id_or_stay_as_they_were :: proc(t:^testing.T) {
    assets:Assets
    if !testing.expect(t,assets_init(&assets,{root="assets",capacity=4})) {return}
    defer assets_destroy(&assets)
    triangle:=geom.Mesh{positions={{0,0,0},{1,0,0},{0,0,1}},indices={0,2,1}}
    quad:=geom.Mesh{positions={{0,0,0},{1,0,0},{0,0,1},{1,0,1}},indices={0,2,1,1,2,3}}
    broken:=geom.Mesh{positions={{0,0,0}},indices={0,0,7}}
    mesh,made:=assets_mesh_generate(&assets,triangle)
    pixels:=[8]u8{255,0,0,255,0,255,0,255}
    texture,painted:=assets_texture_generate(&assets,pixels[:4],1,1)
    if !testing.expect(t,made && painted) {return}
    meshes:=[?]struct{id:base.Asset_Id,mesh:geom.Mesh,ok:bool,indices:u32}{
        {mesh,quad,true,6},
        {mesh,broken,false,6},
        {texture,triangle,false,6},
        {{},triangle,false,6},
    }
    for c,i in meshes {
        testing.expectf(t,assets_mesh_regenerate(&assets,c.id,c.mesh)==c.ok,"mesh case %d",i)
        testing.expectf(t,assets_mesh(&assets,mesh).index_count==c.indices && assets.stats.generated==2,"mesh case %d keeps one mesh, of %d indices",i,c.indices)
    }
    textures:=[?]struct{id:base.Asset_Id,width:int,ok:bool}{
        {texture,2,true},
        {texture,3,false},
        {mesh,1,false},
    }
    for c,i in textures {
        testing.expectf(t,assets_texture_regenerate(&assets,c.id,pixels[:],c.width,1)==c.ok,"texture case %d",i)
        testing.expectf(t,assets_texture(&assets,texture).width==2 && assets.stats.generated==2,"texture case %d keeps one texture, 2 wide",i)
    }
    testing.expect(t,assets_mesh_release(&assets,mesh) && assets_texture_release(&assets,texture) && assets.stats.generated==0)
}

// A generated material has an id and a row of its own with its values and
// parameters, keeps both when made again, is refused whole for values a
// material file could not hold, survives collection and reload, and gives
// back its row when released.
@(test)
generated_materials_keep_their_id_and_row_and_refuse_what_a_file_could_not_hold :: proc(t:^testing.T) {
    assets:Assets
    if !testing.expect(t,assets_init(&assets,{root="assets",capacity=4})) {return}
    defer assets_destroy(&assets)
    info:=asset.MATERIAL_DEFAULTS
    info.base_color,info.roughness,info.alpha_mode={1,0.5,0},0.25,.Additive
    glow:asset.Material_Parameter
    base.text_set(glow.name[:],"glow")
    glow.kind,glow.components,glow.value=.Float,1,{2,0,0,0}
    id,made:=assets_material_generate(&assets,info,{glow})
    if !testing.expect(t,made && assets.stats.generated==1 && assets.stats.materials==1) {return}
    row:=assets_material_row(&assets,id)
    material:=assets_material(&assets,id)
    testing.expect(t,row!=0 && material.generated && material.info.alpha_mode==.Additive && len(assets_material_parameters(&assets,material))==1)
    testing.expect(t,assets_material_values(&assets,row).base_color=={1,0.5,0})
    testing.expect(t,assets_collect(&assets)==0 && !assets_reload(&assets,id),"a generated material has no file to unload or read again")
    bad:=info
    bad.roughness=2
    twice:=[2]asset.Material_Parameter{glow,glow}
    cases:=[?]struct{id:base.Asset_Id,info:asset.Material_Info,parameters:[]asset.Material_Parameter,ok:bool,roughness:f32}{
        {id,bad,nil,false,0.25},
        {id,info,twice[:],false,0.25},
        {{},info,nil,false,0.25},
        {id,asset.MATERIAL_DEFAULTS,nil,true,1},
    }
    for c,i in cases {
        testing.expectf(t,assets_material_regenerate(&assets,c.id,c.info,c.parameters)==c.ok,"case %d",i)
        testing.expectf(t,assets_material_row(&assets,id)==row && assets_material_values(&assets,row).roughness==c.roughness,"case %d keeps its row, of roughness %v",i,c.roughness)
    }
    _,refused:=assets_material_generate(&assets,bad)
    testing.expect(t,!refused && assets.stats.generated==1 && assets.stats.materials==1,"values a file could not hold make nothing")
    revision:=assets.revision
    testing.expect(t,assets_material_release(&assets,id) && !assets_material_release(&assets,id))
    testing.expect(t,assets.stats.generated==0 && assets.stats.materials==0 && assets.revision>revision && len(assets.parameters)==0)
    again,remade:=assets_material_generate(&assets,info)
    testing.expect(t,remade && again!=id && assets_material_row(&assets,again)==row,"its row is given to the next")
}
