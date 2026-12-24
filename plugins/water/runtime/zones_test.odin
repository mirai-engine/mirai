package water

import "core:math/linalg"
import "core:testing"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:engine/volume"
import mm "mirai:std/math"
import fog "plugins:fog/runtime"
import phys "plugins:physics/runtime"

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
zoned_gather :: proc(f:^Zoned,eye:[3]f32) {
    w:=&f.world
    zones_place(&f.state,f.renderer,core.read(&w.waters),core.read(&w.fluids),{volumes=core.read(&w.volumes),worlds=core.read(&w.worlds),parents=core.read(&w.parents)},eye,&f.host.problems,{},{})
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
    red,dark,far:=zone_look({0.9,0.3,0.2}),zone_look({0.2,0.2,0.2},sun=0,sky=0.25,priority=2,blend=4),zone_look({1,1,1})
    red.caustics=3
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
    for i in 0..<12 {zoned_place(f,red,volume.sphere(2),{1000+10*f32(i),-10,0})}
    test_world_settle(&f.world)
    zoned_gather(f,{1200,-10,0})
    testing.expect_value(t,f.state.zone_count,int(render.MEDIA_ZONES))
    for b in f.state.zone_bounds[:f.state.zone_count] {testing.expectf(t,b.min.x>=1000+40-2-1e-3,"one of the nearest: from %v",b.min.x)}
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
        got:=optics_zoned(own,zones,k.at)
        testing.expectf(t,linalg.length(got.loss-k.loss)<1e-5 && abs(got.sun_scale-k.sun)<1e-5 && abs(got.ambient_scale-k.sky)<1e-5,"%s: takes %v, with %v of the sun and %v of the sky, not %v, %v and %v",k.name,got.loss,got.sun_scale,got.ambient_scale,k.loss,k.sun,k.sky)
    }
    // It never jumps on its way in.
    before:=optics_zoned(own,zones,{0,21,0})
    for i in 1..=100 {
        next:=optics_zoned(own,zones,{0,21-0.05*f32(i),0})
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
        body:=Gpu_Body{to_box=mm.mat4_rows(inverse)}
        body.surface={air,render.media_fill(body.to_box,shape),1,2}
        testing.expectf(t,shape!=.Capsule || abs(body.surface.y-2-c.size.y/c.size.x)<2e-3,"%s: %v tall for its width",c.name,body.surface.y-2)
        room:=room_media(body)
        floor,flooded:=room.air_floor.?
        want,some:=c.air.?
        testing.expectf(t,room.shape==c.shape && flooded==some && (!some || abs(floor-want)<1e-3),"%s: its air from %v",c.name,room.air_floor)
        // Its axis is the y of its box: the ends of the box are where the volume ends.
        end:=r.center+r.axis*(r.half+(r.caps?r.radius:0))
        local:=(inverse*[4]f32{end.x,end.y,end.z,1}).xyz
        testing.expectf(t,linalg.length(local-{0,0.5,0})<1e-3,"%s: its end at %v of its box",c.name,local)
    }
    // Filled with water it has no spare: its walls are its own.
    box,_,air:=round_box(volume.revolution(volume.cylinder(2,1),mm.TRANSFORM_IDENTITY),2,false)
    testing.expect(t,box.scale==[3]f32{4,2,4} && air==AIR_WHOLE)
}
