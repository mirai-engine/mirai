package fog

import "core:math"
import "core:math/linalg"
import "core:testing"
import volume "mirai:engine/volume"
import mm "mirai:std/math"

// The shaders get the volumes relative to the origin the renderer draws from:
// the base of a volume and its box move by it, and what it is made of does not.
@(test)
fog_volumes_go_to_the_shaders_relative_to_the_origin :: proc(t:^testing.T) {
    state:Fog_Gpu
    pose:=mm.Transform{position={-18000.5,250,9000},rotation=1,scale=1}
    state.volumes[0]={volume=volume.gpu_volume(volume.box({10,5,10}),pose,{}),medium={0.1,0.1,0.1,0.1},params={0,0.5,0.2,245}}
    state.count=1
    origin:=[3]f32{-17408,0,9216}
    got:=volumes_relative(&state,origin,{})[0]
    testing.expect_value(t,got.params,[4]f32{0,0.5,0.2,245})
    testing.expect_value(t,got.medium,state.volumes[0].medium)
    testing.expect_value(t,got.volume,volume.gpu_volume_relative(state.volumes[0].volume,origin))
    far:=volumes_relative(&state,{0,1024,0},{})[0]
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
    testing.expect(t,medium_gpu(&state,{box=box,density=0.5,color={1,1,1},carved=true,sun_only=true,shade={0.25,0.25,0.25}}))
    testing.expect(t,medium_gpu(&state,{box=box,priority=1,dry=true}))
    testing.expect(t,!medium_gpu(&state,{box={rotation=1,scale={1,0,1}},density=1}))
    testing.expect_value(t,state.count,2)
    water,dry:=state.volumes[0],state.volumes[1]
    testing.expect_value(t,water.volume.shape.xyz,[3]f32{2,1,3})
    testing.expect_value(t,water.volume.kind,[4]u32{1,1,0,0})
    testing.expect_value(t,water.params.w,f32(-3))
    testing.expect_value(t,water.carve,[4]f32{0,f32(CARVE_CARVED|CARVE_SUN_ONLY),0.25,0})
    testing.expect_value(t,dry.medium,[4]f32{})
    testing.expect_value(t,dry.carve,[4]f32{1,f32(CARVE_DRY),0,0})
    testing.expect(t,state.shade && state.dry==1<<1)
}

// A medium under the surface of water takes each colour of the sun as its own shade says, and keeps the index
// of that surface, which bends and reflects the sun, the height of it where the sun enters (relative to the
// origin the renderer draws from, as its box).
@(test)
fog_media_under_a_surface_keep_their_colours_and_their_surface :: proc(t:^testing.T) {
    state:Fog_Gpu
    box:=mm.Transform{position={0,-3,0},rotation=1,scale={8,4,8}}
    shade:=[3]f32{0.3,0.09,0.07}
    testing.expect(t,medium_gpu(&state,{box=box,density=0.15,color={1,1,1},carved=true,sun_only=true,shade=shade,top_ior=1.333,surface=0.5,
        diffuse_share=0.78}))
    testing.expect(t,medium_gpu(&state,{box=box,density=0.15,color={1,1,1},sun_only=true,shade=shade}))
    under,plain:=state.volumes[0],state.volumes[1]
    testing.expect_value(t,under.shade,[4]f32{0.3,0.09,0.07,0.5})
    testing.expect_value(t,under.carve,[4]f32{0,f32(CARVE_CARVED|CARVE_SUN_ONLY|CARVE_SURFACE),0.3,1.333})
    testing.expect_value(t,under.glow.w,f32(0.78))
    testing.expect_value(t,plain.shade,[4]f32{0.3,0.09,0.07,0})
    testing.expect_value(t,plain.carve.y,f32(CARVE_SUN_ONLY))
    relative:=volumes_relative(&state,{0,8,0},{})
    testing.expect_value(t,relative[0].shade.w,relative[0].params.w+0.5-state.volumes[0].params.w)
    testing.expect_value(t,relative[1].shade.w,f32(0))
    // Clear water (no shade) still bends and reflects the sun; a surface not finite leaves the light entering
    // at the top of the box.
    clear:Fog_Gpu
    nan:=f32(0)
    nan=nan/nan
    testing.expect(t,medium_gpu(&clear,{box=box,density=0.15,color={1,1,1},sun_only=true,top_ior=1.333,surface=nan}))
    testing.expect(t,clear.shade,"a surface with an index shades with no absorption")
    testing.expect_value(t,clear.volumes[0].carve,[4]f32{0,f32(CARVE_SUN_ONLY),0,1.333})
    testing.expect_value(t,clear.volumes[0].shade,[4]f32{})
}

// What the sun and the sky let into a medium under a surface is computed once a frame for the shaders: the sun
// bent by Snell's law and let in as 1 - R of Fresnel, none of a sun at or under the horizon, the sky as the
// hemispherical transmittance; without a surface the sun as it is.
@(test)
fog_media_take_the_sun_and_the_sky_through_their_surface_once_a_frame :: proc(t:^testing.T) {
    state:Fog_Gpu
    box:=mm.Transform{position={0,-3,0},rotation=1,scale={8,4,8}}
    testing.expect(t,medium_gpu(&state,{box=box,density=0.1,color={1,1,1},sun_only=true,top_ior=1.333,surface=0}))
    testing.expect(t,medium_gpu(&state,{box=box,density=0.1,color={1,1,1},sun_only=true}))
    sun:=linalg.normalize([3]f32{0.6,0.5,0})
    v:=volumes_relative(&state,{},sun)
    testing.expectf(t,abs(v[0].start.y-0.9333)<3e-4,"the sky through water: %v",v[0].start.y)
    testing.expect_value(t,v[1].start.y,f32(1))
    testing.expectf(t,abs(v[0].light.w-(1-mm.fresnel_dielectric(sun.y,1.333)))<1e-6,"the sun through water: %v",v[0].light.w)
    // Snell: sin of the bent sun from the vertical is that of the sun over 1.333, and it stays in its plane.
    bent:=v[0].light.xyz
    testing.expectf(t,abs(linalg.length(bent.xz)-linalg.length(sun.xz)/1.333)<1e-5 && bent.y>sun.y && bent.z==0,"bent: %v",bent)
    testing.expect_value(t,v[1].light,[4]f32{sun.x,sun.y,sun.z,1})
    // A sun on the horizon or under it lets nothing into the water.
    for below in ([2][3]f32{{1,0,0},{0.8,-0.6,0}}) {
        testing.expect_value(t,volumes_relative(&state,{},below)[0].light.w,f32(0))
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

// What the light of the fog reads a sun pattern by, from the origin of the render: the texel of the origin on
// the grid of the texture, on the grid of its turned reading (which repeats every 5 repeats of the texture,
// so that the turned reading of the world is the same from any origin), and the origin in turns of its
// patches; its strength, and its one layer or -1.
@(test)
a_sun_pattern_reads_the_same_world_from_any_origin :: proc(t:^testing.T) {
    p:=Sun_Pattern{texture={width=256,height=256,layers=5},depths={1.5,3,6,12,24},side=8,surface=2,ior=1.333,strength=0.7,patches=280}
    for origin in ([][3]f32{{0,0,0},{-17408,0,9216},{1024,512,-3072}}) {
        at,_,_,varied,look,_:=pattern_params(p,origin,{0,1,0})
        world:=[2]f64{f64(origin.x),f64(origin.z)}/8*256
        for axis in 0..<2 {
            plain:=world[axis]-f64(at[1+axis])
            testing.expectf(t,abs(plain-256*math.round(plain/256))<1e-3,"%v: the texel of the origin is on the grid of the texture: %v",origin,at)
            turned:=world[axis]-f64(varied[axis])
            testing.expectf(t,abs(turned-1280*math.round(turned/1280))<1e-3 && varied[axis]>=0 && varied[axis]<1280,"%v: and on the grid of its turned reading: %v",origin,varied)
            patch:=f64(axis==0?origin.x:origin.z)/280-f64(varied[2+axis])
            testing.expectf(t,abs(patch-math.round(patch))<1e-4,"%v: the origin in turns of the patches: %v",origin,varied)
        }
        testing.expect_value(t,look,[4]f32{0.7,0,0,0})
    }
    p.patches=0
    _,_,_,varied,_,_:=pattern_params(p,{1024,0,0},{0,1,0})
    testing.expect_value(t,varied,[4]f32{})
}

// A sun pattern repeats over a square of the world, read by the texels of its width both ways: a medium whose
// pattern is not square takes none (the next medium with a square one does), and the light reads how many
// layers the local texture that scales it has, so a layer it lacks scales nothing.
@(test)
a_sun_pattern_is_square_and_its_local_layers_are_known :: proc(t:^testing.T) {
    state:Fog_Gpu
    state.pattern_volume=-1
    box:=mm.Transform{position={0,-3,0},rotation=1,scale={8,4,8}}
    pattern:=Sun_Pattern{texture={name="pattern",width=256,height=128,layers=5},depths={1,2,4,8,16},side=8,surface=0,ior=1.333,strength=1}
    testing.expect(t,medium_gpu(&state,{box=box,density=0.1,color={1,1,1},carved=true,sun_only=true,top_ior=1.333,pattern=pattern}))
    testing.expect_value(t,state.pattern_volume,i32(-1))
    pattern.texture.height=256
    pattern.local={name="local",width=64,height=64,layers=1}
    testing.expect(t,medium_gpu(&state,{box=box,density=0.1,color={1,1,1},carved=true,sun_only=true,top_ior=1.333,pattern=pattern}))
    testing.expect_value(t,state.pattern_volume,i32(1))
    _,_,_,_,_,crossing:=pattern_params(state.pattern,{},{0,1,0})
    testing.expect_value(t,crossing.zw,[2]f32{256,1})
}

// Single-frame history stays HISTORY for cells updated every frame (including local-lit
// cells under Every_Fourth), while turn-skipped cells use HISTORY^turns.
@(test)
fog_history_weights_match_every_frame_and_turn_rates :: proc(t:^testing.T) {
    for turns in ([2]u32{1,4}) {
        params:=Gpu_Params{history=math.pow(HISTORY,f32(turns)),turns=turns,history_frame=HISTORY}
        testing.expect_value(t,params.history_frame,HISTORY)
        testing.expectf(t,abs(params.history-math.pow(HISTORY,f32(turns)))<1e-6,"turns=%d: history=%v",turns,params.history)
        if turns==1 {
            testing.expect_value(t,params.history,params.history_frame)
        } else {
            testing.expect(t,params.history<params.history_frame)
        }
    }
}
