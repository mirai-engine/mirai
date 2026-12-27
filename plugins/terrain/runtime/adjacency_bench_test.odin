package terrain

@(require) import "core:fmt"
@(require) import "core:math"
@(require) import "core:mem"
@(require) import "core:slice"
@(require) import "core:testing"
@(require) import "core:time"
@(require) import "mirai:core"
@(require) import "mirai:std/base"

// What Volumes with caves cost to collide with and to stitch, on one thread,
// each with a digest of what it made: the same before and after a change that
// only makes it faster. Optional: -define:TERRAIN_BENCH=true.

// The bytes of what a chunk collides with, onto a digest.
@(private="file")
bench_digest :: proc(mesh:^Chunk_Mesh,digest:u64) -> (h:u64) {
    h=base.hash64(slice.to_bytes(mesh.geometry.positions[:]),digest)
    h=base.hash64(slice.to_bytes(mesh.geometry.normals[:]),h)
    h=base.hash64(slice.to_bytes(mesh.geometry.indices[:]),h)
    return base.hash64(mesh.disabled_edges[:],h)
}

@(private="file")
bench_cave :: proc(p:[3]f32,pitch:f32) -> f32 {
    x,y,z:=p.x*pitch+0.3,p.y*pitch*0.93+0.2,p.z*pitch*0.87+0.7
    return clamp(3*(math.sin(x)*math.cos(y)+math.sin(y)*math.cos(z)+math.sin(z)*math.cos(x))+0.4,-4,4)
}

// The colliders of a dense cave: every chunk, and of that what the edges
// across its faces cost.
@(test)
bench_volume_cave_collision :: proc(t:^testing.T) {
    when !TERRAIN_BENCH {return} else {
        testing.set_fail_timeout(t,900*time.Second)
        ROUNDS :: 7
        s:Source;defer source_destroy(&s)
        if !testing.expect(t,source_make(&s,.Volume,{97,97,97},1,16)) {return}
        for z in 0..<97 {for y in 0..<97 {for x in 0..<97 {source_set(&s,{x,y,z},bench_cave({f32(x),f32(y),f32(z)},0.45))}}}
        q:=quad_of(&s)
        mesh:Chunk_Mesh;chunk_mesh_init(&mesh);defer chunk_mesh_destroy(&mesh)
        whole,bare:[ROUNDS]f64
        triangles,masked:=0,0
        digest:u64
        for round in 0..<ROUNDS {
            digest,triangles,masked=0,0,0
            for i in 0..<q.first[1] {
                start:=time.tick_now()
                testing.expect(t,volume_ground_build(&s,&q,i,&mesh))
                whole[round]+=time.duration_milliseconds(time.tick_since(start))
                digest=bench_digest(&mesh,digest)
                triangles+=len(mesh.geometry.indices)/3
                for mask in mesh.disabled_edges {masked+=int(mask&1)+int(mask>>1&1)+int(mask>>2&1)}
                chunk_mesh_clear(&mesh)
                low,high,_:=chunk_region(&s,chunk_coord(&s,i))
                start=time.tick_now()
                testing.expect(t,chunk_volume_surface(&s,low,high,&mesh,false,{}))
                bare[round]+=time.duration_milliseconds(time.tick_since(start))
                free_all(context.temp_allocator)
            }
        }
        slice.sort(whole[:]);slice.sort(bare[:])
        fmt.printfln("BENCH cave collision: %d chunks, %d triangles, %d edges off | build %.2f ms, without edges %.2f ms, edges %.2f ms | digest %x",q.first[1],triangles,masked,whole[ROUNDS/2],bare[ROUNDS/2],whole[ROUNDS/2]-bare[ROUNDS/2],digest)
    }
}

// 1000 digs of each kind in a Volume beside another: the pieces of the other
// that each builds again, and what that costs.
@(test)
bench_digs_beside_a_volume :: proc(t:^testing.T) {
    when !TERRAIN_BENCH {return} else {
        testing.set_fail_timeout(t,1800*time.Second)
        DIGS :: 1000
        N :: 65
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer {for &entry in w.data.entries {data_entry_free(&entry)};delete(w.data.entries);w.data.entries={}}
        resident:Terrain_Resident;defer resident_pieces_free(&resident)
        for k in 0..<2 {
            entry:=Data_Source{id={701,u64(k+1)},change=1}
            s:=&entry.source
            if !testing.expect(t,source_make(s,.Volume,{N,N,N},1,16)) {return}
            for z in 0..<N {for y in 0..<N {for x in 0..<N {source_set(s,{x,y,z},bench_cave({f32(x+k*(N-1)),f32(y),f32(z)},0.3))}}}
            if !testing.expect(t,data_chunks_allocate(&entry,context.allocator)) {return}
            e:=core.create(&w.entities)
            append(&w.data.entries,entry)
            append(&resident.owners,Resident_Owner{entity=e,source=entry.id})
            core.add(&w.terrains,e,Terrain{source=entry.id})
            core.add(&w.worlds,e,core.World_Transform{transform={position={f32(k*(N-1)),0,0},rotation=1,scale=1}})
        }
        test_world_settle(&w.w)
        owners_sides(&resident,&w.data,core.read(&w.terrains),core.read(&w.worlds),nil)
        testing.expect(t,resident.owners[0].sides[1].owner==1)
        mesh:Chunk_Mesh;chunk_mesh_init(&mesh);defer chunk_mesh_destroy(&mesh)
        q:=quad_of(&w.data.entries[0].source)
        total:=quad_total(&q)
        key_of :: proc(resident:^Terrain_Resident,data:^Terrain_Data,q:^Quad,i:int,edits:bool) -> u64 {
            s:=&data.entries[0].source
            low,high:=quad_region3(s,q,i)
            return edge_key(resident,data,&resident.owners[0],s,low,high,edits)
        }
        keys:=make([][2]u64,total);defer delete(keys)
        for &key,i in keys {key={key_of(&resident,&w.data,&q,i,true),key_of(&resident,&w.data,&q,i,false)}}
        Kind :: struct {name:string,at:[3]f32}
        for kind in ([3]Kind{{"interior",{8,8,8}},{"border",{1,8,8}},{"corner",{1,16,16}}}) {
            solid,shown:=0,0
            keyed,rebuilt:time.Duration
            for dig in 0..<DIGS {
                s:=&w.data.entries[1].source
                at:=kind.at+{0,f32(dig%3)*16,f32(dig/3%3)*16}
                change:=source_edit(s,{kind=dig/9%2==0?.Carve:.Add,center=source_origin(s)+at,radius=1.5,amount=1,open={0}})
                if change.changed {data_mark(&w.data.entries[1],change)}
                for i in 0..<total {
                    start:=time.tick_now()
                    now:=[2]u64{key_of(&resident,&w.data,&q,i,true),key_of(&resident,&w.data,&q,i,false)}
                    keyed+=time.tick_since(start)
                    if now[1]!=keys[i][1] {shown+=1}
                    if now[0]!=keys[i][0] {
                        solid+=1
                        start=time.tick_now()
                        testing.expect(t,volume_ground_build(&w.data.entries[0].source,&q,i,&mesh,{edges=owner_edges(&resident,&w.data,&resident.owners[0])}))
                        rebuilt+=time.tick_since(start)
                        free_all(context.temp_allocator)
                    }
                    keys[i]=now
                }
            }
            fmt.printfln("BENCH digs beside, %s: %d digs | %d colliders and %d shown pieces of the other built again | colliders %.1f ms, keys %.1f ms",kind.name,DIGS,solid,shown,time.duration_milliseconds(rebuilt),time.duration_milliseconds(keyed))
        }
        digest:u64
        for i in 0..<total {
            testing.expect(t,volume_ground_build(&w.data.entries[0].source,&q,i,&mesh,{edges=owner_edges(&resident,&w.data,&resident.owners[0])}))
            digest=bench_digest(&mesh,digest)
            free_all(context.temp_allocator)
        }
        fmt.printfln("BENCH digs beside: digest %x",digest)
    }
}

// Many terrains in a grid, each of a source of its own: who is beside whom,
// after one of them moved and as nothing did, and the keys of every piece.
@(test)
bench_adjacency_of_many_terrains :: proc(t:^testing.T) {
    when !TERRAIN_BENCH {return} else {
        testing.set_fail_timeout(t,900*time.Second)
        ROUNDS :: 5
        for kind in Source_Kind {for side in ([3]int{8,16,32}) {
            w:Terrain_Test_World
            if !terrain_test_world_init(t,&w) {return}
            defer terrain_test_world_free(&w)
            defer {for &entry in w.data.entries {data_entry_free(&entry)};delete(w.data.entries);w.data.entries={}}
            resident:Terrain_Resident;defer resident_pieces_free(&resident)
            owners:=make([]core.Entity,side*side);defer delete(owners)
            for &e,k in owners {
                entry:=Data_Source{id={u64(711+int(kind)),u64(k+1)},change=1}
                if !testing.expect(t,source_make(&entry.source,kind,kind==.Volume?[3]int{33,33,33}:[3]int{33,1,33},1,8) && data_chunks_allocate(&entry,context.allocator)) {return}
                e=core.create(&w.entities)
                append(&w.data.entries,entry)
                append(&resident.owners,Resident_Owner{entity=e,source=entry.id})
                core.add(&w.terrains,e,Terrain{source=entry.id})
                // A Volume in ten is of another turn: it meets none.
                turned:=kind==.Volume && k%10==9
                core.add(&w.worlds,e,core.World_Transform{transform={position={f32(k%side)*32,0,f32(k/side)*32},rotation=turned?quaternion(w=0.9238795,x=0,y=0.3826834,z=0):1,scale=1}})
            }
            test_world_settle(&w.w)
            moved,still,keyed:[ROUNDS]f64
            key:u64
            for round in 0..<ROUNDS {
                core.edit(&w.worlds,owners[0]).transform.position.y=f32(round%2)
                start:=time.tick_now()
                owners_sides(&resident,&w.data,core.read(&w.terrains),core.read(&w.worlds),nil)
                moved[round]=time.duration_milliseconds(time.tick_since(start))
                start=time.tick_now()
                owners_sides(&resident,&w.data,core.read(&w.terrains),core.read(&w.worlds),nil)
                still[round]=time.duration_milliseconds(time.tick_since(start))
                start=time.tick_now()
                for &owner,k in resident.owners {
                    s:=&w.data.entries[k].source
                    for i in 0..<w.data.entries[k].quad.first[1] {
                        low,high,_:=chunk_region(s,chunk_coord(s,i))
                        key~=edge_key(&resident,&w.data,&owner,s,low,high)
                    }
                }
                keyed[round]=time.duration_milliseconds(time.tick_since(start))
            }
            digest:u64
            for &owner in resident.owners {for &beside in owner.sides {
                digest=base.hash_mix(digest,u64(beside.owner+1)<<8|u64(beside.owns))
                if beside.owner>=0 {digest=base.hash64(mem.ptr_to_bytes(&beside.offset),digest)}
            }}
            slice.sort(moved[:]);slice.sort(still[:]);slice.sort(keyed[:])
            fmt.printfln("BENCH adjacency of %d %v | one moved %.3f ms, none moved %.3f ms, keys of every chunk %.3f ms (%v) | digest %x",side*side,kind,moved[ROUNDS/2],still[ROUNDS/2],keyed[ROUNDS/2],key!=1,digest)
        }}
    }
}
