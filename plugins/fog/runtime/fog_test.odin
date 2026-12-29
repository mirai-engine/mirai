package fog

import "core:math/linalg"
import "core:testing"
import "mirai:core"
import scene "mirai:engine/scene"
import render "mirai:engine/render"
import volume "mirai:engine/volume"
import "mirai:host"
import mm "mirai:std/math"

@(private)
@(test_world)
Fog_World :: struct {
    using world:Test_World,
    fogs:core.Table(Fog_Volume),
    places:core.Table(volume.Volume),
    worlds:core.Table(core.World_Transform),
    hidden:core.Table(render.Hidden),
    parents:core.Table(core.Parent),
    sections:core.Table(scene.Scene_Reference),
    splines:core.Table(volume.Spline),
}

@(test)
only_continuous_fog_around_the_eye_occludes :: proc(t:^testing.T) {
    state:=Fog_Gpu{}
    defer fog_gpu_free(&state)
    pose:=mm.Transform{position={80,-5,0},rotation=1,scale=1}
    place:=volume.box({100,100,100})
    fog:=Fog_Volume{density=1,zone={blend=4}}
    volume_gpu(&state,fog,place,pose,nil)
    v:=fog_visibility(pose.position,&state)
    testing.expect_value(t,v,render.Media_Visibility{loss=1,reach=98,opaque=32,faint=4.61})
    state.volumes[0].gpu.start.x=3
    testing.expect_value(t,fog_visibility(pose.position,&state),render.Media_Visibility{loss=0.25,reach=98})
    state.volumes[0].gpu.start.x=0
    testing.expect_value(t,fog_visibility({155,-5,0},&state).opaque,f32(0))
    state.volumes[0].gpu.params.x=1
    mist:=fog_visibility(pose.position,&state)
    testing.expect(t,mist.opaque==0 && mist.faint==0,"wisps can be clear")
    testing.expect_value(t,mist.loss,v.loss)
    state.volumes[0].gpu.params.x=0
    volume_gpu(&state,{},volume.box({5,5,5}),{position={100,-5,0},rotation=1,scale=1},nil)
    gap:=fog_visibility(pose.position,&state)
    testing.expect_value(t,gap.reach,f32(15))
    testing.expect_value(t,gap.opaque,f32(0))
    testing.expect_value(t,gap.faint,f32(4.61))
    testing.expect_value(t,fog_visibility({100,-5,0},&state),render.Media_Visibility{})
    resize(&state.volumes,1)
    testing.expect(t,medium_gpu(&state,{box={position=pose.position,rotation=1,scale=100},
        density=8,glass=true,shade={0.9,0.5,0.25}}))
    testing.expect_value(t,fog_visibility(pose.position,&state),
                         render.Media_Visibility{loss=1.25,reach=88.4,opaque=32,faint=4.61})
    testing.expect(t,medium_gpu(&state,{box=pose,dry=true}))
    testing.expect_value(t,fog_visibility(pose.position,&state),render.Media_Visibility{})
}

@(test)
fog_fields_keep_their_grid_and_only_replace_the_march_where_applied :: proc(t:^testing.T) {
    pass:render.Pass
    view:type_of(pass.pass^)
    pass.pass,pass.stage=&view,.Mask
    buffer:=render.Buffer_Desc{"fields",16+2*2*2*2*3*16}
    field:=render.Media_Field{id=4,cells={2,2,2},layers=3,phase={1,0,1},offset=16,parity=4,
        corner={1,-2,3},cell_size=0.5,density=2,albedo={0.25,0.5,1},anisotropy=-0.35,emission={4,0,1}}
    v:=field_gpu(field)
    testing.expect_value(t,v.medium,[4]f32{0.5,1,2,2})
    testing.expect_value(t,v.params.y,field.anisotropy)
    testing.expect_value(t,v.glow.rgb,field.emission)
    testing.expect_value(t,v.cells[0],[4]i32{2,2,2,3})
    testing.expect_value(t,v.cells[1],[4]i32{1,0,1,4})
    testing.expect_value(t,v.cells[2].x,i32(16))
    testing.expect_value(t,v.within[0],[4]f32{1,-2,3,0.5})
    short:=buffer
    short.size-=4
    testing.expect(t,!render.pass_media_field(&pass,short,field),"both copies must fit")
    bad:=field
    bad.cells=max(u32)
    testing.expect(t,!render.pass_media_field(&pass,buffer,bad),"a cell count must not wrap")
    bad=field
    bad.phase.y=bad.cells.y
    testing.expect(t,!render.pass_media_field(&pass,buffer,bad),"phase outside the grid")
    testing.expect(t,render.pass_media_field(&pass,buffer,field))
    testing.expect(t,!render.pass_media_field(&pass,buffer,field),"duplicate")
    field.id+=1
    testing.expect(t,render.pass_media_field(&pass,buffer,field))
    pass.stage,pass.glass=.Blend,.Behind
    _,absent:=render.pass_media_fields(&pass)
    testing.expect_value(t,len(absent),0)
    pass.stage=.Lit
    testing.expect(t,!render.pass_media_fields_applied(&pass,1),"only a writer can take fields")
    pass.uses={{resource=.Media,access=.Write}}
    testing.expect(t,!render.pass_media_fields_applied(&pass,3))
    testing.expect(t,render.pass_media_fields_applied(&pass,1))
    pass.stage=.Blend
    _,behind:=render.pass_media_fields(&pass)
    testing.expect_value(t,len(behind),1)
    if len(behind)>0 {testing.expect_value(t,behind[0].id,u32(4))}
    pass.glass=.Front
    _,pending:=render.pass_media_fields(&pass)
    testing.expect_value(t,len(pending),0)
    pass.stage=.Lit
    testing.expect(t,!render.pass_media_fields_applied(&pass,2),"only what was integrated behind glass")
    testing.expect(t,render.pass_media_fields_applied(&pass,1))
    pass.stage=.Blend
    _,front:=render.pass_media_fields(&pass)
    testing.expect_value(t,len(front),1)
    other:type_of(view)
    pass.pass=&other
    _,empty:=render.pass_media_fields(&pass)
    testing.expect_value(t,len(empty),0)
}

// The shaders get the volumes relative to the origin the renderer draws from:
// the base of a volume and its box move by it, and what it is made of does not.
@(test)
fog_volumes_go_to_the_shaders_relative_to_the_origin :: proc(t:^testing.T) {
    state:Fog_Gpu
    defer fog_gpu_free(&state)
    pose:=mm.Transform{position={-18000.5,250,9000},rotation=1,scale=1}
    append(&state.volumes,Placed{gpu={volume=volume.gpu_volume(volume.box({10,5,10}),pose,{}),medium={0.1,0.1,0.1,0.1},params={0,0.5,0.2,245},start={0,1,1,0}}})
    origin:=[3]f32{-17408,0,9216}
    params:Gpu_Params
    got:=volumes_relative(&state,{0},origin,&params)[0]
    testing.expect_value(t,got.params,[4]f32{0,0.5,0.2,245})
    testing.expect_value(t,got.medium,state.volumes[0].gpu.medium)
    testing.expect_value(t,got.volume,volume.gpu_volume_relative(state.volumes[0].gpu.volume,origin))
    testing.expect(t,params.grid.w==1 && params.dims==0 && params.dry=={} && params.glass=={})
    far:=volumes_relative(&state,{0},{0,1024,0},&params)[0]
    testing.expect_value(t,far.params.w,f32(245-1024))
}

// The base of a fog, where it has its density, is the bottom of its box, a
// sphere or an outline, and that of a plane its entity.
@(test)
the_base_of_a_fog_is_the_bottom_of_its_volume :: proc(t:^testing.T) {
    pose:=mm.Transform{position={4,20,-3},rotation=1,scale={1,2,1}}
    cases:=[]struct{place:volume.Volume,expected:f32}{
        {volume.box({10,5,10}),10},
        {volume.sphere(3),14},
        {volume.capsule(3,4),9},
        {volume.cylinder(3,4),12},
        {volume.plane(),20},
    }
    for c in cases {
        state:Fog_Gpu
        defer fog_gpu_free(&state)
        volume_gpu(&state,FOG_VOLUME_DEFAULT,c.place,pose,nil)
        base:=state.volumes[0].gpu.params.w
        testing.expectf(t,base==c.expected,"%v: %v, not %v",c.place.shape,base,c.expected)
    }
}

// Where a fog begins from the eye goes to the shaders in metres, none below
// the eye, and with it what the sun and the light around are times in it: by
// default it begins at the eye and leaves both as they are. A view whose
// volumes all leave them asks nothing more of its far slices.
@(test)
a_fog_gives_the_shaders_where_it_begins_and_how_it_dims_the_light :: proc(t:^testing.T) {
    pose:=mm.Transform{rotation=1,scale=1}
    cases:=[]struct{start,sun,around:f32,expected:[4]f32,dims:u32}{
        {0,1,1,{0,1,1,0},0},
        {15.7,1,1,{15.7,1,1,0},0},
        {-3,1,1,{0,1,1,0},0},
        {0,0,0,{0,0,0,0},1},
        {0,1,0.25,{0,1,0.25,0},1},
        {2,-1,100,{2,0,100,0},1},
        {0,9,-1,{0,4,0,0},1},
    }
    for c in cases {
        state:Fog_Gpu
        defer fog_gpu_free(&state)
        fog:=FOG_VOLUME_DEFAULT
        fog.start_distance,fog.sun_scale,fog.ambient_scale=c.start,c.sun,c.around
        volume_gpu(&state,fog,volume.box({10,5,10}),pose,nil)
        params:Gpu_Params
        got:=volumes_relative(&state,{0},{},&params)[0].start
        testing.expectf(t,got==c.expected && params.dims==c.dims,"%v: %v, dims %d",c,got,params.dims)
    }
    // The start of a medium with glass is that of its surface: only as far as it is clear to the eye of the view.
    for c in ([]struct{glass:bool,start,clear,expected:f32}{{true,6,6,6},{true,6,0,0},{true,0,6,0},{true,-1,6,0},{false,6,0,6}}) {
        state:Fog_Gpu
        defer fog_gpu_free(&state)
        medium_gpu(&state,{box=pose,density=1,glass=c.glass,start_distance=c.start})
        params:Gpu_Params
        got:=volumes_relative(&state,{0},{},&params,c.clear)[0].start.x
        testing.expectf(t,got==c.expected,"%v: %v",c,got)
    }
    default:=FOG_VOLUME_DEFAULT
    testing.expect(t,default.start_distance==0 && default.sun_scale==1 && default.ambient_scale==1)
}

// A medium another plugin adds is a box whose sides are the scale of its
// transform, added to what is there; a dry one holds nothing and takes out
// what carves.
@(test)
fog_media_are_boxes_that_add_to_the_volumes :: proc(t:^testing.T) {
    state:Fog_Gpu
    defer fog_gpu_free(&state)
    box:=mm.Transform{position={3,-2,1},rotation=1,scale={4,2,6}}
    testing.expect(t,medium_gpu(&state,{box=box,density=0.5,color={1,1,1},carved=true,sun_only=true,glass=true,shade={0.25,0.25,0.25}}))
    testing.expect(t,medium_gpu(&state,{box=box,priority=1,dry=true}))
    testing.expect(t,!medium_gpu(&state,{box={rotation=1,scale={1,0,1}},density=1}))
    testing.expect_value(t,len(state.volumes),2)
    water,dry:=state.volumes[0].gpu,state.volumes[1].gpu
    testing.expect_value(t,water.volume.shape.xyz,[3]f32{2,1,3})
    testing.expect_value(t,water.volume.kind,[4]u32{1,1,0,0})
    testing.expect_value(t,water.params.w,f32(-3))
    testing.expect_value(t,water.carve,[4]f32{0,f32(CARVE_CARVED|CARVE_SUN_ONLY|CARVE_GLASS),0.25,0})
    testing.expect_value(t,water.shade,[4]f32{0.25,0.25,0.25,0})
    testing.expect_value(t,dry.medium,[4]f32{})
    testing.expect_value(t,dry.carve,[4]f32{1,f32(CARVE_DRY),0,0})
    // Without glass a shade takes nothing.
    testing.expect(t,medium_gpu(&state,{box=box,density=0.2,shade={0.3,0.3,0.3}}))
    testing.expect_value(t,state.volumes[2].gpu.shade,[4]f32{})
    testing.expect_value(t,state.volumes[2].gpu.carve.z,f32(0))
    params:Gpu_Params
    volumes_relative(&state,{0,1,2},{},&params)
    testing.expect(t,params.dry==Volume_Set{0b010,0} && params.glass==Volume_Set{0b001,0} && params.dims==0)
}

// A round room of another plugin fills what its shape does of its box, in
// metres, and its air starts where the water that came back into it ends.
@(test)
a_round_medium_fills_its_box_by_its_shape :: proc(t:^testing.T) {
    hull:=mm.Transform{position={0,-20,0},rotation=mm.quat_axis_angle({0,0,1},mm.PI/2),scale={6,30,6}}
    Case :: struct {name:string,medium:Medium,kind:volume.Volume_Shape,shape:[3]f32,base:f32}
    for c in ([]Case{
        {"a sphere",{box={position={0,-20,0},rotation=1,scale=8},shape=.Capsule,dry=true},.Capsule,{4,4,4},-24},
        {"a hull on its side",{box=hull,shape=.Capsule,dry=true},.Capsule,{3,15,3},-23},
        {"a silo",{box={position={0,-20,0},rotation=1,scale={6,30,6}},shape=.Cylinder,dry=true},.Cylinder,{3,15,3},-35},
        {"a hull half flooded",{box=hull,shape=.Capsule,dry=true,air_floor=-20},.Capsule,{3,15,3},-20},
        {"a box",{box={position={0,-20,0},rotation=1,scale={6,30,6}},dry=true},.Box,{3,15,3},-35},
    }) {
        state:Fog_Gpu
        defer fog_gpu_free(&state)
        if !testing.expect(t,medium_gpu(&state,c.medium),c.name) {continue}
        v:=state.volumes[0].gpu
        testing.expectf(t,v.volume.kind.x==u32(c.kind) && linalg.length(v.volume.shape.xyz-c.shape)<1e-4,"%s: kind %d of %v",c.name,v.volume.kind.x,v.volume.shape)
        testing.expectf(t,abs(v.params.w-c.base)<1e-4,"%s: its air from %v, not %v",c.name,v.params.w,c.base)
    }
    state:Fog_Gpu
    testing.expect(t,!medium_gpu(&state,{box=hull,shape=.Plane}) && len(state.volumes)==0,"a plane fills no box")
}

// A view takes the volumes its frustum meets, the media of the plugins
// first, then the highest priorities and of equal ones the nearest, in the
// order they apply; past the 64 it has room for, the rest are left out.
@(test)
a_view_takes_the_volumes_it_sees_by_priority_and_distance :: proc(t:^testing.T) {
    looking :: proc(yaw:f32) -> mm.Frustum {
        forward:=mm.quat_rotate(mm.quat_axis_angle({0,1,0},yaw),[3]f32{0,0,-1})
        frustum:=mm.frustum_from_matrix(mm.perspective(mm.PI/2,1,0.1,1000)*linalg.matrix4_look_at_f32({},forward,{0,1,0}))
        frustum.planes[.Far]={}
        return frustum
    }
    // Biomes along -z, 10 m apart, i of them i steps away; behind the eye as many more.
    BIOMES :: 80
    state:Fog_Gpu
    defer fog_gpu_free(&state)
    put :: proc(state:^Fog_Gpu,z:f32,priority:i32=0) {
        fog:=FOG_VOLUME_DEFAULT
        fog.zone.priority=priority
        volume_gpu(state,fog,volume.sphere(4),{position={0,0,z},rotation=1,scale=1},nil)
    }
    for i in 0..<BIOMES {put(&state,-10*f32(i+1))}
    for i in 0..<BIOMES {put(&state,10*f32(i+1))}
    slots:[CAPACITY]i32
    ahead,behind:=looking(0),looking(mm.PI)
    n:=fog_take(state.volumes[:],0,&ahead,{},{},&slots)
    testing.expect_value(t,n,CAPACITY)
    for at,i in slots[:n] {testing.expectf(t,at==i32(i),"slot %d holds %d: the nearest ahead, in their order",i,at)}
    n=fog_take(state.volumes[:],0,&behind,{},{},&slots)
    for at,i in slots[:n] {testing.expectf(t,at==i32(BIOMES+i),"slot %d holds %d: the nearest behind",i,at)}
    // The same from an origin: the places a view gives are relative to it.
    n=fog_take(state.volumes[:],0,&ahead,{},{0,0,-700},&slots)
    testing.expect(t,n==BIOMES-69 && slots[0]==69,"from 700 m ahead, the one around the eye and the last ten")
    // A cave far away of a higher priority, and a medium of a plugin farther still, keep their room.
    put(&state,-5000,3)
    testing.expect(t,medium_gpu(&state,{box={position={0,0,-6000},rotation=1,scale=2},density=1}))
    n=fog_take(state.volumes[:],1,&ahead,{},{},&slots)
    testing.expect(t,n==CAPACITY && slots[n-1]==2*BIOMES+1 && slots[n-2]==2*BIOMES && slots[n-3]==CAPACITY-3,"the farthest of the lowest priority go")
    // What a view through a nested one sees is anywhere: nothing is culled.
    n=fog_take(state.volumes[:],1,nil,{0,0,400},{},&slots)
    testing.expect(t,n==CAPACITY && slots[0]>=BIOMES,"without a frustum, the nearest on any side")
    // A plane has no end, and the eye in a volume is at no distance of it.
    volume_gpu(&state,FOG_VOLUME_DEFAULT,volume.plane(),{position={0,-3,0},rotation=1,scale=1},nil)
    n=fog_take(state.volumes[2*BIOMES+2:],0,&ahead,{},{},&slots)
    testing.expect_value(t,n,1)
}

// A cave dims the light in the order of its zone, and more than 16 of them
// keep each their own.
@(test)
the_frame_gathers_every_volume_in_the_order_they_apply :: proc(t:^testing.T) {
    f:Fog_World
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    state:Fog_Gpu
    defer fog_gpu_free(&state)
    media:Fog_Media
    defer delete(media.queue.items)
    problems:core.Problems
    app:host.App
    entity :: proc(f:^Fog_World,fog:Fog_Volume,place:volume.Volume,at:[3]f32) -> core.Entity {
        e:=core.create(&f.entities)
        core.add(&f.fogs,e,fog)
        core.add(&f.places,e,place)
        core.add(&f.worlds,e,core.World_Transform{transform={position=at,rotation=1,scale=1}})
        return e
    }
    biome,cave,clearing:=FOG_VOLUME_DEFAULT,FOG_VOLUME_DEFAULT,FOG_VOLUME_DEFAULT
    cave.sun_scale,cave.ambient_scale,cave.zone.priority=0,0,5
    clearing.density,clearing.zone.mode=0,.Add
    entity(&f,cave,volume.capsule(4,10),{0,-40,0})
    for i in 0..<30 {entity(&f,biome,volume.box({5,5,5}),{20*f32(i),0,0})}
    entity(&f,biome,volume.box({500,50,500}),{})
    entity(&f,clearing,volume.sphere(5),{})   // nothing to add
    clearing.sun_scale=0.5
    entity(&f,clearing,volume.sphere(5),{})   // but the light it dims
    world:=entity(&f,biome,volume.world(),{})
    test_world_settle(&f)
    for pass in 0..<2 {
        _=pass
        fog_gather(&state,core.read(&f.fogs),{core.read(&f.places),core.read(&f.worlds),core.read(&f.parents),core.read(&f.sections),core.read(&f.splines)},core.read(&f.hidden),{},&problems,{},{})
        if !testing.expect_value(t,len(state.volumes),33) {return}
        testing.expect_value(t,state.volumes[0].gpu.volume.shape.xyz,[3]f32{500,50,500}) // the biggest under all of its priority
        testing.expect_value(t,state.volumes[31].gpu.start.yz,[2]f32{0.5,1})              // the smallest over them
        last:=state.volumes[32].gpu
        testing.expect(t,last.volume.kind.x==u32(volume.Volume_Shape.Capsule) && last.start.yz=={0,0},"the cave over every biome")
        for i in 1..<31 {testing.expectf(t,state.volumes[i].bounds.min.x==20*f32(i-1)-5,"equal ones by their entity: %d at %v",i,state.volumes[i].bounds.min.x)}
    }
    testing.expect(t,core.problem_find(&problems,world,"fog.volume")!=nil)
    // One the shaders do not weigh fills nothing, and is told apart to be reported.
    count:=len(state.volumes)
    testing.expect(t,!volume_gpu(&state,FOG_VOLUME_DEFAULT,volume.outline(4),{rotation=1,scale=1},nil) && len(state.volumes)==count)
}

// The fog of the graphics settings off, a frame takes the media the plugins added and keeps nothing to draw;
// on again, it has the volumes of the world and none of the media of the frames without it.
@(test)
the_fog_off_draws_none_and_keeps_no_medium_for_later :: proc(t:^testing.T) {
    f:Fog_World
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    state:Fog_Gpu
    defer fog_gpu_free(&state)
    media:Fog_Media
    defer delete(media.queue.items)
    problems:core.Problems
    renderer:=new(render.Renderer)
    defer free(renderer)
    app:=new(host.App)
    defer free(app)
    app.renderer=renderer
    // It dims the light and stops none, so its frame asks the renderer for no pipeline.
    dim:=FOG_VOLUME_DEFAULT
    dim.density,dim.sun_scale=0,0.5
    e:=core.create(&f.entities)
    core.add(&f.fogs,e,dim)
    core.add(&f.places,e,volume.box({5,5,5}))
    core.add(&f.worlds,e,core.World_Transform{transform={rotation=1,scale=1}})
    test_world_settle(&f)
    for c in ([]struct{name:string,fog:bool,added,volumes,media:int}{
        {"on, as by default",render.GRAPHICS_SETTINGS_DEFAULT.fog,2,3,2},
        {"off",false,2,0,0},
        {"still off, with nothing added",false,0,0,0},
        {"on again",true,0,1,0},
    }) {
        for _ in 0..<c.added {medium_add(&media,{box={rotation=1,scale=4},dry=true})}
        graphics:=render.GRAPHICS_SETTINGS_DEFAULT
        graphics.fog=c.fog
        fog_render(&state,core.read(&f.fogs),core.read(&f.places),&media,core.read(&f.worlds),core.read(&f.hidden),core.read(&f.parents),core.read(&f.sections),core.read(&f.splines),graphics,app,&problems,{},{})
        testing.expectf(t,len(state.volumes)==c.volumes && state.media==c.media,"%s: %d volumes, %d of them media",c.name,len(state.volumes),state.media)
        testing.expectf(t,len(core.take(&media.queue))==0,"%s: the queue is empty",c.name)
    }
}

// A layer of the wisps is where the world and the time put it, whatever the
// origin the renderer draws from: a place far from the centre of the world
// falls on the same point of the noise from two origins, and the layer moves
// by its drift.
@(test)
fog_wisps_stay_in_the_world_whatever_the_origin :: proc(t:^testing.T) {
    drift:=[3]f32{0.5,0,0.2}
    at :: proc(cell:[4]i32,within:[4]f32,place,origin:[3]f32,size:f64) -> [3]f64 {
        p:[3]f64
        for axis in 0..<3 {p[axis]=f64(cell[axis])+f64(within[axis])+f64(place[axis]-origin[axis])/size}
        return p
    }
    place:=[3]f32{-180000.25,40,90100.5}
    sizes,shares,changes:=WISP_SIZES,WISP_DRIFT,WISP_CHANGE
    for k in 0..<WISP_OCTAVES {
        size:=1.5*f64(sizes[k])
        a_cell,a_within:=wisp_lattice(drift,1.5,k,{-179200,0,90112},3600)
        b_cell,b_within:=wisp_lattice(drift,1.5,k,{-181248,1024,89088},3600)
        a:=at(a_cell,a_within,place,{-179200,0,90112},size)
        b:=at(b_cell,b_within,place,{-181248,1024,89088},size)
        for axis in 0..<3 {testing.expectf(t,abs(a[axis]-b[axis])<1e-3,"layer %d axis %d: %v and %v",k,axis,a,b)}
        later_cell,later_within:=wisp_lattice(drift,1.5,k,{-179200,0,90112},3601)
        later:=at(later_cell,later_within,place,{-179200,0,90112},size)
        moved:=f64(drift.x)*f64(shares[k])+f64(changes[k].x)*1.5
        testing.expectf(t,abs((a.x-later.x)*size-moved)<1e-3,"layer %d moves %v m in a second along x",k,(a.x-later.x)*size)
    }
}

// The wisps a fog starts with are off; another size or drift of them turns them on, and a size of 0 off again
// whatever the drift. variable has them on at any.
@(test)
a_fog_varies_once_its_wisps_are_edited :: proc(t:^testing.T) {
    START :: FOG_VOLUME_DEFAULT
    Case :: struct {name:string,variable:bool,size:f32,drift:[3]f32,wisps:f32}
    for c in ([]Case{
        {"as it starts",false,START.wisp_size,START.drift,0},
        {"variable",true,START.wisp_size,START.drift,START.wisp_size},
        {"another size",false,20,START.drift,20},
        {"another drift",false,START.wisp_size,{3,0,0},START.wisp_size},
        {"without drift",false,START.wisp_size,{},0},
        {"no wisps",false,0,{3,0,0},0},
        {"variable without a size",true,0,{},START.wisp_size},
        {"finer than the noise",false,0.01,{},WISP_SIZE_MIN},
    }) {
        fog:=START
        fog.variable,fog.wisp_size,fog.drift=c.variable,c.size,c.drift
        testing.expectf(t,fog_wisps(fog)==c.wisps,"%s: %v",c.name,fog_wisps(fog))
        state:Fog_Gpu
        defer delete(state.volumes)
        if !testing.expect(t,volume_gpu(&state,fog,volume.box(1),{rotation=1,scale=1},nil)) {continue}
        testing.expectf(t,state.volumes[0].gpu.params.x==(c.wisps>0?1/c.wisps:0),"%s: %v",c.name,state.volumes[0].gpu.params)
    }
}
