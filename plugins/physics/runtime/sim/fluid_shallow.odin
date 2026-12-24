package mirai_physics

import cmath "core:math"
import math "mirai:std/math"
import "mirai:std/base"

// The liquid of a vessel as a sheet of shallow water (Fluid_Motion.Shallow): the Saint-Venant equations over a
// square grid of SHALLOW_CELLS cells across the widest circle of the vessel, by the well-balanced,
// positivity-preserving central-upwind scheme of Kurganov & Petrova (2007, Commun. Math. Sci. 5:133, section 3):
//
//     U_t + F(U, B)_x + G(U, B)_y = S(U, B),  U = (w, hu, hv), w = h + B                  (eqs. 3.2-3.5)
//
// B the bottom: the inside of the vessel seen from above, its height over the floor where its radius reaches
// each distance from the axis (flat over the floor, rising up a bowl); past the widest circle, the wall. The
// cells whose middle is past it are walls, each a mirror of its wet neighbour (no flow through it). Of each
// cell:
//
// - B at its corners, bilinear inside (eq. 3.11), so B at the middles of its sides and its middle are the means
//   of corners (eqs. 3.12-3.14), which keeps the scheme well balanced and the depth positive;
// - a linear reconstruction of w, hu and hv by the generalized minmod limiter of theta SHALLOW_THETA, 1.3 as the
//   paper's experiments take it (eq. 3.18, section 4), w corrected to stay over the bottom (eqs. 3.20-3.23);
// - its velocities desingularized where it is nearly dry (eq. 3.24), and its discharges made again from them
//   (eq. 3.25). The paper takes epsilon = dx^4, for cells far smaller than the depth; the cells of a vessel are
//   as large as its depth, where dx^4 would slow the whole sheet, so epsilon is SHALLOW_DRY^4, the depth under
//   which a cell counts as dry (a declared choice);
// - the central-upwind fluxes over its sides (eq. 3.17) with the one-sided speeds of eqs. 3.26-3.29, and the
//   source of the bottom (eq. 3.16).
//
// The step is forward Euler, the one Theorem 3.1 proves keeps the depth positive while dt <= min(dx / 4a,
// dy / 4b); it takes as many substeps of that size as the step needs, up to SHALLOW_SUBSTEPS (the paper's
// experiments use a third-order SSP Runge-Kutta, whose source we do not hold). The vessel moves as Mechanical's
// does (fluid_slosh.odin): the acceleration of its floor across, less the gravity across, tilts the bottom by
// a / g, so the liquid feels it and a steady push still settles as a lake at rest on the tilted bottom; its
// vertical acceleration adds to g. Shallow water neglects the vertical accelerations: right where the liquid
// is shallow against its waves (a tray, a pan; a tilted tray at h/R = 0.1 rings within 2 % of Dodge eq. 1.40),
// its frequency over the deep (tanh) of Dodge's in a deep glass. It has no viscosity: only the scheme's own
// dissipation settles it. The front of a dam break runs at 2 sqrt(g h0) in theory, which Martin & Moyce (1952,
// part IV, p. 320) set beside their measured 1.62 to 1.71; on 32 cells the scheme smears it to about 1.5 (1.9 on
// 64). A level over the widest circle of the vessel (a bottle filled past its shoulder)
// sloshes as Mechanical: shallow water holds no liquid under a shoulder.

SHALLOW_CELLS :: 32
@(private) SHALLOW_THETA :: f32(1.3)
@(private) SHALLOW_SUBSTEPS :: 32 // most substeps of one step; past them the rest of the step is dropped (Stats.shallow_dropped)
@(private) SHALLOW_QUIET :: f32(1e-7) // m2/s: a sheet whose discharges are all under it, in a vessel that stands, is not stepped
@(private) SHALLOW_DRY :: f32(1e-4)   // m: the depth under which the velocity of a cell is desingularized (eq. 3.24)

// The sheet of a vessel: cell averages of its depth and discharges, and its bottom. Plain data, copied by
// snapshots; its bytes are hashed (world_hash), so none is padding.
Shallow_Grid :: struct {
    h,hu,hv:[SHALLOW_CELLS*SHALLOW_CELLS]f32,             // m, and m2/s along x and z of the world
    bottom:[(SHALLOW_CELLS+1)*(SHALLOW_CELLS+1)]f32,      // m over the floor at the corners, made from the profile
    wet:[SHALLOW_CELLS*SHALLOW_CELLS]u8,                  // 1 inside the vessel, 0 its wall
    half:f32,                                             // m from the axis to an edge of the grid
    key:u64,                                              // of the profile and the volume it was filled from
}
#assert(size_of(Shallow_Grid)==3*SHALLOW_CELLS*SHALLOW_CELLS*4+(SHALLOW_CELLS+1)*(SHALLOW_CELLS+1)*4+SHALLOW_CELLS*SHALLOW_CELLS+4+8)

// What a step of a sheet works in, made with the grids (shallows_room): the bottom of each cell with the tilt of
// the step at its middle and the middles of its sides (eqs. 3.12-3.14), w at its middle, its point values at its
// four sides (E, W, N, S: +x, -x, +z, -z) and the fluxes through the sides of the cells.
@(private)
Shallow_Scratch :: struct {
    bottom:[SHALLOW_CELLS*SHALLOW_CELLS][5]f32, // middle, E, W, N, S
    level:[SHALLOW_CELLS*SHALLOW_CELLS]f32,
    side:[SHALLOW_CELLS*SHALLOW_CELLS][4]Shallow_Point,
    across:[(SHALLOW_CELLS+1)*SHALLOW_CELLS][3]f32, // through the sides x = const, (N+1) by row of z
    along:[SHALLOW_CELLS*(SHALLOW_CELLS+1)][3]f32,  // through the sides z = const
}

@(private)
Shallow_Point :: struct {w,h,u,v,hu,hv:f32}

@(private) SIDE_E :: 0
@(private) SIDE_W :: 1
@(private) SIDE_N :: 2
@(private) SIDE_S :: 3

// The memory of the sheets of a world and the scratch of their step: made with the first fluid that has one
// (fluid_create, fluid_set) or with the state of a world that has them (world_state_copy, world_kept_init),
// never in a step, and before what makes them changes the world (shallows_start). False without memory, the
// world as it was.
@(private)
shallows_room :: proc(w:^World) -> bool {
    if w.fluid_shallows!=nil {return true}
    a:=w.allocator
    grids,e0:=make([]Shallow_Grid,w.desc.fluid_capacity,a)
    scratch:^Shallow_Scratch
    e1:=e0
    if e0==nil && !w.kept {scratch,e1=new(Shallow_Scratch,a)}
    if e0!=nil || e1!=nil {
        delete(grids,a)
        free(scratch,a)
        return false
    }
    w.fluid_shallows,w.shallow_scratch=grids,scratch
    return true
}

// The sheets become state of a world that has their memory (shallows_room); after a copy put the world back to
// before them, they start empty, and every chunk of the fluids is stamped, so the next copy takes them.
@(private)
shallows_start :: proc(w:^World) {
    if w.shallowed {return}
    for &g in w.fluid_shallows {g={}}
    w.shallowed=true
    for k in 0..<base.chunks_of(int(w.fluid_high)) {stamp(w,.Fluids,i32(k*base.CHUNK))}
}

@(private)
shallows_free :: proc(w:^World) {
    a:=w.allocator
    delete(w.fluid_shallows,a)
    free(w.shallow_scratch,a)
    w.fluid_shallows,w.shallow_scratch=nil,nil
}

// The radius of the widest circle of a profile and the height over the floor where it is.
@(private)
shallow_widest :: proc "contextless" (points:[]Path_Point) -> (radius,height:f32) {
    floor:=points[0].position.y
    for p in points {
        if p.position.x>=radius {radius,height=p.position.x,p.position.y-floor}
    }
    return
}

// The height over the floor of the inside of a profile at a distance from the axis, up to its widest circle:
// 0 over the floor, then up the segments that widen (a bowl).
@(private)
shallow_bottom_at :: proc "contextless" (points:[]Path_Point,away:f32) -> f32 {
    floor:=points[0].position.y
    if away<=points[0].position.x {return 0}
    for i in 0..<len(points)-1 {
        a,b:=points[i].position,points[i+1].position
        if !(b.x>a.x) {
            if b.x<a.x {break} // it narrows: past the widest circle
            continue
        }
        if away<=b.x {return a.y-floor+(away-a.x)/(b.x-a.x)*(b.y-a.y)}
    }
    _,top:=shallow_widest(points)
    return top
}

// Fills the sheet of a vessel with its volume at rest: its bottom from the profile, the depth over it to the
// level. False when the level is over the widest circle, where the sheet holds no liquid.
@(private)
// Of a box (box over 0, half its depth), the grid spans the larger of its half width and depth; a cell is wet
// within its depth, its bottom by its distance along x, raised to the top of its obstacle over it, and the cells
// of a closed gate (the column of cells the gate's x falls in) are walls, the liquid at `level` behind it only.
shallow_fill :: proc "contextless" (g:^Shallow_Grid,points:[]Path_Point,level:f32,box:f32=0,obstacle:=[3]f32{},gate:f32=0,gate_open:=true) -> bool {
    N::SHALLOW_CELLS
    widest,at:=shallow_widest(points)
    if !(widest>0) || level>at && gate==0 {return false}
    half:=max(widest,box)
    g^={half=half}
    dx:=2*half/N
    for k in 0..=N {
        for j in 0..=N {
            x,z:=-half+f32(j)*dx,-half+f32(k)*dx
            away:=box>0?abs(x):cmath.sqrt(x*x+z*z)
            bottom:=shallow_bottom_at(points,min(away,widest))
            if box>0 && obstacle[2]>0 && x>=obstacle[0] && x<=obstacle[1] {bottom=max(bottom,obstacle[2])}
            g.bottom[k*(N+1)+j]=bottom
        }
    }
    held:=box>0 && gate!=0 && !gate_open
    wall:=int((gate+half)/dx)
    for k in 0..<N {
        for j in 0..<N {
            x,z:=-half+(f32(j)+0.5)*dx,-half+(f32(k)+0.5)*dx
            c:=k*N+j
            if box>0 ? abs(x)>widest || abs(z)>box : x*x+z*z>widest*widest {continue}
            if held && j==wall {continue}
            g.wet[c]=1
            if held && j>wall {continue}
            g.h[c]=max(level-shallow_cell_bottom(g,j,k),0)
        }
    }
    return true
}

// Lifts the gate of a box: the cells it walled off join the liquid, dry (in the sheet and in the volume of fluid).
@(private)
vessel_gate_lift :: proc "contextless" (w:^World,index:i32) #no_bounds_check {
    N::SHALLOW_CELLS
    f:=&w.fluids[index]
    if int(index)>=len(w.fluid_shallows) {return}
    g:=&w.fluid_shallows[index]
    if !(g.half>0) {return}
    stamp(w,.Fluids,index)
    // Stepped again though it stands still: the liquid of the dam is not at rest once the gate is gone.
    f.steps=0
    widest,_:=shallow_widest(fluid_points(w,index))
    dx:=2*g.half/N
    for k in 0..<N {
        for j in 0..<N {
            x,z:=-g.half+(f32(j)+0.5)*dx,-g.half+(f32(k)+0.5)*dx
            if abs(x)<=widest && abs(z)<=f.box && g.wet[k*N+j]==0 {g.wet[k*N+j],g.h[k*N+j]=1,0}
        }
    }
    if vof:=fluid_vof(w,index);vof!=nil {
        vof_stamp(w,index)
        vof.made+=1
        n,m:=int(vof.n),int(vof.m)
        for k in 0..<n {
            for i in 0..<n {
                x,z:=-vof.half+(f32(i)+0.5)*vof.cell,-vof.half+(f32(k)+0.5)*vof.cell
                si:=clamp(int((x+g.half)/dx),0,N-1)
                sk:=clamp(int((z+g.half)/dx),0,N-1)
                if g.wet[sk*N+si]==0 || abs(x)>widest || abs(z)>f.box {continue}
                bottom:=shallow_cell_bottom(g,si,sk)
                for j in 0..<m {
                    if (f32(j)+0.5)*vof.cell>=bottom {vof.solid[vof_cell(i,j,k)]=0}
                }
            }
        }
    }
}

// B at the middle of a cell: the mean of its corners (eq. 3.12).
@(private)
shallow_cell_bottom :: #force_inline proc "contextless" (g:^Shallow_Grid,j,k:int) -> f32 {
    N::SHALLOW_CELLS
    return 0.25*(g.bottom[k*(N+1)+j]+g.bottom[k*(N+1)+j+1]+g.bottom[(k+1)*(N+1)+j]+g.bottom[(k+1)*(N+1)+j+1])
}

// Whether every discharge of a sheet is under SHALLOW_QUIET.
@(private)
shallow_quiet :: proc "contextless" (g:^Shallow_Grid) -> bool #no_bounds_check {
    for q in g.hu {if abs(q)>SHALLOW_QUIET {return false}}
    for q in g.hv {if abs(q)>SHALLOW_QUIET {return false}}
    return true
}

// The generalized minmod of the three slopes of eq. 3.18: the least in size when they agree in sign, else 0.
@(private)
shallow_minmod :: #force_inline proc "contextless" (back,middle,ahead:f32) -> f32 {
    a,b,c:=SHALLOW_THETA*back,middle,SHALLOW_THETA*ahead
    if a>0 && b>0 && c>0 {return min(a,b,c)}
    if a<0 && b<0 && c<0 {return max(a,b,c)}
    return 0
}

// The velocity of a discharge over a depth, desingularized where the depth is nearly zero (eq. 3.24); where
// h^4 >= eps the formula is q / h, which it takes without the root.
@(private)
shallow_velocity :: #force_inline proc "contextless" (h,q,eps:f32) -> f32 {
    h4:=h*h*h*h
    if h4>=eps {return q/h}
    return cmath.SQRT_TWO*h*q/cmath.sqrt(h4+eps)
}

// One step of the sheet of a fluid over dt, under gravity g (m/s2) with its vessel accelerating `push` across
// (m/s2, less the gravity across): substeps of the largest size Theorem 3.1 allows.
@(private)
shallow_step :: proc "contextless" (w:^World,index:int,push:[2]f32,g,dt:f32) #no_bounds_check {
    N::SHALLOW_CELLS
    grid:=&w.fluid_shallows[index]
    sc:=w.shallow_scratch
    if sc==nil || !(grid.half>0) || !(g>0) {return}
    dx:=2*grid.half/N
    eps:=SHALLOW_DRY*SHALLOW_DRY*SHALLOW_DRY*SHALLOW_DRY
    tilt:=push/g // the bottom rises by tilt . (x, z)
    // B with the tilt at a corner, at the middles of the sides and at the middle of a cell (eqs. 3.12-3.14).
    corner :: #force_inline proc "contextless" (grid:^Shallow_Grid,tilt:[2]f32,dx:f32,j,k:int) -> f32 {
        return grid.bottom[k*(N+1)+j]+tilt.x*(-grid.half+f32(j)*dx)+tilt.y*(-grid.half+f32(k)*dx)
    }
    for k in 0..<N {
        for j in 0..<N {
            c:=k*N+j
            if grid.wet[c]==0 {continue}
            b00,b10,b01,b11:=corner(grid,tilt,dx,j,k),corner(grid,tilt,dx,j+1,k),corner(grid,tilt,dx,j,k+1),corner(grid,tilt,dx,j+1,k+1)
            sc.bottom[c]={0.25*(b00+b10+b01+b11),0.5*(b10+b11),0.5*(b00+b01),0.5*(b01+b11),0.5*(b00+b10)}
        }
    }
    left:=dt
    for _ in 0..<SHALLOW_SUBSTEPS {
        if !(left>0) {break}
        for c in 0..<N*N {sc.level[c]=grid.h[c]+sc.bottom[c][0]}
        // The point values of every wet cell.
        for k in 0..<N {
            for j in 0..<N {
                c:=k*N+j
                if grid.wet[c]==0 {continue}
                be,bw,bn,bs:=sc.bottom[c][1],sc.bottom[c][2],sc.bottom[c][3],sc.bottom[c][4]
                mine:=[3]f32{sc.level[c],grid.hu[c],grid.hv[c]}
                // A neighbour that is wall is this cell mirrored across their side.
                near :: #force_inline proc "contextless" (grid:^Shallow_Grid,sc:^Shallow_Scratch,mine:[3]f32,j,k,flip:int) -> [3]f32 {
                    if j<0 || k<0 || j>=N || k>=N || grid.wet[k*N+j]==0 {
                        out:=mine
                        out[flip]=-out[flip]
                        return out
                    }
                    c:=k*N+j
                    return {sc.level[c],grid.hu[c],grid.hv[c]}
                }
                east,west:=near(grid,sc,mine,j+1,k,1),near(grid,sc,mine,j-1,k,1)
                north,south:=near(grid,sc,mine,j,k+1,2),near(grid,sc,mine,j,k-1,2)
                sx,sz:[3]f32
                for q in 0..<3 {
                    sx[q]=shallow_minmod((mine[q]-west[q])/dx,(east[q]-west[q])/(2*dx),(east[q]-mine[q])/dx)
                    sz[q]=shallow_minmod((mine[q]-south[q])/dx,(north[q]-south[q])/(2*dx),(north[q]-mine[q])/dx)
                }
                // w over the bottom at the four sides (eqs. 3.20-3.23).
                we,ww:=mine[0]+0.5*dx*sx[0],mine[0]-0.5*dx*sx[0]
                if we<be {we,ww=be,2*mine[0]-be} else if ww<bw {we,ww=2*mine[0]-bw,bw}
                wn,ws:=mine[0]+0.5*dx*sz[0],mine[0]-0.5*dx*sz[0]
                if wn<bn {wn,ws=bn,2*mine[0]-bn} else if ws<bs {wn,ws=2*mine[0]-bs,bs}
                put :: #force_inline proc "contextless" (p:^Shallow_Point,w,b,hu,hv,eps:f32) {
                    h:=max(w-b,0)
                    u,v:=shallow_velocity(h,hu,eps),shallow_velocity(h,hv,eps)
                    p^={w=w,h=h,u=u,v=v,hu=h*u,hv=h*v}
                }
                put(&sc.side[c][SIDE_E],we,be,mine[1]+0.5*dx*sx[1],mine[2]+0.5*dx*sx[2],eps)
                put(&sc.side[c][SIDE_W],ww,bw,mine[1]-0.5*dx*sx[1],mine[2]-0.5*dx*sx[2],eps)
                put(&sc.side[c][SIDE_N],wn,bn,mine[1]+0.5*dx*sz[1],mine[2]+0.5*dx*sz[2],eps)
                put(&sc.side[c][SIDE_S],ws,bs,mine[1]-0.5*dx*sz[1],mine[2]-0.5*dx*sz[2],eps)
            }
        }
        // The fluxes through every side of a wet cell (eq. 3.17), and the fastest speeds of the substep.
        fastest:=f32(0)
        flux :: #force_inline proc "contextless" (a,b:Shallow_Point,g:f32,normal:int,fastest:^f32) -> (out:[3]f32) {
            // Along the normal (x: u, z: v): F = (h u, h u^2 + g h^2 / 2, h u v), G alike.
            un,bn:=normal==0?a.u:a.v,normal==0?b.u:b.v
            ca,cb:=cmath.sqrt(g*a.h),cmath.sqrt(g*b.h)
            plus:=max(un+ca,bn+cb,0)
            minus:=min(un-ca,bn-cb,0)
            fastest^=max(fastest^,plus,-minus)
            if !(plus-minus>0) {return}
            fa,fb:[3]f32
            if normal==0 {
                fa={a.hu,a.hu*a.u+0.5*g*a.h*a.h,a.hu*a.v}
                fb={b.hu,b.hu*b.u+0.5*g*b.h*b.h,b.hu*b.v}
            } else {
                fa={a.hv,a.hv*a.u,a.hv*a.v+0.5*g*a.h*a.h}
                fb={b.hv,b.hv*b.u,b.hv*b.v+0.5*g*b.h*b.h}
            }
            ua,ub:=[3]f32{a.w,a.hu,a.hv},[3]f32{b.w,b.hu,b.hv}
            span:=plus-minus
            return (plus*fa-minus*fb)/span+(plus*minus/span)*(ub-ua)
        }
        mirror :: #force_inline proc "contextless" (p:Shallow_Point,normal:int) -> Shallow_Point {
            out:=p
            if normal==0 {out.u,out.hu=-p.u,-p.hu} else {out.v,out.hv=-p.v,-p.hv}
            return out
        }
        for k in 0..<N {
            for j in 0..=N {
                l,r:=j-1,j
                lw,rw:=l>=0 && grid.wet[k*N+l]!=0,r<N && grid.wet[k*N+r]!=0
                out:[3]f32
                if lw && rw {out=flux(sc.side[k*N+l][SIDE_E],sc.side[k*N+r][SIDE_W],g,0,&fastest)}
                else if lw {out=flux(sc.side[k*N+l][SIDE_E],mirror(sc.side[k*N+l][SIDE_E],0),g,0,&fastest)}
                else if rw {out=flux(mirror(sc.side[k*N+r][SIDE_W],0),sc.side[k*N+r][SIDE_W],g,0,&fastest)}
                sc.across[k*(N+1)+j]=out
            }
        }
        for k in 0..=N {
            for j in 0..<N {
                s,n:=k-1,k
                sw,nw:=s>=0 && grid.wet[s*N+j]!=0,n<N && grid.wet[n*N+j]!=0
                out:[3]f32
                if sw && nw {out=flux(sc.side[s*N+j][SIDE_N],sc.side[n*N+j][SIDE_S],g,1,&fastest)}
                else if sw {out=flux(sc.side[s*N+j][SIDE_N],mirror(sc.side[s*N+j][SIDE_N],1),g,1,&fastest)}
                else if nw {out=flux(mirror(sc.side[n*N+j][SIDE_S],1),sc.side[n*N+j][SIDE_S],g,1,&fastest)}
                sc.along[k*N+j]=out
            }
        }
        // Theorem 3.1: dt <= dx / 4a.
        step:=left
        if fastest>0 {step=min(step,dx/(4*fastest))}
        for k in 0..<N {
            for j in 0..<N {
                c:=k*N+j
                if grid.wet[c]==0 {continue}
                be,bw,bn,bs:=sc.bottom[c][1],sc.bottom[c][2],sc.bottom[c][3],sc.bottom[c][4]
                h:=grid.h[c]
                change:=(sc.across[k*(N+1)+j+1]-sc.across[k*(N+1)+j]+sc.along[(k+1)*N+j]-sc.along[k*N+j])/dx
                // The source of the bottom (eq. 3.16): -g (w - B) dB.
                grid.h[c]=max(h-step*change[0],0)
                grid.hu[c]+=step*(-change[1]-g*h*(be-bw)/dx)
                grid.hv[c]+=step*(-change[2]-g*h*(bn-bs)/dx)
                if grid.h[c]==0 {grid.hu[c],grid.hv[c]=0,0}
            }
        }
        left-=step
        w.stats.shallow_substeps+=1
    }
    if left>0 {w.stats.shallow_dropped+=1}
    shallow_pour(w,index,dt)
    shallow_walls_met(w,index)
}

// The liquid of a sheet that meets a wall: of the wet cells by a wall, the one whose water moves toward it fastest
// past a free fall across a cell, sqrt(2 g dx) (vof_walls_met), and their water. A sheet traps no air.
@(private)
shallow_walls_met :: proc "contextless" (w:^World,index:int) #no_bounds_check {
    N::SHALLOW_CELLS
    f:=&w.fluids[index]
    grid:=&w.fluid_shallows[index]
    dx:=2*grid.half/N
    fall:=cmath.sqrt(2*max(-w.gravity.y,0)*dx)
    speed,volume:f32
    for k in 0..<N {
        for j in 0..<N {
            c:=k*N+j
            if grid.wet[c]==0 || !(grid.h[c]>SHALLOW_DRY) {continue}
            for d in ([4][2]int{{1,0},{-1,0},{0,1},{0,-1}}) {
                jj,kk:=j+d.x,k+d.y
                if jj>=0 && kk>=0 && jj<N && kk<N && grid.wet[kk*N+jj]!=0 {continue}
                toward:=(f32(d.x)*grid.hu[c]+f32(d.y)*grid.hv[c])/grid.h[c]
                if toward>=fall {speed,volume=max(speed,toward),volume+grid.h[c]*dx*dx}
            }
        }
    }
    f.impact,f.impact_volume=speed,volume
}

// What is poured into the middle of a sheet over dt, spread over the wet cells within a quarter of its half
// width, and what then stands over the rim of its vessel spilt.
@(private)
shallow_pour :: proc "contextless" (w:^World,index:int,dt:f32) #no_bounds_check {
    N::SHALLOW_CELLS
    f:=&w.fluids[index]
    grid:=&w.fluid_shallows[index]
    dx:=2*grid.half/N
    // The stream falls from its spout to the surface over the middle of the sheet.
    c:=(N/2)*N+N/2
    pour_stream(f,grid.h[c]+shallow_cell_bottom(grid,N/2,N/2),-w.gravity.y,dt)
    if f.pour>0 {
        reach:=0.25*grid.half
        count:=0
        for k in 0..<N {
            for j in 0..<N {
                x,z:=-grid.half+(f32(j)+0.5)*dx,-grid.half+(f32(k)+0.5)*dx
                if grid.wet[k*N+j]!=0 && x*x+z*z<=reach*reach {count+=1}
            }
        }
        if count>0 {
            rise:=f.pour*dt/(f32(count)*dx*dx)
            for k in 0..<N {
                for j in 0..<N {
                    x,z:=-grid.half+(f32(j)+0.5)*dx,-grid.half+(f32(k)+0.5)*dx
                    if grid.wet[k*N+j]!=0 && x*x+z*z<=reach*reach {grid.h[k*N+j]+=rise}
                }
            }
        }
    }
    points:=fluid_points(w,i32(index))
    rim:=points[len(points)-1].position.y-points[0].position.y
    for k in 0..<N {
        for j in 0..<N {
            c:=k*N+j
            if grid.wet[c]==0 {continue}
            if over:=grid.h[c]+shallow_cell_bottom(grid,j,k)-rim;over>0 {grid.h[c]=max(grid.h[c]-over,0)}
        }
    }
}

// The free surface of the sheet of a fluid over (x, z) from its axis, in m over the floor, and its slope: by
// the cell averages of w = h + B, bilinear between the middles of the cells (a wall cell takes its wet
// neighbour). Not wet where the point is over a wall or the cell under it is dry.
@(private)
shallow_surface :: proc "contextless" (g:^Shallow_Grid,x,z:f32) -> (height:f32,slope:[2]f32,wet:bool) #no_bounds_check {
    N::SHALLOW_CELLS
    if !(g.half>0) {return}
    dx:=2*g.half/N
    fx,fz:=(x+g.half)/dx-0.5,(z+g.half)/dx-0.5
    j0,k0:=clamp(int(cmath.floor(fx)),0,N-2),clamp(int(cmath.floor(fz)),0,N-2)
    tx,tz:=clamp(fx-f32(j0),0,1),clamp(fz-f32(k0),0,1)
    at :: #force_inline proc "contextless" (g:^Shallow_Grid,j,k,fj,fk:int) -> f32 {
        jj,kk:=j,k
        if g.wet[kk*N+jj]==0 {jj,kk=fj,fk}
        if g.wet[kk*N+jj]==0 {return 0}
        return g.h[kk*N+jj]+shallow_cell_bottom(g,jj,kk)
    }
    // The cell the point is in, the one each corner of the bilinear falls back to.
    cj,ck:=clamp(int(cmath.floor((x+g.half)/dx)),0,N-1),clamp(int(cmath.floor((z+g.half)/dx)),0,N-1)
    if g.wet[ck*N+cj]==0 || !(g.h[ck*N+cj]>0) {return}
    s00,s10:=at(g,j0,k0,cj,ck),at(g,j0+1,k0,cj,ck)
    s01,s11:=at(g,j0,k0+1,cj,ck),at(g,j0+1,k0+1,cj,ck)
    low,high:=s00+(s10-s00)*tx,s01+(s11-s01)*tx
    height=low+(high-low)*tz
    slope={((s10-s00)*(1-tz)+(s11-s01)*tz)/dx,(high-low)/dx}
    return height,slope,true
}

// The free surface of the sheet of a vessel at each cell, less its still level (m), and the half width of its
// grid. A wall cell takes the mean of its wet neighbours across a side (0 without one), so what reads the
// surface between the middles of cells near the wall reads the liquid. False for a fluid without a sheet or a
// handle that is gone.
fluid_shallow_heights :: proc(w:^World,h:Fluid_Handle,out:^[SHALLOW_CELLS*SHALLOW_CELLS]f32) -> (half:f32,ok:bool) {
    f,index:=fluid_read(w,h)
    if f==nil || f.motion!=.Shallow && f.motion!=.Vof || !w.shallowed || int(index)>=len(w.fluid_shallows) {return}
    g:=&w.fluid_shallows[index]
    if !(g.half>0) {return}
    N::SHALLOW_CELLS
    for k in 0..<N {
        for j in 0..<N {
            c:=k*N+j
            if g.wet[c]!=0 {out[c]=g.h[c]+shallow_cell_bottom(g,j,k)-f.depth}
        }
    }
    for k in 0..<N {
        for j in 0..<N {
            c:=k*N+j
            if g.wet[c]!=0 {continue}
            sum,count:f32
            for d in ([4][2]int{{1,0},{-1,0},{0,1},{0,-1}}) {
                jj,kk:=j+d.x,k+d.y
                if jj<0 || kk<0 || jj>=N || kk>=N || g.wet[kk*N+jj]==0 {continue}
                sum+=out[kk*N+jj]
                count+=1
            }
            out[c]=count>0?sum/count:0
        }
    }
    return g.half,true
}

// A stream poured into a vessel (Fluid_Desc.pour, pour_height, pour_spout): it leaves the spout at the speed its
// flow takes through it, v0 = 4 Q / (pi d^2), falls freely to the surface, v = sqrt(v0^2 + 2 g h) (no drag, no
// break-up: declared), and narrows as it speeds up, D = sqrt(4 Q / (pi v)) (continuity).
//
// The air it takes in: Zhu, Oguz & Prosperetti 2000 (J. Fluid Mech. 404:151) find that a jet whose surface is not
// disturbed takes in none, even at the Reynolds and Froude numbers earlier work gave as thresholds (sec. 5); a
// disturbance, made in their experiments by a rapid increase of its flow, opens a cavity whose bottom pinches off
// into bubbles, of a volume V = c_v Fr^(1/3) D^3 (eq. 3.11, c_v about 2, Fr = v^2 / (g D)), about proportional to
// the size of the disturbance. Here a rise of the pour of POUR_DISTURBANCE over a step disturbs the stream (the
// smallest bulges they measured were 1.15 jets across) and opens one such cavity.
//
// A steady stream from a real spout is turbulent, and its rough surface takes in air steadily once it meets the
// pool fast enough (pour_aerates). The rate is the correlation of Bin 1993 (Chem. Eng. Sci. 48:3585, eq. 37) for
// vertical jets, Q_A / Q = 0.04 Fr_j^0.28 (L_j / d_0)^0.4, Fr_j = V_j^2 / (g d_0), with V_j the speed it meets the
// pool at, d_0 the spout and L_j the fall; Bin gives it for L_j / d_0 up to 100 (longer falls are taken at 100). The
// least speed is McKeogh & Ervine 1981 (Chem. Eng. Sci. 36:1161), table 1, which ties it to the turbulence of the
// jet: 3.6 m/s at 0.3 %, 1.0 m/s at 3 %, 0.8 m/s at 8 %. A pour from a spout is taken as their medium turbulent jet,
// 3 % (declared: the turbulence of a spout is not known), which also gives its break-up length, table 2,
// L = 17.4 Q^0.31 (m, Q in m3/s): past it the jet falls apart into drops and the fall counts up to it.
POUR_SPOUT :: f32(0.01)        // m across, when Fluid_Desc.pour_spout is 0
POUR_DISTURBANCE :: f32(0.15)  // the share a pour rises by over a step that disturbs its stream
POUR_CAVITY :: f32(2)          // c_v of Zhu et al. eq. 3.11
POUR_ONSET :: f32(1.0)         // m/s a jet of 3 % turbulence takes in air from (McKeogh & Ervine table 1)

// The air the stream poured into a vessel took in over the last step dt, as it meets the surface `surface` m over
// the floor in gravity g: what it takes in steadily (pour_aerates), and the cavity of a disturbance when the pour
// rose by POUR_DISTURBANCE (pour_entrains). The pour of this step is kept.
@(private)
pour_stream :: proc "contextless" (f:^Fluid,surface,g,dt:f32) {
    f.entrained,f.entrained_speed,f.entrained_radius=0,0,0
    if f.pour>0 {
        fall:=f.pour_height-surface
        speed,diameter:=pour_jet(f.pour,f.pour_spout,fall,g)
        f.entrained=pour_aerates(f.pour,f.pour_spout,fall,g)*dt
        if f.pour>f.poured*(1+POUR_DISTURBANCE) {f.entrained+=pour_entrains(speed,diameter,g)}
        if f.entrained>0 {
            f.entrained_speed=speed
            f.entrained_radius=pour_hinze(f.pour,f.pour_spout,speed,f.density,f.surface_tension)
        }
    }
    f.poured=f.pour
}

// The speed (m/s) and diameter (m) of a stream of flow (m3/s) out of a spout (m across; 0 POUR_SPOUT) where it
// meets the surface `fall` m below, in gravity g.
pour_jet :: proc "contextless" (flow,spout,fall,g:f32) -> (speed,diameter:f32) {
    if !(flow>0) {return}
    d:=spout>0?spout:POUR_SPOUT
    v0:=4*flow/(PI*d*d)
    speed=cmath.sqrt(v0*v0+2*max(g,0)*max(fall,0))
    diameter=cmath.sqrt(4*flow/(PI*speed))
    return
}

// The air (m3) the cavity a disturbance of a stream of that speed and diameter opens takes in (Zhu et al. eq. 3.11).
pour_entrains :: proc "contextless" (speed,diameter,g:f32) -> f32 {
    if !(speed>0) || !(diameter>0) || !(g>0) {return 0}
    froude:=speed*speed/(g*diameter)
    return POUR_CAVITY*math.pow_det(froude,1.0/3)*diameter*diameter*diameter
}

// The air (m3/s) a steady stream of flow (m3/s) out of a spout (m across; 0 POUR_SPOUT) falling `fall` m in gravity
// g takes in where it meets the pool: Bin eq. 37 over POUR_ONSET, none under it.
pour_aerates :: proc "contextless" (flow,spout,fall,g:f32) -> f32 {
    if !(flow>0) || !(fall>0) || !(g>0) {return 0}
    speed,_:=pour_jet(flow,spout,fall,g)
    if !(speed>=POUR_ONSET) {return 0}
    d:=spout>0?spout:POUR_SPOUT
    length:=min(fall,17.4*math.pow_det(flow,0.31),100*d)
    return 0.04*math.pow_det(speed*speed/(g*d),0.28)*math.pow_det(length/d,0.4)*flow
}

// The bubbles a plunging stream takes in are broken by the turbulence of the pool under it down to the Hinze scale,
// under which surface tension holds them (Deane & Stokes 2002, Nature 418:839, eq. 4):
//     a_H = 2^(-8/5) eps^(-2/5) (We_c sigma / rho)^(3/5)
// with the critical Weber number of the bubbles of a plunging jet, We_c = 3 (Li et al. 2025, Water Resour. Res.
// 61:e2024WR038386, sec. 3.1, fig. 8; Deane & Stokes measured 4.7 in breaking waves). Under a_H their numbers go as
// a^(-3/2), over it as a^(-10/3) (Deane & Stokes fig. 4): a_H is where they are most. eps, the rate the jet's
// kinetic energy is dissipated per unit mass, is taken as all of it, Q V^2 / 2, spread over the cone of bubbles
// under it: as deep as Bin 1993 eq. 54 gives their penetration, H_p = 61 (V0 d0)^1.36 m for V0 d0 under 0.01 m2/s
// and 2.4 (V0 d0)^0.66 over it (fig. 29), and as wide as McKeogh & Ervine's table 3, 0.22 H_p (declared: where the
// energy goes is not measured). At 5 cL/s from a 1 cm spout meeting the water at 2.4 m/s this gives 11 W/kg and
// a_H = 0.8 mm, as Deane & Stokes found under a breaking wave (12 W/kg, 1 mm).
POUR_WEBER :: f32(3) // the critical Weber number of the bubbles of a plunging jet (Li et al. 2025)

// m: the Hinze radius of the bubbles a stream of flow (m3/s) out of a spout (m; 0 POUR_SPOUT) meeting a liquid of
// density (kg/m3) and surface tension (N/m) at `speed` (m/s) takes in; 0 without surface tension.
pour_hinze :: proc "contextless" (flow,spout,speed,density,surface_tension:f32) -> f32 {
    if !(flow>0) || !(speed>0) || !(density>0) || !(surface_tension>0) {return 0}
    d:=spout>0?spout:POUR_SPOUT
    v0:=4*flow/(PI*d*d)
    depth:=v0*d<0.01?61*math.pow_det(v0*d,1.36):2.4*math.pow_det(v0*d,0.66)
    cone:=PI*(0.22*depth)*(0.22*depth)*depth/3
    eps:=0.5*flow*speed*speed/cone
    return math.pow_det(f32(2),-1.6)*math.pow_det(eps,-0.4)*math.pow_det(POUR_WEBER*surface_tension/density,0.6)
}

// How a volume of fluid takes what is poured into it (Fluid_Desc.pour_form). Source: into the columns within a
// quarter of its half width, without momentum (vof_pour). Stream: where the stream meets it, with the stream's
// momentum. A jet holds together down to its break-up length, McKeogh & Ervine's 17.4 Q^0.31 at 3 % turbulence
// (pour_aerates); past it, it has broken into drops of the volume of its fastest-growing wave, lambda = 4.508 D
// (Rayleigh 1878, Proc. Lond. Math. Soc. 10:4, eq. 18), d = (1.5 lambda / D)^(1/3) D = 1.891 D. A drop the air
// meets faster than its critical Weber number allows, We = rho_a V^2 d / sigma over We_c = 12 (1 + 1.077 On^1.6),
// On = mu / sqrt(rho d sigma) (Pilch & Erdman 1987, Int. J. Multiphase Flow 13:741, eqs. 1, 2, 5), breaks into
// fragments of at most We_c sigma / (rho_a V^2) (their eq. 32, the conventional estimate: their eq. 33 corrects it by
// the velocity of the cloud of fragments, which a drop falling in still air keeps about its own; declared). V is
// the speed the stream meets the surface at (no drag, declared); in a vacuum (Fluid_Desc.ambient 0) nothing breaks
// a drop. Stream is the realistic form, and dearer: a liquid pushed at the stream's speed takes smaller substeps.
Pour_Form :: enum u32 {Source, Stream}

POUR_RAYLEIGH :: f32(4.508) // the wavelength of the fastest-growing disturbance of a jet, in diameters (Rayleigh eq. 18)

// m: across what the stream poured into a vessel is where it meets the surface: the jet (pour_jet) down to its
// break-up length, past it its drops, broken further by the air of density `air` (kg/m3); flow m3/s, spout m (0
// POUR_SPOUT), fall m, gravity g; the liquid's density, viscosity and surface tension. Whether it broke.
pour_drops :: proc "contextless" (flow,spout,fall,g,density,viscosity,surface_tension,air:f32) -> (across:f32,broken:bool) {
    speed,diameter:=pour_jet(flow,spout,fall,g)
    if !(speed>0) {return}
    length:=17.4*math.pow_det(flow,0.31)
    if !(fall>length) {return diameter,false}
    _,at_break:=pour_jet(flow,spout,length,g)
    drop:=math.pow_det(1.5*POUR_RAYLEIGH,1.0/3)*at_break
    if air>0 && surface_tension>0 && density>0 {
        on:=viscosity/cmath.sqrt(density*drop*surface_tension)
        critical:=12*(1+1.077*math.pow_det(on,1.6))
        drop=min(drop,critical*surface_tension/(air*speed*speed))
    }
    return drop,true
}
