package terrain

@(require) import "base:runtime"
@(require) import "core:fmt"
@(require) import "core:os"
@(require) import "core:slice"
@(require) import "core:testing"
@(require) import "core:time"
@(require) import "mirai:core"
@(require) import "mirai:host"
@(require) import "mirai:std/base"
@(require) import "mirai:std/jobs"
@(require) import phys "plugins:physics/runtime"

// A diver at 15 m/s over a paged Volume of a project: what each tick and each
// call of what shows takes on the main thread. Optional:
// -define:TERRAIN_BENCH=true, with the path of a .terrain in TERRAIN_SWIM.
TERRAIN_SWIM :: #config(TERRAIN_SWIM,"")

@(test)
bench_volume_swim :: proc(t:^testing.T) {
    when !TERRAIN_BENCH || TERRAIN_SWIM=="" {return} else {
        testing.set_fail_timeout(t,600*time.Second)
        heap:=runtime.heap_allocator()
        context.allocator=heap
        root:=base.test_folder(t,"terrain")
        bytes,read:=os.read_entire_file(TERRAIN_SWIM,heap)
        if !testing.expect(t,read==nil) {return}
        path:=fmt.tprintf("%s/swim.terrain",root)
        testing.expect(t,os.write_entire_file(path,bytes)==nil)
        delete(bytes)
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=65536}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=heap}
        testing.expect(t,jobs.system_init(&app.jobs,{threads=11,allocator=heap}));defer jobs.system_destroy(&app.jobs)
        probe:Source
        load:=time.tick_now()
        id,loaded:=source_load(&probe,path,&assets.types)
        if !testing.expect(t,loaded) {return}
        fmt.printfln("BENCH %v samples, cell %v m, %d cells a chunk, whole in %.1f ms",probe.samples,probe.cell,probe.chunk_cells,time.duration_milliseconds(time.tick_since(load)))
        half:=-source_origin(&probe)
        source_destroy(&probe)
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        w.settings={bodies=4096,shapes=4096,contacts=4096,joints=1,characters=1,hulls=1,volumes=4096,heightfields=64}
        fixed:Terrain_Resident;defer terrain_resident_free(&fixed)
        v:Terrain_Visual;defer terrain_visual_free(&v)
        settings:=Terrain_Settings{resident_distance=130,collision_distance=80,samples=33554432,chunks=16384}
        view:=core.VIEW_DEFAULT
        view.size={1280,720}
        owner:=core.create(&w.entities)
        core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
        core.add(&w.worlds,owner,core.World_Transform{transform={rotation=1,scale=1}})
        core.add(&w.terrains,owner,Terrain{source=id,solid=true})
        test_world_settle(&w.w)
        FRAMES :: 1500
        fixed_ms,wait_ms,visual_ms:[dynamic]f64
        start_x:=-half.x*0.6
        for frame in 0..<FRAMES {
            began:=time.tick_now()
            p:=[3]f32{start_x+f32(frame)*0.25,half.y*TERRAIN_SWIM_HEIGHT,f32(TERRAIN_SWIM_Z)}
            view.position=p
            view.cut=false
            source_place(&w,p)
            w.simulation.items[0].ahead.x+=15
            w.streaming.items[0].ahead.x+=15
            app.stats.frames+=1
            waited:=fixed.stats.fixed.wait_ns
            start:=time.tick_now()
            test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),&fixed,&app,&w.problems,settings,time={playing=true,tick=u64(frame),dt=1.0/60},view=view,meshes=&w.collision_meshes)
            a:=time.duration_milliseconds(time.tick_since(start))
            wait:=f64(fixed.stats.fixed.wait_ns-waited)/1e6
            test_world_settle(&w.w)
            terrain_test_physics(&w,&app,{playing=true,tick=u64(frame),dt=1.0/60})
            test_world_settle(&w.w)
            start=time.tick_now()
            testing.expect(t,test_visual(&v,&w,&app,settings,view))
            b:=time.duration_milliseconds(time.tick_since(start))
            free_all(context.temp_allocator)
            if frame==0 {fmt.printfln("BENCH opens: fixed %.1f ms, visual %.1f ms",a,b)} else if frame>60 {append(&fixed_ms,a);append(&wait_ms,wait);append(&visual_ms,b)}
            if took:=time.tick_since(began);took<16*time.Millisecond {time.sleep(16*time.Millisecond-took)}
        }
        report :: proc(name:string,values:[]f64) {
            slice.sort(values)
            mean:=f64(0)
            for value in values {mean+=value}
            n:=len(values)
            fmt.printfln("BENCH %s: mean %.3f ms, median %.3f, p95 %.3f, p99 %.3f, max %.3f",name,mean/f64(n),values[n/2],values[n*95/100],values[n*99/100],values[n-1])
        }
        report("terrain_update",fixed_ms[:]);report("  of it waiting",wait_ms[:]);report("terrain_visual",visual_ms[:])
        job :: proc(name:string,j:Terrain_Job_Stats) {fmt.printfln("BENCH   %s: %d jobs, queued %.1f ms, ran %.1f ms, longest %.1f",name,j.count,f64(j.queued_ns)/1e6/f64(max(j.count,1)),f64(j.ran_ns)/1e6/f64(max(j.count,1)),f64(j.longest_ns)/1e6)}
        job("grounds",fixed.stats.grounds);job("builds",v.resident.stats.builds);job("pages",v.resident.stats.pages)
        fmt.printfln("BENCH   %d colliders, %d built, visited %d, %d problems",core.count(&w.grounds),v.resident.stats.built,v.resident.stats.visited,w.problems.count)
        if m:=w.data.memo;m!=nil {fmt.printfln("BENCH   decoded pages: %d read again, %d decoded, %d let go",m.pages.hits,m.pages.misses,m.pages.evictions)}
        for &p in core.problems_list(&w.problems) {fmt.println("   ",core.problem_text(&p))}
    }
}
TERRAIN_SWIM_HEIGHT :: #config(TERRAIN_SWIM_HEIGHT,0.5)
TERRAIN_SWIM_Z :: #config(TERRAIN_SWIM_Z,0)
