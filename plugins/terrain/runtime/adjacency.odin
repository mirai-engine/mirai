package terrain

import "core:math"
import "core:math/linalg"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:std/spatial"

// Terrains side by side meet by themselves: two Heightfields, or two Volumes,
// of the same cell and cells per chunk, placed with the same turn and scale,
// whose samples fall on one lattice and whose sides touch, a whole number of
// chunks along each other, share that side. One of a Volume goes on in as many
// others as touch it; one of a Heightfield, in one. Its samples are those of the
// terrain of the lowest Id; the normals, the rules of the layers and the edges
// of the colliders read across it; and a brush over it writes both. Nothing
// names the neighbor: where the terrains stand says it.
//
// The levels of the borders along a side of a Heightfield are chosen over
// both, and so are those of the chunks of a Volume (volume_beside); its nodes
// build a side they share at COARSE_LEVEL, from the coarse grid of the one that
// owns it, so whatever shows on each side has the same vertices there.
//
// The outermost samples of a Volume close it: they are air, and its edits
// leave them so (volume_writes). On a side another Volume goes on from, edits
// write them too (Brush.open), and a build closes only where the Volumes about a
// sample leave a cell without one (edges_cover). A Volume that joins a Heightfield (Terrain.ground)
// ends on that ground, and meets no other.

// The sides of a terrain, by index: -X, +X, -Z, +Z, and of a Volume -Y, +Y.
SIDES :: 6
Side_Set :: bit_set[0..<SIDES;u8]

@(private)
side_axis :: #force_inline proc "contextless" (side:int) -> int {
    switch side>>1 {
    case 0: return 0
    case 1: return 2
    }
    return 1
}

// The side of a terrain at the low or the high end of an axis.
@(private)
axis_side :: #force_inline proc "contextless" (axis:int,high:bool) -> int {
    return 2*(axis==0?0:3-axis)+int(high)
}

// A terrain beside another, as found in the last evaluation of
// levels: sample p of this terrain's source is sample p-offset of the other's.
Owner_Side :: struct {
    side:u8,              // of this terrain the other lies past; SIDES: a Volume that touches it at an edge or a corner alone
    owner:int,            // in Terrain_Resident.owners
    source:base.Asset_Id,
    offset:[3]int,        // y of a Heightfield: 0
    shift:int,            // of a Heightfield: chunk c along the side is chunk c-shift of the other
    dy:f32,               // of a Heightfield: what a height of the other adds to be one of this terrain
    owns:bool,            // the other has the lower Id: the samples of the side are its
}

// What a piece reads at once: the terrains beside it, of which PIECE_READS_MAX
// past its sides and the rest at its edges and corners.
PIECE_EDGES_MAX :: 32
PIECE_READS_MAX :: 12

// What a build reads of a terrain beside it, as Owner_Side.
Edge_Read :: struct {
    s:^Source, // nil at an edge or a corner: that one only covers what is there
    side:u8,
    offset:[3]int,
    size:[3]int, // samples of the other
    dy:f32,
    owns:bool,
    id:base.Asset_Id, // of s
}

// What the sides of an owner are found from: while no owner has another they
// stay as they are. Zero: it meets no terrain.
Owner_Place :: struct {
    source:base.Asset_Id,
    id:u64, // owner_id
    kind:Source_Kind,
    samples:[3]u32,
    chunk_cells:u32,
    cell:f32,
    transform:mm.Transform,
}

// The source of an owner in the data, looked for where it was last.
@(private)
owner_entry :: proc(data:^Terrain_Data,owner:^Resident_Owner) -> ^Data_Source {
    if int(owner.entry_at)<len(data.entries) && data.entries[owner.entry_at].id==owner.source {return &data.entries[owner.entry_at]}
    for &entry,i in data.entries {if entry.id==owner.source {owner.entry_at=u32(i);return &entry}}
    return nil
}

// What an owner shows of its source, looked for where it was last.
@(private)
owner_source :: proc(resident:^Terrain_Resident,owner:^Resident_Owner) -> ^Resident_Source {
    if int(owner.source_at)<len(resident.sources) {
        if source:=&resident.sources[owner.source_at];source.id==owner.source && source.owner==owner.entity {return source}
    }
    for &source,i in resident.sources {if source.id==owner.source && source.owner==owner.entity {owner.source_at=u32(i);return &source}}
    return nil
}

// Finds the terrains beside each owner, when one of them changed, by side and
// then by where they start, whatever the order of the owners: what collides is
// built from them. A side of a Heightfield takes the first terrain that meets
// it whole. Each owner looks only at those its box reaches.
@(private)
owners_sides :: proc(resident:^Terrain_Resident,data:^Terrain_Data,terrains:^core.Table(Terrain,$A),worlds:^core.Table(core.World_Transform,.Read),ids:^core.Table(core.Id,.Read),problems:^core.Problems) {
    changed:=resident.placed!=len(resident.owners)
    for &owner in resident.owners {
        place:Owner_Place
        entry:=owner_entry(data,&owner)
        world,placed:=core.get(worlds,owner.entity)
        if entry!=nil && placed && !owner.far && side_shared(terrains,owner.entity,&entry.source) {
            s:=&entry.source
            place={owner.source,owner_id(ids,owner.entity),s.kind,s.samples,s.chunk_cells,s.cell,world.transform}
        }
        if place!=owner.place {owner.place,changed=place,true}
    }
    if !changed {return}
    resident.placed=len(resident.owners)
    tree:=&resident.around
    if tree.nodes==nil {spatial.dynamic_tree_init(tree,{proxy_capacity=max(cap(resident.owners),1),allocator=resident.assets!=nil?resident.assets.allocator:context.allocator})}
    indexed:=tree.nodes!=nil && spatial.dynamic_tree_reserve(tree,max(len(resident.owners),1))
    spatial.dynamic_tree_clear(tree)
    for &owner,i in resident.owners {
        clear(&owner.sides)
        if !indexed || owner.place=={} {continue}
        if box:=owner_box(&data.entries[owner.entry_at].source,owner.place.transform);spatial.aabb_valid(box) {spatial.dynamic_tree_insert(tree,box,u64(i))}
    }
    for &a,i in resident.owners {
        if a.place=={} {continue}
        // Without memory for the tree, every other.
        if !indexed {for j in 0..<len(resident.owners) {owner_meet(resident,data,i,j,problems)};continue}
        box:=owner_box(&data.entries[a.entry_at].source,a.place.transform)
        if !spatial.aabb_valid(box) {continue}
        near:=spatial.dynamic_tree_query(tree,box)
        for {
            _,j,more:=spatial.tree_query_next(&near)
            if !more {break}
            owner_meet(resident,data,i,int(j),problems)
        }
    }
    for &a in resident.owners {
        reads:=0
        for side in a.sides {reads+=int(side.side<SIDES)}
        if a.place.kind==.Volume && (reads>PIECE_READS_MAX || len(a.sides)>PIECE_EDGES_MAX) {
            core.report(problems,a.entity,"terrain.beside","%d Volumes meet the sides of this one and %d its edges and corners, and a piece of it reads %d and %d at most: what shows of it from far may leave gaps beside the rest; make those around it larger, so they are fewer",reads,len(a.sides)-reads,PIECE_READS_MAX,PIECE_EDGES_MAX-PIECE_READS_MAX)
        }
    }
}

// Adds to owner i the side it shares with owner j, if they meet.
@(private="file")
owner_meet :: proc(resident:^Terrain_Resident,data:^Terrain_Data,i,j:int,problems:^core.Problems) {
    a,b:=&resident.owners[i],&resident.owners[j]
    if i==j || b.place=={} {return}
    sa:=&data.entries[a.entry_at].source
    side,d,dy,meets:=side_of(sa,a.place.transform,&data.entries[b.entry_at].source,b.place.transform)
    if side<0 {return}
    if !meets && side<SIDES {
        name:[base.ASSET_ID_TEXT]u8
        core.report(problems,a.entity,"terrain.side_shifted","this Volume touches terrain source %s shifted along their side by a part of a chunk, so both stay closed there: move one to a whole number of chunks (%d samples) from the other along the side, or give both sizes of whole chunks (%d samples each, and one more)",host.assets_name(resident.assets,b.source,&name),sa.chunk_cells,sa.chunk_cells)
        return
    }
    held:=Owner_Side{side=u8(side),owner=j,source=b.source,offset=d,dy=dy,owns=b.place.id<a.place.id}
    if sa.kind==.Heightfield {
        held.shift=d[side<2?2:0]/int(sa.chunk_cells)
        if other:=owner_side(a,side);other!=nil {
            if j<other.owner {other^=held}
            return
        }
    }
    at:=0
    for at<len(a.sides) && side_before(resident,&a.sides[at],&held) {at+=1}
    // Without memory for it the sides are found again in the next call.
    if _,error:=inject_at(&a.sides,at,held);error!=nil {resident.placed=-1}
}

// The first terrain beside a side of an owner, the only one of a Heightfield; nil: none.
@(private)
owner_side :: proc "contextless" (owner:^Resident_Owner,side:int) -> ^Owner_Side {
    for &held in owner.sides {if int(held.side)==side {return &held}}
    return nil
}

@(private="file")
side_before :: proc "contextless" (resident:^Terrain_Resident,a,b:^Owner_Side) -> bool {
    if a.side!=b.side {return a.side<b.side}
    for axis in 0..<3 {if a.offset[axis]!=b.offset[axis] {return a.offset[axis]<b.offset[axis]}}
    return resident.owners[a.owner].place.id<resident.owners[b.owner].place.id
}

// Where a terrain meets another, in the world: past its box as far as the
// turn and the scale side_of takes for the same may carry it. A Heightfield
// meets one at any height, so its box is flat; one that leans is everywhere.
@(private="file")
owner_box :: proc "contextless" (s:^Source,place:mm.Transform) -> (box:mm.Aabb) {
    EVERYWHERE :: 1e12
    SLACK :: 0.01 // of its size: side_of allows 0.009 rad
    low,high:=source_box(s,{},grid_size(s,.Field)-1)
    if s.kind==.Heightfield {low.y,high.y=0,0}
    box=mm.aabb_transform({low,high},mm.transform_matrix(place))
    if s.kind==.Heightfield {
        box.min.y,box.max.y=0,0
        if place.rotation.x!=0 || place.rotation.z!=0 {box={-EVERYWHERE,EVERYWHERE}}
    }
    return mm.aabb_expand(box,SLACK*linalg.length(box.max-box.min)+s.cell*linalg.length(place.scale))
}

// Whether a terrain goes on past its sides in those beside it: not a Volume that joins a ground.
@(private="file")
side_shared :: proc(terrains:^core.Table(Terrain,$A),e:core.Entity,s:^Source) -> bool {
    marker,known:=core.get(terrains,e)
    return known && (s.kind==.Heightfield || marker.ground==0)
}

// An edit, with its terrain chosen, and the same brush on each terrain it
// reaches past the sides of those it writes, over a corner of several too: so
// the samples they share stay one. Each brush says which sides of its Volume
// go on (Brush.open).
EDIT_SPREAD :: 8 // the Volumes around a corner
edit_spread :: proc(asked:Edit_Request,data:^Terrain_Data,terrains:^core.Table(Terrain,$A),worlds:^core.Table(core.World_Transform,$B)) -> (spread:[EDIT_SPREAD]Edit_Request,count:int) {
    spread[0],count=asked,1
    spread[0].brush.open={}
    if asked.owner==core.NONE {
        owner,found:=dig_owner(asked.brush,data,terrains,worlds)
        if !found {return}
        spread[0].owner=owner
    }
    for k:=0;k<count;k+=1 {
        a:=spread[k].owner
        marker,known:=core.get(terrains,a)
        wa,placed:=core.get(worlds,a)
        entry:=known?data_find(data,marker.source):nil
        if entry==nil || !placed || !side_shared(terrains,a,&entry.source) {continue}
        beside: for other,row in terrains.values[:core.count(terrains)] {
            e:=core.entity_at(terrains,row)
            near:=data_find(data,other.source)
            wb,placed_b:=core.get(worlds,e)
            if e==a || near==nil || !placed_b || !side_shared(terrains,e,&near.source) {continue}
            side,_,_,meets:=side_of(&entry.source,wa.transform,&near.source,wb.transform)
            if !meets || !brush_reaches(asked.brush,&near.source,wb.transform) {continue}
            if entry.source.kind==.Volume {spread[k].brush.open+={side}}
            for request in spread[:count] {if request.owner==e {continue beside}}
            if count==EDIT_SPREAD {continue}
            spread[count]={owner=e,brush=asked.brush}
            spread[count].brush.open={}
            count+=1
        }
    }
    return
}

// Whether a brush in the world reaches the box of a terrain: over x and z of
// a Heightfield, and of a Volume as far as the distances it changes.
brush_reaches :: proc(b:Brush,s:^Source,place:mm.Transform) -> bool {
    volume:=s.kind==.Volume
    reach:=max(b.radius,linalg.length(b.extent),linalg.length(b.delta)+b.radius)
    if volume {reach+=b.blend+s.cell*SDF_BAND_CELLS*abs(place.scale.x)}
    low,high:=source_box(s,{},grid_size(s,.Field)-1)
    box:=mm.aabb_transform(mm.Aabb{min=low,max=high},mm.transform_matrix(place))
    for axis in 0..<3 {
        if axis==1 && !volume {continue}
        if b.center[axis]+reach<box.min[axis] || b.center[axis]-reach>box.max[axis] {return false}
    }
    return true
}

// The side of a terrain a that another of its kind, b, meets, and where the
// first sample of b is among those of a; ok false where they do not meet:
// another cell or chunk, another turn or scale, samples off the lattice,
// sides apart, or shifted along the side by a part of a chunk. Two Volumes that
// do not meet still give the side they touch by a part of a chunk, or SIDES
// where they touch at an edge or a corner alone; side is -1 elsewhere.
side_of :: proc "contextless" (sa:^Source,wa:mm.Transform,sb:^Source,wb:mm.Transform) -> (side:int,offset:[3]int,dy:f32,ok:bool) {
    side=-1
    if sa.kind!=sb.kind || sb.cell!=sa.cell || sb.chunk_cells!=sa.chunk_cells {return}
    if abs(abs(linalg.dot(quaternion_vector(wa.rotation),quaternion_vector(wb.rotation)))-1)>1e-5 || linalg.length(wa.scale-wb.scale)>1e-5*linalg.length(wa.scale) {return}
    first:=mm.mat4_point(linalg.inverse(mm.transform_matrix(wa)),mm.mat4_point(mm.transform_matrix(wb),source_origin(sb)))-source_origin(sa)
    volume:=sa.kind==.Volume
    na,nb:=grid_size(sa,.Field),grid_size(sb,.Field)
    d:[3]int
    for axis in 0..<3 {
        if axis==1 && !volume {continue}
        at:=first[axis]/sa.cell
        d[axis]=int(math.round(at))
        if !(abs(at-f32(d[axis]))<=1e-3) {return}
    }
    met:=-1
    for candidate in 0..<(volume?SIDES:4) {
        axis:=side_axis(candidate)
        if candidate&1==1?d[axis]==na[axis]-1:d[axis]+nb[axis]-1==0 {met=candidate;break}
    }
    if met<0 {return}
    // Along the side: some cells in common, and a whole number of chunks.
    corner,shifted:=false,false
    for axis in 0..<3 {
        if axis==side_axis(met) || axis==1 && !volume {continue}
        if d[axis]>na[axis]-1 || d[axis]+nb[axis]-1<0 {return}
        if d[axis]==na[axis]-1 || d[axis]+nb[axis]-1==0 {corner=true} else {shifted||=d[axis]%int(sa.chunk_cells)!=0}
    }
    if corner || shifted {
        if volume && !(corner && shifted) {side=corner?SIDES:met}
        return side,d,0,false
    }
    return met,d,volume?0:first.y,true
}

@(private="file")
quaternion_vector :: #force_inline proc "contextless" (q:quaternion128) -> [4]f32 {return {q.x,q.y,q.z,q.w}}

// What orders two terrains that meet: their Id, or without one their entity.
@(private="file")
owner_id :: proc(ids:^core.Table(core.Id,.Read),e:core.Entity) -> u64 {
    if ids!=nil {if id,has:=core.get(ids,e);has {return u64(id.value)}}
    return u64(e)
}

// Whether samples low to high of an owner come within reach of those of a terrain beside it.
@(private="file")
side_near :: proc "contextless" (offset,size,low,high:[3]int,reach:int) -> bool {
    for axis in 0..<3 {if high[axis]+reach<offset[axis] || low[axis]-reach>offset[axis]+size[axis]-1 {return false}}
    return true
}

// Whether samples low to high of a source of size samples come within reach of its side.
@(private)
side_reached :: #force_inline proc "contextless" (size:[3]int,side:int,low,high:[3]int,reach:int) -> bool {
    axis:=side_axis(side)
    return side&1==0?low[axis]-reach<=0:high[axis]+reach>=size[axis]-1
}

// The samples past its own a piece of a Volume reads at most: the halo of its coarse grid.
@(private="file") PIECE_REACH :: (VOLUME_HALO+1)*COARSE

// What the build of samples low to high of an owner reads of the terrains
// beside it, from the data as it is: those past its sides from the highest Id
// to the lowest, so that what a window takes last is of the one that owns it,
// then those at its edges and corners.
@(private)
owner_edges_for :: proc(resident:^Terrain_Resident,data:^Terrain_Data,owner:^Resident_Owner,low,high:[3]int) -> (edges:[PIECE_EDGES_MAX]Edge_Read,count:int) {
    ids:[PIECE_EDGES_MAX]u64
    for side in owner.sides {
        beside:=&resident.owners[side.owner]
        edge:=Edge_Read{side=side.side,offset=side.offset,size=linalg.to_int(beside.place.samples),dy=side.dy,owns=side.owns}
        reads:=side.side<SIDES
        if count==(reads?PIECE_READS_MAX:PIECE_EDGES_MAX) || owner.place.kind==.Volume && !side_near(edge.offset,edge.size,low,high,PIECE_REACH) {continue}
        at:=count
        if reads {
            entry:=owner_entry(data,beside)
            if entry==nil || entry.id!=side.source {continue}
            edge.s,edge.id=&entry.source,entry.id
            for ;at>0 && ids[at-1]<beside.place.id;at-=1 {edges[at],ids[at]=edges[at-1],ids[at-1]}
        }
        edges[at],ids[at]=edge,beside.place.id
        count+=1
    }
    return
}

// The sides of an owner another terrain goes on from, wherever along them.
@(private)
owner_open :: proc "contextless" (owner:^Resident_Owner) -> (open:Side_Set) {
    for side in owner.sides {if side.side<SIDES {open+={int(side.side)}}}
    return
}

// The terrain beside a side of a Heightfield; nil: none.
@(private)
edge_side :: #force_inline proc "contextless" (edges:[]Edge_Read,side:int) -> ^Edge_Read {
    for &e in edges {if int(e.side)==side {return &e}}
    return nil
}

// The height of a sample of the other side, as one of this terrain; false
// where it is past its source or its page is not in memory.
@(private)
edge_read :: #force_inline proc "contextless" (e:^Edge_Read,x,z:int) -> (h:f32,ok:bool) {
    if e==nil {return}
    p:=[2]int{x,z}-e.offset.xz
    if p.x<0 || p.y<0 || p.x>=int(e.s.samples.x) || p.y>=int(e.s.samples.z) || !cell_held(e.s,min(p.x,int(e.s.samples.x)-2),min(p.y,int(e.s.samples.z)-2)) {return}
    return grid_get(&e.s.field,p.x,p.y)+e.dy,true
}

// Whether sample p of a source lies on its side.
@(private)
edge_on :: #force_inline proc "contextless" (s:^Source,side:int,p:[3]int) -> bool {
    axis:=side_axis(side)
    return p[axis]==(side&1==0?0:int(s.samples[axis])-1)
}

// The height of sample x,z of a Heightfield with what lies beside it: a
// sample of an edge another terrain owns is its, and one past a side with a
// terrain is that terrain's; past a side without one, the nearest of its own.
@(private)
edge_height :: proc "contextless" (s:^Source,edges:[]Edge_Read,x,z:int) -> f32 {
    nx,nz:=int(s.samples.x),int(s.samples.z)
    if side:=edge_beyond(s,x,z);side>=0 {
        if h,ok:=edge_read(edge_side(edges,side),x,z);ok {return h}
    } else {
        for &e in edges {if e.owns && edge_on(s,int(e.side),{x,0,z}) {if h,ok:=edge_read(&e,x,z);ok {return h}}}
    }
    return grid_get(&s.field,clamp(x,0,nx-1),clamp(z,0,nz-1))
}

// The side of a source a sample past it lies beyond, -1 for one inside.
@(private)
edge_beyond :: #force_inline proc "contextless" (s:^Source,x,z:int) -> int {
    switch {
    case x<0:                  return 0
    case x>=int(s.samples.x):  return 1
    case z<0:                  return 2
    case z>=int(s.samples.z):  return 3
    }
    return -1
}

// Whether a source has a terrain beyond the side sample x,z lies past.
@(private)
edge_has :: #force_inline proc "contextless" (s:^Source,edges:[]Edge_Read,x,z:int) -> bool {
    side:=edge_beyond(s,x,z)
    return side>=0 && edge_side(edges,side)!=nil
}

// The owner of a sample of a side: the source beside it and where it is
// there, for what else it holds (weights, paint); ok false where this source
// owns it, or the page of the other is not in memory.
@(private)
edge_owner :: proc "contextless" (s:^Source,edges:[]Edge_Read,p:[3]int) -> (other:^Source,q:[3]int,ok:bool) {
    // Of several, the lowest Id: the last.
    #reverse for e in edges {
        if e.s==nil || !e.owns || !edge_on(s,int(e.side),p) {continue}
        q=p-e.offset
        if !grid_inside(&e.s.field,q) {continue}
        if s.kind==.Volume?!source_region_held(e.s,q,q):!cell_held(e.s,min(q.x,int(e.s.samples.x)-2),min(q.z,int(e.s.samples.z)-2)) {continue}
        return e.s,q,true
    }
    return
}

// Where the first sample of the Volume beside another stands among those of it
// (Edge_Read.offset), or the first point of its coarse grid among its points:
// both grids have points on the side.
@(private)
edge_offset :: proc "contextless" (e:^Edge_Read,coarse:bool) -> (offset:[3]int) {
    if !coarse {return e.offset}
    for d,axis in e.offset {offset[axis]=d<0?-((COARSE-1-d)/COARSE):(d+COARSE-1)/COARSE}
    return
}

// Of the samples low to high of a Volume, held on this side, what a build of
// them reads of the Volume e beside it, in the samples of that one: those
// within VOLUME_HALO past the side, and those of the side where it owns them.
// ok false where low to high does not reach the side. coarse: all in the
// points of their coarse grids.
@(private)
edge_region :: proc "contextless" (s:^Source,e:^Edge_Read,low,high:[3]int,coarse:=false) -> (from,to:[3]int,ok:bool) {
    if e.s==nil {return}
    side:=int(e.side)
    axis:=side_axis(side)
    face:=side&1==0?0:volume_field(s,coarse).size[axis]-1
    if low[axis]>face || high[axis]<face {return}
    from,to=low,high
    if side&1==0 {from[axis],to[axis]=-VOLUME_HALO,e.owns?0:-1} else {from[axis],to[axis]=e.owns?face:face+1,face+VOLUME_HALO}
    offset,size:=edge_offset(e,coarse),volume_field(e.s,coarse).size
    for a in 0..<3 {
        from[a],to[a]=max(from[a]-offset[a],0),min(to[a]-offset[a],size[a]-1)
        if from[a]>to[a] {return}
    }
    return from,to,true
}

// Whether a Volume of count samples and those beside it cover the eight cells
// about its sample p: a build closes the rest, and each Volume about a sample
// finds the same. last: how far along each axis the answer stays.
@(private)
edges_cover :: proc "contextless" (count:[3]int,edges:[]Edge_Read,p:[3]int,coarse:bool) -> (covered:bool,last:[3]int) {
    last=max(int)
    cells:bit_set[0..<8;u8]
    for k in -1..<len(edges) {
        low,size:=[3]int{},count
        if k>=0 {
            low,size=edge_offset(&edges[k],coarse),edges[k].size
            if coarse {size=(size-1+COARSE-1)/COARSE+1}
        }
        for cell in 0..<8 {
            q:=p-{cell&1,cell>>1&1,cell>>2}-low
            if linalg.clamp(q,0,size-2)==q {cells+={cell}}
        }
        for axis in 0..<3 {for end in ([2]int{low[axis],low[axis]+size[axis]-1}) {
            if end>=p[axis] {last[axis]=min(last[axis],max(end-1,p[axis]))}
        }}
    }
    return cells==~{},last
}

// What a terrain beside another reads of it past the side they share, and
// along it past the piece that reads: samples. The gradients of a Volume and
// the cells its collider looks at, and those of the collider of a Heightfield.
@(private) SIDE_HALO :: VOLUME_HALO

// The parts of a chunk on a side of its source that changes are told apart by,
// along each axis of the side: its first SIDE_HALO samples, all of
// it, and its last ones. A piece reads the whole of the chunks it faces and
// of those next to them only the part towards it.
@(private) BORDER_ZONES :: 3
@(private) BORDER_WHOLE :: 1

// The axes along a side.
@(private)
side_along :: #force_inline proc "contextless" (side:int) -> (u,v:int) {
    axis:=side_axis(side)
    return (axis+1)%3,(axis+2)%3
}

// Where the zones of a side begin in Data_Source.borders: those of chunk cu,cv
// along it from BORDER_ZONES^2*(cu+n[u]*cv) on.
@(private)
border_first :: proc "contextless" (s:^Source,side:int) -> (first:int) {
    n:=chunk_counts(s)
    for before in 0..<side {
        u,v:=side_along(before)
        first+=n[u]*n[v]*BORDER_ZONES*BORDER_ZONES
    }
    return
}

@(private)
borders_seed :: proc "contextless" (entry:^Data_Source,seed:u64) {
    mixed:=base.hash_mix(seed,1)
    for &border in entry.borders {border=u32(mixed~mixed>>32)}
}

// The zones on the sides of a source a change reaches take it. A change away
// from its sides reaches none: no terrain beside it reads it.
@(private)
borders_mark :: proc(entry:^Data_Source,change:Change,fingerprint:u64) {
    if len(entry.borders)==0 {return}
    s:=&entry.source
    cells:=int(s.chunk_cells)
    n:=chunk_counts(s)
    for side in 0..<(s.kind==.Volume?SIDES:4) {
        axis:=side_axis(side)
        face:=side&1==0?0:int(s.samples[axis])-1
        if change.low[axis]>face+SIDE_HALO || change.high[axis]<face-SIDE_HALO {continue}
        u,v:=side_along(side)
        borders:=entry.borders[border_first(s,side):]
        // Of chunk c along an axis, whether the change reaches each zone. Two chunks share the sample between them.
        reached :: proc "contextless" (change:Change,axis,c,cells:int) -> [BORDER_ZONES]bool {
            low,high:=change.low[axis]-c*cells,change.high[axis]-c*cells
            return {low<=SIDE_HALO,true,high>=cells-SIDE_HALO}
        }
        for cv in max(change.low[v]-1,0)/cells..=min(change.high[v]/cells,n[v]-1) {for cu in max(change.low[u]-1,0)/cells..=min(change.high[u]/cells,n[u]-1) {
            on_u,on_v:=reached(change,u,cu,cells),reached(change,v,cv,cells)
            zones:=borders[BORDER_ZONES*BORDER_ZONES*(cu+n[u]*cv):][:BORDER_ZONES*BORDER_ZONES]
            for &border,zone in zones {
                if !on_u[zone%BORDER_ZONES] || !on_v[zone/BORDER_ZONES] {continue}
                mixed:=base.hash_mix(u64(border),fingerprint)
                border=u32(mixed~mixed>>32)
            }
        }}
    }
}

// A key of what a piece of samples low to high reads across the sides it
// reaches. A piece whose neighbor changes there is built again: by the edits
// of the part of the side it reads (Data_Source.borders), which a page that
// comes and an edit away from the side leave as they were. What shows of a
// Heightfield reads farther at its coarser levels, and samples whose page may
// not be in memory: by the versions of the chunks along it. edits: of what
// collides, which reads neither. depth: of a piece of a Volume that reads the
// coarse grids, above 0: by the versions of the nodes it faces (data_mark).
@(private)
edge_key :: proc(resident:^Terrain_Resident,data:^Terrain_Data,owner:^Resident_Owner,s:^Source,low,high:[3]int,edits:=false,depth:=0) -> (key:u64) {
    cells:=int(s.chunk_cells)
    size:=linalg.to_int(owner.place.samples)
    // The gradients of a Volume read a side from a chunk that stops short of it.
    reach:=s.kind==.Volume?VOLUME_HALO:0
    open:Side_Set
    for side in owner.sides {
        i:=int(side.side)
        if i<SIDES {
            if !side_reached(size,i,low,high,reach) {continue}
            open+={i}
        }
        beside:=&resident.owners[side.owner]
        across:=linalg.to_int(beside.place.samples)
        if s.kind==.Volume && !side_near(side.offset,across,low,high,PIECE_REACH) {continue}
        if i==SIDES {
            // It covers what is about the sides, which come before it, and nothing alone.
            if open!={} {key=edge_mix(key,i,side.offset,across)}
            continue
        }
        entry:=owner_entry(data,beside)
        if entry==nil || entry.id!=side.source {continue}
        o:=&entry.source
        axis:=side_axis(i)
        key=base.hash_mix(edge_mix(key,i,side.offset,across),u64(side.owns))
        n:=chunk_counts(o)
        a,b:=low-side.offset,high-side.offset
        if s.kind==.Heightfield && !edits {
            // The chunks of the other along this piece, and one more each way for its normals.
            a-=2;b+=2
            if b.x<0 || b.z<0 {continue}
            for cz in max(a.z/cells,0)..=min(b.z/cells,n.z-1) {for cx in max(a.x/cells,0)..=min(b.x/cells,n.x-1) {
                index:=chunk_index(o,{i32(cx),0,i32(cz)})
                if index>=0 && index<len(entry.versions) {key=base.hash_mix(key,u64(entry.versions[index]))}
            }}
            continue
        }
        if depth>0 {
            d:=min(depth,entry.quad.depth)
            face:=i&1==0?int(o.samples[axis])-1:0
            a[axis],b[axis]=face,face
            from,to:=pieces_over(o,&entry.quad,d,a,b)
            for z in from.z..=to.z {for y in from.y..=to.y {for x in from.x..=to.x {key=base.hash_mix(key,u64(data_version(entry,quad_index3(&entry.quad,d,{x,y,z}))))}}}
        }
        if len(entry.borders)==0 {continue}
        // The chunks of the other this piece faces, and those next to them: along a side both begin at a whole chunk.
        u,v:=side_along(i)
        from,to:[3]int
        for along in ([2]int{u,v}) {
            from[along]=math.floor_div(a[along],cells)
            to[along]=max(math.floor_div(b[along]-1,cells),from[along])
        }
        zone :: #force_inline proc "contextless" (c,from,to:int) -> int {return c<from?2:c>to?0:BORDER_WHOLE}
        borders:=entry.borders[border_first(o,i~1):]
        for cv in max(from[v]-1,0)..=min(to[v]+1,n[v]-1) {for cu in max(from[u]-1,0)..=min(to[u]+1,n[u]-1) {
            at:=zone(cu,from[u],to[u])+BORDER_ZONES*zone(cv,from[v],to[v])
            key=base.hash_mix(key,u64(borders[BORDER_ZONES*BORDER_ZONES*(cu+n[u]*cv)+at]))
        }}
    }
    // Every piece of a side that goes on somewhere is built as one past which something may be.
    if s.kind==.Volume && open!={} {key=base.hash_mix(key|1,u64(transmute(u8)open))}
    return
}

@(private="file")
edge_mix :: proc "contextless" (key:u64,side:int,offset,size:[3]int) -> u64 {
    key:=base.hash_mix(key|1,u64(side))
    for axis in 0..<3 {key=base.hash_mix(base.hash_mix(key,u64(offset[axis])),u64(size[axis]))}
    return key
}

// Chunk coordinates of the neighboring origin, in this terrain's grid.
@(private)
side_origin :: proc "contextless" (side:Owner_Side,here,there:[2]int) -> [2]int {
    switch side.side {
    case 0: return {-there.x,side.shift}
    case 1: return {here.x,side.shift}
    case 2: return {side.shift,-there.y}
    }
    return {side.shift,here.y}
}

// Which of the chunks about chunk at of a Volume, or of the Volumes beside it,
// hold a surface and are not deep (Volume_Beside), where the chunk may have one
// in the cells beside what it shares with them.
@(private)
volume_beside :: proc(resident:^Terrain_Resident,data:^Terrain_Data,owner:^Resident_Owner,at:[3]int) -> (beside:Volume_Beside) {
    entry,own:=owner_entry(data,owner),owner_source(resident,owner)
    s:=&entry.source
    cells:=int(s.chunk_cells)
    counts:=chunk_counts(s)
    index:=at.x+counts.x*(at.y+counts.y*at.z)
    // Where it may have one follows its samples alone: found once a change.
    chunk:=slot_at(&own.chunks,index)
    if version:=data_version(entry,index);chunk.borders_seen!=version {
        chunk.borders_seen,chunk.borders=version,{}
        low:=at*cells
        high:=linalg.min(low+cells,grid_size(s,.Field)-1)
        for z in -1..=1 {for y in -1..=1 {for x in -1..=1 {
            from,to:=low,high
            for d,axis in ([3]int{x,y,z}) {if d<0 {to[axis]=low[axis]+COARSE} else if d>0 {from[axis]=high[axis]-COARSE}}
            if volume_region_sign(&s.field,from,to,true)==0 {chunk.borders|=beside_bit({x,y,z})}
        }}}
    }
    borders:=piece_shared(owner,s,own,index)?~Volume_Beside(0):chunk.borders
    if borders==0 {return}
    for z in -1..=1 {for y in -1..=1 {for x in -1..=1 {
        if borders&beside_bit({x,y,z})==0 {continue}
        o,held,source,p,n:=owner,entry,own,at+{x,y,z},counts
        if p!=linalg.clamp(p,0,n-1) {
            // It is one of the Volume there, whose chunks begin at the side they share.
            found:=false
            size:=linalg.to_int(owner.place.samples)
            for side in owner.sides {
                other:=&resident.owners[side.owner]
                there:=linalg.to_int(other.place.samples)
                m:=(there-1+cells-1)/cells
                q:=p-side.offset/cells
                for axis in 0..<3 {
                    if side.offset[axis]==size[axis]-1 {q[axis]=p[axis]-n[axis]} else if side.offset[axis]==1-there[axis] {q[axis]=p[axis]+m[axis]}
                }
                if q!=linalg.clamp(q,0,m-1) {continue}
                o,p,n,found=other,q,m,true
                break
            }
            if !found {continue}
            held,source=owner_entry(data,o),owner_source(resident,o)
            if held==nil || source==nil {continue}
        }
        i:=p.x+n.x*(p.y+n.y*p.z)
        if !source.deep[i] && piece_shows(o,held,source,i) {beside|=beside_bit({x,y,z})}
    }}}
    return
}

// What the borders of the pieces of a source are built from, for its owner:
// its chunks and those of the terrains beside it.
@(private)
resident_border :: proc(resident:^Terrain_Resident,owner:^Resident_Owner,source:^Resident_Source) -> (b:Border_Levels) {
    q:=&source.quad
    b={counts=q.counts[0],deep=source.deep}
    if owner==nil {return}
    for side in owner.sides {
        if side.owner>=len(resident.owners) {continue}
        other:=&resident.owners[side.owner]
        beside:=owner_source(resident,other)
        if beside==nil || len(beside.deep)==0 {continue}
        counts:=beside.quad.counts[0]
        shift:=side_origin(side,b.counts,counts)
        b.sides[side.side]={counts=counts,deep=beside.deep,shift=shift}
    }
    return
}
