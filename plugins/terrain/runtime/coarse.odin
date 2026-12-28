package terrain

import "base:intrinsics"
import "base:runtime"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "mirai:asset"
import "mirai:std/jobs"
import "mirai:std/serial"

// What a Heightfield of a world keeps (a Volume, coarse_volume.odin) of its samples so that what is far
// needs no page: its heights, the weights of its layers and what is painted
// every COARSE samples and at its last row and column, the share of each of
// its cells that is holes, and of each piece of its quadtree the heights its
// samples reach. Between the points of the grid
// a point takes the bilinear blend of the four around it (coarse_height). The
// nodes of the quadtree are built from it, and every border whose level
// reaches COARSE_LEVEL, so that the pieces that share a border build it alike
// whatever pages are in memory. Its file stores it (coarse_put), so reading a
// source decodes no page for it; edits keep it, and its grids are in pages
// shared with the copies of the source, as its samples are. Without one (a
// source of the editor) the same values come from the samples.
COARSE_LEVEL :: 3
COARSE :: 1<<COARSE_LEVEL

Coarse :: struct {
    size:[2]int,
    heights:Grid(f32),   // or the distances of a Volume, coarse_size
    weights:Grid(Weights),
    holes:Grid(u8),      // of each cell, by its lowest point (the last row and column hold none): from 0 none to 255 all holes; none while the source has no holes
    paint:Grid(Paint),   // none while the source has no paint
    ranges:[][2]f32,     // of a Heightfield, of each piece, chunks first: the lowest and highest of its samples
}

coarse_count :: #force_inline proc "contextless" (samples:int) -> int {return (samples-1+COARSE-1)/COARSE+1}
coarse_position :: #force_inline proc "contextless" (i,samples:int) -> int {return min(i*COARSE,samples-1)}

@(private)
coarse_destroy :: proc(c:^Coarse,allocator:runtime.Allocator) {
    grid_destroy(&c.heights,allocator);grid_destroy(&c.weights,allocator);grid_destroy(&c.holes,allocator);grid_destroy(&c.paint,allocator)
    delete(c.ranges,allocator)
    c^={}
}

@(private)
coarse_copy :: proc(dst,src:^Coarse,allocator:runtime.Allocator) -> bool {
    same :: proc(dst:^[]$T,src:[]T,allocator:runtime.Allocator) -> bool {
        if len(dst)!=len(src) {
            next,error:=make([]T,len(src),allocator)
            if error!=nil {return false}
            delete(dst^,allocator);dst^=next
        }
        copy(dst^,src)
        return true
    }
    if !grid_copy(&dst.heights,&src.heights,allocator) || !grid_copy(&dst.weights,&src.weights,allocator) || !grid_copy(&dst.holes,&src.holes,allocator) || !grid_copy(&dst.paint,&src.paint,allocator) {return false}
    if !same(&dst.ranges,src.ranges,allocator) {return false}
    dst.size=src.size
    return true
}

// Whether a source holds its coarse data, read from its file or measured.
coarse_ready :: proc "contextless" (s:^Source) -> bool {
    if s.kind==.Volume {return !grid_none(&s.coarse.heights)}
    q:=quad_of(s)
    return !grid_none(&s.coarse.heights) && len(s.coarse.ranges)==quad_total(&q)
}

// The tables of the coarse data in a .terrain: the points of the grid, X
// first, then Y and Z, and the pieces of the quadtree of a Heightfield.
@(private) COARSE_TABLE :: "coarse"
@(private) PIECES_TABLE :: "pieces"

// Writes the coarse data of a source; heights on the lattice of the samples (serial.page_code), distances as they are.
@(private)
coarse_put :: proc(document:^asset.Document,types:^asset.Types,c:^Coarse) -> asset.Error {
    size:=c.heights.size
    count:=size.x*size.y*size.z
    heights,e0:=make([]f32,count,context.temp_allocator)
    weights,e1:=make([]Weights,count,context.temp_allocator)
    holes,e2:=make([]u8,count,context.temp_allocator)
    paint,e3:=make([]Paint,count,context.temp_allocator)
    if e0!=nil || e1!=nil || e2!=nil || e3!=nil {return .Out_Of_Memory}
    grid:=asset.document_table_add(document,COARSE_TABLE) or_return
    asset.document_resize(document,grid,count) or_return
    if size.y>1 {
        volume_read(&c.heights,{},size-1,heights,size,{})
        volume_read(&c.weights,{},size-1,weights,size,{})
        asset.document_column_put(document,types,grid,"heights",heights,{}) or_return
        asset.document_column_put(document,types,grid,"weights",weights,{}) or_return
        return .None
    }
    for j in 0..<c.size.y {for i in 0..<c.size.x {
        at:=i+c.size.x*j
        heights[at]=serial.height_quantize(grid_get(&c.heights,i,j))
        weights[at]=grid_get(&c.weights,i,j)
        holes[at]=grid_none(&c.holes)?0:grid_get(&c.holes,i,j)
        paint[at]=grid_none(&c.paint)?PAINT_NEUTRAL:grid_get(&c.paint,i,j)
    }}
    asset.document_column_put(document,types,grid,"heights",heights,{}) or_return
    asset.document_column_put(document,types,grid,"weights",weights,{}) or_return
    asset.document_column_put(document,types,grid,"holes",holes,{}) or_return
    asset.document_column_put(document,types,grid,"paint",paint,{}) or_return
    pieces:=asset.document_table_add(document,PIECES_TABLE) or_return
    asset.document_resize(document,pieces,len(c.ranges)) or_return
    asset.document_column_put(document,types,pieces,"ranges",c.ranges,{}) or_return
    return .None
}

// Reads the coarse data of a source from its file into s, after its
// holes and paint; false when the file lacks it, holds it of another shape or
// holds a value out of range.
@(private)
coarse_read :: proc(s:^Source,file:^asset.Asset,types:^asset.Types) -> bool {
    heights,e0:=asset.asset_rows(file,types,COARSE_TABLE,"heights",f32)
    weights,e1:=asset.asset_rows(file,types,COARSE_TABLE,"weights",Weights)
    whole:=coarse_size(s)
    if s.kind==.Volume {
        if e0!=.None || e1!=.None || len(heights)!=whole.x*whole.y*whole.z || len(weights)!=len(heights) || !values_within(heights,COARSE_BAND_CELLS*s.cell) || !page_valid(weights,weights_full) {return false}
        return coarse_volume_give(&s.coarse,whole,heights,weights,s.allocator)
    }
    size:=whole.xz
    q:=quad_of(s)
    ranges,e2:=asset.asset_rows(file,types,PIECES_TABLE,"ranges",[2]f32)
    holes,e4:=asset.asset_rows(file,types,COARSE_TABLE,"holes",u8)
    paint,e5:=asset.asset_rows(file,types,COARSE_TABLE,"paint",Paint)
    if e0!=.None || e1!=.None || e2!=.None || e4!=.None || e5!=.None {return false}
    if len(heights)!=size.x*size.y || len(weights)!=len(heights) || len(holes)!=len(heights) || len(paint)!=len(heights) || len(ranges)!=quad_total(&q) {return false}
    if !values_within(heights,HEIGHT_LIMIT) || !page_valid(weights,weights_full) {return false}
    for range in ranges {if !(range.x>=-HEIGHT_LIMIT && range.x<=range.y && range.y<=HEIGHT_LIMIT) {return false}}
    next:=Coarse{size=size}
    ok:=false
    defer if !ok {coarse_destroy(&next,s.allocator)}
    if !coarse_grid(&next.heights,size,s.allocator) || !coarse_grid(&next.weights,size,s.allocator) {return false}
    holed,painted:=!grid_none(&s.holes),!grid_none(&s.paint)
    if holed && !coarse_grid(&next.holes,size,s.allocator) || painted && !coarse_grid(&next.paint,size,s.allocator) {return false}
    for j in 0..<size.y {for i in 0..<size.x {
        at:=i+size.x*j
        grid_set(&next.heights,i,j,heights[at])
        grid_set(&next.weights,i,j,weights[at])
        if holed {grid_set(&next.holes,i,j,holes[at])}
        if painted {grid_set(&next.paint,i,j,paint[at])}
    }}
    error:runtime.Allocator_Error
    if next.ranges,error=slice.clone(ranges,s.allocator);error!=nil {return false}
    coarse_destroy(&s.coarse,s.allocator)
    s.coarse=next
    ok=true
    return true
}

// A grid of the size of the coarse grid, every page with values of its own.
@(private)
coarse_grid :: proc(g:^Grid($T),size:[2]int,allocator:runtime.Allocator) -> bool {
    return (g.size=={size.x,1,size.y} || grid_init(g,{size.x,1,size.y},T{},allocator)) && grid_prepare(g,{},{size.x-1,0,size.y-1},allocator)
}

// A sample of the coarse grid: from the grid, or from the samples without one.
@(private)
coarse_value :: #force_inline proc "contextless" (s:^Source,i,j:int) -> f32 {
    if !grid_none(&s.coarse.heights) {return grid_get(&s.coarse.heights,i,j)}
    return grid_get(&s.field,coarse_position(i,int(s.samples.x)),coarse_position(j,int(s.samples.z)))
}

@(private)
coarse_weight :: #force_inline proc "contextless" (s:^Source,i,j:int) -> Layer_Mix {
    if !grid_none(&s.coarse.weights) {return weights_float(grid_get(&s.coarse.weights,i,j))}
    return weights_float(grid_get(&s.weights,coarse_position(i,int(s.samples.x)),coarse_position(j,int(s.samples.z))))
}

@(private)
coarse_paint_value :: #force_inline proc "contextless" (s:^Source,i,j:int) -> [4]f32 {
    p:=grid_none(&s.coarse.paint)?grid_get(&s.paint,coarse_position(i,int(s.samples.x)),coarse_position(j,int(s.samples.z))):grid_get(&s.coarse.paint,i,j)
    return {f32(p.r),f32(p.g),f32(p.b),f32(p.a)}
}

// The cell of the coarse grid along an axis of samples that holds p, and where in it.
@(private)
coarse_cell :: #force_inline proc "contextless" (p,samples:int) -> (i:int,t:f32) {
    p:=clamp(p,0,samples-1)
    i=min(p/COARSE,coarse_count(samples)-2)
    low:=i*COARSE
    return i,f32(p-low)/f32(min(low+COARSE,samples-1)-low)
}

// The height of the coarse grid at sample x,z.
coarse_height :: proc "contextless" (s:^Source,x,z:int) -> f32 {
    i,u:=coarse_cell(x,int(s.samples.x))
    j,v:=coarse_cell(z,int(s.samples.z))
    a,b:=coarse_value(s,i,j),coarse_value(s,i+1,j)
    c,d:=coarse_value(s,i,j+1),coarse_value(s,i+1,j+1)
    return (a*(1-u)+b*u)*(1-v)+(c*(1-u)+d*u)*v
}

@(private)
coarse_weights :: proc "contextless" (s:^Source,x,z:int) -> Layer_Mix {
    i,u:=coarse_cell(x,int(s.samples.x))
    j,v:=coarse_cell(z,int(s.samples.z))
    a,b:=coarse_weight(s,i,j),coarse_weight(s,i+1,j)
    c,d:=coarse_weight(s,i,j+1),coarse_weight(s,i+1,j+1)
    return (a*(1-u)+b*u)*(1-v)+(c*(1-u)+d*u)*v
}

// The paint of the coarse grid at sample x,z, of a source with paint.
@(private)
coarse_paint :: proc "contextless" (s:^Source,x,z:int) -> Paint {
    i,u:=coarse_cell(x,int(s.samples.x))
    j,v:=coarse_cell(z,int(s.samples.z))
    a,b:=coarse_paint_value(s,i,j),coarse_paint_value(s,i+1,j)
    c,d:=coarse_paint_value(s,i,j+1),coarse_paint_value(s,i+1,j+1)
    p:=(a*(1-u)+b*u)*(1-v)+(c*(1-u)+d*u)*v
    return {u8(p.r+0.5),u8(p.g+0.5),u8(p.b+0.5),u8(p.a+0.5)}
}

// What share of the cells low to before high of a Heightfield are holes, as
// its coarse grid holds them: each of its cells by how much of it the region
// covers. From the samples without a coarse grid.
@(private)
coarse_hole_share :: proc "contextless" (s:^Source,low,high:[2]int) -> f32 {
    if grid_none(&s.holes) {return 0}
    c:=&s.coarse.holes
    if grid_none(c) {return source_hole_share(s,low,high)}
    total,covered:=f32(0),f32(0)
    nx,nz:=int(s.samples.x),int(s.samples.z)
    for j in low.y/COARSE..=min((high.y-1)/COARSE,c.size.z-1) {
        z0,z1:=max(low.y,j*COARSE),min(high.y,min(j*COARSE+COARSE,nz-1))
        for i in low.x/COARSE..=min((high.x-1)/COARSE,c.size.x-1) {
            x0,x1:=max(low.x,i*COARSE),min(high.x,min(i*COARSE+COARSE,nx-1))
            if x1<=x0 || z1<=z0 {continue}
            area:=f32((x1-x0)*(z1-z0))
            covered+=area
            total+=area*f32(grid_get(c,i,j))/255
        }
    }
    return covered>0?total/covered:0
}

// The share of holes of coarse cell i,j, from the samples.
@(private)
coarse_hole_cell :: proc "contextless" (s:^Source,i,j:int) -> u8 {
    nx,nz:=int(s.samples.x),int(s.samples.z)
    share:=source_hole_share(s,{i*COARSE,j*COARSE},{min(i*COARSE+COARSE,nx-1),min(j*COARSE+COARSE,nz-1)})
    return u8(share*255+0.5)
}

// As heightfield_normal, over the coarse grid.
coarse_normal :: proc "contextless" (s:^Source,x,z,step:int,edges:^[SIDES]Edge_Read=nil) -> [3]f32 {
    nx,nz:=int(s.samples.x),int(s.samples.z)
    x0,x1,z0,z1:=max(x-step,0),min(x+step,nx-1),max(z-step,0),min(z+step,nz-1)
    if edge_has(s,edges,x-step,z) {x0=x-step}
    if edge_has(s,edges,x+step,z) {x1=x+step}
    if edge_has(s,edges,x,z-step) {z0=z-step}
    if edge_has(s,edges,x,z+step) {z1=z+step}
    west,east:=coarse_edge_height(s,edges,x0,z),coarse_edge_height(s,edges,x1,z)
    north,south:=coarse_edge_height(s,edges,x,z0),coarse_edge_height(s,edges,x,z1)
    return linalg.normalize0([3]f32{(west-east)/(f32(x1-x0)*s.cell),1,(north-south)/(f32(z1-z0)*s.cell)})
}

// As edge_height, over the coarse grids.
@(private)
coarse_edge_height :: proc "contextless" (s:^Source,edges:^[SIDES]Edge_Read,x,z:int) -> f32 {
    if edges!=nil {
        read :: proc "contextless" (e:Edge_Read,x,z:int) -> (h:f32,ok:bool) {
            if e.s==nil {return}
            p:=[2]int{x,z}-e.offset.xz
            if p.x<0 || p.y<0 || p.x>=int(e.s.samples.x) || p.y>=int(e.s.samples.z) {return}
            return coarse_height(e.s,p.x,p.y)+e.dy,true
        }
        if side:=edge_beyond(s,x,z);side>=0 {
            if h,ok:=read(edges[side],x,z);ok {return h}
        } else {
            for e,i in edges {if e.owns && edge_on(s,i,{x,0,z}) {if h,ok:=read(e,x,z);ok {return h}}}
        }
    }
    return coarse_height(s,clamp(x,0,int(s.samples.x)-1),clamp(z,0,int(s.samples.z)-1))
}

// As heightfield_vertex, over the coarse grid.
@(private)
coarse_vertex :: proc "contextless" (s:^Source,x,z,step:int,edges:^[SIDES]Edge_Read=nil) -> (position,normal:[3]f32) {
    position=source_origin(s)+[3]f32{f32(x),0,f32(z)}*s.cell
    position.y=coarse_edge_height(s,edges,x,z)
    return position,coarse_normal(s,x,z,step,edges)
}

// The values of page i of a grid, from memory or read from its block into
// scratch; a uniform page gives its fill.
@(private)
coarse_page :: proc(g:^Grid($T),i:int,file:string,read:^serial.Page_Reader,scratch:[]T) -> (values:[]T,fill:T,ok:bool) {
    page:=&g.pages[i]
    if page.values!=nil {return page.values,{},true}
    if !grid_absent(g,i) {return nil,page.fill,true}
    _,count:=grid_page_extent(g,i)
    if !page_load(grid_block(g,i),file,read,mem.slice_to_bytes(scratch[:count])) {return}
    return scratch[:count],{},true
}

// Measures the coarse data of a source from every sample; of a Heightfield, reading the
// pages in their blocks by rows of chunks: the grid, and of each chunk the
// lowest and highest of its samples, then those of the nodes. The rows of chunks run in jobs of js when there is one: each
// reads its own pages and writes its chunks and the lines of the coarse grid
// in its rows. False, s as it was, when a page cannot be read or without
// memory.
source_coarse_build :: proc(s:^Source,js:^jobs.Job_System=nil,worker:=jobs.OWNER) -> bool {
    if s.kind==.Volume {return coarse_volume_build(s)}
    size:=coarse_size(s).xz
    q:=quad_of(s)
    chunks:=q.first[1]
    next:=Coarse{size=size}
    ok:=false
    defer if !ok {coarse_destroy(&next,s.allocator)}
    if !coarse_grid(&next.heights,size,s.allocator) {return false}
    error:runtime.Allocator_Error
    if next.ranges,error=make([][2]f32,quad_total(&q),s.allocator);error!=nil {return false}
    rows:=Coarse_Rows{s=s,next=&next,ranges=next.ranges[:chunks],js=js}
    count:=chunk_counts(s).z
    if js!=nil && jobs.worker_count(js)>1 && count>1 {jobs.parallel_for(js,worker,count,1,coarse_rows,&rows)} else {coarse_rows(&rows,0,count,worker)}
    if intrinsics.atomic_load(&rows.failed) {return false}
    read:serial.Page_Reader
    if !serial.page_reader_init(&read,context.temp_allocator) {return false}
    defer serial.page_reader_destroy(&read,context.temp_allocator)
    if !coarse_grid(&next.weights,size,s.allocator) || !coarse_weights_fill(s,&next,&read) || !coarse_extras_fill(s,&next,&read) {return false}
    coarse_destroy(&s.coarse,s.allocator)
    s.coarse=next
    ok=true
    for d in 1..=q.depth {for i in q.first[d]..<q.first[d+1] {
        range:=[2]f32{max(f32),-max(f32)}
        for c in quad_children(&q,i) {if c>=0 {range={min(range.x,s.coarse.ranges[c].x),max(range.y,s.coarse.ranges[c].y)}}}
        s.coarse.ranges[i]=range
    }}
    return true
}

@(private)
Coarse_Rows :: struct {
    s:^Source,
    next:^Coarse,
    ranges:[][2]f32,
    js:^jobs.Job_System,
    failed:bool, // a page could not be read, or there was no memory
}

// The chunks of a row of chunks whose samples a band holds.
@(private)
Coarse_Chunks :: struct {
    s:^Source,
    view:Sample_View,
    cz:int,
    ranges:[][2]f32,
}

@(private)
coarse_chunks :: proc(row:^Coarse_Chunks,first,last:int,worker:int) {
    s:=row.s
    nx,nz:=int(s.samples.x),int(s.samples.z)
    cells:=int(s.chunk_cells)
    counts:=chunk_counts(s)
    cz:=row.cz
    low,high:=cz*cells,min(cz*cells+cells,nz-1)
    for cx in first..<last {
        index:=cx+counts.x*cz
        x_low,x_high:=cx*cells,min(cx*cells+cells,nx-1)
        if index<len(row.ranges) {
            range:=[2]f32{max(f32),-max(f32)}
            for z in low..=high {for x in x_low..=x_high {h:=sample_at(row.view,x,z);range={min(range.x,h),max(range.y,h)}}}
            row.ranges[index]=range
        }
    }
}

// Rows first..<last of chunks of source_coarse_build.
@(private)
coarse_rows :: proc(rows:^Coarse_Rows,first,last:int,worker:int) {
    s,next,ranges:=rows.s,rows.next,rows.ranges
    nx,nz:=int(s.samples.x),int(s.samples.z)
    size:=next.size
    cells:=int(s.chunk_cells)
    counts:=chunk_counts(s)
    // The rows of a row of chunks, from the line of the coarse grid below it to the one above.
    band_rows:=cells+2*COARSE+1
    read:serial.Page_Reader
    read_ok:=serial.page_reader_init(&read,context.temp_allocator)
    defer serial.page_reader_destroy(&read,context.temp_allocator)
    heights,heights_error:=make([]f32,PAGE*PAGE,context.temp_allocator)
    band,band_error:=make([]f32,band_rows*nx,context.temp_allocator)
    if !read_ok || heights_error!=nil || band_error!=nil {intrinsics.atomic_store(&rows.failed,true);return}
    g:=&s.field
    for cz in first..<last {
        low,high:=cz*cells,min(cz*cells+cells,nz-1)
        b0,b1:=low/COARSE*COARSE,min((high+COARSE-1)/COARSE*COARSE,nz-1)
        for pz in b0/PAGE..=b1/PAGE {for px in 0..<g.counts.x {
            values,fill,read_ok:=coarse_page(g,px+g.counts.x*pz,s.file,&read,heights)
            if !read_ok {intrinsics.atomic_store(&rows.failed,true);return}
            for z in max(b0,pz*PAGE)..=min(b1,pz*PAGE+PAGE-1) {for x in px*PAGE..<min(px*PAGE+PAGE,nx) {
                band[(z-b0)*nx+x]=values==nil?fill:values[(x-px*PAGE)+min(PAGE,nx-px*PAGE)*(z-pz*PAGE)]
            }}
        }}
        sample :: #force_inline proc "contextless" (band:[]f32,nx,b0,x,z:int) -> f32 {return band[(z-b0)*nx+x]}
        // The lines of the coarse grid in the rows of this row of chunks: each is written by one row.
        for j in 0..<size.y {
            z:=coarse_position(j,nz)
            if min(z/cells,counts.z-1)!=cz {continue}
            for i in 0..<size.x {grid_set(&next.heights,i,j,sample(band,nx,b0,coarse_position(i,nx),z))}
        }
        // Its chunks, in jobs too: a row holds many.
        chunks:=Coarse_Chunks{s=s,view={band=band,nx=nx,b0=b0},cz=cz,ranges=ranges}
        if rows.js!=nil && jobs.worker_count(rows.js)>1 {jobs.parallel_for(rows.js,worker,counts.x,1,coarse_chunks,&chunks)} else {coarse_chunks(&chunks,0,counts.x,worker)}
    }
}

@(private)
coarse_weights_fill :: proc(s:^Source,c:^Coarse,read:^serial.Page_Reader) -> bool {
    weights,error:=make([]Weights,PAGE*PAGE,context.temp_allocator)
    if error!=nil {return false}
    nx,nz:=int(s.samples.x),int(s.samples.z)
    g:=&s.weights
    // Each page once, with the points of the grid in it.
    for pz in 0..<g.counts.z {for px in 0..<g.counts.x {
        values,fill,ok:=coarse_page(g,px+g.counts.x*pz,s.file,read,weights)
        if !ok {return false}
        width:=min(PAGE,nx-px*PAGE)
        for j:=(pz*PAGE+COARSE-1)/COARSE;j<c.size.y;j+=1 {
            z:=coarse_position(j,nz)
            if z>=pz*PAGE+PAGE {break}
            for i:=(px*PAGE+COARSE-1)/COARSE;i<c.size.x;i+=1 {
                x:=coarse_position(i,nx)
                if x>=px*PAGE+PAGE {break}
                grid_set(&c.weights,i,j,values==nil?fill:values[(x-px*PAGE)+width*(z-pz*PAGE)])
            }
        }
    }}
    return true
}

// The share of holes of each cell of the coarse grid and what is painted at
// its samples, of a source that has them, reading each page once.
@(private)
coarse_extras_fill :: proc(s:^Source,c:^Coarse,read:^serial.Page_Reader) -> bool {
    nx,nz:=int(s.samples.x),int(s.samples.z)
    if !grid_none(&s.paint) {
        paint,error:=make([]Paint,PAGE*PAGE,context.temp_allocator)
        if error!=nil || !coarse_grid(&c.paint,c.size,s.allocator) {return false}
        for j in 0..<c.size.y {for i in 0..<c.size.x {
            page,at:=grid_page_at(&s.paint,{coarse_position(i,nx),0,coarse_position(j,nz)})
            values,fill,ok:=coarse_page(&s.paint,page,s.file,read,paint)
            if !ok {return false}
            grid_set(&c.paint,i,j,values==nil?fill:values[at])
        }}
    }
    if grid_none(&s.holes) {return true}
    if !coarse_grid(&c.holes,c.size,s.allocator) {return false}
    holes,error:=make([]u8,PAGE*PAGE,context.temp_allocator)
    if error!=nil {return false}
    g:=&s.holes
    // A cell of the coarse grid lies within a page of holes: COARSE divides PAGE.
    #assert(PAGE%COARSE==0)
    for j in 0..<c.size.y-1 {for i in 0..<c.size.x-1 {
        page,_:=grid_page_at(g,{i*COARSE,0,j*COARSE})
        values,fill,ok:=coarse_page(g,page,s.file,read,holes)
        if !ok {return false}
        if values==nil {grid_set(&c.holes,i,j,fill!=0?255:0);continue}
        first,_:=grid_page_region(g,page)
        width:=min(PAGE,g.size.x-first.x)
        count:=0
        x1,z1:=min(i*COARSE+COARSE,nx-1),min(j*COARSE+COARSE,nz-1)
        for z in j*COARSE..<z1 {for x in i*COARSE..<x1 {if values[x-first.x+width*(z-first.z)]!=0 {count+=1}}}
        grid_set(&c.holes,i,j,u8(f32(count)/f32(max((x1-i*COARSE)*(z1-j*COARSE),1))*255+0.5))
    }}
    return true
}

// The weights of the coarse grid again, after the layers of a source changed.
source_coarse_weights :: proc(s:^Source) -> bool {
    // Those of a Volume change with its samples (source_layer_remove).
    if grid_none(&s.coarse.heights) || s.kind==.Volume {return true}
    c:=&s.coarse
    read:serial.Page_Reader
    if !serial.page_reader_init(&read,context.temp_allocator) {return false}
    defer serial.page_reader_destroy(&read,context.temp_allocator)
    return coarse_grid(&c.weights,c.size,s.allocator) && coarse_weights_fill(s,c,&read)
}

// The coarse grid over the inclusive region of samples of an edit, whose
// pages are in memory, and the ranges of the pieces it touched. Its pages
// there take values of their own first; false without memory for them.
source_coarse_update :: proc(s:^Source,low,high:[3]int,memo:^Page_Memo=nil) -> bool {
    if grid_none(&s.coarse.heights) {return true}
    if s.kind==.Volume {return coarse_volume_update(s,low,high,memo)}
    c:=&s.coarse
    ranges:=c.ranges
    nx,nz:=int(s.samples.x),int(s.samples.z)
    // The points of the coarse grid within the region: from the first multiple of COARSE, and the last row or column.
    first:=[2]int{(max(low.x,0)+COARSE-1)/COARSE,(max(low.z,0)+COARSE-1)/COARSE}
    last:=[2]int{min(high.x/COARSE,c.size.x-1),min(high.z/COARSE,c.size.y-1)}
    if high.x>=nx-1 {last.x=c.size.x-1}
    if high.z>=nz-1 {last.y=c.size.y-1}
    if first.x<=last.x && first.y<=last.y {
        if !grid_prepare(&c.heights,{first.x,0,first.y},{last.x,0,last.y},s.allocator) || !grid_none(&c.weights) && !grid_prepare(&c.weights,{first.x,0,first.y},{last.x,0,last.y},s.allocator) {return false}
        for j in first.y..=last.y {
            z:=coarse_position(j,nz)
            if z<low.z || z>high.z {continue}
            for i in first.x..=last.x {
                x:=coarse_position(i,nx)
                if x<low.x || x>high.x {continue}
                grid_set(&c.heights,i,j,grid_get(&s.field,x,z))
                if !grid_none(&c.weights) {grid_set(&c.weights,i,j,grid_get(&s.weights,x,z))}
            }
        }
    }
    // What is painted or holed since the coarse grid was made takes grids of its own.
    if !grid_none(&s.paint) {
        if grid_none(&c.paint) {
            read:serial.Page_Reader
            if !serial.page_reader_init(&read,context.temp_allocator) {return false}
            defer serial.page_reader_destroy(&read,context.temp_allocator)
            if !coarse_extras_fill(s,c,&read) {return false}
        } else if first.x<=last.x && first.y<=last.y {
            if !grid_prepare(&c.paint,{first.x,0,first.y},{last.x,0,last.y},s.allocator) {return false}
            for j in first.y..=last.y {for i in first.x..=last.x {
                x,z:=coarse_position(i,nx),coarse_position(j,nz)
                if x>=low.x && x<=high.x && z>=low.z && z<=high.z {grid_set(&c.paint,i,j,grid_get(&s.paint,x,z))}
            }}
        }
    }
    if !grid_none(&s.holes) {
        if grid_none(&c.holes) && !coarse_grid(&c.holes,c.size,s.allocator) {return false}
        // The cells of the coarse grid the region touches.
        a:=[2]int{max(low.x-1,0)/COARSE,max(low.z-1,0)/COARSE}
        b:=[2]int{min(high.x/COARSE,c.size.x-2),min(high.z/COARSE,c.size.y-2)}
        if a.x<=b.x && a.y<=b.y {
            if !grid_prepare(&c.holes,{a.x,0,a.y},{b.x,0,b.y},s.allocator) {return false}
            for j in a.y..=b.y {for i in a.x..=b.x {grid_set(&c.holes,i,j,coarse_hole_cell(s,i,j))}}
        }
    }
    if len(ranges)==0 {return true}
    cells:=int(s.chunk_cells)
    counts:=chunk_counts(s)
    for z in max(low.z,0)..=min(high.z,nz-1) {for x in max(low.x,0)..=min(high.x,nx-1) {
        h:=grid_get(&s.field,x,z)
        cx,cz:=min(x/cells,counts.x-1),min(z/cells,counts.z-1)
        for dz in 0..<2 {for dx in 0..<2 {
            at:=[2]int{cx-dx,cz-dz}
            if at.x<0 || at.y<0 || (dx==1 && x!=cx*cells) || (dz==1 && z!=cz*cells) {continue}
            range:=&ranges[at.x+counts.x*at.y]
            range^={min(range.x,h),max(range.y,h)}
        }}
    }}
    // The nodes above the chunks it touched reach what they do.
    q:=quad_of(s)
    first_chunk,last_chunk:=chunk_range(s,{changed=true,low=low,high=high})
    for d in 1..=q.depth {
        for z in first_chunk.z>>uint(d)..=last_chunk.z>>uint(d) {for x in first_chunk.x>>uint(d)..=last_chunk.x>>uint(d) {
            node:=quad_index(&q,d,{x,z})
            if node<0 {continue}
            range:=&ranges[node]
            for child in quad_children(&q,node) {if child>=0 {range^={min(range.x,ranges[child].x),max(range.y,ranges[child].y)}}}
        }}
    }
    return true
}

// Where the samples a measure reads are: a band of rows of the whole width
// while a source is read, or the source itself, whose pages are in memory.
@(private)
Sample_View :: struct {
    band:[]f32,
    nx,b0:int,
    s:^Source,
}

@(private)
sample_at :: #force_inline proc "contextless" (v:Sample_View,x,z:int) -> f32 {
    if v.band!=nil {return v.band[(z-v.b0)*v.nx+x]}
    return grid_get(&v.s.field,x,z)
}
