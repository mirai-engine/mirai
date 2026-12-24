package water

import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import render "mirai:engine/render"
import geom "mirai:std/geom"
import mm "mirai:std/math"
import fog "plugins:fog/runtime"
import phys "plugins:physics/runtime"

@(test)
a_dry_cabin_only_covers_the_lens_clear_of_every_wall :: proc(t:^testing.T) {
    // The world-to-box transform has already taken the room's rotation out.
    for c in ([]struct{local,size:[3]f32,covered:bool}{
        {{0.375,0.375,0.375},{8,-4,16},true},
        {{0.375,0,0},{2,4,16},false}, // just touches
        {{0,0.4375,0},{8,-2,16},false},
        {{0,0,0.49},{8,4,16},false},
        {{0,0,0},{8,0.3,16},false},
    }) {
        testing.expect_value(t,lens_margin(c.local,c.size)>0.25,c.covered)
    }
}

@(test)
the_surface_grid_faces_up_and_shares_every_edge_between_its_levels :: proc(t:^testing.T) {
    buffer:geom.Mesh_Buffer
    defer geom.mesh_buffer_destroy(&buffer)
    surface_build(&buffer)
    testing.expect(t,len(buffer.indices)>0 && len(buffer.indices)%3==0)
    testing.expect_value(t,len(buffer.normals),len(buffer.positions))
    // Every triangle faces +Y.
    area:f32
    for i:=0;i<len(buffer.indices);i+=3 {
        a,b,c:=buffer.positions[buffer.indices[i]],buffer.positions[buffer.indices[i+1]],buffer.positions[buffer.indices[i+2]]
        n:=geom.Vec3{(b-a).y*(c-a).z-(b-a).z*(c-a).y,(b-a).z*(c-a).x-(b-a).x*(c-a).z,(b-a).x*(c-a).y-(b-a).y*(c-a).x}
        testing.expectf(t,n.y>0,"triangle %d faces %v",i/3,n)
        area+=0.5*n.y
    }
    // The triangles cover the square of the last level once.
    side:=2*SURFACE_CELL*SURFACE_HALF*f32(1<<u32(SURFACE_LEVELS-1))
    testing.expectf(t,abs(area-side*side)<1e-3*side*side,"covers %v of %v",area,side*side)
    // An edge inside the grid belongs to two triangles, one each way: no level ends inside an edge of another.
    edges:=make(map[[2]u32]int,context.temp_allocator)
    for i:=0;i<len(buffer.indices);i+=3 {
        for k in 0..<3 {
            a,b:=buffer.indices[i+k],buffer.indices[i+(k+1)%3]
            edges[{a,b}]+=1
        }
    }
    border:=0
    for edge,count in edges {
        testing.expect_value(t,count,1)
        if edge.yx not_in edges {border+=1}
    }
    testing.expect_value(t,border,8*SURFACE_HALF)
}

@(test)
a_body_that_enters_the_water_fast_splashes_once_and_a_still_one_does_not :: proc(t:^testing.T) {
    falling:=phys.Fluid_Body{center={1,-0.2,2},velocity={0,-4,0},volume=0.2,whole=1,surface=0,reach=0.8}
    birth,ok:=splash_of(falling,0)
    testing.expect(t,ok)
    testing.expect(t,birth.position=={1,0,2} && birth.velocity.y>0 && birth.count>=4)
    _,ok=splash_of(falling,0.2) // it was in already
    testing.expect(t,!ok)
    slow:=falling
    slow.velocity.y=-0.5
    _,ok=splash_of(slow,0)
    testing.expect(t,!ok)
    floating:=phys.Fluid_Body{center={0,0,0},velocity={0.5,0,0},volume=0.5,whole=1,reach=0.9}
    _,ok=splash_of(floating,0.5)
    testing.expect(t,!ok)
}

// A crest where the foam of the sea is made (its Jacobian under the bias) throws spray up and with the
// wind, more the further under; one over it throws none; the places probed lie on the disc around the eye
// and turn from probe to probe.
@(test)
a_crest_where_foam_is_made_throws_spray_and_one_over_the_bias_none :: proc(t:^testing.T) {
    _,ok:=spray_of({j=0.5,at={1,2,3},wind={12,0}},0.4)
    testing.expect(t,!ok)
    birth,folds:=spray_of({j=0.3,across={-0.6,0.8},at={1,2,3},wind={12,0}},0.4)
    testing.expect(t,folds && birth.channel==core.birth_channel(CHANNEL_SPRAY) && birth.position==[3]f32{1,2,3})
    // Along e- turned to the wind (0.6, -0.8), and with the wind.
    testing.expect(t,birth.velocity.y>0 && birth.velocity.x==SPRAY_THROW*0.6+SPRAY_WIND*12 && birth.velocity.z==-SPRAY_THROW*0.8)
    deeper,_:=spray_of({j=-2,at={1,2,3},wind={12,0}},0.4)
    testing.expect(t,deeper.count>birth.count && deeper.count<=SPRAY_MOST)
    eye:=[3]f32{100,5,-40}
    for i in 0..<SPRAY_PROBES {
        p:=spray_place(eye,7,i,SPRAY_PROBES)
        d:=p-eye.xz
        testing.expect(t,d.x*d.x+d.y*d.y<=SPRAY_RADIUS*SPRAY_RADIUS*1.0001)
    }
    testing.expect(t,spray_place(eye,7,3,SPRAY_PROBES)!=spray_place(eye,8,3,SPRAY_PROBES))
}

@(test)
water_never_scatters_more_of_a_colour_than_it_stops :: proc(t:^testing.T) {
    albedo:=WATER_DEFAULT.scatter_color
    for loss in ([3][3]f32{absorption(WATER_DEFAULT),{0,1,4},{}}) {
        density,color:=scattering(loss,albedo)
        for c,i in color {
            testing.expect(t,c>=0 && c<=1 && c*density<=loss[i])
            testing.expect(t,abs(c*density-loss[i]*albedo[i])<1e-6)
        }
    }
}

// The shaders get the bodies relative to the origin the renderer draws from:
// its box moves by it, and its surface by the height of the origin.
@(test)
the_bodies_go_to_the_shaders_relative_to_the_origin :: proc(t:^testing.T) {
    state:Water_Gpu
    box:=mm.Transform{{-18000.5,-2,9000},1,{40,4,40}}
    state.bodies[0]={to_box=mm.mat4_rows(linalg.inverse(mm.transform_matrix(box))),surface={0,0,0,1}}
    state.count=1
    origin:=[3]f32{-17408,1024,9216}
    got:=bodies_relative(&state,origin)[0]
    testing.expect_value(t,got.surface,[4]f32{-1024,0,0,1})
    testing.expect_value(t,got.to_box,render.origin_from_world(state.bodies[0].to_box,origin))

    // A room at equal priority cannot carve a lake. An overlapping
    // higher-priority room wins, and lower rooms cannot affect any ray.
    state.bodies[0].surface.xz={AIR_WHOLE,1}
    state.bodies[1]={surface={-7,1,0,1},look={0,0.6,1.33,0},absorption={2,1,0,0}}
    state.bodies[2]=state.bodies[0]
    state.bodies[2].surface.w=2
    state.bodies[3]={surface={0,0,1,0}}
    state.count=4
    state.bodies[1].look.z=1.33
    r:=new(render.Renderer)
    defer free(r)
    media_publish(&state,r,false)
    testing.expect_value(t,r.media_count,2)
    testing.expect_value(t,r.media[0],render.Media_Body{to_box=state.bodies[2].to_box})
    testing.expect_value(t,r.media[1],render.Media_Body{to_box=state.bodies[1].to_box,still=-7,shape=.Plane,ior=1.33,loss={2,1,0},diffuse_share=0.6})
}

// The waves of a plane go to the shaders measured from the origin of the
// pass: the surface the shaders find there is the one of the physics; and a
// dry box crosses a plane where the waves can be.
@(test)
the_waves_go_to_the_shaders_from_the_origin_and_dry_boxes_cut_the_planes_they_cross :: proc(t:^testing.T) {
    state:Water_Gpu
    state.waves[0].waves[0]={direction={0.6,0.8},length=14,amplitude=0.5,speed=4.7,phase=1}
    state.waves[0].count,state.waves[0].steepness=1,0.7
    state.bodies[0]={surface={2,1,0,0}}
    room:=fluid_box({bounds={{27,-0.5,-3},{33,3.5,3}},top=3.5,desc={depth=4,density=0}})
    testing.expect(t,room.scale.x>6 && room.scale.z>6,"the water ends behind the dry walls")
    state.bodies[1]={to_box=mm.mat4_rows(linalg.inverse(mm.transform_matrix(room))),surface={AIR_WHOLE,0,1,1}}
    deep:=mm.Transform{{30,-20,0},1,{6,4,6}}
    state.bodies[2]={to_box=mm.mat4_rows(linalg.inverse(mm.transform_matrix(deep))),surface={AIR_WHOLE,0,1,1}}
    state.boxes[1],state.boxes[2]=room,deep
    state.count,state.time=3,123.5
    origin:=[3]f32{-17408,1024,9216}
    got:=bodies_relative(&state,origin)
    terms,count:=phys.wave_terms(&state.waves[0],state.time,{f64(origin.x),f64(origin.z)})
    testing.expect_value(t,count,1)
    testing.expect_value(t,got[0].waves[0],[4]f32{terms[0].k.x,terms[0].k.y,terms[0].amplitude,terms[0].across})
    testing.expect_value(t,got[0].phases[0][0],terms[0].phase)
    testing.expect_value(t,got[0].surface.x,f32(2-1024))
    floor,top:=dry_span(state.boxes[1])
    testing.expect(t,abs(floor+0.501)<1e-4 && abs(top-3.501)<1e-4)
    testing.expect(t,dry_crosses(&state,1,0))
    testing.expect(t,!dry_crosses(&state,2,0),"a dry box deep under the waves")
    testing.expect(t,!dry_crosses(&state,0,1),"a plane is not a dry box")

    // A long tilted room can pierce the sea even when its centre is deep
    // below it. Translation along the sea must not change that decision.
    for angle in ([]f32{mm.PI/6,mm.PI/2,2*mm.PI/3}) {
        for z in ([]f32{-25,100}) {
            box:=mm.Transform{{30,-2,z},mm.quat_axis_angle({1,0,0},angle),{4,3,20}}
            state.boxes[2]=box
            bounds:=mm.aabb_from_obb({box.position,box.rotation,0.5*box.scale})
            bottom,rim:=dry_span(state.boxes[2])
            testing.expectf(t,abs(bottom-bounds.min.y)<1e-4 && abs(rim-bounds.max.y)<1e-4,
                "angle %v at %v: %v..%v, want %v..%v",angle,z,bottom,rim,bounds.min.y,bounds.max.y)
            testing.expect(t,dry_crosses(&state,2,0))
        }
    }
}

// Past CAPACITY fluids, a frame draws those nearest the view, nearest first
// and at the same distance by entity, in whatever order the physics lists them.
@(test)
the_fluids_nearest_the_view_are_drawn :: proc(t:^testing.T) {
    Case :: struct {
        name:string,
        boxes:[]mm.Aabb, // entity i+1 has box i
        at:[3]f32,
        drawn:[]int,     // the entities, in order
    }
    row:=make([]mm.Aabb,12,context.temp_allocator)
    for &box,i in row {box={{f32(i)*10,0,0},{f32(i)*10+1,1,1}}}
    ring:=make([]mm.Aabb,10,context.temp_allocator)
    for &box in ring {box={{5,0,-1},{6,1,1}}}
    inside:=make([]mm.Aabb,12,context.temp_allocator)
    copy(inside,row)
    nan:=f32(0);nan=nan/nan
    odd:=make([]mm.Aabb,9,context.temp_allocator)
    copy(odd,row[:9])
    odd[0]={{nan,0,0},{nan,1,1}}
    cases:=[]Case{
        {"twelve in a row, from the start",row,{-5,0.5,0.5},{1,2,3,4,5,6,7,8}},
        {"twelve in a row, from the far end",row,{200,0.5,0.5},{12,11,10,9,8,7,6,5}},
        {"in one: it first",row,{70.5,0.5,0.5},{8,7,9,6,10,5,11,4}},
        {"all as near: by entity",ring,{0,0.5,0},{1,2,3,4,5,6,7,8}},
        {"not a number is the farthest",odd,{-5,0.5,0.5},{2,3,4,5,6,7,8,9}},
        {"fewer than the capacity: all",row[:3],{100,0,0},{3,2,1}},
    }
    for c in cases {
        // In the order given, reversed, and turned by a third: the same drawn.
        for order in 0..<3 {
            fluids:=make([]phys.Fluid_Info,len(c.boxes),context.temp_allocator)
            for box,i in c.boxes {
                at:=i
                switch order {
                case 1: at=len(c.boxes)-1-i
                case 2: at=(i+len(c.boxes)/3)%len(c.boxes)
                }
                fluids[at]={entity=core.Entity(i+1),bounds=box}
            }
            count:=water_nearest(fluids,c.at,CAPACITY)
            drawn:=make([]int,count,context.temp_allocator)
            for f,i in fluids[:count] {drawn[i]=int(f.entity)}
            testing.expectf(t,slice.equal(drawn,c.drawn),"%s, order %d: %v",c.name,order,drawn)
        }
    }
}

// A water whose opaque surface hides what is under it from the eye gives the
// fog no medium and under_record nothing to light: a plane with the eye over
// its waves and the lens, which no dry box opens. Under it, at its line, over
// a surface of glass or a lake, it does; a water that stops no light gives
// no medium, and its caustics are still lit.
@(test)
water_hidden_under_an_opaque_surface_gives_no_medium_and_no_light :: proc(t:^testing.T) {
    PLANE :: Gpu_Body{surface={2,1,0,0},look={0,0,1.2,0}}
    LAKE :: Gpu_Body{surface={2,0,0,0},look={0,0,1.4,0}}
    room:=mm.Transform{{30,1.5,0},1,{6,4,6}}
    dry:=Gpu_Body{to_box=mm.mat4_rows(linalg.inverse(mm.transform_matrix(room))),surface={AIR_WHOLE,0,1,1}}
    water:=fog.Medium{density=0.3,carved=true,shade={0.3,0.3,0.3},glass=true}
    clear:=fog.Medium{carved=true,glass=true}
    air:=fog.Medium{priority=1,dry=true}
    Case :: struct {
        name:string,
        bodies:[]Gpu_Body,
        waves:f32,           // amplitude of a wave of the first body
        media:[]Body_Medium,
        eye:f32,             // height of the eye
        given:int,           // media into the fog
        wet,caustic:bool,
        ior:f32,
    }
    cases:=[]Case{
        {"over an opaque sea",{PLANE},0,{{water,0,true,true,4,0.5}},40,0,false,false,WATER_IOR},
        {"under an opaque sea",{PLANE},0,{{water,0,true,true,4,0.5}},-5,1,true,true,1.2},
        {"at the line of an opaque sea",{PLANE},0,{{water,0,true,true,4,0.5}},2.03,1,true,true,1.2},
        {"over the crests of an opaque sea",{PLANE},1.5,{{water,0,true,true,4,0.5}},3,1,true,true,1.2},
        {"over a sea of glass",{PLANE},0,{{water,0,false,true,4,0.5}},40,1,true,true,1.2},
        {"over an opaque sea a dry box opens",{PLANE,dry},0,{{water,0,true,true,4,0.5},{air,1,false,false,0,0}},40,2,true,true,1.2},
        {"over an opaque lake",{LAKE},0,{{water,0,true,true,4,0.5}},40,1,true,true,1.4},
        {"over an opaque sea and a lake of glass",{PLANE,LAKE},0,{{water,0,true,true,4,0.5},{water,1,false,true,4,0.5}},40,1,true,true,1.4},
        {"under clear water",{PLANE},0,{{clear,0,false,true,4,0.5}},-5,0,true,true,1.2},
        {"a water not drawn",{},0,{{water,-1,false,true,4,0.5}},-5,1,false,false,WATER_IOR},
    }
    for c in cases {
        state:Water_Gpu
        state.ior=WATER_IOR
        copy(state.bodies[:],c.bodies)
        state.boxes[1]=room
        state.count=len(c.bodies)
        state.waves[0].waves[0]={direction={1,0},length=20,amplitude=c.waves,speed=5}
        state.waves[0].count=c.waves>0?1:0
        media:fog.Fog_Media
        defer delete(media.queue.items)
        view:=core.View{position={0,c.eye,0},rotation=1,fov=mm.PI/3,near=0.05,far=100,size={160,120}}
        state.caustic_body,state.pattern_body=-1,-1
        water_media(&state,&media,c.media,view)
        // Without a spectral ocean ready the pattern is of the detail waves.
        testing.expect_value(t,state.caustic_body,i32(-1))
        // The caustic pattern lies under the first water with caustics something under shows of, of its
        // index of refraction.
        testing.expectf(t,state.caustic==(state.pattern_body>=0) && (!state.caustic || state.ior==state.bodies[state.pattern_body].look.z),"%s: the pattern under body %d",c.name,state.pattern_body)
        // Four times as wide, at half the speed waves of that length have: the root of it.
        if state.caustic {testing.expectf(t,state.caustic_side==4*DETAIL_SIZE && state.caustic_pace==0.25,"%s: a pattern of %v m at %v of the time",c.name,state.caustic_side,state.caustic_pace)}
        testing.expectf(t,len(media.queue.items)==c.given,"%s: %d media, not %d",c.name,len(media.queue.items),c.given)
        testing.expectf(t,state.wet==c.wet && state.caustic==c.caustic && state.ior==c.ior,"%s: wet %v, caustic %v at %v, not %v, %v at %v",c.name,state.wet,state.caustic,state.ior,c.wet,c.caustic,c.ior)
    }
}

// Surface opacity reduces transmission without touching underwater absorption, and scatter_color alone tints it.
@(test)
surface_opacity_controls_transmission_and_tint_independently_of_absorption :: proc(t:^testing.T) {
    look:=WATER_DEFAULT
    red:=look
    red.scatter_color={0.8,0.2,0.1}
    with :: proc(look:Water,opacity,roughness:f32) -> (made:Water) {made=look;made.opacity,made.roughness=opacity,roughness;return}
    for c in ([]struct{name:string,look:Water,transmission,roughness:f32,tint:[3]f32}{
        {"clear default",look,1,0.02,{1,1,1}},
        {"murky ocean keeps small transmission",with(look,0.96,0.28),0.04,0.28,look.scatter_color*0.06},
        {"fully opaque clamps to zero transmission",with(look,2,2),0,1,look.scatter_color*0.06},
        {"negative opacity clamps to clear",with(look,-0.5,-1),1,0.02,{1,1,1}},
        {"another scatter color over the defaults",with(red,0.8,0),0.2,0.02,red.scatter_color*0.06},
    }) {
        tr,rough,tint:=surface_tint_for(c.look)
        testing.expectf(t,abs(tr-c.transmission)<1e-6,"%s: transmission %v != %v",c.name,tr,c.transmission)
        testing.expectf(t,abs(rough-c.roughness)<1e-6,"%s: roughness %v != %v",c.name,rough,c.roughness)
        testing.expectf(t,linalg.length(tint-c.tint)<1e-6,"%s: tint %v != %v",c.name,tint,c.tint)
    }
    murky:=WATER_DEFAULT
    murky.opacity=0.96
    testing.expect_value(t,absorption(murky),absorption(WATER_DEFAULT))
}

// A surface hides what is under it when its material is opaque and whole:
// not glass, not blended, without holes.
@(test)
a_surface_is_opaque_without_glass_blending_or_holes :: proc(t:^testing.T) {
    Case :: struct {mode:asset.Alpha_Mode,transmission:f32,opaque:bool}
    nan:=f32(0);nan=nan/nan
    for c in ([]Case{{.Opaque,0,true},{.Opaque,1,false},{.Opaque,nan,true},{.Blend,0,false},{.Mask,0,false},{.Additive,0,false}}) {
        m:render.Material_Desc
        m.alpha_mode,m.transmission=c.mode,c.transmission
        testing.expectf(t,surface_opaque(m)==c.opaque,"%v with transmission %v",c.mode,c.transmission)
    }
}

// The light that crosses a water reads its caustics at their strength, twice in patches as the detail
// waves are read, by the planes of their depth, with even shafts when asked; and the band of its waves
// only of a plane the frame writes it of.
@(test)
the_light_under_a_water_reads_its_caustics_and_its_band :: proc(t:^testing.T) {
    sea:=Gpu_Body{surface={2,1,0,0},look={0.8,0,1.33,1}}
    Case :: struct {name:string,even:bool,band:bool}
    for c in ([]Case{{"by depth",false,true},{"even shafts",true,false}}) {
        state:Water_Gpu
        state.bodies[0]=sea
        state.count=1
        state.caustic,state.caustic_body,state.pattern_body,state.ripple_body=true,-1,0,-1
        state.caustic_side=12
        state.band_body=c.band?0:-1
        state.band_low={-64,32}
        state.ocean_textures.caustics={1,2}
        state.ocean_textures.band=3
        state.pipelines={caustics=1,band=2,over=3,focus=4,photons=5}
        r:=new(render.Renderer)
        defer free(r)
        media_publish(&state,r,c.even)
        p:=r.media_pattern
        testing.expectf(t,r.media_count==1 && p.body==0 && p.planes==state.ocean_textures.caustics && p.strength==0.8 && p.patches==CAUSTIC_PATCHES && p.depths==CAUSTIC_DEPTHS && p.side==state.caustic_side && p.shafts_even==c.even,"%s: the pattern at the strength of the caustics, read twice, by depth: %v",c.name,p)
        band:=r.media_band
        testing.expectf(t,(band.texture!=0)==c.band && (!c.band || band.body==0 && band.low==state.band_low && band.side==BAND_TEXELS*BAND_TEXEL),"%s: band %v",c.name,band)
    }
}

// The surface reads its changing slopes directly from the maps. The caustics
// still need the power of each band, including small changes in amplitude.
@(test)
the_looks_of_an_ocean_follow_its_amplitude :: proc(t:^testing.T) {
    shared:=Ocean_Textures{}
    o:=Water_Ocean{shared=&shared,slopes={1,2,3,4}}
    o.spectrum={wind={11,4},amplitude=1}
    key:=phys.spectrum_key(o.spectrum)
    for a in ([]f32{2e-8,1.6e-8,1.6e-8*1.001,3.5e-7,1}) {
        o.spectrum.amplitude=a
        testing.expect_value(t,phys.spectrum_key(o.spectrum),key)
        body:Gpu_Body
        ocean_relative(&o,&body,{})
        for slope,c in o.slopes {testing.expect_value(t,body.waves[c].w,a*slope)}
    }
}

// The surface over the eye takes the ripples the sheet draws: an eye 5 cm under the still surface but under
// a crest of 20 cm is under the water, as the sheet it sees is over it.
@(test)
the_eye_sees_the_ripples_over_it :: proc(t:^testing.T) {
    state:=new(Water_Gpu)
    defer free(state)
    entity:=core.Entity(7)
    fluids:=[]phys.Fluid_Info{{entity=entity,desc={shape=.Plane,density=1000,waves={ripple_cell=0.5}}}}
    N::phys.RIPPLE_CELLS
    for &h in state.ripples {h=0.2}
    state.ripple_body,state.rippled,state.ripple_cell=0,true,0.5
    state.ripple_low={-f64(N)*0.25,-f64(N)*0.25}
    eye:=[3]f32{0.3,-0.05,-0.7}
    height:=eye_surface(state,fluids,entity,eye,0)
    testing.expectf(t,abs(height-0.2)<1e-5 && height>eye.y,"the surface over the eye is the crest: %v",height)
    state.rippled=false
    testing.expect_value(t,eye_surface(state,fluids,entity,eye,0),f32(0))
}

// The substance of a fluid (phys.Fluid_Properties, written by fluid_media) gives its look: a liquid its index
// of refraction at 550 nm and its absorption, a gas no water at all, a melt with an emissivity an opaque
// metal that reflects 1 - it and glows; without properties a fluid looks as its Water says.
@(test)
a_fluid_looks_as_its_substance_is :: proc(t:^testing.T) {
    w:Water_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    plain,liquid,gas,melt:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.fluid_properties,liquid,phys.Fluid_Properties{density=1260,refractive_index={1.47,1.4729,1.48},absorption={0.5,0.1,0.05}})
    core.add(&w.fluid_properties,gas,phys.Fluid_Properties{density=6,refractive_index={1.0008,1.0008,1.0008},flags={.Gas}})
    core.add(&w.fluid_properties,melt,phys.Fluid_Properties{density=6999,flags={.Melt},reflectance={0.7,0.66,0.62},emission={900,300,40}})
    test_world_settle(&w)
    waters,properties:=core.read(&w.waters),core.read(&w.fluid_properties)

    look,optics,is_gas:=substance_look(waters,properties,plain)
    testing.expect(t,look==WATER_DEFAULT && optics.ior==WATER_IOR && !optics.melt && !is_gas)

    look,optics,is_gas=substance_look(waters,properties,liquid)
    testing.expect(t,!is_gas && !optics.melt)
    testing.expect_value(t,optics.ior,f32(1.4729))
    taken:=absorption(look)
    for a,i in ([3]f32{0.5,0.1,0.05}) {testing.expectf(t,abs(taken[i]-a)<1e-4,"%v",taken)}

    _,_,is_gas=substance_look(waters,properties,gas)
    testing.expect(t,is_gas)

    // A red wine takes hundreds per metre: its attenuation is given over the length its blue falls to 1/e
    // over, so it stays red and takes what it takes.
    wine:=core.create(&w.entities)
    core.add(&w.fluid_properties,wine,phys.Fluid_Properties{density=984,refractive_index={1.331,1.333,1.337},absorption={371.3,1047.9,1213}})
    test_world_settle(&w)
    look,_,_=substance_look(core.read(&w.waters),core.read(&w.fluid_properties),wine)
    taken=absorption(look)
    for a,i in ([3]f32{371.3,1047.9,1213}) {testing.expectf(t,abs(taken[i]/a-1)<1e-4,"%v",taken)}
    testing.expect(t,look.attenuation_color.r>look.attenuation_color.g && look.attenuation_color.g>look.attenuation_color.b)

    _,optics,is_gas=substance_look(waters,properties,melt)
    testing.expect(t,!is_gas && optics.melt && optics.reflectance==[3]f32{0.7,0.66,0.62} && optics.emission==[3]f32{900,300,40})
}

// The liquid of a vessel is a closed solid: every edge of it is shared by two of its triangles, its faces face
// out, and it holds the volume of the profile to the level, less what the facets of its rings cut.
@(test)
the_liquid_of_a_vessel_is_a_closed_solid :: proc(t:^testing.T) {
    // A bottle filled into its neck.
    points:=[]mm.Path_Point{{position={0.04,0,0}},{position={0.04,0.2,0}},{position={0.012,0.24,0}},{position={0.012,0.32,0}}}
    level:f32=0.28
    buffer:geom.Mesh_Buffer
    geom.mesh_buffer_init(&buffer,context.temp_allocator)
    tangents:=make([dynamic][4]f32,context.temp_allocator)
    testing.expect(t,vessel_build(points,level,&buffer,&tangents))
    testing.expect_value(t,len(tangents),len(buffer.positions))
    // Edges by the positions of their ends: a seam of the rings and the rims of the caps repeat points.
    Key :: [2][3]f32
    edges:=make(map[Key]int,context.temp_allocator)
    volume:f64
    for i:=0;i<len(buffer.indices);i+=3 {
        v:=[3][3]f32{buffer.positions[buffer.indices[i]],buffer.positions[buffer.indices[i+1]],buffer.positions[buffer.indices[i+2]]}
        volume+=f64(linalg.dot(v[0],linalg.cross(v[1],v[2])))/6
        for k in 0..<3 {
            a,b:=v[k],v[(k+1)%3]
            if a==b {continue}
            edges[Key{a,b}]+=1
        }
    }
    open:=0
    for key,n in edges {
        if edges[Key{key[1],key[0]}]!=n {open+=1}
    }
    testing.expectf(t,open==0,"%d edges without their twin",open)
    shoulder:=math.PI*0.04*(0.04*0.04+0.04*0.012+0.012*0.012)/3
    full:=math.PI*0.04*0.04*0.2+shoulder+math.PI*0.012*0.012*0.04
    facets:=f64(VESSEL_SEGMENTS)*math.sin(2*math.PI/f64(VESSEL_SEGMENTS))/(2*math.PI) // a polygon of the ring to its circle
    testing.expectf(t,volume>0 && abs(volume/(full*facets)-1)<1e-3,"%v m3, the profile holds %v",volume,full)
}

// The liquid of a box is a closed solid too, of the box's volume to the level exactly (its rings are rectangles):
// sloshingTank2D's tank at a hundredth (40 by 30 m, chamfers of 45 degrees 5 m and 10 m high, studied for its
// geometry only), 6 cm deep, its floor 0.3 m across, so 0.3 x 0.05 + 0.05^2 under the lower chamfer's top and the
// rest upright, times its depth along z.
@(test)
the_liquid_of_a_box_is_a_closed_solid :: proc(t:^testing.T) {
    points:=[]mm.Path_Point{{position={0.15,0,0}},{position={0.2,0.05,0}},{position={0.2,0.2,0}},{position={0.1,0.3,0}}}
    level,box:=f32(0.06),f32(0.05)
    buffer:geom.Mesh_Buffer
    geom.mesh_buffer_init(&buffer,context.temp_allocator)
    tangents:=make([dynamic][4]f32,context.temp_allocator)
    testing.expect(t,vessel_build(points,level,&buffer,&tangents,0,{},box))
    Key :: [2][3]f32
    edges:=make(map[Key]int,context.temp_allocator)
    volume:f64
    for i:=0;i<len(buffer.indices);i+=3 {
        v:=[3][3]f32{buffer.positions[buffer.indices[i]],buffer.positions[buffer.indices[i+1]],buffer.positions[buffer.indices[i+2]]}
        volume+=f64(linalg.dot(v[0],linalg.cross(v[1],v[2])))/6
        for k in 0..<3 {
            a,b:=v[k],v[(k+1)%3]
            if a==b {continue}
            edges[Key{a,b}]+=1
        }
    }
    open:=0
    for key,n in edges {
        if edges[Key{key[1],key[0]}]!=n {open+=1}
    }
    testing.expectf(t,open==0,"%d edges without their twin",open)
    full:=(0.3*0.05+0.05*0.05+0.4*0.01)*2*f64(box)
    testing.expectf(t,abs(volume/full-1)<1e-3,"%v m3, the box holds %v",volume,full)
}

// The shell of a vessel is a closed solid too, its volume that of the glass: the profile widened by its
// thickness, with its foot, less the inside.
@(test)
the_glass_of_a_vessel_is_a_closed_shell :: proc(t:^testing.T) {
    r,h,wall:f64=0.05,0.2,0.004
    points:=[]mm.Path_Point{{position={f32(r),0,0}},{position={f32(r),f32(h),0}}}
    buffer:geom.Mesh_Buffer
    geom.mesh_buffer_init(&buffer,context.temp_allocator)
    tangents:=make([dynamic][4]f32,context.temp_allocator)
    testing.expect(t,vessel_shell_build(points,f32(wall),&buffer,&tangents))
    Key :: [2][3]f32
    edges:=make(map[Key]int,context.temp_allocator)
    volume:f64
    for i:=0;i<len(buffer.indices);i+=3 {
        v:=[3][3]f32{buffer.positions[buffer.indices[i]],buffer.positions[buffer.indices[i+1]],buffer.positions[buffer.indices[i+2]]}
        volume+=f64(linalg.dot(v[0],linalg.cross(v[1],v[2])))/6
        for k in 0..<3 {
            if v[k]!=v[(k+1)%3] {edges[Key{v[k],v[(k+1)%3]}]+=1}
        }
    }
    open:=0
    for key,n in edges {if edges[Key{key[1],key[0]}]!=n {open+=1}}
    testing.expectf(t,open==0,"%d edges without their twin",open)
    facets:=f64(VESSEL_SEGMENTS)*math.sin(2*math.PI/f64(VESSEL_SEGMENTS))/(2*math.PI)
    glass:=math.PI*((r+wall)*(r+wall)*(h+wall)-r*r*h)*facets
    testing.expectf(t,abs(volume/glass-1)<2e-3,"%v m3 of glass, %v expected",volume,glass)
}

// A meniscus as de Gennes et al. 2004 give it: water (72.8 mN/m) spreads on clean glass, its capillary length 2.73
// mm, and rises sqrt 2 of it, 3.86 mm, at the wall (eq. 2.20, "about 4 mm", p. 46); mercury (485 mN/m, over the
// glass's 150) sinks there, at Adamson's 138 degrees, 1.55 mm. In a cylinder of 5 cm the liquid stays a closed
// solid; its wall meets the surface at the meniscus's height; each ring of it stands where the profile of eq. 2.21
// puts it (at half its height water's is 0.9873 mm from the wall, worked by hand from the book's formula) and faces
// as its slope says, 1 - cos phi = z^2 / (2 kappa^-2) (eq. 2.18), toward the axis where it rises and away where it
// sinks; water meets the wall upright. A vessel narrower than twice its reach has none.
@(test)
a_liquid_in_clear_glass_curves_at_its_wall :: proc(t:^testing.T) {
    water:=vessel_meniscus(0.0728,998.2)
    testing.expectf(t,abs(water.length-2.731e-3)<1e-5 && abs(water.height-math.SQRT_TWO*water.length)<1e-7,"water %v",water)
    mercury:=vessel_meniscus(0.485,13534)
    want:=-math.SQRT_TWO*mercury.length*math.sqrt(1-math.sin(f32(138)*math.PI/180))
    testing.expectf(t,abs(mercury.length-1.911e-3)<1e-5 && abs(mercury.height-want)<1e-7 && mercury.height<0,"mercury %v",mercury)
    testing.expect_value(t,vessel_meniscus(0,1000),Meniscus{})
    r:=f32(0.05)
    points:=[]mm.Path_Point{{position={r,0,0}},{position={r,0.2,0}}}
    level:=f32(0.1)
    for m in ([?]Meniscus{water,mercury}) {
        buffer:geom.Mesh_Buffer
        geom.mesh_buffer_init(&buffer,context.temp_allocator)
        tangents:=make([dynamic][4]f32,context.temp_allocator)
        testing.expect(t,vessel_build(points,level,&buffer,&tangents,0,m))
        Key :: [2][3]f32
        edges:=make(map[Key]int,context.temp_allocator)
        for i:=0;i<len(buffer.indices);i+=3 {
            v:=[3][3]f32{buffer.positions[buffer.indices[i]],buffer.positions[buffer.indices[i+1]],buffer.positions[buffer.indices[i+2]]}
            for k in 0..<3 {if v[k]!=v[(k+1)%3] {edges[Key{v[k],v[(k+1)%3]}]+=1}}
        }
        open:=0
        for key,n in edges {if edges[Key{key[1],key[0]}]!=n {open+=1}}
        testing.expectf(t,open==0,"%v: %d edges without their twin",m,open)
        top,bottom:=f32(-1),f32(1)
        curved:=0
        for p,i in buffer.positions {
            n:=buffer.normals[i]
            away:=linalg.length(p.xz)
            z:=p.y-level
            if abs(z)>1e-7 && away<r-1e-6 && abs(n.y)<0.99999 && abs(z)<=abs(m.height)+1e-7 {
                curved+=1
                testing.expectf(t,abs((r-away)-meniscus_distance(m,z))<1e-6,"at %v m: %v from the wall, the profile %v",z,r-away,meniscus_distance(m,z))
                testing.expectf(t,abs((1-n.y)-z*z/(2*m.length*m.length))<1e-4,"at %v m it faces %v",z,n)
                outward:=n.x*p.x+n.z*p.z
                testing.expectf(t,(m.height>0)==(outward<0),"at %v m it faces %v: %s",z,n,"in where it rises, out where it sinks")
            }
            if away>r-1e-6 && abs(p.y-level)<0.01 {top,bottom=max(top,p.y),min(bottom,p.y)}
        }
        testing.expectf(t,curved>=(MENISCUS_RINGS-1)*VESSEL_SEGMENTS,"%d vertices of the meniscus",curved)
        contact:=top if m.height>0 else bottom
        testing.expectf(t,abs(contact-(level+m.height))<1e-6,"its wall meets it %v over the level, %v asked",contact-level,m.height)
    }
    testing.expectf(t,abs(meniscus_normal(water,water.height).y)<1e-4,"water meets the wall upright")
    testing.expectf(t,abs(meniscus_distance(water,water.height/2)-0.9873e-3)<2e-6,"at half its height: %v m from the wall",meniscus_distance(water,water.height/2))
    narrow:=[]mm.Path_Point{{position={0.004,0,0}},{position={0.004,0.2,0}}}
    plain,curved:geom.Mesh_Buffer
    geom.mesh_buffer_init(&plain,context.temp_allocator)
    geom.mesh_buffer_init(&curved,context.temp_allocator)
    tangents:=make([dynamic][4]f32,context.temp_allocator)
    testing.expect(t,vessel_build(narrow,level,&plain,&tangents) && vessel_build(narrow,level,&curved,&tangents,0,water))
    testing.expect_value(t,len(curved.positions),len(plain.positions))
}

// A view holds the band of the waves of a surface unless every ray of its image ends before it: from inside
// the band always, from over or under it only when its cone tilts toward the band and reaches it.
@(test)
a_view_holds_the_band_of_the_waves_only_where_its_rays_reach_it :: proc(t:^testing.T) {
    looking :: proc(position,forward:[3]f32,far:f32=1000,projection:=core.View_Projection.Perspective) -> core.View {
        return {position=position,rotation=mm.quat_between({0,0,-1},linalg.normalize(forward)),fov=mm.PI/3,near=0.05,far=far,size={160,120},projection=projection}
    }
    for c in ([]struct{name:string,view:core.View,seen:bool}{
        {"in the band, looking up",looking({0,1,0},{0,1,0}),true},
        {"over it, across",looking({0,6,0},{0,-0.3,-1}),true},
        {"over it, at the horizon",looking({0,6,0},{0,0,-1}),true},
        {"over it, at the sky",looking({0,40,0},{0,1,-0.2}),false},
        {"high over it, the bottom of the cone just above the horizon",looking({0,500,0},{0,0.8,-1}),false},
        {"high over it, the bottom of the cone just below the horizon",looking({0,500,0},{0,0.6,-1},1e5),true},
        {"under it, looking down",looking({0,-60,0},{0,-1,-0.3}),false},
        {"under it, looking up",looking({0,-60,0},{0,1,0.2}),true},
        {"under it, across: rays rise within the cone",looking({0,-60,0},{0,0,-1}),true},
        {"under it, across, the band past the far plane",looking({0,-60,0},{0,0,-1},50),false},
        {"under it, without a far plane",looking({0,-60,0},{0,0,-1},0),true},
        {"orthographic, looking down from under it",looking({0,-60,0},{0,-1,0},projection=.Orthographic),true},
    }) {
        testing.expectf(t,band_seen(c.view,0,2)==c.seen,"%s: seen %v",c.name,!c.seen)
    }
}

// A body that moves at the surface leaves foam as wide as its hull, which stays in its place of the world as
// the grid moves, fades, and is none past the grid; one still, or all under the water, leaves none.
@(test)
a_body_leaves_a_wake_on_its_way :: proc(t:^testing.T) {
    N::phys.RIPPLE_CELLS
    wakes:=new([RIPPLE_GRID]f32,context.temp_allocator)
    boat:=phys.Fluid_Body{center={16,0,16},velocity={3,0,0},volume=4,whole=8,reach=2}
    still,sunk:=boat,boat
    still.velocity,sunk.volume={0,5,0},8
    wakes_step(wakes,{},{},0.5,0,{still,sunk})
    for wake in wakes {if !testing.expect_value(t,wake,0) {return}}
    wakes_step(wakes,{},{},0.5,0,{boat})
    middle:=32*N+32
    testing.expect(t,wakes[middle]==1 && wakes[middle+4]==0 && wakes[middle+4*N]==0,"as wide as it: 1.2 m from its middle")
    wakes_step(wakes,{},{3,-2},0.5,0.5,{})
    testing.expect(t,wakes[middle-3+2*N]==0.5 && wakes[middle+4]==0,"in its place, half of it")
    boat.center={-100,0,1e9}
    wakes_step(wakes,{},{1000,0},0.5,1,{boat})
    for wake in wakes {if !testing.expect_value(t,wake,0) {return}}
}
