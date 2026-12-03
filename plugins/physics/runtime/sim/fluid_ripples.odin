package mirai_physics

import "base:runtime"
import cmath "core:math"
import math "mirai:std/math"
import base "mirai:std/base"
import simd "mirai:std/simd"

// The waves the bodies in water make, felt by the bodies and drawn by the water: Tessendorf's iWave ([T]
// §5, eq. 50-52, and the code of his appendix, §8). A grid of heights over the surface of a plane, a
// prism or a path (a river, whose current carries them), RIPPLE_CELLS a side of Fluid_Waves.ripple_cell metres, around the body the fluid names to follow
// (ripple_follow), stepped with the world:
//
//   h(n+1) = o e [ (h(n) (2 - a dt) - h(n-1) - g dt^2 v(n)) / (1 + a dt) + s ]
//
// v = sqrt(-laplacian) tanh(sqrt(-laplacian) D) h ([T] 50-52; D the depth of the spectrum of a plane or of a
// prism, deep water without one), by Fluid_Waves.ripple_operator: Exact, by FFT on a grid of twice the side
// holding the heights and zeros, so the operator wraps only past RIPPLE_CELLS cells; Appendix, (G * h) / cell
// with G the 13 x 13 kernel the appendix builds, of k up to 10 by 0.01, divided by its sum G0 of deep water
// (G(0) = 1 there, under 1 with tanh(k D) of a depth), in cells of the grid (so with cells of a metre
// this is the appendix), which follows eq. 31 only for waves a few cells long. a the damping
// (ripple_damping, 0.3 in it); o the obstruction, 0 under the bodies and past the shore of a prism or the
// banks of a path, 1 in open water, fractional at the edges of bodies and shores (whole cells at the banks of a
// path); e the fade of the last RIPPLE_EDGE cells to the edge of the grid; s the source (the bodies, and
// fluid_ripple_push). On a path the heights of both steps are first carried by its current over the step,
// from where the water of each cell was (semi-Lagrangian, bilinear), and D is its depth at the middle of
// the grid (no source makes this choice: [T] §5 is of still water). The grid is state of the world (snapshots copy it) and the heights add to
// the surface fluid_spot finds. Choices no source makes: a body obstructs a disc in the middle of its
// waterline, half the radius of that of a sphere with the same share of its volume under the surface, so it does not ride the waves it makes and still feels those that reach its sides; its source is the
// water it displaces more than a step before (its volume under the surface grows as it goes down into
// the water, not as it rides a wave), raised evenly over the cells of a ring around it; the grid is 0 past its edge, and its
// waves fade out over its last RIPPLE_EDGE cells.

// f(1 - f) of the depth f (a share of the diameter) of a cap of a sphere whose volume is the share s of it, s =
// f^2 (3 - 2f), square-rooted: the radius of its waterline over that of the sphere is 2 sqrt(f (1 - f)).
@(private)
ripple_cap_chord :: proc "contextless" (s:f32) -> f32 {
    lo,hi:=f32(0),f32(1)
    for _ in 0..<24 {
        f:=0.5*(lo+hi)
        if f*f*(3-2*f)<s {lo=f} else {hi=f}
    }
    f:=0.5*(lo+hi)
    return cmath.sqrt(f*(1-f))
}

RIPPLE_CELLS :: 64 // cells across the grid of a fluid
RIPPLE_FINEST :: f32(0.05) // m: the least cell; at a tick of 1/15 s g dt^2 |k| stays under 4 there

// How v = sqrt(-laplacian) h is found.
Ripple_Operator :: enum u32 {
    Exact,    // by FFT: every wave of the grid at the speed of [T] 31-32 (the default: the accurate one)
    Appendix, // the 13 x 13 kernel of the code of [T] §8: cheaper with SIMD, true only for waves a few cells long
}
@(private) RIPPLE_REACH :: 6     // cells of the kernel each side of a cell: 13 x 13 ([T] §8)
@(private) RIPPLE_KERNEL :: 2*RIPPLE_REACH+1
@(private) RIPPLE_EDGE :: 4      // cells at the edge of the grid over which its waves fade out
@(private) RIPPLE_RING :: f32(4) // cells of the ring around the waterline of a body its source raises

// The heights of the grid of a plane, kept at each world cell modulo RIPPLE_CELLS, so moving it clears only
// the cells that come in. Plain data, copied by snapshots.
Ripple_Grid :: struct {
    now,before:[RIPPLE_CELLS*RIPPLE_CELLS]f32, // m over the surface of the plane, at this step and the one before
    low:[2]i32,  // the world cell of its lowest corner
    cell:f32,    // m of its cells when placed
    placed:b32,
    riding:[RIPPLE_BODIES]Ripple_Body, // the bodies in its plane a step before
    riding_count:i32,
    _:u32,       // zero: no padding, its bytes are hashed (world_hash)
}
#assert(size_of(Ripple_Grid)==2*RIPPLE_CELLS*RIPPLE_CELLS*4+24+RIPPLE_BODIES*size_of(Ripple_Body))

// A body in the plane of a grid at a step: what of it was under the surface.
Ripple_Body :: struct {
    body:Body_Handle,
    volume:f32, // m3
    _:u32,      // zero: no padding
}
#assert(size_of(Ripple_Body)==16)

// What a step of a grid works in, made with the grids in a world that steps (ripples_make), so a step neither
// allocates nor clears more than it must: open and source are set each step, the rest overwritten whole (the
// border of padded is never written: 0 for the kernel).
@(private)
Ripple_Scratch :: struct {
    open,source,v,next:[RIPPLE_CELLS*RIPPLE_CELLS]f32,
    padded:[(RIPPLE_CELLS+2*RIPPLE_REACH)*(RIPPLE_CELLS+2*RIPPLE_REACH)]f32,
    now,before:[RIPPLE_CELLS*RIPPLE_CELLS]f32, // ripple_carry
}

// |k| tanh(|k| D) / M^2 of the waves of ripple_exact by |kx| and |kz| in steps of the grid, of a depth and a cell:
// derived from them alone (outside snapshots), made again when they change.
@(private)
Ripple_Factors :: struct {
    table:[(RIPPLE_WIDE/2+1)*(RIPPLE_WIDE/2+1)]f32,
    depth,cell:f32,
    made:bool,
}

// The kernel of a depth in cells, derived from it alone (outside snapshots): one for each fluid slot.
@(private)
Ripple_Kernel :: struct {
    taps:[RIPPLE_KERNEL*RIPPLE_KERNEL]f32,
    depth:f32, // in cells; 0 deep water
    made:bool,
}

// J0, the Bessel function of the first kind of order 0, by its integral (1 / pi) int_0^pi cos(x sin t) dt at
// the midpoints of 256 steps: for x up to 90, eight steps or more to a turn of the cosine.
@(private)
bessel_j0 :: proc "contextless" (x:f64) -> f64 {
    N::256
    sum:f64
    for i in 0..<N {sum+=cmath.cos(x*cmath.sin((f64(i)+0.5)*cmath.PI/N))}
    return sum/N
}

// The kernel of the appendix: G(r) = sum k^2 exp(-sigma k^2) J0(k r) / sum k^2 exp(-sigma k^2), k from 0 to 10
// by 0.01, sigma 1; of a depth D (cells), each term also times tanh(k D) ([T] 52).
@(private)
ripple_kernel_make :: proc "contextless" (kernel:^Ripple_Kernel,depth:f32) {
    first:f64
    for i in 0..<1000 {k:=f64(i)*0.01;first+=k*k*cmath.exp(-k*k)}
    values:[RIPPLE_REACH*RIPPLE_REACH*2+1]f64 // by r^2
    made:[RIPPLE_REACH*RIPPLE_REACH*2+1]bool
    for j in -RIPPLE_REACH..=RIPPLE_REACH {
        for i in -RIPPLE_REACH..=RIPPLE_REACH {
            r2:=i*i+j*j
            if !made[r2] {
                r:=cmath.sqrt(f64(r2))
                sum:f64
                for n in 0..<1000 {
                    k:=f64(n)*0.01
                    term:=k*k*cmath.exp(-k*k)*bessel_j0(k*r)
                    if depth>0 {term*=cmath.tanh(k*f64(depth))}
                    sum+=term
                }
                values[r2],made[r2]=sum/first,true
            }
            kernel.taps[(j+RIPPLE_REACH)*RIPPLE_KERNEL+i+RIPPLE_REACH]=f32(values[r2])
        }
    }
    kernel.depth,kernel.made=depth,true
}

// Where a world cell of a grid keeps its heights.
@(private)
ripple_slot :: #force_inline proc "contextless" (x,z:i32) -> int {
    N::RIPPLE_CELLS
    return int(((z%N)+N)%N)*N+int(((x%N)+N)%N)
}

// The height of the grid of a plane over a place, bilinear, with its slope; zero off the grid or without one.
@(private)
fluid_ripple_at :: proc "contextless" (w:^World,index:i32,x,z:f32) -> (height:f32,slope:[2]f32) {
    f:=&w.fluids[index]
    cell:=f.waves.ripple_cell
    if !(cell>0) || int(index)>=len(w.fluid_ripples) {return}
    g:=&w.fluid_ripples[index]
    if !g.placed {return}
    u,v:=x/cell-0.5,z/cell-0.5 // cell (i, j) holds the height at its middle
    i0,j0:=i32(cmath.floor(u)),i32(cmath.floor(v))
    fu,fv:=u-f32(i0),v-f32(j0)
    at :: proc "contextless" (g:^Ripple_Grid,i,j:i32) -> f32 {
        if i<g.low.x || j<g.low.y || i>=g.low.x+RIPPLE_CELLS || j>=g.low.y+RIPPLE_CELLS {return 0}
        return g.now[ripple_slot(i,j)]
    }
    a,b,c,d:=at(g,i0,j0),at(g,i0+1,j0),at(g,i0,j0+1),at(g,i0+1,j0+1)
    height=(a*(1-fu)+b*fu)*(1-fv)+(c*(1-fu)+d*fu)*fv
    slope={((b-a)*(1-fv)+(d-c)*fv)/cell,((c-a)*(1-fu)+(d-b)*fu)/cell}
    return
}

// The grids of the fluids with ripples one step on, after the bodies moved: each follows its body, takes
// its obstruction and source from the bodies in it (the last step's, Fluid_Body) and steps.
@(private)
fluid_ripples_step :: proc(w:^World,dt:f32) {
    N::RIPPLE_CELLS
    if !w.rippled || len(w.fluid_ripples)==0 {return}
    for &f,index in w.fluids[:w.fluid_high] {
        if f.generation&1==0 || !(f.waves.ripple_cell>0) {continue}
        g:=&w.fluid_ripples[index]
        sc:=w.ripple_scratch
        cell:=f.waves.ripple_cell
        // The bodies in the fluid, and the one it follows.
        bodies:[RIPPLE_BODIES]Fluid_Body
        fluid:[RIPPLE_BODIES]i32
        count:=min(fluid_bodies_in(w,bodies[:],fluid[:]),RIPPLE_BODIES)
        center:=f.shape!=.Plane?0.5*(f.bounds.min.xz+f.bounds.max.xz):[2]f32{f.position.x,f.position.z}
        if g.placed {center={(f32(g.low.x)+0.5*N)*cell,(f32(g.low.y)+0.5*N)*cell}}
        for b,k in bodies[:count] {
            if fluid[k]==i32(index) && b.user_data==f.waves.ripple_follow && f.waves.ripple_follow!=0 {center=b.center.xz}
        }
        low:=[2]i32{i32(cmath.floor(center.x/cell))-N/2,i32(cmath.floor(center.y/cell))-N/2}
        if !g.placed || g.cell!=cell {
            g^={low=low,cell=cell,placed=true}
        } else if low!=g.low {
            // The cells that come in start still.
            for j in 0..<i32(N) {
                for i in 0..<i32(N) {
                    x,z:=low.x+i,low.y+j
                    if x>=g.low.x && z>=g.low.y && x<g.low.x+N && z<g.low.y+N {continue}
                    g.now[ripple_slot(x,z)],g.before[ripple_slot(x,z)]=0,0
                }
            }
            g.low=low
        }
        depth:=f.shape==.Prism?f.depth:f.waves.model==.Fourier?f.waves.spectrum.depth:0 // m
        if f.shape==.Path {
            points:=fluid_points(w,i32(index))
            middle:=path_spot(points,(f32(g.low.x)+0.5*N)*cell,(f32(g.low.y)+0.5*N)*cell)
            depth=middle.inside?middle.point.height:0
            ripple_carry(g,sc,points,f.current,cell,dt)
        }
        // Obstruction and source, logical cell (i, j) of the grid at (low + (i, j) + 0.5) cell: the shore of
        // a prism first, fractional over a cell.
        open,source:=&sc.open,&sc.source
        for &o in open {o=1}
        for &s in source {s=0}
        if f.shape==.Prism {
            points:=fluid_points(w,i32(index))
            for j in 0..<i32(N) {
                for i in 0..<i32(N) {
                    x,z:=(f32(g.low.x+i)+0.5)*cell,(f32(g.low.y+j)+0.5)*cell
                    open[int(j)*N+int(i)]=clamp(math.loop_depth(points,x,z)/cell+0.5,0,1)
                }
            }
        } else if f.shape==.Path {
            points:=fluid_points(w,i32(index))
            hint:=i32(-1)
            for j in 0..<i32(N) {
                for i in 0..<i32(N) {
                    spot:=path_spot(points,(f32(g.low.x+i)+0.5)*cell,(f32(g.low.y+j)+0.5)*cell,hint)
                    hint=spot.segment
                    open[int(j)*N+int(i)]=spot.inside?1:0
                }
            }
        }
        riding:[RIPPLE_BODIES]Ripple_Body
        riding_count:i32
        for b,k in bodies[:count] {
            if fluid[k]!=i32(index) || !(b.whole>0) {continue}
            // The water it displaces more than a step before; none the first step it is in.
            pushed:f32
            for r in g.riding[:g.riding_count] {if r.body==b.body {pushed=b.volume-r.volume}}
            riding[riding_count]={body=b.body,volume=b.volume}
            riding_count+=1
            // The waterline of a sphere of radius reach with this share of its volume under the surface: the depth
            // f (of the diameter) of a cap of volume share s = f^2 (3 - 2f), a chord of radius 2 reach sqrt(f (1 - f)).
            waterline:=b.reach*2*ripple_cap_chord(clamp(b.volume/b.whole,0,1))
            radius:=0.5*waterline // what it obstructs
            if !(radius>0) {continue}
            ring:=waterline+RIPPLE_RING*cell
            lo_i,lo_j:=i32(cmath.floor((b.center.x-ring)/cell))-g.low.x,i32(cmath.floor((b.center.z-ring)/cell))-g.low.y
            hi_i,hi_j:=i32(cmath.floor((b.center.x+ring)/cell))-g.low.x,i32(cmath.floor((b.center.z+ring)/cell))-g.low.y
            // The volume is raised evenly over the cells of the ring in the grid, so the grid gains just what it
            // displaced (as fluid_ripple_push), whatever the cells of a disc of its size come to.
            cells:int
            for pass in 0..<2 {
                for j in max(lo_j,0)..=min(hi_j,i32(N-1)) {
                    for i in max(lo_i,0)..=min(hi_i,i32(N-1)) {
                        px,pz:=(f32(g.low.x+i)+0.5)*cell-b.center.x,(f32(g.low.y+j)+0.5)*cell-b.center.z
                        d:=cmath.sqrt(px*px+pz*pz)
                        in_ring:=d>=waterline && d<ring
                        if pass==0 {
                            if in_ring {cells+=1}
                            continue
                        }
                        at:=int(j)*N+int(i)
                        open[at]*=clamp((d-radius)/cell+0.5,0,1)
                        if in_ring {source[at]+=pushed/(f32(cells)*cell*cell)}
                    }
                }
            }
        }
        g.riding,g.riding_count=riding,riding_count
        // Substeps that keep g dt^2 |k| under RIPPLE_STABLE at the largest |k| of the grid (sqrt(2) pi / cell, the
        // corner of the exact operator's), so a long step (a hitch, a world stepped coarsely) does not blow up; one
        // at the ticks of a game (3.87 at 1/15 s and the finest cell). The source rises in the first.
        substeps:=max(1,int(cmath.ceil(dt*cmath.sqrt(SPECTRUM_GRAVITY*RIPPLE_K_CORNER/(cell*RIPPLE_STABLE)))))
        for sub in 0..<substeps {
            h_dt:=dt/f32(substeps)
            // v of the heights, in logical order; past the edge the grid is 0.
            v:=&sc.v
            gravity:=SPECTRUM_GRAVITY*h_dt*h_dt
            if f.waves.ripple_operator==.Exact {
                ripple_exact(w,g,cell,depth,v,f.waves.simd)
            } else {
                kernel:=&w.ripple_kernels[index]
                if !kernel.made || kernel.depth!=depth/cell {ripple_kernel_make(kernel,depth/cell)}
                gravity/=cell
                // The heights with RIPPLE_REACH cells of 0 around them for the kernel.
                P::N+2*RIPPLE_REACH
                padded:=&sc.padded
                for j in 0..<i32(N) {
                    for i in 0..<i32(N) {padded[int(j+RIPPLE_REACH)*P+int(i+RIPPLE_REACH)]=g.now[ripple_slot(g.low.x+i,g.low.y+j)]}
                }
                // Through std/simd unless Scalar (Float: the same sums in the same order, the same bits).
                if f.waves.simd!=.Scalar {simd.conv13(f.waves.simd,&w.ripple_conv,v[:],padded[:],&kernel.taps)}
                else do for j in 0..<N {
                    for i in 0..<N {
                        sum:f32
                        for dj in 0..<RIPPLE_KERNEL {
                            row:=padded[(j+dj)*P+i:][:RIPPLE_KERNEL]
                            taps:=kernel.taps[dj*RIPPLE_KERNEL:][:RIPPLE_KERNEL]
                            for di in 0..<RIPPLE_KERNEL {sum+=taps[di]*row[di]}
                        }
                        v[j*N+i]=sum
                    }
                }
            }
            // The step.
            a:=f.waves.ripple_damping
            next:=&sc.next
            for j in 0..<N {
                for i in 0..<N {
                    slot:=ripple_slot(g.low.x+i32(i),g.low.y+i32(j))
                    edge:=min(min(i,j),min(N-1-i,N-1-j))
                    fade:=clamp(f32(edge)/RIPPLE_EDGE,0,1)
                    at:=j*N+i
                    h:=(g.now[slot]*(2-a*h_dt)-g.before[slot]-gravity*v[at])/(1+a*h_dt)+(sub==0?source[at]:0)
                    next[at]=open[at]*fade*h
                }
            }
            for j in 0..<i32(N) {
                for i in 0..<i32(N) {
                    slot:=ripple_slot(g.low.x+i,g.low.y+j)
                    g.before[slot],g.now[slot]=g.now[slot],next[int(j)*N+int(i)]
                }
            }
        }
        stamp(w,.Fluids,i32(index))
        // A body asleep where the grid moves wakes: the waves that reach it move it.
        // A path's surface falls along its points: its bounds hold it.
        low_y,high_y:=f.position.y,f.position.y
        if f.shape==.Path {low_y,high_y=f.bounds.min.y,f.bounds.max.y}
        box:=Aabb{{f32(g.low.x)*cell,low_y-RIPPLE_WAKE_DEPTH,f32(g.low.y)*cell},{f32(g.low.x+N)*cell,high_y+RIPPLE_WAKE_DEPTH,f32(g.low.y+N)*cell}}
        found:[RIPPLE_BODIES]Shape_Handle
        for h in found[:min(overlap_aabb(w,box,found[:]),RIPPLE_BODIES)] {
            shape,_:=shape_read(w,h)
            if shape==nil {continue}
            body:=&w.bodies[shape.body]
            if body.type==.Static || .Awake in body.flags {continue}
            if height,_:=fluid_ripple_at(w,i32(index),body.center.x,body.center.z);abs(height)>RIPPLE_WAKE {body_wake(w,shape.body)}
        }
    }
}

// The heights of a grid at both steps carried by the current of a path over dt: each cell takes them from
// where its water was, bilinear between the middles of the cells there (0 past the grid).
@(private)
ripple_carry :: proc "contextless" (g:^Ripple_Grid,sc:^Ripple_Scratch,points:[]Path_Point,current:Vec3,cell,dt:f32) #no_bounds_check {
    N::RIPPLE_CELLS
    now,before:=&sc.now,&sc.before
    hint:=i32(-1)
    take :: proc "contextless" (g:^Ripple_Grid,field:^[N*N]f32,u,v:f32) -> f32 {
        i0,j0:=i32(cmath.floor(u)),i32(cmath.floor(v))
        fu,fv:=u-f32(i0),v-f32(j0)
        at :: proc "contextless" (g:^Ripple_Grid,field:^[N*N]f32,i,j:i32) -> f32 {
            if i<0 || j<0 || i>=N || j>=N {return 0}
            return field[ripple_slot(g.low.x+i,g.low.y+j)]
        }
        return (at(g,field,i0,j0)*(1-fu)+at(g,field,i0+1,j0)*fu)*(1-fv)+(at(g,field,i0,j0+1)*(1-fu)+at(g,field,i0+1,j0+1)*fu)*fv
    }
    for j in 0..<i32(N) {
        for i in 0..<i32(N) {
            spot:=path_spot(points,(f32(g.low.x+i)+0.5)*cell,(f32(g.low.y+j)+0.5)*cell,hint)
            hint=spot.segment
            flow:=spot.inside?path_current(spot,current):Vec3{}
            u,v:=f32(i)-flow.x*dt/cell,f32(j)-flow.z*dt/cell
            now[int(j)*N+int(i)],before[int(j)*N+int(i)]=take(g,&g.now,u,v),take(g,&g.before,u,v)
        }
    }
    for j in 0..<i32(N) {
        for i in 0..<i32(N) {
            slot:=ripple_slot(g.low.x+i,g.low.y+j)
            g.now[slot],g.before[slot]=now[int(j)*N+int(i)],before[int(j)*N+int(i)]
        }
    }
}

// v = |k| tanh(|k| D) of the heights of a grid by FFT (D in m; 0 deep water), in logical order: the heights in
// the lowest quarter of a grid of RIPPLE_WIDE a side and zeros elsewhere, so a wave of the grid wraps into
// none of it. Its scratch is made with the grids (ripples_make).
@(private)
ripple_exact :: proc(w:^World,g:^Ripple_Grid,cell,depth:f32,v:^[RIPPLE_CELLS*RIPPLE_CELLS]f32,kind:=Wave_Simd.Scalar) #no_bounds_check {
    N,M::RIPPLE_CELLS,RIPPLE_WIDE
    work:=w.ripple_work[:M*M*2]
    column:=w.ripple_work[M*M*2:][:M*2]
    for &x in work {x=0}
    for j in 0..<i32(N) {
        for i in 0..<i32(N) {work[(int(j)*M+int(i))*2]=g.now[ripple_slot(g.low.x+i,g.low.y+j)]}
    }
    // The rows of heights out (the rest are zero), every column out and back with |k| tanh(|k| D) between,
    // then the rows of the grid back (through std/simd, each pass at once, unless Scalar). The factor of a wave depends on |kx| and |kz| alone: a table of them for
    // the depth and the cell, made again only when those change (outside snapshots: derived from them).
    F::M/2+1
    factors:=w.ripple_factors
    if !factors.made || factors.depth!=depth || factors.cell!=cell {
        step:=2*cmath.PI/(f32(M)*cell)
        for b in 0..<F {
            for a in 0..<F {
                kx,kz:=f32(a)*step,f32(b)*step
                k:=cmath.sqrt(kx*kx+kz*kz)
                factors.table[b*F+a]=k*(depth>0?cmath.tanh(min(k*depth,20)):1)/f32(M*M)
            }
        }
        factors.depth,factors.cell,factors.made=depth,cell,true
    }
    away :: #force_inline proc "contextless" (i:int) -> int {return i<M/2?i:M-i} // |the signed index of i|
    if kind!=.Scalar {
        ripple_exact_batched(w,kind,work,factors,v)
        return
    }
    for j in 0..<N {math.fft_complex(&w.ripple_fft,work[j*M*2:][:M*2],-1)}
    for i in 0..<M {
        for j in 0..<M {column[j*2],column[j*2+1]=work[(j*M+i)*2],work[(j*M+i)*2+1]}
        math.fft_complex(&w.ripple_fft,column,-1)
        for j in 0..<M {
            factor:=factors.table[away(j)*F+away(i)]
            column[j*2]*=factor
            column[j*2+1]*=factor
        }
        math.fft_complex(&w.ripple_fft,column,1)
        for j in 0..<N {work[(j*M+i)*2],work[(j*M+i)*2+1]=column[j*2],column[j*2+1]}
    }
    for j in 0..<N {
        row:=work[j*M*2:][:M*2]
        math.fft_complex(&w.ripple_fft,row,1)
        for i in 0..<N {v[j*N+i]=row[i*2]}
    }
}

// The ripple grids of a world, the kernels of their depths and, in a world that steps, the scratch of the
// exact operator: made with the first fluid that has ripples (fluid_create, fluid_set) or with the state of a
// world that has them (world_state_copy, world_kept_init), never in a step. A transaction that allocates;
// false without memory. Made again after a copy put the world back to before them, the grids start still and
// every chunk of the fluids is stamped, so the next copy takes them.
@(private)
ripples_make :: proc(w:^World) -> bool {
    if w.fluid_ripples==nil {
        d:=w.desc
        a:=w.allocator
        ok:=true
        grids,e0:=make([]Ripple_Grid,d.fluid_capacity,a)
        kernels,e1:=make([]Ripple_Kernel,d.fluid_capacity,a)
        ok=e0==nil && e1==nil
        work:[]f32
        fft:math.Fft_Complex
        scratch:^Ripple_Scratch
        factors:^Ripple_Factors
        batch:simd.Fft_Batch
        conv:simd.Conv13
        if ok && !w.kept {
            M::RIPPLE_WIDE
            e2,e3,e4:runtime.Allocator_Error
            work,e2=make([]f32,(M*M+M)*2,a)
            scratch,e3=new(Ripple_Scratch,a)
            factors,e4=new(Ripple_Factors,a)
            ok=e2==nil && e3==nil && e4==nil && math.fft_complex_init(&fft,M,a)==nil
            // what std/simd works in (Fluid_Waves.simd): the batch of the exact operator, the kernel's scratch
            ok=ok && simd.fft_batch_init(&batch,M,M,a)==nil && simd.conv13_init(&conv,RIPPLE_CELLS,RIPPLE_CELLS,a)==nil
        }
        if !ok {
            delete(grids,a);delete(kernels,a);delete(work,a);free(scratch,a);free(factors,a);math.fft_complex_destroy(&fft,a)
            simd.fft_batch_destroy(&batch,a);simd.conv13_destroy(&conv,a)
            return false
        }
        w.fluid_ripples,w.ripple_kernels,w.ripple_work,w.ripple_fft,w.ripple_scratch=grids,kernels,work,fft,scratch
        w.ripple_factors,w.ripple_batch,w.ripple_conv=factors,batch,conv
    } else if !w.rippled {
        for &g in w.fluid_ripples {g={}}
    }
    if !w.rippled {
        w.rippled=true
        for k in 0..<base.chunks_of(int(w.fluid_high)) {stamp(w,.Fluids,i32(k*base.CHUNK))}
    }
    return true
}

@(private)
ripples_free :: proc(w:^World) {
    a:=w.allocator
    delete(w.fluid_ripples,a);delete(w.ripple_kernels,a);delete(w.ripple_work,a);free(w.ripple_scratch,a);free(w.ripple_factors,a)
    math.fft_complex_destroy(&w.ripple_fft,a);simd.fft_batch_destroy(&w.ripple_batch,a);simd.conv13_destroy(&w.ripple_conv,a)
    w.fluid_ripples,w.ripple_kernels,w.ripple_work,w.ripple_fft,w.ripple_scratch,w.ripple_factors=nil,nil,nil,{},nil,nil
    w.ripple_batch,w.ripple_conv={},{}
}

// ripple_exact's transforms through std/simd, each pass of rows or columns at once: the scalar's
// passes on the same values in work (rows of heights out, every column out, times the same factor of the
// same table, and back, the rows of the grid back), so Float gives the scalar's bits.
@(private="file")
ripple_exact_batched :: proc "contextless" (w:^World,kind:Wave_Simd,work:[]f32,factors:^Ripple_Factors,v:^[RIPPLE_CELLS*RIPPLE_CELLS]f32) #no_bounds_check {
    N,M,F::RIPPLE_CELLS,RIPPLE_WIDE,RIPPLE_WIDE/2+1
    away :: #force_inline proc "contextless" (i:int) -> int {return i<M/2?i:M-i}
    b:=&w.ripple_batch
    rows :: proc "contextless" (b:^simd.Fft_Batch,kind:Wave_Simd,work:[]f32,sign:f32) #no_bounds_check {
        n:=simd.fft_batch_use(b,N)
        for j in 0..<N {
            for i in 0..<M {b.planar[2*i*n+j],b.planar[(2*i+1)*n+j]=work[(j*M+i)*2],work[(j*M+i)*2+1]}
        }
        simd.fft_batch(kind,b,sign)
        for j in 0..<N {
            for i in 0..<M {work[(j*M+i)*2],work[(j*M+i)*2+1]=b.planar[2*i*n+j],b.planar[(2*i+1)*n+j]}
        }
    }
    rows(b,kind,work,-1)
    n:=simd.fft_batch_use(b,M)
    for j in 0..<M {
        for i in 0..<M {b.planar[2*j*n+i],b.planar[(2*j+1)*n+i]=work[(j*M+i)*2],work[(j*M+i)*2+1]}
    }
    simd.fft_batch(kind,b,-1)
    for i in 0..<M {
        for j in 0..<M {
            factor:=factors.table[away(j)*F+away(i)]
            b.planar[2*j*n+i]*=factor
            b.planar[(2*j+1)*n+i]*=factor
        }
    }
    simd.fft_batch(kind,b,1)
    for j in 0..<N {
        for i in 0..<M {work[(j*M+i)*2],work[(j*M+i)*2+1]=b.planar[2*j*n+i],b.planar[(2*j+1)*n+i]}
    }
    rows(b,kind,work,1)
    for j in 0..<N {
        for i in 0..<N {v[j*N+i]=work[(j*M+i)*2]}
    }
}

// Raises the water of a fluid with ripples by a volume (m3; under 0 it sinks) over a disc of a radius (m)
// at (x, z), fractional at its edge: a drop, a splash, a blast. The source of [T] §5 that a game adds, raised
// at this step and the one before, so the water starts still and the waves spread from the next step. False for a handle that is gone, a fluid without a grid, a disc off its
// grid or values out of range.
fluid_ripple_push :: proc "contextless" (w:^World,h:Fluid_Handle,x,z,radius,volume:f32) -> bool {
    N::RIPPLE_CELLS
    f,index:=fluid_read(w,h)
    if f==nil || !(f.waves.ripple_cell>0) || int(index)>=len(w.fluid_ripples) {return false}
    g:=&w.fluid_ripples[index]
    cell:=f.waves.ripple_cell
    if !g.placed || !finite(x,z,volume) || !(radius>0 && radius<=N*cell) || !(abs(volume)<=RIPPLE_LOUDEST) {return false}
    lo_i,lo_j:=i32(cmath.floor((x-radius)/cell))-g.low.x,i32(cmath.floor((z-radius)/cell))-g.low.y
    hi_i,hi_j:=i32(cmath.floor((x+radius)/cell))-g.low.x,i32(cmath.floor((z+radius)/cell))-g.low.y
    weights:[N*N]f32
    sum:f32
    for j in max(lo_j,0)..=min(hi_j,i32(N-1)) {
        for i in max(lo_i,0)..=min(hi_i,i32(N-1)) {
            px,pz:=(f32(g.low.x+i)+0.5)*cell-x,(f32(g.low.y+j)+0.5)*cell-z
            weight:=clamp((radius-cmath.sqrt(px*px+pz*pz))/cell+0.5,0,1)
            weights[int(j)*N+int(i)]=weight
            sum+=weight
        }
    }
    if !(sum>0) {return false}
    height:=volume/(sum*cell*cell)
    for j in max(lo_j,0)..=min(hi_j,i32(N-1)) {
        for i in max(lo_i,0)..=min(hi_i,i32(N-1)) {
            slot:=ripple_slot(g.low.x+i,g.low.y+j)
            g.now[slot]+=weights[int(j)*N+int(i)]*height
            g.before[slot]+=weights[int(j)*N+int(i)]*height
        }
    }
    stamp(w,.Fluids,index)
    return true
}

@(private) RIPPLE_WIDE :: 2*RIPPLE_CELLS // side of the grid of the FFT of ripple_exact
@(private) RIPPLE_K_CORNER :: f32(cmath.SQRT_TWO*cmath.PI) // the largest |k| of a grid times its cell
@(private) RIPPLE_STABLE :: f32(4)  // g dt^2 |k| a step of the grid keeps under
RIPPLE_COARSEST :: f32(1e3)  // m: the largest cell
@(private) RIPPLE_DAMPEST :: f32(1e3)   // 1/s: the most damping
@(private) RIPPLE_RISE :: f32(1)        // m the ripples add to the reach of the waves of a fluid
@(private) RIPPLE_LOUDEST :: f32(1e6)   // m3: the most a push raises

@(private) RIPPLE_WAKE :: f32(1e-3)     // m of ripple under a body asleep that wakes it
@(private) RIPPLE_WAKE_DEPTH :: f32(2)  // m over and under the plane where its grid looks for bodies asleep

@(private) RIPPLE_BODIES :: 64 // most bodies in the water a step whose ripples the grids take

// fluid_bodies with the slot of the first water of each.
@(private)
fluid_bodies_in :: proc(w:^World,out:[]Fluid_Body,fluid:[]i32) -> int {
    st:=&w.step
    count:=min(fluid_bodies(w,out),len(out))
    at:=0
    for index,i in st.awake[:st.awake_count] {
        if at>=count {break}
        wet:=&st.wet[i]
        if wet.water_count==0 {continue}
        fluid[at]=wet.waters[0].fluid
        at+=1
        _=index
    }
    return count
}
