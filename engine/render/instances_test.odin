package render

import "core:math"
import "core:mem"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import gpu "mirai:render"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"

// A list is taken whole or refused whole: colors that are not one an
// instance and more instances than a batch holds leave what it had.
@(test)
instances_set_takes_a_list_whole_or_leaves_what_it_had :: proc(t:^testing.T) {
    lists:Instance_Lists
    defer core.value_free(&lists,type_info_of(Instance_Lists))
    e:=core.entity_make(7,1)
    two:=[2]Batch_Instance{batch_instance({1,0,0},1,1),batch_instance({2,0,0},1,1)}
    testing.expect(t,instances_set(&lists,e,two[:]))
    // A slice as long as more than a batch holds, refused before a read of it.
    hostile:=([^]Batch_Instance)(&two[0])[:BATCH_INDICES_MAX+1]
    cases:=[?]struct{instances:[]Batch_Instance,colors:[]u32}{
        {two[:1],[]u32{1,2}},
        {two[:],[]u32{1}},
        {hostile,nil},
    }
    for c,i in cases {
        revision:=lists.revision
        testing.expectf(t,!instances_set(&lists,e,c.instances,c.colors),"case %d is refused",i)
        list:=instances_view(&lists,e)
        testing.expectf(t,lists.revision==revision && len(list.instances)==2 && list.instances[1]==two[1] && len(list.colors)==0,"case %d leaves what it had",i)
    }
    testing.expect(t,!instances_set(nil,e,two[:]))
}

// A list given again within its room allocates nothing; one of an entity
// that took the index of another frees the older's, and clearing frees it.
@(test)
instances_lists_keep_their_room_and_free_what_goes :: proc(t:^testing.T) {
    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    context.allocator=mem.tracking_allocator(&tracking)
    lists:Instance_Lists
    many:[64]Batch_Instance
    for &b,i in many {b=batch_instance({f32(i),0,0},1,1)}
    colors:[64]u32
    for &c in colors {c=BATCH_COLOR_PLAIN}
    first:=core.entity_make(3,1)
    testing.expect(t,instances_set(&lists,first,many[:],colors[:]))
    allocations:=tracking.total_allocation_count
    testing.expect(t,instances_set(&lists,first,many[:32],colors[:32]) && instances_set(&lists,first,many[:],colors[:]))
    testing.expect_value(t,tracking.total_allocation_count,allocations)
    list:=instances_edit(&lists,first)
    testing.expect(t,list.revision==lists.revision && len(list.instances)==64)
    // The entity of the same index and another generation takes the place of the first.
    second:=core.entity_make(3,2)
    testing.expect(t,core.entity_index(second)==core.entity_index(first) && second!=first)
    testing.expect(t,instances_set(&lists,second,many[:4]))
    testing.expect(t,core.entity_map_get(&lists.lists,first)==nil && len(instances_view(&lists,second).instances)==4)
    testing.expect(t,instances_clear(&lists,second) && !instances_clear(&lists,second))
    core.value_free(&lists,type_info_of(Instance_Lists))
    testing.expect_value(t,len(tracking.allocation_map),0)
}

// Instances in the space of an entity land where its place, turn and scale
// put them; under the identity they are copied as given.
@(test)
instances_place_puts_them_in_the_space_of_the_entity :: proc(t:^testing.T) {
    turn:=mm.Quat(quaternion(w=math.cos(f32(math.PI)/4),x=0,y=math.sin(f32(math.PI)/4),z=0)) // a quarter turn around +Y
    local:=[2]Batch_Instance{batch_instance({1,0,0},1,1),batch_instance({0,0,2},turn,{1,2,1})}
    cases:=[?]struct{world:mm.Transform,positions:[2][3]f32,scale:[2][3]f32}{
        {mm.TRANSFORM_IDENTITY,{{1,0,0},{0,0,2}},{{1,1,1},{1,2,1}}},
        {{{10,0,-5},1,{1,1,1}},{{11,0,-5},{10,0,-3}},{{1,1,1},{1,2,1}}},
        {{{0,0,0},1,{2,2,2}},{{2,0,0},{0,0,4}},{{2,2,2},{2,4,2}}},
        {{{0,1,0},turn,{1,1,1}},{{0,1,-1},{2,1,0}},{{1,1,1},{1,2,1}}},
    }
    placed:[dynamic]Batch_Instance
    defer delete(placed)
    for c,i in cases {
        testing.expect(t,instances_place(c.world,local[:],&placed) && len(placed)==2)
        if c.world==mm.TRANSFORM_IDENTITY {testing.expectf(t,placed[0]==local[0] && placed[1]==local[1],"case %d copies them as given",i)}
        for b,k in placed {
            rotation,scale:=batch_instance_unpack(b)
            testing.expectf(t,near(b.position,c.positions[k]) && near(scale,c.scale[k]),"case %d instance %d: %v %v",i,k,b.position,scale)
            want:=mm.quat_rotate(c.world.rotation,mm.quat_rotate(k==1?turn:1,{1,0,0}))
            testing.expectf(t,near(mm.quat_rotate(rotation,{1,0,0}),want,0.01),"case %d instance %d turns with the entity",i,k)
        }
    }
    near :: proc(a,b:[3]f32,within:f32=1e-3) -> bool {return abs(a.x-b.x)<within && abs(a.y-b.y)<within && abs(a.z-b.z)<within}
}

// The batch of an entity with Instances: set in the first frame with what
// its list holds where the entity puts it, while the entity's own instance
// is drawn elsewhere; set again only when the list, the entity or what it
// shows changes; removed while hidden, and when the entity loses Instances,
// which draws its mesh again.
@(test)
instances_draw_sets_the_batch_only_when_something_changed :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    drawn:Instances_Drawn
    defer instances_drawn_free(&drawn)
    problems:core.Problems
    w:=&f.world
    e:=sync_cube(f,100)
    core.add(&w.instances,e,INSTANCES_DEFAULT)
    grid:[16]Batch_Instance
    for &b,i in grid {b=batch_instance({f32(i%4)*2,0,f32(i/4)*2},1,1)}
    testing.expect(t,instances_set(&w.instance_lists,e,grid[:]))
    frame :: proc(f:^Sync_Fixture,drawn:^Instances_Drawn,problems:^core.Problems) -> u64 {
        w:=&f.world
        test_world_settle(w)
        instances_draw(drawn,core.read(&w.instances),core.ref(&w.instance_lists),core.read(&w.meshes),core.read(&w.slots),core.read(&w.values),core.read(&w.worlds),core.read(&w.hidden),core.read(&w.parents),core.read(&w.layers),core.read(&w.elsewhere),core.commands(w,test_world_info(w)),{},&f.app,problems)
        test_world_settle(w)
        sync_frame(f)
        return batches_revision(&f.renderer)
    }
    met :: proc(f:^Sync_Fixture,e:core.Entity,x,z:f32) -> bool {
        hit,found:=batch_ray(&f.renderer,{},{x+0.25,5,z+0.25},{0,-1,0},10)
        return found && hit.object_id==u64(e)
    }
    count :: proc(f:^Sync_Fixture) -> (batches,instances:int) {return gpu.batch_count(&f.renderer)}

    revision:=frame(f,&drawn,&problems)
    batches,instances:=count(f)
    testing.expect(t,batches==1 && instances==len(grid),"one batch holds every instance")
    testing.expect(t,core.has(&w.elsewhere,e) && instance_of(&f.sync,e)<0,"the entity's own mesh is drawn elsewhere: by its batch")
    testing.expect(t,met(f,e,106,6) && met(f,e,100,0) && !met(f,e,99,0),"each instance is where the entity puts it")
    testing.expect_value(t,frame(f,&drawn,&problems),revision)

    cases:=[?]struct{name:string,change:proc(f:^Sync_Fixture,e:core.Entity),count:int,at:[2]f32}{
        {"a list given again",proc(f:^Sync_Fixture,e:core.Entity) {list:=instances_view(&f.world.instance_lists,e);instances_set(&f.world.instance_lists,e,list.instances[:2])},2,{102,0}},
        {"the entity moved",proc(f:^Sync_Fixture,e:core.Entity) {core.edit(&f.world.worlds,e).transform.position.x=200},2,{202,0}},
        {"what it shows",proc(f:^Sync_Fixture,e:core.Entity) {core.add(&f.world.values,e,Material_Values{color={0.5,0.5,0.5,1}})},2,{202,0}},
        {"its fade",proc(f:^Sync_Fixture,e:core.Entity) {core.edit(&f.world.instances,e).cull_distance=50},2,{202,0}},
        {"its vertex hook",proc(f:^Sync_Fixture,e:core.Entity) {
            given:=core.edit(&f.world.instances,e)
            given.vertex,given.reach,given.sway={1,2,3,4},0.5,0.25
        },2,{202,0}},
    }
    for c in cases {
        before:=batches_revision(&f.renderer)
        c.change(f,e)
        after:=frame(f,&drawn,&problems)
        batches,instances=count(f)
        testing.expectf(t,after!=before && batches==1 && instances==c.count && met(f,e,c.at.x,c.at.y),"%s sets the batch again",c.name)
        testing.expectf(t,frame(f,&drawn,&problems)==after,"after %s a frame sets nothing",c.name)
    }

    // The numbers of the hook, how far it moves a point and how far it sways
    // one go to the batch, whose boxes the views cull by grow by its reach.
    for i in 0..<gpu.batch_records(&f.renderer) {
        info:=gpu.batch_info(&f.renderer,i) or_continue
        testing.expect(t,info.desc.vertex=={1,2,3,4} && info.desc.reach==0.5 && info.desc.sway==0.25,"the batch has the vertex hook of its Instances")
    }

    core.add(&w.hidden,e,Hidden{})
    frame(f,&drawn,&problems)
    batches,_=count(f)
    testing.expect(t,batches==0 && core.has(&w.elsewhere,e),"hidden, it draws nothing")
    core.remove(&w.hidden,e)
    frame(f,&drawn,&problems)
    batches,_=count(f)
    testing.expect_value(t,batches,1)
    core.remove(&w.instances,e)
    frame(f,&drawn,&problems)
    batches,_=count(f)
    testing.expect(t,batches==0 && !core.has(&w.elsewhere,e) && instance_of(&f.sync,e)>=0,"without Instances the entity draws its own mesh again")
    testing.expect_value(t,problems.count,0)
    // Given more values than it holds, a batch says so as a mesh does.
    core.add(&w.instances,e,INSTANCES_DEFAULT)
    full:=MATERIAL_VALUES_DEFAULT
    for i in 0..=MATERIAL_VALUES_CAPACITY {material_value(&full,u64(i)+1,1)}
    core.add(&w.values,e,full)
    frame(f,&drawn,&problems)
    testing.expect(t,core.problem_find(&problems,e,"render.material_values")!=nil)
}

// Every slot of a batch draws, blends (Blend, Additive) too: only
// glass, a blend with transmission, is not drawn by a batch, and Instances
// whose material is glass say so.
@(test)
instances_of_a_glass_material_report_it :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    drawn:Instances_Drawn
    defer instances_drawn_free(&drawn)
    w:=&f.world
    one:=[1]Batch_Instance{batch_instance({0,0,0},1,1)}
    cases:=[?]struct{mode:asset.Alpha_Mode,transmission:f32,reported:bool}{{.Opaque,0,false},{.Mask,0,false},{.Blend,0,false},{.Additive,0,false},{.Blend,1,true}}
    for c in cases {
        problems:core.Problems
        e:=sync_cube(f,0)
        core.add(&w.instances,e,INSTANCES_DEFAULT)
        values:=MATERIAL_VALUES_DEFAULT
        testing.expect(t,material_value(&values,"alpha_mode",f32(c.mode)) && material_value(&values,"transmission",c.transmission))
        core.add(&w.values,e,values)
        testing.expect(t,instances_set(&w.instance_lists,e,one[:]))
        test_world_settle(w)
        instances_draw(&drawn,core.read(&w.instances),core.ref(&w.instance_lists),core.read(&w.meshes),core.read(&w.slots),core.read(&w.values),core.read(&w.worlds),core.read(&w.hidden),core.read(&w.parents),core.read(&w.layers),core.read(&w.elsewhere),core.commands(w,test_world_info(w)),{},&f.app,&problems)
        test_world_settle(w)
        reported:=problems.count==1 && base.text_equal(problems.entries[0].code[:],"render.instances_glass")
        testing.expectf(t,reported==c.reported && (problems.count==0)==!c.reported,"%v of transmission %v: reported %v",c.mode,c.transmission,reported)
    }
}

// What a world makes by a name is made once for the same content, made again
// keeping its id for other content, and released with the world.
@(test)
procedural_assets_are_made_once_by_content_and_again_in_place :: proc(t:^testing.T) {
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root="assets",capacity=8})) {return}
    defer host.assets_destroy(&assets)
    p:Procedural
    plane,cube:geom.Mesh_Buffer
    geom.mesh_buffer_init(&plane);geom.mesh_buffer_init(&cube)
    defer {geom.mesh_buffer_destroy(&plane);geom.mesh_buffer_destroy(&cube)}
    testing.expect(t,geom.plane_build(&plane) && geom.cube_build(&cube))
    blade,made:=procedural_mesh(&p,&assets,"blade",geom.mesh_buffer_view(&plane))
    testing.expect(t,made && host.assets_mesh_generated(&assets,blade) && assets.stats.generated==1)
    structure:=assets.structure
    again,_:=procedural_mesh(&p,&assets,"blade",geom.mesh_buffer_view(&plane))
    testing.expect(t,again==blade && assets.structure==structure,"the same content is the mesh there is")
    found,known:=procedural_find(&p,"blade")
    testing.expect(t,known && found==blade)
    reshaped,_:=procedural_mesh(&p,&assets,"blade",geom.mesh_buffer_view(&cube))
    testing.expect(t,reshaped==blade && assets.stats.generated==1 && assets.structure>structure && host.assets_mesh(&assets,blade).index_count==36,"other content is made again in place, with its id")

    white:=[4]u8{255,255,255,255}
    red:=[4]u8{255,0,0,255}
    noise,painted:=procedural_texture(&p,&assets,"noise",white[:],1,1)
    testing.expect(t,painted && assets.stats.generated==2)
    same,_:=procedural_texture(&p,&assets,"noise",white[:],1,1)
    repainted,_:=procedural_texture(&p,&assets,"noise",red[:],1,1)
    testing.expect(t,same==noise && repainted==noise && assets.stats.generated==2)
    refusals:=[?]struct{name:string,texture:bool}{{"blade",true},{"noise",false}}
    for r in refusals {
        ok:bool
        if r.texture {_,ok=procedural_texture(&p,&assets,r.name,white[:],1,1)} else {_,ok=procedural_mesh(&p,&assets,r.name,geom.mesh_buffer_view(&plane))}
        testing.expectf(t,!ok,"%s is of the other kind",r.name)
    }
    _,ok:=procedural_texture(&p,&assets,"short",white[:],2,2)
    testing.expect(t,!ok && assets.stats.generated==2,"pixels that are not width by height make nothing")
    testing.expect(t,procedural_release(&p,"noise") && !procedural_release(&p,"noise") && assets.stats.generated==1)
    procedural_free(&p)
    testing.expect(t,assets.stats.generated==0 && !host.assets_mesh_generated(&assets,blade),"the world takes what it made with it")
}

// A material made by a name is made once for the same values, given others
// in place with its id and row, refused whole for values a file could not
// hold or a name of another kind, and released with the world.
@(test)
procedural_materials_are_made_once_by_values_and_again_in_place :: proc(t:^testing.T) {
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root="assets",capacity=8})) {return}
    defer host.assets_destroy(&assets)
    p:Procedural
    defer procedural_free(&p)
    white:=[4]u8{255,255,255,255}
    noise,_:=procedural_texture(&p,&assets,"noise",white[:],1,1)
    info:=asset.MATERIAL_DEFAULTS
    info.base_color,info.alpha_mode=0.5,.Blend
    info.maps.base_color.texture=noise
    spark,made:=procedural_material(&p,&assets,"spark",info,{procedural_parameter("glow",2)})
    if !testing.expect(t,made && assets.stats.generated==2) {return}
    row:=host.assets_material_row(&assets,spark)
    shown:=host.assets_material_values(&assets,row)
    testing.expect(t,shown.alpha_mode==.Blend && shown.textures[.Base_Color]==0,"without a renderer no texture handle is given")
    structure:=assets.structure
    same,_:=procedural_material(&p,&assets,"spark",info,{procedural_parameter("glow",2)})
    testing.expect(t,same==spark && assets.structure==structure)
    info.roughness=0.3
    again,_:=procedural_material(&p,&assets,"spark",info,{procedural_parameter("glow",3)})
    testing.expect(t,again==spark && host.assets_material_row(&assets,spark)==row && host.assets_material_values(&assets,row).roughness==0.3)
    bad:=info
    bad.opacity=-1
    refusals:=[?]struct{name:string,info:asset.Material_Info}{{"spark",bad},{"noise",info},{"fresh",bad}}
    for r in refusals {
        _,ok:=procedural_material(&p,&assets,r.name,r.info)
        testing.expectf(t,!ok,"%s is refused",r.name)
    }
    testing.expect(t,host.assets_material_values(&assets,row).roughness==0.3 && assets.stats.generated==2,"a refusal leaves what there was")
    procedural_free(&p)
    testing.expect(t,assets.stats.generated==0 && assets.stats.materials==0,"the world takes what it made with it")
}

// Heavy meshes and textures made from inputs are built once, written to the
// cache folder, and read back by the next world for the same inputs without
// building them: the same asset. Other inputs build again in place.
@(test)
procedural_cached_assets_are_read_back_without_building :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"procedural-cache")
    if folder=="" {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root="assets",capacity=8})) {return}
    defer host.assets_destroy(&assets)
    Built :: struct {meshes,textures:int,rows:int}
    build_mesh :: proc(data:rawptr,mesh:^geom.Mesh) -> bool {
        built:=(^Built)(data)
        built.meshes+=1
        buffer:geom.Mesh_Buffer
        geom.mesh_buffer_init(&buffer,context.temp_allocator)
        geom.plane_build(&buffer,rows=built.rows) or_return
        mesh^=geom.mesh_buffer_view(&buffer)
        return true
    }
    build_texture :: proc(data:rawptr,pixels:[]u8,width,height:int) -> bool {
        (^Built)(data).textures+=1
        for &v,i in pixels {v=u8(i*7)}
        return true
    }
    built:=Built{rows=4}
    runs:[2]struct{mesh:host.Assets_Mesh,pixels:[]u8,id:base.Asset_Id}
    for &run,i in runs {
        p:Procedural
        testing.expect(t,procedural_cache_set(&p,folder))
        mesh,made:=procedural_mesh_cached(&p,&assets,"rock",7,build_mesh,&built)
        texture,painted:=procedural_texture_cached(&p,&assets,"lut",7,4,2,build_texture,&built)
        testing.expectf(t,made && painted,"run %d makes both",i)
        testing.expectf(t,built.meshes==1 && built.textures==1,"run %d: built once over both runs (%d meshes, %d textures)",i,built.meshes,built.textures)
        run.mesh=host.assets_mesh(&assets,mesh)^
        run.id=mesh
        if i==0 {
            again,_:=procedural_mesh_cached(&p,&assets,"rock",7,build_mesh,&built)
            testing.expect(t,again==mesh && built.meshes==1,"the same inputs are the mesh there is")
        }
        procedural_free(&p)
    }
    testing.expect(t,runs[0].mesh.vertex_count>0 && runs[0].mesh.index_count==runs[1].mesh.index_count && runs[0].mesh.vertex_count==runs[1].mesh.vertex_count,"the mesh read back is the one built")
    testing.expect(t,runs[0].mesh.bounds_min==runs[1].mesh.bounds_min && runs[0].mesh.bounds_max==runs[1].mesh.bounds_max)
    p:Procedural
    defer procedural_free(&p)
    testing.expect(t,procedural_cache_set(&p,folder))
    first,_:=procedural_mesh_cached(&p,&assets,"rock",7,build_mesh,&built)
    built.rows=8
    other,remade:=procedural_mesh_cached(&p,&assets,"rock",8,build_mesh,&built)
    testing.expect(t,remade && other==first && built.meshes==2 && host.assets_mesh(&assets,first).index_count>runs[0].mesh.index_count,"other inputs build again in place, with its id")
    texture,_:=procedural_texture_cached(&p,&assets,"lut",7,4,2,build_texture,&built)
    testing.expect(t,built.textures==1 && host.assets_texture(&assets,texture).width==4,"the pixels read back are not built")
    _,refused:=procedural_mesh_cached(&p,&assets,"lut",7,build_mesh,&built)
    testing.expect(t,!refused,"a name of another kind is refused")
}
