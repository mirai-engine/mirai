package terrain

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "mirai:std/geom"

// What a Volume keeps so that what is far needs no page (Source.coarse): its
// distances every COARSE samples and at its last ones, and there the weights of
// the surface beside each. Its samples stop SDF_BAND_CELLS from the surface,
// less than those points are apart: a surface through them alone would step
// from one to the next. So the points keep a band of their own as wide in the
// cells of their lattice (COARSE_BAND_CELLS), which geom.distances_widen
// finds from the nearest. Every value follows from the samples about it: an
// edit leaves the grid as one made again.

// The band of the distances of the coarse grid, in cells of the source; no
// node is of a coarser level than reaches it (volume_node_level).
COARSE_BAND_CELLS :: SDF_BAND_CELLS*COARSE
// The samples about a point of the grid that its values read.
@(private) COARSE_NEAR :: int(SDF_BAND_CELLS)+2
// How far a sample changes the values of the grid, in its points, and in
// samples what a node builds from them, with its normals.
@(private) COARSE_REACH :: geom.DISTANCE_STEPS
@(private) COARSE_SPREAD :: (COARSE_REACH+VOLUME_HALO+1)*COARSE

coarse_size :: proc "contextless" (s:^Source) -> (size:[3]int) {
    for axis in 0..<3 {size[axis]=coarse_count(int(s.samples[axis]))}
    return
}

// Measures the points low to high of the coarse grid from the samples about
// them, into a window of extent points from first: their distances within the
// band of the samples, and their weights. The pages it lacks it reads into
// copies of its own: what the World holds stays as it is. False when one cannot
// be read, or without memory.
@(private)
coarse_volume_measure :: proc(s:^Source,low,high:[3]int,values:[]f32,weights:[]Weights,first,extent:[3]int,memo:^Page_Memo=nil) -> bool {
    PART :: 16 // points a side it reads at a time
    band:=field_limit(s.info)
    size:=grid_size(s,.Field)
    for z:=low.z;z<=high.z;z+=PART {for y:=low.y;y<=high.y;y+=PART {for x:=low.x;x<=high.x;x+=PART {
        a:=[3]int{x,y,z}
        b:=linalg.min(a+PART-1,high)
        from,to:=linalg.max(a*COARSE-COARSE_NEAR,0),linalg.min(b*COARSE+COARSE_NEAR,size-1)
        flat:=volume_region_sign(&s.field,from,to)
        view,part:=s,Source{}
        defer source_destroy(&part)
        if flat==0 && !source_region_held(s,from,to) {
            GRIDS :: Grid_Kinds{.Field,.Weights}
            if !source_clone(&part,s,context.allocator,{from,to},GRIDS) || !source_region_read(&part,from,to,grids=GRIDS,memo=memo) {return false}
            view=&part
        }
        for k in a.z..=b.z {for j in a.y..=b.y {for i in a.x..=b.x {
            q:=[3]int{i,j,k}-first
            at:=q.x+extent.x*(q.y+extent.y*q.z)
            values[at],weights[at]=f32(flat)*band,WEIGHTS_FIRST
            if flat!=0 {continue}
            p:=linalg.min([3]int{i,j,k}*COARSE,size-1)
            distance,under,known:=geom.distance_point(p,size,s.cell,band,view,proc(user:rawptr,p:[3]int) -> f32 {return block_get(&(^Source)(user).field,p)})
            values[at]=distance
            if known {weights[at]=block_get(&view.weights,under)}
        }}}
    }}}
    return true
}

@(private)
coarse_volume_widen :: proc(s:^Source,values:[]f32,extent,low,high:[3]int,allocator:runtime.Allocator) -> bool {
    room,error:=make([]f32,2*len(values),allocator)
    if error!=nil {return false}
    defer delete(room,allocator)
    geom.distances_widen(values,extent,low,high,COARSE*s.cell,field_limit(s.info),COARSE_BAND_CELLS*s.cell,room)
    return true
}

// The coarse grid of a Volume from every point of it.
@(private)
coarse_volume_give :: proc(c:^Coarse,size:[3]int,values:[]f32,weights:[]Weights,allocator:runtime.Allocator) -> bool {
    give :: proc(g:^Grid($T),size:[3]int,values:[]T,fill:T,allocator:runtime.Allocator) -> bool {
        Whole :: struct {size:[3]int,values:[]T}
        whole:=Whole{size,values}
        return grid_init(g,size,fill,allocator) && grid_generate(g,&whole,proc(user:rawptr,first,extent:[3]int,values:[]T) -> (fill:T,uniform:bool) {
            w:=(^Whole)(user)
            for z in 0..<extent.z {for y in 0..<extent.y {
                p:=first+{0,y,z}
                copy(values[extent.x*(y+extent.y*z):][:extent.x],w.values[p.x+w.size.x*(p.y+w.size.y*p.z):])
            }}
            return
        },allocator)
    }
    return give(&c.heights,size,values,values[0],allocator) && give(&c.weights,size,weights,WEIGHTS_FIRST,allocator)
}

@(private)
coarse_volume_build :: proc(s:^Source) -> bool {
    size:=coarse_size(s)
    count:=size.x*size.y*size.z
    values,e0:=make([]f32,count,s.allocator)
    defer delete(values,s.allocator)
    weights,e1:=make([]Weights,count,s.allocator)
    defer delete(weights,s.allocator)
    if e0!=nil || e1!=nil || !coarse_volume_measure(s,{},size-1,values,weights,{},size) || !coarse_volume_widen(s,values,size,{},size-1,s.allocator) {return false}
    next:Coarse
    if !coarse_volume_give(&next,size,values,weights,s.allocator) {coarse_destroy(&next,s.allocator);return false}
    coarse_destroy(&s.coarse,s.allocator)
    s.coarse=next
    return true
}

// The coarse grid of a Volume after an edit of the samples low to high.
@(private)
coarse_volume_update :: proc(s:^Source,low,high:[3]int,memo:^Page_Memo) -> bool {
    c:=&s.coarse
    size:=c.heights.size
    a,b:[3]int
    for axis in 0..<3 {
        n:=int(s.samples[axis])
        a[axis]=(max(low[axis]-COARSE_NEAR,0)+COARSE-1)/COARSE
        b[axis]=high[axis]+COARSE_NEAR>=n-1?size[axis]-1:(high[axis]+COARSE_NEAR)/COARSE
        if a[axis]>b[axis] {return true}
    }
    first,last:=linalg.max(a-2*COARSE_REACH,0),linalg.min(b+2*COARSE_REACH,size-1)
    extent:=last-first+1
    count:=extent.x*extent.y*extent.z
    values,e0:=make([]f32,count,context.temp_allocator)
    weights,e1:=make([]Weights,count,context.temp_allocator)
    if e0!=nil || e1!=nil {return false}
    low,high:=linalg.max(a-COARSE_REACH,0),linalg.min(b+COARSE_REACH,size-1)
    // Within the band of the samples the grid holds what it was measured as.
    volume_read(&c.heights,first,last,values,extent,{})
    band:=field_limit(s.info)
    for &value in values {value=clamp(value,-band,band)}
    if !coarse_volume_measure(s,a,b,values,weights,first,extent,memo) || !coarse_volume_widen(s,values,extent,low-first,high-first,context.temp_allocator) {return false}
    // Only the pages that change take values of their own.
    write :: proc(g:^Grid($T),low,high:[3]int,values:[]T,first,extent:[3]int,allocator:runtime.Allocator) -> bool {
        from,to:=grid_pages(g,low,high)
        for z in from.z..=to.z {for y in from.y..=to.y {for x in from.x..=to.x {
            page_low,page_high:=grid_page_region(g,grid_page_id(g,{x,y,z}))
            a,b:=linalg.max(page_low,low),linalg.min(page_high,high)
            held:=false
            for k in a.z..=b.z {for j in a.y..=b.y {for i in a.x..=b.x {
                q:=[3]int{i,j,k}-first
                value:=values[q.x+extent.x*(q.y+extent.y*q.z)]
                if value==block_get(g,{i,j,k}) {continue}
                if !held {held=grid_prepare(g,a,b,allocator);if !held {return false}}
                block_set(g,{i,j,k},value)
            }}}
            if held {grid_settle(g,a,b,allocator)}
        }}}
        return true
    }
    return write(&c.weights,a,b,weights,first,extent,s.allocator) && write(&c.heights,low,high,values,first,extent,s.allocator)
}

// Where point p of a source, in samples, is over its coarse grid.
@(private)
coarse_volume_point :: proc "contextless" (s:^Source,p:[3]f32) -> (at:[3]f32) {
    for axis in 0..<3 {
        n:=int(s.samples[axis])
        last:=coarse_count(n)-1
        low:=f32((last-1)*COARSE)
        at[axis]=p[axis]<=low?p[axis]/COARSE:f32(last-1)+(p[axis]-low)/(f32(n-1)-low)
    }
    return
}

// The normal of the surface at point p of the coarse grid, from a window of it.
@(private)
coarse_volume_normal :: proc "contextless" (g:^geom.Scalar_Grid,p:[3]f32) -> [3]f32 {
    value :: proc "contextless" (g:^geom.Scalar_Grid,p:[3]f32) -> (value:f32) {
        first:[3]int
        t:[3]f32
        for axis in 0..<3 {
            low,high:=g.first[axis],g.first[axis]+g.extent[axis]-1
            v:=clamp(p[axis],f32(low),f32(high))
            first[axis]=clamp(int(math.floor(v)),low,max(high-1,low))
            t[axis]=v-f32(first[axis])
        }
        for corner in 0..<8 {
            share:=f32(1)
            q:=first-g.first
            for axis in 0..<3 {
                if corner>>uint(axis)&1!=0 {share*=t[axis];q[axis]+=1} else {share*=1-t[axis]}
            }
            if share>0 {value+=share*g.values[q.x+g.extent.x*(q.y+g.extent.y*q.z)]}
        }
        return
    }
    slope:[3]f32
    for axis in 0..<3 {
        a,b:=p,p
        a[axis],b[axis]=max(p[axis]-1,0),min(p[axis]+1,f32(g.samples[axis]-1))
        slope[axis]=(value(g,b)-value(g,a))/(b[axis]-a[axis])
    }
    n:=linalg.normalize0(slope)
    return n=={}?{0,1,0}:n
}

// The weights the coarse grid holds at point p of a source, local: those of its
// points beside the surface, which alone have the weights of it.
@(private)
coarse_volume_weights :: proc "contextless" (s:^Source,p:[3]f32) -> (w:Layer_Mix) {
    c:=&s.coarse
    at:=coarse_volume_point(s,(p-source_origin(s))/s.cell)
    total:=f32(0)
    // A node of a coarser level may leave the surface by some points.
    for reach in 0..<2 {
        first:=[3]int{int(math.floor(at.x)),int(math.floor(at.y)),int(math.floor(at.z))}-reach
        for z in first.z..=first.z+1+2*reach {for y in first.y..=first.y+1+2*reach {for x in first.x..=first.x+1+2*reach {
            q:=[3]int{x,y,z}
            if !grid_inside(&c.heights,q) || abs(block_get(&c.heights,q))>=field_limit(s.info) {continue}
            offset:=at-[3]f32{f32(x),f32(y),f32(z)}
            share:=1/(linalg.dot(offset,offset)+0.05)
            w+=weights_float(block_get(&c.weights,q))*share
            total+=share
        }}}
        if total>0 {return w/total}
    }
    return weights_float(WEIGHTS_FIRST)
}
