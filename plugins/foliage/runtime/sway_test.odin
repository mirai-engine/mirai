package foliage

import "core:testing"
import "mirai:core"
import "mirai:host"
import gpu "mirai:render"
import render "mirai:engine/render"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"

// A world of swaying entities drawn in the scene of a renderer without a device.
@(private="file")
Sway_Fixture :: struct {
    renderer:gpu.Renderer,
    assets:host.Assets,
    app:host.App,
    resident:Foliage_Resident,
    w:Sway_World,
    id:core.World_Id,
    mesh:base.Asset_Id, // what the swaying entities show
    problems:core.Problems,
}

@(private="file")
fixture_init :: proc(t:^testing.T,f:^Sway_Fixture) -> bool {
    f.renderer.allocator=context.allocator
    if !testing.expect(t,gpu.scene_init(&f.renderer)) {return false}
    root:=base.test_folder(t,"foliage-sway")
    if !testing.expect(t,root!="" && host.assets_init(&f.assets,{root=root,capacity=64})) {return false}
    f.app={allocator=context.allocator,renderer=&f.renderer,assets=&f.assets}
    f.id={index=1}
    gpu.scene_world(&f.renderer,render.world_key(f.id))
    f.mesh=piece(f)
    return testing.expect(t,f.mesh!={} && test_world_init(t,&f.w))
}

// A generated mesh of one triangle. The assets have no renderer, which
// needs a device to take a mesh from them: the scene is given it here.
@(private="file")
piece :: proc(f:^Sway_Fixture) -> base.Asset_Id {
    triangle:=[3]geom.Vec3{{0,0,0},{1,0,0},{0,0,1}}
    order:=[3]u32{0,2,1}
    id,made:=host.assets_mesh_generate(&f.assets,{positions=triangle[:],indices=order[:]},options={no_lods=true})
    if !made {return {}}
    corners:=[3]gpu.Mesh_Vertex{{position=triangle[0],normal={0,1,0}},{position=triangle[1],normal={0,1,0}},{position=triangle[2],normal={0,1,0}}}
    handle,added:=gpu.mesh_add(&f.renderer,corners[:],order[:])
    if !added {return {}}
    f.assets.meshes[f.assets.index[id].index].handle=handle
    return id
}

@(private="file")
fixture_destroy :: proc(f:^Sway_Fixture) {
    sways_free(&f.resident)
    delete(f.resident.winds)
    test_world_destroy(&f.w)
    delete(f.app.extras.instances)
    host.assets_destroy(&f.assets)
    gpu.scene_destroy(&f.renderer)
}

@(private="file")
step :: proc(f:^Sway_Fixture) {
    w:=&f.w
    test_world_settle(w)
    clear(&f.app.extras.instances)
    foliage_sway_render(&f.resident,core.read(&w.sways),core.read(&w.meshes),core.read(&w.slots),core.read(&w.values),core.read(&w.worlds),core.read(&w.hidden),core.read(&w.parents),core.read(&w.layers),core.read(&w.elsewhere),core.read(&w.highlights),core.read(&w.outlines),core.ref(&w.hierarchy),core.commands(w,test_world_info(w)),f.id,&f.app,&f.problems)
    test_world_settle(w)
}

@(private="file")
placed :: proc(f:^Sway_Fixture,place:mm.Transform,sway:=FOLIAGE_SWAY_DEFAULT,swaying:=true) -> core.Entity {
    w:=&f.w
    e:=core.create(&w.entities)
    core.add(&w.meshes,e,render.Mesh_Renderer{mesh=f.mesh,shadows=true})
    core.add(&w.worlds,e,core.World_Transform{place,place})
    if swaying {core.add(&w.sways,e,sway)}
    return e
}

@(private="file")
at :: proc "contextless" (x,z:f32,scale:=[3]f32{1,1,1}) -> mm.Transform {return {{x,0,z},1,scale}}

// The batch that draws an entity, as the renderer holds it.
@(private="file")
batch_of :: proc(f:^Sway_Fixture,e:core.Entity) -> (info:gpu.Batch_Info,ok:bool) {
    held:=core.entity_map_get(&f.resident.sways,e)
    if held==nil || held.handle==0 {return}
    for index in 0..<gpu.batch_records(&f.renderer) {
        if found,used:=gpu.batch_info(&f.renderer,index);used && found.handle==held.handle {return found,true}
    }
    return
}

@(private="file")
groups_used :: proc(f:^Sway_Fixture) -> (count:int) {
    for group in f.resident.sway_groups.items {if group.used {count+=1}}
    return
}

// Swaying entities of one look that stand in one square of SWAY_CELL share a
// batch, an instance each, packed; another look, another wind or another
// square is another batch, and one alone in its batch is drawn exactly, as
// its entity. A group left without members lets go of its batch.
@(test)
swaying_entities_of_one_look_share_a_batch_by_square :: proc(t:^testing.T) {
    f:=new(Sway_Fixture);defer free(f)
    if !fixture_init(t,f) {return}
    defer fixture_destroy(f)
    near:=[3]core.Entity{placed(f,at(1,1)),placed(f,at(9,3,{2,3,2})),placed(f,at(40,60))}
    far:=placed(f,at(1,SWAY_CELL+1))
    windy:=placed(f,at(2,2),Foliage_Sway{wind=2})
    below:=placed(f,at(-1,1))
    step(f)
    batches,instances:=gpu.batch_count(&f.renderer)
    testing.expectf(t,batches==4 && instances==6,"%d batches of %d instances",batches,instances)
    testing.expect_value(t,groups_used(f),4)
    shared,drawn:=batch_of(f,near[0])
    if !testing.expect(t,drawn) {return}
    testing.expect(t,shared.count==3 && shared.desc.object_id==0 && shared.desc.basis=={},"three packed instances, of no one entity")
    for e in near {
        info,_:=batch_of(f,e)
        testing.expect(t,info.handle==shared.handle && core.has(&f.w.elsewhere,e))
    }
    for e in ([3]core.Entity{far,windy,below}) {
        info,alone:=batch_of(f,e)
        testing.expectf(t,alone && info.handle!=shared.handle && info.count==1 && info.desc.object_id==u64(e) && info.desc.basis[1,1]==1,"alone in its batch, it is drawn as its entity: %v",info.desc.object_id)
    }
    // One that crosses to the square of another joins its batch; the one it leaves keeps the rest.
    core.edit(&f.w.worlds,near[2])^={at(3,SWAY_CELL+2),at(3,SWAY_CELL+2)}
    step(f)
    shared,_=batch_of(f,near[0])
    joined,_:=batch_of(f,far)
    moved,_:=batch_of(f,near[2])
    testing.expect(t,shared.count==2 && joined.count==2 && moved.handle==joined.handle && joined.desc.object_id==0)
    batches,instances=gpu.batch_count(&f.renderer)
    testing.expectf(t,batches==4 && instances==6,"%d batches of %d instances",batches,instances)
    // What stops swaying leaves, and the last one takes the batch with it.
    for e in ([4]core.Entity{near[0],near[1],windy,below}) {core.remove(&f.w.sways,e)}
    step(f)
    batches,instances=gpu.batch_count(&f.renderer)
    testing.expectf(t,batches==1 && instances==2 && groups_used(f)==1,"%d batches of %d instances in %d groups",batches,instances,groups_used(f))
    testing.expect(t,!core.has(&f.w.elsewhere,near[0]) && core.has(&f.w.elsewhere,far))
    core.destroy(&f.w.entities,far)
    core.destroy(&f.w.entities,near[2])
    step(f)
    batches,_=gpu.batch_count(&f.renderer)
    testing.expect(t,batches==0 && groups_used(f)==0 && len(f.resident.sways.entities)==0)
    testing.expect_value(t,f.problems.count,0)
}

// An entity whose scale no instance of a batch holds, mirrored, tiny or past
// a half float, is drawn by a batch of its own, exactly as its transform
// says; the others near it of its look go on sharing theirs.
@(test)
a_scale_no_instance_holds_is_drawn_by_a_batch_of_its_own :: proc(t:^testing.T) {
    f:=new(Sway_Fixture);defer free(f)
    if !fixture_init(t,f) {return}
    defer fixture_destroy(f)
    a,b:=placed(f,at(1,1)),placed(f,at(3,1,{0.5,2,0.5}))
    scales:=[?][3]f32{{-1,1,1},{1,-2,1},{-3,-3,-3},{1,70000,1},{1,1,1e-6}}
    odd:[len(scales)]core.Entity
    for scale,i in scales {odd[i]=placed(f,at(5+f32(i),1,scale))}
    step(f)
    batches,instances:=gpu.batch_count(&f.renderer)
    testing.expectf(t,batches==1+len(scales) && instances==2+len(scales),"%d batches of %d instances",batches,instances)
    shared,_:=batch_of(f,a)
    other,_:=batch_of(f,b)
    testing.expect(t,shared.count==2 && shared.handle==other.handle)
    for e,i in odd {
        info,drawn:=batch_of(f,e)
        if !testing.expectf(t,drawn && info.count==1 && info.desc.object_id==u64(e),"scale %v has a batch of its own",scales[i]) {continue}
        basis:=[3]f32{info.desc.basis[0,0],info.desc.basis[1,1],info.desc.basis[2,2]}
        testing.expectf(t,basis==scales[i],"scale %v is drawn with %v",scales[i],basis)
    }
    // Scaled as an instance holds it, it joins the others.
    core.edit(&f.w.worlds,odd[0])^={at(5,1),at(5,1)}
    step(f)
    shared,_=batch_of(f,a)
    joined,_:=batch_of(f,odd[0])
    testing.expect(t,shared.count==3 && joined.handle==shared.handle)
    testing.expect_value(t,f.problems.count,0)
    // One no batch draws, flat, is a problem of its own: the others stay drawn.
    flat:=placed(f,at(2,2,{1,0,1}))
    step(f)
    _,drawn:=batch_of(f,flat)
    shared,_=batch_of(f,a)
    testing.expect(t,!drawn && shared.count==3 && f.problems.count==1)
    step(f)
    testing.expect_value(t,f.problems.count,1)
}

// The outline of a swaying entity is of its mesh alone, whatever batch draws
// it with others: that of one with a Highlight, and of those under an
// Outline, and the batch they share stays as it was.
@(test)
an_outline_is_of_its_entity_alone_within_a_shared_batch :: proc(t:^testing.T) {
    f:=new(Sway_Fixture);defer free(f)
    if !fixture_init(t,f) {return}
    defer fixture_destroy(f)
    w:=&f.w
    trees:=[4]core.Entity{placed(f,at(1,1)),placed(f,at(3,1)),placed(f,at(5,1)),placed(f,at(7,1))}
    holder:=core.create(&w.entities)
    core.add(&w.parents,trees[2],core.Parent{holder,0})
    core.add(&w.parents,trees[3],core.Parent{holder,1})
    step(f)
    shared,_:=batch_of(f,trees[0])
    testing.expect_value(t,shared.count,4)
    all:=~render.Highlight_Levels{}
    outlined :: proc(f:^Sway_Fixture,levels:render.Highlight_Levels) -> []render.Instance_Desc {
        w:=&f.w
        // Another set of levels than the frame showed: they are made again.
        f.resident.sway_outlines.stale=true
        sway_outlines(&f.resident,core.read(&w.highlights),core.read(&w.outlines),core.read(&w.parents),levels,&f.problems)
        return f.resident.sway_outlines.instances[:]
    }
    testing.expect_value(t,len(outlined(f,all)),0)
    looked:=f.resident.sway_groups.looked
    core.add(&w.highlights,trees[1],render.Highlight{level=1})
    step(f)
    drawn:=outlined(f,all)
    if testing.expect_value(t,len(drawn),1) {
        testing.expect(t,drawn[0].object_id==u64(trees[1]) && drawn[0].outline_only && drawn[0].highlight==1 && drawn[0].transform[3].x==3)
    }
    still,_:=batch_of(f,trees[1])
    batches,instances:=gpu.batch_count(&f.renderer)
    testing.expect(t,still.handle==shared.handle && still.count==4 && batches==1 && instances==4,"the batch they share stays as it was")
    testing.expect_value(t,f.resident.sway_groups.looked,looked)
    // An Outline above reaches what hangs from it, and stops reaching what no longer does.
    core.remove(&w.highlights,trees[1])
    core.add(&w.outlines,holder,render.OUTLINE_DEFAULT)
    step(f)
    testing.expect_value(t,len(outlined(f,all)),2)
    core.remove(&w.parents,trees[3])
    step(f)
    testing.expect(t,!f.resident.sway_outlines.stale || len(f.resident.sway_outlines.instances)==1)
    drawn=outlined(f,all)
    if testing.expect_value(t,len(drawn),1) {testing.expect_value(t,drawn[0].object_id,u64(trees[2]))}
    testing.expect_value(t,f.problems.count,0)
}

// Only the swaying entities the rows written reach are looked at: none for a
// Mesh_Renderer that does not sway shown again, as a piece of terrain, or for
// generated meshes that come and go; one for each that moves or shows another
// mesh; those under an entity hidden or shown, and those under one that hangs
// from another. Assets that change without saying which have every one looked at.
@(test)
only_the_swaying_entities_a_change_reaches_are_looked_at :: proc(t:^testing.T) {
    f:=new(Sway_Fixture);defer free(f)
    if !fixture_init(t,f) {return}
    defer fixture_destroy(f)
    w:=&f.w
    trees:[8]core.Entity
    for &e,i in trees {e=placed(f,at(1+f32(i)*2,1))}
    holder,above:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.parents,holder,core.Parent{above,0})
    core.add(&w.parents,trees[0],core.Parent{holder,0})
    core.add(&w.parents,trees[1],core.Parent{holder,1})
    ground:=placed(f,at(0,0),swaying=false)
    shown:=piece(f)
    test_world_settle(w)
    core.edit(&w.meshes,ground).mesh=shown
    step(f)
    groups:=&f.resident.sway_groups
    count :: proc(f:^Sway_Fixture,e:core.Entity) -> int {
        info,_:=batch_of(f,e)
        return info.count
    }
    testing.expectf(t,count(f,trees[7])==8 && groups.looked==8,"%d drawn after %d looked at",count(f,trees[7]),groups.looked)
    Case :: struct {name:string,write:proc(f:^Sway_Fixture,trees:[]core.Entity,holder,above,ground:core.Entity,shown:^base.Asset_Id),looked,drawn:int}
    cases:=[?]Case{
        {"nothing is written",proc(f:^Sway_Fixture,trees:[]core.Entity,holder,above,ground:core.Entity,shown:^base.Asset_Id) {},0,8},
        {"a piece of terrain shows another mesh and lets go of the one it showed",proc(f:^Sway_Fixture,trees:[]core.Entity,holder,above,ground:core.Entity,shown:^base.Asset_Id) {
            before:=shown^
            shown^=piece(f)
            core.edit(&f.w.meshes,ground).mesh=shown^
            host.assets_mesh_release(&f.assets,before)
        },0,8},
        {"a swaying entity moves",proc(f:^Sway_Fixture,trees:[]core.Entity,holder,above,ground:core.Entity,shown:^base.Asset_Id) {
            core.edit(&f.w.worlds,trees[5])^={at(11,3),at(11,3)}
        },1,8},
        {"a swaying entity shows a generated mesh",proc(f:^Sway_Fixture,trees:[]core.Entity,holder,above,ground:core.Entity,shown:^base.Asset_Id) {
            core.edit(&f.w.meshes,trees[6]).mesh=shown^
        },1,7},
        {"the mesh it shows goes",proc(f:^Sway_Fixture,trees:[]core.Entity,holder,above,ground:core.Entity,shown:^base.Asset_Id) {
            host.assets_mesh_release(&f.assets,shown^)
        },1,7},
        {"what two of them hang from is hidden from above",proc(f:^Sway_Fixture,trees:[]core.Entity,holder,above,ground:core.Entity,shown:^base.Asset_Id) {
            core.add(&f.w.hidden,above,render.Hidden{})
        },2,5},
        {"it shows again",proc(f:^Sway_Fixture,trees:[]core.Entity,holder,above,ground:core.Entity,shown:^base.Asset_Id) {
            core.remove(&f.w.hidden,above)
        },2,7},
        {"one of them hangs from what is hidden",proc(f:^Sway_Fixture,trees:[]core.Entity,holder,above,ground:core.Entity,shown:^base.Asset_Id) {
            core.add(&f.w.hidden,ground,render.Hidden{})
            core.add(&f.w.parents,trees[0],core.Parent{ground,0})
        },1,6},
        {"the assets change without saying which",proc(f:^Sway_Fixture,trees:[]core.Entity,holder,above,ground:core.Entity,shown:^base.Asset_Id) {
            f.assets.structure+=1
        },8,6},
    }
    for c in cases {
        before:=groups.looked
        c.write(f,trees[:],holder,above,ground,&shown)
        step(f)
        testing.expectf(t,int(groups.looked-before)==c.looked,"once %s %d swaying entities were looked at, not %d",c.name,groups.looked-before,c.looked)
        testing.expectf(t,count(f,trees[7])==c.drawn,"once %s the batch draws %d, not %d",c.name,count(f,trees[7]),c.drawn)
    }
    testing.expect(t,core.entity_map_get(&f.resident.sways,trees[6]).group==0 && core.has(&w.elsewhere,trees[6]),"what shows a mesh that is gone waits for it")
    testing.expect_value(t,f.problems.count,0)
}
