package migrate

import "base:runtime"
import "mirai:asset"
import "mirai:std/geom"
import "mirai:std/serial"

TERRAIN_KIND :: asset.Fourcc(u32('T')|u32('E')<<8|u32('R')<<16|u32('R')<<24)

// The weights of a sample as version 15 stores them, frozen here: the terrain plugin is not imported into the CLI.
@(private="file") Weights :: distinct u32
@(private="file") WEIGHTS_FIRST :: Weights(255<<16)
@(private="file") BLOCK :: 16 // samples a side of a page of a Volume
@(private="file") SLAB :: 4   // pages a side of a slab, and of a table those of its slabs
@(private="file") TABLE :: 64
@(private="file") COARSE :: 8 // samples between two points of the coarse grid
@(private="file") BAND :: f32(4) // cells a sample tells a distance within, and points one of the grid does

// A grid of a Volume in its file: where each page, slab or table of one value
// has its run, and the pages it decoded last.
@(private="file")
Pages_14 :: struct {
    size:[3]int,
    runs:[]asset.Block_Record,
    blocks:[]u8,
    at:map[[4]int]int, // the run by the place of its first page, and the pages it is a side
    held:[]int,        // of decoded: one more than the run it holds
    decoded:[][serial.PAGE_VALUES]u32,
    failed:bool,
}

@(private="file")
pages_open :: proc(g:^Pages_14,file:^asset.Asset,types:^asset.Types,size:[3]int,pages,blocks:string) -> asset.Error {
    g.size=size
    g.runs=asset.asset_rows(file,types,pages,"",asset.Block_Record) or_return
    g.blocks=asset.asset_rows(file,types,blocks,"",u8) or_return
    no_memory:runtime.Allocator_Error
    if g.held,no_memory=make([]int,4096);no_memory!=nil {return .Out_Of_Memory}
    if g.decoded,no_memory=make([][serial.PAGE_VALUES]u32,len(g.held));no_memory!=nil {return .Out_Of_Memory}
    counts:=(size+BLOCK-1)/BLOCK
    run,left:=0,len(g.runs)>0?int(g.runs[0].count):0
    // The tables in order, in each its slabs and in each its pages: a part of one value is one item.
    take :: proc(g:^Pages_14,counts,low:[3]int,side:int,run,left:^int) -> bool {
        inside:=1
        for axis in 0..<3 {inside*=clamp(counts[axis]-low[axis],0,side)}
        if inside==0 {return true}
        if run^>=len(g.runs) {return false}
        if side==1 || g.runs[run^].size==0 && left^>=inside {
            g.at[{low.x,low.y,low.z,side}]=run^
            left^-=inside
            for left^==0 && run^<len(g.runs) {
                run^+=1
                if run^<len(g.runs) {left^=int(g.runs[run^].count)}
            }
            return true
        }
        next:=side==TABLE?SLAB:1
        for z:=0;z<side;z+=next {for y:=0;y<side;y+=next {for x:=0;x<side;x+=next {
            if !take(g,counts,low+{x,y,z},next,run,left) {return false}
        }}}
        return true
    }
    for z:=0;z<counts.z;z+=TABLE {for y:=0;y<counts.y;y+=TABLE {for x:=0;x<counts.x;x+=TABLE {
        if !take(g,counts,{x,y,z},TABLE,&run,&left) {return .Corrupt}
    }}}
    return run==len(g.runs)?.None:.Corrupt
}

// The bits of a sample; a block that does not decode fails the grid.
@(private="file")
pages_value :: proc(g:^Pages_14,p:[3]int) -> u32 {
    q:=p/BLOCK
    run:=-1
    for side in ([3]int{1,SLAB,TABLE}) {
        low:=q/side*side
        if found,ok:=g.at[{low.x,low.y,low.z,side}];ok {run=found;break}
    }
    if run<0 {g.failed=true;return 0}
    r:=g.runs[run]
    if r.size==0 {return r.fill}
    low:=q*BLOCK
    extent:[3]int
    for axis in 0..<3 {extent[axis]=min(BLOCK,g.size[axis]-low[axis])}
    slot:=run%len(g.held)
    if g.held[slot]!=run+1 {
        count:=extent.x*extent.y*extent.z
        if r.offset>u64(len(g.blocks)) || r.size>u64(len(g.blocks))-r.offset ||
           !serial.page_decode(g.blocks[r.offset:][:r.size],r.hash,([^]u8)(&g.decoded[slot])[:count*4]) {g.failed=true;return 0}
        g.held[slot]=run+1
    }
    l:=p-low
    return g.decoded[slot][l.x+extent.x*(l.y+extent.y*l.z)]
}

// A Volume keeps its distances and the weights of its surface every eight
// samples, and has chunks of a multiple of as many cells: the next one, of
// those it had. The other tables, and a Heightfield, stay as they are.
@(private)
terrain_15 :: proc(old:^asset.Blob) -> (bytes:[]u8,error:asset.Error) {
    file:asset.Asset
    asset.asset_open(&file,old.data) or_return
    defer asset.asset_close(&file)
    doc:asset.Document
    asset.document_from_asset(&doc,&file) or_return
    defer asset.document_destroy(&doc)
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    doc.kind_version=15
    table,found:=asset.document_table(&doc,"terrain")
    if !found || doc.tables[table].rows!=1 {return nil,.Corrupt}
    column,whole:=asset.document_column(&doc,table,"")
    if !whole {return nil,.Corrupt}
    info:=doc.tables[table].columns[column]
    kind,samples,cell,chunk:rawptr
    for field in serial.schema_fields(&doc.schema,info.type) {
        at:=&info.data[field.offset]
        switch field.name {
        case "kind":        kind=at
        case "samples":     samples=at
        case "cell":        cell=at
        case "chunk_cells": chunk=at
        }
    }
    if kind==nil || samples==nil || cell==nil || chunk==nil {return nil,.Corrupt}
    VOLUME :: u8(1) // Source_Kind.Volume
    if (^u8)(kind)^!=VOLUME {return asset.document_bytes(&doc)}
    cells:=(^u32)(chunk)
    cells^=(cells^+COARSE-1)/COARSE*COARSE
    unit:=(^f32)(cell)^
    size,points:[3]int
    for n,axis in (^[3]u32)(samples)^ {
        if n<3 || n>1<<15 || !(unit>0) {return nil,.Corrupt}
        size[axis],points[axis]=int(n),(int(n)-1+COARSE-1)/COARSE+1
    }
    field,layers:Pages_14
    pages_open(&field,&file,&types,size,"field_pages","field_blocks") or_return
    pages_open(&layers,&file,&types,size,"weight_pages","weight_blocks") or_return
    count:=points.x*points.y*points.z
    distances,e0:=make([]f32,count)
    weights,e1:=make([]Weights,count)
    room,e2:=make([]f32,2*count)
    if e0!=nil || e1!=nil || e2!=nil {return nil,.Out_Of_Memory}
    for i in 0..<count {
        p:=[3]int{i%points.x,i/points.x%points.y,i/(points.x*points.y)}*COARSE
        for axis in 0..<3 {p[axis]=min(p[axis],size[axis]-1)}
        under:[3]int
        known:bool
        distances[i],under,known=geom.distance_point(p,size,unit,BAND*unit,&field,proc(user:rawptr,p:[3]int) -> f32 {return transmute(f32)pages_value((^Pages_14)(user),p)})
        weights[i]=known?Weights(pages_value(&layers,under)):WEIGHTS_FIRST
    }
    if field.failed || layers.failed {return nil,.Corrupt}
    geom.distances_widen(distances,points,0,points-1,COARSE*unit,BAND*unit,BAND*COARSE*unit,room)
    coarse:=asset.document_table_add(&doc,"coarse") or_return
    asset.document_resize(&doc,coarse,count) or_return
    asset.document_column_put(&doc,&types,coarse,"heights",distances) or_return
    asset.document_column_put(&doc,&types,coarse,"weights",weights) or_return
    return asset.document_bytes(&doc)
}
