package terrain

import "core:fmt"
import "core:math"
import "core:math/linalg"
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
    into_a:=Chunk_Join{edges={1={s=&b,offset={n,0,0}}}}
    into_b:=Chunk_Join{edges={0={s=&a,offset={-n,0,0},owns=true}}}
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
    testing.expect(t,ma.maps.normal[16]==normal_bytes(heightfield_normal(&a,n,0,1,&into_a.edges)))
    alone:=heightfield_normal(&a,n,8,1)
    across:=heightfield_normal(&a,n,8,1,&into_a.edges)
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
    testing.expect(t,oa.sides[1].owner>=0 && ob.sides[0].owner>=0,"each finds the other beside it")
    testing.expect(t,!oa.sides[1].owns && ob.sides[0].owns,"the edge is of the terrain of the lower Id")
    // The segments of the shared line, from each side.
    sa,sb:=resident_source_find(&resident,oa.source,oa.entity),resident_source_find(&resident,ob.source,ob.entity)
    ba,bb:=resident_border(&resident,sa),resident_border(&resident,sb)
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
        side:int,           // -1: they do not meet
        turn:quaternion128, // of the second alone; 0: none
        scale:f32,          // of the second alone, 0: that of the first
        cell:f32,           // of the second, 0: that of the first
        cells:int,          // of a chunk of the second, 0: those of the first
    }
    for c in ([]Case{
        {"-X",{-16,0,0},{2,2,4},0,0,0,0,0},{"+X",{24,0,0},{2,2,4},1,0,0,0,0},
        {"-Z",{0,0,-8},{3,2,1},2,0,0,0,0},{"+Z",{0,0,32},{3,2,1},3,0,0,0,0},
        {"-Y",{0,-24,0},{3,3,4},4,0,0,0,0},{"+Y",{0,16,0},{3,3,4},5,0,0,0,0},
        {"shifted by whole chunks along both ways of a side",{24,-8,16},{1,2,4},1,0,0,0,0},
        {"a hair off a sample",{24.0004,0,0},{2,2,4},1,0,0,0,0},
        {"apart",{25,0,0},{2,2,4},-1,0,0,0,0},
        {"one in the other",{23,0,0},{2,2,4},-1,0,0,0,0},
        {"an edge alone",{24,16,0},{2,2,4},-1,0,0,0,0},
        {"a corner alone",{24,16,32},{2,2,4},-1,0,0,0,0},
        {"shifted by a part of a chunk",{24,4,0},{2,2,4},-1,0,0,0,0},
        {"past the end of the side",{24,16,8},{2,2,4},-1,0,0,0,0},
        {"off the lattice",{24,0,0.3},{2,2,4},-1,0,0,0,0},
        {"off the lattice up",{24,0.3,0},{2,2,4},-1,0,0,0,0},
        {"turned",{24,0,0},{2,2,4},-1,turned,0,0,0},
        {"of another scale",{24,0,0},{2,2,4},-1,0,1.5,0,0},
        {"of another cell",{24,0,0},{2,2,4},-1,0,0,0.25,0},
        {"of other chunks",{24,0,0},{2,2,4},-1,0,0,0,16},
    }) {
        // Turned and scaled as one, which keeps them side by side.
        place:=mm.Transform{position={40,-7,12},rotation=turned,scale=2}
        a,b:=box_info({3,2,4},0.5,BOX_CELLS),box_info(c.chunks,c.cell>0?c.cell:0.5,c.cells>0?c.cells:BOX_CELLS)
        beside:=place
        beside.position=mm.transform_point(place,source_origin(&a)+c.at*a.cell-source_origin(&b))
        if c.turn!=0 {beside.rotation=place.rotation*c.turn}
        if c.scale>0 {beside.scale=c.scale}
        side,offset,_,meets:=side_of(&a,place,&b,beside)
        if !testing.expectf(t,meets==(c.side>=0),"%s: meets %v",c.name,meets) || !meets {continue}
        testing.expectf(t,side==c.side && offset=={int(math.round(c.at.x)),int(math.round(c.at.y)),int(math.round(c.at.z))},"%s: side %d at %v",c.name,side,offset)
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

// Rock with caves that reach everywhere, by its place in the world.
@(private="file")
cave_field :: proc(p:[3]int) -> f32 {
    x,y,z:=f32(p.x)*0.61+0.3,f32(p.y)*0.57+0.2,f32(p.z)*0.53+0.7
    return clamp(3*(math.sin(x)*math.cos(y)+math.sin(y)*math.cos(z)+math.sin(z)*math.cos(x))+0.4,-4,4)
}

// Whether a place on a side of a box is within a cell of its end along the side.
@(private="file")
box_ends :: proc(box:Box,place:[3]f32) -> bool {
    ends:=0
    for axis in 0..<3 {if d:=place[axis]-f32(box.at[axis]);d<=1 || d>=f32(box.chunks[axis]*BOX_CELLS-1) {ends+=1}}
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
    Case :: struct {name:string,boxes:[]Box,sides:int} // sides: how many go on, over all of them
    for c in ([]Case{
        {"along x",{{{0,0,0},{2,2,2}},{{16,0,0},{2,2,2}}},2},
        {"along y",{{{0,0,0},{2,2,2}},{{0,16,0},{2,2,2}}},2},
        {"along z",{{{0,0,0},{2,2,2}},{{0,0,16},{2,2,2}}},2},
        {"one chunk thick",{{{0,0,0},{1,2,2}},{{8,0,0},{1,2,2}},{{16,0,0},{1,2,2}}},4},
        {"shifted by a chunk",{{{0,0,0},{2,2,2}},{{16,8,-8},{2,2,2}}},2},
        {"a low one beside a tall one",{{{0,0,0},{2,3,2}},{{16,8,0},{1,1,1}}},2},
        {"four around an edge",{{{0,0,0},{1,2,1}},{{8,0,0},{2,2,1}},{{0,0,8},{1,2,2}},{{8,0,8},{2,2,2}}},8},
        {"three around an edge",{{{0,0,0},{2,2,2}},{{16,0,0},{2,2,2}},{{0,16,0},{2,2,2}}},4},
        {"eight around a corner",{{{0,0,0},{1,1,1}},{{8,0,0},{1,1,1}},{{0,8,0},{1,1,1}},{{8,8,0},{1,1,1}},{{0,0,8},{1,1,1}},{{8,0,8},{1,1,1}},{{0,8,8},{1,1,1}},{{8,8,8},{1,1,1}}},24},
        // One side goes on in one other: the lowest. The one above it stays closed.
        {"two against one side",{{{0,0,0},{1,2,1}},{{8,8,0},{1,1,1}},{{8,0,0},{1,1,1}}},4},
    }) {
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer {for &entry in w.data.entries {data_entry_free(&entry)};delete(w.data.entries);w.data.entries={}}
        resident:Terrain_Resident
        defer delete(resident.owners)
        for box,k in c.boxes {
            entry:=Data_Source{id={501,u64(k+1)},allocator=context.allocator}
            s:=&entry.source
            if !testing.expect(t,source_make(s,.Volume,box.chunks*BOX_CELLS+1,1,BOX_CELLS)) {return}
            for z in 0..<int(s.samples.z) {for y in 0..<int(s.samples.y) {for x in 0..<int(s.samples.x) {
                p:=[3]int{x,y,z}
                value:=cave_field(p+box.at)
                // What a side holds that another owns is not read.
                if len(c.boxes)==2 && k==1 {for side in 0..<SIDES {if edge_on(s,side,p) {value=clamp(value*0.3-0.5,-4,4)}}}
                testing.expect(t,source_set(s,p,value))
            }}}
            e:=core.create(&w.entities)
            append(&w.data.entries,entry)
            append(&resident.owners,Resident_Owner{entity=e,source=entry.id})
            core.add(&w.terrains,e,Terrain{source=entry.id})
            core.add(&w.worlds,e,core.World_Transform{transform={position=[3]f32{f32(box.at.x),f32(box.at.y),f32(box.at.z)}-source_origin(s),rotation=1,scale=1}})
        }
        test_world_settle(&w.w)
        owners_sides(&resident,&w.data,core.read(&w.terrains),core.read(&w.worlds),nil)
        shared:=0
        for owner in resident.owners {for side in owner.sides {if side.owner>=0 {shared+=1}}}
        testing.expectf(t,shared==c.sides,"%s: %d sides go on, not %d",c.name,shared,c.sides)
        // As chunks, as nodes, and every other box as nodes.
        for shown in 0..<3 {
            whole,welded:geom.Mesh_Buffer
            geom.mesh_buffer_init(&whole);defer geom.mesh_buffer_destroy(&whole)
            geom.mesh_buffer_init(&welded);defer geom.mesh_buffer_destroy(&welded)
            Seen :: struct {box:int,place,normal:[3]f32}
            seams:=make([dynamic]Seen,context.temp_allocator)
            met,smooth:=0,0
            mesh:Chunk_Mesh;chunk_mesh_init(&mesh);defer chunk_mesh_destroy(&mesh)
            for &owner,k in resident.owners {
                s:=&w.data.entries[k].source
                q:=quad_of(s)
                join:=Chunk_Join{edges=owner_edges(&resident,&w.data,&owner)}
                nodes:=shown==1 || shown==2 && k%2==1
                from,to:=nodes?q.first[q.depth]:0,nodes?quad_total(&q):q.first[1]
                for i in from..<to {
                    built:=nodes?node_build(s,&q,i,{},nil,&mesh,join):chunk_build(s,chunk_coord(s,i),&mesh,{},join)
                    if !testing.expectf(t,built && len(mesh.locked)==len(mesh.geometry.positions),"%s: box %d, piece %d",c.name,k,i) {return}
                    first:=u32(len(whole.positions))
                    at:=[3]f32{f32(c.boxes[k].at.x),f32(c.boxes[k].at.y),f32(c.boxes[k].at.z)}-source_origin(s)+mesh.origin
                    for p,v in mesh.geometry.positions {
                        place,normal:=p+at,mesh.geometry.normals[v]
                        append(&whole.positions,place)
                        for side,which in owner.sides {
                            axis:=side_axis(which)
                            if side.owner<0 || place[axis]!=f32(c.boxes[k].at[axis]+(which&1==0?0:c.boxes[k].chunks[axis]*BOX_CELLS)) {continue}
                            testing.expectf(t,mesh.locked[v],"%s: the vertex at %v of a side is locked",c.name,place)
                            for seen in seams {
                                if seen.box==k || linalg.length(seen.place-place)>SAME {continue}
                                met+=1
                                // Within a cell of an end of the two, the normals are those of what closes each.
                                if box_ends(c.boxes[k],place) || box_ends(c.boxes[seen.box],place) {continue}
                                smooth+=1
                                testing.expectf(t,linalg.length(seen.normal-normal)<1e-4,"%s: one normal at %v: %v and %v",c.name,place,seen.normal,normal)
                            }
                            append(&seams,Seen{k,place,normal})
                        }
                    }
                    for index in mesh.geometry.indices {append(&whole.indices,first+index)}
                }
            }
            testing.expectf(t,met>20 && smooth>5,"%s: %d vertices meet, %d with one normal",c.name,met,smooth)
            if !testing.expect(t,geom.mesh_weld(geom.mesh_buffer_view(&whole),SAME,&welded)) {return}
            testing.expectf(t,geom.mesh_is_closed(welded.positions[:],welded.indices[:]),"%s, shown as %d: the surface of all the Volumes closes",c.name,shown)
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
        // What the second digs in its chunk on the side, past the reach of the first.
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
        testing.expect(t,slot_at(&a.chunks,beside).built!=before[0] && slot_at(&a.chunks,beside).built==slot_at(&a.chunks,beside).wanted,"the chunk beside builds again")
        testing.expect_value(t,slot_at(&a.chunks,inside).built,before[1])
        testing.expect_value(t,w.problems.count,0)
    }
}
