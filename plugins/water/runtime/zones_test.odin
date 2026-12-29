package water

import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:engine/volume"
import mm "mirai:std/math"
import fog "plugins:fog/runtime"
import phys "plugins:physics/runtime"

// The texels of the maps of a water, row by row from their lowest corner: what a texture of side by side gives.
@(private)
Map_Texels :: struct {
    side:int,
    loss,scatter:[][4]f32, // empty: none
    bounds:[4]f32,         // Water.map_bounds
}

@(private)
map_at :: proc "contextless" (m:Map_Texels,texels:[][4]f32,point:[3]f32) -> [4]f32 {
    uv:=linalg.clamp((point.xz-m.bounds.xy)/m.bounds.zw,0,1)*f32(m.side)-0.5
    low:=linalg.floor(uv)
    f:=uv-low
    at :: proc "contextless" (m:Map_Texels,texels:[][4]f32,p:[2]f32) -> [4]f32 {
        i:=[2]int{clamp(int(p.x),0,m.side-1),clamp(int(p.y),0,m.side-1)}
        return texels[i.y*m.side+i.x]
    }
    return linalg.lerp(linalg.lerp(at(m,texels,low),at(m,texels,low+{1,0}),f.x),linalg.lerp(at(m,texels,low+{0,1}),at(m,texels,low+{1,1}),f.x),f.y)
}

// A water at a point of the world with its maps and the zones over it: what media_water_at (sun_through.slang)
// says there, to hold the pixels of the GPU to.
@(private)
optics_at :: proc "contextless" (own:Optics,albedo:[3]f32,maps:Map_Texels,zones:[]render.Media_Zone,point:[3]f32) -> Optics {
    o:=own
    if len(maps.loss)>0 {
        texel:=map_at(maps,maps.loss,point)
        o.loss,o.scatter=texel.rgb,texel.rgb*albedo
        o.caustics*=texel.a
    }
    if len(maps.scatter)>0 {
        texel:=map_at(maps,maps.scatter,point)
        o.scatter=linalg.min(texel.rgb,o.loss)
        o.sun_scale*=texel.a
    }
    for z in zones {
        w:=volume.gpu_volume_weight(z.volume,point)
        if !(w>0) {continue}
        if z.volume.kind.y!=0 {
            o.loss+=z.loss*w
            o.scatter+=z.scatter*w
            o.caustics+=z.caustics*w
            o.sun_scale*=1+(z.sun_scale-1)*w
            o.ambient_scale*=1+(z.ambient_scale-1)*w
        } else {
            o.loss+=(z.loss-o.loss)*w
            o.diffuse_share+=(z.diffuse_share-o.diffuse_share)*w
            o.scatter+=(z.scatter-o.scatter)*w
            o.caustics+=(z.caustics-o.caustics)*w
            o.sun_scale+=(z.sun_scale-o.sun_scale)*w
            o.ambient_scale+=(z.ambient_scale-o.ambient_scale)*w
        }
    }
    return o
}

@(private="file")
Zoned :: struct {
    world:Water_World,
    host:phys.Test_Physics_Host,
    state:Water_Gpu,
    renderer:^render.Renderer,
}

@(private="file")
zoned_place :: proc(f:^Zoned,look:Water,v:volume.Volume,at:[3]f32,fluid:Maybe(phys.Fluid)=nil) -> core.Entity {
    w:=&f.world
    e:=core.create(&w.entities)
    core.add(&w.waters,e,look)
    core.add(&w.volumes,e,v)
    core.add(&w.transforms,e,core.Transform{at,1,1})
    core.add(&w.worlds,e,core.World_Transform{transform={at,1,1}})
    if row,has:=fluid.?;has {core.add(&w.fluids,e,row)}
    return e
}

@(private="file")
zoned_gather :: proc(f:^Zoned,eye:[3]f32,forward:=[3]f32{0,0,-1}) {
    w:=&f.world
    zones_place(&f.state,f.renderer,core.read(&w.waters),core.read(&w.fluids),{volumes=core.read(&w.volumes),worlds=core.read(&w.worlds),parents=core.read(&w.parents)},{position=eye,rotation=mm.quat_between({0,0,-1},forward)},&f.host.problems,{},{})
}

@(private="file")
zone_look :: proc(color:[3]f32,sun:f32=1,sky:f32=WATER_DEFAULT.ambient_scale,priority:i32=0,blend:f32=1,mode:=volume.Zone_Mode.Replace) -> Water {
    look:=WATER_DEFAULT
    look.attenuation_color,look.sun_scale,look.ambient_scale,look.zone=color,sun,sky,{blend,priority,mode}
    return look
}

// A Water on a Volume without a Fluid makes no water: the sea stays the one fluid and the one surface, and
// the zone goes to the light as what the water takes and scatters there, in the order it applies.
@(test)
a_water_without_a_fluid_is_a_zone_and_no_second_surface :: proc(t:^testing.T) {
    f:=new(Zoned)
    defer free(f)
    if !test_world_init(t,&f.world) {return}
    defer test_world_destroy(&f.world)
    defer phys.test_host_destroy(&f.host)
    f.renderer=new(render.Renderer)
    defer free(f.renderer)
    red,dark,far:=zone_look({0.9,0.3,0.2},sky=100),zone_look({0.2,0.2,0.2},sun=0,sky=0.25,priority=2,blend=4),zone_look({1,1,1})
    red.caustics,red.start_distance=3,7
    sea:=zoned_place(f,WATER_DEFAULT,volume.plane(),{},phys.Fluid{density=1025})
    cave:=zoned_place(f,dark,volume.capsule(6,20),{0,-60,0})
    kelp:=zoned_place(f,red,volume.box({30,30,30}),{0,-40,0})
    lake:=zoned_place(f,red,volume.outline(4),{})
    bare:=core.create(&f.world.entities)
    core.add(&f.world.waters,bare,far)
    _,_=sea,bare
    test_world_settle(&f.world)
    phys.test_step(&f.world.physics,&f.host,0)
    zoned_gather(f,{})
    fluids:[4]phys.Fluid_Info
    count:=phys.fluids_in({&f.world.state},{{-1e6,-1e6,-1e6},{1e6,1e6,1e6}},fluids[:])
    testing.expect(t,count==1 && fluids[0].entity==sea,"the zones fill no fluid, so nothing more is drawn")
    if !testing.expect_value(t,f.state.zone_count,2) {return}
    want:=[2]struct{look:Water,v:volume.Volume,at:[3]f32}{{red,volume.box({30,30,30}),{0,-40,0}},{dark,volume.capsule(6,20),{0,-60,0}}}
    for w,i in want {
        z:=f.state.zones[i]
        loss:=absorption(w.look)
        testing.expectf(t,z.volume==volume.gpu_volume(w.v,{w.at,1,1},w.look.zone),"zone %d where its Volume is: %v",i,z.volume)
        testing.expectf(t,z.loss==loss && linalg.length(z.scatter-loss*w.look.scatter_color)<1e-6 && z.diffuse_share==diffuse_share(w.look),"zone %d takes and scatters as its Water",i)
        testing.expect_value(t,f.state.zone_starts[i],w.look.start_distance)
        testing.expect(t,z.caustics==w.look.caustics && z.sun_scale==w.look.sun_scale && z.ambient_scale==w.look.ambient_scale)
    }
    testing.expect(t,core.problem_find(&f.host.problems,lake,"water.zone")!=nil && core.problem_find(&f.host.problems,cave,"water.zone")==nil && core.problem_find(&f.host.problems,kelp,"water.zone")==nil)
    testing.expect(t,zones_caustic(&f.state))
    // The light of the frame gets them with the bodies.
    f.state.bodies[0]={surface={0,f32(render.Media_Shape.Plane),0,0},look={1,0.6,1.33,0}}
    f.state.count,f.state.pattern_body,f.state.band_body=1,-1,-1
    media_publish(&f.state,f.renderer,false)
    r:=f.renderer
    testing.expect(t,r.media_count==1 && r.media[0].shape==.Plane && r.media_zone_count==2 && r.media_zones[1]==f.state.zones[1])
    // A clear sea still gives the fog a medium, for the zones to thicken.
    media:fog.Fog_Media
    defer delete(media.queue.items)
    clear_sea:=Body_Medium{medium={carved=true,glass=true},body=0}
    water_media(&f.state,&media,{clear_sea},{})
    testing.expect_value(t,len(media.queue.items),1)
    // The sea of a frame with more zones than a view holds takes the nearest.
    MORE :: render.MEDIA_ZONES+4
    for i in 0..<MORE {zoned_place(f,red,volume.sphere(2),{1000+10*f32(i),-10,0})}
    test_world_settle(&f.world)
    zoned_gather(f,{1300,-10,0})
    testing.expect_value(t,f.state.zone_count,int(render.MEDIA_ZONES))
    for b in f.state.zone_bounds[:f.state.zone_count] {testing.expectf(t,b.min.x>=1000+40-2-1e-3,"one of the nearest: from %v",b.min.x)}
}

// The view turns and the zones stay, so what of the light is kept over frames does: with as many as fit always,
// and with more, but for those as near as the last that fits, of which it takes the ones in front.
@(test)
the_zones_stay_as_the_view_turns :: proc(t:^testing.T) {
    f:=new(Zoned)
    defer free(f)
    if !test_world_init(t,&f.world) {return}
    defer test_world_destroy(&f.world)
    defer phys.test_host_destroy(&f.host)
    f.renderer=new(render.Renderer)
    defer free(f.renderer)
    turns:=[?][3]f32{{0,0,-1},{1,0,0},{0,0,1},{-1,0,0},{0,1,0},{0.6,-0.8,0}}
    place :: proc(f:^Zoned,i:int,far:f32) {
        turn:=2*mm.PI*f32(i)/render.MEDIA_ZONES
        zoned_place(f,zone_look({0.5,0.5,0.5},priority=i32(i%3)),volume.sphere(2),{far*math.cos(turn),-10,far*math.sin(turn)})
    }
    for i in 0..<render.MEDIA_ZONES {place(f,i,30+f32(i))}
    test_world_settle(&f.world)
    zoned_gather(f,{0,-10,0})
    testing.expect_value(t,f.state.zone_count,int(render.MEDIA_ZONES))
    held:=f.state.zones
    for far in ([]f32{0,200}) {
        if far>0 {
            for i in 0..<4 {place(f,i,far)}
            test_world_settle(&f.world)
        }
        f.renderer.scene.changes={}
        for turn in turns {
            zoned_gather(f,{0,-10,0},turn)
            testing.expectf(t,f.state.zones==held && f.renderer.scene.changes.count==0 && !f.renderer.scene.changes.all,"with others %v m away, looking to %v: the same zones, and nothing lit again",far,turn)
        }
    }
    // A step brings one in for another: those two are lit again, not all the ones after them.
    zoned_place(f,zone_look({0.1,0.5,0.5},priority=-1),volume.sphere(2),{0,-10,5})
    test_world_settle(&f.world)
    zoned_gather(f,{0,-10,0})
    testing.expectf(t,f.renderer.scene.changes.count==2 && !f.renderer.scene.changes.all,"%d places lit again",f.renderer.scene.changes.count)
    // As near on both sides, the last that fits is the one in front.
    other:=new(Zoned)
    defer free(other)
    if !test_world_init(t,&other.world) {return}
    defer test_world_destroy(&other.world)
    defer phys.test_host_destroy(&other.host)
    for i in 0..<render.MEDIA_ZONES-1 {place(other,i,30)}
    for z in ([]f32{-90,90}) {zoned_place(other,zone_look({0.1,0.5,0.5}),volume.sphere(2),{0,-10,z})}
    test_world_settle(&other.world)
    for z in ([]f32{-1,1}) {
        zoned_gather(other,{0,-10,0},{0,0,z})
        testing.expect_value(t,other.state.zone_count,int(render.MEDIA_ZONES))
        found:=false
        for bounds in other.state.zone_bounds {found||=bounds.min.z*z>80 || bounds.max.z*z>80}
        testing.expectf(t,found,"looking along %v, the zone in front",z)
    }
}

// A map gives what a water takes, scatters and keeps of the sun and its caustics from place to place, its
// border past its bounds; without one to scatter, the share of the Water; and the zones are over it.
@(test)
the_maps_of_a_water_are_under_its_zones :: proc(t:^testing.T) {
    loss:=[4][4]f32{{0.1,0.2,0.3,1},{0.5,0.4,0.2,0},{0.1,0.2,0.3,1},{0.5,0.4,0.2,0}}
    scatter:=[4][4]f32{{0.05,0.1,0.1,1},{9,0.1,0.1,0.5},{0.05,0.1,0.1,1},{9,0.1,0.1,0.5}}
    maps:=Map_Texels{2,loss[:],scatter[:],{-100,-100,200,200}}
    alone:=maps
    alone.scatter=nil
    own,albedo:=optics_of(WATER_DEFAULT),WATER_DEFAULT.scatter_color
    cave:=zone_look({0.2,0.2,0.2},sun=0,sky=0,blend=0)
    zones:=[]render.Media_Zone{zone_media(optics_of(cave),volume.gpu_volume(volume.capsule(10,20),{{60,-80,0},1,1},cave.zone))}
    Case :: struct {name:string,maps:Map_Texels,at:[3]f32,loss,scatter:[3]f32,sun,caustics:f32}
    for c in ([]Case{
        {"in the middle of a texel",maps,{-50,-5,-50},{0.1,0.2,0.3},{0.05,0.1,0.1},1,1},
        {"between two",maps,{0,-5,0},{0.3,0.3,0.25},{0.3,0.1,0.1},0.75,0.5},
        {"past its border",maps,{-5000,-5,40},{0.1,0.2,0.3},{0.05,0.1,0.1},1,1},
        {"no more than it takes",maps,{70,-5,0},{0.5,0.4,0.2},{0.5,0.1,0.1},0.5,0},
        {"without what it scatters",alone,{-70,-5,0},{0.1,0.2,0.3},[3]f32{0.1,0.2,0.3}*albedo,1,1},
        {"in a cave under it",maps,{60,-80,0},absorption(cave),absorption(cave)*cave.scatter_color,0,1},
    }) {
        got:=optics_at(own,albedo,c.maps,zones,c.at)
        testing.expectf(t,linalg.length(got.loss-c.loss)<1e-5 && linalg.length(got.scatter-c.scatter)<1e-5 && abs(got.sun_scale-c.sun)<1e-5 && abs(got.caustics-c.caustics)<1e-5,"%s: %v",c.name,got)
    }
    // Without a size they lie over the box of a fluid that ends; over a sea they are none, and the Water says so.
    sea:=phys.Fluid_Info{bounds={{-1000,-1000,-1000},{1000,0,1000}},desc={shape=.Plane}}
    pool:=phys.Fluid_Info{bounds={{-6,-2,10},{2,0,40}},desc={shape=.Prism}}
    dome:=pool
    dome.desc.shape=.Round
    Placed :: struct {name:string,info:phys.Fluid_Info,given,bounds:[4]f32}
    for c in ([]Placed{
        {"a pool or a lake",pool,{},{-6,10,8,30}},
        {"a round pool",dome,{},{-6,10,8,30}},
        {"a pool with its own",pool,{1,2,3,4},{1,2,3,4}},
        {"a sea with its own",sea,{1,2,3,4},{1,2,3,4}},
        {"a sea",sea,{},{}},
        {"a pool half said",pool,{1,2,3,0},{}},
    }) {
        problems:core.Problems
        look:=WATER_DEFAULT
        look.map_bounds=c.given
        testing.expect(t,water_maps(nil,1,look,c.info,&problems)=={} && problems.count==0)
        look.loss_map={1,2}
        if c.bounds=={} {
            testing.expectf(t,water_maps(nil,1,look,c.info,&problems)=={} && core.problem_find(&problems,1,"water.map")!=nil,"%s",c.name)
        } else {testing.expectf(t,water_map_bounds(look,c.info)==c.bounds,"%s: %v",c.name,water_map_bounds(look,c.info))}
    }
}

// At each point the water is that of its body with the zones over it by their weight there, over their blend
// in metres of the world, whatever the eye does: a Replace zone goes to its own values, an Add one puts its
// own over what is below, and the highest priority is last.
@(test)
a_zone_changes_the_water_by_its_weight_at_each_point :: proc(t:^testing.T) {
    red,murk,cave:=zone_look({0.9,0.3,0.2},blend=4),zone_look({0.5,0.5,0.5},sun=0.5,sky=0.4,priority=1,blend=0,mode=.Add),zone_look({0.2,0.2,0.2},sun=0,sky=0,priority=2,blend=2)
    // Two that only dim the sky: one replaces it, one is over it.
    dim,shade:=WATER_DEFAULT,Water{ambient_scale=0.2,sun_scale=1,zone={blend=2,priority=4,mode=.Add}}
    dim.ambient_scale,dim.zone=0.5,{priority=3}
    zone :: proc(look:Water,v:volume.Volume,at:[3]f32) -> render.Media_Zone {
        return zone_media(optics_of(look),volume.gpu_volume(v,{at,1,1},look.zone))
    }
    zones:=[]render.Media_Zone{zone(red,volume.box({20,20,20}),{}),zone(murk,volume.sphere(5),{10,0,0}),zone(cave,volume.cylinder(4,10),{-10,0,0}),zone(dim,volume.sphere(2),{0,-40,0}),zone(shade,volume.sphere(4),{0,-40,0})}
    own:=optics_of(WATER_DEFAULT)
    testing.expect(t,own.sun_scale==1 && own.ambient_scale==1,"a water by itself keeps the light of its day")
    a,b,c:=optics_of(red),optics_of(murk),optics_of(cave)
    Case :: struct {name:string,at:[3]f32,loss:[3]f32,sun,sky:f32}
    for k in ([]Case{
        {"outside",{0,30,0},own.loss,1,1},
        {"at the border",{20,0,0},own.loss,1,1},
        {"half its blend in",{0,18,0},0.5*(own.loss+a.loss),1,1},
        {"inside",{0,0,0},a.loss,1,1},
        {"where another adds",{10,0,0},a.loss+b.loss,0.5,0.4},
        {"in the cave",{-10,0,0},c.loss,0,0},
        {"a metre into the cave",{-7,0,0},0.5*(a.loss+c.loss),0.5,0.5},
        {"where one adds over a dim one",{0,-40,0},own.loss,1,0.5*0.2},
        {"halfway into the one that adds",{0,-37,0},own.loss,1,0.6},
    }) {
        got:=optics_at(own,{},{},zones,k.at)
        testing.expectf(t,linalg.length(got.loss-k.loss)<1e-5 && abs(got.sun_scale-k.sun)<1e-5 && abs(got.ambient_scale-k.sky)<1e-5,"%s: takes %v, with %v of the sun and %v of the sky, not %v, %v and %v",k.name,got.loss,got.sun_scale,got.ambient_scale,k.loss,k.sun,k.sky)
    }
    // It never jumps on its way in.
    before:=optics_at(own,{},{},zones,{0,21,0})
    for i in 1..=100 {
        next:=optics_at(own,{},{},zones,{0,21-0.05*f32(i),0})
        testing.expect(t,linalg.length(next.loss-before.loss)<=1.01*0.05/4*linalg.length(a.loss-own.loss))
        before=next
    }
}

// A round room goes to the light, the fog and the glass of the surface as what it fills of its box, and as
// the height its air starts at once water came back into it.
@(test)
a_round_room_is_cut_out_by_its_shape :: proc(t:^testing.T) {
    Case :: struct {name:string,v:volume.Volume,pose:mm.Transform,fill:f32,shape:render.Media_Shape,size:[3]f32,air:Maybe(f32)}
    lying:=mm.quat_axis_angle({0,0,1},mm.PI/2)
    for c in ([]Case{
        {"a dome",volume.sphere(5),{{0,-20,0},1,1},0,.Capsule,{10,10,10},nil},
        {"a hull on its side",volume.capsule(3,12),{{0,-20,0},lying,1},0,.Capsule,{6,30,6},nil},
        {"a silo",volume.cylinder(3,12),{{0,-20,0},1,{2,1,2}},0,.Cylinder,{12,24,12},nil},
        {"a hull half flooded",volume.capsule(3,12),{{0,-20,0},lying,1},0.5,.Capsule,{6,30,6},-20},
        {"a silo a quarter flooded",volume.cylinder(3,12),{{0,-20,0},1,1},0.25,.Cylinder,{6,24,6},-26},
    }) {
        r:=volume.revolution(c.v,c.pose)
        whole:=mm.revolution_bounds(r)
        box,shape,air:=round_box(r,(1-c.fill)*(whole.max.y-whole.min.y),true)
        testing.expectf(t,shape==c.shape && linalg.length(box.scale-c.size-0.002)<1e-3,"%s: %v of a box of %v",c.name,shape,box.scale)
        inverse:=linalg.inverse(mm.transform_matrix(box))
        fill:=render.media_fill(mm.mat4_rows(inverse),shape)
        testing.expectf(t,shape!=.Capsule || abs(fill-2-c.size.y/c.size.x)<2e-3,"%s: %v tall for its width",c.name,fill-2)
        floor,flooded:=air.?
        want,some:=c.air.?
        testing.expectf(t,flooded==some && (!some || abs(floor-want)<1e-3),"%s: its air from %v",c.name,air)
        // Its axis is the y of its box: the ends of the box are where the volume ends.
        end:=r.center+r.axis*(r.half+(r.caps?r.radius:0))
        local:=(inverse*[4]f32{end.x,end.y,end.z,1}).xyz
        testing.expectf(t,linalg.length(local-{0,0.5,0})<1e-3,"%s: its end at %v of its box",c.name,local)
    }
    // Filled with water it has no spare: its walls are its own.
    box,_,air:=round_box(volume.revolution(volume.cylinder(2,1),mm.TRANSFORM_IDENTITY),2,false)
    testing.expect(t,box.scale==[3]f32{4,2,4} && air==nil)
}

// media_zone_metres (sun_through.slang) along x through a box: one look at the middle of what the ray crosses
// and one at each end give the weight along it, whatever the length of the way.
@(test)
a_long_water_path_keeps_the_blend_at_each_face :: proc(t:^testing.T) {
    metres :: proc(box:volume.Gpu_Volume,from,to:f32) -> f32 {
        low,high:=clamp(-box.shape.x,from,to),clamp(box.shape.x,from,to)
        part:=0.5*(high-low)
        if !(part>0) {return 0}
        middle:=volume.gpu_volume_weight(box,{low+part,0,0})
        ramp:=middle-[2]f32{volume.gpu_volume_weight(box,{low,0,0}),volume.gpu_volume_weight(box,{high,0,0})}
        return 2*part*middle-0.5*linalg.dot(ramp,linalg.min(linalg.abs(ramp)*box.shape.w,[2]f32{part,part}))
    }
    // The lamp path uses five midpoints across the entire segment.
    lamp :: proc(box:volume.Gpu_Volume,start,direction:[3]f32) -> (depth:f32) {
        for i in -2..=2 {
            p:=start+direction*(20+8*f32(i))
            depth+=8*volume.gpu_volume_weight(box,p)
        }
        return
    }
    for blend in ([3]f32{0,2,16}) {
        box:=volume.gpu_volume(volume.box({60,60,60}),mm.TRANSFORM_IDENTITY,{blend=blend})
        testing.expect(t,abs(metres(box,-70,70)-(120-blend))<1e-4)
        testing.expect(t,abs(metres(box,-70,-20)-(40-0.5*blend))<1e-4)
        if blend==0 {continue}
        for offset in ([3]f32{-0.01,0,0.01}) {
            // A 40 m grazing ray one centimetre inside the face sees only
            // that centimetre of the fade, even far along the surface.
            along:=lamp(box,{-60+offset,0,-20},{0,0,1})
            testing.expect(t,abs(along-40*max(offset,0)/blend)<1e-4)
            crossing:=metres(box,-60+offset,-20+offset)
            testing.expect(t,abs(crossing-(40-0.5*blend))<0.011)
            if blend==16 {
                light:=lamp(box,{-60+offset,0,0},{1,0,0})
                testing.expect(t,abs(light-crossing)<1e-4)
            }
            entering:=metres(box,-100+offset,-60+offset)
            testing.expect(t,abs(entering-max(offset,0)*max(offset,0)/(2*blend))<1e-6)
        }
    }
}
