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
    o:^Outputs,
    model:Imported_Model,
    plan:Model_Write,
    written:Import_Report,   // what its plan and its take record, until they go to the report of o
    arena:mem.Dynamic_Arena, // the memory of the plan
    held:mem.Dynamic_Arena,  // what holds the textures its job builds, from the job system: the model's may not be called from it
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
// clips of Import_Settings.skeleton or with a mesh that fails, it is
// output_model. A take that fails after the call is the error of
// outputs_end.
output_model_ahead :: proc(o:^Outputs,model:^Imported_Model,allocator:=context.allocator) -> (report:Import_Report,error:Error) {
    caller:=context.temp_allocator
    w:=&o.w
    js:=w.options.worker.system
    if js==nil || w.options.settings.skeleton!={} {
        defer model_destroy(model)
        return output_model(o,model,allocator)
    }
    owned:=model^
    model^={}
    // What the jobs hold is let go as soon as it can be, in the order it was given.
    outputs_settle(o,false)
    for len(o.ahead)>=jobs.worker_count(js) {ahead_settle(o,pop_front(&o.ahead))}
    if inputs_error:=model_inputs(o,&owned,caller);inputs_error.code!=.None {
        model_destroy(&owned)
        return {},inputs_error
    }
    a,no_room:=new(Model_Ahead,w.allocator)
    if no_room!=nil {
        model_destroy(&owned)
        return {},error_make(.Write,"%s: no memory for a model of the import",o.source,allocator=caller)
    }
    // One store per value until odin-lang/Odin#7937 (see ODIN_WORKAROUNDS).
    a.model=owned
    a.o,a.worker=o,w.options.worker
    a.after.allocator=w.allocator
    // The source its assets name is that of o.
    a.model.source_size,a.model.source_hash,a.model.version,a.model.stored=o.size,o.hash,o.version,false
    mem.dynamic_arena_init(&a.arena,w.allocator,w.allocator,block_size=1<<20,out_band_size=1<<20)
    mem.dynamic_arena_init(&a.held,js.allocator,js.allocator,block_size=1<<12,out_band_size=1<<12)
    context.temp_allocator=base.dynamic_arena_allocator(&a.arena)
    report_init(&a.written,w.allocator)
    a.written.settings=o.report.settings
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
    if !model_deferrable(plan) {
        // It fails where output_model fails: taken now, after those before it.
        outputs_settle(o,true)
        model_build(w,plan,a.worker)
        if failed:=ahead_take(o,a);failed.code!=.None {
            report_destroy(&report)
            error={failed.code,strings.clone(failed.message,caller)}
            delete(failed.message,w.allocator)
            return {},error
        }
        return report,{}
    }
    run :: proc(a:^Model_Ahead,worker:int) {
        ref:=jobs.worker_ref_at(a.worker,worker)
        context.allocator=ref.system.allocator
        zone:=jobs.worker_zone_begin(ref,"import.ahead")
        defer base.profile_end(zone)
        model_build(&a.o.w,&a.plan,ref,base.dynamic_arena_allocator(&a.held))
    }
    jobs.run(js,a.worker.worker,.Background,run,a,&a.done)
    append(&o.ahead,a)
    return report,{}
}

// Takes the models output_model_ahead gave, in their order: all, waiting for
// their jobs, or else those whose job ended, up to the first that runs.
outputs_settle :: proc(o:^Outputs,all:bool) {
    for len(o.ahead)>0 {
        if !all && jobs.pending(&o.ahead[0].done) {return}
        ahead_settle(o,pop_front(&o.ahead))
    }
}

// ahead_take of a model given before: its failure is that of the outputs.
@(private="file")
ahead_settle :: proc(o:^Outputs,a:^Model_Ahead) {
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
    context.temp_allocator=base.dynamic_arena_allocator(&a.arena)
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
    mem.dynamic_arena_destroy(&a.held)
    mem.dynamic_arena_destroy(&a.arena)
    free(a,o.w.allocator)
}

// Lets go the models output_model_ahead gave without taking them, once their jobs end.
@(private)
ahead_drop :: proc(o:^Outputs) {
    for a in o.ahead {
        jobs.wait(a.worker.system,a.worker.worker,&a.done)
        ahead_free(o,a)
    }
    clear(&o.ahead)
}
