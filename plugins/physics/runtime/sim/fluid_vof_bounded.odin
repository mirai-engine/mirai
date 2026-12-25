package mirai_physics

// The transport of F of a Bounded volume of fluid, bounded by the flux-corrected transport of Zalesak 1979 (J.
// Comput. Phys. 31:335), fully multidimensional: the donor-acceptor flux of Hirt & Nichols (vof_through) is the
// high order flux, the donor cell's, F_D |V| dt / dx, the low order one, monotone (section II, eqs. 1-4). Their
// difference, the antidiffusive flux A of each face, is limited so that no cell is taken past the largest or under the
// least of its own and its six neighbours' F, before the substep and after the low order one (eqs. 17-18), nor past
// [0, 1]: R+ = min(1, Q+ / P+) of what may come in, R- = min(1, Q- / P-) of what may leave (eqs. 7-12), each face
// taking min(R+ of where A goes, R- of where it comes from) (eq. 13). Eq. 14, which zeroes an A that runs down the
// gradient, is left out ("primarily cosmetic", p. 342). The low order flux is bounded only where the velocities have
// no divergence, which the solve leaves within its tolerance: what then still falls out of [0, 1] is cut back as in
// the others (Stats.vof_clipped), far less of it. Serial: a substep gives the same bits however the world's jobs split
// the rest.

// The low order flux through a face along `axis` between cells a (lower) and b at `speed`: the donor's F carried at
// the speed, at most all of it.
@(private)
vof_upwind :: #force_inline proc "contextless" (g:^Vof_Grid,f:[]f32,a,b:[3]int,speed,step,dx:f32) -> f32 {
    donor:=speed>0?a:b
    flux:=vof_old(g,f,donor.x,donor.y,donor.z)*min(abs(speed)*step/dx,1)
    return speed>0?flux:-flux
}

// F of the grid moved one substep by the bounded transport, from sc.f (F before it); what landed is summed into
// sc.landed[0] as vof_flux_across sums it into each slab.
@(private)
vof_flux_bounded :: proc "contextless" (job:^Vof_Job) #no_bounds_check {
    g,sc:=job.g,job.sc
    n,rows,dx,step:=job.n,job.rows,job.dx,job.step
    before:=sc.f[:]
    for k in 0..<n {sc.landed[k]={}}
    // The faces of each cell toward -x, -y and -z: the antidiffusive flux there, by the cell on its high side.
    Face :: struct {a,b:[3]int, axis:int}
    face_of :: #force_inline proc "contextless" (i,j,k,axis:int) -> Face {
        b:=[3]int{i,j,k}
        a:=b
        a[axis]-=1
        return {a,b,axis}
    }
    speed_of :: #force_inline proc "contextless" (g:^Vof_Grid,i,j,k,axis:int) -> f32 {
        switch axis {
        case 0: return g.u[vof_fu(i,j,k)]
        case 1: return g.v[vof_fv(i,j,k)]
        }
        return g.w[vof_fw(i,j,k)]
    }
    inside :: #force_inline proc "contextless" (g:^Vof_Grid,f:Face,rows:int) -> bool {
        return f.a[f.axis]>=0 && f.b[1]<rows && !vof_solid(g,f.a.x,f.a.y,f.a.z) && !vof_solid(g,f.b.x,f.b.y,f.b.z)
    }
    // 1. The low order step into sc.low, and A of each face.
    copy(sc.low[:],before)
    for k in 0..<n {for j in 0..<rows {for i in 0..<n {
        c:=vof_cell(i,j,k)
        for axis in 0..<3 {
            sc.anti[axis][c]=0
            f:=face_of(i,j,k,axis)
            if !inside(g,f,rows) {continue}
            speed:=speed_of(g,i,j,k,axis)
            if speed==0 {continue}
            low:=vof_upwind(g,before,f.a,f.b,speed,step,dx)
            sc.anti[axis][c]=vof_through(g,before,f.a,f.b,axis,speed,step,dx)-low
            sc.low[vof_cell(f.a.x,f.a.y,f.a.z)]-=low
            sc.low[c]+=low
        }
    }}}
    // 2. How much of what comes in and what leaves each cell may.
    for k in 0..<n {for j in 0..<rows {for i in 0..<n {
        c:=vof_cell(i,j,k)
        sc.into[c],sc.away[c]=0,0
        if g.solid[c]!=0 {continue}
        most,least:=max(before[c],sc.low[c]),min(before[c],sc.low[c])
        incoming,outgoing:f32
        for side in VOF_SIDES {
            ni,nj,nk:=i+side.x,j+side.y,k+side.z
            if vof_solid(g,ni,nj,nk) || nj>=rows {continue}
            nc:=vof_cell(ni,nj,nk)
            most=max(most,before[nc],sc.low[nc])
            least=min(least,before[nc],sc.low[nc])
            // A of the face on this side, positive toward +axis.
            axis:=side.x!=0?0:side.y!=0?1:2
            high:=side[axis]>0
            a:=sc.anti[axis][high?nc:c]
            in_flow:=high?-a:a
            if in_flow>0 {incoming+=in_flow} else {outgoing-=in_flow}
        }
        most,least=min(most,1),max(least,0)
        if incoming>0 {sc.into[c]=min(1,max(most-sc.low[c],0)/incoming)}
        if outgoing>0 {sc.away[c]=min(1,max(sc.low[c]-least,0)/outgoing)}
    }}}
    // 3. Each face's limited A on the low order step, and what landed.
    copy(g.f[:],sc.low[:])
    for k in 0..<n {for j in 0..<rows {for i in 0..<n {
        c:=vof_cell(i,j,k)
        for axis in 0..<3 {
            f:=face_of(i,j,k,axis)
            if !inside(g,f,rows) {continue}
            a:=sc.anti[axis][c]
            ca:=vof_cell(f.a.x,f.a.y,f.a.z)
            limit:=a>=0?min(sc.into[c],sc.away[ca]):min(sc.into[ca],sc.away[c])
            g.f[ca]-=limit*a
            g.f[c]+=limit*a
            if axis!=1 {continue}
            // As vof_flux_across: liquid falling free into the liquid under it lands.
            speed:=g.v[vof_fv(i,j,k)]
            moved:=vof_upwind(g,before,f.a,f.b,speed,step,dx)+limit*a
            if moved<0 && -speed>=job.fall && before[c]<0.5 &&
                (before[ca]>=0.5 || j>=2 && vof_old(g,before,i,j-2,k)>=0.5) {
                volume:=-moved*dx*dx*dx
                x,z:=-g.half+(f32(i)+0.5)*dx,-g.half+(f32(k)+0.5)*dx
                sc.landed[k]+={volume,volume*-speed,volume*x,volume*z}
            }
        }
    }}}
}
