package water

import "core:mem"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:host"
import phys "plugins:physics/runtime"

// The volumes of fluid of vessels on the GPU (phys.Vof_Mode), through water_vof.slang's kernels over copies of
// their fields laid out as phys.Vof_Fixed:
//
// - Gpu_View, in float (water_vof_view): a copy of each grid, taken again whenever the physics makes it again, stepped
//   in the Geometry stage of each frame by the drives of the steps the physics took since the last frame (at most
//   phys.VOF_DRIVES), and the sheet the slosh stage draws its liquid from written from it (vessels_render). Each
//   substep is planned on the GPU from the last, as the float step plans its own (its clock, past the fields): the
//   host records VOF_VIEW_SUBSTEPS of them a step, indirect, and those past the end of the step dispatch nothing.
//   Nothing comes back.
// - Gpu_Synced, in fixed point (water_vof_fixed): phys.Vof_Device_Hook, which the physics calls inside its step
//   with a job: its fields go up, its kernels run on a list of their own (render.compute_now) and set 1 and p come
//   back (render.buffer_read) with the bits of its twin on the CPU (phys vof_device_twin).

@(private,rodata) VOF_VIEW_NAMES := [phys.VOF_GRIDS]string{"vof view 0","vof view 1","vof view 2","vof view 3"}
@(private,rodata) VOF_SHEET_NAMES := [phys.VOF_GRIDS]string{"vof sheet 0","vof sheet 1","vof sheet 2","vof sheet 3"}
@(private) VOF_SYNCED :: render.Buffer_Desc{name="vof synced",size=phys.VOF_FIXED_WORDS*4}
@(private) VOF_SHEET_BYTES :: phys.SHALLOW_CELLS*phys.SHALLOW_CELLS*4
@(private) VOF_GROUP :: 64
// Dispatches of a substep: Predict (with the kinds), two Relax a pass, two Surface, Flux.
@(private) VOF_SUBSTEP_DISPATCHES :: 4+2*30
@(private) VOF_VIEW_SUBSTEPS :: 16 // water_vof.slang VIEW_SUBSTEPS: most a step of the view takes, as phys VOF_SUBSTEPS
@(private) VOF_VIEW_BYTES :: phys.VOF_FIXED_WORDS*4 // the fields and the clock past them
@(private) VOF_CLOCK :: (phys.VOF_FIXED_WORDS-phys.VOF_CLOCK_WORDS)*4 // bytes into a buffer of its clock
@(private) VOF_CLOCK_CORNERS :: VOF_CLOCK+8*4 // of the group counts of a substep the view's clock planned
@(private) VOF_CLOCK_CELLS :: VOF_CLOCK+12*4

// The view's copy of a grid, of its slot.
@(private)
Vof_View_Copy :: struct {
    fluid:phys.Fluid_Handle,
    seen:u64,        // the frame it was last found in
    made:u32,        // phys.Vof_Grid.made of what it holds; with owner, what it was taken from
    owner:u32,
    taken:bool,      // the grid was taken again into rest: it goes up in this frame
    steps:u64,       // drives of the physics it stepped by
    n,m:i32,
    cell:f32,        // m
    half:f32,
    passes:phys.Vof_Passes, // of the grid now
    drives:[phys.VOF_DRIVES]phys.Vof_Drive, // of this frame
    count:int,
    floor:[phys.SHALLOW_CELLS*phys.SHALLOW_CELLS][2]f32,
    rest:^Vof_Rest, // the grid as taken, in the units of the kernels; made with the copy
}

// A grid in the units of the view's kernels: set 0 of its fields and p (floats in cells and s) and its walls.
@(private)
Vof_Rest :: struct {
    set:phys.Vof_Fixed_Set,
    p:[phys.VOF_CELL_COUNT]u32,
    solid:[phys.VOF_CELL_COUNT]u32,
}

@(storage,life="host")
Vof_Gpu :: struct {
    view_pipeline,fixed_pipeline:render.Pipeline,
    views:[phys.VOF_GRIDS]Vof_View_Copy,
    frame:u64,
    fluids:[dynamic]phys.Fluid_Info,
    renderer:^render.Renderer, // of the world, for the hook of Gpu_Synced between frames
    world:core.World_Id,
    job:^phys.Vof_Device_Job,  // the job compute_now records
    synced_steps:int,          // jobs the device took
    timed:bool,                // each kind of kernel timed apart in a frame (vof predict, vof relax, ...): benches
    calls:Vof_Calls,           // of the pass being recorded
}

vof_gpu_free :: proc(state:^Vof_Gpu) {
    for &v in state.views {
        free(v.rest)
        v.rest=nil
    }
    delete(state.fluids)
    state.fluids=nil
    vof_calls_free(&state.calls)
}

// The hook of Gpu_Synced for the next steps of the world: its GPU once the pipeline of water_vof_fixed is made;
// none without a renderer (a server), and its volumes of fluid step on the CPU's twin.
@(step="frame",loops="game editor")
vof_gpu_hook :: proc(state:^Vof_Gpu,hook:^phys.Vof_Device_Hook,app:^host.App,id:core.World_Id) {
    state.renderer,state.world=app.renderer,id
    hook^={}
    if app.renderer==nil {return}
    if state.fixed_pipeline==0 {state.fixed_pipeline=render.stage_pipeline(app.renderer,{stage=.Geometry,shader="water_vof_fixed",name="vof synced"})}
    if state.fixed_pipeline!=0 {hook^={step=vof_synced_step,user=state}}
}

// The copies of the Gpu_View volumes of fluid of the world, stepped and drawn in this frame.
@(step="render",loops="game editor",before="vessels_render")
vof_gpu_render :: proc(state:^Vof_Gpu,physics:core.Ref(phys.Physics_State),app:^host.App,id:core.World_Id) {
    state.frame+=1
    if app.renderer==nil {return}
    far:=f32(1e30)
    total:=phys.fluids_in(physics,{{-far,-far,-far},{far,far,far}},state.fluids[:])
    if total>len(state.fluids) && resize(&state.fluids,total)==nil {total=phys.fluids_in(physics,{{-far,-far,-far},{far,far,far}},state.fluids[:])}
    any_view:=false
    for info in state.fluids[:min(total,len(state.fluids))] {
        if info.desc.shape!=.Vessel || info.desc.motion!=.Vof || info.desc.mode!=.Gpu_View {continue}
        floor:[phys.SHALLOW_CELLS*phys.SHALLOW_CELLS][2]f32
        grid,view,slot,ok:=phys.fluid_vof_view(physics,info.fluid,&floor)
        if !ok || slot<0 || slot>=len(state.views) {continue}
        v:=&state.views[slot]
        if v.rest==nil {
            rest,err:=new(Vof_Rest)
            if err!=nil {continue}
            v.rest,v.made=rest,0
        }
        v.seen,v.fluid,v.floor,v.passes=state.frame,info.fluid,floor,grid.passes
        if v.made!=grid.made || v.owner!=grid.owner || v.n!=i32(grid.n) {
            vof_rest_take(v,grid)
            v.steps=view.steps
        }
        v.count=0
        for s:=max(view.steps,u64(phys.VOF_DRIVES))-u64(phys.VOF_DRIVES);s<view.steps;s+=1 {
            if s<v.steps {continue}
            v.drives[v.count]=view.drives[s%phys.VOF_DRIVES]
            v.count+=1
        }
        v.steps=view.steps
        any_view=true
    }
    for &v,slot in state.views {
        if v.seen==state.frame || v.rest==nil {continue}
        render.buffer_release(app.renderer,id,VOF_VIEW_NAMES[slot])
        render.buffer_release(app.renderer,id,VOF_SHEET_NAMES[slot])
        free(v.rest)
        v={}
    }
    if !any_view {return}
    if state.view_pipeline==0 {state.view_pipeline=render.stage_pipeline(app.renderer,{stage=.Geometry,shader="water_vof_view",name="vof view"})}
    if state.view_pipeline!=0 {render.frame_node(app.renderer,{stage=.Geometry,name="vof view",record=vof_view_record,user=state})}
}

// The sheet buffer the copy of a Gpu_View grid writes, the half width of its grid; false for a fluid with none in
// this frame.
@(private)
vof_view_sheet :: proc(state:^Vof_Gpu,fluid:phys.Fluid_Handle) -> (desc:render.Buffer_Desc,half:f32,ok:bool) {
    if state==nil {return}
    for v,slot in state.views {
        if v.rest!=nil && v.seen==state.frame && v.fluid==fluid {return {VOF_SHEET_NAMES[slot],VOF_SHEET_BYTES},v.half,true}
    }
    return
}

// A grid at rest into the units of the view's kernels: m/s into cells/s, m2/s2 into cells2/s2.
@(private)
vof_rest_take :: proc(v:^Vof_View_Copy,g:^phys.Vof_Grid) {
    v.made,v.owner,v.n,v.m,v.cell,v.half,v.taken=g.made,g.owner,i32(g.n),i32(g.m),g.cell,g.half,true
    r:=v.rest
    speed,pressure:=1/g.cell,1/(g.cell*g.cell)
    for q,at in g.u {r.set.u[at]=transmute(i32)(q*speed)}
    for q,at in g.v {r.set.v[at]=transmute(i32)(q*speed)}
    for q,at in g.w {r.set.w[at]=transmute(i32)(q*speed)}
    for q,at in g.f {r.set.f[at]=transmute(i32)q}
    for q,at in g.p {r.p[at]=transmute(u32)(q*pressure)}
    for q,at in g.solid {r.solid[at]=u32(q)}
}

// What a pass records of a volume of fluid, gathered before it is recorded: each dispatch with its parameters, and
// the names of its timings. The parameters of them all go up once (Vof_Row, a place for a binding each), and each
// dispatch binds its own at slot 1: no upload a dispatch.
@(private) VOF_ROW_BYTES :: 256
@(private) Vof_Row :: struct {params:phys.Vof_Params,_:[VOF_ROW_BYTES-size_of(phys.Vof_Params)]u8}
@(private) Vof_Call :: struct {params:phys.Vof_Params,clocked:render.Buffer_Desc,stamp:string}

@(private)
Vof_Calls :: struct {
    calls:[dynamic]Vof_Call,
    rows:[dynamic]Vof_Row,
    timed:bool,
}

@(private)
vof_calls_free :: proc(c:^Vof_Calls) {
    delete(c.calls)
    delete(c.rows)
    c.calls,c.rows=nil,nil
}

// A dispatch of a kernel over its corners, cells or columns; with a view's buffer, the group counts of the substep
// its clock planned.
@(private)
vof_dispatch :: proc(c:^Vof_Calls,params:phys.Vof_Params,clocked:=render.Buffer_Desc{}) -> bool {
    _,err:=append(&c.calls,Vof_Call{params=params,clocked=clocked})
    return err==nil
}

// From here on, what the GPU takes counts under name in the frame's timings, when they are asked for.
@(private)
vof_stamp :: proc(c:^Vof_Calls,name:string) {
    if c.timed {append(&c.calls,Vof_Call{stamp=name})}
}

// Records what was gathered, and lets it go.
@(private)
vof_calls_run :: proc(pass:^render.Pass,c:^Vof_Calls) -> bool {
    defer {clear(&c.calls);clear(&c.rows)}
    if len(c.calls)==0 {return true}
    for call in c.calls {
        if call.stamp=="" {append(&c.rows,Vof_Row{params=call.params})}
    }
    rows,uploaded:=render.pass_rows_upload(pass,raw_data(c.rows),len(c.rows)*VOF_ROW_BYTES)
    if !uploaded {return false}
    at:=0
    for call in c.calls {
        if call.stamp!="" {
            render.pass_timestamp(pass,call.stamp)
            continue
        }
        own:=rows
        own.ptr=rawptr(uintptr(rows.ptr)+uintptr(at*VOF_ROW_BYTES))
        own.offset,own.size=rows.offset+u64(at*VOF_ROW_BYTES),size_of(phys.Vof_Params)
        at+=1
        if !render.pass_rows(pass,1,own) {return false}
        p:=call.params
        n,m:=u32(p.n),u32(p.m)
        count:u32
        #partial switch p.kernel {
        case .Predict: count=(n+1)*(m+1)*(n+1)
        case .Pour: count=n*n
        case .Columns, .Dry: count=phys.SHALLOW_CELLS*phys.SHALLOW_CELLS
        case .Plan: count=1
        case: count=n*m*n
        }
        if call.clocked.name!="" {
            render.pass_dispatch_indirect(pass,call.clocked,p.kernel==.Predict?VOF_CLOCK_CORNERS:VOF_CLOCK_CELLS)
        } else {
            render.pass_dispatch(pass,(count+VOF_GROUP-1)/VOF_GROUP)
        }
    }
    return true
}

// The kernels of a substep, from set p.from (the view's: of its clock, indirect): the order of phys.Vof_Device_Job.
// Relax: at most `passes`, red then black; those after a pass solved to p.extra[1] return at once.
@(private)
vof_substep_record :: proc(c:^Vof_Calls,params:phys.Vof_Params,passes:i32,clocked:=render.Buffer_Desc{}) -> bool {
    p:=params
    p.colour=0
    vof_stamp(c,"vof predict")
    p.kernel=.Predict;vof_dispatch(c,p,clocked) or_return
    vof_stamp(c,"vof relax")
    p.kernel=.Relax
    for q in 0..<passes {
        p.extra[2]=u32(q)
        p.colour=0;vof_dispatch(c,p,clocked) or_return
        p.colour=1;vof_dispatch(c,p,clocked) or_return
    }
    vof_stamp(c,"vof surface")
    p.kernel=.Surface
    p.colour=0;vof_dispatch(c,p,clocked) or_return
    p.colour=1;vof_dispatch(c,p,clocked) or_return
    p.colour=0
    vof_stamp(c,"vof flux")
    p.kernel=.Flux;vof_dispatch(c,p,clocked) or_return
    return true
}

// The kernels of the substeps of a job, from set params.from.
@(private)
vof_substeps_record :: proc(c:^Vof_Calls,params:phys.Vof_Params,substeps,passes:i32) -> bool {
    p:=params
    from:=p.from
    for s in 0..<substeps {
        p.from=(from+s)%2
        vof_substep_record(c,p,passes) or_return
    }
    return true
}

// The parameters of a view's step: its gravity and push in cells, and the step's length for its clock to plan.
@(private)
vof_view_params :: proc "contextless" (v:^Vof_View_Copy,d:phys.Vof_Drive) -> (params:phys.Vof_Params) {
    bits :: #force_inline proc "contextless" (x:f32) -> i32 {return transmute(i32)x}
    params={n=v.n,m=v.m,gravity=bits(max(d.gravity,1e-3)/v.cell),push={bits(d.push.x/v.cell),bits(d.push.y/v.cell)}}
    params.extra[0]=transmute(u32)d.dt
    // Until solved: VOF_SOLVED out of a cell in cells/s.
    if phys.vof_passes(v.passes,.Gpu_View)==.Until_Solved {params.extra[1]=transmute(u32)(phys.VOF_SOLVED/v.cell)}
    return
}

// The clock of a view at rest: its state in set 0, nothing moving, its liquid up to the top of the grid at most.
@(private)
Vof_Clock :: struct {from,left,step,alpha,fastest,top,ran,passes:u32,corners,cells,_:[4]u32,worst:[32]u32}
#assert(size_of(Vof_Clock)==phys.VOF_CLOCK_WORDS*4)

@(private)
vof_view_record :: proc(pass:^render.Pass,user:rawptr) {
    state:=cast(^Vof_Gpu)user
    if state.view_pipeline==0 || pass.world!=render.world_key(state.world) {return}
    render.pass_timestamp(pass,"vof view")
    for &v,slot in state.views {
        if v.rest==nil || v.seen!=state.frame {continue}
        desc:=render.Buffer_Desc{VOF_VIEW_NAMES[slot],VOF_VIEW_BYTES}
        render.pass_pipeline(pass,state.view_pipeline)
        held,made:=render.pass_buffer(pass,0,desc)
        if !held {continue}
        sheet_held,_:=render.pass_buffer(pass,2,{VOF_SHEET_NAMES[slot],VOF_SHEET_BYTES})
        if !sheet_held || !render.pass_upload(pass,3,&v.floor,size_of(v.floor)) {continue}
        if v.taken || made {
            // Set 0, then p and the walls, which follow both sets.
            clock:=Vof_Clock{top=u32(v.m)}
            if !render.pass_buffer_write(pass,desc,0,&v.rest.set,size_of(v.rest.set)) ||
                !render.pass_buffer_write(pass,desc,2*phys.VOF_SET_WORDS*4,&v.rest.p,size_of(v.rest.p)+size_of(v.rest.solid)) ||
                !render.pass_buffer_write(pass,desc,VOF_CLOCK,&clock,size_of(clock)) {continue}
            v.taken=false
        }
        c:=&state.calls
        c.timed=state.timed
        for d in v.drives[:v.count] {
            params:=vof_view_params(&v,d)
            vof_stamp(c,"vof plan")
            params.kernel,params.colour=.Plan,1
            if !vof_dispatch(c,params) {break}
            params.colour=0
            for s in 0..<VOF_VIEW_SUBSTEPS {
                if s>0 {
                    vof_stamp(c,"vof plan")
                    params.kernel=.Plan
                    if !vof_dispatch(c,params) {break}
                }
                if !vof_substep_record(c,params,30,desc) {break}
            }
            vof_stamp(c,"vof sheet")
            params.kernel,params.colour,params.extra[1]=.Plan,2,0
            vof_dispatch(c,params)
            params.kernel,params.colour,params.extra[0],params.extra[1],params.extra[2],params.extra[3]=.Pour,0,transmute(u32)d.pour[0],transmute(u32)d.pour[1],transmute(u32)d.pour[2],transmute(u32)d.pour[3]
            vof_dispatch(c,params)
        }
        params:=phys.Vof_Params{n=v.n,m=v.m,kernel=.Columns}
        params.extra[0],params.extra[1]=transmute(u32)v.cell,transmute(u32)v.half
        vof_dispatch(c,params)
        params.kernel=.Dry
        vof_dispatch(c,params)
        vof_calls_run(pass,c)
    }
}

// phys.Vof_Device_Hook.step: a job of the physics on the GPU, now.
@(private)
vof_synced_step :: proc(user:rawptr,job:^phys.Vof_Device_Job) -> bool {
    state:=cast(^Vof_Gpu)user
    if state.renderer==nil || state.fixed_pipeline==0 || job.fixed==nil {return false}
    state.job=job
    defer state.job=nil
    // What goes up: the fields of the start and the parameters of each dispatch, each in a place of its own.
    if !render.compute_now(state.renderer,state.world,vof_synced_record,state,vof_synced_staging(job),"vof synced") {return false}
    // Set 1, p, the walls and the clock, one after the other: the step and the passes it ran.
    out:=mem.byte_slice(&job.fixed.sets[1],size_of(phys.Vof_Fixed)-size_of(phys.Vof_Fixed_Set))
    if !render.buffer_read(state.renderer,state.world,VOF_SYNCED,phys.VOF_SET_WORDS*4,out) {return false}
    state.synced_steps+=1
    return true
}

// Bytes a job uploads: the fields of the start, then the parameters of each dispatch, each in a place of its own.
@(private)
vof_synced_staging :: proc "contextless" (job:^phys.Vof_Device_Job) -> u64 {
    return u64(size_of(phys.Vof_Fixed)-size_of(phys.Vof_Fixed_Set))+u64(job.substeps)*VOF_SUBSTEP_DISPATCHES*VOF_ROW_BYTES+4096
}

@(private)
vof_synced_record :: proc(pass:^render.Pass,user:rawptr) {
    state:=cast(^Vof_Gpu)user
    job:=state.job
    render.pass_pipeline(pass,state.fixed_pipeline)
    held,_:=render.pass_buffer(pass,0,VOF_SYNCED)
    if !held {
        pass.failed=true
        return
    }
    if state.timed {render.pass_timestamp(pass,"vof upload")}
    x:=job.fixed
    start:=job.params.from
    walls:=u64(2*phys.VOF_SET_WORDS*4)
    if !render.pass_buffer_write(pass,VOF_SYNCED,u64(start)*phys.VOF_SET_WORDS*4,&x.sets[start],size_of(phys.Vof_Fixed_Set)) ||
        !render.pass_buffer_write(pass,VOF_SYNCED,walls,&x.p,size_of(x.p)+size_of(x.solid)+size_of(x.clock)) {
        pass.failed=true
        return
    }
    c:=&state.calls
    c.timed=state.timed
    if !vof_substeps_record(c,job.params,job.substeps,job.passes) || !vof_calls_run(pass,c) {pass.failed=true}
}

@(step="release")
vof_gpu_release :: proc(state:^Vof_Gpu,renderer:^render.Renderer,id:core.World_Id) {
    for v,slot in state.views {
        if v.rest==nil {continue}
        render.buffer_release(renderer,id,VOF_VIEW_NAMES[slot])
        render.buffer_release(renderer,id,VOF_SHEET_NAMES[slot])
    }
    render.buffer_release(renderer,id,VOF_SYNCED.name)
    vof_gpu_free(state)
}

#assert(size_of(phys.Vof_Params)==64)
