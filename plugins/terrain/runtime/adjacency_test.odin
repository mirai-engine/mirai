package terrain

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import phys "plugins:physics/runtime"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"

@(private="file")
slope_height :: proc(x,z:int) -> f32 {return 0.002*f32(x*x)+0.5*math.sin(f32(z)*0.2)}

// Two sources of one slope cut at a sample, the second's edge raised off it:
// a, samples x from 0 to 32, and b from 32 on.
@(private="file")
edge_sources :: proc(t:^testing.T,a,b:^Source,samples:=33,cells:=16) {
    testing.expect(t,source_make(a,.Heightfield,{samples,1,samples},1,cells))
    testing.expect(t,source_make(b,.Heightfield,{samples,1,samples},1,cells))
    for z in 0..<samples {for x in 0..<samples {
        testing.expect(t,source_set(a,{x,0,z},slope_height(x,z)))
        testing.expect(t,source_set(b,{x,0,z},slope_height(x+samples-1,z)+(x==0?0.3:0)))
    }}
}

// Across an edge two Heightfields share, a build reads the other: the
// samples of the edge are those of the one that owns it, the normals and the
// rules of the layers see across it, and the collider keeps no edge where the
// ground goes on flat.
@(test)
chunks_on_a_shared_edge_read_the_terrain_beside_them :: proc(t:^testing.T) {
    a,b:Source;defer source_destroy(&a);defer source_destroy(&b)
    edge_sources(t,&a,&b)
    n:=int(a.samples.x)-1
    into_a:=Chunk_Join{edges={{s=&b,side=1,offset={n,0,0}}}}
    into_b:=Chunk_Join{edges={{s=&a,side=0,offset={-n,0,0},owns=true}}}
    ma,mb:Chunk_Mesh
    chunk_mesh_init(&ma);defer chunk_mesh_destroy(&ma)
    chunk_mesh_init(&mb);defer chunk_mesh_destroy(&mb)
    testing.expect(t,chunk_build(&a,{1,0,0},&ma,{},into_a))
    testing.expect(t,chunk_build(&b,{0,0,0},&mb,{},into_b))
    // Vertices of the edge in the space of a.
    edge_a,edge_b:=0,0
    for p,i in ma.geometry.positions {
        at:=p+ma.origin
        if abs(at.x-source_origin(&a).x-f32(n))>1e-4 {continue}
        edge_a+=1
        for q,j in mb.geometry.positions {
            other:=q+mb.origin-source_origin(&b)+source_origin(&a)+{f32(n),0,0}
            if linalg.length(other.xz-at.xz)>1e-4 {continue}
            edge_b+=1
            testing.expectf(t,abs(other.y-at.y)<1e-5,"the edge stands where its owner has it: %v and %v",at.y,other.y)
            testing.expectf(t,linalg.length(ma.geometry.normals[i]-mb.geometry.normals[j])<1e-4,"one normal on the edge: %v and %v",ma.geometry.normals[i],mb.geometry.normals[j])
        }
    }
    testing.expect(t,edge_a==17 && edge_b==17)
    // The colliders take the same heights there, and the plane goes on across: no edge stays.
    ga,gb:Chunk_Mesh
    chunk_mesh_init(&ga);defer chunk_mesh_destroy(&ga)
    chunk_mesh_init(&gb);defer chunk_mesh_destroy(&gb)
    testing.expect(t,chunk_ground_build(&a,{1,0,0},&ga,into_a))
    testing.expect(t,chunk_ground_build(&b,{0,0,0},&gb,into_b))
    if !testing.expect(t,ga.rows>1 && gb.rows==ga.rows) {return}
    for row in 0..<gb.rows {testing.expect(t,abs(gb.heights[row*gb.columns]-ga.heights[row*ga.columns+ga.columns-1])<1e-5)}
    rows:=ga.rows-1
    disabled:=0
    for i in 0..<rows {if ga.disabled_borders[rows+i]!=0 {disabled+=1}}
    testing.expect_value(t,disabled,rows)
    // The normal of the edge is that of the slope, not one of a side alone.
    testing.expect(t,ma.maps.normal[16]==normal_bytes(heightfield_normal(&a,n,0,1,into_a.edges)))
    alone:=heightfield_normal(&a,n,8,1)
    across:=heightfield_normal(&a,n,8,1,into_a.edges)
    testing.expect(t,abs(across.x+f32(0.128)/math.sqrt(f32(1+0.128*0.128)))<0.01 && linalg.length(alone-across)>1e-4)
}

@(private="file")
edge_world :: proc(t:^testing.T,w:^Terrain_Test_World,root:string,types:^asset.Types) -> (owners:[2]core.Entity) {
    a,b:Source;defer source_destroy(&a);defer source_destroy(&b)
    edge_sources(t,&a,&b,65,16)
    a.revision,b.revision=1,1
    ids:=[2]base.Asset_Id{{401,1},{401,2}}
    testing.expect_value(t,source_save(&a,fmt.tprintf("%s/a.terrain",root),ids[0],types),asset.Error.None)
    testing.expect_value(t,source_save(&b,fmt.tprintf("%s/b.terrain",root),ids[1],types),asset.Error.None)
    for id,k in ids {
        owners[k]=core.create(&w.entities)
        place:=core.TRANSFORM_IDENTITY
        place.position.x=f32(64*k)
        core.add(&w.transforms,owners[k],place)
        core.add(&w.worlds,owners[k],core.World_Transform{transform={position=place.position,rotation=place.rotation,scale=place.scale}})
        core.add(&w.terrains,owners[k],Terrain{source=id,solid=true})
    }
    test_world_settle(&w.w)
    return
}

// Two terrains placed edge to edge meet by themselves: each finds the other
// beside it, the levels of the border they share are one, the ground is
// continuous for bodies, and a brush over the edge writes both.
@(test)
heightfields_edge_to_edge_meet_and_a_brush_over_their_edge_writes_both :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    owners:=edge_world(t,&w,root,&types)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=1024}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    view:=core.VIEW_DEFAULT
    view.position={-40,30,0}
    view.size={1440,900}
    for _ in 0..<4 {terrain_test_update(&w,&resident,&app,view=view,settings={})}
    if !testing.expect_value(t,len(resident.owners),2) {return}
    oa,ob:=&resident.owners[0],&resident.owners[1]
    if oa.entity!=owners[0] {oa,ob=ob,oa}
    past_a,past_b:=owner_side(oa,1),owner_side(ob,0)
    if !testing.expect(t,past_a!=nil && past_b!=nil,"each finds the other beside it") {return}
    testing.expect(t,!past_a.owns && past_b.owns,"the edge is of the terrain of the lower Id")
    // The segments of the shared line, from each side.
    sa,sb:=resident_source_find(&resident,oa.source,oa.entity),resident_source_find(&resident,ob.source,ob.entity)
    ba,bb:=resident_border(&resident,resident_owner_find(&resident,sa.owner,sa.id),sa),resident_border(&resident,resident_owner_find(&resident,sb.owner,sb.id),sb)
    for z in 0..<ba.counts.y {
        testing.expect_value(t,border_vertical(&bb,0,z),border_vertical(&ba,ba.counts.x,z))
        testing.expect_value(t,border_corner(&bb,0,z),border_corner(&ba,ba.counts.x,z))
    }
    // The ground is continuous over the edge: just past it, b stands where a does.
    for x in ([2]f32{31.99,32.01}) {
        hit,found:=phys.raycast({&w.state},{x,20,4},{0,-1,0})
        if testing.expectf(t,found,"no ground at x %v",x) {testing.expectf(t,abs(hit.point.y-slope_height(64,36))<0.05,"at x %v the ground is at %v",x,hit.point.y)}
    }
    // A brush over the edge raises both.
    ea,eb:=data_find(&w.data,oa.source),data_find(&w.data,ob.source)
    before_a,before_b:=grid_get(&ea.source.field,64,32),grid_get(&eb.source.field,0,32)
    dig(&w.terrain_requests,{kind=.Raise,center={32,0,0},radius=3,amount=1})
    terrain_test_update(&w,&resident,&app,view=view,settings={})
    ea,eb=data_find(&w.data,oa.source),data_find(&w.data,ob.source)
    testing.expect(t,grid_get(&ea.source.field,64,32)>before_a+0.5 && grid_get(&eb.source.field,0,32)>before_b+0.5)
    // Hold either side of a hole while the other builds. All four pieces
    // keep their old drawing until both banks of the stroke can show.
    for kind,side in ([2]Brush_Kind{.Hole,.Fill}) {
        meshes:=[4]base.Asset_Id{slot_at(&sa.chunks,7).mesh,slot_at(&sa.chunks,11).mesh,slot_at(&sb.chunks,4).mesh,slot_at(&sb.chunks,8).mesh}
        dig(&w.terrain_requests,{kind=kind,center={32,0,0},radius=3,amount=1},owners[side])
        terrain_test_tick(&w,&resident,&app,{},view)
        for _ in 0..<6 {
            for slot in w.data.work {if slot.kind==.Build && slot.owner==owners[side] {slot.counter.pending=1}}
            terrain_test_tick(&w,&resident,&app,{},view)
            for slot in w.data.work {slot.counter.pending=0}
        }
        testing.expect(t,len(sa.staged)+len(sb.staged)>0)
        testing.expect_value(t,[4]base.Asset_Id{slot_at(&sa.chunks,7).mesh,slot_at(&sa.chunks,11).mesh,slot_at(&sb.chunks,4).mesh,slot_at(&sb.chunks,8).mesh},meshes)
        terrain_test_update(&w,&resident,&app,view=view,settings={})
        for m,i in ([4]base.Asset_Id{slot_at(&sa.chunks,7).mesh,slot_at(&sa.chunks,11).mesh,slot_at(&sb.chunks,4).mesh,slot_at(&sb.chunks,8).mesh}) {
            testing.expect(t,m!={} && m!=meshes[i])
        }
    }
    testing.expect_value(t,w.problems.count,0)
}

// A Volume of the sources of a test and where it stands, in samples.
@(private="file")
Box :: struct {at:[3]int,chunks:[3]int}
@(private="file") BOX_CELLS :: 8

// Which side of a Volume another meets, over its six, and where; and what
// keeps two from meeting.
@(test)
volumes_meet_over_their_six_sides :: proc(t:^testing.T) {
    turned:quaternion128=quaternion(w=0.92387953,x=0,y=0.38268343,z=0)
    Case :: struct {
        name:string,
        at:[3]f32,          // where the first sample of the second is, in samples of the first
        chunks:[3]int,      // of the second: the first has 3, 2 and 4
        side:int,           // that it touches; SIDES: an edge or a corner alone; -1: none
        turn:quaternion128, // of the second alone; 0: none
        scale:f32,          // of the second alone, 0: that of the first
        cell:f32,           // of the second, 0: that of the first
        cells:int,          // of a chunk of the second, 0: those of the first
        meets:bool,
    }
    for c in ([]Case{
        {"-X",{-16,0,0},{2,2,4},0,0,0,0,0,true},{"+X",{24,0,0},{2,2,4},1,0,0,0,0,true},
        {"-Z",{0,0,-8},{3,2,1},2,0,0,0,0,true},{"+Z",{0,0,32},{3,2,1},3,0,0,0,0,true},
        {"-Y",{0,-24,0},{3,3,4},4,0,0,0,0,true},{"+Y",{0,16,0},{3,3,4},5,0,0,0,0,true},
        {"shifted by whole chunks along both ways of a side",{24,-8,16},{1,2,4},1,0,0,0,0,true},
        {"a hair off a sample",{24.0004,0,0},{2,2,4},1,0,0,0,0,true},
        {"apart",{25,0,0},{2,2,4},-1,0,0,0,0,false},
        {"one in the other",{23,0,0},{2,2,4},-1,0,0,0,0,false},
        {"an edge alone",{24,16,0},{2,2,4},6,0,0,0,0,false},
        {"a corner alone",{24,16,32},{2,2,4},6,0,0,0,0,false},
        {"shifted by a part of a chunk",{24,4,0},{2,2,4},1,0,0,0,0,false},
        {"past the end of the side",{24,16,8},{2,2,4},6,0,0,0,0,false},
        {"off the lattice",{24,0,0.3},{2,2,4},-1,0,0,0,0,false},
        {"off the lattice up",{24,0.3,0},{2,2,4},-1,0,0,0,0,false},
        {"turned",{24,0,0},{2,2,4},-1,turned,0,0,0,false},
        {"of another scale",{24,0,0},{2,2,4},-1,0,1.5,0,0,false},
        {"of another cell",{24,0,0},{2,2,4},-1,0,0,0.25,0,false},
        {"of other chunks",{24,0,0},{2,2,4},-1,0,0,0,16,false},
    }) {
        // Turned and scaled as one, which keeps them side by side.
        place:=mm.Transform{position={40,-7,12},rotation=turned,scale=2}
        a,b:=box_info({3,2,4},0.5,BOX_CELLS),box_info(c.chunks,c.cell>0?c.cell:0.5,c.cells>0?c.cells:BOX_CELLS)
        beside:=place
        beside.position=mm.transform_point(place,source_origin(&a)+c.at*a.cell-source_origin(&b))
        if c.turn!=0 {beside.rotation=place.rotation*c.turn}
        if c.scale>0 {beside.scale=c.scale}
        side,offset,_,meets:=side_of(&a,place,&b,beside)
        if !testing.expectf(t,meets==c.meets && side==c.side,"%s: meets %v by side %d",c.name,meets,side) || !meets {continue}
        testing.expectf(t,offset=={int(math.round(c.at.x)),int(math.round(c.at.y)),int(math.round(c.at.z))},"%s: side %d at %v",c.name,side,offset)
        // Seen from the other it is the side across, at the way back.
        back,way,_,met:=side_of(&b,beside,&a,place)
        testing.expectf(t,met && back==c.side~1 && way==-offset,"%s: back by side %d at %v",c.name,back,way)
        b.kind,b.samples.y=.Heightfield,1
        _,_,_,met=side_of(&a,place,&b,beside)
        testing.expectf(t,!met,"%s: a Heightfield meets no Volume",c.name)
    }
}

@(private="file")
box_info :: proc(chunks:[3]int,cell:f32,cells:int) -> (s:Source) {
    s.info={kind=.Volume,cell=cell,chunk_cells=u32(cells)}
    for axis in 0..<3 {s.samples[axis]=u32(chunks[axis]*cells+1)}
    return
}

// Rock with caves that reach everywhere, by its place in the world, wide times as large.
@(private="file")
cave_field :: proc(p:[3]int,wide:=f32(1)) -> f32 {
    x,y,z:=f32(p.x)/wide*0.61+0.3,f32(p.y)/wide*0.57+0.2,f32(p.z)/wide*0.53+0.7
    return clamp((3*(math.sin(x)*math.cos(y)+math.sin(y)*math.cos(z)+math.sin(z)*math.cos(x))+0.4)*wide,-4,4)
}

// What piece i of an owner is built with, its reads in edges.
@(private)
piece_join :: proc(resident:^Terrain_Resident,data:^Terrain_Data,owner:^Resident_Owner,q:^Quad,i:int,edges:^[PIECE_EDGES_MAX]Edge_Read) -> Chunk_Join {
    count:int
    edges^,count=owner_edges_for(resident,data,owner,quad_region3(&owner_entry(data,owner).source,q,i))
    return {edges=edges[:count],open=owner_open(owner)}
}

// Whether a place on a side of a box is within some cells of its end along the side.
@(private="file")
box_ends :: proc(box:Box,place:[3]f32,cells:=f32(1)) -> bool {
    ends:=0
    for axis in 0..<3 {if d:=place[axis]-f32(box.at[axis]);d<=cells || d>=f32(box.chunks[axis]*BOX_CELLS)-cells {ends+=1}}
    return ends>1
}

// Volumes side by side build one surface: the pieces of all of them together
// close, whatever pieces show, chunks or nodes, and wherever one ends beside
// or around another, each closed where no other goes on. On the sides they
// share they have the same vertices, locked, with one normal, by the samples
// of the lower Id.
@(test)
volumes_side_by_side_close_as_one_surface :: proc(t:^testing.T) {
    // Two Volumes hold a point between samples at other places of theirs: it is the same to the last bits.
    SAME :: 1e-5
    Case :: struct {name:string,boxes:[]Box,sides:int,wide:f32} // sides: how many go on, over all of them; wide: its caves, which nodes show too
    for c in ([]Case{
        {"along x",{{{0,0,0},{2,2,2}},{{16,0,0},{2,2,2}}},2,0},
        {"along y",{{{0,0,0},{2,2,2}},{{0,16,0},{2,2,2}}},2,0},
        {"along z",{{{0,0,0},{2,2,2}},{{0,0,16},{2,2,2}}},2,0},
        {"one chunk thick",{{{0,0,0},{1,2,2}},{{8,0,0},{1,2,2}},{{16,0,0},{1,2,2}}},4,0},
        {"shifted by a chunk",{{{0,0,0},{2,2,2}},{{16,8,-8},{2,2,2}}},2,0},
        {"a low one beside a tall one",{{{0,0,0},{2,3,2}},{{16,8,0},{1,1,1}}},2,0},
        {"four around an edge",{{{0,0,0},{1,2,1}},{{8,0,0},{2,2,1}},{{0,0,8},{1,2,2}},{{8,0,8},{2,2,2}}},8,0},
        {"three around an edge",{{{0,0,0},{2,2,2}},{{16,0,0},{2,2,2}},{{0,16,0},{2,2,2}}},4,0},
        {"eight around a corner",{{{0,0,0},{1,1,1}},{{8,0,0},{1,1,1}},{{0,8,0},{1,1,1}},{{8,8,0},{1,1,1}},{{0,0,8},{1,1,1}},{{8,0,8},{1,1,1}},{{0,8,8},{1,1,1}},{{8,8,8},{1,1,1}}},24,0},
        {"two against one side",{{{0,0,0},{1,2,1}},{{8,8,0},{1,1,1}},{{8,0,0},{1,1,1}}},6,0},
        {"a long one beside two",{{{0,0,0},{2,2,4}},{{16,0,0},{2,2,2}},{{16,0,16},{2,2,2}}},6,0},
        {"a long one of the highest Id beside two",{{{16,0,16},{2,2,2}},{{16,0,0},{2,2,2}},{{0,0,0},{2,2,4}}},6,0},
        {"two beside a long one that end apart",{{{0,0,0},{2,3,4}},{{16,0,0},{2,2,2}},{{16,8,16},{1,2,3}}},6,0},
        {"two apart beside a long one",{{{0,0,0},{2,2,5}},{{16,0,0},{2,2,2}},{{16,0,24},{2,2,2}}},4,0},
        {"four on one side",{{{0,0,0},{1,2,2}},{{8,0,0},{1,1,1}},{{8,8,0},{1,1,1}},{{8,0,8},{1,1,1}},{{8,8,8},{1,1,1}}},16,0},
        {"three of four on one side",{{{0,0,0},{1,2,2}},{{8,0,0},{1,1,1}},{{8,8,0},{1,1,1}},{{8,0,8},{1,1,1}}},10,0},
        {"large ones along x",{{{0,0,0},{8,8,8}},{{64,0,0},{8,8,8}}},2,7},
        {"a large long one beside two",{{{0,0,0},{4,8,12}},{{32,0,0},{4,8,6}},{{32,0,48},{4,8,6}}},6,7},
        {"large ones around an edge",{{{0,0,0},{4,8,8}},{{32,0,0},{4,8,8}},{{0,0,64},{4,8,8}},{{32,0,64},{4,8,8}}},8,7},
    }) {
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer {for &entry in w.data.entries {data_entry_free(&entry)};delete(w.data.entries);w.data.entries={}}
        resident:Terrain_Resident
        defer {delete(resident.sources);resident.sources={};resident_pieces_free(&resident)}
        for box,k in c.boxes {
            entry:=Data_Source{id={501,u64(k+1)},change=1,allocator=context.allocator}
            s:=&entry.source
            if !testing.expect(t,source_make(s,.Volume,box.chunks*BOX_CELLS+1,1,BOX_CELLS)) {return}
            for z in 0..<int(s.samples.z) {for y in 0..<int(s.samples.y) {for x in 0..<int(s.samples.x) {
                p:=[3]int{x,y,z}
                value:=cave_field(p+box.at,max(c.wide,1))
                // What a side holds that another owns is not read.
                if len(c.boxes)<=3 && k>0 {for side in 0..<SIDES {if edge_on(s,side,p) {value=clamp(value*0.3-0.5,-4,4)}}}
                testing.expect(t,source_set(s,p,value))
            }}}
            e:=core.create(&w.entities)
            if !testing.expect(t,data_chunks_allocate(&entry,context.allocator)) {return}
            append(&w.data.entries,entry)
            append(&resident.owners,Resident_Owner{entity=e,source=entry.id,quad=entry.quad})
            append(&resident.sources,Resident_Source{id=entry.id,owner=e,quad=entry.quad,deep=make([]bool,entry.quad.first[1],context.temp_allocator)})
            held:=&resident.sources[len(resident.sources)-1].chunks
            testing.expect(t,slots_init(held,quad_total(&entry.quad),context.temp_allocator))
            for i in 0..<entry.quad.first[1] {slots_hold(held,i)}
            core.add(&w.terrains,e,Terrain{source=entry.id})
            core.add(&w.worlds,e,core.World_Transform{transform={position=[3]f32{f32(box.at.x),f32(box.at.y),f32(box.at.z)}-source_origin(s),rotation=1,scale=1}})
        }
        test_world_settle(&w.w)
        owners_sides(&resident,&w.data,core.read(&w.terrains),core.read(&w.worlds),nil,nil)
        shared:=0
        for owner in resident.owners {for side in owner.sides {if side.side<SIDES {shared+=1}}}
        testing.expectf(t,shared==c.sides,"%s: %d sides go on, not %d",c.name,shared,c.sides)
        // As chunks, as nodes, and every other box as nodes.
        for shown in 0..<3 {
            whole,welded:geom.Mesh_Buffer
            geom.mesh_buffer_init(&whole);defer geom.mesh_buffer_destroy(&whole)
            geom.mesh_buffer_init(&welded);defer geom.mesh_buffer_destroy(&welded)
            Seen :: struct {box:int,place,normal:[3]f32}
            seams:=make([dynamic]Seen,context.temp_allocator)
            met,smooth:=0,0
            for &source,k in resident.sources {for &deep in source.deep {deep=shown==0 || shown==2 && k%2==0}}
            mesh:Chunk_Mesh;chunk_mesh_init(&mesh);defer chunk_mesh_destroy(&mesh)
            for &owner,k in resident.owners {
                s:=&w.data.entries[k].source
                q:=quad_of(s)
                nodes:=shown==1 || shown==2 && k%2==1
                from,to:=nodes?q.first[q.depth]:0,nodes?quad_total(&q):q.first[1]
                for i in from..<to {
                    edges:[PIECE_EDGES_MAX]Edge_Read
                    join:=piece_join(&resident,&w.data,&owner,&q,i,&edges)
                    built:=nodes?node_build(s,&q,i,{},nil,&mesh,join):chunk_build(s,chunk_coord(s,i),&mesh,{},join,volume_beside(&resident,&w.data,&owner,linalg.to_int(chunk_coord(s,i))))
                    if !testing.expectf(t,built && len(mesh.locked)==len(mesh.geometry.positions),"%s: box %d, piece %d",c.name,k,i) {return}
                    first:=u32(len(whole.positions))
                    at:=[3]f32{f32(c.boxes[k].at.x),f32(c.boxes[k].at.y),f32(c.boxes[k].at.z)}-source_origin(s)+mesh.origin
                    for p,v in mesh.geometry.positions {
                        place,normal:=p+at,mesh.geometry.normals[v]
                        append(&whole.positions,place)
                        for which in owner_open(&owner) {
                            axis:=side_axis(which)
                            if place[axis]!=f32(c.boxes[k].at[axis]+(which&1==0?0:c.boxes[k].chunks[axis]*BOX_CELLS)) {continue}
                            testing.expectf(t,mesh.locked[v],"%s: the vertex at %v of a side is locked",c.name,place)
                            for seen in seams {
                                if seen.box==k || linalg.length(seen.place-place)>SAME {continue}
                                met+=1
                                // Within a cell of what they show of an end of the two, the normals are those of what closes each.
                                cells:=f32(shown==0?1:2*COARSE)
                                if box_ends(c.boxes[k],place,cells) || box_ends(c.boxes[seen.box],place,cells) {continue}
                                smooth+=1
                                testing.expectf(t,linalg.length(seen.normal-normal)<1e-4,"%s: one normal at %v: %v and %v",c.name,place,seen.normal,normal)
                            }
                            append(&seams,Seen{k,place,normal})
                        }
                    }
                    for index in mesh.geometry.indices {append(&whole.indices,first+index)}
                }
            }
            // The caves of the small ones are narrower than what a node shows.
            testing.expectf(t,shown>0 && c.wide==0 || met>20 && smooth>5,"%s: %d vertices meet, %d with one normal",c.name,met,smooth)
            if !testing.expect(t,geom.mesh_weld(geom.mesh_buffer_view(&whole),SAME,&welded)) {return}
            testing.expectf(t,len(whole.indices)==0 && shown==1 && c.wide==0 || geom.mesh_is_closed(welded.positions[:],welded.indices[:]),"%s, shown as %d: the surface of all the Volumes closes",c.name,shown)
        }
    }
}

// A brush over a side Volumes share writes every one it reaches, over a
// corner too, and the outermost samples of the sides that go on: what they
// share about a surface holds one value, and the other sides stay closed.
@(test)
a_brush_over_a_side_volumes_share_writes_them_all :: proc(t:^testing.T) {
    Case :: struct {
        name:string,
        boxes:[]Box,
        center:[3]f32, // of a sphere of 4 samples
        radius:f32,
        owner:int,     // the box the edit names; -1: none
        joined:int,    // the box that joins a ground; -1: none
        over:bool,     // the sphere is over a side they share
        open:[]Side_Set, // by box, the sides its brush opens; ~{}: it takes none
    }
    NONE :: ~Side_Set{}
    for c in ([]Case{
        {"over +X",{{{0,0,0},{2,2,2}},{{16,0,0},{2,2,2}}},{16,8,8},4,-1,-1,true,{{1},{0}}},
        {"over -X, asked of the other",{{{0,0,0},{2,2,2}},{{16,0,0},{2,2,2}}},{16,8,8},4,1,-1,true,{{1},{0}}},
        {"over +Y",{{{0,0,0},{2,2,2}},{{0,16,0},{2,2,2}}},{8,16,8},4,0,-1,true,{{5},{4}}},
        {"over +Z",{{{0,0,0},{2,2,2}},{{0,0,16},{2,2,2}}},{8,8,16},4,0,-1,true,{{3},{2}}},
        {"beside a side, within its distances",{{{0,0,0},{2,2,2}},{{16,0,0},{2,2,2}}},{9,8,8},4,0,-1,false,{{1},{0}}},
        {"far from a side",{{{0,0,0},{2,2,2}},{{16,0,0},{2,2,2}}},{5,8,8},2,0,-1,false,{{},NONE}},
        {"over the edge of four",{{{0,0,0},{1,2,1}},{{8,0,0},{1,2,1}},{{0,0,8},{1,2,1}},{{8,0,8},{1,2,1}}},{8,8,8},4,0,-1,true,{{1,3},{0,3},{1,2},{0,2}}},
        {"beside one that joins a ground",{{{0,0,0},{2,2,2}},{{16,0,0},{2,2,2}}},{16,8,8},4,0,1,false,{{},NONE}},
    }) {
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer {for &entry in w.data.entries {data_entry_free(&entry)};delete(w.data.entries);w.data.entries={}}
        owners:=make([]core.Entity,len(c.boxes),context.temp_allocator)
        for box,k in c.boxes {
            entry:=Data_Source{id={502,u64(k+1)},allocator=context.allocator}
            if !testing.expect(t,source_make(&entry.source,.Volume,box.chunks*BOX_CELLS+1,1,BOX_CELLS)) {return}
            owners[k]=core.create(&w.entities)
            core.add(&w.terrains,owners[k],Terrain{source=entry.id,ground=k==c.joined?7:0})
            core.add(&w.worlds,owners[k],core.World_Transform{transform={position=[3]f32{f32(box.at.x),f32(box.at.y),f32(box.at.z)}-source_origin(&entry.source),rotation=1,scale=1}})
            append(&w.data.entries,entry)
        }
        test_world_settle(&w.w)
        asked:=Edit_Request{c.owner>=0?owners[c.owner]:core.NONE,{kind=.Add,center=c.center,radius=c.radius,amount=1,open={2,4}}}
        spread,count:=edit_spread(asked,&w.data,core.read(&w.terrains),core.read(&w.worlds))
        reached:=0
        for open,k in c.open {
            found:=-1
            for request,i in spread[:count] {if request.owner==owners[k] {found=i}}
            testing.expectf(t,(found>=0)==(open!=NONE),"%s: box %d is reached: %v",c.name,k,found>=0)
            if open==NONE || found<0 {continue}
            reached+=1
            testing.expectf(t,spread[found].brush.open==open,"%s: box %d opens %v",c.name,k,spread[found].brush.open)
            request,error,ok:=edit_resolve(spread[found],&w.data,core.read(&w.terrains),core.read(&w.worlds))
            testing.expect(t,ok && error==.None && source_edit(&w.data.entries[k].source,request.brush).error==.None)
        }
        testing.expect_value(t,count,reached)
        solid:=0
        for a,i in c.boxes {
            s:=&w.data.entries[i].source
            for z in 0..<int(s.samples.z) {for y in 0..<int(s.samples.y) {for x in 0..<int(s.samples.x) {
                p:=[3]int{x,y,z}
                closed,shares:=false,false
                for side in 0..<SIDES {
                    if !edge_on(s,side,p) {continue}
                    shares=true
                    closed||=c.open[i]==NONE || side not_in c.open[i]
                }
                if !shares {continue}
                value:=block_get(&s.field,p)
                if closed {testing.expectf(t,value>0,"%s: box %d is open at %v",c.name,i,p);continue}
                if value<0 {solid+=1}
                for b,j in c.boxes {
                    q:=p+a.at-b.at
                    if j==i || c.open[j]==NONE || !grid_inside(&w.data.entries[j].source.field,q) {continue}
                    other:=block_get(&w.data.entries[j].source.field,q)
                    // Air a cell or more from any surface holds what each box was made with; the owner's is read.
                    testing.expectf(t,min(value,other)>=0.999 || abs(value-other)<1e-5,"%s: boxes %d and %d share %v and %v at %v",c.name,i,j,value,other,p+a.at)
                }
            }}}
        }
        testing.expectf(t,(solid>0)==c.over,"%s: %d solid samples on the sides they share",c.name,solid)
    }
}

// Two Volumes of a world side by side: a brush over their side shows and
// collides in both as one ground, what one digs near it builds the piece of
// the other beside it again and no other, and read by pages each waits for
// what it reads of the other.
@(test)
volumes_of_a_world_build_and_collide_across_the_side_they_share :: proc(t:^testing.T) {
    // Every chunk; the chunks around a source on the side; far from the source, a node there; and in Play, what collides alone.
    for run,at in ([]struct {distance:f32,source:[3]f32,playing:bool}{{0,0,false},{200,{16,0,0},false},{6,{-15,0,-15},false},{200,{16,0,0},true}}) {
        root:=base.test_folder(t,fmt.tprintf("volumes-%d",at))
        types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        owners:[2]core.Entity
        for k in 0..<2 {
            source:Source;defer source_destroy(&source)
            testing.expect(t,source_make(&source,.Volume,{33,17,33},1,16))
            source.revision=1
            // A slab of ground through both, on the side they share too.
            for z in 1..<32 {for y in 0..=16 {for x in (k==0?1:0)..=(k==0?32:31) {testing.expect(t,source_set(&source,{x,y,z},y==0?1:clamp(f32(y)-8.3,-4,4)))}}}
            id:=base.Asset_Id{503,u64(k+1)}
            testing.expect_value(t,source_save(&source,fmt.tprintf("%s/%d.terrain",root,k),id,&types),asset.Error.None)
            owners[k]=core.create(&w.entities)
            place:=core.TRANSFORM_IDENTITY
            place.position.x=f32(32*k)
            core.add(&w.transforms,owners[k],place)
            core.add(&w.worlds,owners[k],core.World_Transform{transform={position=place.position,rotation=place.rotation,scale=place.scale}})
            core.add(&w.terrains,owners[k],Terrain{source=id,solid=true})
        }
        test_world_settle(&w.w)
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=1024}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        view:=core.VIEW_DEFAULT
        view.position={16,20,0}
        view.size={1440,900}
        settings:=Terrain_Settings{resident_distance=run.distance}
        w.streaming.items[0]={run.source,run.source,0}
        w.streaming.count,w.streaming.revision=1,1
        w.simulation.items[0],w.simulation.count=w.streaming.items[0],1
        tick:=core.Time{playing=run.playing}
        for _ in 0..<4 {terrain_test_update(&w,&resident,&app,tick,view,settings);tick.tick+=1000}
        if !testing.expect_value(t,len(resident.owners),2) {return}
        ground_at :: proc(t:^testing.T,w:^Terrain_Test_World,x,height:f32) {
            hit,found:=phys.raycast({&w.state},{x,7,0.4},{0,-1,0})
            if testing.expectf(t,found,"no ground at x %v",x) {testing.expectf(t,abs(hit.point.y-height)<0.2,"at x %v the ground is at %v, not %v",x,hit.point.y,height)}
        }
        for x in ([4]f32{14,15.98,16.02,18}) {ground_at(t,&w,x,0.3)}
        // Pits over the side they share: both dig, and their ground is one.
        dig(&w.terrain_requests,{kind=.Carve,center={16,0.3,0.4},radius=3,amount=1})
        for _ in 0..<3 {terrain_test_update(&w,&resident,&app,tick,view,settings);tick.tick+=1000}
        for x in ([4]f32{15,15.98,16.02,17}) {ground_at(t,&w,x,0.3-math.sqrt(9-(x-16)*(x-16)))}
        a,b:=resident_source_find(&resident,data_find(&w.data,{503,1}).id,owners[0]),resident_source_find(&resident,data_find(&w.data,{503,2}).id,owners[1])
        if !testing.expect(t,a!=nil && b!=nil) {return}
        // What the second digs in its chunk on the side.
        beside,inside:=1,0
        if run.playing {
            testing.expect_value(t,w.problems.count,0)
            continue
        }
        if at==2 {
            chunk,node:=slot_at(&a.chunks,1),slot_at(&b.chunks,b.quad.first[1])
            testing.expect(t,chunk.visible && chunk.built.join!=0 && node.visible && node.built.join!=0,"a chunk of the first beside a node of the second, and each reads the other")
            testing.expect_value(t,w.problems.count,0)
            continue
        }
        before:=[2]Chunk_Key{slot_at(&a.chunks,beside).built,slot_at(&a.chunks,inside).built}
        testing.expect(t,before[0].join!=0 && before[1].join==0,"the chunk on the side reads across it, and no other")
        dig(&w.terrain_requests,{kind=.Carve,center={27,0.3,-8},radius=1.5,amount=1},owners[1])
        for _ in 0..<3 {terrain_test_update(&w,&resident,&app,view=view,settings=settings)}
        testing.expect(t,slot_at(&a.chunks,beside).built==before[0],"past what the first reads of it, the chunk beside stays")
        dig(&w.terrain_requests,{kind=.Carve,center={18.5,0.3,-8},radius=1.5,amount=1},owners[1])
        for _ in 0..<3 {terrain_test_update(&w,&resident,&app,view=view,settings=settings)}
        testing.expect(t,slot_at(&a.chunks,beside).built!=before[0] && slot_at(&a.chunks,beside).built==slot_at(&a.chunks,beside).wanted,"the chunk beside builds again")
        testing.expect_value(t,slot_at(&a.chunks,inside).built,before[1])
        testing.expect_value(t,w.problems.count,0)
    }
}

// Owners of sources that only have a shape, at some places: what owners_sides reads.
@(private="file")
sides_world :: proc(t:^testing.T,w:^Terrain_Test_World,resident:^Terrain_Resident,places:[]mm.Transform,sources:[]Source) {
    for place,k in places {
        entry:=Data_Source{id={503,u64(k+1)},allocator=context.allocator}
        entry.source.info=sources[k].info
        entry.source.field.size={int(entry.source.samples.x),entry.source.kind==.Volume?int(entry.source.samples.y):1,int(entry.source.samples.z)}
        e:=core.create(&w.entities)
        append(&w.data.entries,entry)
        append(&resident.owners,Resident_Owner{entity=e,source=entry.id})
        core.add(&w.terrains,e,Terrain{source=entry.id})
        core.add(&w.worlds,e,core.World_Transform{transform=place})
    }
    test_world_settle(&w.w)
}

// The sides of every owner by looking at every pair in order: what owners_sides finds.
@(private="file")
sides_by_pairs :: proc(w:^Terrain_Test_World,resident:^Terrain_Resident,out:[][]Owner_Side) {
    place :: proc(w:^Terrain_Test_World,e:core.Entity) -> mm.Transform {world,_:=core.get(core.read(&w.worlds),e);return world.transform}
    for a,i in resident.owners {
        found:=make([dynamic]Owner_Side,context.temp_allocator)
        taken:Side_Set
        for b,j in resident.owners {
            if i==j {continue}
            sa:=&data_find(&w.data,a.source).source
            side,d,dy,meets:=side_of(sa,place(w,a.entity),&data_find(&w.data,b.source).source,place(w,b.entity))
            if !meets && side!=SIDES || meets && side in taken && sa.kind==.Heightfield {continue}
            if meets {taken+={side}}
            append(&found,Owner_Side{side=u8(side),owner=j,source=b.source,offset=d,dy=dy,owns=u64(b.entity)<u64(a.entity),shift=sa.kind==.Heightfield?d[side<2?2:0]/int(sa.chunk_cells):0})
        }
        context.user_ptr=resident
        slice.sort_by(found[:],proc(a,b:Owner_Side) -> bool {
            owners:=(^Terrain_Resident)(context.user_ptr).owners[:]
            x,y:=[5]int{int(a.side),a.offset.x,a.offset.y,a.offset.z,int(owners[a.owner].entity)},[5]int{int(b.side),b.offset.x,b.offset.y,b.offset.z,int(owners[b.owner].entity)}
            for v,k in x {if v!=y[k] {return v<y[k]}}
            return false
        })
        out[i]=found[:]
    }
}

// The terrains beside each other are those every pair looked at in order
// gives, however they stand; they are found again as one moves or goes, and
// stay, without an allocation, while none does.
@(test)
terrains_beside_each_other_are_those_of_every_pair :: proc(t:^testing.T) {
    COUNT :: 90
    state:=u64(0x5eed)
    next :: proc(state:^u64,n:int) -> int {state^=state^*6364136223846793005+1442695040888963407;return int(state^>>33)%n}
    for round in 0..<8 {
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer {delete(w.data.entries);w.data.entries={}}
        resident:Terrain_Resident;defer resident_pieces_free(&resident)
        places:[COUNT]mm.Transform
        sources:=make([]Source,COUNT);defer delete(sources)
        for k in 0..<COUNT {
            volume:=round%2==0 || next(&state,6)==0
            chunks:=[3]int{1+next(&state,2),1+next(&state,2),1+next(&state,2)}
            sources[k]=box_info(chunks,next(&state,12)==0?2:1,BOX_CELLS)
            at:=[3]int{next(&state,7),volume?next(&state,2):next(&state,900),next(&state,7)}*BOX_CELLS
            if !volume {sources[k].kind,sources[k].samples.y=.Heightfield,1}
            turn:=quaternion128(1)
            switch next(&state,14) {
            case 0: turn=quaternion(w=0.7071068,x=0,y=0.7071068,z=0)
            case 1: turn=quaternion(w=0.9999955,x=0.003,y=0,z=0) // the same turn to side_of, but it leans
            case 2: turn=quaternion(w=0.9659258,x=0.258819,y=0,z=0)
            }
            places[k]={position=[3]f32{f32(at.x),f32(at.y),f32(at.z)}-source_origin(&sources[k])*{1,volume?1:0,1},rotation=turn,scale=next(&state,14)==0?2:1}
        }
        sides_world(t,&w,&resident,places[:],sources)
        expected:[COUNT][]Owner_Side
        found:=0
        for step in 0..<4 {
            switch step {
            case 1:
                other,_:=core.get(core.read(&w.worlds),resident.owners[4].entity)
                core.edit(&w.worlds,resident.owners[3].entity).transform=other.transform
            case 2: core.edit(&w.worlds,resident.owners[7].entity).transform.position.x+=0.4
            case 3: resident_owner_free(&resident.owners[5]);unordered_remove(&resident.owners,5)
            }
            count:=len(resident.owners)
            owners_sides(&resident,&w.data,core.read(&w.terrains),core.read(&w.worlds),nil,nil)
            sides_by_pairs(&w,&resident,expected[:count])
            for &owner,i in resident.owners {
                for side in owner.sides {found+=int(side.side<SIDES)}
                testing.expectf(t,slice.equal(owner.sides[:],expected[i]),"round %d, step %d, owner %d: %v and not %v",round,step,i,owner.sides,expected[i])
            }
            // Nothing changed: what was found stays, whatever it is asked with.
            tracked:mem.Tracking_Allocator;mem.tracking_allocator_init(&tracked,context.allocator);defer mem.tracking_allocator_destroy(&tracked)
            context.allocator=mem.tracking_allocator(&tracked)
            marked:^Owner_Side
            for &owner in resident.owners {if len(owner.sides)>0 {marked=&owner.sides[0];break}}
            if !testing.expect(t,marked!=nil) {return}
            marked.shift+=1000
            owners_sides(&resident,&w.data,core.read(&w.terrains),core.read(&w.worlds),nil,nil)
            testing.expect(t,marked.shift>=500 && tracked.total_allocation_count==0,"it does not look again")
            marked.shift-=1000
        }
        testing.expectf(t,found>40,"round %d: %d sides",round,found)
    }
}

// Volumes that touch by a part of a chunk, or more of them than a piece reads, say so.
@(test)
volumes_that_touch_and_cannot_meet_are_reported :: proc(t:^testing.T) {
    row:[PIECE_READS_MAX+2]Box
    row[0]={{0,0,0},{1,1,PIECE_READS_MAX+1}}
    for &box,k in row[1:] {box={{BOX_CELLS,0,k*BOX_CELLS},{1,1,1}}}
    for c in ([]struct {name:string,boxes:[]Box,meet:int,problem:string}{
        {"side by side",{{{0,0,0},{2,2,2}},{{16,0,0},{2,2,2}}},1,""},
        {"along an edge",{{{0,0,0},{2,2,2}},{{16,16,0},{2,2,2}}},0,""},
        {"shifted by a part of a chunk",{{{0,0,0},{2,2,2}},{{16,4,0},{2,2,2}}},0,"terrain.side_shifted"},
        {"more than a piece reads",row[:],PIECE_READS_MAX+1,"terrain.beside"},
    }) {
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer {delete(w.data.entries);w.data.entries={}}
        resident:Terrain_Resident;defer resident_pieces_free(&resident)
        places:=make([]mm.Transform,len(c.boxes),context.temp_allocator)
        sources:=make([]Source,len(c.boxes),context.temp_allocator)
        for box,k in c.boxes {
            sources[k]=box_info(box.chunks,1,BOX_CELLS)
            places[k]={position=[3]f32{f32(box.at.x),f32(box.at.y),f32(box.at.z)}-source_origin(&sources[k]),rotation=1,scale=1}
        }
        sides_world(t,&w,&resident,places,sources)
        owners_sides(&resident,&w.data,core.read(&w.terrains),core.read(&w.worlds),nil,&w.problems)
        meet:=0
        for side in resident.owners[0].sides {meet+=int(side.side<SIDES)}
        testing.expectf(t,meet==c.meet,"%s: %d meet it, not %d",c.name,meet,c.meet)
        if c.problem=="" {testing.expectf(t,w.problems.count==0,"%s: %d problems",c.name,w.problems.count)
        } else {testing.expectf(t,core.problem_find(&w.problems,resident.owners[0].entity,c.problem)!=nil,"%s: not reported",c.name)}
    }
}

// What a piece of the first of two terrains is built as, across the side it
// shares with the other: what shows of a Volume, or past the count of its
// pieces, what the tile that far past them collides with.
@(private="file")
beside_digest :: proc(t:^testing.T,data:^Terrain_Data,resident:^Terrain_Resident,q:^Quad,i:int,mesh:^Chunk_Mesh) -> (h:u64) {
    s:=&data.entries[0].source
    edges:[PIECE_EDGES_MAX]Edge_Read
    join:=piece_join(resident,data,&resident.owners[0],q,i<quad_total(q)?i:i-quad_total(q)+q.first[ground_depth(s,q)],&edges)
    if s.kind==.Heightfield {
        testing.expect(t,chunk_ground_build(s,chunk_coord(s,i),mesh,join))
        return base.hash64(mesh.holes[:],base.hash64(mesh.disabled_borders[:],base.hash64(slice.to_bytes(mesh.heights[:]),1)))
    }
    if i>=quad_total(q) {
        solid:phys.Collider_Volume;defer phys.collider_volume_free(&solid)
        testing.expect(t,volume_ground_build(s,q,i-quad_total(q)+q.first[ground_depth(s,q)],&mesh.samples,join,&solid))
        return base.hash64(slice.to_bytes(solid.blocks),base.hash64(slice.to_bytes(solid.directory),1))
    }
    testing.expect(t,i<q.first[1]?chunk_build(s,chunk_coord(s,i),mesh,{},join):node_build(s,q,i,{},nil,mesh,join))
    h=base.hash64(slice.to_bytes(mesh.geometry.positions[:]),1)
    h=base.hash64(slice.to_bytes(mesh.geometry.normals[:]),h)
    return base.hash64(slice.to_bytes(mesh.geometry.uvs[:]),base.hash64(slice.to_bytes(mesh.uv1s[:]),h))
}

// An edit of a terrain builds again every piece of the one beside it that it
// changes, and none for what it digs away from the side they share but nodes,
// whose coarse grid reaches farther; an edit within what one chunk faces, only
// the pieces that face it.
@(test)
an_edit_builds_again_only_what_reads_it_across_a_side :: proc(t:^testing.T) {
    Case :: struct {name:string,kind:Source_Kind,boxes:[]Box,side:int} // it edits the second, on a side of the first
    for c in ([]Case{
        {"along x",.Volume,{{{0,0,0},{2,2,2}},{{16,0,0},{2,2,2}}},1},
        {"below y",.Volume,{{{0,0,0},{2,2,2}},{{0,-16,0},{2,2,2}}},4},
        {"shifted by a chunk along z",.Volume,{{{0,0,0},{2,3,2}},{{-8,8,16},{3,2,1}}},3},
        {"one of two along x",.Volume,{{{0,0,0},{2,2,4}},{{16,0,0},{2,2,2}},{{16,0,16},{2,2,2}}},1},
        {"the other of them",.Volume,{{{0,0,0},{2,2,4}},{{16,0,16},{2,2,2}},{{16,0,0},{2,2,2}}},1},
        {"a ground along x",.Heightfield,{{{0,0,0},{2,1,3}},{{16,0,8},{2,1,3}}},1},
    }) {
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer {for &entry in w.data.entries {data_entry_free(&entry)};delete(w.data.entries);w.data.entries={}}
        resident:Terrain_Resident;defer resident_pieces_free(&resident)
        for box,k in c.boxes {
            entry:=Data_Source{id={504,u64(k+1)},change=1}
            s:=&entry.source
            samples:=box.chunks*BOX_CELLS+1
            if c.kind==.Heightfield {samples.y=1}
            if !testing.expect(t,source_make(s,c.kind,samples,1,BOX_CELLS)) {return}
            s.layer_count,s.layers[1]=2,LAYER_DEFAULT
            for z in 0..<samples.z {for y in 0..<samples.y {for x in 0..<samples.x {
                p:=[3]int{x,y,z}+box.at
                source_set(s,{x,y,z},c.kind==.Volume?cave_field(p):slope_height(p.x,p.z))
            }}}
            if !testing.expect(t,data_chunks_allocate(&entry,context.allocator)) {return}
            e:=core.create(&w.entities)
            append(&w.data.entries,entry)
            append(&resident.owners,Resident_Owner{entity=e,source=entry.id})
            core.add(&w.terrains,e,Terrain{source=entry.id})
            place:=[3]f32{f32(box.at.x),f32(box.at.y),f32(box.at.z)}
            core.add(&w.worlds,e,core.World_Transform{transform={position=place-source_origin(s),rotation=1,scale=1}})
        }
        test_world_settle(&w.w)
        owners_sides(&resident,&w.data,core.read(&w.terrains),core.read(&w.worlds),nil,nil)
        meets:=0
        for &side in resident.owners[0].sides {
            // The others own the side, so what they write there is read too.
            if int(side.side)==c.side {side.owns=true;meets+=int(side.owner==1)}
        }
        owner_side(&resident.owners[1],c.side~1).owns=false
        if !testing.expectf(t,meets==1,"%s: they meet",c.name) {return}
        mesh:Chunk_Mesh;chunk_mesh_init(&mesh);defer chunk_mesh_destroy(&mesh)
        s,entry:=&w.data.entries[0].source,&w.data.entries[1]
        o:=&entry.source
        q:=quad_of(s)
        depth:=ground_depth(s,&q)
        pieces:=c.kind==.Volume?quad_total(&q)+q.first[depth+1]-q.first[depth]:q.first[1]
        node :: proc(q:^Quad,i:int) -> bool {return i>=q.first[1] && i<quad_total(q)}
        key_of :: proc(data:^Terrain_Data,resident:^Terrain_Resident,q:^Quad,i:int) -> u64 {
            s:=&data.entries[0].source
            low,high:=quad_region3(s,q,i<quad_total(q)?i:i-quad_total(q)+q.first[ground_depth(s,q)])
            return edge_key(resident,data,&resident.owners[0],s,low,high,!node(q,i),node(q,i)?quad_depth(q,i):0)
        }
        before:=make([]struct {key,digest:u64},pieces,context.allocator);defer delete(before)
        for &b,i in before {b={key_of(&w.data,&resident,&q,i),beside_digest(t,&w.data,&resident,&q,i,&mesh)}}
        axis:=side_axis(c.side)
        state:=u64(77)
        changed,kept,stale,inside,again:=0,0,0,0,0
        for edit in 0..<60 {
            // One sample, near the side more often than not: its value, what is painted there, or its hole.
            state=state*6364136223846793005+1442695040888963407
            p:[3]int
            for a in 0..<3 {p[a]=int(state>>uint(20+8*a))%int(o.samples[a])}
            deep:=int(state>>56)%5
            p[axis]=c.side&1==1?deep:int(o.samples[axis])-1-deep
            change:=Change{changed=true,low=p,high=p}
            switch edit%3 {
            case 0,1: source_set(o,p,c.kind==.Volume?(grid_value(&o.field,p)<0?1.5:-1.5):grid_value(&o.field,p)+1)
            case 2:
                if c.kind==.Volume {
                    testing.expect(t,grid_put(&o.weights,p,weights_pack({1,0,0},{WEIGHT_FULL,0,0}),o.allocator))
                } else {
                    change=source_edit(o,{kind=.Hole,center=source_origin(o)+[3]f32{f32(p.x)+0.5,0,f32(p.z)+0.5},radius=0.6})
                    if !change.changed {continue}
                }
            }
            testing.expect(t,source_coarse_update(o,change.low,change.high))
            data_mark(entry,change)
            for &b,i in before {
                now:=key_of(&w.data,&resident,&q,i)
                digest:=beside_digest(t,&w.data,&resident,&q,i,&mesh)
                if digest!=b.digest {changed+=1;if now==b.key {stale+=1}}
                if !node(&q,i) {
                    if deep>SIDE_HALO {inside+=int(now!=b.key)}
                    again+=int(now!=b.key)
                    kept+=int(now==b.key)
                }
                b={now,digest}
            }
            free_all(context.temp_allocator)
        }
        testing.expectf(t,stale==0,"%s: %d pieces changed under the key they had",c.name,stale)
        testing.expectf(t,inside==0,"%s: %d pieces of edits past what the other reads",c.name,inside)
        testing.expectf(t,changed>5 && kept>4*again,"%s: %d changed, %d again, %d kept",c.name,changed,again,kept)
        // In the middle of what a chunk faces: that chunk, and the nodes over it.
        middle:[3]int
        for a in 0..<3 {middle[a]=min(BOX_CELLS/2+max(-c.boxes[1].at[a],0),int(o.samples[a])-1)}
        middle[axis]=c.side&1==1?1:int(o.samples[axis])-2
        data_mark(entry,{changed=true,low=middle,high=middle})
        facing:=0
        for b,i in before {
            if node(&q,i) || key_of(&w.data,&resident,&q,i)==b.key {continue}
            facing+=1
            low,high:=quad_region3(s,&q,i<quad_total(&q)?i:i-quad_total(&q)+q.first[depth])
            for a in 0..<3 {
                at:=middle[a]+c.boxes[1].at[a]
                testing.expectf(t,a==axis || c.kind==.Heightfield && a==1 || low[a]<=at && at<=high[a],"%s: piece %d does not face it",c.name,i)
            }
        }
        testing.expectf(t,facing==(c.kind==.Volume?2:1),"%s: %d pieces face it",c.name,facing)
    }
}

// A tile of a Volume holds, within its sides and a sample past them, the samples of its source, those of
// the Volume beside it where that one goes on, and air where both end: so two tiles, of one Volume or of
// two, collide as one surface across the side they share.
@(test)
a_tile_holds_the_samples_of_what_is_beside_it :: proc(t:^testing.T) {
    SIZE :: [3]int{97,41,57}
    boxes:=[2]Source{};defer {for &s in boxes {source_destroy(&s)}}
    for &s,k in boxes {
        if !testing.expect(t,source_make(&s,.Volume,SIZE,1,BOX_CELLS)) {return}
        for z in 0..<SIZE.z {for y in 0..<SIZE.y {for x in 0..<SIZE.x {
            source_set(&s,{x,y,z},clamp(cave_field({x+k*(SIZE.x-1),y,z}),-4,4))
        }}}
    }
    s:=&boxes[0]
    join:=Chunk_Join{edges={{s=&boxes[1],side=1,offset={SIZE.x-1,0,0},size=SIZE,owns=true}},open={1}}
    q:=quad_of(s)
    depth:=ground_depth(s,&q)
    testing.expect(t,BOX_CELLS<<uint(depth)==VOLUME_TILE_CELLS)
    samples:=make([dynamic]f32,context.temp_allocator)
    looked,past,tiles:=0,0,0
    for i in q.first[depth]..<q.first[depth+1] {
        g:phys.Collider_Volume;defer phys.collider_volume_free(&g)
        if !testing.expect(t,volume_ground_build(s,&q,i,&samples,join,&g)) || len(g.blocks)==0 {continue}
        tiles+=1
        low,high:=quad_region3(s,&q,i)
        testing.expect_value(t,g.cells,high-low)
        for at,place in g.directory {
            if at<0 {continue}
            from:=low-1+[3]int{place%g.counts.x,place/g.counts.x%g.counts.y,place/(g.counts.x*g.counts.y)}*16
            for value,k in g.blocks[at].values {
                p:=from+{k%16,k/16%16,k/256}
                if p.x>high.x+1 || p.y>high.y+1 || p.z>high.z+1 {continue}
                expected:=f32(1)
                if p.x>=SIZE.x && (p.y<=0 || p.z<=0 || p.y>=SIZE.y-1 || p.z>=SIZE.z-1) {continue}
                ends:=p.x<=0 || p.y<=0 || p.z<=0 || p.y>=SIZE.y-1 || p.z>=SIZE.z-1
                if !ends {
                    expected=p.x<SIZE.x-1?grid_value(&s.field,p):grid_value(&boxes[1].field,p-{SIZE.x-1,0,0})
                    past+=int(p.x>=SIZE.x-1)
                }
                looked+=1
                if !testing.expectf(t,ends?value>=0:abs(f32(value)/8191.75-expected)<2e-3,"tile %d, sample %v: %v, not %v",i,p,f32(value)/8191.75,expected) {return}
            }
        }
    }
    testing.expectf(t,tiles>=2 && looked>50000 && past>500,"%d tiles, %d samples, %d past the side",tiles,looked,past)
}
