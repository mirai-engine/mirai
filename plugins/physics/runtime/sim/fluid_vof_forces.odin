package mirai_physics

import cmath "core:math"

// The forces of a volume of fluid past gravity and the push of its vessel (Vof_Forces), between the advection of the
// velocities and the solve of the pressure (step 1 of SOLA-VOF, Hirt & Nichols 1981 section IV.A, eq. 6):
//
// - Capillary: surface tension as a volume force where F changes, the continuum surface force of Brackbill, Kothe &
//   Zemach 1992 (J. Comput. Phys. 100:335): F_sv = sigma kappa grad c~ (eq. 33), the curvature kappa = -div n^
//   (eq. 35) of the unit normal n^ = n / |n| of n = grad c~ (eqs. 36-37), c~ the fraction of fluid F mollified (eq.
//   31): here by the kernel [1 2 1] / 4 along each axis, a wall cell taking the value of the cell mirrored across
//   the wall, at its height on the liquid's side. At a wall the normal is the one the liquid's contact angle gives
//   (Fluid_Desc.wetting, its cosine: eq. 53, the static angle, declared for a moving contact line too, which
//   Brackbill notes may need a dynamic one); 0, 90 degrees, as before. The gradient and the divergence are
//   central differences at the middles of the cells; the force at a face is sigma kappa (c~R - c~L) / dx with
//   kappa the mean of the two cells' (one alone where the other has none). Its acceleration is the force over the
//   liquid's density, not over Brackbill's mean <rho> (eq. 32): the void beyond the surface is not simulated, and
//   the pressure of a cell under half full is the surface's, 0, so the jump sigma kappa falls across the faces
//   between the liquid and its surface cells (declared). Explicit, within Brackbill's constraint (eq. 61),
//   dt < sqrt(<rho> dx^3 / (2 pi sigma)), <rho> = rho / 2 against the void.
// - Viscous (and Capillary): the viscous term of eq. 6, nu times the Laplacian of each velocity, implicit (backward
//   Euler) rather than Hirt & Nichols' explicit one, whose limit nu dt < dx^2 / 6 (section IV.F, in three
//   dimensions) would take glycerol, nu 1.1e-3 m2/s, past VOF_SUBSTEPS at a cell of 2 mm: (1 - nu dt L) u = u*,
//   solved by VOF_VISCOUS_PASSES passes of Gauss-Seidel over the faces, red then black, from u*. The walls hold the
//   liquid still against them (no slip: a neighbour across a wall, tangent to it, is -u, the wall halfway; one
//   through it, the wall's own face, is 0), and a face between two empty cells takes the value of the face itself:
//   no shear across the free surface (declared). Few passes leave a high nu dt / dx^2 short of its full diffusion:
//   stable at any step, declared.
//
// None (the default) keeps the inviscid Euler equations without surface tension of before: a switch for benchmarks.
Vof_Forces :: enum u32 {None, Viscous, Capillary}

@(private) VOF_VISCOUS_PASSES :: 4

// The step the capillary force allows (Brackbill eq. 61) for a liquid of density rho and surface tension sigma.
@(private)
vof_capillary_step :: proc "contextless" (rho,sigma,dx:f32) -> f32 {
    if !(sigma>0) || !(rho>0) {return max(f32)}
    return cmath.sqrt(0.5*rho*dx*dx*dx/(2*cmath.PI*sigma))
}

// c~ of the cells of the slabs of k from first to last, into sc.x.
@(private)
vof_mollify :: proc "contextless" (job:^Vof_Job,first,last:int) #no_bounds_check {
    g,sc:=job.g,job.sc
    n,rows:=job.n,job.rows
    // A wall neighbour takes the cell mirrored across the wall: the one at its height on this side, so a level
    // surface meets the wall level (90 degrees).
    at :: #force_inline proc "contextless" (g:^Vof_Grid,i,j,k,di,dj,dk:int) -> f32 {
        for d in ([4][3]int{{di,dj,dk},{0,dj,dk},{di,dj,0},{0,dj,0}}) {
            if !vof_solid(g,i+d.x,j+d.y,k+d.z) {return g.f[vof_cell(i+d.x,j+d.y,k+d.z)]}
        }
        return g.f[vof_cell(i,j,k)]
    }
    for k in first..<last {
        for j in 0..<rows {
            for i in 0..<n {
                c:=vof_cell(i,j,k)
                if g.solid[c]!=0 {sc.x[c]=0;continue}
                sum:=f32(0)
                for dk in -1..=1 do for dj in -1..=1 do for di in -1..=1 {
                    weight:=f32((2-abs(di))*(2-abs(dj))*(2-abs(dk)))
                    sum+=weight*at(g,i,j,k,di,dj,dk)
                }
                sc.x[c]=sum/64
            }
        }
    }
}

// The unit normal n^ of the cells of the slabs of k from first to last, from c~ (eqs. 36-37), into sc.r, sc.d and
// sc.ad; zero where c~ does not change.
@(private)
vof_normals :: proc "contextless" (job:^Vof_Job,first,last:int) #no_bounds_check {
    g,sc:=job.g,job.sc
    n,rows:=job.n,job.rows
    at :: #force_inline proc "contextless" (g:^Vof_Grid,sc:^Vof_Scratch,i,j,k:int,own:f32) -> f32 {
        return vof_solid(g,i,j,k)?own:sc.x[vof_cell(i,j,k)]
    }
    for k in first..<last {
        for j in 0..<rows {
            for i in 0..<n {
                c:=vof_cell(i,j,k)
                sc.r[c],sc.d[c],sc.ad[c]=0,0,0
                if g.solid[c]!=0 {continue}
                own:=sc.x[c]
                gx:=at(g,sc,i+1,j,k,own)-at(g,sc,i-1,j,k,own)
                gy:=(j+1<rows?at(g,sc,i,j+1,k,own):0)-at(g,sc,i,j-1,k,own)
                gz:=at(g,sc,i,j,k+1,own)-at(g,sc,i,j,k-1,own)
                length:=cmath.sqrt(gx*gx+gy*gy+gz*gz)
                if !(length>1e-3) {continue}
                sc.r[c],sc.d[c],sc.ad[c]=gx/length,gy/length,gz/length
            }
        }
    }
}

// The curvature kappa = -div n^ (eq. 35) of the cells of the slabs of k from first to last, into sc.residual; zero
// where there is no normal.
@(private)
vof_curvature :: proc "contextless" (job:^Vof_Job,first,last:int) #no_bounds_check {
    g,sc:=job.g,job.sc
    n,rows,dx:=job.n,job.rows,job.dx
    for k in first..<last {
        for j in 0..<rows {
            for i in 0..<n {
                c:=vof_cell(i,j,k)
                sc.residual[c]=0
                if g.solid[c]!=0 || sc.r[c]==0 && sc.d[c]==0 && sc.ad[c]==0 {continue}
                // A neighbour that is a wall, past the grid or without a normal (c~ level about it) takes this
                // cell's: a level surface has no curvature, at the edges of its transition region too.
                // A wall takes the normal the contact angle gives there (Brackbill et al. eq. 53): n^ = n_w cos
                // theta + t_w sin theta, n_w the unit normal into the wall and t_w the cell's normal along the
                // wall, normalized (at 90 degrees, wetting 0, the cell's own along the wall).
                nx :: #force_inline proc "contextless" (g:^Vof_Grid,sc:^Vof_Scratch,i,j,k,c:int,rows:int,into:[3]f32,wetting:f32) -> [3]f32 {
                    own:=[3]f32{sc.r[c],sc.d[c],sc.ad[c]}
                    if j>=rows {return own}
                    if vof_solid(g,i,j,k) {
                        along:=own-into*(own.x*into.x+own.y*into.y+own.z*into.z)
                        length:=cmath.sqrt(along.x*along.x+along.y*along.y+along.z*along.z)
                        if !(length>1e-6) {return own}
                        return into*wetting+along/length*cmath.sqrt(max(1-wetting*wetting,0))
                    }
                    o:=vof_cell(i,j,k)
                    if sc.r[o]==0 && sc.d[o]==0 && sc.ad[o]==0 {return own}
                    return {sc.r[o],sc.d[o],sc.ad[o]}
                }
                cw:=job.wetting
                div:=nx(g,sc,i+1,j,k,c,rows,{1,0,0},cw).x-nx(g,sc,i-1,j,k,c,rows,{-1,0,0},cw).x+
                    nx(g,sc,i,j+1,k,c,rows,{0,1,0},cw).y-nx(g,sc,i,j-1,k,c,rows,{0,-1,0},cw).y+
                    nx(g,sc,i,j,k+1,c,rows,{0,0,1},cw).z-nx(g,sc,i,j,k-1,c,rows,{0,0,-1},cw).z
                sc.residual[c]=-div/(2*dx)
            }
        }
    }
}

// The capillary acceleration added to the velocities of the faces of the slabs of k from first to last that the
// advection moved: tension (sigma / rho) kappa (c~R - c~L) / dx.
@(private)
vof_capillary :: proc "contextless" (job:^Vof_Job,first,last:int) #no_bounds_check {
    g,sc:=job.g,job.sc
    n,rows,dx,step,tension:=job.n,job.rows,job.dx,job.step,job.tension
    push :: #force_inline proc "contextless" (g:^Vof_Grid,sc:^Vof_Scratch,a,b:int,dx,step,tension:f32) -> f32 {
        ka,kb:=sc.residual[a],sc.residual[b]
        kappa:=ka!=0 && kb!=0?0.5*(ka+kb):ka+kb
        return step*tension*kappa*(sc.x[b]-sc.x[a])/dx
    }
    for k in first..<last {
        for j in 0..<rows {
            for i in 1..<n {
                if !vof_face_moves(g,i-1,j,k,i,j,k) {continue}
                g.u[vof_fu(i,j,k)]+=push(g,sc,vof_cell(i-1,j,k),vof_cell(i,j,k),dx,step,tension)
            }
        }
        for j in 1..<rows {
            for i in 0..<n {
                if !vof_face_moves(g,i,j-1,k,i,j,k) {continue}
                g.v[vof_fv(i,j,k)]+=push(g,sc,vof_cell(i,j-1,k),vof_cell(i,j,k),dx,step,tension)
            }
        }
        if k==0 {continue}
        for j in 0..<rows {
            for i in 0..<n {
                if !vof_face_moves(g,i,j,k-1,i,j,k) {continue}
                g.w[vof_fw(i,j,k)]+=push(g,sc,vof_cell(i,j,k-1),vof_cell(i,j,k),dx,step,tension)
            }
        }
    }
}

// Whether the face between two cells is one the advection moves: neither a wall and not both empty.
@(private)
vof_face_moves :: #force_inline proc "contextless" (g:^Vof_Grid,ai,aj,ak,bi,bj,bk:int) -> bool {
    if vof_solid(g,ai,aj,ak) || vof_solid(g,bi,bj,bk) {return false}
    return vof_full(g,ai,aj,ak)>VOF_EMPTY || vof_full(g,bi,bj,bk)>VOF_EMPTY
}

// A neighbour of a face in the viscous term: 1 a face that moves, 2 one in a wall, 0 one between empty cells.
@(private)
vof_neighbour :: #force_inline proc "contextless" (g:^Vof_Grid,ai,aj,ak,bi,bj,bk:int) -> int {
    if vof_solid(g,ai,aj,ak) || vof_solid(g,bi,bj,bk) {return 2}
    return vof_full(g,ai,aj,ak)>VOF_EMPTY || vof_full(g,bi,bj,bk)>VOF_EMPTY?1:0
}

// A pass of Gauss-Seidel of the implicit viscous term over the faces of one colour, (i + j + k) % 2 == job.parity,
// of the slabs of k from first to last, u* the advected velocities in sc.u, sc.v, sc.w and a = nu dt / dx^2:
// (1 + a count + 2 a tangent walls) u = u* + a sum, over the neighbours that move, those through a wall counted at
// 0 and those tangent to one at -u (no slip), those between empty cells left out.
@(private)
vof_viscous :: proc "contextless" (job:^Vof_Job,first,last:int) #no_bounds_check {
    g,sc:=job.g,job.sc
    n,rows,parity:=job.n,job.rows,job.parity
    a:=job.nu*job.step/(job.dx*job.dx)
    Sum :: struct {sum,count,walls:f32}
    // A neighbour along the face's own axis (through a wall it is the wall's face, 0) or across it (-u).
    along :: #force_inline proc "contextless" (s:^Sum,kind:int,value:f32) {
        if kind==1 {s.sum+=value;s.count+=1} else if kind==2 {s.count+=1}
    }
    across :: #force_inline proc "contextless" (s:^Sum,kind:int,value:f32) {
        if kind==1 {s.sum+=value;s.count+=1} else if kind==2 {s.walls+=1}
    }
    solve :: #force_inline proc "contextless" (s:Sum,b,a:f32) -> f32 {return (b+a*s.sum)/(1+a*(s.count+2*s.walls))}
    for k in first..<last {
        for j in 0..<rows {
            start:=1 if (1+j+k)%2==parity else 2
            for i:=start;i<n;i+=2 {
                if !vof_face_moves(g,i-1,j,k,i,j,k) {continue}
                s:Sum
                along(&s,i>1?vof_neighbour(g,i-2,j,k,i-1,j,k):2,g.u[vof_fu(i-1,j,k)])
                along(&s,i<n-1?vof_neighbour(g,i,j,k,i+1,j,k):2,g.u[vof_fu(i+1,j,k)])
                if j>0 {across(&s,vof_neighbour(g,i-1,j-1,k,i,j-1,k),g.u[vof_fu(i,j-1,k)])} else {s.walls+=1}
                if j<rows-1 {across(&s,vof_neighbour(g,i-1,j+1,k,i,j+1,k),g.u[vof_fu(i,j+1,k)])}
                across(&s,vof_neighbour(g,i-1,j,k-1,i,j,k-1),k>0?g.u[vof_fu(i,j,k-1)]:0)
                across(&s,vof_neighbour(g,i-1,j,k+1,i,j,k+1),k<n-1?g.u[vof_fu(i,j,k+1)]:0)
                at:=vof_fu(i,j,k)
                g.u[at]=solve(s,sc.u[at],a)
            }
        }
        for j in 1..<rows {
            for i:=(parity+j+k)%2;i<n;i+=2 {
                if !vof_face_moves(g,i,j-1,k,i,j,k) {continue}
                s:Sum
                across(&s,vof_neighbour(g,i-1,j-1,k,i-1,j,k),i>0?g.v[vof_fv(i-1,j,k)]:0)
                across(&s,vof_neighbour(g,i+1,j-1,k,i+1,j,k),i<n-1?g.v[vof_fv(i+1,j,k)]:0)
                along(&s,j>1?vof_neighbour(g,i,j-2,k,i,j-1,k):2,g.v[vof_fv(i,j-1,k)])
                if j<rows-1 {along(&s,vof_neighbour(g,i,j,k,i,j+1,k),g.v[vof_fv(i,j+1,k)])}
                across(&s,vof_neighbour(g,i,j-1,k-1,i,j,k-1),k>0?g.v[vof_fv(i,j,k-1)]:0)
                across(&s,vof_neighbour(g,i,j-1,k+1,i,j,k+1),k<n-1?g.v[vof_fv(i,j,k+1)]:0)
                at:=vof_fv(i,j,k)
                g.v[at]=solve(s,sc.v[at],a)
            }
        }
        if k==0 {continue}
        for j in 0..<rows {
            for i:=(parity+j+k)%2;i<n;i+=2 {
                if !vof_face_moves(g,i,j,k-1,i,j,k) {continue}
                s:Sum
                across(&s,vof_neighbour(g,i-1,j,k-1,i-1,j,k),i>0?g.w[vof_fw(i-1,j,k)]:0)
                across(&s,vof_neighbour(g,i+1,j,k-1,i+1,j,k),i<n-1?g.w[vof_fw(i+1,j,k)]:0)
                if j>0 {across(&s,vof_neighbour(g,i,j-1,k-1,i,j-1,k),g.w[vof_fw(i,j-1,k)])} else {s.walls+=1}
                if j<rows-1 {across(&s,vof_neighbour(g,i,j+1,k-1,i,j+1,k),g.w[vof_fw(i,j+1,k)])}
                along(&s,k>1?vof_neighbour(g,i,j,k-2,i,j,k-1):2,g.w[vof_fw(i,j,k-1)])
                along(&s,k<n-1?vof_neighbour(g,i,j,k,i,j,k+1):2,g.w[vof_fw(i,j,k+1)])
                at:=vof_fw(i,j,k)
                g.w[at]=solve(s,sc.w[at],a)
            }
        }
    }
}
