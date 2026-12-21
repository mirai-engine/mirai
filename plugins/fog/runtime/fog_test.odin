package fog

import "core:math/linalg"
import "core:testing"
import render "mirai:engine/render"
import volume "mirai:engine/volume"
import mm "mirai:std/math"

@(test)
only_continuous_fog_around_the_eye_occludes :: proc(t:^testing.T) {
    state:=Fog_Gpu{}
    pose:=mm.Transform{position={80,-5,0},rotation=1,scale=1}
    place:=volume.box({100,100,100})
    fog:=Fog_Volume{density=1,zone={blend=4}}
    volume_gpu(&state,fog,place,pose,nil)
    v:=fog_visibility(pose.position,&state)
    testing.expect_value(t,v,render.Media_Visibility{loss=1,reach=98,opaque=32})
    state.volumes[0].start.x=3
    testing.expect_value(t,fog_visibility(pose.position,&state),render.Media_Visibility{loss=0.25,reach=98})
    state.volumes[0].start.x=0
    testing.expect_value(t,fog_visibility({155,-5,0},&state).opaque,f32(0))
    state.volumes[0].params.x=1
    mist:=fog_visibility(pose.position,&state)
    testing.expect_value(t,mist.opaque,f32(0))
    testing.expect_value(t,mist.loss,v.loss)
    state.volumes[0].params.x=0
    volume_gpu(&state,{},volume.box({5,5,5}),{position={100,-5,0},rotation=1,scale=1},nil)
    gap:=fog_visibility(pose.position,&state)
    testing.expect_value(t,gap.reach,f32(15))
    testing.expect_value(t,gap.opaque,f32(0))
    testing.expect_value(t,fog_visibility({100,-5,0},&state),render.Media_Visibility{})
    state.count=1
    testing.expect(t,medium_gpu(&state,{box={position=pose.position,rotation=1,scale=100},
        density=8,glass=true,shade={0.9,0.5,0.25}}))
    testing.expect_value(t,fog_visibility(pose.position,&state),
                         render.Media_Visibility{loss=1.25,reach=88.4,opaque=32})
    testing.expect(t,medium_gpu(&state,{box=pose,dry=true}))
    testing.expect_value(t,fog_visibility(pose.position,&state),render.Media_Visibility{})
}

@(test)
fog_fields_keep_their_grid_and_only_replace_the_march_where_applied :: proc(t:^testing.T) {
    pass:render.Pass
    view:type_of(pass.pass^)
    pass.pass,pass.stage=&view,.Gbuffer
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
    pose:=mm.Transform{position={-18000.5,250,9000},rotation=1,scale=1}
    state.volumes[0]={volume=volume.gpu_volume(volume.box({10,5,10}),pose,{}),medium={0.1,0.1,0.1,0.1},params={0,0.5,0.2,245}}
    state.count=1
    origin:=[3]f32{-17408,0,9216}
    got:=volumes_relative(&state,origin)[0]
    testing.expect_value(t,got.params,[4]f32{0,0.5,0.2,245})
    testing.expect_value(t,got.medium,state.volumes[0].medium)
    testing.expect_value(t,got.volume,volume.gpu_volume_relative(state.volumes[0].volume,origin))
    far:=volumes_relative(&state,{0,1024,0})[0]
    testing.expect_value(t,far.params.w,f32(245-1024))
}

// The base of a fog, where it has its density, is the bottom of its box, a
// sphere or an outline raised by its base, and that of a plane its entity.
@(test)
the_base_of_a_fog_is_over_the_bottom_of_its_volume :: proc(t:^testing.T) {
    pose:=mm.Transform{position={4,20,-3},rotation=1,scale={1,2,1}}
    cases:=[]struct{place:volume.Volume,base,expected:f32}{
        {volume.box({10,5,10}),0,10},
        {volume.box({10,5,10}),7.5,17.5},
        {volume.sphere(3),-1,13},
        {volume.plane(),2,22},
    }
    for c in cases {
        state:Fog_Gpu
        fog:=FOG_VOLUME_DEFAULT
        fog.base=c.base
        volume_gpu(&state,fog,c.place,pose,nil)
        testing.expectf(t,state.volumes[0].params.w==c.expected,"%v with base %v: %v, not %v",c.place.shape,c.base,state.volumes[0].params.w,c.expected)
    }
}

// Where a fog begins from the eye goes to the shaders in metres, none below
// the eye: by default it begins at the eye.
@(test)
a_fog_gives_the_shaders_where_it_begins_from_the_eye :: proc(t:^testing.T) {
    pose:=mm.Transform{rotation=1,scale=1}
    cases:=[]struct{start,expected:f32}{{0,0},{15.7,15.7},{-3,0}}
    for c in cases {
        state:Fog_Gpu
        fog:=FOG_VOLUME_DEFAULT
        fog.start_distance=c.start
        volume_gpu(&state,fog,volume.box({10,5,10}),pose,nil)
        testing.expectf(t,state.volumes[0].start==[4]f32{c.expected,1,0,0},"a start of %v: %v",c.start,state.volumes[0].start)
    }
    testing.expect_value(t,FOG_VOLUME_DEFAULT.start_distance,f32(0))
}

// A medium another plugin adds is a box whose sides are the scale of its
// transform, added to what is there; a dry one holds nothing and takes out
// what carves.
@(test)
fog_media_are_boxes_that_add_to_the_volumes :: proc(t:^testing.T) {
    state:Fog_Gpu
    box:=mm.Transform{position={3,-2,1},rotation=1,scale={4,2,6}}
    testing.expect(t,medium_gpu(&state,{box=box,density=0.5,color={1,1,1},carved=true,sun_only=true,glass=true,shade={0.25,0.25,0.25}}))
    testing.expect(t,medium_gpu(&state,{box=box,priority=1,dry=true}))
    testing.expect(t,!medium_gpu(&state,{box={rotation=1,scale={1,0,1}},density=1}))
    testing.expect_value(t,state.count,2)
    water,dry:=state.volumes[0],state.volumes[1]
    testing.expect_value(t,water.volume.shape.xyz,[3]f32{2,1,3})
    testing.expect_value(t,water.volume.kind,[4]u32{1,1,0,0})
    testing.expect_value(t,water.params.w,f32(-3))
    testing.expect_value(t,water.carve,[4]f32{0,f32(CARVE_CARVED|CARVE_SUN_ONLY|CARVE_GLASS),0.25,0})
    testing.expect_value(t,water.shade,[4]f32{0.25,0.25,0.25,0})
    testing.expect_value(t,dry.medium,[4]f32{})
    testing.expect_value(t,dry.carve,[4]f32{1,f32(CARVE_DRY),0,0})
    // Without glass a shade takes nothing.
    testing.expect(t,medium_gpu(&state,{box=box,density=0.2,shade={0.3,0.3,0.3}}))
    testing.expect_value(t,state.volumes[2].shade,[4]f32{})
    testing.expect_value(t,state.volumes[2].carve.z,f32(0))
    testing.expect_value(t,state.dry,u32(0b010))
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
