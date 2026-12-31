package water

import "core:math/linalg"
import "core:slice"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import render "mirai:engine/render"
import geom "mirai:std/geom"
import "mirai:engine/volume"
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
    side:=2*SURFACE_RADIUS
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
        if edge.yx not_in edges {
            p:=buffer.positions[edge.x]
            testing.expect_value(t,max(abs(p.x),abs(p.z)),SURFACE_RADIUS)
            testing.expect_value(t,buffer.uvs[edge.x],p.xz)
            border+=1
        }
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
    room:=render.Media_Body{to_box=state.bodies[0].to_box}
    state.bodies[0]={surface={-7,1,0,1},look={0,0.6,1.33,0},absorption={2,1,0,0}}
    state.bodies[1]={surface={3,0,0,2},look={0,0.5,1.4,0}}
    state.optics[0]={albedo={0.1,0.2,0.3},maps={loss=5,size={10,20}}}
    state.waves[0].waves[0],state.waves[0].count={direction={1,0},length=20,amplitude=0.5,speed=5},1
    state.count=2
    state.rooms[0],state.rooms[1],state.rooms[2]={media=room,priority=3},{media=room,priority=2},{media=room,priority=1}
    state.room_count=3
    state.ocean,state.pattern_body,state.band_body=nil,-1,-1
    r:=new(render.Renderer)
    defer free(r)
    media_publish(&state,r)
    testing.expect_value(t,r.media_count,4)
    testing.expect(t,r.media[0]==room && r.media[1].ior==1.4 && r.media[2]==room,"by priority, a water before the room that does not outrank it")
    testing.expect_value(t,r.media[3],render.Media_Body{still=-7,shape=.Plane,ior=1.33,loss={2,1,0},diffuse_share=0.6,albedo={0.1,0.2,0.3},forward=0.8,reach=phys.waves_reach(state.waves[0]),optics={loss=5,size={10,20}}})
    testing.expect(t,state.bodies[0].surface.z==3 && state.bodies[1].surface.z==1,"how many places outrank each")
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
    deep:=mm.Transform{{30,-20,0},1,{6,4,6}}
    state.count,state.time=1,123.5
    origin:=[3]f32{-17408,1024,9216}
    got:=bodies_relative(&state,origin)
    terms,count:=phys.wave_terms(&state.waves[0],state.time,{f64(origin.x),f64(origin.z)})
    testing.expect_value(t,count,1)
    testing.expect_value(t,got[0].waves[0],[4]f32{terms[0].k.x,terms[0].k.y,terms[0].amplitude,terms[0].across})
    testing.expect_value(t,got[0].phases[0][0],terms[0].phase)
    testing.expect_value(t,got[0].surface.x,f32(2-1024))
    floor,top:=dry_span(room)
    testing.expect(t,abs(floor+0.501)<1e-4 && abs(top-3.501)<1e-4)
    testing.expect(t,room_crosses({box=room,priority=1},&state,0))
    testing.expect(t,!room_crosses({box=deep,priority=1},&state,0),"a dry box deep under the waves")
    testing.expect(t,!room_crosses({box=room},&state,0),"a dry box that does not outrank the water")

    // A long tilted room can pierce the sea even when its centre is deep
    // below it. Translation along the sea must not change that decision.
    for angle in ([]f32{mm.PI/6,mm.PI/2,2*mm.PI/3}) {
        for z in ([]f32{-25,100}) {
            box:=mm.Transform{{30,-2,z},mm.quat_axis_angle({1,0,0},angle),{4,3,20}}
            bounds:=mm.aabb_from_obb({box.position,box.rotation,0.5*box.scale})
            bottom,rim:=dry_span(box)
            testing.expectf(t,abs(bottom-bounds.min.y)<1e-4 && abs(rim-bounds.max.y)<1e-4,
                "angle %v at %v: %v..%v, want %v..%v",angle,z,bottom,rim,bounds.min.y,bounds.max.y)
            testing.expect(t,room_crosses({box=box,priority=1},&state,0))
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

// The rooms of a frame are apart from its waters: the ROOMS nearest the eye, in an order the eye does not
// change, so that only what came or went is lit again.
@(test)
the_rooms_nearest_the_view_open_the_water :: proc(t:^testing.T) {
    rooms:=make([]phys.Fluid_Info,ROOMS+4,context.temp_allocator)
    for &room,i in rooms {
        at:=[3]f32{f32(i)*10,-20,0}
        room={entity=core.Entity(i+1),top=-18,bounds={at-2,at+2},desc={shape=.Prism,priority=i32(1+i%2),depth=4}}
    }
    r:=new(render.Renderer)
    defer free(r)
    state:=new(Water_Gpu)
    defer free(state)
    media:fog.Fog_Media
    defer delete(media.queue.items)
    places:core.Table(volume.Volume)
    worlds:core.Table(core.World_Transform)
    before:[ROOMS]Room
    Case :: struct {name:string,at:f32,first:int,changed:int} // the first room taken; the rooms lit again
    for c in ([]Case{{"at one end",0,1,0},{"across its rooms",70,1,0},{"past the middle",106,4,6},{"at the other end",190,5,2}}) {
        r.scene.changes.count,r.scene.changes.all=0,false
        clear(&media.queue.items)
        shuffled:=slice.clone(rooms,context.temp_allocator)
        slice.reverse(shuffled)
        rooms_place(state,r,&media,shuffled,core.read(&places),core.read(&worlds),{c.at,-20,0},{},{},before!={})
        testing.expectf(t,state.room_count==ROOMS && len(media.queue.items)==ROOMS,"%s: %d rooms, %d out of the fog",c.name,state.room_count,len(media.queue.items))
        for room,i in state.rooms {
            testing.expectf(t,int(room.entity)>=c.first && int(room.entity)<c.first+ROOMS,"%s: room %v",c.name,room.entity)
            if i==0 {continue}
            other:=state.rooms[i-1]
            testing.expect(t,other.priority>room.priority || other.priority==room.priority && other.entity<room.entity)
        }
        testing.expectf(t,!r.scene.changes.all && r.scene.changes.count==c.changed,"%s: %d places lit again, not %d",c.name,r.scene.changes.count,c.changed)
        before=state.rooms
    }
    // In a room, by how far its nearest wall is; the last, whose wall is behind, outside.
    room:=state.rooms[0]
    testing.expect(t,abs(room_margin(&room,room.box.position+{0.5,0,0})-1.501)<1e-3 && room_margin(&room,room.box.position+{0,3,0})<0)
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
    water:=fog.Medium{density=0.3,carved=true,shade={0.3,0.3,0.3},glass=true}
    clear:=fog.Medium{carved=true,glass=true}
    Case :: struct {
        name:string,
        bodies:[]Gpu_Body,
        waves:f32,           // amplitude of a wave of the first body
        media:[]Body_Medium,
        eye:f32,             // height of the eye
        opened:bool,         // by a dry room
        given:int,           // media into the fog
        wet,caustic:bool,
        ior:f32,
    }
    cases:=[]Case{
        {"over an opaque sea",{PLANE},0,{{water,0,true,true,4,0.5}},40,false,0,false,false,WATER_IOR},
        {"under an opaque sea",{PLANE},0,{{water,0,true,true,4,0.5}},-5,false,1,true,true,1.2},
        {"at the line of an opaque sea",{PLANE},0,{{water,0,true,true,4,0.5}},2.03,false,1,true,true,1.2},
        {"over the crests of an opaque sea",{PLANE},1.5,{{water,0,true,true,4,0.5}},3,false,1,true,true,1.2},
        {"over a sea of glass",{PLANE},0,{{water,0,false,true,4,0.5}},40,false,1,true,true,1.2},
        {"over an opaque sea a dry room opens",{PLANE},0,{{water,0,true,true,4,0.5}},40,true,1,true,true,1.2},
        {"over an opaque lake",{LAKE},0,{{water,0,true,true,4,0.5}},40,false,1,true,true,1.4},
        {"over an opaque sea and a lake of glass",{PLANE,LAKE},0,{{water,0,true,true,4,0.5},{water,1,false,true,4,0.5}},40,false,1,true,true,1.4},
        {"under clear water",{PLANE},0,{{clear,0,false,true,4,0.5}},-5,false,0,true,true,1.2},
        {"a water not drawn",{},0,{{water,-1,false,true,4,0.5}},-5,false,1,false,false,WATER_IOR},
    }
    for c in cases {
        state:Water_Gpu
        state.ior=WATER_IOR
        copy(state.bodies[:],c.bodies)
        if c.opened {state.rooms[0],state.room_count={box=room,priority=1},1}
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
    for c in ([]Case{{"by depth",false,true},{"no filtered levels",true,false}}) {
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
        if !c.even {state.pipelines.mips=6}
        media_publish(&state,r)
        p:=r.media_pattern
        testing.expectf(t,r.media_count==1 && p.body==0 && p.planes==state.ocean_textures.caustics && p.strength==0.8 && p.patches==CAUSTIC_PATCHES && p.depths==CAUSTIC_DEPTHS && p.side==state.caustic_side && p.shafts_even==c.even,"%s: the pattern at the strength of the caustics, read twice, by depth: %v",c.name,p)
        band:=r.media_band
        testing.expectf(t,(band.texture!=0)==c.band && (!c.band || band.body==0 && band.low==state.band_low && band.side==BAND_SIDE),"%s: band %v",c.name,band)
    }
}

@(test)
the_wave_band_keeps_its_extent_at_every_detail :: proc(t:^testing.T) {
    for detail in render.Detail {
        size,texel:=band_size(detail)
        testing.expect_value(t,size,u32(detail<=.Medium?128:256))
        testing.expect_value(t,f32(size)*texel,f32(128))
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

// Where waters lie over each other the view from a dry room starts where the first of them in priority order
// that is over the eye does, whichever comes first or is clear the farthest.
@(test)
the_water_that_wins_over_the_eye_says_where_it_starts :: proc(t:^testing.T) {
    Body :: struct {priority:i32,top,start:f32}
    sea,lake,deep:=Body{0,10,40},Body{2,8,5},Body{4,-3,60}
    for c in ([]struct{name:string,bodies:[]Body,room:i32,clear:f32}{
        {"the sea alone",{sea},9,40},
        {"a lake in the sea",{sea,lake},9,5},
        {"listed first",{lake,sea},9,5},
        {"one under the eye does not count",{deep,sea,lake},9,5},
        {"a room the lake outranks",{lake,sea},1,40},
        {"no room",{lake,sea},-1,0},
    }) {
        state:=new(Water_Gpu)
        defer free(state)
        entities:core.Entities
        waters:core.Table(Water)
        defer {core.entities_destroy(&entities);core.table_destroy(&waters)}
        for body,i in c.bodies {
            entity:=core.create(&entities)
            core.table_append(&waters,entity,Water{start_distance=body.start})
            state.kept[i]={entity=entity,top=body.top,desc={shape=.Plane,density=1000,priority=body.priority,position={0,body.top,0}}}
        }
        state.count,state.ripple_body=len(c.bodies),-1
        box:=mm.Transform{{0,0,0},mm.QUAT_IDENTITY,{4,4,4}}
        state.rooms[0]={box=box,priority=c.room,media={to_box=mm.mat4_rows(linalg.inverse(mm.transform_matrix(box)))}}
        state.room_count=1
        r:=new(render.Renderer)
        defer free(r)
        eye_place(state,core.read(&waters),{},r,{0.5,0.5,0},true)
        got:=r.eye_media[0].clear if r.eye_medium_count>0 else 0
        testing.expectf(t,got==c.clear,"%s: clear to %v m, not %v",c.name,got,c.clear)
    }
}

// A zone over the eye says where the water starts in place of the one around, by its weight there, or adds to it;
// one the eye is out of, or without a water over the eye, changes nothing. The fog of the water waits as far.
@(test)
a_zone_over_the_eye_says_where_the_water_starts :: proc(t:^testing.T) {
    Zone :: struct {at:[3]f32,start:f32,zone:volume.Zone}
    cave,fog_over,omitted:=Zone{{},12,{}},Zone{{},3,{mode=.Add,priority=1}},Zone{{},0,{}}
    for c in ([]struct{name:string,sea:f32,zones:[]Zone,dry:bool,clear,most:f32}{
        {"no zone",5,{},false,5,5},
        {"a cave clearer than the sea",0,{cave},false,12,12},
        {"a cave that starts nearer",40,{cave},false,12,40},
        {"omitted, from the eye",40,{omitted},false,0,40},
        {"none says any",0,{omitted},false,0,0},
        {"halfway into its blend",4,{{{},12,{blend=10}}},false,8,12},
        {"one adds over the other",0,{cave,fog_over},false,15,15},
        {"the eye is out of it",5,{{{500,0,0},12,{}}},false,5,12},
        {"no water over the eye",5,{cave},true,0,12},
    }) {
        state:=new(Water_Gpu)
        defer free(state)
        entities:core.Entities
        waters:core.Table(Water)
        defer {core.entities_destroy(&entities);core.table_destroy(&waters)}
        sea:=core.create(&entities)
        core.table_append(&waters,sea,Water{start_distance=c.sea})
        state.kept[0]={entity=sea,top=10,desc={shape=.Plane,density=1000,position={0,10,0}}}
        state.count,state.ripple_body=1,-1
        // A dry room under the sea, where the eye is under its surface without the physics.
        box:=mm.Transform{{0,0,0},mm.QUAT_IDENTITY,{4,4,4}}
        state.rooms[0]={box=box,priority=c.dry?-1:9,media={to_box=mm.mat4_rows(linalg.inverse(mm.transform_matrix(box)))}}
        state.room_count=1
        for z,i in c.zones {
            state.zones[i]=zone_media({},volume.gpu_volume(volume.box({5,5,5}),{z.at,1,1},z.zone))
            state.zone_starts[i]=z.start
        }
        state.zone_count=len(c.zones)
        r:=new(render.Renderer)
        defer free(r)
        // Without fog a view under the water is clear all the way, whatever the zones say; one in the air stays as it is.
        bodies,zones,starts:=state.bodies,state.zones,state.zone_starts
        eye_place(state,core.read(&waters),{},r,{},false)
        hazeless:=r.eye_media[0].clear if r.eye_medium_count>0 else 0
        testing.expectf(t,hazeless==(c.dry?0:CLEAR_VIEW),"%s: without fog clear to %v m",c.name,hazeless)
        testing.expectf(t,state.bodies==bodies && state.zones==zones && state.zone_starts==starts,"%s: the light and the caustics of the water stay",c.name)
        tops:=r.solid_top_count
        r.eye_medium_count,r.solid_top_count=0,0
        eye_place(state,core.read(&waters),{},r,{},true)
        testing.expectf(t,r.solid_top_count==tops,"%s: the surface over the eye is the same with fog and without",c.name)
        got:=r.eye_media[0].clear if r.eye_medium_count>0 else 0
        testing.expectf(t,abs(got-c.clear)<1e-4,"%s: clear to %v m, not %v",c.name,got,c.clear)
        testing.expectf(t,zones_start_most(state,c.sea)==c.most,"%s: the fog waits to %v m, not %v",c.name,zones_start_most(state,c.sea),c.most)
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

@(test)
only_detailed_ocean_views_from_above_keep_foam :: proc(t:^testing.T) {
    state:=new(Water_Gpu)
    defer free(state)
    state.ocean=&state.oceans[0]
    state.ocean.slot=1
    state.kept[0].desc={shape=.Plane,density=1025,waves={model=.Fourier}}
    for detail in render.Detail {
        for y in ([2]f32{-10,10}) {
            view:=core.View{position={0,y,0},rotation=1,near=0.1,far=100,fov=1,size={800,600}}
            ocean_view(state,view,false,detail)
            testing.expect(t,state.ocean.drawn)
            testing.expect_value(t,state.ocean.keep_foam,detail>=.High && y>0)
            ocean_view(state,view,true,detail)
            testing.expect_value(t,state.ocean.keep_foam,detail>=.High)
        }
    }
    _,_,foam:=ocean_buffers()
    testing.expect_value(t,foam.size,u64(512*512*size_of(f32)))
}

// At Medium only the shafts lose the pattern. At Low the sun and ripples simplify too.
@(test)
the_light_under_the_water_spares_what_the_graphics_do :: proc(t:^testing.T) {
    at :: proc(quality:render.Graphics_Quality) -> render.Graphics_Settings {
        g:=render.GRAPHICS_SETTINGS_DEFAULT
        render.graphics_preset_apply(&g,quality)
        return g
    }
    testing.expect_value(t,water_savings({},at(.Low)),Water_Savings{true,true,true})
    testing.expect_value(t,water_savings({},at(.Medium)),Water_Savings{shafts_even=true})
    for quality in ([]render.Graphics_Quality{.High,.Ultra}) {testing.expect_value(t,water_savings({},at(quality)),Water_Savings{})}
    // Each follows what it adds to, whatever the preset.
    custom:=at(.High)
    custom.volumetric_fog=.Low
    testing.expect_value(t,water_savings({},custom),Water_Savings{shafts_even=true})
    custom=at(.High)
    custom.shadows=.Off
    testing.expect_value(t,water_savings({},custom),Water_Savings{sharp=true,unrippled=true})
    testing.expect_value(t,water_savings({shafts_unpatterned=.Off,caustics_sharp=.Off,light_unrippled=.Off},at(.Low)),Water_Savings{})
    testing.expect_value(t,water_savings({shafts_unpatterned=.On,light_unrippled=.On},at(.Ultra)),Water_Savings{shafts_even=true,unrippled=true})
}
