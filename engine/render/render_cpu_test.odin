package render

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:host"
import "mirai:core"
import "mirai:std/base"
import "mirai:std/jobs"
import gpu "mirai:render"
import "mirai:render/abi"

@(test)
a_simulated_mesh_moves_once_per_draw_even_between_ticks :: proc(t:^testing.T) {
    sync:Render_Sync
    defer render_sync_free(&sync)
    worlds:core.Table(core.World_Transform)
    defer core.table_destroy(&worlds)
    draws:Draw_Transforms
    defer draw_transforms_free(&draws)
    e:=core.entity_make(1,1)
    core.entity_map_put(&sync.drawn,e,{})
    core.table_append(&worlds,e,{previous={rotation=1,scale=1},transform={position={8,0,0},rotation=1,scale=1}})
    seen:core.Seen
    tables:=Sync_Tables{worlds=core.read(&worlds),draws=core.ref(&draws)}
    for want,i in ([5]f32{2,4,20,8,8}) {
        if i==2 {core.entity_map_put(&draws.roots,e,{transform={position={20,0,0},rotation=1,scale=1}})}
        if i==3 {core.entity_map_remove(&draws.roots,e)}
        if i==4 {
            world:=core.edit(&worlds,e)
            world.previous=world.transform
        }
        instances_moved(&sync,tables,core.changes(&worlds,&seen),{alpha=min(f32(i+1)/4,1)})
        if testing.expect_value(t,len(sync.moved),1) {
            testing.expect_value(t,sync.moved_transforms[0][0,3],want)
        }
    }
    instances_moved(&sync,tables,core.changes(&worlds,&seen),core.FRAME_TIME_DEFAULT)
    testing.expect(t,len(sync.moved)==0 && len(sync.lerping)==0)
}

// The editor's Highlight outlines an entity in place of the Outline the game gives it.
@(test)
the_editor_outlines_an_entity_in_place_of_the_game :: proc(t:^testing.T) {
    w:Render_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    plain,outlined,both:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    child,grandchild,override_child:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.outlines,outlined,Outline{style=2});core.add(&w.outlines,both,Outline{style=2})
    core.add(&w.highlights,both,Highlight{level=1})
    core.add(&w.parents,child,core.Parent{entity=outlined})
    core.add(&w.parents,grandchild,core.Parent{entity=child})
    core.add(&w.parents,override_child,core.Parent{entity=outlined})
    core.add(&w.outlines,override_child,Outline{style=1})
    test_world_settle(&w)
    testing.expect_value(t,instance_outline(core.read(&w.highlights),core.read(&w.outlines),core.read(&w.parents),plain),u8(0))
    testing.expect_value(t,instance_outline(core.read(&w.highlights),core.read(&w.outlines),core.read(&w.parents),outlined),u8(HIGHLIGHT_LEVELS+2))
    testing.expect_value(t,instance_outline(core.read(&w.highlights),core.read(&w.outlines),core.read(&w.parents),both),u8(1))
    testing.expect_value(t,instance_outline(core.read(&w.highlights),core.read(&w.outlines),core.read(&w.parents),child),u8(HIGHLIGHT_LEVELS+2))
    testing.expect_value(t,instance_outline(core.read(&w.highlights),core.read(&w.outlines),core.read(&w.parents),grandchild),u8(HIGHLIGHT_LEVELS+2))
    testing.expect_value(t,instance_outline(core.read(&w.highlights),core.read(&w.outlines),core.read(&w.parents),override_child),u8(HIGHLIGHT_LEVELS+1))
    styles:=OUTLINE_STYLES_DEFAULT
    styles.styles[1]={color={2,0,0,1},fill=-1,behind=0.5}
    style:=outline_style_of(styles)
    testing.expect_value(t,style.colors[1],[4]f32{1,0,0,1})
    testing.expect_value(t,style.fill[1],0)
    testing.expect_value(t,style.behind[1],0.5)
}

@(test)
the_meshes_of_a_body_are_marked_with_the_local_player_whose_view_hides_it :: proc(t:^testing.T) {
    w:Render_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    body,arm,hand,other:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.parents,arm,core.Parent{entity=body})
    core.add(&w.parents,hand,core.Parent{entity=arm})
    test_world_settle(&w)
    tables:Sync_Tables
    tables.parents=core.read(&w.parents)
    testing.expect(t,body_owner(tables,hand)==0,"without bodies, no mesh is marked")
    tables.owned[2]=body
    testing.expect(t,body_owner(tables,body)==3 && body_owner(tables,hand)==3,"the body and what hangs from it are of slot 2")
    testing.expect(t,body_owner(tables,other)==0)
    core.add(&w.layers,hand,Layers{mask=1<<15})
    test_world_settle(&w)
    tables.layers=core.read(&w.layers)
    extras:=[3]gpu.Instance_Desc{{object_id=u64(hand),replace_source=true},{object_id=u64(hand)},{object_id=u64(hand),replace_source=true,layers=2}}
    extras_inherit(tables,extras[:])
    testing.expect(t,extras[0].layers==1<<15 && extras[0].owner==3,"what replaces a mesh is in its layers and of its body")
    testing.expect(t,extras[1].layers==0 && extras[1].owner==0,"a copy that does not replace it keeps its own")
    testing.expect(t,extras[2].layers==2 && extras[2].owner==3,"layers a replacement gives stay")
}

@(test)
the_ev100_that_shows_a_luminance_white_exposes_it_to_one :: proc(t:^testing.T) {
    for luminance in ([]f32{0.05,1,250,40000}) {
        unit:=luminance*gpu.exposure_of_ev100(ev100_white(luminance),0)
        testing.expectf(t,abs(unit-1)<1e-4,"%v nits at their ev100_white are %v, not 1",luminance,unit)
    }
}

@(test)
manual_ev100_matches_the_requested_gain :: proc(t:^testing.T) {
    for gain in ([]f32{0.05,1,16}) {
        actual:=gpu.exposure_of_ev100(ev100_for_gain(gain))
        testing.expectf(t,abs(actual/gain-1)<1e-5,"gain %v gives %v",gain,actual)
    }
}

// A few visual instances arriving over several frames must not copy the entire scene each time.
@(test)
sync_reuses_room_for_visual_instances_and_places_each_change_once :: proc(t:^testing.T) {
    track:mem.Tracking_Allocator
    mem.tracking_allocator_init(&track,context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    context.allocator=mem.tracking_allocator(&track)
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    cubes:[6145]core.Entity
    for &e,i in cubes {e=sync_cube(f,f32(i))}
    testing.expect_value(t,sync_frame(f),len(cubes))
    testing.expect_value(t,len(f.sync.moved),0)
    // The batches that stand in for the cubes are made before what is measured.
    for _ in 0..<2*STAND_IN_ROUNDS {sync_frame(f)}
    extra:=gpu.Instance_Desc{mesh=f.assets.shapes[.Cube].handle,transform=1,tint=1}
    for count in 1..=16 {
        for i in 0..<count {
            extra.object_id=u64(i+1)
            host.extras_instance_add(&f.app.extras,extra)
        }
        before,bytes:=track.total_allocation_count,track.total_memory_allocated
        touched:=sync_frame(f)
        testing.expectf(t,track.total_allocation_count==before,"%d extras: %d allocations, %d bytes",
                        count,track.total_allocation_count-before,track.total_memory_allocated-bytes)
        testing.expect_value(t,touched,1)
    }
    core.add(&f.world.values,cubes[5],MATERIAL_VALUES_DEFAULT)
    core.add(&f.world.lives,cubes[5],Material_Live{})
    sync_frame(f)
    for i in 0..<32 {
        for e in cubes[3:5] {
            world:=core.edit(&f.world.worlds,e)
            world.transform.position.y+=1
            world.previous=world.transform
        }
        core.edit(&f.world.meshes,cubes[3]).shadows=i%2!=0
        core.edit(&f.world.values,cubes[5]).color.x=f32(i)/32
        core.edit(&f.world.lives,cubes[5])
        before:=track.total_allocation_count
        touched:=sync_frame(f)
        if i>0 {testing.expect_value(t,track.total_allocation_count,before)}
        testing.expect(t,touched==3 && len(f.sync.made)==1 && len(f.sync.moved)==1 && len(f.sync.tinted)==1)
        before=track.total_allocation_count
        touched=sync_frame(f)
        testing.expect_value(t,track.total_allocation_count,before)
        testing.expect(t,touched==0 && len(f.sync.made)==0 && len(f.sync.moved)==0 && len(f.sync.tinted)==0)
    }
}

// The visual instances of a frame, as the chunks of a terrain, keep their index while the entities of the world
// come and go within a block, so neither they nor the rows of the batches after them go to the GPU again.
@(test)
entities_that_come_and_go_leave_the_index_of_the_visual_instances :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    cubes:[dynamic]core.Entity
    defer delete(cubes)
    for i in 0..<DRAWN_BLOCK-2 {append(&cubes,sync_cube(f,f32(i)))}
    extra:=gpu.Instance_Desc{mesh=f.assets.shapes[.Cube].handle,transform=1,tint=1}
    frame :: proc(f:^Sync_Fixture,extra:gpu.Instance_Desc) -> int {
        extra:=extra
        for i in 0..<3 {extra.object_id=u64(1000001+i);host.extras_instance_add(&f.app.extras,extra)}
        return sync_frame(f)
    }
    frame(f,extra)
    f.renderer.settings.ground_chunks=1
    s:=&f.renderer.scene
    // A step past the block and back moves them once each way.
    for c in ([]struct{come,go,first,touched:int}{{0,0,256,0},{1,0,256,1},{0,1,256,1},{1,1,256,1},{3,0,512,-1},{0,1,256,-1},{0,5,256,5},{0,0,256,0}}) {
        for _ in 0..<c.go {core.destroy(&f.world.entities,pop(&cubes))}
        for _ in 0..<c.come {append(&cubes,sync_cube(f,-1))}
        length,revision:=len(s.instances),instance_revision(&f.renderer)
        s.instances_dirty=false
        touched:=frame(f,extra)
        if !testing.expectf(t,drawn_count(&f.renderer)==len(cubes)+3 && len(s.instances)==c.first+3 && s.hidden_count==s.absent_count,"%v: %d instances, %d absent",c,len(s.instances),s.absent_count) {return}
        for i in 0..<3 {testing.expect_value(t,instance_object(&f.renderer,c.first+i),u64(1000001+i))}
        for i in len(cubes)..<c.first {testing.expect_value(t,instance_object(&f.renderer,i),0)}
        testing.expectf(t,s.instances_dirty==(len(s.instances)!=length),"%v: the table goes whole only with another length",c)
        testing.expectf(t,c.touched<0 || touched==c.touched,"%v: %d go",c,touched)
        testing.expect(t,(instance_revision(&f.renderer)!=revision)==(c.come+c.go>0),"who keeps an index is told")
        // What names a visual instance past those of the world finds it past the empty rows.
        testing.expect(t,ground_chunk_set(&f.renderer,{},{instance=u32(len(cubes)+2),size=8,revision=1}),f.renderer.error)
        testing.expect_value(t,f.renderer.ground.slots[0].chunk.instance,u32(c.first+2))
    }
}

// A visual instance given again as it is costs a comparison: the renderer does not make its row again. One that
// changed is made alone, and so is one whose mesh went while another took its handle.
@(test)
a_visual_instance_that_did_not_change_is_not_made_again :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    sync_cube(f,0)
    corners:=[3]gpu.Mesh_Vertex{{position={0,0,0},normal={0,1,0}},{position={1,0,0},normal={0,1,0}},{position={0,0,1},normal={0,1,0}}}
    mesh,_:=gpu.mesh_add(&f.renderer,corners[:],{0,1,2})
    extras:[4]gpu.Instance_Desc
    for &extra,i in extras {extra={object_id=u64(100+i),mesh=i==3?mesh:f.assets.shapes[.Cube].handle,transform=1,tint=1}}
    s:=&f.renderer.scene
    // Which rows a frame makes again: a row made has its box back.
    made :: proc(f:^Sync_Fixture,extras:[]gpu.Instance_Desc) -> (rows:[4]bool) {
        s:=&f.renderer.scene
        for extra in extras {host.extras_instance_add(&f.app.extras,extra)}
        before:=len(s.instances)
        if before>DRAWN_BLOCK {for &item in s.tlas_items[DRAWN_BLOCK:] {item.min=-77}}
        sync_frame(f)
        for &item,i in s.tlas_items[DRAWN_BLOCK:] {rows[i]=item.min!=-77}
        return
    }
    testing.expect_value(t,made(f,extras[:]),[4]bool{true,true,true,true})
    testing.expect_value(t,made(f,extras[:]),[4]bool{})
    extras[1].tint={1,0,0}
    extras[2].transform[1,3]=4
    was:=s.instances[DRAWN_BLOCK+2].world
    testing.expect_value(t,made(f,extras[:]),[4]bool{false,true,true,false})
    testing.expect(t,s.instances[DRAWN_BLOCK+2].prev_world==was,"it is drawn in motion from where it was")
    testing.expect_value(t,made(f,extras[:]),[4]bool{})
    testing.expect(t,gpu.mesh_remove(&f.renderer,mesh))
    again,_:=gpu.mesh_add(&f.renderer,corners[:],{0,1,2})
    testing.expect_value(t,again,mesh)
    testing.expect_value(t,made(f,extras[:]),[4]bool{false,false,false,true})
    testing.expect(t,s.instances[DRAWN_BLOCK+3].meta.w&gpu.INSTANCE_FLAG_HIDDEN==0,"the new mesh is drawn")
    testing.expect_value(t,made(f,extras[:2]),[4]bool{})
    testing.expect_value(t,drawn_count(&f.renderer),3)
    // Another world in between takes its place: all are given again.
    f.sync.synced=false
    testing.expect_value(t,made(f,extras[:2]),[4]bool{true,true,false,false})
}

// Only a material that changed can change what an entity derives of its materials: the meshes and textures that
// stream in and out ask nothing of the entities that derive theirs.
@(test)
a_mesh_that_goes_is_no_change_of_material :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    material,made:=host.assets_material_generate(&f.assets,asset.MATERIAL_DEFAULTS)
    e:=sync_cube(f,0)
    test_world_settle(&f.world)
    core.edit(&f.world.meshes,e).material=material
    core.add(&f.world.values,e,Material_Values{color={0,1,0,0.5}})
    sync_frame(f)
    testing.expect(t,made && len(f.sync.deriving)==1)
    // Its cuts would ask the device what it takes.
    f.assets.renderer=nil
    mesh,published:=host.assets_mesh_generate(&f.assets,{positions={{0,0,0},{1,0,0},{0,0,1}},indices={0,2,1}})
    testing.expect(t,published && host.assets_mesh_release(&f.assets,mesh))
    f.assets.renderer=&f.renderer
    sync_frame(f)
    testing.expect_value(t,cap(f.sync.changed_materials),0)
    info:=asset.MATERIAL_DEFAULTS
    info.roughness=0.25
    // An edit is told while some row derives from a material.
    _,derived:=host.assets_material_derive(&f.assets,host.assets_material_values(&f.assets,0))
    testing.expect(t,derived)
    testing.expect(t,host.assets_material_set(&f.assets,material,info,nil))
    sync_frame(f)
    testing.expect(t,cap(f.sync.changed_materials)>0,"the material does")
}

@(test)
parallel_placement_keeps_instance_order_and_exact_anchors_and_matrices :: proc(t:^testing.T) {
    pool:jobs.Job_System
    if !testing.expect(t,jobs.system_init(&pool,{threads=3})) {return}
    defer jobs.system_destroy(&pool)
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    context.allocator=mem.tracking_allocator(&tracker)
    context.temp_allocator=context.allocator
    sync:Render_Sync
    defer render_sync_free(&sync)
    worlds:core.Table(core.World_Transform)
    generated:core.Table(Generated_Mesh)
    defer core.table_destroy(&worlds)
    defer core.table_destroy(&generated)
    N :: 1027
    for i in 0..<N {
        e:=core.entity_make(i+1,1)
        core.table_append(&worlds,e,{previous={position={f32(i),0,0},rotation=1,scale=1},
            transform={position={f32(i),5,8},rotation=quaternion(x=0,y=0,z=0.6,w=0.8),scale=2}})
        if i%3==0 {core.table_append(&generated,e,{origin={1,2,3}})}
        core.entity_map_put(&sync.drawn,core.entity_make(N-i,1),{shifted=(N-1-i)%3==0})
    }
    tables:=Sync_Tables{worlds=core.read(&worlds),generated=core.read(&generated)}
    seen:core.Seen
    for pass in 0..<4 {
        sync.round+=1
        if pass==2 {for row in 0..<N {core.edit_at(&worlds,row).transform.position.x+=2}}
        frame:=core.Frame_Time{alpha=f32(pass+1)/5}
        before:=tracker.total_allocation_count
        instances_moved(&sync,tables,core.changes(&worlds,&seen),frame,pool=&pool)
        if pass>0 {testing.expect_value(t,tracker.total_allocation_count,before)}
        if !testing.expect(t,!sync.starved && len(sync.moved)==N) {return}
        for at,i in sync.moved {
            row:=i if pass%2==0 else N-1-i
            e:=core.entity_at(&worlds,row)
            generated_mesh,_:=core.get(&generated,e)
            anchor,m:=instance_place(core.at(&worlds,row),frame,tables.offsets,tables.parents,
                tables.worlds,tables.locals,tables.cameras,e,origin=generated_mesh.origin)
            if !testing.expect(t,int(at)==N-1-row && sync.moved_anchors[i]==anchor &&
                sync.moved_transforms[i]==m) {return}
        }
    }
    stats:=jobs.system_stats(&pool)
    testing.expect(t,stats.executed>0 && stats.temp_peak==0)
}

// A texture given to a number of a program, as one whose //! parameter lacks its kind, is a problem
// that names both until the material is given what the program takes.
@(test)
a_texture_its_program_does_not_take_is_a_problem :: proc(t:^testing.T) {
    r:=new(gpu.Renderer)
    defer free(r)
    text:=fmt.tprintf(`{{"version":%d,"programs":[{{"id":1,"name":"Sail","domain":"Surface","size":4,"parameters":[{{"name":"cloth","kind":"Float","components":1,"offset":0,"defaults":[0,0,0,0],"max":1}}]}}]}}`,abi.SHADER_CATALOG_VERSION)
    parsed:bool
    r.programs,parsed=gpu.program_catalog_parse(transmute([]u8)text)
    if !testing.expect(t,parsed) {return}
    defer gpu.program_catalog_destroy(&r.programs)
    r.programs.loaded=true
    a:host.Assets
    if !testing.expect(t,host.assets_init(&a,{root=base.test_folder(t,"parameters"),capacity=4})) {return}
    defer host.assets_destroy(&a)
    a.renderer=r
    defer a.renderer=nil
    p:Procedural
    defer procedural_free(&p)
    problems:core.Problems
    for parameter,i in ([]asset.Material_Parameter{procedural_parameter_texture("cloth",{7,7}),procedural_parameter("cloth",0.5)}) {
        _,made:=procedural_material(&p,&a,"sail",asset.MATERIAL_DEFAULTS,{parameter},"Sail")
        problems.count=0
        material_parameters_report(&problems,&a)
        said:=core.problem_find(&problems,core.NONE,"render.material_parameter")
        testing.expect(t,made && (said!=nil)==(i==0))
        if said!=nil {testing.expect(t,strings.contains(base.text_get(said.text[:]),`"cloth"`))}
    }
}
