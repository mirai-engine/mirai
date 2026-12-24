package mirai_physics

// The pressure of a volume of fluid of the form Complete (fluid_vof.odin) by multigrid: the correction q of the
// pressure that leaves no cell at least half full drawing in or forcing out fluid, A q = r with
//
//     (A q)_c = e_c q_c + sum over the sides of c toward fluid of w (q_c - q_n),   r_c = -div_c dx / dt,
//
// w 1 toward a cell at least half full, e_c the sum of dx over the distance to the surface toward each one under
// half full (whose q is 0), nothing toward a wall. A is symmetric and positive, so it is solved by conjugate
// gradients (Hestenes & Stiefel 1952, J. Res. Natl. Bur. Stand. 49:409), until the largest residual is
// VOF_TOLERANCE of the first or VOF_KRYLOV steps, preconditioned by one V-cycle from nothing (McAdams, Sifakis &
// Teran 2010, SCA, algorithm 3, p. 69: symmetric and definite when restriction and prolongation are transposes and
// the relaxations after the coarse grid repeat those before it in reverse order, as here; Briggs, Henson & McCormick 2000, A Multigrid Tutorial, pp. 41-42: relax nu1 times,
// restrict the residual to the grid twice as coarse, solve the correction there the same way, add it back, relax
// nu2 times; Brandt 1977), relaxing by red-black Gauss-Seidel, black-red after the coarse grid so the cycle is
// symmetric too. The correction of a coarse cell goes to each of its fluid cells alike (P piecewise constant), its
// residual is the sum of theirs (R = P^T), and its operator the Galerkin one, R A P (Briggs et al. p. 75): a side
// weighs the sum of the fine sides across it, e what its cells have toward the surface, so the walls and the
// surface stay where the finest grid has them. Alone, such a V-cycle takes the error down by about 0.8 a cycle on
// a beaker of 32 cells (measured); in the gradients, the solve takes about 2 to 8 steps.

@(private) VOF_LEVELS :: 6
@(private) VOF_KRYLOV :: 12        // most steps of the conjugate gradients
@(private) VOF_TOLERANCE :: 1e-4   // of the largest residual, against the first
@(private) VOF_NU :: 2             // relaxations before and after the coarse grid
@(private) VOF_COARSEST :: 15      // forward and backward relaxations on the coarsest grid

@(private) VOF_SOLID :: u8(0)
@(private) VOF_FLUID :: u8(1)
@(private) VOF_PAST :: u8(2) // past the surface: q is 0

// A grid of the hierarchy, tightly indexed: (k m + j) n + i. Its fluid cells are listed, the red ones, i + j + k
// even, first: a side weighs something only toward a fluid cell, so the solve reads nothing else.
@(private)
Vof_Level :: struct {
    n,m:int,
    reds,fluid:int,   // listed
    list:[VOF_C]i32,
    kind:[VOF_C]u8,
    q,r:[VOF_C]f32,
    w:[VOF_C][6]f32,  // toward a fluid neighbour
    e:[VOF_C]f32,     // toward the surface
}

@(private) vof_at :: #force_inline proc "contextless" (l:^Vof_Level,i,j,k:int) -> int {return (k*l.m+j)*l.n+i}

// How far the neighbour across each side (VOF_SIDES) lies in a level.
@(private)
vof_strides :: #force_inline proc "contextless" (l:^Vof_Level) -> [6]int {return {1,-1,l.n,-l.n,l.n*l.m,-l.n*l.m}}

// Lists the fluid cells of a level, the red ones first.
@(private)
vof_list :: proc "contextless" (l:^Vof_Level) #no_bounds_check {
    l.fluid=0
    for colour in 0..<2 {
        for k in 0..<l.n {
            for j in 0..<l.m {
                for i:=(colour+j+k)%2;i<l.n;i+=2 {
                    c:=vof_at(l,i,j,k)
                    if l.kind[c]!=VOF_FLUID {continue}
                    l.list[l.fluid]=i32(c)
                    l.fluid+=1
                }
            }
        }
        if colour==0 {l.reds=l.fluid}
    }
}

// Red-black Gauss-Seidel on a level, `times` sweeps, red first or (backward) black first:
// q_c = (r_c + sum w q_n) / (e_c + sum w).
// A part of the work on a level, for the jobs of the world.
@(private)
Vof_Sweep :: struct {
    l,coarse:^Vof_Level,
    sc:^Vof_Scratch,
    from:int,
    v,out:[]f32,
    alpha,beta:f32,
    body:proc "contextless" (sweep:^Vof_Sweep,first,last:int),
}

@(private)
vof_sweep :: proc(w:^World,sweep:^Vof_Sweep,count,grain:int,body:proc "contextless" (sweep:^Vof_Sweep,first,last:int)) {
    sweep.body=body
    world_parallel(w,count,grain,sweep,proc(data:rawptr,first,last,worker:int) {
        sweep:=(^Vof_Sweep)(data)
        sweep.body(sweep,first,last)
    })
}

@(private)
vof_relax :: proc(w:^World,l:^Vof_Level,times:int,backward:bool) {
    sweep:=Vof_Sweep{l=l}
    for _ in 0..<times {
        for order in 0..<2 {
            colour:=backward?1-order:order
            sweep.from=colour==0?0:l.reds
            vof_sweep(w,&sweep,(colour==0?l.reds:l.fluid)-sweep.from,VOF_GRAIN,proc "contextless" (sweep:^Vof_Sweep,first,last:int) {#no_bounds_check {
                l:=sweep.l
                stride:=vof_strides(l)
                for at in sweep.from+first..<sweep.from+last {
                    c:=int(l.list[at])
                    total,sum:=l.e[c],l.r[c]
                    for side in 0..<6 {
                        weight:=l.w[c][side]
                        if weight==0 {continue}
                        total+=weight
                        sum+=weight*l.q[c+stride[side]]
                    }
                    if total>0 {l.q[c]=sum/total}
                }
            }})
        }
    }
}

// The levels under the first, each R A P of the one above.
@(private)
vof_coarsen :: proc "contextless" (levels:[]Vof_Level) -> int #no_bounds_check {
    count:=1
    for count<len(levels) {
        fine,coarse:=&levels[count-1],&levels[count]
        if fine.n<=2 || fine.m<=2 {break}
        coarse.n,coarse.m=(fine.n+1)/2,(fine.m+1)/2
        for c in 0..<coarse.n*coarse.m*coarse.n {
            coarse.kind[c]=VOF_PAST
            coarse.w[c]={}
            coarse.e[c]=0
        }
        for at in 0..<fine.fluid {
            c:=int(fine.list[at])
            i,j,k:=c%fine.n,(c/fine.n)%fine.m,c/(fine.n*fine.m)
            parent:=vof_at(coarse,i/2,j/2,k/2)
            coarse.kind[parent]=VOF_FLUID
            coarse.e[parent]+=fine.e[c]
            // A side between two cells of one coarse cell cancels in R A P; one to another goes across the
            // same side of the coarse cell, the cells being aligned pairs.
            sides:=VOF_SIDES
            for side in 0..<6 {
                weight:=fine.w[c][side]
                if weight==0 {continue}
                d:=sides[side]
                if (i+d.x)/2!=i/2 || (j+d.y)/2!=j/2 || (k+d.z)/2!=k/2 {coarse.w[parent][side]+=weight}
            }
        }
        vof_list(coarse)
        count+=1
    }
    return count
}

// One V-cycle from level `at` down, symmetric: the relaxations after the coarse grid are those before it backward.
@(private)
vof_cycle :: proc(w:^World,levels:[]Vof_Level,at,count:int) {
    l:=&levels[at]
    if at==count-1 {
        for _ in 0..<VOF_COARSEST {
            vof_relax(w,l,1,false)
            vof_relax(w,l,1,true)
        }
        return
    }
    vof_relax(w,l,VOF_NU,false)
    coarse:=&levels[at+1]
    for at in 0..<coarse.fluid {
        c:=coarse.list[at]
        coarse.q[c],coarse.r[c]=0,0
    }
    // The residual of each fluid cell, then summed into its coarse cell in the order of the list (a coarse cell is
    // fluid where any of its cells is).
    sweep:=Vof_Sweep{l=l,coarse=coarse,sc=w.vof_scratch}
    vof_sweep(w,&sweep,l.fluid,VOF_GRAIN,proc "contextless" (sweep:^Vof_Sweep,first,last:int) {#no_bounds_check {
        for at in first..<last {
            c:=int(sweep.l.list[at])
            sweep.sc.residual[c]=vof_residual_at(sweep.l,c)
        }
    }})
    for at in 0..<l.fluid {
        c:=int(l.list[at])
        coarse.r[vof_parent(l,coarse,c)]+=w.vof_scratch.residual[c]
    }
    vof_cycle(w,levels,at+1,count)
    vof_sweep(w,&sweep,l.fluid,VOF_GRAIN,proc "contextless" (sweep:^Vof_Sweep,first,last:int) {#no_bounds_check {
        l,coarse:=sweep.l,sweep.coarse
        for at in first..<last {
            c:=int(l.list[at])
            l.q[c]+=coarse.q[vof_parent(l,coarse,c)]
        }
    }})
    vof_relax(w,l,VOF_NU,true)
}

// The coarse cell of a cell of a level.
@(private)
vof_parent :: #force_inline proc "contextless" (l,coarse:^Vof_Level,c:int) -> int {
    i,j,k:=c%l.n,(c/l.n)%l.m,c/(l.n*l.m)
    return vof_at(coarse,i/2,j/2,k/2)
}

// The pressure of a grid by multigrid over a substep, the faces corrected with it: conjugate gradients
// preconditioned by a V-cycle from nothing, which is symmetric and positive as A is. Their sums add blocks of
// VOF_BLOCK listed cells in order.
@(private)
vof_pressure_multigrid :: proc(job:^Vof_Job) #no_bounds_check {
    w,g,sc,step:=job.w,job.g,job.sc,job.step
    levels:=w.vof_levels
    if levels==nil || sc==nil {return}
    count:=vof_multigrid_setup(levels,g,step)
    top:=&levels[0]
    cells:=top.n*top.m*top.n
    list:=top.list[:top.fluid]
    x,r,d,ad:=sc.x[:cells],sc.r[:cells],sc.d[:cells],sc.ad[:cells]
    blocks:=(top.fluid+VOF_BLOCK-1)/VOF_BLOCK
    first:=f32(0)
    for c in 0..<cells {x[c]=0}
    for c in list {
        r[c]=top.r[c]
        first=max(first,abs(r[c]))
    }
    // z = M^-1 r into top.q.
    precondition :: proc(w:^World,levels:^[VOF_LEVELS]Vof_Level,r:[]f32,count:int) #no_bounds_check {
        top:=&levels[0]
        for c in top.list[:top.fluid] {top.r[c],top.q[c]=r[c],0}
        vof_cycle(w,levels[:],0,count)
    }
    sweep:=Vof_Sweep{l=top,sc=sc}
    // The sum over the listed cells of v out, by blocks.
    dot :: proc(w:^World,sweep:^Vof_Sweep,v,out:[]f32,blocks:int) -> f64 {
        sweep.v,sweep.out=v,out
        vof_sweep(w,sweep,blocks,1,proc "contextless" (sweep:^Vof_Sweep,first,last:int) {#no_bounds_check {
            l:=sweep.l
            for b in first..<last {
                sum:=f64(0)
                for c in l.list[b*VOF_BLOCK:min((b+1)*VOF_BLOCK,l.fluid)] {sum+=f64(sweep.v[c])*f64(sweep.out[c])}
                sweep.sc.blocks[b]=sum
            }
        }})
        sum:=f64(0)
        for b in 0..<blocks {sum+=sweep.sc.blocks[b]}
        return sum
    }
    // Done at VOF_TOLERANCE of the first residual, or once no cell draws in or forces out more than VOF_SOLVED
    // (r is the divergence times dx^2 / dt).
    enough:=max(VOF_TOLERANCE*first,VOF_SOLVED*g.cell/step)
    if first>enough {
        precondition(w,levels,r,count)
        for c in list {d[c]=top.q[c]}
        rz:=dot(w,&sweep,r,top.q[:],blocks)
        for _ in 0..<VOF_KRYLOV {
            sweep.v,sweep.out=d,ad
            vof_sweep(w,&sweep,top.fluid,VOF_GRAIN,vof_operate)
            along:=dot(w,&sweep,d,ad,blocks)
            if !(along>0) {break}
            w.stats.vof_krylov+=1
            // x += alpha d, r -= alpha A d, and of each block the largest residual left.
            sweep.alpha=f32(rz/along)
            vof_sweep(w,&sweep,blocks,1,proc "contextless" (sweep:^Vof_Sweep,first,last:int) {#no_bounds_check {
                sc,l,alpha:=sweep.sc,sweep.l,sweep.alpha
                for b in first..<last {
                    worst:=f32(0)
                    for c in l.list[b*VOF_BLOCK:min((b+1)*VOF_BLOCK,l.fluid)] {
                        sc.x[c]+=alpha*sc.d[c]
                        sc.r[c]-=alpha*sc.ad[c]
                        worst=max(worst,abs(sc.r[c]))
                    }
                    sc.blocks[b]=f64(worst)
                }
            }})
            worst:=f32(0)
            for b in 0..<blocks {worst=max(worst,f32(sc.blocks[b]))}
            if worst<=enough {break}
            precondition(w,levels,r,count)
            next:=dot(w,&sweep,r,top.q[:],blocks)
            sweep.beta=f32(next/rz)
            rz=next
            vof_sweep(w,&sweep,top.fluid,VOF_GRAIN,proc "contextless" (sweep:^Vof_Sweep,first,last:int) {#no_bounds_check {
                sc,top:=sweep.sc,sweep.l
                for c in top.list[first:last] {sc.d[c]=top.q[c]+sweep.beta*sc.d[c]}
            }})
        }
    }
    copy(top.q[:cells],x)
    vof_multigrid_apply(levels,g,step)
}

// sweep.out = A sweep.v over the listed cells [first, last) of a level.
@(private)
vof_operate :: proc "contextless" (sweep:^Vof_Sweep,first,last:int) {#no_bounds_check {
    l,v,out:=sweep.l,sweep.v,sweep.out
    stride:=vof_strides(l)
    for c in l.list[first:last] {
        sum:=l.e[c]*v[c]
        for side in 0..<6 {
            weight:=l.w[c][side]
            if weight==0 {continue}
            sum+=weight*(v[c]-v[int(c)+stride[side]])
        }
        out[c]=sum
    }
}}

// The residual of a fluid cell of a level, r - A q.
@(private)
vof_residual_at :: #force_inline proc "contextless" (l:^Vof_Level,c:int) -> f32 {
    stride:=vof_strides(l)
    residual:=l.r[c]-l.e[c]*l.q[c]
    for side in 0..<6 {
        weight:=l.w[c][side]
        if weight==0 {continue}
        residual-=weight*(l.q[c]-l.q[c+stride[side]])
    }
    return residual
}

// The largest residual of a level over its fluid cells.
@(private)
vof_residual :: proc "contextless" (l:^Vof_Level) -> (worst:f32) #no_bounds_check {
    for c in l.list[:l.fluid] {worst=max(worst,abs(vof_residual_at(l,int(c))))}
    return
}

// The finest level from a grid and the coarser ones under it; how many there are.
@(private)
vof_multigrid_setup :: proc "contextless" (levels:^[VOF_LEVELS]Vof_Level,g:^Vof_Grid,step:f32) -> int #no_bounds_check {
    n,m:=int(g.n),int(g.m)
    dx:=g.cell
    top:=&levels[0]
    top.n,top.m=n,m
    for k in 0..<n {
        for j in 0..<m {
            for i in 0..<n {
                c,t:=vof_cell(i,j,k),vof_at(top,i,j,k)
                top.r[t],top.e[t],top.w[t]=0,0,{}
                switch {
                case g.solid[c]!=0: top.kind[t]=VOF_SOLID
                case g.f[c]>=0.5:   top.kind[t]=VOF_FLUID
                case:               top.kind[t]=VOF_PAST
                }
                top.q[t]=0
            }
        }
    }
    for k in 0..<n {
        for j in 0..<m {
            for i in 0..<n {
                c,t:=vof_cell(i,j,k),vof_at(top,i,j,k)
                if top.kind[t]!=VOF_FLUID {continue}
                divergence:=f32(0)
                for d,side in VOF_SIDES {
                    ii,jj,kk:=i+d.x,j+d.y,k+d.z
                    if ii<0 || jj<0 || kk<0 || ii>=n || jj>=m || kk>=n || g.solid[vof_cell(ii,jj,kk)]!=0 {continue}
                    if top.kind[vof_at(top,ii,jj,kk)]==VOF_FLUID {
                        top.w[t][side]=1
                    } else {
                        top.e[t]+=dx/vof_reach(g,c,vof_cell(ii,jj,kk),dx)
                    }
                    divergence+=vof_face_out(g,i,j,k,side)
                }
                top.r[t]=-divergence*dx/step
            }
        }
    }
    vof_list(top)
    return vof_coarsen(levels[:])
}

// The pressure of a grid takes the correction of the finest level, and its faces what it asks.
@(private)
vof_multigrid_apply :: proc "contextless" (levels:^[VOF_LEVELS]Vof_Level,g:^Vof_Grid,step:f32) #no_bounds_check {
    n,m:=int(g.n),int(g.m)
    dx:=g.cell
    top:=&levels[0]
    // The pressure takes the correction, and each face what it asks: dt w (q_c - q_n) / dx out of c.
    for k in 0..<n {
        for j in 0..<m {
            for i in 0..<n {
                t:=vof_at(top,i,j,k)
                if top.kind[t]==VOF_FLUID {g.p[vof_cell(i,j,k)]+=top.q[t]}
            }
        }
    }
    q :: #force_inline proc "contextless" (top:^Vof_Level,i,j,k:int) -> f32 {
        t:=vof_at(top,i,j,k)
        return top.kind[t]==VOF_FLUID?top.q[t]:0
    }
    // Each face between two cells that are not walls, with one at least half full.
    face :: #force_inline proc "contextless" (g:^Vof_Grid,top:^Vof_Level,a,b:[3]int,dx,step:f32) -> f32 {
        ka,kb:=top.kind[vof_at(top,a.x,a.y,a.z)],top.kind[vof_at(top,b.x,b.y,b.z)]
        if ka==VOF_SOLID || kb==VOF_SOLID || ka!=VOF_FLUID && kb!=VOF_FLUID {return 0}
        ca,cb:=vof_cell(a.x,a.y,a.z),vof_cell(b.x,b.y,b.z)
        reach:=ka==VOF_FLUID && kb==VOF_FLUID?dx:ka==VOF_FLUID?vof_reach(g,ca,cb,dx):vof_reach(g,cb,ca,dx)
        return step*(q(top,a.x,a.y,a.z)-q(top,b.x,b.y,b.z))/reach
    }
    for k in 0..<n {for j in 0..<m {for i in 1..<n {g.u[vof_fu(i,j,k)]+=face(g,top,{i-1,j,k},{i,j,k},dx,step)}}}
    for k in 0..<n {for j in 1..<m {for i in 0..<n {g.v[vof_fv(i,j,k)]+=face(g,top,{i,j-1,k},{i,j,k},dx,step)}}}
    for k in 1..<n {for j in 0..<m {for i in 0..<n {g.w[vof_fw(i,j,k)]+=face(g,top,{i,j,k-1},{i,j,k},dx,step)}}}
}
