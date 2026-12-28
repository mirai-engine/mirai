package terrain

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:std/base"
import mm "mirai:std/math"
import phys "plugins:physics/runtime"

@(private)
@(test_world)
Ground_World :: struct {
    using world:Test_World,
    using terrain:Test_Terrain,
}

// A call of terrain_update as its readers see it: what it pushed in it, and
// the ground they open from the world.
@(private)
ground_step :: proc(w:^Ground_World,resident:^Terrain_Resident,focus:=Terrain_Focus{}) -> core.Ground_Query {
    clear(&w.ground_queries.changed.items);clear(&w.ground_queries.unloaded.items)
    ground_update(&w.terrain_ground,resident,&w.data,core.read(&w.terrains),core.read(&w.worlds),focus,&w.ground_queries)
    test_world_info(w).ground_query_open=ground_query_open
    return core.ground_query(core.world_read(test_world_ref(w)),core.ref(&w.ground_queries))
}

@(private="file")
ground_entry :: proc(w:^Ground_World,id:base.Asset_Id,s:Source,at:[3]f32) -> core.Entity {
    entry:=Data_Source{id=id,source=s,change=1}
    data_chunks_allocate(&entry,context.allocator)
    append(&w.data.entries,entry)
    e:=core.create(&w.entities)
    core.add(&w.terrains,e,Terrain{source=id,solid=true})
    core.add(&w.worlds,e,core.World_Transform{transform={position=at,rotation=1,scale={1,1,1}}})
    test_world_settle(w)
    return e
}

// The probe as foliage and any other reader ask it, against a Heightfield
// of 64 m at the origin and a Volume read by pages at x 500, with only the
// blocks around (-8, 0, -8) of its space in memory, as far from every viewer.
@(test)
the_ground_answers_each_line_as_its_terrain_has_it :: proc(t:^testing.T) {
    w:Ground_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    resident:Terrain_Resident
    defer terrain_resident_free(&resident)
    // Without terrains no line has ground.
    q:=ground_step(&w,&resident)
    _,found:=core.ground_along(q,{0,10,0},{0,-1,0})
    testing.expect_value(t,found,core.Ground_Found.None)
    hill:Source
    if !testing.expect(t,source_make(&hill,.Heightfield,{65,1,65},1,16)) {return}
    testing.expect(t,source_edit(&hill,{kind=.Raise,center={-16,0,-16},radius=4,amount=2}).changed)
    testing.expect(t,source_edit(&hill,{kind=.Hole,center={16.5,0,-16.5},radius=0.6}).changed)
    whole,paged:Source
    if !testing.expect(t,source_make(&whole,.Volume,{97,97,97},1,16)) {return}
    defer source_destroy(&whole)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    path:=fmt.tprintf("%s/ground.terrain",base.test_folder(t,"terrain"))
    testing.expect_value(t,source_save(&whole,path,{5,5},&types),asset.Error.None)
    front:asset.Asset
    if !testing.expect_value(t,asset.asset_load_front(&front,path),asset.Error.None) {return}
    _,read:=source_read(&paged,&front,&types,pages=path)
    asset.asset_close(&front)
    if !testing.expect(t,read && source_region_read(&paged,{36,44,36},{44,52,44})) {return}
    land:=ground_entry(&w,{3,3},hill,{})
    ground_entry(&w,{5,5},paged,{500,0,0})
    q=ground_step(&w,&resident)
    s:=&w.data.entries[0].source
    coarse,_,_,_:=source_coarse_at(s,-20,-16)
    testing.expect(t,abs(coarse-source_height(s,-20,-16))>1e-2,"the coarse grid is not the samples there")
    testing.expect_value(t,q.spacing,f32(1))
    Case :: struct {origin:[3]f32,found:core.Ground_Found,height:f32,why:string}
    cases:=[]Case{
        {{-16,50,-16},.Ground,source_height(s,-16,-16),"the samples of the Heightfield"},
        {{16.5,50,-16.5},.Empty,0,"a hole"},
        {{200,50,0},.None,0,"off every terrain"},
        {{492,90,-8},.Ground,0,"the top of the Volume where its blocks are in memory"},
        {{530,90,30},.Unloaded,0,"where they are not"},
        {{math.nan_f32(),50,0},.None,0,"a line that is not a number"},
    }
    for c in cases {
        hit,found:=core.ground_along(q,c.origin,{0,-1,0})
        testing.expectf(t,found==c.found,"%s: %v",c.why,found)
        if found!=.Ground {continue}
        testing.expectf(t,abs(hit.point.y-c.height)<0.6 && abs(hit.point.x-c.origin.x)+abs(hit.point.z-c.origin.z)<1e-3,"%s: %v, not %v",c.why,hit.point,c.height)
        testing.expect(t,hit.weights=={255,0,0,0} && hit.layers[0]==LAYER_DEFAULT.material && hit.normal.y>0.9)
    }
    _,found=core.ground_along(q,{0,10,0},{0,0,0})
    testing.expect_value(t,found,core.Ground_Found.None)
    changed:=&w.ground_queries.changed.items
    // A call where nothing changed announces nothing.
    q=ground_step(&w,&resident)
    testing.expect_value(t,len(changed),0)
    // A stroke held over (12, 12) leaves its region without surface until it ends, announced both times.
    held:=Terrain_Focus{source={3,3},center={12,0,12},radius=2,stroke=true,low={10,10},high={14,14}}
    q=ground_step(&w,&resident,held)
    _,found=core.ground_along(q,{12,50,12},{0,-1,0})
    testing.expect(t,found==.Empty && len(changed)==1)
    q=ground_step(&w,&resident)
    _,found=core.ground_along(q,{12,50,12},{0,-1,0})
    testing.expect(t,found==.Ground && len(changed)==1)
    // An edit announces the columns over the samples it changed, not over its chunk (from 16 to
    // 32 m), and a terrain that moves all it covered and covers.
    data_mark(&w.data.entries[0],source_edit(s,{kind=.Raise,center={20,0,20},radius=3,amount=1.5}))
    q=ground_step(&w,&resident)
    testing.expect(t,len(changed)==1 && mm.aabb_contains(changed[0],{{20,-1e3,20},{20,1e3,20}}) && !mm.aabb_contains(changed[0],{{30,0,30},{30,0,30}}))
    hit,_:=core.ground_along(q,{20,50,20},{0,-1,0})
    testing.expect(t,hit.point.y>1)
    core.edit(&w.worlds,land).transform.position={0,0,100}
    test_world_settle(&w)
    q=ground_step(&w,&resident)
    testing.expect_value(t,len(changed),2)
    // Another epoch of the data starts the resident anew (terrain_update): every terrain is announced.
    w.data.epoch+=1
    terrain_resident_free(&resident)
    q=ground_step(&w,&resident)
    testing.expect_value(t,len(changed),2)
    q=ground_step(&w,&resident)
    testing.expect_value(t,len(changed),0)
}

// A block of lines answers what each line asked alone does, to the bit: over
// terrains one on another, their holes, their edges and a Volume, straight
// down, leaning and level, whatever lines share the block, without taking
// memory. Alone, a line passes the test of the block as itself.
@(test)
a_block_of_lines_answers_as_each_of_them_alone :: proc(t:^testing.T) {
    w:Ground_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    resident:Terrain_Resident
    defer terrain_resident_free(&resident)
    if !ground_lands(t,&w,4) {return}
    q:=ground_step(&w,&resident)
    LINES :: 64
    seen:[core.Ground_Found]int
    over:=0 // lines over more than one terrain
    track:mem.Tracking_Allocator
    mem.tracking_allocator_init(&track,context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    for down in ([4][3]f32{{0,-1,0},{0.1,-1,0.05},{0.6,-0.5,-0.4},{1,0,0}}) {
        for block in 0..<48 {
            origins:[LINES][3]f32
            hits:[LINES]core.Ground_Hit
            found:[LINES]core.Ground_Found
            // Rows of a tile, and every fourth block lines far apart.
            for &p,k in origins {
                spread:=block%4==3?f32(29):f32(1.37)
                p={f32(block%8)*31-120+f32(k%16)*spread,f32(block%3)*2-1,f32(block/8)*37-110+f32(k/16)*spread}
            }
            origins[7].x=math.nan_f32()
            origins[9].z=math.inf_f32(1)
            {
                context.allocator=mem.tracking_allocator(&track)
                q.probe(q.user,origins[:],down,hits[:],found[:])
            }
            for origin,k in origins {
                hit,state:=core.ground_along(q,origin,down)
                same:=state==found[k] && transmute([6]u32)[2][3]f32{hit.point,hit.normal}==transmute([6]u32)[2][3]f32{hits[k].point,hits[k].normal} && hit.weights==hits[k].weights && hit.layers==hits[k].layers
                testing.expectf(t,same,"%v along %v: %v %v, alone %v %v",origin,down,found[k],hits[k],state,hit)
                seen[state]+=1
                // The highest of the terrains read one by one.
                best:core.Ground_Hit
                covers:=0
                up:=-linalg.normalize0(down)
                for &view in w.terrain_ground.views {
                    if k==7 || k==9 {break}
                    d:=linalg.normalize0((view.to_local*[4]f32{-up.x,-up.y,-up.z,0}).xyz)
                    alone,there:=view_probe(&w.terrain_ground,&view,mm.mat4_point(view.to_local,origin),d)
                    if there!=.Ground {continue}
                    if covers==0 || linalg.dot(alone.point,up)>linalg.dot(best.point,up) {best=alone}
                    covers+=1
                }
                over+=int(covers>1)
                testing.expect(t,(covers>0)==(state==.Ground) && best==hit)
            }
        }
    }
    testing.expect(t,seen[.None]>0 && seen[.Ground]>0 && seen[.Empty]>0 && over>0,fmt.tprint(seen,over))
    testing.expect_value(t,track.total_allocation_count,0)
}

// Six layers of one terrain, each with a material of its own and painted over a place of its
// own: the probe at each place names its layer first, wherever the layer is in the palette.
@(test)
the_ground_names_each_of_six_layers_painted_in_six_corners :: proc(t:^testing.T) {
    w:Ground_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    resident:Terrain_Resident
    defer terrain_resident_free(&resident)
    land:Source
    if !testing.expect(t,source_make(&land,.Heightfield,{65,1,65},1,16)) {return}
    corners:=[6][3]f32{{-24,0,-24},{24,0,-24},{-24,0,24},{24,0,24},{0,0,-24},{0,0,24}}
    for _,i in corners {
        layer:=LAYER_DEFAULT
        layer.material=base.Asset_Id{100,u64(i)}
        testing.expect(t,source_layer_set(&land,i,layer))
    }
    for corner,i in corners {
        for _ in 0..<8 {
            change:=source_edit(&land,{kind=.Paint,center=corner,radius=4,amount=1,layer=u32(i)})
            testing.expect(t,change.error==.None && change.displaced=={},fmt.tprint(i,change.error,change.displaced))
        }
    }
    ground_entry(&w,{3,3},land,{})
    q:=ground_step(&w,&resident)
    for corner,i in corners {
        hit,found:=core.ground_along(q,corner+{0,50,0},{0,-1,0})
        if !testing.expectf(t,found==.Ground,"layer %d: %v",i,found) {continue}
        testing.expectf(t,hit.layers[0]==base.Asset_Id{100,u64(i)} && hit.weights[0]>=250,"layer %d: %v of %v",i,hit.weights,hit.layers)
    }
    // Between two places both layers are there, and no other.
    between,found:=core.ground_along(q,{24,50,-24+3.5},{0,-1,0})
    testing.expect(t,found==.Ground && between.layers[0][0]==100 && between.layers[1][0]==100 && between.layers[0][1]+between.layers[1][1]==1 && between.weights[1]>0 && between.weights[2]==0,fmt.tprint(between))
}

// A Heightfield of 256 m read by pages, in chunks of 32 m: a page that
// comes announces the columns over its samples, not over the chunks whose
// build reads it (their halo is half a chunk), and the next call nothing.
@(test)
a_page_that_comes_announces_only_the_ground_over_it :: proc(t:^testing.T) {
    w:Ground_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    resident:Terrain_Resident
    defer terrain_resident_free(&resident)
    hill,paged:Source
    if !testing.expect(t,source_make(&hill,.Heightfield,{257,1,257},1,32)) {return}
    testing.expect(t,source_edit(&hill,{kind=.Raise,center={-32,0,-32},radius=30,amount=4}).changed)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    path:=fmt.tprintf("%s/paged.terrain",base.test_folder(t,"terrain"))
    testing.expect_value(t,source_save(&hill,path,{7,7},&types),asset.Error.None)
    source_destroy(&hill)
    front:asset.Asset
    if !testing.expect_value(t,asset.asset_load_front(&front,path),asset.Error.None) {return}
    _,read:=source_read(&paged,&front,&types,pages=path,coarse=true)
    asset.asset_close(&front)
    if !testing.expect(t,read) {return}
    ground_entry(&w,{7,7},paged,{})
    q:=ground_step(&w,&resident)
    changed:=&w.ground_queries.changed.items
    testing.expect_value(t,len(changed),1)
    entry:=&w.data.entries[0]
    // The page of the samples 64 to 127 along x and z, from -64 to -1 m.
    if !testing.expect(t,source_region_read(&entry.source,{64,0,64},{127,0,127},entry)) {return}
    q=ground_step(&w,&resident)
    if !testing.expect_value(t,len(changed),1) {return}
    box:=changed[0]
    testing.expect(t,mm.aabb_contains(box,{{-64,-1e3,-64},{-1,1e3,-1}}),"the columns over the page")
    testing.expectf(t,box.min.x> -70 && box.min.z> -70 && box.max.x<5 && box.max.z<5,"not the chunks that read it: %v",box)
    hit,found:=core.ground_along(q,{-32,50,-32},{0,-1,0})
    testing.expect(t,found==.Ground && abs(hit.point.y-source_height(&entry.source,-32,-32))<1e-3)
    q=ground_step(&w,&resident)
    testing.expect_value(t,len(changed),0)
}

// A heightfield of 4 by 4 chunks of 16 m: the first row has its colliders
// but for one chunk, the second shows one chunk empty, the rest is not loaded.
@(test)
the_chunks_of_a_terrain_without_collider_are_unloaded_ground :: proc(t:^testing.T) {
    w:Ground_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    hill:Source
    testing.expect(t,source_make(&hill,.Heightfield,{65,1,65},1,16))
    quad:=quad_of(&hill)
    e:=ground_entry(&w,{3,3},hill,{})
    resident:Terrain_Resident
    defer terrain_resident_free(&resident)
    append(&resident.sources,Resident_Source{id={3,3},owner=e,quad=quad})
    append(&resident.owners,Resident_Owner{entity=e,source={3,3},quad=quad,solid=true})
    source:=&resident.sources[0]
    testing.expect(t,slots_init(&source.chunks,16,context.allocator) && slots_hold(&source.chunks,0))
    testing.expect(t,slots_init(&source.grounds,16,context.allocator) && slots_hold(&source.grounds,0))
    shown,grounds:=source.chunks.blocks[0],source.grounds.blocks[0]
    // What collides is apart from what shows: an entity of its own for each chunk that does.
    for x in 0..<4 {
        if x==2 {continue}
        grounds[x].entity=core.create(&w.entities)
        core.add(&w.colliders,grounds[x].entity,phys.Collider{kind=.Heightfield})
        shown[x].shown=true
    }
    grounds[5].empty=true
    test_world_settle(&w)
    q:=ground_step(&w,&resident)
    // Row 0: chunk 2. Row 1: chunk 4, and 6 to 7. Rows 2 and 3: one run each.
    testing.expect_value(t,len(q.unloaded),5)
    unloaded:=&w.ground_queries.unloaded.items
    testing.expect_value(t,len(unloaded),1)
    for box in q.unloaded {
        testing.expect(t,box.min.y<=-1e3 && box.max.y>=1e3)
        // The loaded chunks, from -32 to -16 m and -16 to 0 m along x on the first row, are left out.
        testing.expect(t,!(box.max.z<=-16 && box.min.x< -16+1e-3 && box.max.x> -32+1e-3 && box.max.x<= -16+1e-3))
    }
    // The first call after a restore rebinds the views. The same gaps in
    // collision must not announce a second unload to physics.
    previous:Terrain_Ground
    defer terrain_ground_free(&previous)
    if !testing.expect(t,terrain_ground_copy(&previous,&w.terrain_ground)) {return}
    previous,w.terrain_ground=w.terrain_ground,previous
    w.data.epoch+=1
    q=ground_step(&w,&resident)
    testing.expect(t,len(q.unloaded)==5 && len(unloaded)==0 && len(w.ground_queries.changed.items)==0)
    // A call where nothing of the terrains changed looks at no chunk, also while another entity
    // with a collider moves: one that turns shown waits for its mark.
    shown[9].shown=true
    other:=core.create(&w.entities)
    core.add(&w.worlds,other,core.World_Transform{transform={rotation=1,scale={1,1,1}}})
    core.add(&w.colliders,other,phys.Collider{kind=.Box})
    test_world_settle(&w)
    q=ground_step(&w,&resident)
    testing.expect(t,len(q.unloaded)==5 && len(unloaded)==0)
    resident.marks+=1
    q=ground_step(&w,&resident)
    testing.expect(t,len(q.unloaded)==5 && len(unloaded)==0,"an empty drawing cannot certify collision")
    // Returning to the live world after a check reconstructs its resident
    // with a new counter. Its first change can repeat the old reader's mark.
    resident.marks=0
    coverage_restore(&w.terrain_ground,&resident)
    grounds[9].empty=true
    resident.marks+=1
    q=ground_step(&w,&resident)
    testing.expect(t,len(q.unloaded)==6 && len(unloaded)==1 && mm.aabb_contains(unloaded[0],{{-16,0,0},{0,0,16}}))
    // Chunk 2 loads: one box fewer.
    grounds[2].entity=core.create(&w.entities)
    core.add(&w.colliders,grounds[2].entity,phys.Collider{kind=.Heightfield})
    resident.marks+=1
    test_world_settle(&w)
    q=ground_step(&w,&resident)
    testing.expect(t,len(q.unloaded)==5 && len(unloaded)==1)
}

@(private)
@(test_world)
Dust_World :: struct {
    using world:Test_World,
    dusts:core.Table(Terrain_Dust),
    digs:Terrain_Digs,
    births:core.Births,
}

@(test)
a_dig_raises_the_dust_of_the_material_of_each_layer_it_took_wherever_the_layer_is :: proc(t:^testing.T) {
    w:Dust_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    dusty,bare:=core.create(&w.entities),core.create(&w.entities)
    soil,gravel,ore:=base.Asset_Id{1,0},base.Asset_Id{2,0},base.Asset_Id{3,0}
    dust:=TERRAIN_DUST_DEFAULT
    dust.materials[1]={material=gravel,color={1,0,0,1}}
    base.text_set(dust.materials[1].channel[:],"gravel")
    dust.materials[2]={material=ore}
    core.add(&w.dusts,dusty,dust)
    test_world_settle(&w)
    // The same dig with its layers in another order: each material keeps its dust.
    core.push(&w.digs.queue,Terrain_Dig{owner=dusty,center={1,2,3},volume=1,layers={0=0.5,1=0.25,3=0.25},materials={0=soil,1=gravel,3=ore}})
    core.push(&w.digs.queue,Terrain_Dig{owner=dusty,center={1,2,3},volume=1,layers={0=0.25,1=0.25,2=0.5},materials={0=ore,1=gravel,2=soil}})
    core.push(&w.digs.queue,Terrain_Dig{owner=bare,volume=1,layers={0=1},materials={0=soil}})
    terrain_dust(core.ref(&w.digs),core.read(&w.dusts),&w.births)
    births:=w.births.items[:]
    if !testing.expect_value(t,len(births),4) {return}
    for dig in 0..<2 {
        soil_birth,gravel_birth:core.Birth
        for birth in births[2*dig:][:2] {
            if birth.channel==core.birth_channel(CHANNEL_DUST) {soil_birth=birth}
            if birth.channel==core.birth_channel("gravel") {gravel_birth=birth}
        }
        testing.expect(t,soil_birth.count==20 && soil_birth.position==[3]f32{1,2,3},"a material no entry names takes the entry without one")
        testing.expect(t,gravel_birth.count==10 && gravel_birth.color==[4]f32{1,0,0,1},"a layer takes the entry of its material")
    }
}
