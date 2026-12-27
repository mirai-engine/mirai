package foliage

import "core:fmt"
import "core:hash"
import "core:mem"
import "core:slice"
import "core:testing"
import "core:time"
import "mirai:core"
import "mirai:host"
import mm "mirai:std/math"
import pcg "plugins:pcg/runtime"

FOLIAGE_BENCH :: #config(FOLIAGE_BENCH,false)

// Points of eight layers, one without a look: six one after the other and
// two that take turns, as those of a group do.
@(private)
pack_points :: proc(placed:[]pcg.Placed) {
    for &p,k in placed {
        layer:=u32(k*7/len(placed))+1
        if layer>=6 {layer=6+u32(k%2)}
        if k%97==0 {layer=9}
        p={position={f32(k%181)*0.35,f32(k%13)*0.1,f32(k/181)*0.35},rotation=1,scale={1,1,1},id=u64(layer)<<32|u64(k*2654435761%len(placed)),layer=layer,filler=layer%2==1}
    }
}

@(private)
pack_owner :: proc(t:^testing.T,owner:^Resident_Owner,span:f32) -> bool {
    owner.transform={position={120,3,-40},rotation=mm.quat_axis_angle({0,1,0},0.4),scale={1.5,1.5,1.5}}
    for i in 0..<7 {
        append(&owner.looks,Look{layer=u32(i)+1,filler=i%2==0,span=span,expected=span/8})
        append(&owner.types,Type_Draw{kind=-1})
    }
    return testing.expect(t,looks_ids(owner.looks[:],&owner.ids))
}

// The instances of 64 cells of 16384 points grouped by look, with their
// bands and the middle of each cell: what a version of a cell costs before
// its first block. Median of the runs, after one that takes the room.
// Optional: -define:FOLIAGE_BENCH=true and one thread.
@(test)
bench_foliage_pack :: proc(t:^testing.T) {
    when !FOLIAGE_BENCH {return} else {
        RUNS :: 7
        CELLS :: 64
        POINTS :: 1<<14
        resident:=Foliage_Resident{detail={0.4,1}}
        defer build_work_destroy(&resident.work)
        owner:Resident_Owner
        defer resident_owner_free(&resident,&owner)
        if !pack_owner(t,&owner,POINTS) {return}
        append(&resident.work.bands,Reach_Band{valid=true})
        placed:=make([]pcg.Placed,CELLS*POINTS,context.temp_allocator)
        for c in 0..<CELLS {pack_points(placed[c*POINTS:][:POINTS])}
        append(&owner.cells,Resident_Cell{})
        held:=&owner.cells[0]
        problems:=new(core.Problems,context.temp_allocator)
        app:host.App
        runs:[RUNS+1]f64
        packed:=u64(0xcbf29ce484222325)
        for &ms,r in runs {
            for c in 0..<CELLS {
                resident.instances_left=1<<30
                start:=time.tick_now()
                whole:=cell_prepare(&resident,&owner,held,placed[c*POINTS:][:POINTS],1,nil,0,{},&app,problems)
                ms+=time.duration_milliseconds(time.tick_since(start))
                testing.expect(t,whole)
                if r==0 {
                    work:=&resident.work
                    for bytes in ([][]u8{mem.slice_to_bytes(work.order[:]),mem.slice_to_bytes(work.firsts[:]),mem.slice_to_bytes(work.counts[:]),mem.slice_to_bytes(held.next.picks[:]),mem.slice_to_bytes(held.next.layers[:]),mem.ptr_to_bytes(&held.next.at)}) {
                        packed=hash.fnv64a(bytes,packed)
                    }
                }
                cell_next_cancel(&resident,held)
            }
        }
        slice.sort(runs[1:])
        fmt.printfln("BENCH pack | %d cells of %d | %.3f ms | hash %x |",CELLS,POINTS,runs[1+RUNS/2],packed)
    }
}

// The boxes of 1024 resident tiles of 33 by 33 heights, as a refresh of the
// Micro tiles makes them when the view moves.
@(test)
bench_foliage_micro_boxes :: proc(t:^testing.T) {
    when !FOLIAGE_BENCH {return} else {
        RUNS :: 7
        SIDE :: 32
        N :: 33
        ground:pcg.Pcg_Ground
        defer pcg.pcg_ground_destroy(&ground)
        row:=pcg.Ground_Row{entity=1,cell_size=16,samples=N,revision=1}
        for z in 0..<SIDE {
            for x in 0..<SIDE {
                tile:=pcg.Pcg_Ground_Tile{coord={i32(x),i32(z)},revision=1,samples=N}
                core.pool_resize(&ground.heights,&tile.heights,N*N)
                for &h,k in core.pool_items(&ground.heights,tile.heights) {
                    h=f32((k*31+x*17+z*7)%101)*0.13-4
                    if (k+x)%23==0 || x==z && x%8==0 {h=pcg.NO_GROUND}
                }
                tile.low,tile.high=pcg.heights_range(core.pool_items(&ground.heights,tile.heights))
                core.pool_append(&ground.tiles,&row.tile_group,tile)
            }
        }
        append(&ground.owners,row)
        owner:=pcg.ground_owner(&ground,1)
        look:=Micro_Look{side=32,pose=mm.TRANSFORM_IDENTITY,cell_size=16,frame=1}
        look.row.sphere,look.row.scale,look.row.turn={0,0,0,0.87},{0.15,0.15,1,1},{0,0,0,1}
        boxes:=make([][2][3]f32,SIDE*SIDE,context.temp_allocator)
        runs:[RUNS+1]f64
        for &ms in runs {
            start:=time.tick_now()
            for &box,i in boxes {
                coord:=[2]i32{i32(i%SIDE),i32(i/SIDE)}
                cell,_:=pcg.ground_cell(owner,coord)
                box[0],box[1]=micro_tile_box(&look,coord,cell.low,cell.high)
            }
            ms=time.duration_milliseconds(time.tick_since(start))
        }
        slice.sort(runs[1:])
        fmt.printfln("BENCH micro | %d tiles of %d | %.4f ms | hash %x |",len(boxes),N,runs[1+RUNS/2],hash.fnv64a(mem.slice_to_bytes(boxes)))
    }
}
