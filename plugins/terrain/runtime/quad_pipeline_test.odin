package terrain

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import phys "plugins:physics/runtime"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"

// One call of terrain_update and the physics after it, with the one
// streaming source at viewer when it is given.
@(private="file")
quad_tick :: proc(w:^Terrain_Test_World,resident:^Terrain_Resident,app:^host.App,settings:Terrain_Settings,view:=core.View{}) {
    if w.settings=={} {w.settings={bodies=256,shapes=256,contacts=64,joints=1,characters=1,hulls=1,volumes=256,heightfields=256}}
    test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),resident,app,&w.problems,settings,view=view,meshes=&w.collision_meshes)
    test_world_settle(&w.w)
    terrain_test_physics(w,app)
    test_world_settle(&w.w)
}

@(private="file")
quad_viewer :: proc(w:^Terrain_Test_World,position:[3]f32) {
    if w.streaming.count==1 && w.streaming.items[0].position==position {return}
    w.streaming.items[0]={position,position,0}
    w.streaming.count=1
    w.streaming.revision+=1
}

@(private)
quad_settle :: proc(w:^Terrain_Test_World,resident:^Terrain_Resident,app:^host.App,settings:Terrain_Settings,view:=core.View{},ticks:=192) {
    for _ in 0..<ticks {
        work_wait(&w.data)
        quad_tick(w,resident,app,settings,view)
        idle:=!work_busy(&w.data)
        for &source in resident.sources {if len(source.pending)>0 || len(source.staged)>0 {idle=false}}
        if idle {break}
    }
    quad_tick(w,resident,app,settings,view)
}

// How many chunks of an owner no piece it shows covers, and how many more than one does.
@(private)
quad_coverage :: proc(owner:^Resident_Owner,seen:[]bool=nil) -> (holes,overlaps:int) {
    q:=&owner.quad
    count:=make([]int,q.first[1],context.temp_allocator)
    cursor:=0
    for node,i in slot_next(&owner.nodes,&cursor) {
        if !node.visible {continue}
        a,b:=quad_chunks3(q,i)
        for z in a.z..<b.z {for y in a.y..<b.y {for x in a.x..<b.x {
            count[x+q.counts[0].x*(y+q.tall[0]*z)]+=1
        }}}
    }
    for c,i in count {
        if c==0 {
            if seen==nil || seen[i] {holes+=1}
        } else {
            if seen!=nil {seen[i]=true}
            if c>1 {overlaps+=1}
        }
    }
    return
}

@(private="file")
quad_bump :: proc "contextless" (x,z:int) -> f32 {return f32((x*7+z*3)%5)*0.125}

@(private="file")
quad_source :: proc(t:^testing.T,root:string,samples,cells:int,id:base.Asset_Id,base_height:f32=0,name:="source",kind:=Source_Kind.Heightfield) {
    source:Source;testing.expect(t,source_make(&source,kind,{samples,kind==.Volume?2*cells+1:1,samples},1,cells));defer source_destroy(&source)
    if kind==.Heightfield {for z in 0..<samples {for x in 0..<samples {testing.expect(t,source_set(&source,{x,0,z},base_height+quad_bump(x,z)))}}}
    source.revision=1
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    testing.expect_value(t,source_save(&source,fmt.tprintf("%s/%s.terrain",root,name),id,&types),asset.Error.None)
}

@(private="file")
quad_owner :: proc(w:^Terrain_Test_World,id:base.Asset_Id,position:[3]f32={}) -> core.Entity {
    owner:=core.create(&w.entities)
    place:=core.TRANSFORM_IDENTITY
    place.position=position
    core.add(&w.transforms,owner,place)
    core.add(&w.worlds,owner,core.World_Transform{transform={position=place.position,rotation=place.rotation,scale=place.scale}})
    core.add(&w.terrains,owner,Terrain{source=id,solid=true})
    test_world_settle(&w.w)
    return owner
}

@(test)
terrain_needs_all_body_positions_only_when_it_has_ground_to_choose :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{587,588}
    quad_source(t,root,9,4,id)
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=root,capacity=64})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    commands:=core.commands_of(test_world_ref(&w.w))
    view:=core.VIEW_DEFAULT
    view.size={64,64}
    for i in 0..<2 {
        e:=core.create(&w.entities)
        core.add(&w.worlds,e,core.World_Transform{transform={position={f32(i),1,0},rotation=1,scale=1}})
        core.add(&w.rigids,e,phys.RIGID_BODY_DYNAMIC)
    }
    test_world_settle(&w.w)
    test_step(&w.terrain,commands,&resident,&app,&w.problems,view=view)
    testing.expect_value(t,cap(resident.bodies),0)
    quad_owner(&w,id)
    w.settings={bodies=16,shapes=16,heightfields=16}
    failure:=Failing_Allocator{owner=context.allocator,remaining=-1}
    delete(resident.bodies)
    resident.bodies=make([dynamic][3]f32,0,1,runtime.Allocator{failing_allocator,&failure})
    failure.remaining=0
    test_step(&w.terrain,commands,&resident,&app,&w.problems,view=view)
    testing.expect_value(t,len(resident.bodies),0)
    testing.expect(t,w.problems.count==1 && base.text_equal(w.problems.entries[0].code[:],"terrain.memory"))
    testing.expect_value(t,resident.stats.built,0)
    failure.remaining=-1
    core.problems_clear(&w.problems)
    test_step(&w.terrain,commands,&resident,&app,&w.problems,view=view)
    testing.expect_value(t,len(resident.bodies),2)
    test_world_settle(&w.w)
    testing.expect(t,core.count(&w.grounds)>0,"the next tick restores ground under the bodies")
    for &p in core.problems_list(&w.problems) {testing.expectf(t,false,"%s",core.problem_text(&p))}
}

// A streamed Heightfield shows its far chunks as nodes of its quadtree: the
// terrain covers its region once at every tick as the viewer crosses it.
@(test)
a_streamed_terrain_never_disappears_far_away_and_covers_itself_once_as_the_viewer_crosses :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{321,322}
    quad_source(t,root,257,16,id)
    counter:=Terrain_Test_Allocator{owner=runtime.heap_allocator()}
    context.allocator={terrain_test_allocator,&counter}
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=1024}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    quad_owner(&w,id)
    settings:=Terrain_Settings{resident_distance=40}
    corner:=[3]f32{-110,0,-110}
    quad_viewer(&w,corner)
    quad_settle(&w,&resident,&app,settings)
    o:=&resident.owners[0]
    holes,overlaps:=quad_coverage(o)
    testing.expect(t,holes==0 && overlaps==0,"the terrain covers its region once")
    nodes,chunks:=0,0
    for node,i in test_rows(&o.nodes) {
        if !node.visible {continue}
        if i<o.quad.first[1] {chunks+=1} else {nodes+=1}
    }
    testing.expectf(t,nodes>0 && chunks>0 && chunks<64,"chunks near the viewer, nodes far from it: %d and %d",chunks,nodes)
    testing.expect(t,slot_at(&resident.sources[0].chunks,quad_total(&o.quad)-1).shown,"the root of a streamed source stays built")
    testing.expect_value(t,len(w.statics.values),nodes+chunks)
    s:=&w.data.entries[0].source
    testing.expect(t,grid_dense(&s.field)<len(s.field.pages)*PAGE*PAGE/2,"the pages far from the viewer are not in memory")
    hit,ok:=phys.raycast({&w.state},corner+{0,20,0},{0,-1,0})
    testing.expect(t,ok && abs(hit.point.y)<1)
    hit,ok=phys.raycast({&w.state},{110,20,110},{0,-1,0})
    testing.expect(t,ok && piece_depth(&w,hit)>0,"far ground collides with its node")
    // A frame that changes nothing builds and allocates nothing.
    calls,built:=counter.requests,resident.stats.built
    for _ in 0..<5 {quad_tick(&w,&resident,&app,settings)}
    testing.expect_value(t,counter.requests,calls)
    testing.expect_value(t,resident.stats.built,built)
    // The viewer crosses to the far corner: at every tick the terrain covers itself once.
    for step in 1..=8 {
        at:=corner+[3]f32{1,0,1}*f32(step)*27.5
        quad_viewer(&w,at)
        for _ in 0..<3 {
            quad_tick(&w,&resident,&app,settings)
            holes,overlaps=quad_coverage(&resident.owners[0])
            testing.expectf(t,holes==0 && overlaps==0,"at %v: %d chunks without a piece and %d with more than one",at,holes,overlaps)
        }
    }
    quad_settle(&w,&resident,&app,settings)
    hit,ok=phys.raycast({&w.state},{110,20,110},{0,-1,0})
    testing.expect(t,ok,"the chunks near the viewer collide")
    hit,ok=phys.raycast({&w.state},corner+{0,20,0},{0,-1,0})
    testing.expect(t,ok && piece_depth(&w,hit)>0,"the corner it left collides with its node")
    testing.expect_value(t,w.problems.count,0)
}

// A chunk of a terrain far above 0 is resident near a viewer before it is
// built: its distance takes the heights of its samples.
@(test)
an_elevated_chunk_becomes_resident_near_a_viewer_before_it_is_built :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{323,324}
    quad_source(t,root,129,16,id,800)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=256}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    quad_owner(&w,id)
    quad_viewer(&w,{0,801,0})
    settings:=Terrain_Settings{resident_distance=30}
    quad_tick(&w,&resident,&app,settings)
    for range in w.data.entries[0].source.coarse.ranges {testing.expect(t,range.x>=800 && range.y<=801)}
    quad_settle(&w,&resident,&app,settings)
    hit,ok:=phys.raycast({&w.state},{0,900,0},{0,-1,0})
    testing.expectf(t,ok && abs(hit.point.y-800)<1,"a viewer standing on it has ground: %v",hit.point)
    near:=0
    for node in test_rows(&resident.owners[0].nodes)[:64] {if node.cut {near+=1}}
    testing.expect(t,near>0 && near<64)
}

// Without resident distance, past Terrain_Settings.chunks the far chunks show
// as coarser nodes, nearest first: nothing goes, whatever their index.
@(test)
past_the_chunk_budget_far_chunks_show_as_nodes_by_distance_not_by_index :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{325,326}
    quad_source(t,root,129,16,id)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=256}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    owner:=quad_owner(&w,id)
    view:=core.VIEW_DEFAULT
    // The far corner: the chunks of the highest indices are the nearest.
    view.position,view.size={60,5,60},{64,64}
    settings:=Terrain_Settings{chunks=20}
    quad_settle(&w,&resident,&app,settings,view)
    o:=&resident.owners[0]
    holes,overlaps:=quad_coverage(o)
    testing.expect(t,holes==0 && overlaps==0,"nothing goes")
    visible,chunks:=0,0
    for node,i in test_rows(&o.nodes) {if node.visible {visible+=1;if i<64 {chunks+=1}}}
    testing.expectf(t,visible<=20 && chunks>0,"%d pieces, %d chunks",visible,chunks)
    testing.expect(t,slot_at(&o.nodes,63).visible,"the nearest chunk shows")
    testing.expect(t,!slot_at(&o.nodes,0).visible,"the farthest shows in a node")
    testing.expect_value(t,len(w.statics.values),visible)
    // What collides does not follow what shows: a long ray from the view stops on the chunk of the far corner.
    hit,ok:=phys.raycast({&w.state},view.position,linalg.normalize([3]f32{-57,0,-57}-view.position),400)
    testing.expectf(t,ok && piece_depth(&w,hit)==0 && hit.point.x<-30 && hit.point.y>-0.01 && hit.point.y<0.51,"the ray hits the chunk of the far corner: %v",hit.point)
    testing.expect(t,core.problem_find(&w.problems,owner,"terrain.chunks_full")==nil)
    // The view moves to the other corner: the nodes open there.
    view.position={-60,5,-60}
    quad_settle(&w,&resident,&app,settings,view)
    holes,overlaps=quad_coverage(o)
    testing.expect(t,holes==0 && overlaps==0)
    testing.expect(t,slot_at(&o.nodes,0).visible && !slot_at(&o.nodes,63).visible)
}

// The world of the plan in small: 64 terrains of one source, 8 by 8, streamed
// around a viewer. Each covers itself once; the far ones show their roots;
// the colliders are those of the nearest chunks; a frame that changes
// nothing allocates nothing.
@(test)
sixty_four_terrains_of_one_source_stream_without_holes_caps_or_allocations :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{327,328}
    quad_source(t,root,129,16,id)
    counter:=Terrain_Test_Allocator{owner=runtime.heap_allocator()}
    context.allocator={terrain_test_allocator,&counter}
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=8192}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    testing.expect(t,jobs.system_init(&app.jobs,{threads=3,allocator=runtime.heap_allocator()}))
    defer jobs.system_destroy(&app.jobs)
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    for k in 0..<64 {quad_owner(&w,id,{f32(k%8)*128,0,f32(k/8)*128})}
    settings:=Terrain_Settings{resident_distance=60}
    viewer:=[3]f32{448,0,448}
    quad_viewer(&w,viewer)
    quad_settle(&w,&resident,&app,settings,ticks=512)
    testing.expect_value(t,len(w.data.entries),1)
    testing.expect_value(t,len(resident.owners),64)
    pieces,roots:=0,0
    for &o in resident.owners {
        holes,overlaps:=quad_coverage(&o)
        testing.expectf(t,holes==0 && overlaps==0,"terrain %v: %d chunks without a piece, %d with more",o.entity,holes,overlaps)
        for node in test_rows(&o.nodes) {if node.visible {pieces+=1}}
        if slot_at(&o.nodes,quad_total(&o.quad)-1).visible {roots+=1}
    }
    testing.expectf(t,roots>32,"the far terrains show their roots: %d",roots)
    testing.expectf(t,pieces<64*64/4,"far from the viewer a terrain is a few pieces: %d",pieces)
    testing.expect_value(t,len(w.statics.values),pieces)
    testing.expect(t,len(w.colliders.values)>0 && len(w.colliders.values)<=256)
    hit,ok:=phys.raycast({&w.state},viewer+{0,20,0},{0,-1,0})
    testing.expect(t,ok && abs(hit.point.y)<1,"the viewer stands on ground")
    for &p in core.problems_list(&w.problems) {testing.expectf(t,false,"%s",core.problem_text(&p))}
    calls,built:=counter.requests,resident.stats.built
    for _ in 0..<5 {quad_tick(&w,&resident,&app,settings)}
    testing.expect_value(t,counter.requests,calls)
    testing.expect_value(t,resident.stats.built,built)
    // The viewer walks 300 m: every terrain covers itself once at every tick.
    for step in 1..=10 {
        quad_viewer(&w,viewer+[3]f32{30,0,0}*f32(step))
        quad_tick(&w,&resident,&app,settings)
        for &o in resident.owners {
            holes,overlaps:=quad_coverage(&o)
            testing.expectf(t,holes==0 && overlaps==0,"step %d, terrain %v: %d chunks without a piece, %d with more",step,o.entity,holes,overlaps)
        }
    }
}

// Choosing what a streamed terrain shows walks its tree from the roots and
// goes down only where it is near: a large terrain with its viewer at one
// corner looks at a small part of its nodes, wherever the corner is.
@(test)
choosing_the_pieces_of_a_large_terrain_looks_at_what_is_near_not_at_every_node :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{335,336}
    samples:=1025
    {
        source:Source;testing.expect(t,source_make(&source,.Heightfield,{samples,1,samples},1,4));defer source_destroy(&source)
        for z in 0..<samples {for x in 0..<samples {testing.expect(t,source_set(&source,{x,0,z},2*math.sin(f32(x)*0.013)*math.cos(f32(z)*0.011)))}}
        source.revision=1
        types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
        testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source.terrain",root),id,&types),asset.Error.None)
    }
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=8192}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    quad_owner(&w,id)
    view:=core.VIEW_DEFAULT
    view.size={1440,900}
    nodes:=0
    looked:[2]u32
    settings:=Terrain_Settings{resident_distance=40}
    for corner,k in ([2][3]f32{{-500,20,-500},{480,20,470}}) {
        view.position=corner
        quad_viewer(&w,corner)
        quad_settle(&w,&resident,&app,settings,view)
        // Chosen again once what the corner before showed has gone.
        for _ in 0..<2 {resident.marks+=1;quad_tick(&w,&resident,&app,settings,view)}
        looked[k]=resident.stats.visited
        nodes=resident.owners[0].nodes.count
        holes,overlaps:=quad_coverage(&resident.owners[0])
        testing.expectf(t,holes==0 && overlaps==0,"%d chunks without a piece, %d with more",holes,overlaps)
    }
    testing.expectf(t,int(looked[0])*10<nodes && int(looked[1])*10<nodes,"%v of %d nodes looked at",looked,nodes)
    testing.expect_value(t,w.problems.count,0)
}

// A terrain opening under a view covers the ground around it and a separate
// body with detailed nodes. The chunks arrive from jobs. Every tick covers
// the region once, including when only some branches are ready.
@(test)
a_terrain_opens_around_the_view_and_body_then_shows_its_chunks_as_they_arrive :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{331,332}
    quad_source(t,root,129,16,id)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=256}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    quad_owner(&w,id)
    body:=core.create(&w.entities)
    at:=[3]f32{-50,2,-50}
    placed:=core.TRANSFORM_IDENTITY
    placed.position=at
    core.add(&w.transforms,body,placed)
    core.add(&w.worlds,body,core.World_Transform{transform={position=placed.position,rotation=placed.rotation,scale=placed.scale}})
    core.add(&w.rigids,body,phys.Rigid_Body{type=.Dynamic})
    test_world_settle(&w.w)
    view:=core.VIEW_DEFAULT
    view.position,view.size={40,6,40},{64,64}
    settings:=Terrain_Settings{}
    quad_tick(&w,&resident,&app,settings,view)
    o:=&resident.owners[0]
    holes,overlaps:=quad_coverage(o)
    testing.expectf(t,holes==0 && overlaps==0,"the first tick covers the region once: %d chunks without a piece, %d with more",holes,overlaps)
    opening:=[2]int{quad_index(&o.quad,1,{0,0}),quad_index(&o.quad,1,{3,3})}
    for i in opening {
        testing.expect(t,slot_at(&o.nodes,i).visible && slot_at(&resident.sources[0].chunks,i).built.tiles!=0)
    }
    hit,ok:=phys.raycast({&w.state},at+{0,20,0},{0,-1,0})
    testing.expect(t,ok && piece_depth(&w,hit)>=0 && abs(hit.point.y)<1,"the body has ground in the first tick")
    first:=resident.stats.built
    testing.expectf(t,first<16,"the rest comes from jobs: %d pieces built in the first tick",first)
    // No tick waits for what only shows: what collides is read or built apart, in its own turn.
    for slot in w.data.work {
        testing.expectf(t,slot.kind==.None || !slot.urgent,"a %v job the next call would wait for",slot.kind)
    }
    for _ in 0..<32 {
        quad_tick(&w,&resident,&app,settings,view)
        holes,overlaps=quad_coverage(&resident.owners[0])
        testing.expectf(t,holes==0 && overlaps==0,"every tick covers the region once: %d and %d",holes,overlaps)
    }
    testing.expect(t,resident.stats.built>first+16,"the pieces the view wants arrived")
    for i in opening {testing.expect(t,!slot_at(&resident.owners[0].nodes,i).visible,"the chunks replaced the opening cut")}
    testing.expect_value(t,w.problems.count,0)
}

// The ground between coarse samples, at a tile boundary and at a corner of four pieces.
// The editor keeps the triangles given to the renderer for picking.
@(test)
the_first_visible_heightfield_matches_the_ground_near_each_view :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{711,712}
    s:Source;defer source_destroy(&s)
    if !testing.expect(t,source_make(&s,.Heightfield,{513,1,513},0.5,64)) {return}
    for z in 0..<513 {for x in 0..<513 {
        h:=quad_bump(x,z)
        if abs(x-260)<=3 && abs(z-260)<=3 {h=4}
        source_set(&s,{x,0,z},h)
    }}
    testing.expect(t,source_edit(&s,{kind=.Hole,center={1.25,0,0.25},radius=0.2,amount=1}).changed)
    s.revision=1
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    testing.expect_value(t,source_save(&s,fmt.tprintf("%s/source.terrain",root),id,&types),asset.Error.None)
    for threads,run in ([3]int{0,3,3}) {
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=512}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        if threads>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=threads,allocator=runtime.heap_allocator()}))}
        defer if threads>0 {jobs.system_destroy(&app.jobs)}
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        defer work_wait(&w.data)
        entity:=quad_owner(&w,id)
        core.edit(&w.terrains,entity).solid=false
        view:=core.VIEW_DEFAULT
        view.position,view.size={2,5,2},{1280,720}
        other:=[3]f32{-96,1,-96}
        w.simulation.items[0],w.simulation.count={other,other,0},1
        body:=core.create(&w.entities)
        core.add(&w.rigids,body,phys.Rigid_Body{type=.Dynamic})
        core.add(&w.worlds,body,core.World_Transform{transform={position={96,2,-96},rotation=1,scale=1}})
        settings:Terrain_Settings
        if run==2 {
            settings.resident_distance=25
            for point,j in ([3][3]f32{view.position,other,{96,2,-96}}) {
                w.streaming.items[j]={point,point,0}
            }
            w.streaming.count,w.streaming.revision=3,1
        }
        test_world_settle(&w.w)
        test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),&resident,&app,&w.problems,settings,{playing=false},view=view)
        test_world_settle(&w.w)
        holes,overlaps:=quad_coverage(&resident.owners[0])
        testing.expect(t,holes==0 && overlaps==0)
        testing.expect(t,resident.stats.built<64)
        if run==2 {testing.expect(t,source_paged(&w.data.entries[0].source))}
        for p in ([?][2]int{{260,260},{255,256},{256,255},{256,256},{258,256},{63,64},{64,63},{64,64},{448,64}}) {
            cell:=[2]f32{f32(p.x)+0.375,f32(p.y)+0.25}*s.cell+source_origin(&s).xz
            actual,hits:=visible_height(&s,&resident,&assets,cell)
            expected:=source_height(&s,cell.x,cell.y)
            if source_hole(&s,p.x,p.y) {testing.expect_value(t,hits,0);continue}
            testing.expectf(t,hits==1 && abs(actual-expected)<1e-4,"%d workers at %v: %d hits, %.4f instead of %.4f",threads,cell,hits,actual,expected)
        }

        first:=resident.stats.fixed.urgent
        for position in ([?][3]f32{{2.03,5,2},{-2,4,1},{-40,2,-60},{94,2,-100},{2,5,2}}) {
            view.position=position
            if run==2 {
                w.streaming.items[0]={position,position,0}
                w.streaming.revision+=1
            }
            app.stats.frames+=1
            test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),&resident,&app,&w.problems,settings,{playing=false},view=view)
            test_world_settle(&w.w)
            holes,overlaps=quad_coverage(&resident.owners[0])
            testing.expect(t,holes==0 && overlaps==0)
            testing.expect_value(t,resident.stats.fixed.urgent,first)
            actual,hits:=visible_height(&s,&resident,&assets,{2.1875,2.125})
            testing.expectf(t,hits==1 && abs(actual-4)<1e-4,"the plateau changed at %v",view.position)
        }
        testing.expect_value(t,w.problems.count,0)
    }
}

@(private="file")
visible_height :: proc(s:^Source,resident:^Terrain_Resident,assets:^host.Assets,p:[2]f32) -> (height:f32,hits:int) {
    source:=&resident.sources[0]
    for chunk,i in test_rows(&source.chunks) {
        if !chunk.visible || chunk.mesh=={} {continue}
        mesh:=host.assets_mesh(assets,chunk.mesh).collision
        origin:=chunk_origin(s,quad_place(s,&source.quad,i))
        for j:=0;j<len(mesh.indices);j+=3 {
            tri:=mm.Triangle{mesh.positions[mesh.indices[j]],mesh.positions[mesh.indices[j+1]],mesh.positions[mesh.indices[j+2]]}
            distance,_,hit:=mm.ray_triangle({[3]f32{p.x,10,p.y}-origin,{0,-1,0}},tri)
            if hit {hits+=1;height=10-distance}
        }
    }
    return
}

// The editor can still be building a stroke when Play copies its World.
@(test)
play_opens_on_the_edited_ground_even_if_the_editor_still_shows_its_old_mesh :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{713,714}
    quad_source(t,root,513,64,id)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=512}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    worlds:[2]Terrain_Test_World
    defer for &w in worlds {terrain_test_world_free(&w)}
    for &w in worlds {if !terrain_test_world_init(t,&w) {return}}
    edit,play:Terrain_Resident
    defer terrain_resident_free(&edit)
    defer terrain_resident_free(&play)
    w,game:=&worlds[0],&worlds[1]
    entity:=quad_owner(w,id)
    core.edit(&w.terrains,entity).solid=false
    test_world_settle(&w.w)
    view:=core.VIEW_DEFAULT
    view.position,view.size={10,7,9},{1280,720}
    test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),&edit,&app,&w.problems,{},{playing=false},view=view)
    test_world_settle(&w.w)
    entry:=data_find(&w.data,id)
    change:=data_edit(&w.data,entry,{kind=.Flatten,center={2,0,2},radius=3,target=4,amount=1,falloff=.Constant})
    testing.expect(t,change.changed)
    test_world_copy(&game.w,&w.w)
    i:=quad_index(&entry.quad,1,{2,2})
    old:=slot_at(&edit.sources[0].chunks,i).mesh
    testing.expect(t,old!={})
    test_step(&game.terrain,core.commands_of(test_world_ref(&game.w)),&play,&app,&game.problems,{},{playing=true,dt=1.0/60},view=view)
    test_world_settle(&game.w)
    visual:Terrain_Visual;defer terrain_visual_free(&visual)
    if !testing.expect(t,test_visual(&visual,game,&app,view=view)) {return}
    shown:=slot_at(&visual.resident.sources[0].chunks,i)^
    testing.expect(t,shown.visible && shown.built.tiles!=0 && shown.mesh!=old)
    testing.expect_value(t,shown.revision,data_version(data_find(&visual.data,id),i))
    testing.expect_value(t,slot_at(&edit.sources[0].chunks,i).mesh,old)
    testing.expect_value(t,game.problems.count,0)
}

// The same ticks with visual jobs ready immediately or still pending at the spawn.
// No workers run here: holding their completion counters controls exactly what work_due sees.
@(test)
heightfield_visual_completion_does_not_choose_the_next_body :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{731,732}
    quad_source(t,root,129,16,id)
    view:=core.VIEW_DEFAULT
    view.position,view.size={40,6,40},{1280,720}
    Sample :: struct {body,ground:core.Entity,place:core.Transform,point:[3]f32,contacts:int}
    reference:[24]Sample
    built:u64
    for delayed in ([2]bool{false,true}) {
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=512}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        quad_owner(&w,id)
        visual:Terrain_Visual;defer terrain_visual_free(&visual)
        body:=core.NONE
        for tick in 0..<len(reference) {
            if delayed && tick<=6 {
                for slot in visual.data.work {
                    if slot.kind==.Build && !slot.urgent {slot.counter.pending=1}
                }
            }
            terrain_test_tick(&w,&resident,&app,{playing=true,dt=1.0/60,tick=u64(tick)},view)
            if !testing.expect(t,test_visual(&visual,&w,&app,view=view)) {return}
            for slot in visual.data.work {slot.counter.pending=0}
            if tick==5 {
                if delayed {testing.expect(t,visual.resident.stats.built<built)} else {built=visual.resident.stats.built}
                body=core.create(&w.entities)
                core.add(&w.transforms,body,core.Transform{position={0,0.49,0},rotation=1,scale=1})
                core.add(&w.rigids,body,phys.RIGID_BODY_DYNAMIC)
                core.add(&w.colliders,body,phys.collider_sphere(0.5))
                test_world_settle(&w.w)
            }
            if tick<=5 {continue}
            hit,ok:=phys.raycast({&w.state},{4,10,4},{0,-1,0})
            testing.expect(t,ok && core.has(&w.grounds,hit.entity))
            placed,_:=core.get(&w.transforms,body)
            info,_:=phys.body_info({&w.state},phys.body_of({&w.state},body))
            sample:=Sample{body,hit.entity,placed,hit.point,int(info.contacts)}
            if !delayed {reference[tick]=sample;continue}
            testing.expect_value(t,sample,reference[tick])
        }
        testing.expect_value(t,w.problems.count,0)
    }
}

// A camera jump can close a branch before its coarser mesh has ever
// shown. Different views and delayed jobs must keep covering the terrain
// and leave the same handles for the simulation.
@(test)
streaming_bounds_draw_slots_and_preserves_spawn_handles_while_branches_close :: proc(t:^testing.T) {
    check_draw_slots(t,.Heightfield,16)
    for cells in ([2]int{8,16}) {check_draw_slots(t,.Volume,cells)}
}

@(private="file")
check_draw_slots :: proc(t:^testing.T,kind:Source_Kind,cells:int) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{733,734}
    if kind==.Heightfield {
        quad_source(t,root,257,cells,id)
    } else {
        source:Source
        if !testing.expect(t,source_make(&source,.Volume,{129,2*cells+1,129},1,cells)) {return}
        defer source_destroy(&source)
        source.revision=1
        types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
        testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source.terrain",root),id,&types),asset.Error.None)
    }
    reference:[40]core.Entity
    after:core.Entity
    for run in 0..<3 {
        // The second with its jobs held; the third from another camera, which stays over a corner.
        delayed:=run==1
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=1024}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        visual:Terrain_Visual;defer terrain_visual_free(&visual)
        terrain:=quad_owner(&w,id)
        if kind==.Volume {core.edit(&w.terrains,terrain).solid=false}
        settings:=Terrain_Settings{resident_distance=30,chunks=32}
        view:=core.VIEW_DEFAULT
        view.size={1280,720}
        // Remote roots of a paged Volume arrive in jobs. Require coverage
        // at the eye from the first call and everywhere once first shown.
        seen:[512]bool
        required:[]bool
        if kind==.Volume {required=seen[:2*(128/cells)*(128/cells)]}
        for tick in 0..<len(reference) {
            route:=[4][3]f32{{-110,3,-110},{110,3,110},{-110,3,110},{-110,3,-110}}
            view.position=run==2?{110,40,-110}:route[tick/10]
            view.cut=run!=2 && tick%10==0
            if kind==.Volume {view.position*=0.5;view.position.y=1.5}
            quad_viewer(&w,view.position)
            if delayed {
                for slot in visual.data.work {
                    if slot.kind!=.Build || slot.urgent {continue}
                    q:=&visual.resident.owners[0].quad
                    if slot.index<q.first[1] {continue}
                    if kind==.Volume {
                        low,high:=node_box(&w.data.entries[0].source,q,nil,slot.index)
                        if view.position.x>=low.x-16 && view.position.x<=high.x+16 &&
                           view.position.z>=low.z-16 && view.position.z<=high.z+16 {continue}
                    }
                    slot.counter.pending=1
                }
            }
            terrain_test_tick(&w,&resident,&app,{playing=true,dt=1.0/60,tick=u64(tick)},view,settings)
            if !testing.expect(t,test_visual(&visual,&w,&app,settings,view)) {return}
            for slot in visual.data.work {slot.counter.pending=0}
            if kind==.Volume {
                x,z:=int(64+view.position.x)/cells,int(64+view.position.z)/cells
                for y in 0..<2 {seen[quad_index3(&visual.resident.owners[0].quad,0,{x,y,z})]=true}
            }
            holes,overlaps:=quad_coverage(&visual.resident.owners[0],required)
            testing.expectf(t,holes==0 && overlaps==0,"%v run %d tick %d: %d holes %d overlaps, built %d, drawn %d",kind,run,tick,holes,overlaps,visual.resident.stats.built,core.count(&w.chunks))
            owner:=&visual.resident.owners[0]
            testing.expect(t,core.count(&w.chunks)==0 && core.count(&w.generated)==0)
            shown:=0
            for node in test_rows(&owner.nodes) {if node.visible {shown+=1}}
            testing.expectf(t,shown>0 && shown<=2*int(settings.chunks),"%d visible, %d budgeted",shown,settings.chunks)
            spawn:=core.create(&w.entities)
            if run==0 {reference[tick]=spawn;continue}
            testing.expectf(t,spawn==reference[tick],"run %d, tick %d: %v instead of %v",run,tick,spawn,reference[tick])
        }
        if kind==.Volume {
            for _ in 0..<128 {test_visual(&visual,&w,&app,settings,view)}
            holes,overlaps:=quad_coverage(&visual.resident.owners[0])
            testing.expect(t,holes==0 && overlaps==0)
        }
        testing.expect_value(t,w.problems.count,0)
        core.disable(&w.terrains,terrain)
        test_world_settle(&w.w)
        terrain_test_tick(&w,&resident,&app,{playing=true,dt=1.0/60},view,settings)
        test_visual(&visual,&w,&app,settings,view)
        testing.expect_value(t,len(visual.resident.owners),0)
        testing.expect_value(t,len(w.chunks.values),0)
        spawn:=core.create(&w.entities)
        if run>0 {testing.expect_value(t,spawn,after)} else {after=spawn}
    }
}

// A game waits for the terrain of its first view and of one that jumps, and
// for nothing as the player moves: a terrain that arrives then takes jobs of
// the frame, the coarsest first, covers itself once within a few calls and
// is refined behind what covers it.
@(test)
a_view_waits_for_its_terrain_only_when_it_opens_or_jumps :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    ids:=[Source_Kind]base.Asset_Id{.Heightfield={741,1},.Volume={741,2}}
    for id,kind in ids {quad_source(t,root,65,16,id,name=fmt.tprintf("%v",kind),kind=kind)}
    cases:=[?]struct{kind:Source_Kind,resident:f32,threads:int}{
        {.Heightfield,0,3},{.Heightfield,30,3},{.Heightfield,30,0},{.Volume,0,3},{.Volume,30,3},{.Volume,0,0},
    }
    for c in cases {
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=1024}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        if c.threads>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=c.threads,allocator=runtime.heap_allocator()}))}
        defer if c.threads>0 {jobs.system_destroy(&app.jobs)}
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        visual:Terrain_Visual;defer terrain_visual_free(&visual)
        w.settings={bodies=256,shapes=1024,volumes=1024,heightfields=1024}
        settings:=Terrain_Settings{resident_distance=c.resident}
        view:=core.VIEW_DEFAULT
        view.size={1280,720}
        stats:=&visual.resident.stats.visual
        Step :: enum {Open,Move,Jump}
        for step in Step {
            // Another terrain, beside those before.
            place:=[3]f32{f32(step)*200,0,0}
            core.edit(&w.terrains,quad_owner(&w,ids[c.kind],place)).solid=false
            test_world_settle(&w.w)
            view.position=place+{-20,3,-20}
            view.cut=step==.Jump
            ahead:=view.position+{40,0,0}
            w.streaming.items[0],w.streaming.count={view.position,ahead,0},1
            w.streaming.revision+=1
            terrain_test_tick(&w,&resident,&app,{playing=true,dt=1.0/60},view,settings)
            before:=stats^
            if !testing.expect(t,test_visual(&visual,&w,&app,settings,view)) {return}
            owner:=&visual.resident.owners[int(step)]
            source:=resident_source_find(&visual.resident,owner.source,owner.entity)
            at:=chunk_index(&visual.data.entries[0].source,{0,0,0})
            if step!=.Move {
                testing.expectf(t,stats.urgent>before.urgent && slot_at(&owner.nodes,at).covered,"%v %v: the call shows what the view stands on",c,step)
                view.cut=false
                for _ in 0..<256 {
                    work_wait(&visual.data)
                    test_visual(&visual,&w,&app,settings,view)
                    if !work_busy(&visual.data) && visual.resident.stats.pending=={} {break}
                }
                continue
            }
            testing.expect(t,visual.resident.stats.built==0 || !slot_at(&owner.nodes,at).visible,"it arrives in the calls after")
            for chunk,i in test_rows(&source.chunks)[:owner.quad.first[1]] {testing.expectf(t,!chunk.urgent,"%v: chunk %d before what covers it",c,i)}
            if c.kind==.Heightfield {
                // The ground it moves to is asked for with the one it is on.
                for x in 0..<2 {testing.expectf(t,slot_at(&source.chunks,quad_index(&owner.quad,1,{x,0})).wanted.tiles!=0,"%v: detail around node %d",c,x)}
            }
            covered:=0
            for call in 1..=256 {
                work_wait(&visual.data)
                test_visual(&visual,&w,&app,settings,view)
                holes,overlaps:=quad_coverage(owner)
                testing.expectf(t,overlaps==0 && (covered==0 || holes==0),"%v, call %d: %d chunks without a piece, %d with more",c,call,holes,overlaps)
                if holes==0 && covered==0 {
                    covered=call
                    if c.kind==.Volume {testing.expect(t,slot_at(&owner.nodes,quad_total(&owner.quad)-1).visible,"the coarsest covers first")}
                }
                // What covers is not in a hurry as the view moves over it.
                if covered>0 {
                    for chunk in test_rows(&source.chunks) {testing.expect(t,!chunk.urgent || !chunk.shown)}
                    if call<covered+8 {view.position.x+=2;w.streaming.items[0].position=view.position;w.streaming.revision+=1}
                    else if !work_busy(&visual.data) && visual.resident.stats.pending=={} {break}
                }
            }
            testing.expectf(t,covered>0 && covered<=16,"%v: covered in %d calls",c,covered)
            testing.expect(t,slot_at(&owner.nodes,at).visible,"its chunks replace what covered them")
            testing.expect_value(t,[4]u64{stats.waited,stats.urgent,stats.rounds,stats.pages},[4]u64{before.waited,before.urgent,before.rounds,before.pages})
        }
        for &p in core.problems_list(&w.problems) {testing.expectf(t,false,"%s",core.problem_text(&p))}
    }
}

// A change of a source waits for the jobs that read that one, and lets go of
// what they made where it changed. The others go on where they were, also as
// the table of the sources closes over one that goes.
@(test)
a_source_that_changes_or_goes_leaves_the_jobs_of_the_others_alone :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    ids:=[2]base.Asset_Id{{743,1},{743,2}}
    for id,i in ids {quad_source(t,root,513,64,id,name=fmt.tprintf("s%d",i))}
    for goes in ([2]bool{false,true}) {
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=1024}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        testing.expect(t,jobs.system_init(&app.jobs,{threads=1,allocator=runtime.heap_allocator()}))
        defer jobs.system_destroy(&app.jobs)
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        visual:Terrain_Visual;defer terrain_visual_free(&visual)
        w.settings={bodies=256,shapes=1024,volumes=1024,heightfields=1024}
        // What is near each: enough to have both read, and to see them end.
        settings:=Terrain_Settings{resident_distance=60}
        for x,i in ([2]f32{-300,300}) {w.streaming.items[i]={{x,3,0},{x,3,0},0}}
        w.streaming.count,w.streaming.revision=2,1
        view:=core.VIEW_DEFAULT
        view.position,view.size={0,30,0},{1280,720}
        owners:[2]core.Entity
        for id,i in ids {owners[i]=quad_owner(&w,id,{f32(i)*600-300,0,0});core.edit(&w.terrains,owners[i]).solid=false}
        test_world_settle(&w.w)
        terrain_test_tick(&w,&resident,&app,{playing=true,dt=1.0/60},view,settings)
        // What the first view does not wait for stays in its jobs from here on.
        gate:Work_Gate
        work_gate_close(&gate,&app.jobs)
        defer work_gate_open(&gate)
        testing.expect(t,test_visual(&visual,&w,&app,settings,view))
        reading :: proc(data:^Terrain_Data,id:base.Asset_Id) -> (slots:bit_set[0..<WORK_SLOTS_MAX+GROUND_SLOTS]) {
            for slot,i in data.work {if slot.id==id && slot.reads && work_pending(slot) {slots+={i}}}
            return
        }
        // Both have jobs that read them.
        for k in 0..<64 {
            if reading(&visual.data,ids[0])!={} && reading(&visual.data,ids[1])!={} {break}
            for slot in visual.data.work {if slot.kind==.Page {work_await(&visual.data,&app.jobs,&slot.counter)}}
            view.position.x=k%2==0?-300:300
            test_visual(&visual,&w,&app,settings,view)
        }
        kept:=reading(&visual.data,ids[1])
        if !testing.expect(t,reading(&visual.data,ids[0])!={} && kept!={}) {return}
        Job :: struct {kind:Work_Kind,grid:Grid_Kind,index:int,timing:Work_Timing}
        before:[WORK_SLOTS_MAX+GROUND_SLOTS]Job
        for slot,i in visual.data.work {before[i]={slot.kind,slot.grid,slot.index,slot.timing}}
        waited,wait_ns:=visual.resident.stats.visual.waited,visual.resident.stats.visual.wait_ns
        if goes {
            core.destroy(&w.entities,owners[0])
            test_world_settle(&w.w)
            terrain_test_tick(&w,&resident,&app,{playing=true,dt=1.0/60},view,settings)
            testing.expect_value(t,len(w.data.entries),1)
        } else {
            testing.expect(t,data_edit(&w.data,data_find(&w.data,ids[0]),{kind=.Raise,center={0,0,0},radius=4,amount=3}).changed)
        }
        testing.expect(t,test_visual(&visual,&w,&app,settings,view))
        testing.expect_value(t,len(visual.data.entries),goes?1:2)
        // A wait may run jobs of the others too: what they made is taken.
        other:=&data_find(&visual.data,ids[1]).source
        for i in kept {
            was,slot:=before[i],visual.data.work[i]
            taken:=was.kind==.Page && (was.grid==.Field?!grid_absent(&other.field,was.index):!grid_absent(&other.weights,was.index))
            testing.expectf(t,taken || slot.kind==was.kind && slot.timing.asked==was.timing.asked,"the %v %d of the other source goes on",was.kind,was.index)
        }
        testing.expect(t,visual.resident.stats.visual.waited>waited && visual.resident.stats.visual.wait_ns>wait_ns,"the wait for those of the one that changed counts")
        stale:=visual.resident.stats.stale
        work_gate_open(&gate)
        for _ in 0..<1024 {
            work_wait(&visual.data)
            test_visual(&visual,&w,&app,settings,view)
            if !work_busy(&visual.data) && visual.resident.stats.pending=={} {break}
        }
        for &owner in visual.resident.owners {
            holes,overlaps:=quad_coverage(&owner)
            testing.expect(t,holes==0 && overlaps==0)
            source:=resident_source_find(&visual.resident,owner.source,owner.entity)
            for chunk in test_rows(&source.chunks) {testing.expect(t,!chunk.resident || chunk.shown && chunk.built==chunk.wanted)}
        }
        // One build at most read the source that changed: background builds share the workers.
        testing.expect(t,visual.resident.stats.stale<=stale+(goes?0:1))
        testing.expect_value(t,w.problems.count,0)
    }
}
