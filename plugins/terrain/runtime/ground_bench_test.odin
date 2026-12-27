package terrain

import "core:fmt"
import "core:hash"
import "core:math"
import "core:mem"
import "core:slice"
import "core:testing"
import "core:time"
import "mirai:core"
import mm "mirai:std/math"

GROUND_TILES :: 10   // along x and z
GROUND_TILE_SIDE :: 33
GROUND_TILE_SIZE :: f32(32)

// Terrains side by side over 448 m, each over the edge of the next at
// another height: hills with holes and two layers, some turned, some that
// lean, and a Volume every sixteen.
@(private)
ground_lands :: proc(t:^testing.T,w:^Ground_World,side:int) -> bool {
    hill,rock:Source
    testing.expect(t,source_make(&hill,.Heightfield,{65,1,65},1,16)) or_return
    other:=LAYER_DEFAULT
    other.material={100,1}
    testing.expect(t,source_layer_set(&hill,0,LAYER_DEFAULT) && source_layer_set(&hill,1,other)) or_return
    for z in 0..<65 {for x in 0..<65 {source_set(&hill,{x,0,z},math.sin(f32(x)*0.31)*3+math.cos(f32(z)*0.23)*2)}}
    for at in ([4][3]f32{{12.5,0,-9.5},{-20.5,0,17.5},{3.5,0,25.5},{-27.5,0,-27.5}}) {
        testing.expect(t,source_edit(&hill,{kind=.Hole,center=at,radius=2.2}).changed) or_return
        testing.expect(t,source_edit(&hill,{kind=.Paint,center=at+{6,0,2},radius=5,amount=0.6,layer=1}).changed) or_return
    }
    testing.expect(t,source_make(&rock,.Volume,{33,33,33},1,16)) or_return
    append(&w.data.entries,Data_Source{id={1,1},source=hill,change=1},Data_Source{id={2,2},source=rock,change=1})
    for &entry in w.data.entries {data_chunks_allocate(&entry,context.allocator)}
    for i in 0..<side*side {
        at:=mm.Transform{position={(f32(i%side)-f32(side-1)*0.5)*56,f32(i*7%5)-2,(f32(i/side)-f32(side-1)*0.5)*56},rotation=1,scale={1,1,1}}
        if i%4==1 {at.rotation=mm.quat_axis_angle({0,1,0},0.3)}
        if i%9==4 {at.rotation=mm.quat_axis_angle({0,0,1},0.12)}
        if i%5==2 {at.scale={1.1,0.8,1.05}}
        e:=core.create(&w.entities)
        core.add(&w.terrains,e,Terrain{source=i%16==5?{2,2}:{1,1},solid=true})
        core.add(&w.worlds,e,core.World_Transform{transform=at})
    }
    test_world_settle(w)
    return true
}

// The points a tile of a graph asks the ground under.
@(private)
ground_tile_points :: proc(tile:int) -> (points:[GROUND_TILE_SIDE*GROUND_TILE_SIDE][3]f32) {
    corner:=[3]f32{f32(tile%GROUND_TILES-GROUND_TILES/2),0,f32(tile/GROUND_TILES-GROUND_TILES/2)}*GROUND_TILE_SIZE
    for &p,k in points {p=corner+[3]f32{f32(k%GROUND_TILE_SIDE),0,f32(k/GROUND_TILE_SIDE)}*(GROUND_TILE_SIZE/(GROUND_TILE_SIDE-1))}
    return
}

@(private)
ground_hash :: proc(seed:u64,hit:core.Ground_Hit,found:core.Ground_Found) -> u64 {
    hit,found:=hit,found
    h:=hash.fnv64a(mem.ptr_to_bytes(&found),seed)
    h=hash.fnv64a(mem.ptr_to_bytes(&hit.point),h)
    h=hash.fnv64a(mem.ptr_to_bytes(&hit.normal),h)
    h=hash.fnv64a(mem.ptr_to_bytes(&hit.weights),h)
    return hash.fnv64a(mem.ptr_to_bytes(&hit.layers),h)
}

// The ground under 100 tiles of a graph over 64 terrains, straight down and
// along a graph that leans: median of the runs, after one that warms the
// caches, and the hash of every answer. Optional: -define:TERRAIN_BENCH=true
// and one thread.
@(test)
bench_terrain_ground_probe :: proc(t:^testing.T) {
    when !TERRAIN_BENCH {return} else {
        RUNS :: 7
        w:Ground_World
        if !test_world_init(t,&w) {return}
        defer test_world_destroy(&w)
        resident:Terrain_Resident
        defer terrain_resident_free(&resident)
        if !ground_lands(t,&w,8) {return}
        q:=ground_step(&w,&resident)
        points:=make([][GROUND_TILE_SIDE*GROUND_TILE_SIDE][3]f32,GROUND_TILES*GROUND_TILES,context.temp_allocator)
        for &p,i in points {p=ground_tile_points(i)}
        hits:=make([]core.Ground_Hit,GROUND_TILE_SIDE*GROUND_TILE_SIDE,context.temp_allocator)
        found:=make([]core.Ground_Found,len(hits),context.temp_allocator)
        for down in ([2][3]f32{{0,-1,0},{0.1,-1,0.05}}) {
            runs:[RUNS+1]f64
            answers:=u64(0xcbf29ce484222325)
            counts:[core.Ground_Found]int
            for &ms,r in runs {
                for &tile in points {
                    start:=time.tick_now()
                    for first:=0;first<len(tile);first+=64 {
                        last:=min(first+64,len(tile))
                        q.probe(q.user,tile[first:last],down,hits[first:last],found[first:last])
                    }
                    ms+=time.duration_milliseconds(time.tick_since(start))
                    if r>0 {continue}
                    for hit,k in hits {answers=ground_hash(answers,hit,found[k]);counts[found[k]]+=1}
                }
            }
            slice.sort(runs[1:])
            fmt.printfln("BENCH ground | %d views | %d tiles of %d | down %v | %.3f ms | %v | hash %x |",len(w.terrain_ground.views),len(points),GROUND_TILE_SIDE,down,runs[1+RUNS/2],counts,answers)
        }
    }
}
