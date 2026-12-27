package terrain

@(require) import "base:runtime"
@(require) import "core:fmt"
@(require) import "core:math"
@(require) import "core:slice"
@(require) import "core:testing"
@(require) import "core:time"
@(require) import "mirai:asset"
@(require) import "mirai:core"
@(require) import "mirai:host"
@(require) import "mirai:std/base"
@(require) import "mirai:std/jobs"

// What a Volume that streams costs: the build of one of its roots, and the
// calls that choose, take and schedule its pieces as a view runs over it, on
// the main thread. Optional: -define:TERRAIN_BENCH=true and one thread.
@(test)
bench_volume_stream :: proc(t:^testing.T) {
    when !TERRAIN_BENCH {return} else {
        testing.set_fail_timeout(t,600*time.Second)
        heap:=runtime.heap_allocator()
        context.allocator=heap
        root:=base.test_folder(t,"terrain")
        id:=base.Asset_Id{371,1}
        SAMPLES :: [3]int{513,129,513}
        source:Source;testing.expect(t,source_make(&source,.Volume,SAMPLES,1,32));defer source_destroy(&source)
        testing.expect(t,grid_prepare(&source.field,{},SAMPLES-1,source.allocator))
        for z in 0..<SAMPLES.z {for y in 0..<SAMPLES.y {for x in 0..<SAMPLES.x {
            height:=60+6*math.sin(f32(x)*0.061)*math.cos(f32(z)*0.053)
            block_set(&source.field,{x,y,z},clamp(f32(y)-height,-3,3))
        }}}
        grid_settle(&source.field,{},SAMPLES-1,source.allocator)
        source.revision=1
        {
            mesh:Chunk_Mesh;chunk_mesh_init(&mesh);defer chunk_mesh_destroy(&mesh)
            q:=quad_of(&source)
            RUNS :: 20
            took:[2]time.Duration
            for _ in 0..<RUNS {
                start:=time.tick_now()
                testing.expect(t,node_build(&source,&q,q.first[q.depth],{},nil,&mesh))
                took[0]+=time.tick_since(start)
                start=time.tick_now()
                testing.expect(t,chunk_render_prepare(&mesh,{renderer=true}))
                took[1]+=time.tick_since(start)
                free_all(context.temp_allocator)
            }
            fmt.printfln("BENCH root of 64 cells: surface and maps %.3f ms, render geometry %.3f ms, %d triangles, %d KB of buffers",time.duration_milliseconds(took[0])/RUNS,time.duration_milliseconds(took[1])/RUNS,len(mesh.geometry.indices)/3,chunk_mesh_bytes(&mesh)>>10)
        }
        types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
        testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source.terrain",root),id,&types),asset.Error.None)
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=65536}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=heap}
        testing.expect(t,jobs.system_init(&app.jobs,{threads=7,allocator=heap}));defer jobs.system_destroy(&app.jobs)
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        fixed:Terrain_Resident;defer terrain_resident_free(&fixed)
        v:Terrain_Visual;defer terrain_visual_free(&v)
        settings:=Terrain_Settings{resident_distance=96,samples=64<<20,chunks=65536}
        view:=core.VIEW_DEFAULT
        view.size={1280,720}
        owner:=core.create(&w.entities)
        core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
        core.add(&w.worlds,owner,core.World_Transform{transform={rotation=1,scale=1}})
        core.add(&w.terrains,owner,Terrain{source=id})
        test_world_settle(&w.w)
        FRAMES :: 600
        times:[FRAMES]f64
        hitch:f64
        for &took,frame in times {
            // 30 m/s, across its diagonal.
            view.position={-190+f32(frame)*0.5,8,-190+f32(frame)*0.5}
            view.cut=false
            source_place(&w,view.position)
            terrain_test_tick(&w,&fixed,&app,{playing=true,dt=1.0/60},view,settings)
            start:=time.tick_now()
            testing.expect(t,test_visual(&v,&w,&app,settings,view))
            took=time.duration_milliseconds(time.tick_since(start))
            // The rest of a frame, in which its other jobs run and the main thread waits for them.
            counter:jobs.Counter
            for _ in 0..<32 {jobs.run(&app.jobs,jobs.OWNER,.Frame,proc(_:rawptr,_:int) {start:=time.tick_now();for time.tick_since(start)<100*time.Microsecond {}},nil,&counter)}
            start=time.tick_now()
            jobs.wait(&app.jobs,jobs.OWNER,&counter)
            waited:=time.duration_milliseconds(time.tick_since(start))
            if frame>0 {hitch=max(hitch,waited)}
            time.sleep(8*time.Millisecond)
        }
        first:=times[0]
        rest:=times[1:]
        slice.sort(rest)
        mean:=f64(0)
        for value in rest {mean+=value}
        stats:=v.resident.stats
        fmt.printfln("BENCH view at 30 m/s: opens in %.2f ms; then a call takes mean %.3f ms, median %.3f, p95 %.3f, max %.3f; the frame jobs of others at most %.2f ms",first,mean/f64(len(rest)),rest[len(rest)/2],rest[len(rest)*95/100],rest[len(rest)-1],hitch)
        fmt.printfln("BENCH   %d built, %d pages read, %d left, visited %d, builds ran %.2f ms on average, %d problems",stats.built,v.data.stats.pages_read,v.data.stats.pages_left,stats.visited,f64(stats.builds.ran_ns)/1e6/f64(max(stats.builds.count,1)),w.problems.count)
    }
}
