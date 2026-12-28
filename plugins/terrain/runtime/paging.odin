package terrain

import "base:intrinsics"
import "base:runtime"
import "core:math/linalg"
import "core:mem"
import "core:sync"
import "mirai:std/base"
import "mirai:std/geom"

// The pages of the grids of a source, its field, weights and holes, read
// from its file when a resident chunk needs them and let go when none does; a
// page with edits leaves them in a block of its own, so it comes back as it
// was. The grids of a source share its pages: they come and go together.

// The grids of a source, which paging, the network, residency and saves go through alike.
Grid_Kind :: enum u8 {Field,Weights,Holes,Paint}
Grid_Kinds :: bit_set[Grid_Kind;u8]
GRIDS_ALL :: Grid_Kinds{.Field,.Weights,.Holes,.Paint}

// The pages the jobs of a Volume decoded last, by the hash of their block: the pieces of a region
// read the same ones, and each reads them into a source of its own (work_views_own). It only saves
// decoding them again. What a World holds never depends on it, and nothing asks it what it has.
// Its values are of the heap, which any thread can give them back to.
@(private)
Page_Memo :: struct {
    lock:sync.Mutex,
    holders:i32,
    pages:base.Lru(Page_Decoded),
}
@(private)
Page_Decoded :: struct {type:typeid,values:[]u8} // type: of a value, which were found valid as such; values: shared_make
// Of 16 KB at most each.
@(private) PAGE_MEMO_PAGES :: 4096

@(private)
page_memo_make :: proc() -> ^Page_Memo {
    heap:=runtime.heap_allocator()
    m,error:=new(Page_Memo,heap)
    if error!=nil {return nil}
    m.holders=1
    if !base.lru_init(&m.pages,PAGE_MEMO_PAGES,heap) {free(m,heap);return nil}
    return m
}
@(private)
page_memo_hold :: proc "contextless" (m:^Page_Memo) -> ^Page_Memo {
    if m!=nil {intrinsics.atomic_add(&m.holders,1)}
    return m
}
@(private)
page_memo_let_go :: proc(m:^Page_Memo) {
    if m==nil || intrinsics.atomic_sub(&m.holders,1)!=1 {return}
    for key,page in base.lru_oldest(&m.pages) {
        shared_free(page.values)
        base.lru_remove(&m.pages,key)
    }
    base.lru_destroy(&m.pages)
    free(m,runtime.heap_allocator())
}

// The values of the page of a block, with one more holder; nil when it holds none.
@(private)
page_memo_find :: proc(m:^Page_Memo,hash:u64,$T:typeid,count:int) -> []T {
    if m==nil {return nil}
    sync.guard(&m.lock)
    page:=base.lru_get(&m.pages,hash)
    if page==nil || page.type!=T || len(page.values)!=count*size_of(T) {return nil}
    return mem.slice_data_cast([]T,shared_hold(page.values))
}
@(private)
page_memo_keep :: proc(m:^Page_Memo,hash:u64,values:[]$T) {
    if m==nil {return}
    kept:=Page_Decoded{T,mem.slice_to_bytes(shared_hold(values))}
    left:Page_Decoded
    {
        sync.guard(&m.lock)
        if known:=base.lru_peek(&m.pages,hash);known!=nil {left,known^=known^,kept} else {_,left,_=base.lru_put(&m.pages,hash,kept)}
    }
    shared_free(left.values)
}

// The samples a build of a Volume chunk reads past its own along each axis,
// also of the Volume beside its source: its gradients, and the cells its
// collider looks at across its faces.
@(private) VOLUME_HALO :: 2

// The samples a build of a chunk reads: its own and the halo of a Volume,
// or that of a Heightfield, which its normals, its rules of layers and the
// borders of its collider reach.
@(private)
chunk_pages_region :: proc "contextless" (s:^Source,index:int) -> (low,high:[3]int,ok:bool) {
    from,to,valid:=chunk_region(s,chunk_coord(s,index))
    if !valid {return}
    halo:=chunk_halo(s)
    for axis in 0..<3 {low[axis],high[axis]=max(from[axis]-halo,0),min(to[axis]+halo,int(s.samples[axis])-1)}
    return low,high,true
}

// What a segment of the border of a node of a Heightfield and its ends read
// around them: their normals and the slope of the rules of layers.
@(private) BORDER_HALO :: max(1<<COARSE_LEVEL,LAYER_RULE_SAMPLES)+1

// The samples a build of node index reads: those of its chunks, and past them
// what the gradients of its level reach (node_volume_level), or its border.
@(private)
node_pages_region :: proc "contextless" (s:^Source,q:^Quad,index:int) -> (low,high:[3]int) {
    low,high=quad_region3(s,q,index)
    halo:=s.kind==.Volume?node_volume_halo(q,index):BORDER_HALO
    for axis in 0..<3 {low[axis],high[axis]=max(low[axis]-halo,0),min(high[axis]+halo,int(s.samples[axis])-1)}
    return
}

// The samples the build of any piece reads: a chunk, or a node above them.
@(private)
piece_pages_region :: proc "contextless" (s:^Source,q:^Quad,index:int) -> (low,high:[3]int) {
    if index>=q.first[1] {return node_pages_region(s,q,index)}
    low,high,_=chunk_pages_region(s,index)
    return
}

// The pieces of a depth whose build reads some sample from low to high, by
// their place among those of the depth, inclusive: none where to is below from.
@(private)
pieces_reading :: proc "contextless" (s:^Source,q:^Quad,depth:int,low,high:[3]int) -> (from,to:[3]int) {
    halo:=depth==0?chunk_halo(s):volume_level_halo(depth)
    span:=int(s.chunk_cells)<<uint(depth)
    count:=[3]int{q.counts[depth].x,q.tall[depth],q.counts[depth].y}
    for axis in 0..<3 {
        from[axis]=max(low[axis]-halo-1,0)/span
        to[axis]=high[axis]+halo<0?-1:min((high[axis]+halo)/span,count[axis]-1)
    }
    return
}

// Whether the build of piece i of a Volume finds no surface: its directory
// says so without reading a block. It is looked at once per change of the piece.
@(private)
piece_empty :: proc "contextless" (entry:^Data_Source,chunk:^Resident_Chunk,i:int,closed:bool) -> bool {
    first:=entry.quad.first[entry.quad.depth]
    if closed && i>=first && entry.edits[i]==0 {return !base.bits_test(entry.roots,i-first)}
    if version:=data_version(entry,i);chunk.surface!=version {
        low,high:=piece_pages_region(&entry.source,&entry.quad,i)
        chunk.surface,chunk.empty=version,volume_region_sign(&entry.source,low,high,closed)!=0
    }
    return chunk.empty
}

// The level a node of a Volume extracts its surface at: every 2^depth-th
// sample, about the cells of one chunk a side whatever its depth.
@(private)
node_volume_level :: proc "contextless" (q:^Quad,index:int) -> u8 {return u8(clamp(quad_depth(q,index),0,geom.ISO_LEVELS_MAX))}

// The samples the build of a node of a Volume reads past its region.
@(private)
node_volume_halo :: proc "contextless" (q:^Quad,index:int) -> int {return volume_level_halo(int(node_volume_level(q,index)))}
@(private)
volume_level_halo :: #force_inline proc "contextless" (level:int) -> int {return max(VOLUME_HALO,1<<uint(min(level,geom.ISO_LEVELS_MAX)))}

// What the Volume holds in an inclusive region of samples, as far as its
// directory tells without reading a block: 1 all air, -1 all solid, or 0 a
// surface: a block with values of its own, or blocks on both sides of it.
// closed: the end of the source is air, whatever it holds, as a build closes it.
@(private)
volume_region_sign :: proc "contextless" (s:^Source,low,high:[3]int,closed:=false) -> (sign:int) {
    g:=&s.field
    if closed {for axis in 0..<3 {if low[axis]<=0 || high[axis]>=g.size[axis]-1 {sign=1}}}
    from,to:=grid_pages(g,low,high)
    for pz in from.z..=to.z {for py in from.y..=to.y {for px:=from.x;px<=to.x; {
        slot,value:=grid_find(g,{px,py,pz})
        step:=1
        if slot>=0 {
            if grid_at(g,slot).values!=nil || g.paged && g.blocks[slot].size>0 {return 0}
            value=g.pages[slot].fill
        } else {
            span,_:=grid_uniform_span(g,{px,py,pz})
            step=max(span,1)
        }
        side:=value<0?-1:1
        if sign!=0 && side!=sign {return 0}
        sign=side
        px+=step
    }}}
    return
}

// Whether a source reads pages from its file.
@(private)
source_paged :: #force_inline proc "contextless" (s:^Source) -> bool {return s.field.paged}

@(private)
value_finite :: proc "contextless" (value:f32) -> bool {return value-value==0}

// Whether values of the field stay within its limit (field_limit).
@(private)
values_within :: proc "contextless" (values:[]f32,limit:f32) -> bool {
    for value in values {if !(abs(value)<=limit) {return false}}
    return true
}

// Whether every value of the field, in its pages in memory and for the parts
// without them, stays within its limit.
@(private)
grid_within :: proc(g:^Grid(f32),limit:f32) -> bool {
    for page in g.pages {if !(abs(page.fill)<=limit) || !values_within(page.values,limit) {return false}}
    limit:=limit
    return grid_tiles_all(g,&limit,proc(user:rawptr,fill:f32) -> bool {return abs(fill)<=(^f32)(user)^})
}

// Whether every page of the grids of a source over the inclusive region of samples is in memory.
source_region_held :: proc "contextless" (s:^Source,low,high:[3]int) -> bool {
    return !grid_region_absent(&s.field,low,high) && !grid_region_absent(&s.weights,low,high) && !grid_region_absent(&s.holes,low,high) && !grid_region_absent(&s.paint,low,high)
}

// The samples the pages of the grids of a source over the inclusive region
// take once those that are in their blocks are read.
source_region_cost :: proc "contextless" (s:^Source,low,high:[3]int) -> int {
    cost :: proc "contextless" (g:^Grid($T),low,high:[3]int) -> (count:int) {
        if !g.paged {return}
        from,to:=grid_pages(g,low,high)
        for pz in from.z..=to.z {for py in from.y..=to.y {for px in from.x..=to.x {
            id:=grid_page_id(g,{px,py,pz})
            if grid_absent(g,id) {_,n:=grid_page_extent(g,id);count+=n}
        }}}
        return
    }
    return cost(&s.field,low,high)+cost(&s.weights,low,high)+cost(&s.holes,low,high)+cost(&s.paint,low,high)
}

// What a source would count against Terrain_Settings.samples with every page
// in memory: source_cost, and the pages that are in their blocks.
source_whole_cost :: proc(s:^Source) -> int {
    absent :: proc "contextless" (g:^Grid($T)) -> (count:int) {
        if !g.paged {return}
        for slot in 0..<len(g.blocks) {
            id:=grid_id(g,slot)
            if id>=0 && grid_absent(g,id) {_,n:=grid_page_extent(g,id);count+=n}
        }
        return
    }
    return source_cost(s)+absent(&s.field)+absent(&s.weights)+absent(&s.holes)+absent(&s.paint)
}

// The inclusive region of samples of page index of a grid of a source.
source_page_region :: proc "contextless" (s:^Source,grid:Grid_Kind,index:int) -> (low,high:[3]int) {
    switch grid {
    case .Field:   return grid_page_region(&s.field,index)
    case .Weights: return grid_page_region(&s.weights,index)
    case .Holes:   return grid_page_region(&s.holes,index)
    case .Paint:   return grid_page_region(&s.paint,index)
    }
    return
}

// A page whose values are in its block, into memory, as memo holds them if it
// does: false when the block cannot be read or does not hold valid values, or
// without memory.
@(private)
grid_page_read :: proc(g:^Grid($T),id:int,file:string,room:^Page_Reader,valid:proc "contextless" (value:T) -> bool,allocator:runtime.Allocator,memo:^Page_Memo=nil) -> bool {
    if !grid_absent(g,id) {return true}
    _,count:=grid_page_extent(g,id)
    block:=grid_block(g,id)
    values:=page_memo_find(memo,block.hash,T,count)
    if values==nil {
        made:bool
        values,made=shared_make(T,count,memo!=nil?runtime.heap_allocator():allocator)
        if !made || room.block==nil && !page_reader_init(room,context.temp_allocator) {shared_free(values);return false}
        if !page_load(block,file,room,mem.slice_to_bytes(values)) || !page_valid(values,valid) {shared_free(values);return false}
        page_memo_keep(memo,block.hash,values)
    }
    if !grid_page_install(g,id,values) {shared_free(values);return false}
    return true
}

// Reads the block of a page and decodes it into out; what a job of a page runs.
@(private)
page_load :: proc(block:Page_Block,file:string,read:^Page_Reader,out:[]u8) -> bool {
    bytes,ok:=page_block_read(block,file,read.block)
    return ok && page_decode(bytes,block.hash,out)
}

@(private)
page_valid :: proc(values:[]$T,valid:proc "contextless" (value:T) -> bool) -> bool {
    for value in values {if !valid(value) {return false}}
    return true
}

// The values of a page a grid holds, read from its block, take its place in memory.
@(private)
grid_page_install :: proc(g:^Grid($T),id:int,values:[]T) -> bool {
    slot:=grid_slot(g,id)
    if g.directory!=nil {
        if !slots_hold(g.cache,slot) {return false}
        slot_at(g.cache,slot)^={fill=g.pages[slot].fill,values=values}
        return true
    }
    grid_at(g,slot).values=values
    g.blocks[slot].edited,g.blocks[slot].returning=false,false
    return true
}

// Reads every page of the grids of a source over the region that is in its
// block, now: what an edit and a chunk that cannot wait need. False when one
// cannot be read or there is no memory. Each page read marks for entry, if
// given, the chunks that read it (data_pages_arrived). grids: of these alone.
source_region_read :: proc(s:^Source,low,high:[3]int,entry:^Data_Source=nil,grids:=GRIDS_ALL,memo:^Page_Memo=nil) -> bool {
    if !source_paged(s) {return true}
    read :: proc(g:^Grid($T),low,high:[3]int,file:string,room:^Page_Reader,valid:proc "contextless" (value:T) -> bool,allocator:runtime.Allocator,entry:^Data_Source,memo:^Page_Memo,wanted:bool,limit:f32=0) -> bool {
        if !g.paged || !wanted {return true}
        from,to:=grid_pages(g,low,high)
        for pz in from.z..=to.z {for py in from.y..=to.y {for px:=from.x;px<=to.x; {
            slot,_:=grid_find(g,{px,py,pz})
            if slot<0 {
                span,_:=grid_uniform_span(g,{px,py,pz})
                px+=max(span,1)
                continue
            }
            px+=1
            id:=grid_page_id(g,{px-1,py,pz})
            if !grid_absent(g,id) {continue}
            returning:=grid_block(g,id).returning
            if !grid_page_read(g,id,file,room,valid,allocator,memo) {return false}
            when T==f32 {
                if limit>0 && !values_within(grid_at(g,slot).values,limit) {
                    shared_free(grid_at(g,slot).values)
                    grid_at(g,slot).values=nil
                    return false
                }
            }
            if entry!=nil {
                first,last:=grid_page_region(g,id)
                data_pages_arrived(entry,first,last,returning)
            }
        }}}
        return true
    }
    room:Page_Reader // of every page it reads
    defer page_reader_destroy(&room,context.temp_allocator)
    return read(&s.field,low,high,s.file,&room,value_finite,s.allocator,entry,memo,.Field in grids,field_limit(s.info)) &&
        read(&s.weights,low,high,s.file,&room,weights_full,s.allocator,entry,memo,.Weights in grids) &&
        read(&s.holes,low,high,s.file,&room,hole_valid,s.allocator,entry,memo,.Holes in grids) &&
        read(&s.paint,low,high,s.file,&room,paint_valid,s.allocator,entry,memo,.Paint in grids)
}

// A page makes the ground queryable again. A first arrival of a Heightfield
// also updates meshes that may have sampled this source across a join, and
// tells so. Reading the same block back leaves those meshes valid where none
// was built without it, and every piece of a Volume reads its own
// (work_views_own). Actual edits call data_mark.
@(private)
data_pages_arrived :: proc(entry:^Data_Source,low,high:[3]int,returning:bool) -> (meshes:bool) {
    entry.change+=1
    data_ground_mark(entry,low,high)
    s:=&entry.source
    if returning || s.kind==.Volume {return false}
    halo:=chunk_halo(s)
    cells:=int(s.chunk_cells)
    counts:=chunk_counts(s)
    from,to:[3]int
    for axis in 0..<3 {from[axis],to[axis]=max(low[axis]-halo,0)/cells,min((high[axis]+halo)/cells,counts[axis]-1)}
    for cz in from.z..=to.z {for cy in from.y..=to.y {for cx in from.x..=to.x {
        index:=chunk_index(s,{i32(cx),i32(cy),i32(cz)})
        a,b,ok:=chunk_pages_region(s,index)
        if index<0 || !ok || a.x>high.x || a.y>high.y || a.z>high.z || b.x<low.x || b.y<low.y || b.z<low.z {continue}
        data_mark_chunk(entry,index)
    }}}
    return true
}

// The ground of the editor is asked of the pages about its viewers, and only
// the build of a chunk of a Volume read them, for itself (from): those the
// source lacks take the values it read, as far as the budget has room.
@(private)
pages_adopt :: proc(data:^Terrain_Data,entry:^Data_Source,from:^Source,low,high:[3]int) {
    adopt :: proc(data:^Terrain_Data,g,from:^Grid($T),low,high:[3]int) -> (taken:int) {
        if !g.paged {return}
        first,last:=grid_pages(g,low,high)
        for z in first.z..=last.z {for y in first.y..=last.y {for x in first.x..=last.x {
            id:=grid_page_id(g,{x,y,z})
            if !grid_absent(g,id) || grid_block(from,id).hash!=grid_block(g,id).hash {continue}
            values:=grid_page(from,id).values
            if values==nil || len(values)>pages_room(data) || !grid_page_install(g,id,values) {continue}
            shared_hold(values)
            data.samples+=u32(len(values))
            taken+=1
        }}}
        return
    }
    s:=&entry.source
    if adopt(data,&s.field,&from.field,low,high)+adopt(data,&s.weights,&from.weights,low,high)+adopt(data,&s.holes,&from.holes,low,high)+adopt(data,&s.paint,&from.paint,low,high)>0 {data_pages_arrived(entry,low,high,true)}
}

// A page of a grid read by pages, rewritten without coming into memory: a
// block of its own, or none when it turned uniform, and its fill.
@(private)
Away_Page :: struct($T:typeid) {slot:int,block:Page_Block,fill:T}

// Rewrites by change the values of every page of g that is in its block, one
// page in memory at a time, into blocks of their own for grid_away_install:
// g does not change. False when a page cannot be read or without memory.
@(private)
grid_away_map :: proc(g:^Grid($T),file:string,valid:proc "contextless" (value:T) -> bool,user:rawptr,change:proc(user:rawptr,value:T) -> T,out:^[dynamic]Away_Page(T),allocator:runtime.Allocator) -> bool {
    if !g.paged {return true}
    read:Page_Reader
    if !page_reader_init(&read,context.temp_allocator) {return false}
    defer page_reader_destroy(&read,context.temp_allocator)
    coded:[PAGE_BYTES_MAX]u8=---
    scratch,error:=make([]T,PAGE_VALUES,context.temp_allocator)
    if error!=nil {return false}
    for slot in 0..<len(g.pages) {
        id:=grid_id(g,slot)
        if id<0 || !grid_absent(g,id) {continue}
        extent,count:=grid_page_extent(g,id)
        values:=scratch[:count]
        if !page_load(g.blocks[slot],file,&read,mem.slice_to_bytes(values)) || !page_valid(values,valid) {return false}
        for &value in values {value=change(user,value)}
        away:=Away_Page(T){slot=slot,fill=values[0]}
        if !page_uniform(values) {
            encoded:=page_code(values,extent,false,coded[:])
            own,made:=shared_make(u8,len(encoded),allocator)
            if !made {return false}
            copy(own,encoded)
            away.block={size=u32(len(encoded)),hash=base.hash64(own),own=own}
        }
        if _,append_error:=append(out,away);append_error!=nil {shared_free(away.block.own);return false}
    }
    return true
}

// Puts in place what grid_away_map made.
@(private)
grid_away_install :: proc(g:^Grid($T),away:[]Away_Page(T)) {
    for page in away {
        shared_free(g.blocks[page.slot].own)
        g.blocks[page.slot]=page.block
        g.pages[page.slot].fill=page.fill
    }
}

@(private)
grid_away_free :: proc(away:[]Away_Page($T)) {for page in away {shared_free(page.block.own)}}

// Lets go of the values of the page a slot holds: with edits, they stay in a
// block of its own first. False without memory, with the page as it was.
@(private)
grid_page_leave :: proc(g:^Grid($T),slot:int,allocator:runtime.Allocator) -> bool {
    page,block:=grid_at(g,slot),&g.blocks[slot]
    if page.values==nil {return true}
    if block.edited || block.size==0 {
        if page_uniform(page.values) {
            shared_free(block.own)
            page.fill,block^=page.values[0],{}
        } else {
            coded:[PAGE_BYTES_MAX]u8=---
            extent,_:=grid_page_extent(g,grid_id(g,slot))
            encoded:=page_code(page.values,extent,false,coded[:])
            own,made:=shared_make(u8,len(encoded),allocator)
            if !made {return false}
            copy(own,encoded)
            shared_free(block.own)
            block^={size=u32(len(encoded)),hash=base.hash64(own),own=own}
            page.fill=page.values[0]
        }
    }
    shared_free(page.values)
    page.values=nil
    return true
}

// Lets go of the pages of the grids of a paged source over an inclusive
// region of samples that region_pages_mark did not mark, and forgets the
// marks there; returns how many left and the samples they held: it stops at
// need. returning: nothing is built without them while they are away, so those
// of a Heightfield change no mesh as they come back (data_pages_arrived).
@(private)
source_pages_leave :: proc(s:^Source,need:=max(int),returning:=false,low:=[3]int{},high:=[3]int{max(int),max(int),max(int)}) -> (left,freed:int) {
    if !source_paged(s) {return}
    leave :: proc(g:^Grid($T),allocator:runtime.Allocator,low,high:[3]int,need:int,returning:bool,left,freed:^int) {
        if !g.paged {return}
        from,to:=grid_pages(g,low,high)
        release :: proc(g:^Grid($T),slot:int,allocator:runtime.Allocator,need:int,returning:bool,left,freed:^int) {
            page:=grid_at(g,slot)
            if page.values==nil {return}
            kept:=page.kept
            page.kept=false
            if kept || freed^>=need {return}
            n:=len(page.values)
            if grid_page_leave(g,slot,allocator) {
                if g.directory==nil {g.blocks[slot].returning=returning}
                left^+=1;freed^+=n
            }
        }
        // Partial reclaim observes page order. A full release needs only the cache.
        if g.directory!=nil && from=={} && to==g.counts-1 && need==max(int) {
            cursor:=0
            for page,slot in slot_next(g.cache,&cursor) {
                if page.values!=nil {release(g,slot,allocator,need,returning,left,freed)}
            }
            return
        }
        for pz in from.z..=to.z {for py in from.y..=to.y {for px:=from.x;px<=to.x; {
            slot,_:=grid_find(g,{px,py,pz})
            if slot<0 {
                span,_:=grid_uniform_span(g,{px,py,pz})
                px+=max(span,1)
                continue
            }
            px+=1
            release(g,slot,allocator,need,returning,left,freed)
        }}}
    }
    leave(&s.field,s.allocator,low,high,need,returning,&left,&freed)
    leave(&s.weights,s.allocator,low,high,need,returning,&left,&freed)
    leave(&s.holes,s.allocator,low,high,need,returning,&left,&freed)
    leave(&s.paint,s.allocator,low,high,need,returning,&left,&freed)
    return
}

// Regions of a source whose pages may go, at most: past them all of it is looked at.
PAGES_LEAVING :: 32

// What read these samples of a source reads them no more: pages_leave lets go
// of their pages, but of those something else reads.
@(private)
pages_let_go :: proc "contextless" (entry:^Data_Source,low,high:[3]int) {
    for region in entry.leaving[:entry.leaving_count] {if region[0]==linalg.min(region[0],low) && region[1]==linalg.max(region[1],high) {return}}
    if entry.leaving_count==len(entry.leaving) {entry.whole=true;return}
    entry.leaving[entry.leaving_count]={low,high}
    entry.leaving_count+=1
}
@(private)
piece_let_go :: proc "contextless" (entry:^Data_Source,index:int) {pages_let_go(entry,piece_pages_region(&entry.source,&entry.quad,index))}
@(private)
source_let_go :: proc "contextless" (entry:^Data_Source) {pages_let_go(entry,{},entry.source.field.size-1)}

// A job that read a page of a Heightfield ended: its chunks that wait for it
// look again, those whose build reads its samples, low to high, and no other.
@(private)
pages_wake :: proc(resident:^Terrain_Resident,entry:^Data_Source,low,high:[3]int) {
    from,to:=pieces_reading(&entry.source,&entry.quad,0,low,high)
    for &source in resident.sources {
        if source.id!=entry.id || source.chunks.count!=len(entry.dirty) {continue}
        for z in from.z..=to.z {for y in from.y..=to.y {for x in from.x..=to.x {
            if chunk:=slot_at(&source.chunks,quad_index3(&source.quad,0,{x,y,z}));chunk!=nil {chunk.waits=0}
        }}}
    }
}

@(private)
ground_reads :: #force_inline proc "contextless" (resident:^Terrain_Resident,ground:^Ground_Piece) -> bool {
    return ground!=nil && ground.seen==resident.covered && .Reads in ground.marks
}

// The pages of a whole Volume that what it collides with is about to read,
// and those of its resident chunks, which the ground is asked of. The
// simulation has no visual slots.
@(private)
volume_pages_mark :: proc(resident:^Terrain_Resident,source:^Resident_Source,s:^Source,keep_chunks:bool) {
    q:=&source.quad
    if owner:=resident_owner_find(resident,source.owner,source.id);keep_chunks && owner!=nil {
        for at in owner.visit {if i:=int(at);i<q.first[1] && slot_at(&source.chunks,i).resident {region_pages_mark(s,piece_pages_region(s,q,i))}}
    }
    cursor:=0
    for ground,i in slot_next(&source.grounds,&cursor) {
        if ground_reads(resident,ground) {region_pages_mark(s,piece_pages_region(s,q,i))}
    }
}

// Marks the pages of the grids of a source over an inclusive region of
// samples, for source_pages_leave to keep.
@(private)
region_pages_mark :: proc(s:^Source,low,high:[3]int) {
    mark :: proc(g:^Grid($T),low,high:[3]int) {
        if !g.paged {return}
        from,to:=grid_pages(g,low,high)
        for pz in from.z..=to.z {for py in from.y..=to.y {for px in from.x..=to.x {
            if px>=g.counts.x || py>=g.counts.y || pz>=g.counts.z {continue}
            if slot,_:=grid_find(g,{px,py,pz});slot>=0 && grid_at(g,slot).values!=nil {grid_at(g,slot).kept=true}
        }}}
    }
    mark(&s.field,low,high);mark(&s.weights,low,high);mark(&s.holes,low,high);mark(&s.paint,low,high)
}

// What differs between next, read again, and g of the same size: next takes
// the values g holds in memory of each page whose block in next holds the
// same, and g holds them no more. Nothing else of g changes. The pages of g
// are coded as the file does, quantize as grid_put_document.
@(private)
grid_take :: proc(next,g:^Grid($T),quantize:bool) -> (low,high:[3]int,changed:bool) {
    whole :: proc(next,g:^Grid($T)) -> (low,high:[3]int,changed:bool) {
        for axis in 0..<3 {high[axis]=max(next.size[axis],g.size[axis])-1}
        return {},high,true
    }
    if next.size!=g.size {return whole(next,g)}
    if grid_none(next) {return}
    // Parts neither holds that read another value: all of it may differ.
    if !grid_parts_same(next,g) {return whole(next,g)}
    low,high=next.size,{-1,-1,-1}
    uniform :: proc(values:[]$T,fill:T) -> bool {
        for value in values {if value!=fill {return false}}
        return true
    }
    for cursor:=0;true; {
        id,following,found:=grid_held_next(next,g,cursor)
        if !found {break}
        cursor=following
        page,old:=grid_page(next,id),grid_page(g,id)
        block,old_block:=grid_block(next,id),grid_block(g,id)
        old_absent:=grid_absent(g,id)
        same:bool
        switch {
        case page.values!=nil:
            if old.values!=nil {same=mem.compare(mem.slice_to_bytes(page.values),mem.slice_to_bytes(old.values))==0} else if !old_absent {same=uniform(page.values,old.fill)}
        case grid_absent(next,id):
            if old.values!=nil {
                if g.paged && !old_block.edited {
                    same=old_block.size>0 && old_block.hash==block.hash
                } else {
                    extent,_:=grid_page_extent(g,id)
                    coded:[PAGE_BYTES_MAX]u8=---
                    same=base.hash64(page_code(old.values,extent,quantize,coded[:]))==block.hash
                }
                if same {
                    if grid_page_install(next,id,old.values) {grid_at(g,grid_slot(g,id)).values=nil} else {same=false}
                }
            } else if old_absent {
                same=old_block.hash==block.hash
            }
        case:
            if old.values!=nil {same=uniform(old.values,page.fill)} else {same=!old_absent && old.fill==page.fill}
        }
        if same {continue}
        first,last:=grid_page_region(next,id)
        for axis in 0..<3 {low[axis]=min(low[axis],first[axis]);high[axis]=max(high[axis],last[axis])}
        changed=true
    }
    return
}

// After a change of every weight in memory, as changing the layers makes,
// the pages keep it when they leave.
@(private)
source_pages_edited :: proc(s:^Source) {
    if !s.weights.paged {return}
    for &block,slot in s.weights.blocks {if s.weights.pages[slot].values!=nil {block.edited=true}}
}

@(private)
pages_reading :: proc "contextless" (data:^Terrain_Data,id:base.Asset_Id) -> bool {
    for slot in data.work {
        if slot.reads && slot.kind!=.Page && work_reads(slot,id) && work_pending(slot) {return true}
    }
    return false
}

// The source whose pages leave for room after index at, the farthest from the
// viewers first; nil past the last.
@(private)
reclaim_next :: proc "contextless" (data:^Terrain_Data,resident:^Terrain_Resident,near:^f32,at:^int) -> (next:^Data_Source) {
    best,found:=f32(-1),-1
    for &entry,i in data.entries {
        distance:=max(f32)
        for &source in resident.sources {if source.id==entry.id {distance=min(distance,source.near)}}
        if distance>near^ || distance==near^ && i<=at^ || distance<=best {continue}
        best,found,next=distance,i,&entry
    }
    near^,at^=best,found
    return
}

// Reclaim only the shortfall. A built mesh and a collider own their results.
// Only live readers still need the pages. Prefer idle sources, then wait for
// those reads if necessary, never for publication or cluster levels. A visual
// request (no keep) leaves its own source, those whose pages are coming and
// what a Volume is about to collide with as they are.
@(private)
pages_reclaim :: proc(data:^Terrain_Data,resident:^Terrain_Resident,entry:^Data_Source,shortfall:int,keep:[]Ground_Region=nil) -> bool {
    need:=shortfall
    for pass in 0..<3 {
        wait:=pass==2
        if wait && len(keep)==0 {break}
        near,at:=max(f32),-1
        for other:=reclaim_next(data,resident,&near,&at);other!=nil;other=reclaim_next(data,resident,&near,&at) {
            if len(keep)==0 && (other==entry || pages_coming(data,other.id)) {continue}
            s:=&other.source
            if !source_paged(s) || !wait && pages_reading(data,other.id) {continue}
            if wait {work_wait(data,other.id)}
            // The neighbor of a Heightfield may read a provisional border while the page is absent.
            // Reclaim interiors first. Only those need no mesh notification on return.
            if s.kind==.Volume {
                if len(keep)==0 {for &source in resident.sources {if source.id==other.id {volume_pages_mark(resident,&source,s,false)}}}
            } else if pass==0 {
                high:=[3]int{int(s.samples.x)-1,0,int(s.samples.z)-1}
                for axis in ([2]int{0,2}) {
                    edge:=high
                    edge[axis]=min(high[axis],chunk_halo(s))
                    region_pages_mark(s,{},edge)
                    region_pages_mark(s,high-edge,high)
                }
                for &source in resident.sources {
                    if source.id!=other.id {continue}
                    for cut in source.join.cuts {region_pages_mark(s,{cut.low.x,0,cut.low.y},{cut.high.x,0,cut.high.y})}
                }
            }
            for region in keep {if region.entry==other {region_pages_mark(s,region.low,region.high)}}
            left,freed:=source_pages_leave(s,need,pass==0)
            data.stats.pages_left+=u64(left)
            data.samples-=u32(freed)
            need-=freed
            if need<=0 {return true}
        }
    }
    return false
}
