package terrain

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/jobs"
import phys "plugins:physics/runtime"

// The frame that opens a scene with one terrain of the Landscape in
// TERRAIN_LANDSCAPE, as the editor runs it: the call of the fixed phase and
// the one of the frame phase, then frames until what it wants is built. Of
// each of the first calls, the zones of the main thread and what it counted;
// at the end, what the calls of each phase did, what the jobs cost and the
// longest call. Optional: -define:TERRAIN_BENCH=true; -define:TERRAIN_BENCH_BODY=true
// sets a body on the middle of it, -define:TERRAIN_BENCH_PLAY=true runs it in
// Play, a tick a frame.
@(test)
bench_terrain_open :: proc(t:^testing.T) {
    when !TERRAIN_BENCH {return} else {
        root:=base.test_folder(t,"terrain")
        bytes,read:=os.read_entire_file(TERRAIN_LANDSCAPE,context.allocator)
        if !testing.expect(t,read==nil,"the Landscape of TERRAIN_LANDSCAPE is not there") {return}
        testing.expect(t,os.write_entire_file(fmt.tprintf("%s/Landscape.terrain",root),bytes)==nil)
        delete(bytes)
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=65536}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        // After the job system stopped: no worker records any more.
        defer if app.profiler.rings_ready {base.profile_destroy(&app.profiler.profile)}
        testing.expect(t,jobs.system_init(&app.jobs,{threads=TERRAIN_BENCH_THREADS,allocator=runtime.heap_allocator()}))
        defer jobs.system_destroy(&app.jobs)
        if !testing.expect(t,host.profile_request(&app)) {return}
        base.profile_set_enabled(&app.profiler.profile,true)
        probe:Source
        id,loaded:=source_load(&probe,fmt.tprintf("%s/Landscape.terrain",root),&assets.types)
        if !testing.expect(t,loaded) {return}
        fmt.printfln("Landscape: %v %v samples, cell %v m, %d cells a chunk, %d threads",probe.kind,probe.samples,probe.cell,probe.chunk_cells,TERRAIN_BENCH_THREADS+1)
        cells:=int(probe.chunk_cells)
        middle:=source_origin(&probe)+[3]f32{f32(probe.samples.x),0,f32(probe.samples.z)}*probe.cell*0.5
        floor:=f32(0) // the height of the ground in the middle
        // How far the ground of the root, the coarse grid, stands from that of the chunks, every sample.
        if testing.expect(t,source_coarse_build(&probe)) {
            origin:=source_origin(&probe)
            floor,_,_,_=source_coarse_at(&probe,middle.x,middle.z)
            worst,sum,over:=f32(0),f64(0),0
            for z in 0..<int(probe.samples.z) {for x in 0..<int(probe.samples.x) {
                coarse,_,_,_:=source_coarse_at(&probe,origin.x+f32(x)*probe.cell,origin.z+f32(z)*probe.cell)
                apart:=abs(coarse-grid_get(&probe.field,x,z))
                worst=max(worst,apart);sum+=f64(apart)
                if apart>0.1 {over+=1}
            }}
            count:=int(probe.samples.x)*int(probe.samples.z)
            fmt.printfln("root against chunks: the ground stands %.3f m apart at most, %.4f m on average, over 0.1 m at %.1f %% of the samples",worst,sum/f64(count),100*f64(over)/f64(count))
        }
        {
            ground:Chunk_Mesh;chunk_mesh_init(&ground);defer chunk_mesh_destroy(&ground)
            q:=quad_of(&probe)
            began:=time.tick_now()
            for i in 0..<q.first[1] {testing.expect(t,chunk_ground_build(&probe,chunk_coord(&probe,i),&ground))}
            fmt.printfln("ground: what the %d chunks collide with is read in %.3f ms each on one thread, %d materials",q.first[1],time.duration_milliseconds(time.tick_since(began))/f64(q.first[1]),len(ground.materials))
        }
        source_destroy(&probe)
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer work_wait(&w.data,nil)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        e:=core.create(&w.entities)
        core.add(&w.transforms,e,core.TRANSFORM_IDENTITY)
        core.add(&w.worlds,e,core.World_Transform{transform={rotation=1,scale=1}})
        core.add(&w.terrains,e,Terrain{source=id,solid=true})
        // With TERRAIN_BENCH_BODY, something that stands on the middle of it.
        when TERRAIN_BENCH_BODY {
            body:=core.create(&w.entities)
            core.add(&w.transforms,body,core.TRANSFORM_IDENTITY)
            core.add(&w.worlds,body,core.World_Transform{transform={position=middle+{0,floor+1,0},rotation=1,scale=1}})
            core.add(&w.rigids,body,phys.RIGID_BODY_KINEMATIC)
        }
        test_world_settle(&w.w)
        w.settings={} // the defaults of Physics_Settings
        view:=core.VIEW_DEFAULT
        view.position,view.size=middle+{0,60,0},{1280,720}
        Call :: struct {ms:f64,frame:u64,phase:core.Phase}
        longest:[2]Call
        cursor:u64
        call :: proc(w:^Terrain_Test_World,resident:^Terrain_Resident,app:^host.App,view:core.View,phase:core.Phase) -> f64 {
            start:=time.tick_now()
            test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),resident,app,&w.problems,{},{playing=TERRAIN_BENCH_PLAY,tick=app.stats.frames},{phase=phase},view)
            ms:=time.duration_milliseconds(time.tick_since(start))
            test_world_settle(&w.w)
            return ms
        }
        zones:[256]base.Profile_Zone
        frames:=0
        start:=time.tick_now()
        for ;frames<8000;frames+=1 {
            app.stats.frames=u64(frames)
            for phase,k in ([2]core.Phase{.Fixed,.Frame}) {
                before:=resident.stats
                shown:=len(w.chunks.values)
                ms:=call(&w,&resident,&app,view,phase)
                if ms>longest[k].ms {longest[k]={ms,u64(frames),phase}}
                count,next,_:=host.profile_read(&app,0,cursor,zones[:])
                cursor=next
                given:=(k==0?resident.stats.fixed:resident.stats.visual).colliders-(k==0?before.fixed:before.visual).colliders
                // Past the first frames, a chunk that only takes its samples in its turn is not listed.
                if frames>1 && ms<4 && (given==0 || frames>3) && shown==len(w.chunks.values) {continue}
                fmt.printfln("at %.0f ms, %d pieces show, %d collide, %d built:",time.duration_milliseconds(time.tick_since(start)),len(w.chunks.values),len(w.colliders.values),resident.stats.built)
                now:=k==0?resident.stats.fixed:resident.stats.visual
                was:=k==0?before.fixed:before.visual
                fmt.printfln("frame %d %v: %.3f ms | waited %d jobs %.3f ms | urgent %d in %d rounds | took %d, left %d | published %d meshes, %d vertices, %d indices | %d colliders",
                    frames,phase,ms,now.waited-was.waited,f64(now.wait_ns-was.wait_ns)*1e-6,now.urgent-was.urgent,now.rounds-was.rounds,now.taken-was.taken,now.left-was.left,
                    now.meshes-was.meshes,now.vertices-was.vertices,now.indices-was.indices,now.colliders-was.colliders)
                if now.exact!=was.exact || now.coarse!=was.coarse {
                    fmt.printfln("    ground: %d chunks took every sample, %d pieces the coarse grid",now.exact-was.exact,now.coarse-was.coarse)
                }
                for zone in zones[:count] {
                    if zone.duration<50_000 {continue}
                    fmt.printfln("    %*s%s %.3f ms",2*int(zone.depth),"",zone.name,f64(zone.duration)*1e-6)
                }
            }
            idle:=!work_busy(&w.data,nil)
            for &source in resident.sources {if len(source.pending)>0 || len(source.staged)>0 {idle=false}}
            if idle && frames>1 {break}
            // The jobs of a frame run while the rest of it does: about a frame at 60 Hz.
            time.sleep(8*time.Millisecond)
        }
        stats:=resident.stats
        fmt.printfln("settled in %d frames: %d built, %d meshes, %d colliders, %d problems",frames+1,stats.built,stats.meshes,len(w.colliders.values),w.problems.count)
        for phase,k in ([2]Terrain_Phase_Stats{stats.fixed,stats.visual}) {
            fmt.printfln("%s: %d calls, %d chose | waited %d jobs %.3f ms | urgent %d in %d rounds, %d regions of pages read | took %d, left %d | published %d meshes, %d vertices, %d indices | %d colliders | longest call %.3f ms at frame %d",
                k==0?"fixed":"visual",phase.calls,phase.chosen,phase.waited,f64(phase.wait_ns)*1e-6,phase.urgent,phase.rounds,phase.pages,phase.taken,phase.left,phase.meshes,phase.vertices,phase.indices,phase.colliders,longest[k].ms,longest[k].frame)
        }
        names:=[4]string{"builds","levels","pages","loads"}
        for job,k in ([4]Terrain_Job_Stats{stats.builds,stats.levels,stats.pages,stats.loads}) {
            if job.count==0 {continue}
            n:=f64(job.count)
            fmt.printfln("jobs %s: %d | ran %.1f ms in all, %.3f each, longest %.3f | queued %.3f each | held %.3f each",names[k],job.count,f64(job.ran_ns)*1e-6,f64(job.ran_ns)*1e-6/n,f64(job.longest_ns)*1e-6,f64(job.queued_ns)*1e-6/n,f64(job.held_ns)*1e-6/n)
        }
        exact:=0
        for &source in resident.sources {for ground in source.grounds {if ground.exact {exact+=1}}}
        fmt.printfln("ground: %d chunks took every sample, %d pieces the coarse grid, in %d fixed calls; %d colliders, %d with every sample: %.1f MB of heights and surfaces",
            stats.fixed.exact+stats.visual.exact,stats.fixed.coarse+stats.visual.coarse,stats.fixed.calls,core.count(&w.grounds),exact,f64(exact*((cells+1)*(cells+1)*4+cells*cells))/1e6)
        if job:=stats.grounds;job.count>0 {
            n:=f64(job.count)
            fmt.printfln("jobs grounds: %d | ran %.1f ms in all, %.3f each, longest %.3f | queued %.3f each | held %.3f each",job.count,f64(job.ran_ns)*1e-6,f64(job.ran_ns)*1e-6/n,f64(job.longest_ns)*1e-6,f64(job.queued_ns)*1e-6/n,f64(job.held_ns)*1e-6/n)
        }
        for &p in core.problems_list(&w.problems) {fmt.println("   ",core.problem_text(&p))}
    }
}

TERRAIN_BENCH_THREADS :: #config(TERRAIN_BENCH_THREADS,8)
TERRAIN_BENCH_BODY :: #config(TERRAIN_BENCH_BODY,false)
TERRAIN_BENCH_PLAY :: #config(TERRAIN_BENCH_PLAY,false)
