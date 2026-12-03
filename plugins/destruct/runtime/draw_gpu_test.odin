package destruct

import "core:math/linalg"
import "core:testing"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi/shared_device"
import "mirai:std/base"
import mm "mirai:std/math"
import phys "plugins:physics/runtime"

// A broken destructible is drawn by destruct_draw: one instance per piece, with the mesh made once for it,
// exactly where the body of the piece is between the last two ticks, tinted and faded by the Material_Values
// of the destructible, and its debris fading out near its end. Whole, or Hidden, it adds none; nor does a
// body that came off whose entity is Hidden. Its Material_Slots do not reach the interior of the pieces.
@(test)
a_broken_destructible_draws_each_piece_on_its_body :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"destruct-draw")
    device:=shared_device.take_or_skip(t,hardware_rt=false)
    if device==nil {return}
    renderer:=new(gpu.Renderer);defer free(renderer)
    settings:=gpu.DEFAULT_SETTINGS;settings.gi_enabled,settings.taa=false,false
    if !testing.expect(t,gpu.renderer_init(renderer,{device=device,width=96,height=64,settings=settings}),renderer.error) {return}
    defer gpu.renderer_destroy(renderer)
    f:Destruct_Test
    if !testing.expect(t,destruct_test_init(t,&f,folder,pieces=3,debris=true)) {return}
    defer destruct_test_destroy(&f)
    // Its pieces are uploaded: the assets have the renderer.
    host.assets_destroy(&f.assets)
    if !testing.expect(t,host.assets_init(&f.assets,{root=folder,renderer=renderer,capacity=32})) {return}
    extras:host.Frame_Extras
    defer host.extras_free(&extras)
    draw :: proc(f:^Destruct_Test,extras:^host.Frame_Extras,alpha:f32) -> []render.Instance_Desc {
        clear(&extras.instances)
        destruct_draw(core.read(&f.states),core.read(&f.meshes),core.read(&f.slots),core.read(&f.tints),core.read(&f.hidden),&f.cache,&f.assets,extras,{alpha=alpha})
        return host.extras_instances(extras)
    }
    config:=authored();config.debris_lifetime=0.3
    e:=destruct_test_entity(&f,config)
    core.add(&f.tints,e,render.Material_Values{color={0.2,0.4,0.6,0.5}})
    destruct_test_tick(&f);destruct_test_tick(&f)
    testing.expect_value(t,len(draw(&f,&extras,1)),0)
    damage(&f.requests,e,{},4,1000)
    destruct_test_tick(&f);destruct_test_tick(&f)
    // Where each body is at the last two ticks: what the frames between them draw.
    Body :: struct {body:phys.Body_Handle,entity:core.Entity,pieces:int,debris:bool,previous,current:phys.Body_Pose,drawn:[3]int}
    bodies:[8]Body
    out:[8]Group_Info
    count:=groups(destruct_test_view(&f),e,out[:])
    if !testing.expect_value(t,count,4) {return}
    infos:[8]Piece_Info
    listed:=min(pieces(destruct_test_view(&f),e,infos[:]),len(infos))
    for group,at in out[:count] {
        bodies[at]={body=group.body,entity=group.entity==core.NONE?e:group.entity,debris=group.debris}
        bodies[at].previous,_=phys.body_pose(core.ref(&f.physics),group.body)
        for piece in infos[:listed] {bodies[at].pieces+=int(piece.body==group.body)}
    }
    destruct_test_tick(&f)
    for &b in bodies[:count] {b.current,_=phys.body_pose(core.ref(&f.physics),b.body)}
    generated:=f.assets.stats.generated
    testing.expect_value(t,generated,listed)
    alphas:=[3]f32{0,0.5,1}
    for alpha,a in alphas {
        instances:=draw(&f,&extras,alpha)
        testing.expect_value(t,len(instances),listed)
        for instance in instances {
            found:=false
            for &b in bodies[:count] {
                pose:=mm.Transform{
                    position=linalg.lerp(b.previous.p,b.current.p,alpha),
                    rotation=mm.quat_nlerp(b.previous.q,b.current.q,alpha),
                    scale={1,1,1},
                }
                want:=mm.transform_matrix(pose)
                same:=true
                for column in 0..<4 {for row in 0..<4 {same&&=abs(instance.transform[row,column]-want[row,column])<1e-4}}
                // The bodies that came off fall alike: the entity a piece is drawn as tells them apart.
                if !same || instance.object_id!=u64(b.entity) {continue}
                found=true
                b.drawn[a]+=1
                testing.expect(t,linalg.length(instance.tint-[3]f32{0.2,0.4,0.6})<1e-6,"the destructible tints its pieces")
                if b.debris {
                    testing.expectf(t,instance.material_values.fade>0.5 && instance.material_values.fade<1,"debris near its end fades more: %v",instance.material_values.fade)
                } else {
                    testing.expectf(t,abs(instance.material_values.fade-0.5)<1e-6,"the destructible fades its pieces: %v",instance.material_values.fade)
                }
                break
            }
            testing.expectf(t,found,"alpha %v: an instance of %v at %v is on no body of that entity",alpha,instance.object_id,instance.transform)
        }
        for b in bodies[:count] {testing.expectf(t,b.drawn[a]==b.pieces,"alpha %v: a body of %v pieces draws %v",alpha,b.pieces,b.drawn[a])}
    }
    testing.expect_value(t,f.assets.stats.generated,generated)
    // The debris ends, and draws no more.
    for _ in 0..<20 {destruct_test_tick(&f)}
    testing.expect_value(t,len(draw(&f,&extras,1)),listed-1)
    // The Material_Slots of the destructible give its own slots, not the interior, the last of the pieces.
    entry:=entry_find(&f.cache,e)
    if !testing.expect(t,entry!=nil && entry.slots==2) {return}
    core.add(&f.slots,e,render.Material_Slots{materials={0={7,1},1={7,2}}})
    test_world_settle(&f.w)
    for instance in draw(&f,&extras,1) {
        testing.expectf(t,instance.slot_materials[0]!=0 && instance.slot_materials[1]==0,"the slots of the destructible reach the pieces as %v and %v",instance.slot_materials[0],instance.slot_materials[1])
    }
    core.remove(&f.slots,e)
    // A body that came off whose entity is Hidden draws none of its pieces.
    for b in bodies[:count] {
        if b.debris || b.entity==e {continue}
        core.add(&f.hidden,b.entity,render.Hidden{})
        test_world_settle(&f.w)
        testing.expect_value(t,len(draw(&f,&extras,1)),listed-1-b.pieces)
        for instance in draw(&f,&extras,1) {testing.expect(t,instance.object_id!=u64(b.entity),"a hidden body is not drawn")}
        core.remove(&f.hidden,b.entity)
        test_world_settle(&f.w)
        break
    }
    core.add(&f.hidden,e,render.Hidden{})
    test_world_settle(&f.w)
    testing.expect_value(t,len(draw(&f,&extras,1)),0)
    testing.expect_value(t,f.problems.count,0)
}
