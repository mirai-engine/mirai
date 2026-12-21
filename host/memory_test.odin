package host

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:platform"
import "mirai:std/base"
import mm "mirai:std/math"

// What the assets, the content, a UI context and the marks of the Worlds ask
// their allocator for, with the memory ending at each request in turn: the
// call answers that it failed, nothing is left allocated and no asset a World
// names unloads; with memory enough it goes through.
@(test)
host_calls_without_memory_fail_whole :: proc(t:^testing.T) {
    root:=base.test_folder(t,"host-memory")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    vertices:=[3]asset.Vertex{{position={0,0,0},normal=mm.normal_pack({0,1,0})},{position={1,0,0},normal=mm.normal_pack({0,1,0})},{position={0,0,1},normal=mm.normal_pack({0,1,0})}}
    meshes:=[2]base.Asset_Id{{0x6c6f776d,1},{0x6c6f776d,2}}
    for id,i in meshes {
        testing.expect_value(t,mesh_save_test(fmt.tprintf("%s/m%d.mesh",root,i),&types,id,vertices[:],{0,2,1}),asset.Error.None)
    }
    assets:Assets
    if !testing.expect(t,assets_init(&assets,{root=root,capacity=8})) {return}
    defer assets_destroy(&assets)

    info,described:=test_info(t,Marks_World)
    if !described {return}
    defer test_info_destroy(&info)

    Call :: enum {Assets_Init,Content,Ui_Context,Marks}
    for call in Call {
        done,refused:=false,false
        for served in 0..<1024 {
            tracking:mem.Tracking_Allocator
            mem.tracking_allocator_init(&tracking,context.allocator)
            allocation:=World_Create_Allocation{owner=mem.tracking_allocator(&tracking),remaining=max(int)}
            limited:=runtime.Allocator{world_create_allocator,&allocation}
            ok:bool
            switch call {
            case .Assets_Init:
                a:Assets
                allocation.remaining=served
                ok=assets_init(&a,{root=root,capacity=8,allocator=limited})
                allocation.remaining=max(int)
                if ok {assets_destroy(&a)}
            case .Content:
                app:=App{assets=&assets,allocator=limited}
                allocation.remaining=served
                ok=app_content(&app)!=nil
                allocation.remaining=max(int)
                testing.expectf(t,ok==(app.content!=nil),"%d requests served: the content or none",served)
                app_content_destroy(&app)
            case .Ui_Context:
                app:=App{allocator=limited,density=1}
                allocation.remaining=served
                ctx:=app_ui_context_create(&app)
                allocation.remaining=max(int)
                ok=ctx!=nil
                app_ui_context_destroy(&app,ctx)
            case .Marks:
                for id in meshes {_=assets_mesh(&assets,id)}
                app:=App{info=&info,assets=&assets,allocator=limited,seconds=1}
                app.worlds=make([dynamic]World_Slot,limited)
                w:=cast(^Marks_World)app_world_create(&app)
                if !testing.expect(t,w!=nil) {return}
                model:=core.create(&w.entities)
                core.add(&w.models,model,Marks_Model{meshes[0]})
                core.table_settle(&w.models,&w.entities)
                append(&w.held.list,meshes[0])
                allocation.remaining=served
                unloaded:=app_assets_mark(&app,true)
                allocation.remaining=max(int)
                marks:=&app.asset_marks
                ok=marks.info==&info && !marks.pending && len(marks.worlds)==len(app.worlds)
                testing.expectf(t,assets_loaded(&assets,meshes[0]),"%d requests served: what a World names stays loaded",served)
                testing.expectf(t,assets_loaded(&assets,meshes[1])==!ok && unloaded==(ok?1:0),"%d requests served: nothing unloads before every World is marked",served)
                app_world_free(&app,w)
                assets_marks_free(marks)
                delete(app.worlds)
            }
            testing.expectf(t,len(tracking.allocation_map)==0 && len(tracking.bad_free_array)==0,"%v with %d requests served: %d left allocated",call,served,len(tracking.allocation_map))
            mem.tracking_allocator_destroy(&tracking)
            if done=ok;done {break}
            refused=true
        }
        testing.expectf(t,done && refused,"%v: refused without memory, and with it it goes through",call)
    }
}

// A frame says what the allocator of the application gave in it, on any
// thread, the temporary one aside: a frame with nothing to do gives nothing,
// one that allocates each allocation and its bytes.
@(test)
a_frame_counts_what_the_allocator_of_the_application_gave :: proc(t:^testing.T) {
    app,error,_:=app_create({fixed_dt=1.0/60,threads=1})
    if !testing.expectf(t,app!=nil,"no application: %v",error) {return}
    defer app_destroy(app)
    for _ in 0..<4 {testing.expect(t,app_frame(app))}
    testing.expect_value(t,app.stats.allocations,u64(0))
    Case :: struct {count,size:int}
    for c in ([]Case{{0,0},{3,64},{1,4096}}) {
        context.allocator=app.allocator
        testing.expect(t,app_frame_begin(app))
        for _ in 0..<c.count {
            bytes,_:=make([]u8,c.size)
            _,_=make([]u8,8,context.temp_allocator)
            delete(bytes)
        }
        app_frame_end(app)
        testing.expect_value(t,app.stats.allocations,u64(c.count))
        testing.expect_value(t,app.stats.allocated_bytes,u64(c.count*c.size))
    }
}

@(private)
@(test_world)
Memory_World :: struct {
    using world:Test_World,
    time:core.Time,
    frame:core.Frame_Time,
    model:Marks_Model,
    position:i64,
}

// The document, Play copy and mesh go away each cycle. The warmed application
// (including the recorder) stays the same size until it too goes away.
@(test)
stable_ticks_allocate_nothing_and_unloading_returns_to_the_warm_footprint :: proc(t:^testing.T) {
    root:=base.test_folder(t,"memory-cycles")
    if root=="" {return}
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    ID :: base.Asset_Id{0x6d656d,1}
    vertices:=[3]asset.Vertex{{position={0,0,0}},{position={1,0,0}},{position={0,0,1}}}
    for &v in vertices {v.normal=mm.normal_pack({0,1,0})}
    path:=fmt.tprintf("%s/m.mesh",root)
    saved:=mesh_save_test(path,&types,ID,vertices[:],{0,2,1})
    if !testing.expect_value(t,saved,asset.Error.None) {return}
    info,ok:=test_info(t,Memory_World)
    if !ok {return}
    defer test_info_destroy(&info)
    info.steps={{name="move"}}
    info.loops[.Game][.Fixed]=proc(data,_,_,user:rawptr) {
        zone:=profile_step_begin(cast(^App)user,0)
        w:=cast(^Memory_World)data
        w.position+=1 if w.time.tick<32 else -1
        profile_step_end(zone)
    }
    run :: proc(t:^testing.T,app:^App,track:^mem.Tracking_Allocator) {
        context.allocator=app.allocator
        defer app_destroy(app)
        warm:i64
        for cycle in 0..<6 {
            if !testing.expect(t,profile_start(app,66,memory=true)) {return}
            load_open(app,.Scene,"m")
            app_frame_begin(app)
            doc:=cast(^Memory_World)app_world_create(app)
            if !testing.expect(t,doc!=nil) {return}
            doc.model.mesh=ID
            mesh:=assets_mesh(app.assets,ID)
            testing.expect(t,mesh!=nil && !mesh.failed)
            load_ready(app,.Scene,0)
            app_frame_end(app)
            load_open(app,.Play,"m")
            play:=cast(^Memory_World)app_world_create(app)
            if !testing.expect(t,play!=nil && core.world_copy(app.info,play,doc)) {return}
            load_ready(app,.Play,0)
            app_assets_mark(app,true)
            testing.expect(t,assets_loaded(app.assets,ID))
            before:=track.total_allocation_count
            for _ in 0..<64 {
                app_frame_begin(app)
                app_game_frame(app,play,step=true)
                app_frame_end(app)
            }
            testing.expect_value(t,track.total_allocation_count-before,i64(0))
            testing.expect(t,play.position==0 && play.time.tick==64)
            app_world_free(app,play)
            testing.expect(t,app.profiler.memory_world==nil)
            app_world_free(app,doc)
            testing.expect_value(t,app_assets_mark(app,true),1)
            testing.expect(t,!assets_loaded(app.assets,ID) && app_world_count(app)==0)
            testing.expect(t,app_frame(app))
            recording:=profile_recording(app)
            if !testing.expect(t,recording.complete && recording.lost==0) {return}
            loaded:=false
            for z in recording.zones {
                if z.name=="load.asset" && z.allocated_bytes>0 {
                    testing.expect(t,profile_origin(z).activity==.Load)
                    loaded=true
                }
            }
            testing.expect(t,loaded)
            for frame in recording.frames[1:65] {
                testing.expect(t,frame.allocations==0 && frame.allocated_bytes==0)
            }
            if cycle==0 {warm=track.current_memory_allocated}
            testing.expect_value(t,track.current_memory_allocated,warm)
            testing.expect_value(t,len(track.bad_free_array),0)
        }
    }
    for _ in 0..<3 {
        track:mem.Tracking_Allocator
        mem.tracking_allocator_init(&track,context.allocator)
        defer mem.tracking_allocator_destroy(&track)
        track.bad_free_callback=mem.tracking_allocator_bad_free_callback_add_to_array
        app,error,_:=app_create({
            info=&info,assets_root=root,allocator=mem.tracking_allocator(&track),
            fixed_dt=1.0/60,threads=1,
        })
        if !testing.expectf(t,app!=nil,"create: %v",error) {return}
        run(t,app,&track)
        testing.expect_value(t,len(track.bad_free_array),0)
        testing.expect_value(t,len(track.allocation_map),0)
        testing.expect_value(t,track.current_memory_allocated,i64(0))
    }
}

@(test)
a_platform_outlives_the_applications_that_borrow_it :: proc(t:^testing.T) {
    p:^platform.Platform
    defer platform.destroy(p)
    desc:=App_Desc{threads=1,fixed_dt=1.0/60,platform_slot=&p}
    first,error,_:=app_create(desc)
    if !testing.expectf(t,first!=nil,"first application: %v",error) {return}
    testing.expect(t,p!=nil && p==first.platform && p.allocator.data!=&first.counter)
    testing.expect(t,app_frame(first))
    kept:=p
    app_destroy(first)
    bad:=desc
    bad.window=true
    failed,why,_:=app_create(bad)
    testing.expect(t,failed==nil && why==.Platform_Failed)
    second,next_error,_:=app_create(desc)
    if !testing.expectf(t,second!=nil,"second application: %v",next_error) {return}
    defer app_destroy(second)
    testing.expect(t,second.platform==kept && app_frame(second))
}
