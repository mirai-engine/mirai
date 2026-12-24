package mirai_physics

import cmath "core:math"

// The volume of fluid of Vof_Mode.Gpu_Synced, in fixed point: the substeps of Minimal (fluid_vof.odin) in integers
// whose every rounding is written out, so a device (World_Desc.vof_device: the water plugin's GPU,
// water_vof.slang) and the CPU's twin here (vof_device_twin) give the same bits; across vendors too, since
// integers have no FMA contraction, no division or sqrt of their own precision and no denormals.
//
// Lengths in cells (dx = 1): F in Q16 (VOF_ONE a full cell), velocities in cells/s in Q16, pressures over the
// density in cells2/s2 in Q8, the substep in s in Q32; products in 64 bits, shifts and divisions round half away
// from zero (vof_q_shift, vof_q_div). Where the float step orders its work over the cells, this one splits it in
// parts that write nothing another reads, which a device runs at once:
//
// 1. Predict: each face from the fields of before the substep (one set of them, written into the other), and the
//    pressure of a wall or a cell under half full the surface's, 0 (the kinds: the faces read no such pressure);
// 2. Relax: up to VOF_ITERATIONS passes, the red cells (i + j + k even) then the black: the cells of a colour share
//    no face. Vof_Passes.Until_Solved stops after the pass whose largest imbalance |D| (before each cell's change,
//    as the float step measures it) is at most VOF_SOLVED in cells/s (params.extra[1]): a largest integer, the same
//    whatever order the cells are taken in. On a device each pass keeps its largest by atomic max, and the passes
//    after a solved one return at once (water_vof.slang); clock[VOF_CLOCK_PASSES] counts the passes run;
// 3. Surface, red then black, in place of vof_surface's order over the cells;
// 4. Flux: each cell gathers what crosses its six faces (vof_through's flux, the same through a face from both
//    sides), from F of before the substep, and is cut back into [0, 1].
//
// The host plans a step from the float grid as it starts (vof_step_fixed): its substeps (a third of a crossing at
// the fastest face then, a quarter of a cell's free fall, Harlow & Welch's bound) and the upwinding, which the float
// step finds again in each substep. Declared: no landings nor clipped volume are counted, and the pour, the walls
// met and the sheet follow in float as in Cpu (vof_settle).

VOF_ONE :: 1<<16
@(private) VOF_FIXED_EMPTY :: i32(7)        // VOF_EMPTY of a cell, up
@(private) VOF_FIXED_HALF :: i32(1<<15)
@(private) VOF_FIXED_NEAREST :: i32(6554)   // VOF_NEAREST
@(private) VOF_FIXED_OMEGA :: i64(111411)   // VOF_OMEGA, Q16

// One set of the fields: a substep reads one and writes the other.
Vof_Fixed_Set :: struct {
    u:[VOF_U]i32,
    v:[VOF_V]i32,
    w:[VOF_U]i32,
    f:[VOF_C]i32,
}

// The fields of a step in fixed point, laid out word for word as a device holds them (water_vof.slang).
Vof_Fixed :: struct {
    sets:[2]Vof_Fixed_Set,
    p:[VOF_C]i32,
    solid:[VOF_C]u32,
    clock:[VOF_CLOCK_WORDS]u32, // the words a device keeps past the fields (water_vof.slang CLOCK_*)
}
VOF_CLOCK_WORDS :: 52 // water_vof.slang CLOCK_WORDS: its clock, and the largest imbalance of each pass (VOF_ITERATIONS) from word 20
VOF_CLOCK_PASSES :: 7 // passes of Relax a step ran, all its substeps

VOF_SET_WORDS :: size_of(Vof_Fixed_Set)/4
VOF_FIXED_WORDS :: size_of(Vof_Fixed)/4

// The kernels of water_vof.slang: those of a substep, and the view's (Pour, Columns, Dry, Plan).
Vof_Kernel :: enum i32 {Predict, Relax, Surface, Flux, Pour, Columns, Dry, Plan}

// What a kernel runs with (water_vof.slang Vof_Params): of the fixed form, its integers; of the view's float one,
// the bits of its floats in step, alpha, gravity and push.
Vof_Params :: struct {
    n,m:i32,
    kernel:Vof_Kernel,
    colour:i32,  // of Surface: the cells of (i + j + k) % 2
    from:i32,    // the set read; the other is written
    step:u32,    // s of a substep, Q32
    alpha:i32,   // of the upwinding (eq. 9), Q16
    gravity:i32, // cells/s2 down, Q16
    push:[2]i32, // cells/s2 the vessel accelerates by across, x and z, Q16
    extra:[6]u32, // of Relax, [1] VOF_SOLVED in cells/s (Q16, or the view's float bits), 0 never stops; of the view's kernels
}
#assert(size_of(Vof_Params)==64)

// A step for a device: from set params.from of fixed (and p, solid and clock), `substeps` substeps, the one s
// reading set (params.from + s) % 2: Predict, Relax (at most `passes`, stopped by params.extra[1]), Surface of colour
// 0 then 1, Flux, each with params of that kernel and set; after them set 1, p, solid and clock, which follow it in
// memory, hold the step.
Vof_Device_Job :: struct {
    fixed:^Vof_Fixed,
    params:Vof_Params,
    substeps,passes:i32,
    grid:i32, // the slot of the grid in its world, 0 to VOF_GRIDS - 1
}

// x / 2^s and a / b (b > 0), rounded half away from zero.
@(private)
vof_q_shift :: #force_inline proc "contextless" (x:i64,s:u32) -> i64 {
    half:=i64(1)<<(s-1)
    return x>=0?(x+half)>>s:-((-x+half)>>s)
}
@(private)
vof_q_div :: #force_inline proc "contextless" (a,b:i64) -> i64 {
    return a>=0?(a+b/2)/b:-((-a+b/2)/b)
}
@(private)
vof_q_sat :: #force_inline proc "contextless" (x:i64) -> i32 {return i32(clamp(x,i64(min(i32)),i64(max(i32))))}

@(private)
vof_q_solid :: #force_inline proc "contextless" (x:^Vof_Fixed,p:^Vof_Params,i,j,k:int) -> bool {
    return i<0 || j<0 || k<0 || i>=int(p.n) || j>=int(p.m) || k>=int(p.n) || x.solid[vof_cell(i,j,k)]!=0
}
@(private)
vof_q_full :: #force_inline proc "contextless" (x:^Vof_Fixed,p:^Vof_Params,f:^[VOF_C]i32,i,j,k:int) -> i32 {
    return vof_q_solid(x,p,i,j,k)?0:f[vof_cell(i,j,k)]
}

// vof_reach in cells, Q16.
@(private)
vof_q_reach :: #force_inline proc "contextless" (f:^[VOF_C]i32,c,nb:int) -> i64 {
    if f[nb]>=VOF_FIXED_HALF {return VOF_ONE}
    return clamp(i64(f[c])-i64(VOF_FIXED_HALF)+i64(f[nb]),i64(VOF_FIXED_NEAREST),VOF_ONE)
}

// vof_gradient in cells/s2, Q16.
@(private)
vof_q_gradient :: #force_inline proc "contextless" (x:^Vof_Fixed,f:^[VOF_C]i32,a,b:int) -> i64 {
    fa,fb:=f[a]>=VOF_FIXED_HALF,f[b]>=VOF_FIXED_HALF
    if fa && fb {return (i64(x.p[b])-i64(x.p[a]))<<8}
    if fa {return -vof_q_div(i64(x.p[a])<<24,vof_q_reach(f,a,b))}
    if fb {return vof_q_div(i64(x.p[b])<<24,vof_q_reach(f,b,a))}
    return 0
}

// eq. 9 on a mesh of cells, Q16.
@(private)
vof_q_upwind :: #force_inline proc "contextless" (speed,behind,here,ahead:i32,alpha:i64) -> i64 {
    dul,dur:=i64(here)-i64(behind),i64(ahead)-i64(here)
    sgn:=speed>0?i64(1):speed<0?i64(-1):0
    return vof_q_shift(i64(speed)*(dul+dur+sgn*vof_q_shift(alpha*(dul-dur),16)),17)
}

@(private)
vof_q_mean :: #force_inline proc "contextless" (a,b,c,d:i32) -> i32 {return vof_q_sat(vof_q_shift(i64(a)+i64(b)+i64(c)+i64(d),2))}

// Predict: the faces u (i, j, k), v (i, j, k) and w (i, j, k) of one corner, i and k to n, j to m.
@(private)
vof_q_predict :: proc "contextless" (x:^Vof_Fixed,p:^Vof_Params,i,j,k:int) #no_bounds_check {
    n,m:=int(p.n),int(p.m)
    src,dst:=&x.sets[p.from],&x.sets[1-p.from]
    f:=&src.f
    alpha,step:=i64(p.alpha),i64(p.step)
    move :: #force_inline proc "contextless" (q:i32,accel,step:i64) -> i32 {return vof_q_sat(i64(q)+vof_q_shift(accel*step,32))}
    if j<m && k<n {
        at:=vof_fu(i,j,k)
        if i<1 || i>=n || vof_q_solid(x,p,i-1,j,k) || vof_q_solid(x,p,i,j,k) {
            dst.u[at]=src.u[at]
        } else if vof_q_full(x,p,f,i-1,j,k)<=VOF_FIXED_EMPTY && vof_q_full(x,p,f,i,j,k)<=VOF_FIXED_EMPTY {
            dst.u[at]=0
        } else {
            u:=src.u[at]
            v:=vof_q_mean(src.v[vof_fv(i-1,j,k)],src.v[vof_fv(i-1,j+1,k)],src.v[vof_fv(i,j,k)],src.v[vof_fv(i,j+1,k)])
            ww:=vof_q_mean(src.w[vof_fw(i-1,j,k)],src.w[vof_fw(i-1,j,k+1)],src.w[vof_fw(i,j,k)],src.w[vof_fw(i,j,k+1)])
            ux:=vof_q_upwind(u,src.u[vof_fu(i-1,j,k)],u,src.u[vof_fu(i+1,j,k)],alpha)
            uy:=vof_q_upwind(v,j>0?src.u[vof_fu(i,j-1,k)]:u,u,j<m-1?src.u[vof_fu(i,j+1,k)]:u,alpha)
            uz:=vof_q_upwind(ww,k>0?src.u[vof_fu(i,j,k-1)]:u,u,k<n-1?src.u[vof_fu(i,j,k+1)]:u,alpha)
            dst.u[at]=move(u,-vof_q_gradient(x,f,vof_cell(i-1,j,k),vof_cell(i,j,k))-i64(p.push.x)-ux-uy-uz,step)
        }
    }
    if i<n && k<n {
        at:=vof_fv(i,j,k)
        if j<1 || j>=m || vof_q_solid(x,p,i,j-1,k) || vof_q_solid(x,p,i,j,k) {
            dst.v[at]=src.v[at]
        } else if vof_q_full(x,p,f,i,j-1,k)<=VOF_FIXED_EMPTY && vof_q_full(x,p,f,i,j,k)<=VOF_FIXED_EMPTY {
            dst.v[at]=0
        } else {
            v:=src.v[at]
            u:=vof_q_mean(src.u[vof_fu(i,j-1,k)],src.u[vof_fu(i+1,j-1,k)],src.u[vof_fu(i,j,k)],src.u[vof_fu(i+1,j,k)])
            ww:=vof_q_mean(src.w[vof_fw(i,j-1,k)],src.w[vof_fw(i,j-1,k+1)],src.w[vof_fw(i,j,k)],src.w[vof_fw(i,j,k+1)])
            vx:=vof_q_upwind(u,i>0?src.v[vof_fv(i-1,j,k)]:v,v,i<n-1?src.v[vof_fv(i+1,j,k)]:v,alpha)
            vy:=vof_q_upwind(v,src.v[vof_fv(i,j-1,k)],v,src.v[vof_fv(i,j+1,k)],alpha)
            vz:=vof_q_upwind(ww,k>0?src.v[vof_fv(i,j,k-1)]:v,v,k<n-1?src.v[vof_fv(i,j,k+1)]:v,alpha)
            dst.v[at]=move(v,-vof_q_gradient(x,f,vof_cell(i,j-1,k),vof_cell(i,j,k))-i64(p.gravity)-vx-vy-vz,step)
        }
    }
    // Kinds: a wall or a cell under half full holds the pressure of the surface, 0.
    if i<n && j<m && k<n {
        c:=vof_cell(i,j,k)
        if x.solid[c]!=0 || f[c]<VOF_FIXED_HALF {x.p[c]=0}
    }
    if i<n && j<m {
        at:=vof_fw(i,j,k)
        if k<1 || k>=n || vof_q_solid(x,p,i,j,k-1) || vof_q_solid(x,p,i,j,k) {
            dst.w[at]=src.w[at]
        } else if vof_q_full(x,p,f,i,j,k-1)<=VOF_FIXED_EMPTY && vof_q_full(x,p,f,i,j,k)<=VOF_FIXED_EMPTY {
            dst.w[at]=0
        } else {
            ww:=src.w[at]
            u:=vof_q_mean(src.u[vof_fu(i,j,k-1)],src.u[vof_fu(i+1,j,k-1)],src.u[vof_fu(i,j,k)],src.u[vof_fu(i+1,j,k)])
            v:=vof_q_mean(src.v[vof_fv(i,j,k-1)],src.v[vof_fv(i,j+1,k-1)],src.v[vof_fv(i,j,k)],src.v[vof_fv(i,j+1,k)])
            wx:=vof_q_upwind(u,i>0?src.w[vof_fw(i-1,j,k)]:ww,ww,i<n-1?src.w[vof_fw(i+1,j,k)]:ww,alpha)
            wy:=vof_q_upwind(v,j>0?src.w[vof_fw(i,j-1,k)]:ww,ww,j<m-1?src.w[vof_fw(i,j+1,k)]:ww,alpha)
            wz:=vof_q_upwind(ww,src.w[vof_fw(i,j,k-1)],ww,src.w[vof_fw(i,j,k+1)],alpha)
            dst.w[at]=move(ww,-vof_q_gradient(x,f,vof_cell(i,j,k-1),vof_cell(i,j,k))-i64(p.push.y)-wx-wy-wz,step)
        }
    }
}

// The velocity out of a cell through one of its sides (VOF_SIDES) in a set, and a push of it outward.
@(private)
vof_q_out :: #force_inline proc "contextless" (s:^Vof_Fixed_Set,i,j,k,side:int) -> i64 {
    switch side {
    case 0: return i64(s.u[vof_fu(i+1,j,k)])
    case 1: return -i64(s.u[vof_fu(i,j,k)])
    case 2: return i64(s.v[vof_fv(i,j+1,k)])
    case 3: return -i64(s.v[vof_fv(i,j,k)])
    case 4: return i64(s.w[vof_fw(i,j,k+1)])
    }
    return -i64(s.w[vof_fw(i,j,k)])
}
@(private)
vof_q_push :: #force_inline proc "contextless" (s:^Vof_Fixed_Set,i,j,k,side:int,out:i64) {
    switch side {
    case 0: s.u[vof_fu(i+1,j,k)]=vof_q_sat(i64(s.u[vof_fu(i+1,j,k)])+out)
    case 1: s.u[vof_fu(i,j,k)]=vof_q_sat(i64(s.u[vof_fu(i,j,k)])-out)
    case 2: s.v[vof_fv(i,j+1,k)]=vof_q_sat(i64(s.v[vof_fv(i,j+1,k)])+out)
    case 3: s.v[vof_fv(i,j,k)]=vof_q_sat(i64(s.v[vof_fv(i,j,k)])-out)
    case 4: s.w[vof_fw(i,j,k+1)]=vof_q_sat(i64(s.w[vof_fw(i,j,k+1)])+out)
    case 5: s.w[vof_fw(i,j,k)]=vof_q_sat(i64(s.w[vof_fw(i,j,k)])-out)
    }
}

// One over-relaxed change of the pressure of a cell at least half full of the colour (vof_relax_pressure): the push
// of its sides is -omega D / sum(w), and the pressure takes the push over the substep. Its |D| before the change.
@(private)
vof_q_relax :: proc "contextless" (x:^Vof_Fixed,p:^Vof_Params,i,j,k,colour:int) -> (imbalance:i64) #no_bounds_check {
    if (i+j+k)%2!=colour {return}
    c:=vof_cell(i,j,k)
    f:=&x.sets[p.from].f
    if x.solid[c]!=0 || f[c]<VOF_FIXED_HALF {return}
    s:=&x.sets[1-p.from]
    ws:[6]i64
    total,divergence:i64
    for d,side in VOF_SIDES {
        ii,jj,kk:=i+d.x,j+d.y,k+d.z
        if vof_q_solid(x,p,ii,jj,kk) {continue}
        ws[side]=vof_q_div(i64(1)<<32,vof_q_reach(f,c,vof_cell(ii,jj,kk)))
        total+=ws[side]
        divergence+=vof_q_out(s,i,j,k,side)
    }
    if total==0 {return}
    imbalance=abs(divergence)
    push:=vof_q_div(-vof_q_shift(VOF_FIXED_OMEGA*divergence,16)<<16,total)
    x.p[c]=vof_q_sat(i64(x.p[c])+vof_q_div(push<<24,i64(p.step)))
    for side in 0..<6 {
        if ws[side]!=0 {vof_q_push(s,i,j,k,side,vof_q_shift(ws[side]*push,16))}
    }
    return
}

// Surface: the sides toward empty cells of a cell of the colour under half full (vof_surface).
@(private)
vof_q_surface :: proc "contextless" (x:^Vof_Fixed,p:^Vof_Params,i,j,k:int) #no_bounds_check {
    if (i+j+k)%2!=int(p.colour) {return}
    c:=vof_cell(i,j,k)
    f:=&x.sets[p.from].f
    if x.solid[c]!=0 || f[c]<=VOF_FIXED_EMPTY || f[c]>=VOF_FIXED_HALF {return}
    s:=&x.sets[1-p.from]
    vacuum:[6]bool
    count:=0
    for d,side in VOF_SIDES {
        ii,jj,kk:=i+d.x,j+d.y,k+d.z
        if ii<0 || jj<0 || kk<0 || ii>=int(p.n) || jj>=int(p.m) || kk>=int(p.n) {continue}
        nb:=vof_cell(ii,jj,kk)
        vacuum[side]=x.solid[nb]==0 && f[nb]<=VOF_FIXED_EMPTY
        if vacuum[side] {count+=1}
    }
    if count==0 || count==6 {return}
    if count==1 {
        rest:=i64(0)
        open:=0
        for side in 0..<6 {
            if vacuum[side] {open=side} else {rest+=vof_q_out(s,i,j,k,side)}
        }
        vof_q_push(s,i,j,k,open,-rest-vof_q_out(s,i,j,k,open))
        return
    }
    for axis in 0..<3 {
        a,b:=2*axis,2*axis+1
        if vacuum[a]==vacuum[b] {continue}
        open,across:=vacuum[a]?a:b,vacuum[a]?b:a
        vof_q_push(s,i,j,k,open,-vof_q_out(s,i,j,k,across)-vof_q_out(s,i,j,k,open))
    }
}

// vof_through in Q16 of a cell, from the F of before the substep.
@(private)
vof_q_through :: proc "contextless" (x:^Vof_Fixed,p:^Vof_Params,f:^[VOF_C]i32,a,b:[3]int,axis:int,speed:i32) -> i64 #no_bounds_check {
    if speed==0 {return 0}
    donor,acceptor:=speed>0?a:b,speed>0?b:a
    back:=donor
    back[axis]+=speed>0?-1:1
    fd,fa:=i64(vof_q_full(x,p,f,donor.x,donor.y,donor.z)),i64(vof_q_full(x,p,f,acceptor.x,acceptor.y,acceptor.z))
    if fd<=i64(VOF_FIXED_EMPTY) {return 0}
    moved:=vof_q_shift(abs(i64(speed))*i64(p.step),32)
    if fd>=VOF_ONE && fa>=VOF_ONE {
        full:=min(moved,VOF_ONE)
        return speed>0?full:-full
    }
    gradient:[3]i64
    for d in 0..<3 {
        hi,lo:=donor,donor
        hi[d]+=1
        lo[d]-=1
        gradient[d]=i64(vof_q_full(x,p,f,hi.x,hi.y,hi.z))-i64(vof_q_full(x,p,f,lo.x,lo.y,lo.z))
    }
    along:=abs(gradient[axis])
    across:=max(abs(gradient[(axis+1)%3]),abs(gradient[(axis+2)%3]))
    use_acceptor:=along>=across || fa<=i64(VOF_FIXED_EMPTY) || i64(vof_q_full(x,p,f,back.x,back.y,back.z))<=i64(VOF_FIXED_EMPTY)
    fad:=use_acceptor?fa:fd
    cf:=max(vof_q_shift((VOF_ONE-fad)*moved,16)-(VOF_ONE-fd),0)
    flux:=min(vof_q_shift(fad*moved,16)+cf,fd)
    return speed>0?flux:-flux
}

// Flux: what crosses the six faces of a cell, gathered, then cut back into [0, 1].
@(private)
vof_q_flux :: proc "contextless" (x:^Vof_Fixed,p:^Vof_Params,i,j,k:int) #no_bounds_check {
    c:=vof_cell(i,j,k)
    src,dst:=&x.sets[p.from],&x.sets[1-p.from]
    if x.solid[c]!=0 {
        dst.f[c]=src.f[c]
        return
    }
    f:=&src.f
    total:=i64(f[c])
    here:=[3]int{i,j,k}
    if !vof_q_solid(x,p,i+1,j,k) {total-=vof_q_through(x,p,f,here,{i+1,j,k},0,dst.u[vof_fu(i+1,j,k)])}
    if !vof_q_solid(x,p,i-1,j,k) {total+=vof_q_through(x,p,f,{i-1,j,k},here,0,dst.u[vof_fu(i,j,k)])}
    if !vof_q_solid(x,p,i,j+1,k) {total-=vof_q_through(x,p,f,here,{i,j+1,k},1,dst.v[vof_fv(i,j+1,k)])}
    if !vof_q_solid(x,p,i,j-1,k) {total+=vof_q_through(x,p,f,{i,j-1,k},here,1,dst.v[vof_fv(i,j,k)])}
    if !vof_q_solid(x,p,i,j,k+1) {total-=vof_q_through(x,p,f,here,{i,j,k+1},2,dst.w[vof_fw(i,j,k+1)])}
    if !vof_q_solid(x,p,i,j,k-1) {total+=vof_q_through(x,p,f,{i,j,k-1},here,2,dst.w[vof_fw(i,j,k)])}
    dst.f[c]=i32(clamp(total,0,VOF_ONE))
}

// The CPU's twin of a device: the kernels of a job in its order, each over its corners or cells, split among the
// jobs of the world by slabs of k (nothing a kernel writes is read by another part of it: the same bits however
// it is split). A pass of Relax keeps the largest imbalance of each slab, and stops as params.extra[1] says.
vof_device_twin :: proc(w:^World,job:^Vof_Device_Job) {
    Twin :: struct {job:^Vof_Device_Job,params:Vof_Params,corners:bool,worst:[VOF_CELLS]i64}
    run :: proc(w:^World,t:^Twin,kernel:Vof_Kernel,colour,from:i32) {
        t.params.kernel,t.params.colour,t.params.from=kernel,colour,from
        t.corners=kernel==.Predict
        n:=int(t.params.n)
        world_parallel(w,t.corners?n+1:n,1,t,proc(data:rawptr,first,last,worker:int) {
            t:=(^Twin)(data)
            x,p:=t.job.fixed,&t.params
            n,m:=int(p.n),int(p.m)
            if t.corners {n+=1;m+=1}
            for k in first..<last {
                worst:=i64(0)
                for j in 0..<m {
                    for i in 0..<n {
                        #partial switch p.kernel {
                        case .Predict: vof_q_predict(x,p,i,j,k)
                        case .Relax: worst=max(worst,vof_q_relax(x,p,i,j,k,int(p.colour)))
                        case .Surface: vof_q_surface(x,p,i,j,k)
                        case .Flux: vof_q_flux(x,p,i,j,k)
                        }
                    }
                }
                if p.kernel==.Relax {t.worst[k]=max(t.worst[k],worst)}
            }
        })
    }
    t:=Twin{job=job,params=job.params}
    solved:=i64(job.params.extra[1])
    ran:=u32(0)
    for s in 0..<job.substeps {
        from:=(job.params.from+s)%2
        run(w,&t,.Predict,0,from)
        for _ in 0..<job.passes {
            t.worst={}
            run(w,&t,.Relax,0,from)
            run(w,&t,.Relax,1,from)
            ran+=1
            worst:=i64(0)
            for q in t.worst {worst=max(worst,q)}
            if solved>0 && worst<=solved {break}
        }
        run(w,&t,.Surface,0,from)
        run(w,&t,.Surface,1,from)
        run(w,&t,.Flux,0,from)
    }
    job.fixed.clock[VOF_CLOCK_PASSES]+=ran
}

// What a step of a grid in fixed point starts from: its substeps, planned from the float grid as it starts, and
// the job with set 0 of the fields from the grid.
@(private)
vof_fixed_job :: proc(w:^World,g:^Vof_Grid,push:[2]f32,gravity,dt:f32) -> (job:Vof_Device_Job,ok:bool) #no_bounds_check {
    x:=w.vof_fixed
    if x==nil || w.vof_scratch==nil {return}
    n,m:=int(g.n),int(g.m)
    dx:=g.cell
    plan:=Vof_Job{w=w,g=g,sc=w.vof_scratch,n=n,m=m,rows=m}
    vof_parallel(&plan,n,1,vof_fastest)
    fastest:=f32(0)
    for k in 0..<n {fastest=max(fastest,w.vof_scratch.slabs[k])}
    depth:=1
    for k in 0..<n {
        for j:=m-1;j>=depth;j-=1 {
            for i in 0..<n {
                c:=vof_cell(i,j,k)
                if g.solid[c]==0 && g.f[c]>VOF_EMPTY {depth=j+1;break}
            }
        }
    }
    step:=min(dt,0.25*cmath.sqrt(2*dx/gravity),dx/cmath.sqrt(gravity*f32(depth)*dx))
    if fastest>0 {step=min(step,dx/(3*fastest))}
    count:=int(cmath.ceil(dt/step-1e-4))
    substep:=dt/f32(max(count,1))
    if count>VOF_SUBSTEPS {
        count,substep=VOF_SUBSTEPS,step
        w.stats.vof_dropped+=1
    }
    count=max(count,1)
    alpha:=min(1.3*fastest*substep/dx,1)
    q :: #force_inline proc "contextless" (value:f32) -> i32 {return i32(clamp(cmath.round(f64(value)),f64(min(i32)),f64(max(i32))))}
    speed:=f32(VOF_ONE)/dx
    start:=(count+1)%2 // so that the last substep writes set 1
    s:=&x.sets[start]
    pressure:=256/(dx*dx)
    // Only the faces and cells of the grid: the words past them are never read, and come back as a device left them.
    for k in 0..=n {
        for j in 0..=m {
            for i in 0..=n {
                if j<m && k<n {s.u[vof_fu(i,j,k)]=q(g.u[vof_fu(i,j,k)]*speed)}
                if i<n && k<n {s.v[vof_fv(i,j,k)]=q(g.v[vof_fv(i,j,k)]*speed)}
                if i<n && j<m {s.w[vof_fw(i,j,k)]=q(g.w[vof_fw(i,j,k)]*speed)}
                if i<n && j<m && k<n {
                    c:=vof_cell(i,j,k)
                    s.f[c],x.p[c],x.solid[c]=q(g.f[c]*VOF_ONE),q(g.p[c]*pressure),u32(g.solid[c])
                }
            }
        }
    }
    x.clock={}
    job={fixed=x,substeps=i32(count),passes=VOF_ITERATIONS,grid=i32(g.owner>0?w.fluids[g.owner-1].vof-1:0)}
    job.params={n=i32(n),m=i32(m),from=i32(start),step=u32(clamp(cmath.round(f64(substep)*f64(1<<32)),1,f64(max(u32)))),alpha=q(alpha*VOF_ONE),gravity=q(gravity*speed),push={q(push.x*speed),q(push.y*speed)}}
    // VOF_SOLVED out of a cell, in cells/s (Q16): at least 1.
    if vof_passes(g.passes,g.mode)==.Until_Solved {job.params.extra[1]=u32(max(q(VOF_SOLVED*speed),1))}
    return job,true
}

// One step of a Gpu_Synced grid: on the device of the world if it takes it, else on the twin; then the fields of
// the end into the grid.
@(private)
vof_step_fixed :: proc(w:^World,g:^Vof_Grid,push:[2]f32,gravity,dt:f32) #no_bounds_check {
    job,ok:=vof_fixed_job(w,g,push,gravity,dt)
    if !ok {return}
    if w.desc.vof_device!=nil && w.desc.vof_device(w.desc.vof_device_user,&job) {
        w.stats.vof_device_steps+=1
    } else {
        vof_device_twin(w,&job)
        w.stats.vof_twin_steps+=1
    }
    w.stats.vof_substeps+=int(job.substeps)
    w.stats.vof_passes+=int(job.fixed.clock[VOF_CLOCK_PASSES])
    x:=job.fixed
    s:=&x.sets[1]
    n,m:=int(g.n),int(g.m)
    speed,pressure:=g.cell/f32(VOF_ONE),g.cell*g.cell/256
    for k in 0..=n {
        for j in 0..=m {
            for i in 0..=n {
                if j<m && k<n {g.u[vof_fu(i,j,k)]=f32(s.u[vof_fu(i,j,k)])*speed}
                if i<n && k<n {g.v[vof_fv(i,j,k)]=f32(s.v[vof_fv(i,j,k)])*speed}
                if i<n && j<m {g.w[vof_fw(i,j,k)]=f32(s.w[vof_fw(i,j,k)])*speed}
                if i<n && j<m && k<n {
                    c:=vof_cell(i,j,k)
                    g.f[c],g.p[c]=f32(s.f[c])/VOF_ONE,f32(x.p[c])*pressure
                }
            }
        }
    }
}

// The CPU's twin of a device for a job, outside a world: its parts on this thread.
vof_twin :: proc(job:^Vof_Device_Job) {
    w:World
    vof_device_twin(&w,job)
}
