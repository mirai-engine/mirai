package importer

import "core:mem"
import "core:slice"
import "core:strings"
import "mirai:std/base"
import "mirai:std/jobs"

// A model output_model_ahead gave: planned, its textures and meshes built
// and put by a job, taken by outputs_settle in the order of the models.
@(private)
Model_Ahead :: struct {
    source:string,
    model:Imported_Model,
    plan:Model_Write,
    written:Import_Report,   // what its plan and its take record, until they go to the report of o
    arena:mem.Dynamic_Arena, // the memory of the plan
    options:Import_Options,
    worker:jobs.Worker_Ref,  // of the thread of the writer
    done:jobs.Counter,
    after:[dynamic]string,   // the warnings given after it (output_warn), in the allocator of the report of o
}

// output_model of a model whose textures and meshes are built and put in the
// store by a job of the job system of the import while the caller goes on:
// the parts get their ids at once, in the order of the calls, and are taken,
// recorded and their documents written on the caller's thread in the same
// order, by a later call (outputs_settle): the same objects, documents and
// report as output_model. The model is the Outputs' from the call on, which
// destroys it. The report gives the ids of its meshes, materials, skeletons,
// clips and prefab, not those of its images. Without a job system, for the
// clips of Import_Settings.skeleton, it is
// output_model. A take that fails after the call is the error of
// outputs_end.
output_model_ahead :: proc(o:^Outputs,model:^Imported_Model,allocator:=context.allocator) -> (report:Import_Report,error:Error) {
    caller:=context.temp_allocator
    w:=&o.w
    js:=w.options.worker.system
    if _,onto:=settings_skeleton(w.options.settings);js==nil || onto {
        defer model_destroy(model)
        return output_model(o,model,allocator)
    }
    owned:=model^
    model^={}
    defer model_destroy(&owned)
    if error=model_basis_validate(&owned,caller);error.code!=.None {return}
    // Overlap decoding the next model with one pending write.
    outputs_settle(o,true)
    if o.failure.code!=.None {
        return {},error_make(o.failure.code,"%s",o.failure.message,allocator=caller)
    }
    a,no_room:=new(Model_Ahead,w.allocator)
    if no_room!=nil {
        return {},error_make(.Write,"%s: no memory for a model of the import",o.source,allocator=caller)
    }
    a.source=w.source
    a.model=owned
    owned={}
    a.worker=w.options.worker
    a.after.allocator=w.allocator
    // The source its assets name is that of o.
    a.model.source_size,a.model.source_hash,a.model.version=o.size,o.hash,o.version
    mem.dynamic_arena_init(&a.arena,block_size=1<<20,out_band_size=1<<20)
    context.temp_allocator=mem.dynamic_arena_allocator(&a.arena)
    report_init(&a.written,w.allocator)
    if !model_inputs(o,&a.model) {
        error:=writer_error(w,caller)
        w.error={}
        ahead_free(o,a)
        return {},error
    }
    a.options=w.options
    a.written.settings=o.report.settings
    a.written.settings.scale=a.model.settings.scale
    w.report,w.whole,w.given=&a.written,true,len(w.outputs)
    model_plan(w,&a.model,&a.plan)
    w.report,w.whole,w.given=&o.report,false,0

    plan:=&a.plan
    report_init(&report,allocator)
    report.settings=a.written.settings
    report.mesh_ids=make([]base.Asset_Id,len(a.model.meshes),allocator)
    for &id,i in report.mesh_ids {id=plan.parts[plan.first_mesh+i].id}
    report.material_ids=slice.clone(plan.material_ids,allocator)
    report.skeleton_ids=slice.clone(plan.skeleton_ids,allocator)
    if len(a.model.animations)>0 {report.animation_id=plan.parts[plan.animation].id}
    report.prefab,report.prefab_info=a.written.prefab,a.written.prefab_info
    report.prefab_path=strings.clone(a.written.prefab_path,allocator)
    run :: proc(a:^Model_Ahead,worker:int) {
        ref:=jobs.worker_ref_at(a.worker,worker)
        context.allocator=ref.system.allocator
        zone:=jobs.worker_zone_begin(ref,"import.ahead")
        defer base.profile_end(zone)
        build:=Writer{source=a.source,options=a.options}
        model_build(&build,&a.plan,ref)
    }
    jobs.run(js,a.worker.worker,.Background,run,a,&a.done)
    o.ahead=a
    return report,{}
}

// Takes the pending model when it is ready. all waits for its job.
outputs_settle :: proc(o:^Outputs,all:bool) {
    a:=o.ahead
    if a==nil || !all && jobs.pending(&a.done) {return}
    o.ahead=nil
    failed:=ahead_take(o,a)
    if failed.code==.None {return}
    if o.failure.code==.None {o.failure=failed} else {delete(failed.message,o.w.allocator)}
}

// Waits for the job of a, takes its outputs (model_take) and lets it go. Its
// failure, in the allocator of the writer. After a failure of the outputs, it
// is let go untaken.
@(private="file")
ahead_take :: proc(o:^Outputs,a:^Model_Ahead) -> (failed:Error) {
    w:=&o.w
    jobs.wait(a.worker.system,a.worker.worker,&a.done)
    context.temp_allocator=mem.dynamic_arena_allocator(&a.arena)
    if o.failure.code==.None {
        for warning in a.model.warnings {writer_warn(w,"%s",warning)}
        w.report=&a.written
        ok:=model_take(w,&a.plan)
        w.report=&o.report
        output_merge(o,&a.written)
        if !ok {
            failed=writer_error(w,w.allocator)
            w.error={}
        }
    }
    append(&o.report.warnings,..a.after[:])
    clear(&a.after)
    ahead_free(o,a)
    return
}

@(private="file")
ahead_free :: proc(o:^Outputs,a:^Model_Ahead) {
    plan_meshes_destroy(&a.plan)
    for warning in a.after {delete(warning,o.report.allocator)}
    delete(a.after)
    report_destroy(&a.written)
    model_destroy(&a.model)
    mem.dynamic_arena_destroy(&a.arena)
    free(a,o.w.allocator)
}

// Releases the pending model once its job ends, without taking its outputs.
@(private)
ahead_drop :: proc(o:^Outputs) {
    a:=o.ahead
    if a==nil {return}
    jobs.wait(a.worker.system,a.worker.worker,&a.done)
    ahead_free(o,a)
    o.ahead=nil
}
