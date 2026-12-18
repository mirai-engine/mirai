package water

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
        testing.expect_value(t,lens_enclosed(c.local,c.size,0.25),c.covered)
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
    state.bodies[0].surface.z=1
    state.bodies[1]={surface={-7,1,0,1},look={0,0.6,1.33,0},absorption={2,1,0,0}}
    state.bodies[2]=state.bodies[0]
    state.bodies[2].surface.w=2
    state.bodies[3]={surface={0,0,1,0}}
    state.count=4
    media:=media_relative(&state,origin)
    testing.expect_value(t,media.count,u32(2))
    testing.expect_value(t,media.volumes[0].to_box,got.to_box)
    testing.expect_value(t,media.volumes[0].loss,[4]f32{})
    testing.expect_value(t,media.volumes[1].loss,[4]f32{2,1,0,0.6})
    testing.expect_value(t,media.volumes[1].surface.x,f32(-1031))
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
    state.bodies[1]={to_box=mm.mat4_rows(linalg.inverse(mm.transform_matrix(room))),surface={3.5,0,1,1}}
    deep:=mm.Transform{{30,-20,0},1,{6,4,6}}
    state.bodies[2]={to_box=mm.mat4_rows(linalg.inverse(mm.transform_matrix(deep))),surface={-18,0,1,1}}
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
    dry:=Gpu_Body{to_box=mm.mat4_rows(linalg.inverse(mm.transform_matrix(room))),surface={3.5,0,1,1}}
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
        {"over an opaque sea",{PLANE},0,{{water,0,true,true}},40,0,false,false,WATER_IOR},
        {"under an opaque sea",{PLANE},0,{{water,0,true,true}},-5,1,true,true,1.2},
        {"at the line of an opaque sea",{PLANE},0,{{water,0,true,true}},2.03,1,true,true,1.2},
        {"over the crests of an opaque sea",{PLANE},1.5,{{water,0,true,true}},3,1,true,true,1.2},
        {"over a sea of glass",{PLANE},0,{{water,0,false,true}},40,1,true,true,1.2},
        {"over an opaque sea a dry box opens",{PLANE,dry},0,{{water,0,true,true},{air,1,false,false}},40,2,true,true,1.2},
        {"over an opaque lake",{LAKE},0,{{water,0,true,true}},40,1,true,true,1.4},
        {"over an opaque sea and a lake of glass",{PLANE,LAKE},0,{{water,0,true,true},{water,1,false,true}},40,1,true,true,1.4},
        {"under clear water",{PLANE},0,{{clear,0,false,true}},-5,0,true,true,1.2},
        {"a water not drawn",{},0,{{water,-1,false,true}},-5,1,false,false,WATER_IOR},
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
        state.caustic_body=-1
        water_media(&state,&media,c.media,view,true)
        // Without a spectral ocean ready the pattern is of the detail waves.
        testing.expect_value(t,state.caustic_body,i32(-1))
        // The medium of the water whose caustics are drawn lights its shafts by them, at the depths of the
        // pattern, repeating as the detail waves do; no other medium does.
        patterned:=0
        for m in media.queue.items {
            if m.pattern.texture.name=="" {continue}
            patterned+=1
            testing.expectf(t,m.pattern.side==DETAIL_SIZE && m.pattern.depths==CAUSTIC_DEPTHS && m.pattern.texture==caustic_pattern_desc(),"%s: the shafts read the caustic pattern",c.name)
        }
        testing.expectf(t,patterned==(state.caustic && c.given>0 && c.media[0].body>=0?1:0),"%s: %d media lit by the caustics",c.name,patterned)
        testing.expectf(t,len(media.queue.items)==c.given,"%s: %d media, not %d",c.name,len(media.queue.items),c.given)
        testing.expectf(t,state.wet==c.wet && state.caustic==c.caustic && state.ior==c.ior,"%s: wet %v, caustic %v at %v, not %v, %v at %v",c.name,state.wet,state.caustic,state.ior,c.wet,c.caustic,c.ior)
    }
}

// Surface opacity reduces transmission and tints the surface dark without touching underwater absorption.
@(test)
surface_opacity_controls_transmission_and_tint_independently_of_absorption :: proc(t:^testing.T) {
    atlas:=WATER_DEFAULT
    scatter:=Water{scatter_color={0.2,0.5,0.8}}
    for c in ([]struct{name:string,look:Water,transmission,roughness:f32,tint:[3]f32}{
        {"clear default",atlas,1,0.02,{1,1,1}},
        {"murky ocean keeps small transmission",Water{opacity=0.96,roughness=0.28,atlas_color=atlas.atlas_color,scatter_color=atlas.scatter_color},0.04,0.28,atlas.atlas_color*0.35},
        {"fully opaque clamps to zero transmission",Water{opacity=2,roughness=2,atlas_color=atlas.atlas_color},0,1,atlas.atlas_color*0.35},
        {"negative opacity clamps to clear",Water{opacity=-0.5,roughness=-1,atlas_color=atlas.atlas_color},1,0.02,{1,1,1}},
        {"fallback to scatter color without atlas",Water{opacity=0.8,scatter_color=scatter.scatter_color},0.2,0.02,scatter.scatter_color*0.06},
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

// The shafts of a water read its caustics as the light under it does: at the strength of its caustics, twice
// in patches as the detail waves are read, by the planes of their depth, and not at all with
// shafts_unpatterned.
@(test)
the_shafts_of_a_water_read_its_caustics_as_the_light_under_it :: proc(t:^testing.T) {
    sea:=Gpu_Body{surface={2,1,0,0},look={0.8,0,1.33,0}}
    water:=fog.Medium{density=0.3,carved=true,shade={0.3,0.3,0.3},glass=true}
    view:=core.View{position={0,-5,0},rotation=1,fov=mm.PI/3,near=0.05,far=100,size={160,120}}
    Case :: struct {name:string,patterned:bool}
    for c in ([]Case{{"by depth",true},{"unpatterned",false}}) {
        state:Water_Gpu
        state.bodies[0]=sea
        state.count=1
        state.caustic_body=-1
        media:fog.Fog_Media
        defer delete(media.queue.items)
        water_media(&state,&media,{{water,0,true,true}},view,c.patterned)
        if !testing.expectf(t,len(media.queue.items)==1,"%s: one medium",c.name) {continue}
        p:=media.queue.items[0].pattern
        if !c.patterned {
            testing.expectf(t,p.texture.name=="","%s: the shafts are even",c.name)
            continue
        }
        testing.expectf(t,p.texture==caustic_pattern_desc() && p.strength==0.8 && p.patches==CAUSTIC_PATCHES && p.depths==CAUSTIC_DEPTHS,"%s: the pattern at the strength of the caustics, read twice, by depth: %v",c.name,p)
    }
}

// The surface reads its changing slopes directly from the maps. The caustics
// still need the power of each band, including small changes in amplitude.
@(test)
the_looks_of_an_ocean_follow_its_amplitude :: proc(t:^testing.T) {
    shared:=Ocean_Textures{}
    o:=Water_Ocean{shared=&shared,slopes={1,2,3,4}}
    o.spectrum={kind=.Phillips,wind={11,4},amplitude=1.6e-8}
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
