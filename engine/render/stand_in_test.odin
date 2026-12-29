package render

import "core:mem"
import "core:testing"
import "mirai:core"
import gpu "mirai:render"
import mm "mirai:std/math"

// Every entity is drawn once and where it is: by its row, or by the instance
// of the batch that stands in for it while its row is hidden. How many the
// batches draw.
@(private="file")
drawn_once :: proc(t:^testing.T,f:^Sync_Fixture,what:string) -> (standing:int) {
    s:=&f.renderer.scene
    for e,at in f.sync.drawn.entities {
        drawn:=f.sync.drawn.values[at]
        place:=core.at(&f.world.worlds,core.row_of(&f.world.worlds,e)).transform.position
        row:=s.instances[at]
        testing.expectf(t,[3]f32{row.world[0].w,row.world[1].w,row.world[2].w}==place && s.instance_keys[at].object==u64(e),"%s: the row of %v is at %v",what,e,row.world)
        hidden:=row.meta.w&gpu.INSTANCE_FLAG_HIDDEN!=0
        testing.expectf(t,hidden==(drawn.stand_in!=0 || core.has(&f.world.hidden,e)),"%s: the row of %v is hidden: %v",what,e,hidden)
        if drawn.stand_in==0 {continue}
        standing+=1
        // The low half of a handle is its record plus one.
        record:=&s.batch.records[u32(f.sync.stand_ins[drawn.stand_in-1].batch)-1]
        if !testing.expectf(t,record.used && drawn.member<record.count,"%s: the batch of %v is gone",what,e) {continue}
        instance:=(^gpu.Batch_Instance)(&s.indices[record.words+drawn.member*gpu.BATCH_WORDS])^
        testing.expectf(t,instance.position+record.anchor==place && !gpu.batch_instance_hidden(instance),"%s: the batch draws %v at %v",what,e,instance.position+record.anchor)
    }
    // And they draw nothing else.
    shown:=0
    for &record in s.batch.records {
        if !record.used {continue}
        for k in 0..<record.count {shown+=int(s.indices[record.words+k*gpu.BATCH_WORDS+4]!=0)}
    }
    testing.expectf(t,shown==standing,"%s: the batches draw %d instances for %d entities",what,shown,standing)
    return
}

// Entities that stay as they are share a batch once eight of a look are in a
// cell. What changes one gives it its own row in the frame it does, the rest
// stay, and a scene at rest gives the renderer nothing and asks for no memory.
@(test)
entities_that_stay_are_drawn_by_batches_and_leave_them_as_they_change :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    w:=&f.world
    cubes:[24]core.Entity
    // Twenty in a cell, one of them turned, which come over the frames, and four too far from them for a batch of their own.
    for &cube,i in cubes {
        cube=sync_cube(f,f32(i)+1 if i<20 else f32(i)+500)
        if i==1 {
            turned:=core.World_Transform{transform={position={2,0,0},rotation=mm.quat_axis_angle({0.6,0.64,0.48},1.1),scale=1}}
            turned.previous=turned.transform
            core.remove(&w.worlds,cube)
            core.add(&w.worlds,cube,turned)
        }
        if i%4==0 {for _ in 0..<STAND_IN_ROUNDS/2 {sync_frame(f)}}
    }
    settle :: proc(f:^Sync_Fixture) {for _ in 0..<2*STAND_IN_ROUNDS+4 {sync_frame(f)}}
    sync_frame(f)
    testing.expect_value(t,drawn_once(t,f,"at first"),0)
    for _ in 0..<2*STAND_IN_ROUNDS {
        sync_frame(f)
        testing.expect(t,f.renderer.scene.changes.count==0 && !f.renderer.scene.changes.all,"a batch that stands in changes no light")
    }
    testing.expect_value(t,drawn_once(t,f,"at rest"),20)
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator);defer mem.tracking_allocator_destroy(&tracker)
    {
        context.allocator=mem.tracking_allocator(&tracker)
        for _ in 0..<STAND_IN_ROUNDS+8 {testing.expect_value(t,sync_frame(f),0)}
    }
    testing.expect_value(t,tracker.total_allocation_count,i64(0))

    left:=20
    Change :: enum {Moved,Tinted,Hidden,Highlighted,Unshadowed,Kept_Alone,Off}
    for change,i in Change {
        e:=cubes[2+i]
        switch change {
        case .Moved:
            world:=core.edit(&w.worlds,e)
            world.transform.position.y=3
            world.previous=world.transform
        case .Tinted:      core.add(&w.values,e,Material_Values{color={1,0.5,0.25,1}})
        case .Hidden:      core.add(&w.hidden,e,Hidden{})
        case .Highlighted: core.add(&w.highlights,e,Highlight{level=2})
        case .Unshadowed:  core.edit(&w.meshes,e).shadows=false
        case .Kept_Alone:  instance_alone(&f.renderer,instance_of(&f.sync,e))
        case .Off:         core.remove(&w.meshes,e)
        }
        sync_frame(f)
        left-=1
        testing.expectf(t,drawn_once(t,f,"changed")==left,"%v: one leaves its batch",change)
        at:=instance_of(&f.sync,e)
        testing.expectf(t,change==.Off?at<0:f.sync.drawn.values[at].stand_in==0,"%v: it has its own row",change)
        if change==.Moved {testing.expect_value(t,f.renderer.scene.instances[at].world[1].w,3)}
        if change==.Unshadowed {testing.expect(t,f.renderer.scene.instances[at].meta.x&gpu.INSTANCE_UNSHADOWED!=0)}
    }
    settle(f)
    testing.expect_value(t,drawn_once(t,f,"settled"),left)
    // A world row written with the place it had moves nothing.
    core.edit(&w.worlds,cubes[12])
    sync_frame(f)
    testing.expect_value(t,drawn_once(t,f,"written the same"),left)
    // Those that come later make a batch of their own; the last of a batch takes it along.
    more:[STAND_IN_LEAST]core.Entity
    for &e,i in more {e=sync_cube(f,f32(i)+30)}
    settle(f)
    testing.expect_value(t,drawn_once(t,f,"more"),left+len(more))
    batches,_:=gpu.batch_count(&f.renderer)
    testing.expect_value(t,batches,2)
    for e in more {core.remove(&w.meshes,e)}
    sync_frame(f)
    testing.expect_value(t,drawn_once(t,f,"gone"),left)
    batches,_=gpu.batch_count(&f.renderer)
    testing.expect_value(t,batches,1)
    // Another world takes them down, and none is left behind.
    render_release(&f.sync,{},&f.renderer)
    batches,_=gpu.batch_count(&f.renderer)
    testing.expect_value(t,batches,0)
    sync_frame(f)
    testing.expect_value(t,drawn_once(t,f,"again"),0)
    settle(f)
    // The one that moved and the one kept alone are as any other in it.
    testing.expect_value(t,drawn_once(t,f,"again at rest"),left+2)
}
