package terrain

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:testing"
import "core:mem"
import "mirai:asset"
import "mirai:core"
import camera "mirai:engine/camera"
import phys "plugins:physics/runtime"
import render "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:std/base"
import mm "mirai:std/math"

when #config(TERRAIN_GPU,false) {
@(test)
shared_terrain_chunks_remain_visible_after_duplicate_copy_and_preview_retirement :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    source:Source;testing.expect(t,source_make(&source,.Heightfield,{65,1,65},1,32));defer source_destroy(&source)
    source.revision=1
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    id:=base.Asset_Id{93,94}
    testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source.terrain",root),id,&types),asset.Error.None)
    settings:=gpu.DEFAULT_SETTINGS
    settings.gi_enabled,settings.taa=false,false
    app,error,_:=host.app_create({gpu=true,gpu_validation=true,assets_root=root,window_desc={size={160,120}},threads=1,render_settings=settings})
    if !testing.expect_value(t,error,host.App_Error.None) || app==nil {return}
    defer host.app_destroy(app)
    worlds:[2]Terrain_Test_World
    defer for &w in worlds {terrain_test_world_free(&w)}
    for &w in worlds {if !terrain_test_world_init(t,&w) {return}}
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    poses:[2]core.Table(core.World_Transform);defer for &table in poses {core.table_destroy(&table)}
    hierarchies:[2]core.Hierarchy;defer for &hierarchy in hierarchies {core.value_free(&hierarchy,type_info_of(core.Hierarchy))}
    propagations:[2]core.Propagation;defer for &propagation in propagations {core.value_free(&propagation,type_info_of(core.Propagation))}
    jumps:core.Jumps
    slots:core.Table(render.Material_Slots);defer core.table_destroy(&slots)
    viewmodels:core.Table(render.Viewmodel);defer core.table_destroy(&viewmodels)
    hidden:core.Table(render.Hidden);defer core.table_destroy(&hidden)
    carried:core.Table(core.Carried);defer core.table_destroy(&carried)
    elsewhere:core.Table(render.Drawn_Elsewhere);defer core.table_destroy(&elsewhere)
    suns:core.Table(render.Sun);defer core.table_destroy(&suns)
    points:core.Table(render.Point_Light);defer core.table_destroy(&points)
    spots:core.Table(render.Spot_Light);defer core.table_destroy(&spots)
    rects:core.Table(render.Rect_Light);defer core.table_destroy(&rects)
    emissions:core.Table(render.Light_Emission);defer core.table_destroy(&emissions)
    layers:core.Table(render.Layers);defer core.table_destroy(&layers)
    skies:core.Table(render.Sky);core.table_init(&skies,"Sky");defer core.table_destroy(&skies)
    posts:core.Table(render.View_Volume);defer core.table_destroy(&posts)
    highlights:core.Table(render.Highlight);defer core.table_destroy(&highlights)
    offsets:core.Table(render.Draw_Offset);defer core.table_destroy(&offsets)
    sync:render.Render_Sync;defer render.render_sync_free(&sync)
    view:=core.VIEW_DEFAULT
    view.position,view.rotation,view.size={12,15,18},mm.quat_look({-12,-15,-18},{0,1,0}),{160,120}
    view.fov=50*mm.RAD_PER_DEG
    owner:=core.create(&worlds[0].entities)
    core.add(&worlds[0].transforms,owner,core.TRANSFORM_IDENTITY)
    core.add(&worlds[0].looks,owner,render.Material_Values{color={1,1,1,1},emission={3,3,3}})
    core.add(&worlds[0].terrains,owner,Terrain{source=id,revision=1})
    reference:[]u8;defer delete(reference)
    preview:base.Asset_Id
    scratch:Chunk_Mesh;chunk_mesh_init(&scratch);defer chunk_mesh_destroy(&scratch)
    for pass in 0..<6 {
        current:=0
        if pass==2 || pass==4 {test_world_copy(&worlds[1].w,&worlds[0].w);current=1}
        w:=&worlds[current]
        if pass==1 {
            duplicate:=core.create(&w.entities)
            transform:=core.TRANSFORM_IDENTITY;transform.position.x=72
            core.add(&w.transforms,duplicate,transform)
            core.add(&w.looks,duplicate,render.Material_Values{color={0,1,0,1},emission={3,3,3}})
            core.add(&w.terrains,duplicate,Terrain{source=id,revision=1})
        }
        test_world_settle(&w.w)
        quad_settle(w,&resident,app,{},view)
        core.hierarchy_settle(&hierarchies[current],&w.parents,&w.entities)
        core.transforms_propagate(core.read(&w.transforms),core.ref(&hierarchies[current]),&poses[current],&propagations[current],&jumps,{})
        core.table_settle(&poses[current],&w.entities)
        testing.expect_value(t,core.count(&w.statics),pass==0?4:8)
        // Each terrain builds its own pieces of the shared source.
        testing.expect_value(t,len(resident.sources),pass==0?1:2)
        if pass==4 {
            testing.expect(t,chunk_build(&w.data.entries[0].source,{0,0,0},&scratch))
            for &position in scratch.geometry.positions {position.y+=0.2}
            made:bool
            preview,made=chunk_publish(app.assets,&scratch)
            testing.expect(t,made)
        } else if preview!={} {testing.expect(t,host.assets_mesh_release(app.assets,preview));preview={}}
        for _ in 0..<3 {
            host.app_frame_begin(app)
            if preview!={} {
                for marker,row in w.chunks.values {
                    if marker.coord!=([3]i32{}) {continue}
                    e:=w.chunks.entities[row]
                    world,_:=core.get(&poses[current],e)
                    tint:=render.appearance_of(&w.looks,&w.generated,e)
                    instance,usable:=render.mesh_instance(app.assets,{mesh=preview},mm.transform_matrix(world.transform),tint)
                    testing.expect(t,usable)
                    instance.object_id,instance.copy_owner,instance.copy_variant,instance.replace_source=u64(e),99,1,true
                    testing.expect(t,host.extras_instance_add(&app.extras,instance))
                }
            }
            host.app_camera_set(app,host.camera_from_view(view),view.cut,view.carried)
            outlines:core.Table(render.Outline);defer core.table_destroy(&outlines)
            outline_styles:=render.OUTLINE_STYLES_DEFAULT
            lives:core.Table(render.Material_Live);defer core.table_destroy(&lives)
            render.render_sync(&sync,app,{},core.FRAME_TIME_DEFAULT,{},core.read(&poses[current]),core.read(&w.statics),core.read(&w.generated),core.read(&slots),core.read(&w.looks),core.read(&lives),core.read(&hidden),core.read(&carried),core.read(&elsewhere),core.read(&w.parents),{},core.read(&suns),core.read(&points),core.read(&spots),core.read(&rects),core.read(&emissions),core.read(&skies),{},core.read(&posts),{},{},{},core.read(&highlights),core.read(&outlines),{&outline_styles},core.read(&offsets),core.read(&layers),{},{},{},{},{},nil,nil,core.read(&viewmodels),{},{})
            host.app_frame_end(app)
        }
        if pass==4 {continue}
        pixels,_,_,captured:=host.app_capture_pixels(app)
        if !testing.expect(t,captured) {delete(pixels);return}
        if pass==0 {
            reference=pixels
            camera:=host.camera_from_view(view)
            vp:=mm.perspective(camera.fov_y*mm.RAD_PER_DEG,160.0/120.0,camera.near,camera.far)*mm.look_at(camera.position,camera.position+camera.forward,camera.up)
            for point in ([4]mm.Vec3{{-2,0,-2},{2,0,-2},{-2,0,2},{2,0,2}}) {
                pixel,_,visible:=mm.world_to_screen(point,{160,120},vp)
                at:=(int(pixel.y)*160+int(pixel.x))*4
                if testing.expect(t,visible && at>=0 && at+3<len(reference)) {testing.expect(t,reference[at]>150,"each terrain quadrant is present")}
            }
        } else {
            testing.expectf(t,mem.compare(pixels,reference)==0,"all terrain quadrants remain after duplicate, world copy or preview retirement (pass %d)",pass)
            delete(pixels)
        }
    }
    testing.expect_value(t,rhi.device_validation_errors(app.device),0)
}
}

// The residency of the GPU test above, without its captures: a terrain, a
// duplicate of its source, copies of the world back and forth.
@(test)
terrains_of_a_shared_source_keep_one_set_of_pieces_each_across_world_copies :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    source:Source;testing.expect(t,source_make(&source,.Heightfield,{65,1,65},1,32));defer source_destroy(&source)
    source.revision=1
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    id:=base.Asset_Id{93,95}
    testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source.terrain",root),id,&types),asset.Error.None)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=32}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    worlds:[2]Terrain_Test_World
    defer for &w in worlds {terrain_test_world_free(&w)}
    for &w in worlds {if !terrain_test_world_init(t,&w) {return}}
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    owner:=core.create(&worlds[0].entities)
    core.add(&worlds[0].transforms,owner,core.TRANSFORM_IDENTITY)
    core.add(&worlds[0].terrains,owner,Terrain{source=id,revision=1})
    duplicate:=core.NONE
    for pass in 0..<6 {
        current:=0
        if pass==2 || pass==4 {test_world_copy(&worlds[1].w,&worlds[0].w);current=1}
        w:=&worlds[current]
        if pass==1 {
            duplicate=core.create(&w.entities)
            transform:=core.TRANSFORM_IDENTITY;transform.position.x=72
            core.add(&w.transforms,duplicate,transform)
            core.add(&w.terrains,duplicate,Terrain{source=id,revision=1})
        }
        test_world_settle(&w.w)
        terrain_test_update(w,&resident,&app)
        testing.expect_value(t,len(w.chunks.values),pass==0?4:8)
        testing.expect_value(t,len(resident.owners),pass==0?1:2)
        testing.expect_value(t,len(resident.sources),pass==0?1:2)
        for author in ([2]core.Entity{owner,duplicate}) {
            if author==core.NONE {continue}
            mine:=resident_source_find(&resident,id,author)
            if !testing.expectf(t,mine!=nil,"pass %d: terrain %v has its pieces",pass,author) {continue}
            for chunk in test_rows(&mine.chunks)[:mine.quad.first[1]] {testing.expect(t,host.assets_mesh_generated(&assets,chunk.mesh))}
        }
    }
}

@(test)
restored_entity_handles_do_not_turn_authors_into_cached_terrain_chunks :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    source:Source;testing.expect(t,source_make(&source,.Heightfield,{9,1,9},1,4));defer source_destroy(&source)
    source.revision=1
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    id:=base.Asset_Id{95,96}
    testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source.terrain",root),id,&types),asset.Error.None)
    for keep_original in ([2]bool{true,false}) {
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=32}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    owner:=core.create(&w.entities)
    core.add(&w.ids,owner,{value=1})
    for index in 2..<4 {core.add(&w.ids,core.create(&w.entities),{value=base.Entity_Id(index)})}
    core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
    core.add(&w.terrains,owner,Terrain{source=id,revision=1})
    test_world_settle(&w.w)
    authors:core.Entities;core.entities_init(&authors);defer core.entities_destroy(&authors)
    core.entities_copy(&authors,&w.entities)
    terrain_test_update(&w,&resident,&app)
    if !testing.expect(t,len(resident.owners)==1 && len(w.chunks.values)==4) {return}
    stale:=w.chunks.entities[0]
    for e in w.chunks.entities {stale=min(stale,e)}
    epoch:=w.data.epoch
    core.entities_copy(&w.entities,&authors)
    core.table_clear(&w.chunks);core.table_clear(&w.parents);core.table_clear(&w.transforms)
    core.table_clear(&w.statics);core.table_clear(&w.generated);core.table_clear(&w.colliders);core.table_clear(&w.looks)
    core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
    core.add(&w.statics,owner,render.Mesh_Renderer{})
    duplicate:=core.create(&w.entities)
    testing.expect_value(t,duplicate,stale)
    core.add(&w.ids,duplicate,{value=4})
    transform:=core.TRANSFORM_IDENTITY;transform.position.x=72
    core.add(&w.transforms,duplicate,transform)
    core.add(&w.terrains,duplicate,Terrain{source=id,revision=1})
    if !keep_original {core.remove(&w.terrains,owner)}
    test_world_settle(&w.w)
    terrain_test_update(&w,&resident,&app)
    testing.expect_value(t,w.data.epoch,epoch)
    testing.expect_value(t,len(w.chunks.values),keep_original?8:4)
    // Each terrain builds its own pieces.
    testing.expect_value(t,len(resident.sources),keep_original?2:1)
    testing.expect_value(t,resident.stats.built,u64(8))
    for author in ([2]core.Entity{owner,duplicate}) {
        static,_:=core.get(&w.statics,author)
        testing.expect(t,core.alive(&w.entities,author),"retiring a cached owner does not destroy a new author that reused its chunk handle")
        testing.expect(t,static.mesh=={} && !core.has(&w.chunks,author),"an author keeps its recipe when a previous derived handle aliases it")
        count:=0
        for chunk,row in w.chunks.values {
            if chunk.owner!=author {continue}
            e:=w.chunks.entities[row]
            parent,_:=core.get(&w.parents,e)
            testing.expect(t,!core.has(&w.ids,e) && parent.entity==author)
            if chunk.coord==([3]i32{}) {
                shown,_:=render.mesh_of(&w.statics,&w.generated,e)
                testing.expect_value(t,shown.mesh,slot_at(&resident_source_find(&resident,id,author).chunks,0).mesh)
            }
            count+=1
        }
        testing.expect_value(t,count,author==owner && !keep_original?0:4)
    }
    }
}

@(test)
changing_the_source_retires_only_previous_chunks_before_publishing_the_new_shape :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    ids:=[2]base.Asset_Id{{97,98},{99,100}}
    for samples,index in ([2][3]int{{9,1,9},{5,1,9}}) {
        source:Source
        testing.expect(t,source_make(&source,.Heightfield,samples,1,4))
        source.revision=index==0?1:7
        testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source%d.terrain",root,index),ids[index],&types),asset.Error.None)
        source_destroy(&source)
    }
    for preloaded in ([2]bool{false,true}) {
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=32}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    owner:=core.create(&w.entities)
    core.add(&w.ids,owner,{value=1})
    core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
    core.add(&w.terrains,owner,Terrain{source=ids[0],revision=1,solid=true})
    shared:[2]core.Entity
    if preloaded {
        for &e,index in shared {
            e=core.create(&w.entities)
            core.add(&w.ids,e,{value=base.Entity_Id(index+2)})
            core.add(&w.transforms,e,core.TRANSFORM_IDENTITY)
            core.add(&w.terrains,e,Terrain{source=ids[1],revision=1,solid=true})
        }
    }
    test_world_settle(&w.w)
    terrain_test_update(&w,&resident,&app)
    if !testing.expect(t,len(w.chunks.values)==(preloaded?8:4) && len(resident.owners)==(preloaded?3:1)) {return}
    if preloaded {
        for e in shared {
            marker,_:=core.get(&w.terrains,e)
            testing.expect(t,marker.revision==7,"cold load aligns all owners to the canonical file revision")
        }
    }
    previous:[4]core.Entity
    for &e,i in previous {e=slot_at(&resident.owners[0].nodes,i).entity}
    retired:[4]base.Asset_Id
    bound,_:=core.get(&w.terrains,owner)
    mine:=resident_source_find(&resident,bound.source,owner)
    for chunk,index in test_rows(&mine.chunks)[:mine.quad.first[1]] {retired[index]=chunk.mesh}
    core.edit(&w.terrains,owner).source=ids[1]
    terrain_test_update(&w,&resident,&app)
    for e in previous {testing.expect(t,!core.alive(&w.entities,e),"previous chunks retire before the new source publishes")}
    for id in retired {testing.expect(t,!host.assets_mesh_generated(&assets,id),"the unused source releases its immutable geometry")}
    current:[2]core.Entity
    // Each terrain has its own pieces.
    if !testing.expect(t,len(resident.owners)==(preloaded?3:1) && len(resident.sources)==(preloaded?3:1) && len(w.chunks.values)==(preloaded?6:2)) {return}
    for &value in resident.owners {if value.entity==owner {for &e,i in current {e=slot_at(&value.nodes,i).entity}}}
    marker,_:=core.get(&w.terrains,owner)
    testing.expect(t,marker.revision==7,"binding another source does not retain the previous source revision")
    static,_:=core.get(&w.statics,owner)
    testing.expect(t,static.mesh=={} && !core.has(&w.chunks,owner))
    testing.expect_value(t,len(w.colliders.values),preloaded?6:2)
    for e in current {
        chunk,_:=core.get(&w.chunks,e)
        parent,_:=core.get(&w.parents,e)
        shown,_:=render.mesh_of(&w.statics,&w.generated,e)
        testing.expect(t,core.alive(&w.entities,e) && !core.has(&w.ids,e) && chunk.owner==owner && parent.entity==owner && host.assets_mesh_generated(&assets,shown.mesh))
    }
    built,structure,version,loads,markers_version:=resident.stats.built,assets.structure,w.statics.version,w.data.stats.loads,w.terrains.version
    for _ in 0..<10 {terrain_test_update(&w,&resident,&app)}
    testing.expect_value(t,resident.stats.built,built)
    testing.expect_value(t,assets.structure,structure)
    testing.expect_value(t,w.statics.version,version)
    testing.expect_value(t,w.data.stats.loads,loads)
    testing.expect_value(t,w.terrains.version,markers_version)
    testing.expect(t,len(w.chunks.values)==(preloaded?6:2) && len(w.colliders.values)==(preloaded?6:2),"stable updates keep the replacement source and its colliders")
    for &value in resident.owners {if value.entity==owner {testing.expect(t,slot_at(&value.nodes,0).entity==current[0] && slot_at(&value.nodes,1).entity==current[1])}}
    }
}

@(private)
Terrain_Test_Allocator :: struct {owner:runtime.Allocator,requests:u64}
@(private)
terrain_test_allocator :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
    counter:=(^Terrain_Test_Allocator)(data)
    if mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed {intrinsics.atomic_add(&counter.requests,1)}
    return counter.owner.procedure(counter.owner.data,mode,size,alignment,old_memory,old_size,loc)
}

// A world of terrains.
@(private)
@(test_world)
Terrain_World :: struct {
    using world:Test_World,
    using terrain:Test_Terrain,
    waits:scene.Load_Waits,
}

// With what its application holds for it.
@(private)
Terrain_Test_World :: struct {
    using w:Terrain_World,
    collision_meshes:phys.Collider_Meshes,
    problems:core.Problems,
}

@(private)
terrain_test_world_init :: proc(t:^testing.T,w:^Terrain_Test_World) -> bool {return test_world_init(t,&w.w)}

@(private)
terrain_test_world_free :: proc(w:^Terrain_Test_World) {
    test_world_destroy(&w.w)
    phys.collider_meshes_free(&w.collision_meshes)
}

@(private)
// Puts a source in the memory of the registry of the assets, as the editor
// holds it until its step is written.
terrain_test_write :: proc(t:^testing.T,assets:^host.Assets,path:string,source:^Source,id:base.Asset_Id) {
    bytes,error:=source_bytes(source,id,&assets.types)
    defer delete(bytes)
    testing.expect_value(t,error,asset.Error.None)
    testing.expect_value(t,asset.registry_memory_set(&assets.registry,path,bytes),asset.Error.None)
}

terrain_test_tables :: proc(w:^Terrain_Test_World) -> Chunk_Tables {
    return {core.commands_of(test_world_ref(&w.w)),&w.chunks,core.read(&w.transforms),core.read(&w.parents),core.read(&w.ids),&w.colliders,&w.statics,&w.looks,&w.generated,&w.grounds,&w.collider_fields}
}

// A dig in the world edits the terrain it touches, in the space of its source;
// one that touches none asks nothing.
@(test)
a_dig_finds_the_terrain_it_touches_and_reads_in_its_space :: proc(t:^testing.T) {
    w:Terrain_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    append(&w.data.entries,Data_Source{id={1,0}})
    testing.expect(t,source_make(&w.data.entries[0].source,.Heightfield,{33,1,33},1,32))
    near,far:=core.create(&w.entities),core.create(&w.entities)
    for e,i in ([2]core.Entity{near,far}) {
        core.add(&w.terrains,e,Terrain{source={1,0},solid=true})
        core.add(&w.worlds,e,core.World_Transform{transform={position={f32(i)*500,0,0},rotation=1,scale=2}})
    }
    test_world_settle(&w)
    brush:=Brush{kind=.Raise,center={510,1,6},radius=4,amount=1,rotation=1}
    resolved,scaled,ok:=edit_resolve(Edit_Request{brush=brush},&w.data,core.read(&w.terrains),core.read(&w.worlds))
    testing.expect(t,ok && scaled==.None && resolved.owner==far)
    testing.expect_value(t,resolved.brush.center,[3]f32{5,0.5,3})
    testing.expect_value(t,resolved.brush.radius,f32(2))
    testing.expect_value(t,resolved.brush.amount,f32(0.5))
    brush.center={1000,0,6}
    _,_,ok=edit_resolve(Edit_Request{brush=brush},&w.data,core.read(&w.terrains),core.read(&w.worlds))
    testing.expect(t,!ok,"a dig that touches no terrain asks nothing")
    resolved,_,ok=edit_resolve(Edit_Request{brush=brush,owner=near},&w.data,core.read(&w.terrains),core.read(&w.worlds))
    testing.expect(t,ok && resolved.owner==near,"a dig that names its terrain is not searched for")
}

// A brush of the world takes the scale of its terrain: lengths across x and z,
// the metres it moves the ground along y; a scale it cannot take is an error.
@(test)
a_brush_reads_the_scale_of_its_terrain_across_and_up :: proc(t:^testing.T) {
    nan:=transmute(f32)u32(0x7fc00000)
    Case :: struct {name:string,kind:Source_Kind,scale:[3]f32,brush:Brush,error:Edit_Error,radius,amount,interval:f32}
    raise:=Brush{kind=.Raise,radius=4,amount=1}
    terrace:=Brush{kind=.Terrace,radius=4,amount=1,interval=2,riser=0.5}
    carve:=Brush{kind=.Carve,radius=4,amount=1}
    cases:=[?]Case{
        {"a Heightfield taller than wide",.Heightfield,{2,4,2},raise,.None,2,0.25,0},
        {"the steps of a Terrace go up",.Heightfield,{2,4,-2},terrace,.None,2,1,0.5},
        {"a disc over x and z needs one scale there",.Heightfield,{2,1,3},raise,.Scale,0,0,0},
        {"a shape measures in three dimensions",.Heightfield,{2,4,2},carve,.Scale,0,0,0},
        {"so does any brush of a Volume",.Volume,{2,4,2},raise,.Scale,0,0,0},
        {"a Volume scaled evenly",.Volume,{2,2,2},raise,.None,2,0.5,0},
        {"no scale",.Heightfield,{0,1,0},raise,.Scale,0,0,0},
        {"a scale that is not a number",.Heightfield,{nan,1,nan},raise,.Scale,0,0,0},
    }
    for c in cases {
        place:=mm.Transform{position={3,10,-2},rotation=1,scale=c.scale}
        local,error:=brush_local(c.brush,place,c.kind)
        testing.expectf(t,error==c.error,"%s: %v",c.name,error)
        if c.error!=.None {continue}
        testing.expectf(t,local.radius==c.radius && local.amount==c.amount && local.interval==c.interval,"%s: %v",c.name,local)
        back,_:=brush_world(local,place,c.kind)
        testing.expectf(t,abs(back.radius-c.brush.radius)<1e-5 && abs(back.amount-c.brush.amount)<1e-5,"%s: the world brush comes back",c.name)
    }
    // The weight Paint takes toward is no height, and a box with no turn turns with its terrain.
    turned:=mm.Transform{position={0,10,0},rotation=linalg.quaternion_angle_axis_f32(0.5,{0,1,0}),scale=1}
    paint,_:=brush_local({kind=.Paint,radius=1,amount=1,toward=true,target=0.5},turned,.Heightfield)
    testing.expect_value(t,paint.target,f32(0.5))
    box,_:=brush_local({kind=.Carve,shape=.Box,extent=1,amount=1},turned,.Volume)
    testing.expect(t,abs(real(box.rotation*turned.rotation)-1)<1e-5)
}

terrain_test_update :: proc(w:^Terrain_Test_World,resident:^Terrain_Resident,app:^host.App,time:core.Time={},view:=core.View{},settings:=Terrain_Settings{},locals:=core.Ref(camera.Camera_Views){}) {
    // A tick, and those that take what its jobs built: a rebuilt chunk shows in the tick after it changed,
    // and what no simulation source needs at once comes from jobs over the ticks after.
    // Advance ground turns without moving bodies while reads finish.
    terrain_test_tick(w,resident,app,time,view,settings,locals)
    for k in 0..<8+512 {
        reading:=!grounds_settled(w,resident)
        idle:=!work_busy(&w.data) && !resident.cut
        for &source in resident.sources {
            if len(source.pending)>0 {idle=false}
            cursor:=0
            for chunk,_ in slot_next(&source.chunks,&cursor) {if chunk.resident && !chunk.shown {idle=false}}
        }
        if !reading && (idle || k>=8) {break}
        terrain_test_tick(w,resident,app,{playing=time.playing,tick=time.tick+u64(k)+1},view,settings,locals)
    }
}

// Whether what the terrains collide with is all it will be where nothing
// moves: no job reads the ground of a chunk, the last call wanted no tile of
// a Volume but ahead, and of a Heightfield that holds its samples every chunk that
// collides has them all.
grounds_settled :: proc(w:^Terrain_Test_World,resident:^Terrain_Resident) -> bool {
    for slot in w.data.work {if slot.kind==.Ground && !slot.private {return false}}
    for want in resident.wants {if want.near<3 {return false}}
    for &source in resident.sources {
        entry:=data_find(&w.data,source.id)
        owner:=resident_owner_find(resident,source.owner,source.id)
        if entry==nil || owner==nil || entry.source.kind!=.Heightfield || !source_samples_held(&entry.source) || source.grounds.count!=owner.nodes.count {continue}
        cursor:=0
        for ground,i in slot_next(&source.grounds,&cursor) {
            if i>=owner.quad.first[1] {break}
            if ground.entity!=core.NONE && (!ground.exact || ground.revision!=data_edits(entry,i)) {return false}
        }
    }
    return true
}

// The tiles of Volumes built ahead of the call that takes them.
tiles_ahead :: proc(data:^Terrain_Data) -> (count:int) {
    for slot in data.work {count+=int(slot.kind==.Ground && slot.private && !work_pending(slot))}
    return
}

// The depth of the piece of a terrain a hit is on: 0 a chunk, above that a node; -1 none.
piece_depth :: proc(w:^Terrain_Test_World,hit:phys.Hit) -> int {
    // The node its collider covers (collision.odin).
    if ground,is_ground:=core.get(&w.grounds,hit.entity);is_ground {
        terrain,_:=core.get(&w.terrains,ground.owner)
        entry:=data_find(&w.data,terrain.source)
        if entry==nil {return -1}
        q:=quad_of(&entry.source)
        return quad_depth(&q,int(ground.node))
    }
    piece,is_piece:=core.get(&w.chunks,hit.entity)
    return is_piece?int(piece.depth):-1
}

terrain_test_tick :: proc(w:^Terrain_Test_World,resident:^Terrain_Resident,app:^host.App,time:core.Time={},view:=core.View{},settings:=Terrain_Settings{},locals:=core.Ref(camera.Camera_Views){}) {
    if w.settings=={} {w.settings={bodies=64,shapes=64,contacts=64,joints=1,characters=1,hulls=1,volumes=64,heightfields=64}}
    test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),resident,app,&w.problems,settings,time=time,view=view,locals=locals,meshes=&w.collision_meshes)
    test_world_settle(&w.w)
    terrain_test_physics(w,app,time)
    test_world_settle(&w.w)
}

// The physics that follows terrain_update in a tick.
terrain_test_physics :: proc(w:^Terrain_Test_World,app:^host.App,time:core.Time={}) {
    phys.physics_step(&w.state,core.ref(&w.settings),&w.requests,&w.events,&w.collision_meshes,app,time,
        core.read(&w.rigids),core.read(&w.colliders),core.read(&w.characters),&w.moves,&w.joints,
        core.read(&w.statics),core.read(&w.parents),core.read(&w.names),&w.transforms,&w.bodies,core.read(&w.replicas),&w.character_states,&w.joint_states,{},nil,{},{},nil,nil,&w.problems,{},{},{},{},{},{},{},{},{},{},nil,core.read(&w.collider_fields))
}

@(test)
terrain_first_tick_matches_replay_before_a_source_loads :: proc(t:^testing.T) {
    assets:host.Assets
    assets.registry.revision=7
    app:=host.App{assets=&assets,allocator=context.allocator}
    worlds:[2]Terrain_Test_World
    defer for &w in worlds {terrain_test_world_free(&w)}
    resident:Terrain_Resident
    defer terrain_resident_free(&resident)
    settings:=Terrain_Settings{sources=3,resident_distance=77}
    for &w,i in worlds {
        if !terrain_test_world_init(t,&w) {return}
        before:=resident.pass
        test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),&resident,&app,&w.problems,
            settings,time={playing=true,resimulating=i==1,dt=1.0/60})
        testing.expect(t,w.data.ready && cap(w.data.entries)>=3 && w.data.settings.samples>0)
        testing.expect_value(t,w.data.settings.resident_distance,settings.resident_distance)
        testing.expect_value(t,resident.pass,before+1)
    }
    testing.expect_value(t,worlds[1].data.settings,worlds[0].data.settings)
    testing.expect_value(t,worlds[1].data.registry,worlds[0].data.registry)
}

@(test)
terrain_copy_republishes_identical_chunks_without_losing_contacts_or_changing_resimulation :: proc(t:^testing.T) {
    for kind in ([2]Source_Kind{.Heightfield,.Volume}) {
    root:=base.test_folder(t,"terrain")
    samples:=kind==.Heightfield?[3]int{9,1,9}:[3]int{9,9,9}
    source:Source;testing.expect(t,source_make(&source,kind,samples,1,4));defer source_destroy(&source)
    source.revision=1
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    id:=base.Asset_Id{73,74}
    testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source.terrain",root),id,&types),asset.Error.None)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=32}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    worlds:[2]Terrain_Test_World
    defer for &w in worlds {terrain_test_world_free(&w)}
    for &w in worlds {if !terrain_test_world_init(t,&w) {return}}
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    w:=&worlds[0]
    owner,ball:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
    core.add(&w.terrains,owner,Terrain{source=id,solid=true})
    core.add(&w.transforms,ball,core.Transform{position={-0.25,0.49,-0.25},rotation=1,scale={1,1,1}})
    core.add(&w.rigids,ball,phys.RIGID_BODY_DYNAMIC)
    core.add(&w.colliders,ball,phys.collider_sphere(0.5))
    test_world_settle(&w.w)
    tick:=core.Time{playing=true,dt=1.0/60}
    for _ in 0..<12 {terrain_test_update(w,&resident,&app,tick)}
    body:=phys.body_of({&w.state},ball)
    info :: proc(w:^Terrain_Test_World,body:phys.Body_Handle) -> phys.Body_Info {
        found,_:=phys.body_info({&w.state},body)
        return found
    }
    testing.expect(t,info(w,body).contacts>0)
    cloned:=&worlds[1]
    test_world_copy(&cloned.w,&w.w)
    hash:=phys.state_hash({&cloned.state})
    velocity:=info(cloned,body).linear
    terrain_test_update(cloned,&resident,&app)
    testing.expect_value(t,phys.state_hash({&cloned.state}),hash)
    testing.expect_value(t,info(cloned,body).linear,velocity)
    testing.expect(t,info(cloned,body).contacts>0)
    for _ in 0..<6 {
        terrain_test_update(w,&resident,&app,tick)
        terrain_test_update(cloned,&resident,&app,tick)
        testing.expect_value(t,phys.state_hash({&cloned.state}),phys.state_hash({&w.state}))
        testing.expect_value(t,info(cloned,body).linear,info(w,body).linear)
    }
    }
}

// Play copies the edited World: its resident shows what the resident of the
// edited one built, the same meshes, building none and adding none to the
// assets. A dig in Play builds pieces of its own and leaves the edited World
// as it was; stopping Play lets go of what only it built, and the edited
// World keeps every mesh it shows. The next Play shows them again.
@(test)
play_shows_what_the_edited_world_built_and_its_digs_stay_its_own :: proc(t:^testing.T) {
    for kind in ([2]Source_Kind{.Heightfield,.Volume}) {
    root:=base.test_folder(t,"terrain")
    samples:=kind==.Heightfield?[3]int{17,1,17}:[3]int{17,17,17}
    source:Source;testing.expect(t,source_make(&source,kind,samples,1,4));defer source_destroy(&source)
    source.revision=1
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    id:=base.Asset_Id{75,76}
    testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source.terrain",root),id,&types),asset.Error.None)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=256}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    worlds:[2]Terrain_Test_World
    defer for &w in worlds {terrain_test_world_free(&w)}
    for &w in worlds {if !terrain_test_world_init(t,&w) {return}}
    edit,play:Terrain_Resident
    defer terrain_resident_free(&edit)
    defer terrain_resident_free(&play)
    w:=&worlds[0]
    owner:=core.create(&w.entities)
    core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
    core.add(&w.terrains,owner,Terrain{source=id,solid=true})
    test_world_settle(&w.w)
    // Edit settles: what it shows stays as it is.
    for _ in 0..<4 {
        settled:=edit.stats.built
        terrain_test_update(w,&edit,&app)
        if edit.stats.built==settled {break}
    }
    settled:=edit.stats.built
    terrain_test_update(w,&edit,&app)
    testing.expectf(t,edit.stats.built==settled,"%v: Edit builds again what it showed (%d, then %d)",kind,settled,edit.stats.built)
    if !testing.expect(t,len(edit.sources)==1 && len(w.chunks.values)>0) {return}
    edited:=make([]base.Asset_Id,edit.sources[0].chunks.count);defer delete(edited)
    for chunk,i in test_rows(&edit.sources[0].chunks) {edited[i]=chunk.mesh}
    meshes,built:=assets.stats.generated,edit.stats.built
    at:=kind==.Heightfield?[3]int{8,0,8}:[3]int{8,8,8}
    point:=source_point(&w.data.entries[0].source,at)
    before:=source_value(&w.data.entries[0].source,at) or_else 0
    tick:=core.Time{playing=true,dt=1.0/60}
    played:=&worlds[1]
    for round in 0..<2 {
        test_world_copy(&played.w,&w.w)
        terrain_test_update(played,&play,&app,tick)
        testing.expectf(t,play.stats.built==0,"%v, Play %d: built %d pieces again",kind,round,play.stats.built)
        testing.expect_value(t,assets.stats.generated,meshes)
        testing.expect_value(t,len(played.chunks.values),0)
        visual:Terrain_Visual
        defer terrain_visual_free(&visual)
        for _ in 0..<3 {testing.expect(t,test_visual(&visual,played,&app))}
        if !testing.expect(t,len(play.sources)==1 && play.sources[0].chunks.count==len(edited)) {return}
        for chunk,i in test_rows(&play.sources[0].chunks) {testing.expect(t,chunk.mesh==edited[i],"Play shows the mesh the edited World built")}
        hit,ok:=phys.raycast({&played.state},{point.x+0.25,40,point.z+0.25},{0,-1,0})
        testing.expect(t,ok && piece_depth(played,hit)==(kind==.Volume?1:0),"what the edited World collides with, Play collides with")
        // A dig in Play: pieces of its own, the edited World as it was.
        brush:=kind==.Heightfield?Brush{kind=.Raise,center=point,radius=1,amount=1}:Brush{kind=.Carve,center=point,radius=2,amount=1}
        dig(&played.terrain_requests,brush,owner)
        terrain_test_update(played,&play,&app,tick)
        testing.expect(t,(source_value(&played.data.entries[0].source,at) or_else 0)!=before)
        testing.expect_value(t,source_value(&w.data.entries[0].source,at) or_else 0,before)
        for _ in 0..<3 {testing.expect(t,test_visual(&visual,played,&app))}
        own:=0
        for chunk,i in test_rows(&visual.resident.sources[0].chunks) {if chunk.mesh!=edited[i] {own+=1}}
        testing.expectf(t,own>0 && visual.resident.stats.built>0 && play.stats.built==0,"%v: the dig builds pieces of Play (%d)",kind,own)
        for chunk,i in test_rows(&edit.sources[0].chunks) {
            testing.expect(t,chunk.mesh==edited[i] && (edited[i]=={} || host.assets_mesh_generated(&assets,edited[i])),"the edited World keeps its meshes")
        }
        terrain_test_update(w,&edit,&app)
        testing.expect_value(t,edit.stats.built,built)
        // Stop: what Play alone built goes, what it shared stays.
        terrain_visual_free(&visual)
        terrain_resident_free(&play)
        testing.expect_value(t,assets.stats.generated,meshes)
        for mesh in edited {testing.expect(t,mesh=={} || host.assets_mesh_generated(&assets,mesh))}
        testing.expect(t,edit.shares!=nil && len(edit.shares.holds)==0,"no hold outlives Play")
    }
    testing.expect_value(t,w.problems.count+played.problems.count,0)
    }
}

@(test)
terrain_runtime_publishes_only_dirty_chunks_and_copies_play_and_rollback_with_collision :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    heap:base.Heap;testing.expect(t,base.heap_init(&heap,32*1024*1024));defer base.heap_destroy(&heap)
    allocator:=Terrain_Test_Allocator{owner=base.heap_allocator(&heap)}
    temporary:base.Arena;testing.expect(t,base.arena_init(&temporary,16*1024*1024));defer base.arena_destroy(&temporary)
    context.allocator={terrain_test_allocator,&allocator}
    context.temp_allocator=base.arena_allocator(&temporary)
    path:=fmt.tprintf("%s/source.terrain",root)
    source:Source;testing.expect(t,source_make(&source,.Heightfield,{17,1,17},1,4));defer source_destroy(&source)
    source.revision=1
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    id:=base.Asset_Id{47,48}
    testing.expect_value(t,source_save(&source,path,id,&types),asset.Error.None)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=64}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    worlds:[2]Terrain_Test_World
    defer for &w in worlds {terrain_test_world_free(&w)}
    for &w in worlds {if !terrain_test_world_init(t,&w) {return}}
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    w:=&worlds[0]
    owner:=core.create(&w.entities)
    core.add(&w.transforms,owner,core.Transform{position={10,4,20},rotation=1,scale={1,1,1}})
    core.add(&w.terrains,owner,Terrain{source=id,solid=true})
    test_world_settle(&w.w)
    terrain_test_update(w,&resident,&app)
    if !testing.expectf(t,len(w.data.entries)>0,"source load failed: files %v, problems %v, root %s",assets.registry.files[:],core.problems_list(&w.problems),root) {return}
    marker,_:=core.get(&w.terrains,owner)
    testing.expect_value(t,marker.revision,u32(1))
    testing.expect_value(t,len(w.chunks.values),16)
    testing.expect_value(t,len(w.colliders.values),16)
    // Each streams in once, with its levels: no call waits for what nothing showed.
    testing.expect_value(t,resident.stats.built,u64(16))
    testing.expect_value(t,w.data.stats.loads,u64(1))
    before:[16]base.Asset_Id
    for chunk,i in test_rows(&resident.sources[0].chunks)[:resident.sources[0].quad.first[1]] {before[i]=chunk.mesh}
    dig(&w.terrain_requests,{kind=.Raise,center={-6,0,-6},radius=0.4,amount=1},owner)
    terrain_test_update(w,&resident,&app)
    changed:=0
    for chunk,i in test_rows(&resident.sources[0].chunks)[:resident.sources[0].quad.first[1]] {if chunk.mesh!=before[i] {changed+=1}}
    testing.expect_value(t,changed,1)
    // The edited one, once with its levels: what it collides with is read apart, in the tick of the edit.
    testing.expect_value(t,resident.stats.built,u64(17))
    hit,hit_ok:=phys.raycast({&w.state},{4,20,14},{0,-1,0})
    testing.expect(t,hit_ok && abs(hit.point.y-5)<1e-4)
    disk:Source;defer source_destroy(&disk)
    _,loaded:=source_load(&disk,path,&types);testing.expect(t,loaded)
    testing.expect_value(t,source_value(&disk,{2,0,2}) or_else 0,f32(0))
    calls,temps:=allocator.requests,temporary.requests
    version,structure,built:=w.statics.version,assets.structure,resident.stats.built
    for _ in 0..<10 {terrain_test_update(w,&resident,&app)}
    stable_calls,stable_temps:=allocator.requests,temporary.requests
    testing.expect_value(t,stable_calls,calls);testing.expect_value(t,stable_temps,temps)
    testing.expect_value(t,w.statics.version,version);testing.expect_value(t,assets.structure,structure)
    testing.expect_value(t,resident.stats.built,built);testing.expect_value(t,w.data.stats.loads,u64(1))
    copy_world:=&worlds[1]
    test_world_copy(&copy_world.w,&w.w)
    dig(&copy_world.terrain_requests,{kind=.Raise,center={-6,0,-6},radius=0.4,amount=1},owner)
    terrain_test_update(copy_world,&resident,&app)
    testing.expect_value(t,source_value(&w.data.entries[0].source,{2,0,2}) or_else 0,f32(1))
    hit,hit_ok=phys.raycast({&copy_world.state},{4,20,14},{0,-1,0})
    testing.expect(t,hit_ok && abs(hit.point.y-6)<1e-4)
    test_world_copy(&copy_world.w,&w.w)
    terrain_test_update(copy_world,&resident,&app)
    hit,hit_ok=phys.raycast({&copy_world.state},{4,20,14},{0,-1,0})
    testing.expect(t,hit_ok && abs(hit.point.y-5)<1e-4)
    request_save(&copy_world.terrain_requests,owner)
    terrain_test_update(copy_world,&resident,&app)
    _,loaded=source_load(&disk,path,&types);testing.expect(t,loaded)
    testing.expect_value(t,source_value(&disk,{2,0,2}) or_else 0,f32(1))
    testing.expect_value(t,copy_world.data.stats.saves,u64(1))
    pass:=resident.pass
    dig(&copy_world.terrain_requests,{kind=.Raise,center={-6,0,-6},radius=0.4,amount=1},owner)
    request_save(&copy_world.terrain_requests,owner)
    terrain_test_tick(copy_world,&resident,&app,{playing=true,dt=1.0/60,resimulating=true})
    testing.expect_value(t,source_value(&copy_world.data.entries[0].source,{2,0,2}) or_else 0,f32(2))
    testing.expect_value(t,resident.pass,pass+1)
    testing.expect_value(t,copy_world.data.stats.saves,u64(1))
    testing.expect_value(t,len(copy_world.terrain_requests.saves.items),0)
    testing.expect_value(t,w.problems.count+copy_world.problems.count,0)
    testing.expect_value(t,copy_world.problems.count,0)
    core.remove(&copy_world.terrains,owner);test_world_settle(&copy_world.w)
    terrain_test_update(copy_world,&resident,&app)
    testing.expect_value(t,len(copy_world.chunks.values),0)
    testing.expect_value(t,len(copy_world.data.entries),0)
    testing.expect_value(t,resident.stats.meshes,u32(0))
    testing.expect_value(t,heap.failed,u64(0))
}

@(test)
volume_runtime_keeps_empty_chunk_identity_and_updates_collision_when_material_appears_or_disappears :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    source:Source;testing.expect(t,source_make(&source,.Volume,{17,17,17},1,8));defer source_destroy(&source)
    source.revision=1
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    id:=base.Asset_Id{81,82}
    path:=fmt.tprintf("%s/volume.terrain",root)
    testing.expect_value(t,source_save(&source,path,id,&types),asset.Error.None)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=32}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    owner:=core.create(&w.entities)
    core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
    core.add(&w.terrains,owner,Terrain{source=id,solid=true})
    test_world_settle(&w.w);terrain_test_update(&w,&resident,&app)
    testing.expect_value(t,len(w.chunks.values),8)
    // One tile of its eight chunks.
    testing.expect_value(t,len(w.colliders.values),1)
    // Its eight chunks, and the root over them.
    identities:[9]core.Entity
    for &e,i in identities {e=slot_at(&resident.owners[0].nodes,i).entity}
    dig(&w.terrain_requests,{kind=.Add,center={0,3,0},radius=1.5,amount=1},owner)
    terrain_test_update(&w,&resident,&app)
    hit,ok:=phys.raycast({&w.state},{0,8,0},{0,-1,0})
    testing.expect(t,ok && abs(hit.point.y-4.5)<1e-3)
    testing.expect_value(t,len(w.colliders.values),1)
    for e,i in identities {testing.expect_value(t,slot_at(&resident.owners[0].nodes,i).entity,e)}
    testing.expect_value(t,len(w.digs.items),0)
    dig(&w.terrain_requests,{kind=.Carve,center={0,0,0},radius=30,amount=1},owner)
    terrain_test_update(&w,&resident,&app,{playing=true,dt=1.0/60})
    // What it took is published once: the box of the source and what Add gave it.
    testing.expect_value(t,len(w.digs.items),1)
    if len(w.digs.items)==1 {
        dig:=w.digs.items[0]
        testing.expect(t,dig.owner==owner && dig.source==id && dig.layers[0]==dig.volume)
        testing.expectf(t,abs(dig.volume-14*7*14)<14*7*14*0.1,"the box holds about %v cubic metres, it took %v",14*7*14,dig.volume)
        testing.expectf(t,abs(dig.center.x)<0.2 && abs(dig.center.z)<0.2 && dig.center.y<-2 && dig.center.y>-4,"%v",dig.center)
    }
    _,ok=phys.raycast({&w.state},{0,8,0},{0,-1,0});testing.expect(t,!ok)
    testing.expect_value(t,len(w.chunks.values),0)
    testing.expect_value(t,len(w.colliders.values),0)
    testing.expect_value(t,len(w.statics.values),0)
    testing.expect_value(t,w.problems.count,0)
}

@(test)
terrain_runtime_reads_sources_the_registry_holds_and_follows_them_without_reloading_each_frame :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    source:Source;testing.expect(t,source_make(&source,.Heightfield,{9,1,9},1,4));defer source_destroy(&source)
    source.revision=1
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    id,fresh:=base.Asset_Id{91,92},base.Asset_Id{93,94}
    testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source.terrain",root),id,&types),asset.Error.None)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=32}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    owner,added:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY);
    core.add(&w.terrains,owner,Terrain{source=id,revision=1,solid=true})
    test_world_settle(&w.w);terrain_test_update(&w,&resident,&app)
    testing.expect_value(t,w.data.stats.loads,u64(1))
    middle:=[3]int{4,0,4}
    source_set(&source,middle,3);source.revision=2
    terrain_test_write(t,&assets,"source.terrain",&source,id)
    core.edit(&w.terrains,owner).revision=2
    for _ in 0..<4 {terrain_test_update(&w,&resident,&app)}
    testing.expect_value(t,w.data.stats.loads,u64(2))
    testing.expect_value(t,source_value(&w.data.entries[0].source,middle) or_else 0,f32(3))
    // A source that only the memory of the registry holds, as a new terrain.
    terrain_test_write(t,&assets,"terrain/new.terrain",&source,fresh)
    testing.expect(t,!os.exists(fmt.tprintf("%s/terrain/new.terrain",root)))
    core.add(&w.transforms,added,core.TRANSFORM_IDENTITY);
    core.add(&w.terrains,added,Terrain{source=fresh,solid=true})
    test_world_settle(&w.w)
    for _ in 0..<4 {terrain_test_update(&w,&resident,&app)}
    testing.expect_value(t,w.data.stats.loads,u64(3))
    testing.expect_value(t,len(w.data.entries),2)
    // The registry lets the file go: the disk answers again, and the owners
    // keep the revision of their history.
    {dropped,_:=asset.registry_memory_drop(&assets.registry,"source.terrain");testing.expect(t,dropped)}
    for _ in 0..<4 {terrain_test_update(&w,&resident,&app)}
    testing.expect_value(t,w.data.stats.loads,u64(4))
    entry:=data_find(&w.data,id)
    if !testing.expect(t,entry!=nil) {return}
    testing.expect_value(t,source_value(&entry.source,middle) or_else 0,f32(0))
    testing.expect_value(t,entry.source.revision,u32(1))
    testing.expect_value(t,core.at(&w.terrains,core.row_of(&w.terrains,owner)).revision,u32(2))
    testing.expect_value(t,w.problems.count,0)
}

@(test)
terrains_that_cannot_load_or_be_edited_report_their_entity_and_the_fix :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=8}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    missing:=base.Asset_Id{0xabc,0xdef}
    owner,stranger:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY);
    core.add(&w.terrains,owner,Terrain{source=missing,solid=true})
    test_world_settle(&w.w)
    dig(&w.terrain_requests,{kind=.Raise,center={0,0,0},radius=1,amount=1},stranger)
    dig(&w.terrain_requests,{kind=.Raise,center={0,0,0},radius=1,amount=1},owner)
    for _ in 0..<3 {terrain_test_update(&w,&resident,&app)}
    unread:=core.problem_find(&w.problems,owner,"terrain.source_unread")
    if testing.expect(t,unread!=nil) {
        testing.expect_value(t,unread.count,u64(3))
        text:=core.problem_text(unread)
        testing.expect(t,strings.contains(text,"0000000000000abc0000000000000def"),text)
        testing.expect(t,strings.contains(text,"set Terrain.source to a .terrain of the assets"),text)
    }
    stranger_problem:=core.problem_find(&w.problems,stranger,"terrain.request_owner")
    testing.expect(t,stranger_problem!=nil && strings.contains(core.problem_text(stranger_problem),"has no Terrain"))
    testing.expect(t,core.problem_find(&w.problems,owner,"terrain.not_loaded")!=nil)
    testing.expect_value(t,w.problems.count,3)
}
