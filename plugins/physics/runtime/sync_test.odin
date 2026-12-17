package physics

import "core:mem"
import "core:testing"
import "core:slice"
import "mirai:core"
import "mirai:host"
import render "mirai:engine/render"
import "mirai:std/base"
import "mirai:std/geom"
import "mirai:std/jobs"
import sim "plugins:physics/runtime/sim"
import mm "mirai:std/math"

@(private="file")
Sync_Scene :: struct {holder,free_entity,wall:core.Entity}

// A floor, a stack, a character, and under an entity without a body a wall
// of colliders, a static body, a kinematic one and a dynamic compound, with an
// L of two convex pieces of its own and as a part of the compound.
@(private="file")
sync_scene :: proc(f:^Physics_Test,assets:^host.Assets,pieces:base.Asset_Id) -> (scene:Sync_Scene) {
    f.app.assets=assets
    f.settings={bodies=64,shapes=64,contacts=256,characters=2}
    f.gravity={0,-9.81,0}
    physics_test_box(f,{0,-0.5,0},{20,0.5,20},RIGID_BODY_STATIC)
    for i in 0..<4 {physics_test_box(f,{0,0.5+f32(i)*1.01,0},{0.5,0.5,0.5},RIGID_BODY_DYNAMIC)}
    walker:=core.create(&f.entities)
    core.add(&f.transforms,walker,core.Transform{{4,1,0},1,{1,1,1}})
    core.add(&f.colliders,walker,collider_character())
    core.add(&f.characters,walker,character_default())
    scene.free_entity=core.create(&f.entities)
    core.add(&f.transforms,scene.free_entity,core.Transform{{0,9,0},1,{1,1,1}})
    scene.holder=core.create(&f.entities)
    core.add(&f.transforms,scene.holder,core.Transform{{-6,0,0},1,{1,1,1}})
    under :: proc(f:^Physics_Test,holder:core.Entity,position:[3]f32,rigid:Maybe(Rigid_Body)) -> core.Entity {
        e:=physics_test_box(f,position,{0.4,0.4,0.4},rigid)
        core.add(&f.parents,e,core.Parent{holder,0})
        return e
    }
    scene.wall=under(f,scene.holder,{0,0.4,-3},nil)
    under(f,scene.holder,{0,0.4,3},RIGID_BODY_STATIC)
    under(f,scene.holder,{0,3,0},RIGID_BODY_KINEMATIC)
    compound:=under(f,scene.holder,{2,0.4,0},RIGID_BODY_DYNAMIC)
    under(f,compound,{0,0,1},nil)
    for parent in ([2]core.Entity{scene.holder,compound}) {
        corner:=core.create(&f.entities)
        core.add(&f.transforms,corner,core.Transform{{0,1,-1.5},1,{1,1,1}})
        core.add(&f.colliders,corner,collider_hull())
        core.add(&f.statics,corner,render.Mesh_Renderer{mesh=pieces})
        core.add(&f.parents,corner,core.Parent{parent,0})
    }
    physics_test_settle(f)
    return
}

// The sync of the sealed rows gives the simulation and the rows the sync of
// every body gives, while the editor places and while it plays: a parent
// moved and scaled, a Transform without a body, a collider moved by its own
// row. It goes only through what hangs from what was written.
@(test)
a_sync_of_the_sealed_rows_gives_what_a_sync_of_every_body_gives :: proc(t:^testing.T) {
    tests:=new([2]Physics_Test)
    defer free(tests)
    sealed,whole:=&tests[0],&tests[1]
    if !physics_test_init(t,sealed) {return}
    defer physics_test_destroy(sealed)
    if !physics_test_init(t,whole) {return}
    defer physics_test_destroy(whole)
    whole.whole=true
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root="assets",capacity=8})) {return}
    defer host.assets_destroy(&assets)
    // An L of two boxes.
    corners:[16]geom.Vec3
    for &p,i in corners {p={f32(i&1)*(i<8?0.4:0.2),f32(i>>1&1)*0.2+(i<8?0:0.2),f32(i>>2&1)*0.4}}
    sizes:=[2]u32{8,8}
    triangle:=[3]geom.Vec3{{0,0,0},{1,0,0},{0,0,1}}
    order:=[3]u32{0,2,1}
    pieces,made:=host.assets_mesh_generate(&assets,{positions=triangle[:],indices=order[:]},options={no_lods=true,hull_points=corners[:],hull_sizes=sizes[:]})
    if !testing.expect(t,made) {return}
    scene:=sync_scene(sealed,&assets,pieces)
    _=sync_scene(whole,&assets,pieces)
    for tick in 0..<80 {
        for f in ([2]^Physics_Test{sealed,whole}) {
            if tick%2==0 {
                holder:=core.edit(&f.transforms,scene.holder)
                holder.position.x+=0.05
                holder.rotation=mm.quat_axis_angle({0,1,0},f32(tick)*0.01)
                if tick==40 {holder.scale={1.5,1,1.5}}
            }
            core.edit(&f.transforms,scene.free_entity).position.y=9+f32(tick)*0.1
            if tick==51 {core.edit(&f.transforms,scene.wall).position.y=1}
        }
        // A sync of every body leaves its scratch as it was.
        clear(&sealed.state.sealed)
        if cap(sealed.state.sealed)>0 {append(&sealed.state.sealed,Sealed_Body{})}
        dt:=f32(tick<12?0:1.0/60)
        physics_test_step(sealed,dt)
        physics_test_step(whole,dt)
        if !testing.expectf(t,sim.world_hash(&sealed.state.world)==sim.world_hash(&whole.state.world),"the simulations differ at tick %v",tick) {return}
        testing.expect_value(t,sealed.state.stats,whole.state.stats)
        for row in 0..<core.count(&whole.transforms) {
            e:=core.entity_at(&whole.transforms,row)
            pose,_:=core.get(&sealed.transforms,e)
            if !testing.expectf(t,pose==whole.transforms.values[row],"entity %v differs at tick %v",e,tick) {return}
        }
        if tick>=20 {
            through:=tick%2==0?7:(tick==51?1:0)
            testing.expectf(t,len(sealed.state.sealed)==through,"tick %v went through %v bodies, not %v",tick,len(sealed.state.sealed),through)
        }
    }
    testing.expect(t,sealed.state.stats.teleports>0 && sealed.state.stats.shapes_created>sealed.state.stats.bodies_created)
    testing.expect_value(t,sealed.problems.count,whole.problems.count)
    testing.expect_value(t,sealed.problems.count,0)
    hulls,_:=geometry_budget({&sealed.state},.Hull)
    testing.expect_value(t,hulls,2)
}

// A sync of the rows that changed gives the simulation and the rows a sync of
// every body gives, and goes only through what they reach: a piece of terrain
// that comes, shows another mesh, loses its Collider and goes among meshes
// that only show, a collider that hangs from another entity or from none, a
// body that rides and gets off, a Rigid_Body taken from over its colliders,
// and generated meshes that come and go. An asset that changes where it is
// has every body looked at.
@(test)
a_sync_of_the_changed_rows_gives_what_a_sync_of_every_body_gives :: proc(t:^testing.T) {
    tests:=new([2]Physics_Test)
    defer free(tests)
    changed,whole:=&tests[0],&tests[1]
    if !physics_test_init(t,changed) {return}
    defer physics_test_destroy(changed)
    if !physics_test_init(t,whole) {return}
    defer physics_test_destroy(whole)
    whole.whole=true
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root="assets",capacity=64})) {return}
    defer host.assets_destroy(&assets)
    corners:[16]geom.Vec3
    for &p,i in corners {p={f32(i&1)*(i<8?0.4:0.2),f32(i>>1&1)*0.2+(i<8?0:0.2),f32(i>>2&1)*0.4}}
    sizes:=[2]u32{8,8}
    triangle:=[3]geom.Vec3{{0,0,0},{1,0,0},{0,0,1}}
    order:=[3]u32{0,2,1}
    pieces,made:=host.assets_mesh_generate(&assets,{positions=triangle[:],indices=order[:]},options={no_lods=true,hull_points=corners[:],hull_sizes=sizes[:]})
    if !testing.expect(t,made) {return}
    // A piece of terrain: the mesh it shows, with the heights its Heightfield collider takes.
    ground :: proc(assets:^host.Assets,height:f32) -> base.Asset_Id {
        positions:=[4]geom.Vec3{{0,height,0},{1,height,0},{0,height,1},{1,height,1}}
        indices:=[6]u32{0,2,1,1,2,3}
        heights:=make([]f32,4,context.temp_allocator)
        for &h in heights {h=height}
        field:=host.Assets_Heightfield{heights=heights,columns=2,rows=2,cell={1,1,1}}
        id,_:=host.assets_mesh_generate(assets,{positions=positions[:],indices=indices[:]},options={no_lods=true,heightfield=&field})
        return id
    }
    scenes:[2]Sync_Scene
    Extra :: struct {pieces:[4]core.Entity,shown:[32]core.Entity,compound,part:core.Entity}
    extras:[2]Extra
    meshes:=[5]base.Asset_Id{ground(&assets,0),ground(&assets,0.25),ground(&assets,0.5),ground(&assets,0.75),ground(&assets,1)}
    for f,at in ([2]^Physics_Test{changed,whole}) {
        scenes[at]=sync_scene(f,&assets,pieces)
        f.settings={bodies=64,shapes=128,contacts=256,characters=2,heightfields=16}
        extra:=&extras[at]
        for &e,i in extra.pieces[:3] {
            e=core.create(&f.entities)
            core.add(&f.transforms,e,core.Transform{{20+f32(i)*2,0,20},1,{1,1,1}})
            core.add(&f.statics,e,render.Mesh_Renderer{mesh=meshes[i]})
            core.add(&f.colliders,e,collider_heightfield())
        }
        for &e,i in extra.shown {
            e=core.create(&f.entities)
            core.add(&f.transforms,e,core.Transform{{f32(i),0,-20},1,{1,1,1}})
            core.add(&f.statics,e,render.Mesh_Renderer{mesh=pieces})
        }
        extra.compound=physics_test_box(f,{-12,0.4,0},{0.4,0.4,0.4},RIGID_BODY_DYNAMIC)
        extra.part=physics_test_box(f,{0,0,1},{0.4,0.4,0.4})
        core.add(&f.parents,extra.part,core.Parent{extra.compound,0})
        physics_test_settle(f)
    }
    if !testing.expect(t,scenes[0]==scenes[1] && extras[0]==extras[1]) {return}
    scene,extra:=scenes[0],&extras[0]
    MARK :: Sealed_Body{order=77}
    // Each step: what it writes, and how many entities with a body and links that go the sync goes through; below 0, every body.
    Step :: struct {name:string,write:proc(f:^Physics_Test,scene:Sync_Scene,extra:^Extra,meshes:[]base.Asset_Id,assets:^host.Assets),bodies,gone:int}
    steps:=[?]Step{
        {"nothing is written",proc(f:^Physics_Test,scene:Sync_Scene,extra:^Extra,meshes:[]base.Asset_Id,assets:^host.Assets) {},-2,0},
        {"a piece of terrain comes among meshes that are shown again",proc(f:^Physics_Test,scene:Sync_Scene,extra:^Extra,meshes:[]base.Asset_Id,assets:^host.Assets) {
            e:=core.create(&f.entities)
            extra.pieces[3]=e
            core.add(&f.transforms,e,core.Transform{{26,0,20},1,{1,1,1}})
            core.add(&f.statics,e,render.Mesh_Renderer{mesh=meshes[3]})
            core.add(&f.colliders,e,collider_heightfield())
            for shown in extra.shown {core.edit(&f.statics,shown).shadows=false}
        },1,0},
        {"a piece shows another mesh",proc(f:^Physics_Test,scene:Sync_Scene,extra:^Extra,meshes:[]base.Asset_Id,assets:^host.Assets) {
            core.edit(&f.statics,extra.pieces[0]).mesh=meshes[4]
        },1,0},
        {"a piece loses its Collider and another goes",proc(f:^Physics_Test,scene:Sync_Scene,extra:^Extra,meshes:[]base.Asset_Id,assets:^host.Assets) {
            core.remove(&f.colliders,extra.pieces[1])
            core.destroy(&f.entities,extra.pieces[2])
        },0,2},
        {"a generated mesh no body shows comes and goes",proc(f:^Physics_Test,scene:Sync_Scene,extra:^Extra,meshes:[]base.Asset_Id,assets:^host.Assets) {
            // Once for both worlds: they share the assets.
            if f.whole {return}
            triangle:=[3]geom.Vec3{{0,0,0},{1,0,0},{0,0,1}}
            order:=[3]u32{0,2,1}
            id,_:=host.assets_mesh_generate(assets,{positions=triangle[:],indices=order[:]},options={no_lods=true})
            host.assets_mesh_release(assets,id)
        },0,0},
        {"a collider hangs from nothing",proc(f:^Physics_Test,scene:Sync_Scene,extra:^Extra,meshes:[]base.Asset_Id,assets:^host.Assets) {
            core.remove(&f.parents,scene.wall)
        },1,0},
        {"a collider hangs from a body",proc(f:^Physics_Test,scene:Sync_Scene,extra:^Extra,meshes:[]base.Asset_Id,assets:^host.Assets) {
            core.add(&f.parents,scene.wall,core.Parent{extra.compound,0})
        },1,0},
        {"a body rides, with what hangs from it",proc(f:^Physics_Test,scene:Sync_Scene,extra:^Extra,meshes:[]base.Asset_Id,assets:^host.Assets) {
            core.add(&f.carried,extra.compound,core.Carried{by=scene.holder})
        },3,3},
        {"it gets off",proc(f:^Physics_Test,scene:Sync_Scene,extra:^Extra,meshes:[]base.Asset_Id,assets:^host.Assets) {
            core.remove(&f.carried,extra.compound)
        },3,0},
        {"a Rigid_Body goes from over its colliders",proc(f:^Physics_Test,scene:Sync_Scene,extra:^Extra,meshes:[]base.Asset_Id,assets:^host.Assets) {
            core.remove(&f.rigids,extra.compound)
        },3,0},
        {"a parent moves",proc(f:^Physics_Test,scene:Sync_Scene,extra:^Extra,meshes:[]base.Asset_Id,assets:^host.Assets) {
            core.edit(&f.transforms,extra.compound).position.y=3
        },3,0},
        {"an asset changes where it is",proc(f:^Physics_Test,scene:Sync_Scene,extra:^Extra,meshes:[]base.Asset_Id,assets:^host.Assets) {
            if f.whole {return}
            assets.revision+=1
            assets.structure+=1
        },-1,0},
        {"a piece of terrain comes after it",proc(f:^Physics_Test,scene:Sync_Scene,extra:^Extra,meshes:[]base.Asset_Id,assets:^host.Assets) {
            core.add(&f.colliders,extra.pieces[1],collider_heightfield())
        },1,0},
    }
    for _ in 0..<3 {
        physics_test_step(changed,0)
        physics_test_step(whole,0)
    }
    for step in steps {
        for f,at in ([2]^Physics_Test{changed,whole}) {step.write(f,scene,&extras[at],meshes[:],&assets)}
        clear(&changed.state.sealed)
        if !testing.expect(t,cap(changed.state.sealed)>0) {return}
        append(&changed.state.sealed,MARK)
        physics_test_step(changed,0)
        physics_test_step(whole,0)
        if !testing.expectf(t,sim.world_hash(&changed.state.world)==sim.world_hash(&whole.state.world),"the simulations differ once %s",step.name) {return}
        testing.expect_value(t,changed.state.stats,whole.state.stats)
        testing.expect_value(t,len(changed.state.links.values),len(whole.state.links.values))
        for row in 0..<core.count(&whole.transforms) {
            e:=core.entity_at(&whole.transforms,row)
            pose,_:=core.get(&changed.transforms,e)
            if !testing.expectf(t,pose==whole.transforms.values[row],"entity %v differs once %s",e,step.name) {return}
        }
        sealed:=changed.state.sealed[:]
        untouched:=len(sealed)==1 && sealed[0]==MARK
        if step.bodies<0 {
            testing.expectf(t,untouched,"once %s the sync went through %d entities, not every body or none",step.name,len(sealed))
            continue
        }
        if !testing.expectf(t,!untouched,"once %s the sync went through every body",step.name) {continue}
        bodies,gone:=0,0
        for body,i in sealed {
            again:=false
            for before in sealed[:i] {again||=before.entity==body.entity && (before.order>=SEALED_GONE)==(body.order>=SEALED_GONE)}
            if again {continue}
            if body.order>=SEALED_GONE {gone+=1} else {bodies+=1}
        }
        testing.expectf(t,bodies==step.bodies && gone==step.gone,"once %s the sync went through %d bodies and %d links that go, not %d and %d",step.name,bodies,gone,step.bodies,step.gone)
    }
    testing.expect_value(t,changed.problems.count,whole.problems.count)
    testing.expect_value(t,changed.problems.count,0)
    // And while it plays.
    for tick in 0..<30 {
        for f in ([2]^Physics_Test{changed,whole}) {
            if tick==10 {core.add(&f.rigids,extra.compound,RIGID_BODY_DYNAMIC)}
            if tick==20 {core.destroy(&f.entities,extra.pieces[3])}
        }
        physics_test_step(changed)
        physics_test_step(whole)
        if !testing.expectf(t,sim.world_hash(&changed.state.world)==sim.world_hash(&whole.state.world),"the simulations differ at tick %v of play",tick) {return}
        testing.expect_value(t,changed.state.stats,whole.state.stats)
    }
}

@(private="file")
Back_Scene :: struct {stack:[3]core.Entity,kicked,rider,placed,wall,carried,ghost:core.Entity}

@(private="file")
back_scene :: proc(f:^Physics_Test) -> (scene:Back_Scene) {
    f.settings={bodies=32,shapes=32,contacts=256,characters=2}
    f.gravity={0,-9.81,0}
    physics_test_box(f,{0,-0.5,0},{20,0.5,20},RIGID_BODY_STATIC)
    for &e,i in scene.stack {e=physics_test_box(f,{0,0.5+f32(i)*1.01,0},{0.5,0.5,0.5},RIGID_BODY_DYNAMIC)}
    scene.kicked=physics_test_box(f,{3,0.5,0},{0.5,0.5,0.5},RIGID_BODY_DYNAMIC)
    // A body under a body: its Transform is taken under the one of its parent, as the order of the links leaves it.
    scene.rider=physics_test_box(f,{0,1.2,0},{0.2,0.2,0.2},RIGID_BODY_DYNAMIC)
    core.add(&f.parents,scene.rider,core.Parent{scene.kicked,0})
    scene.placed=physics_test_box(f,{6,0.5,0},{0.5,0.5,0.5},RIGID_BODY_DYNAMIC)
    scene.wall=physics_test_box(f,{-3,1,0},{0.2,1,1})
    // Once carried it keeps its velocity, and pushes the stack.
    scene.carried=physics_test_box(f,{-6,1,0},{0.5,0.5,0.5},RIGID_BODY_KINEMATIC)
    scene.ghost=core.create(&f.entities)
    core.add(&f.transforms,scene.ghost,core.Transform{{3,0.5,0},1,{1,1,1}})
    // While an entity has a target the bodies that move are grouped.
    beacon:=core.create(&f.entities)
    core.add(&f.transforms,beacon,core.Transform{{0,20,0},1,{1,1,1}})
    core.add(&f.replicas,beacon,core.Pose_Target{position={0,20,0},rotation=1,scale={1,1,1}})
    walker:=core.create(&f.entities)
    core.add(&f.transforms,walker,core.Transform{{9,1,0},1,{1,1,1}})
    core.add(&f.colliders,walker,collider_character())
    core.add(&f.characters,walker,character_default())
    physics_test_settle(f)
    return
}

// What a tick does to the bodies besides stepping them; the time of the step.
@(private="file")
back_tick :: proc(f:^Physics_Test,scene:Back_Scene,tick:int) -> (dt:f32) {
    dt=1.0/60
    switch {
    case tick>=40 && tick<70:   move_kinematic(&f.requests,scene.carried,{-6+f32(tick-39)*0.05,1,0})
    case tick==100:
        // Asleep, its center of mass moves.
        collider:=collider_box({0.5,0.5,0.5})
        collider.center={0,0,0.1}
        core.add(&f.colliders,scene.stack[1],collider)
    case tick==120:             set_velocity(&f.requests,scene.placed,{0,2,0})
    // Left at rest while it moves: asleep without a step.
    case tick==125:             core.add(&f.replicas,scene.placed,core.Pose_Target{placed=1,rest=true,position={6,0.5,2},rotation=1,scale={1,1,1}})
    case tick==150:             _=proxy_set(&f.state,scene.ghost,body_of(core.ref(&f.state),scene.kicked))
    case tick>=160 && tick<180: manipulation_target(&f.requests,scene.wall,{-3+f32(tick-159)*0.02,1,0})
    case tick==180:             manipulation_end(&f.requests,scene.wall)
    case tick==210:             set_velocity(&f.requests,scene.kicked,{0,3,0})
    case tick>=260 && tick<280: core.add(&f.replicas,scene.placed,core.Pose_Target{follow=true,placed=1,rest=true,position={6,0.5+f32(tick-259)*0.05,2},rotation=1,scale={1,1,1}})
    case tick==280:             core.remove(&f.replicas,scene.placed)
    case tick==330:             core.add(&f.colliders,scene.stack[1],collider_box({0.5,0.5,0.3}))
    case tick==335:             core.add(&f.rigids,scene.stack[2],RIGID_BODY_STATIC)
    case tick==340:             proxy_remove(&f.state,scene.ghost)
    case tick==345:
        // The editor places a body while nothing is stepped.
        core.edit(&f.transforms,scene.stack[0]).position.x=1
        dt=0
    case tick==350:             apply_impulse(&f.requests,scene.stack[0],{0,2,0})
    case tick==400:             physics_test_place(f,scene.kicked,{3,4,0})
    }
    return
}

@(private="file")
rows_same :: proc(t:^testing.T,a,b:^core.Table($T),what:string,tick:int) -> bool {
    if !testing.expectf(t,core.count(a)==core.count(b),"%v %s rows and %v at tick %v",core.count(a),what,core.count(b),tick) {return false}
    for row in 0..<core.count(a) {
        e:=core.entity_at(a,row)
        if !testing.expectf(t,e==core.entity_at(b,row) && a.values[row]==b.values[row],"the %s of %v differs at tick %v: %v and %v",what,e,tick,a.values[row],b.values[row]) {return false}
    }
    return true
}

// The step brings back the rows of the bodies it moved or woke and of the links something else changed. They
// are the rows a walk of every link brings back, tick by tick: of bodies that fall asleep, that a request, a
// target or a manipulation moves or leaves at rest, that change while asleep or while nothing is stepped, of a
// body under another, of a proxy and of a character.
@(test)
the_rows_of_what_moved_are_those_a_walk_of_every_link_brings_back :: proc(t:^testing.T) {
    tests:=new([2]Physics_Test)
    defer free(tests)
    moved,walked:=&tests[0],&tests[1]
    if !physics_test_init(t,moved) {return}
    defer physics_test_destroy(moved)
    if !physics_test_init(t,walked) {return}
    defer physics_test_destroy(walked)
    scene:=back_scene(moved)
    _=back_scene(walked)
    for tick in 0..<460 {
        dt:f32
        for f in ([2]^Physics_Test{moved,walked}) {
            dt=back_tick(f,scene,tick)
            physics_test_settle(f)
            physics_pose_targets(&f.state,core.read(&f.replicas),&f.transforms,core.read(&f.parents),core.read(&f.rigids),core.read(&f.characters))
            walked.state.touched_all=true
            physics_test_run(f,dt)
            physics_test_settle(f)
        }
        if !testing.expectf(t,sim.world_hash(&moved.state.world)==sim.world_hash(&walked.state.world),"the simulations differ at tick %v",tick) {return}
        if !rows_same(t,&moved.transforms,&walked.transforms,"Transform",tick) || !rows_same(t,&moved.bodies,&walked.bodies,"Motion",tick) || !rows_same(t,&moved.character_states,&walked.character_states,"Character_State",tick) {return}
        if tick==99 {
            asleep:=!sim.body_is_awake(&moved.state.world,body_of(core.ref(&moved.state),scene.stack[2]))
            testing.expect(t,asleep && !moved.state.touched_all && cap(moved.state.touched)>0 && len(moved.state.touched)==0,"the stack sleeps, and no link waits to be written")
        }
    }
    testing.expect_value(t,moved.problems.count,walked.problems.count)
    testing.expect_value(t,moved.problems.count,0)
    testing.expect(t,core.has(&moved.bodies,scene.ghost),"the proxy got the Motion of its body")
}

// A body and a character the simulation has no room for are not tried again while nothing is let go: the
// ticks that move a static collider go only through it. An owned body ended frees room, and the body is made in
// the next tick even with nothing written; a Character taken out frees room for the other.
@(test)
what_has_no_room_waits_until_something_is_let_go :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    f.settings={bodies=3,shapes=8,contacts=16,characters=1}
    character :: proc(f:^Physics_Test,position:[3]f32) -> core.Entity {
        e:=core.create(&f.entities)
        core.add(&f.transforms,e,core.Transform{position,1,{1,1,1}})
        core.add(&f.colliders,e,collider_character())
        core.add(&f.characters,e,character_default())
        return e
    }
    made :: proc(f:^Physics_Test,e:core.Entity,kind:Link_Kind) -> bool {
        l:=link_find(&f.state,e)
        return l!=nil && l.kind==kind
    }
    moved:=physics_test_box(f,{0,0,0},{0.5,0.5,0.5})
    walker:=character(f,{4,1,0})
    physics_test_step(f,0)
    ground:=core.create(&f.entities)
    owned,error:=owned_body_create(&f.state,{7,ground,1},{0,-2,0},1)
    if !testing.expect(t,owned!={} && error==.None) {return}
    box:=physics_test_box(f,{3,0,0},{0.5,0.5,0.5},RIGID_BODY_DYNAMIC)
    other:=character(f,{-4,1,0})
    physics_test_step(f,0)
    if !testing.expect(t,!made(f,box,.Body) && !made(f,other,.Character)) {return}
    before:=sim.world_stats(&f.state.world)
    for tick in 0..<10 {
        core.edit(&f.transforms,moved).position.x=f32(tick+1)*0.1
        physics_test_step(f,0)
    }
    after:=sim.world_stats(&f.state.world)
    testing.expect_value(t,after.body_capacity_exhausted,before.body_capacity_exhausted)
    testing.expect_value(t,after.character_capacity_exhausted,before.character_capacity_exhausted)
    testing.expect_value(t,len(f.state.sealed),1)
    testing.expect(t,owned_body_destroy(&f.state,owned))
    physics_test_step(f,0)
    testing.expect(t,made(f,box,.Body),"the box takes the room of the owned body")
    testing.expect(t,!made(f,other,.Character))
    core.remove(&f.characters,walker)
    core.remove(&f.colliders,walker)
    physics_test_step(f,0)
    testing.expect(t,made(f,other,.Character),"the character takes the room of the one taken out")
}

// A Collider left External, by a Rigid_Body taken out or by its own kind, gives its body and shapes up: the
// shapes are those of its child. Taken out of a falling body, the entity stays where it was, at rest, and its
// child holds its shape on the static world body; a static collider turned External loses its shape.
@(test)
an_external_collider_alone_keeps_no_body :: proc(t:^testing.T) {
    Case :: struct {name:string,rigid:bool}
    cases:=[]Case{{"Rigid_Body taken out",true},{"static collider turned External",false}}
    for c in cases {
        f:=new(Physics_Test)
        defer free(f)
        if !physics_test_init(t,f) {return}
        defer physics_test_destroy(f)
        f.gravity={0,-9.81,0}
        physics_test_box(f,{0,-0.5,0},{20,0.5,20})
        e:=physics_test_box(f,{0,5,0},{0.5,0.5,0.5},c.rigid?RIGID_BODY_DYNAMIC:nil)
        child:=core.NONE
        if c.rigid {
            external:=collider_box({0.5,0.5,0.5});external.kind=.External
            core.add(&f.colliders,e,external)
            child=physics_test_box(f,{},{0.4,0.4,0.4})
            core.add(&f.parents,child,core.Parent{e,0})
        }
        for _ in 0..<10 {physics_test_step(f)}
        before:=sim.world_stats(&f.state.world)
        if c.rigid {
            core.remove(&f.rigids,e)
        } else {
            core.edit(&f.colliders,e).kind=.External
        }
        physics_test_step(f)
        after:=sim.world_stats(&f.state.world)
        kind:=Link_Kind.None
        if l:=link_find(&f.state,e);l!=nil {kind=l.kind}
        testing.expectf(t,kind==.None,"%s: the entity keeps a link of kind %v",c.name,kind)
        if !c.rigid {
            testing.expectf(t,after.shapes==before.shapes-1 && after.bodies==before.bodies,"%s: %v shapes and %v bodies, from %v and %v",c.name,after.shapes,after.bodies,before.shapes,before.bodies)
            continue
        }
        testing.expectf(t,after.bodies==before.bodies-1 && after.shapes==before.shapes,"%s: %v bodies and %v shapes, from %v and %v",c.name,after.bodies,after.shapes,before.bodies,before.shapes)
        held:=link_find(&f.state,child)
        testing.expectf(t,held!=nil && held.kind==.Compound && held.body==f.state.world_body,"%s: the child is not on the world body",c.name)
        motion,_:=core.get(&f.bodies,e)
        testing.expectf(t,motion.linear==0 && motion.angular==0,"%s: the entity keeps the velocity %v",c.name,motion.linear)
        pose:=physics_test_pose(f,e)
        for _ in 0..<30 {physics_test_step(f)}
        testing.expectf(t,physics_test_pose(f,e)==pose,"%s: the entity moves from %v to %v",c.name,pose.position,physics_test_pose(f,e).position)
    }
}

@(test)
spawn_tick_platform_targets_survive_a_full_removal_budget_unless_placed_at_rest :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    f.settings.shapes=BODIES_PER_TICK+2
    floors:[BODIES_PER_TICK]core.Entity
    for &e,i in floors {e=physics_test_box(f,{f32(i)*3,-5,0},{1,0.1,1})}
    physics_test_step(f)
    for e in floors {core.disable(&f.colliders,e)}
    moving:=physics_test_box(f,{},{0.5,0.5,0.5},RIGID_BODY_KINEMATIC)
    reset:=physics_test_box(f,{3,0,0},{0.5,0.5,0.5},RIGID_BODY_KINEMATIC)
    physics_test_settle(f)
    move_kinematic(&f.requests,reset,{3,0.25,0})
    move_kinematic(&f.requests,moving,{0,0.25,0})
    physics_test_place(f,reset,{4,0,0},at_rest=true)
    physics_test_step(f)
    testing.expect_value(t,len(f.state.deferred),1)
    testing.expect_value(t,physics_test_pose(f,moving).position,[3]f32{})
    testing.expect_value(t,physics_test_pose(f,reset).position,[3]f32{4,0,0})
    physics_test_step(f)
    testing.expect_value(t,len(f.state.deferred),0)
    testing.expect(t,abs(physics_test_pose(f,moving).position.y-0.25)<1e-5)
    testing.expect_value(t,physics_test_pose(f,reset).position,[3]f32{4,0,0})
    testing.expect_value(t,f.problems.count,0)
}

@(test)
a_platform_moves_from_its_spawn_place_when_its_mesh_job_finishes :: proc(t:^testing.T) {
    g:=new(Geometry_Test)
    defer free(g)
    if !geometry_test_init(t,g) {return}
    defer jobs.system_destroy(&g.app.jobs)
    defer geometry_test_destroy(g)
    if !testing.expect(t,jobs.system_init(&g.app.jobs,{threads=2})) {return}
    mesh,ok:=geometry_test_mesh(g)
    if !testing.expect(t,ok) {return}
    e:=core.create(&g.entities)
    core.add(&g.transforms,e,core.Transform{rotation=1,scale={1,1,1}})
    core.add(&g.statics,e,render.Mesh_Renderer{mesh=mesh})
    core.add(&g.colliders,e,collider_mesh())
    core.add(&g.rigids,e,RIGID_BODY_KINEMATIC)
    physics_test_settle(&g.f)
    physics_test_place(&g.f,e,{4,0,0})
    move_kinematic(&g.requests,e,{4,0.25,0})
    physics_test_step(&g.f)
    testing.expect_value(t,len(g.state.deferred),1)
    testing.expect_value(t,physics_test_pose(&g.f,e).position,[3]f32{4,0,0})
    for jobs.pending(&g.meshes.counter) {jobs.wait(&g.app.jobs,jobs.OWNER,&g.meshes.counter)}
    physics_test_step(&g.f)
    testing.expect_value(t,len(g.state.deferred),0)
    testing.expect(t,abs(physics_test_pose(&g.f,e).position.y-0.25)<1e-5)
    testing.expect_value(t,g.problems.count,0)
}

// Two moving interiors separate while static collision arrives over three ticks.
// The thin wall arrives on the same tick a fast body reaches it.
@(test)
pending_static_links_keep_the_contacts_and_support_of_a_full_scan_each_tick :: proc(t:^testing.T) {
    tests:=new([2]Physics_Test)
    defer free(tests)
    a,b:=&tests[0],&tests[1]
    decks,riders:[2]core.Entity
    fast,wall,removed,edited:core.Entity
    if !physics_test_init(t,a) {return}
    defer physics_test_destroy(a)
    if !physics_test_init(t,b) {return}
    defer physics_test_destroy(b)
    for &f,index in tests {
        f.whole=index==1
        f.gravity={0,-9.81,0}
        f.settings.shapes=3*BODIES_PER_TICK
        for &deck,i in decks {
            x:=f32(i*2-1)*5
            deck=physics_test_box(&f,{x,-0.25,0},{3,0.25,3},RIGID_BODY_KINEMATIC)
            for side in ([2]f32{-3,3}) {
                rail:=physics_test_box(&f,{side,1,0},{0.1,1,3})
                core.add(&f.parents,rail,core.Parent{deck,0})
            }
            rider:=core.create(&f.entities)
            core.add(&f.transforms,rider,core.Transform{{x,0,0},1,{1,1,1}})
            core.add(&f.colliders,rider,collider_character())
            core.add(&f.characters,rider,character_default())
            riders[i]=rider
        }
        rigid:=RIGID_BODY_DYNAMIC
        rigid.bullet,rigid.gravity_scale=true,0
        fast=physics_test_box(&f,{-1,0,20},{0.1,0.1,0.1},rigid)
    }
    impacts:=0
    for tick in 0..<100 {
        for &f in tests {
            if tick==30 {
                for i in 0..<2*BODIES_PER_TICK+4 {
                    e:=physics_test_box(&f,{f32(i),-20,0},{0.2,0.2,0.2})
                    if i==2 {edited=e}
                    if i==2*BODIES_PER_TICK+3 {removed=e}
                    if i==BODIES_PER_TICK-1 {wall=physics_test_box(&f,{0,0,20},{0.01,2,2})}
                }
            }
            if tick==31 {
                core.destroy(&f.entities,removed)
                core.edit(&f.colliders,edited)^=collider_sphere(0.25)
                set_velocity(&f.requests,fast,{180,0,0})
            }
            if tick>=10 {
                for deck,i in decks {
                    x:=f32(i*2-1)*(5+f32(tick-9)/60)
                    move_kinematic(&f.requests,deck,{x,-0.25,0})
                }
            }
            physics_test_step(&f)
        }
        if !testing.expectf(t,sim.world_hash(&a.state.world)==sim.world_hash(&b.state.world),
            "worlds differ at tick %d",tick) {return}
        testing.expect(t,slice.equal(a.events.contact_begin.items[:],b.events.contact_begin.items[:]))
        testing.expect(t,slice.equal(a.events.contact_end.items[:],b.events.contact_end.items[:]))
        for event in a.events.contact_begin.items {
            if event.collider_a==wall || event.collider_b==wall {
                testing.expect(t,tick==31 && event.impulse>0)
                impacts+=1
            }
        }
        if tick==30 {testing.expect(t,a.state.pending_links && !collider_ready({&a.state},wall))}
        if tick==31 {testing.expect(t,collider_ready({&a.state},wall))}
        if tick>=32 {testing.expect(t,!a.state.pending_links && physics_test_pose(a,fast).position.x<0)}
        if tick>=25 {
            for rider,i in riders {
                ch:=sim.character_state(&a.state.world,link_find(&a.state,rider).character)
                testing.expect(t,.Standing in ch.ground && ch.ground_body==body_of({&a.state},decks[i]))
                dx:=physics_test_pose(a,rider).position.x-physics_test_pose(a,decks[i]).position.x
                testing.expectf(t,abs(dx)<0.05,"rider %d drifted %v at tick %d",i,dx,tick)
            }
        }
    }
    testing.expect_value(t,impacts,1)
    testing.expect_value(t,a.state.full_syncs[.Retry],u64(0))
    testing.expect_value(t,a.problems.count,0)
}

// A zero version sum is a valid first sync. Once sealed, the empty world
// and the same profiled tick with a body both reuse their storage.
@(test)
an_empty_world_seals_at_version_zero_and_reuses_storage_while_profiled :: proc(t:^testing.T) {
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    context.allocator=mem.tracking_allocator(&tracker)
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    p:=&f.app.profiler
    if !testing.expect(t,base.profile_init(&p.profile,{threads=1,zones_per_thread=64})) {return}
    defer base.profile_destroy(&p.profile)
    p.rings_ready,p.requested=true,2
    physics_test_step(f)
    testing.expect_value(t,f.state.synced,u64(0))
    testing.expect_value(t,f.state.full_syncs[.Initial],u64(1))
    testing.expect(t,f.state.sealed_key!=0)
    for setup in 0..<2 {
        if setup==1 {physics_test_box(f,{},{1,1,1},RIGID_BODY_DYNAMIC)}
        for _ in 0..<4 {physics_test_step(f)}
        counts:=f.state.full_syncs
        before:=tracker.total_allocation_count
        for _ in 0..<32 {
            base.profile_frame(&p.profile)
            physics_test_run(f,1.0/60)
        }
        testing.expect_value(t,tracker.total_allocation_count,before)
        testing.expect_value(t,f.state.full_syncs,counts)
    }
    testing.expect_value(t,f.problems.count,0)
}
