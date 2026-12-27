package terrain

import "core:math"
import "core:math/linalg"
import "core:slice"
import "mirai:host"
import "mirai:core"
import camera "mirai:engine/camera"
import scene "mirai:engine/scene"
import phys "plugins:physics/runtime"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"

// The view has to move this far for the levels to be chosen again.
@(private) LOD_MOVE :: f32(0.25)
// In Play what streams is resident well before it is needed (RESIDENT_ADMIT): the views
// and the sources move this share of a chunk instead, and no frame of a motion pays for
// an evaluation that would choose the same.
@(private) LOD_MOVE_CHUNK :: f32(1.0/16)
// A chunk shown this near a viewer, in reaches, is deep: its borders may read
// samples (Border_Levels). Its pages came while it went from RESIDENT_ADMIT to this.
@(private) DEEP_REACH :: 1/scene.RESIDENT_ADMIT

@(private)
split_before :: proc(a,b:Split) -> bool {
    if a.near!=b.near {return a.near<b.near}
    if a.far!=b.far {return a.far<b.far}
    if a.depth!=b.depth {return a.depth<b.depth}
    if a.owner!=b.owner {return a.owner<b.owner}
    return a.node<b.node
}

// Chooses what each terrain wants of its source and how each piece is built,
// from the distances of its views and its streaming sources, and marks the
// pieces whose mesh shows something else. Each terrain walks its tree from
// its roots and goes down only where a chunk under a node may be needed
// (resident_needed): what it looks at follows what is near, not how many
// nodes it has. Within Terrain_Settings.chunks, the nearest open
// first, so past it the farthest show coarser nodes and nothing goes. Runs
// when a view or the transform of a terrain moves, or the sources or the
// chunks change; while pieces wait to be built, again once a frame
// (once_more: the first call of a frame). What the terrains collide with is
// chosen apart, from the simulation alone (collision.odin,
// volume_collision.odin): nothing here reads it.
@(private)
resident_lod :: proc(resident:^Terrain_Resident,data:^Terrain_Data,worlds:^core.Table(core.World_Transform,.Read),views:Lod_Views,sources:core.Ref(scene.Streaming_Sources),simulation:core.Ref(scene.Simulation_Sources),settings:Terrain_Settings,terrains:^core.Table(Terrain,$A),c:^Chunk_Tables,problems:^core.Problems,once_more:=true,focus:=Terrain_Focus{}) {
    views:=views
    // Only the places of the terrains move their pieces: what else moves in the world does not.
    placed:=core.changes(worlds,&resident.lod_seen)
    moved:=placed.all
    if placed.written && !moved {for &owner in resident.owners {
        if row:=core.row_of(worlds,owner.entity);row>=0 && core.changed(worlds,placed,row) || slice.contains(placed.gone,owner.entity) {moved=true;break}
    }}
    stamp:=[2]u64{u64(len(resident.owners)),resident.marks}
    step:=LOD_MOVE
    if settings.resident_distance>0 && !resident.wait && !resident.picking && len(data.entries)>0 {
        step=max(f32)
        for &entry in data.entries {step=min(step,LOD_MOVE_CHUNK*entry.source.cell*f32(entry.source.chunk_cells))}
        step=max(step,LOD_MOVE)
    }
    simulated,streamed:[]scene.Source
    if simulation.ptr!=nil {simulated=simulation.ptr.items[:clamp(simulation.ptr.count,0,scene.SOURCES_MAX)]}
    if sources.ptr!=nil {streamed=sources.ptr.items[:clamp(sources.ptr.count,0,scene.SOURCES_MAX)]}
    grounds_moved:=scene.sources_moved(resident.lod_simulation[:resident.lod_simulation_count],simulated,step) ||
        scene.sources_moved(resident.lod_sources[:resident.lod_source_count],streamed,step)
    pending:=false
    if once_more {for &source in resident.sources {if len(source.pending)>0 {pending=true;break}}}
    looked:=false
    resident.entering=false
    horizon:=false
    for &owner in resident.owners {if owner.far && owner.kind==.Volume {horizon=true;break}}
    still:=views.count==resident.lod_view_count && !views.cut
    for view,v in views.items[:views.count] {
        looked||=view.size.x>0 && view.size.y>0
        if horizon {
            lens:=horizon_lens(view)
            still&&=lens==resident.lod_lenses[v]
            resident.lod_lenses[v]=lens
        }
        offset:=view.position-resident.lod_views[v]
        still&&=linalg.dot(offset,offset)<step*step
    }
    distances:=[2]f32{settings.collision_distance,settings.resident_distance}
    // Where the brush is chooses pieces; what its stroke changed does not.
    brush:=Terrain_Focus{source=focus.source,center=focus.center,radius=focus.radius}
    if !pending && !moved && !grounds_moved && stamp==resident.lod_stamp && distances==resident.lod_distances && brush==resident.focus && still && looked==resident.looked {return}
    if data.phase!=nil {data.phase.chosen+=1}
    resident.lod_simulation_count=copy(resident.lod_simulation[:],simulated)
    resident.lod_source_count=copy(resident.lod_sources[:],streamed)
    for view,v in views.items[:views.count] {resident.lod_views[v]=view.position}
    resident.lod_view_count,resident.lod_stamp,resident.lod_distances,resident.focus=views.count,stamp,distances,brush
    resident.cut=true
    stream:=settings.resident_distance>0
    entering:=looked && (!resident.looked || views.cut)
    resident.entering,resident.looked=entering,looked && (resident.looked || len(resident.owners)>0)
    resident.lod_pass+=1
    pass:=resident.lod_pass
    clear(&resident.splits)
    roots:=0
    owners_sides(resident,data,terrains,worlds,c.ids)
    defer clear(&resident.places)
    if !lod_places(resident,data,worlds,terrains,views,sources,simulated,settings.resident_distance,stream) {return}
    // What each terrain held a state of is looked at again, with what is above it.
    for &owner,o in resident.owners {
        place:=&resident.places[o]
        owner.kept,owner.visit=owner.visit,owner.kept
        clear(&owner.visit)
        if place.s==nil {continue}
        owner_walk(&owner,place,focus,pass,views.count,stream)
        for at in owner.kept {
            i:=int(at)
            node:=slot_at(&owner.nodes,i)
            if node.visit==pass || !node_held(&owner,place,i) {continue}
            // The whole branch leaves with its root, including any previous cut.
            root:=i
            for root<owner.quad.first[owner.quad.depth] {root=quad_parent(&place.source.quad,root)}
            if slot_at(&owner.nodes,root).visit==pass {
                visit_add_up(&owner,place,i,pass,views.count,stream)
                continue
            }
            if node.visible {append(&owner.changed,at)}
            node^={entity=node.entity,draw=node.draw,pass=node.pass}
            chunk:=slot_at(&place.source.chunks,i)
            if chunk.resident {piece_let_go(place.entry,i)}
            chunk.resident,chunk.visible,chunk.urgent,chunk.covers=false,false,false,false
            if chunk.shown || chunk.mesh!={} {chunk_evict(resident,place.source,i)}
        }
    }
    resident_needed(resident,settings,focus)
    joins_resident(resident,data,pass,views.count,stream)
    // What each terrain would open: its chunks first, each node over its children.
    for &owner,o in resident.owners {
        place:=&resident.places[o]
        if place.s==nil {continue}
        q:=&place.source.quad
        chunks:=q.first[1]
        slice.sort(owner.visit[:])
        for at in owner.visit {
            i:=int(at)
            if i<chunks {continue}
            if i>=q.first[q.depth] {roots+=1}
            node:=slot_at(&owner.nodes,i)
            node.want=false
            for child in quad_children(q,i) {
                if child<0 {continue}
                under:=slot_at(&owner.nodes,child)
                if under==nil || under.visit!=pass {continue}
                if child<chunks?under.resident:under.want {node.want=true;break}
            }
            if node.want {append(&resident.splits,Split{node.reach,node.distance,-i32(quad_depth(q,i)),u32(o),u32(i)})}
        }
        // What would open has its children looked at: one of them may show in its place.
        count:=len(owner.visit)
        for k in 0..<count {
            i:=int(owner.visit[k])
            if i<chunks || !slot_at(&owner.nodes,i).want {continue}
            for child in quad_children(q,i) {if child>=0 {visit_add(&owner,place,child,pass,views.count,stream)}}
        }
        if len(owner.visit)>count {slice.sort(owner.visit[:])}
    }
    for &place,o in resident.places {
        if !place.failed {continue}
        owner:=&resident.owners[o]
        source_memory(problems,owner.entity,resident.assets,owner.source)
        resident.marks+=1
        resident.cut=false
        return
    }
    // Within Terrain_Settings.chunks of pieces, the nearest open first.
    budget:=int(data.settings.chunks)
    if roots>budget {
        core.report(problems,core.NONE,"terrain.chunks_full","the roots of the terrains alone are %d pieces and Terrain_Settings.chunks allows %d: they show, and nothing finer does; raise it, or show fewer terrains",roots,budget)
    }
    budget-=roots
    slice.sort_by(resident.splits[:],split_before)
    for &owner in resident.owners {for i in owner.visit {slot_at(&owner.nodes,i).open=false}}
    for split in resident.splits {
        owner:=&resident.owners[split.owner]
        q:=&owner.quad
        node:=slot_at(&owner.nodes,split.node)
        parent:=quad_parent(q,int(split.node))
        if parent>=0 && !slot_at(&owner.nodes,parent).open {continue}
        cost:=-1
        for child in quad_children(q,int(split.node)) {if child>=0 {cost+=1}}
        if budget<cost {continue}
        budget-=cost
        node.open=true
    }
    for &owner,o in resident.owners {
        q:=&owner.quad
        if resident.places[o].s==nil {continue}
        for i in owner.visit {
            parent:=quad_parent(q,int(i))
            node:=slot_at(&owner.nodes,i)
            cut:=!node.open && (parent<0 || slot_at(&owner.nodes,parent).open)
            if !owner.started {node.initial=node.open}
            node.cut=cut
            node.preview=false
        }
        owner.started=true
    }
    // How each terrain builds what it wants: which chunks are deep, then each piece.
    for &owner,o in resident.owners {
        place:=&resident.places[o]
        if place.s==nil {continue}
        entry,source:=place.entry,place.source
        s,q:=place.s,&place.source.quad
        chunks:=q.first[1]
        field:=s.kind==.Heightfield
        source.near=max(f32)
        opening:=field && looked && !owner.far
        if opening {opening_cut(&owner,place,views.count,resident.bodies[:],entering)}
        for i in owner.visit {
            node:=slot_at(&owner.nodes,i)
            chunk:=slot_at(&source.chunks,i)
            // A streamed terrain keeps its open nodes and its roots too: they stand in
            // for what they cover while it comes (owner_cut), and show when all else goes.
            root:=int(i)>=q.first[q.depth]
            if root {source.near=min(source.near,piece_near(chunk,stream))}
            // The visit is bottom up. The parent still holds the decision to split.
            if opening && int(i)>=chunks && (!node.covered || node.covering) {
                parent:=quad_parent(q,int(i))
                node.preview=!node.preview && (node.visible || parent<0 || slot_at(&owner.nodes,parent).preview)
            } else {
                node.preview=false
                chunk.wanted.tiles=0
            }
            standing:=node.open && node.preview
            chunk.wanted.preview=standing
            // Play can adopt an editor cut that still shows an earlier stroke.
            node.preview&&=entering || !node.covered
            // So does a Volume that arrives as the player moves: its roots come first.
            stands:=stream || !field && !resident.wait && !node.covered
            resident:=node.cut || standing || stands && (node.open || root) || node.open && !node.initial
            if chunk.resident && !resident {piece_let_go(entry,int(i))}
            chunk.resident=resident
            if field && int(i)<chunks {source.deep[i]=node.cut && (!stream || node.reach<=DEEP_REACH)}
        }
    }
    visited:=0
    for &owner in resident.owners {visited+=len(owner.visit)}
    resident.stats.visited=u32(visited)
    for &owner,o in resident.owners {
        place:=&resident.places[o]
        if place.s==nil {continue}
        entry,source:=place.entry,place.source
        s,q:=place.s,&place.source.quad
        chunks:=q.first[1]
        border:Border_Levels
        if s.kind==.Heightfield {border=resident_border(resident,source)}
        // A Volume that meets no other terrain builds each piece from its own samples alone.
        alone:=s.kind==.Volume && source.join.ground=={}
        for &side in owner.sides {alone&&=side.owner<0}
        for at in owner.visit {
            i:=int(at)
            chunk:=slot_at(&source.chunks,i)
            if !chunk.resident {
                if (chunk.shown || chunk.mesh!={}) && !chunk.visible {source_pending(source,i)}
                continue
            }
            key:=chunk.wanted
            key.border=0
            if alone {
                key.lod,key.join={},0
            } else if i<chunks {
                coord:=chunk_coord(s,i)
                key.lod=chunk_lod_border(&border,{int(coord.x),int(coord.z)})
                key.join=join_cut_key(s,source.join.cuts[:],i)
                if source.join.ground!={} && join_band_chunk(s,i,key.lod.level) {key.join=source.join.hash}
                low,high,_:=chunk_region(s,coord)
                key.join~=edge_key(resident,data,&owner,s,low,high)
            } else {
                key.lod=Chunk_Lod{level=node_lod_min(s,q,i)}
                // A node of a joined Volume blends the ground under its chunks of the band as they do.
                key.join=source.join.ground!={}?source.join.hash:0
                low,high:=quad_region3(s,q,i)
                if s.kind==.Heightfield {
                    a,b:=quad_chunks(q,i)
                    key.border=piece_border(&border,a,b)
                    key.join=join_cut_region_key(source.join.cuts[:],low.xz,high.xz)
                }
                key.join~=edge_key(resident,data,&owner,s,low,high)
            }
            chunk.wanted=key
            if chunk.wanted!=chunk.built || !chunk.shown || chunk.revision!=data_version(entry,i) {source_pending(source,i)}
        }
    }
}

// While leaves are coming, descend towards the ground around each view,
// streaming source and simulation source, and where each one goes. Siblings
// cover the rest until their children show.
@(private)
opening_cut :: proc(owner:^Resident_Owner,place:^Lod_Place,count:int,bodies:[][3]f32,entering:bool) {
    q:=&place.source.quad
    root:=q.first[q.depth]
    for p in place.views[:count] {support_tiles(owner,place,p)}
    for p in place.near.points[:place.near.count] {support_tiles(owner,place,p)}
    for p in place.ground.points[:place.ground.count] {support_tiles(owner,place,p)}
    // At entry a body can already stand on ground before the camera arrives.
    if entering || !slot_at(&owner.nodes,root).covered {
        for p in bodies {support_tiles(owner,place,(place.inverse*[4]f32{p.x,p.y,p.z,1}).xyz)}
    }
    for at in owner.visit {
        i:=int(at)
        if i<q.first[1] {continue}
        node,chunk:=slot_at(&owner.nodes,i),slot_at(&place.source.chunks,i)
        // Keep a tile until the leaves show. Crossing back cannot undo its work.
        if !node.open || node.covered && !node.covering {chunk.wanted.tiles=0}
        if i<root && (node.preview || chunk.wanted.tiles!=0) {slot_at(&owner.nodes,quad_parent(q,i)).preview=true}
    }
}

// Project the support onto the grid once per point. Two coarse cells on
// every side include the triangles across a tile, piece or chunk corner.
@(private)
support_tiles :: proc(owner:^Resident_Owner,place:^Lod_Place,p:[3]f32) {
    q,s:=&place.source.quad,place.s
    c:=(p.xz-source_origin(s).xz)/s.cell
    radius :: 2*COARSE
    nx,nz:=int(s.samples.x)-1,int(s.samples.z)-1
    if !(c.x>=-radius && c.y>=-radius && c.x<f32(nx+radius) && c.y<f32(nz+radius)) {return}
    a:=[2]int{max(int(c.x)-radius,0),max(int(c.y)-radius,0)}
    b:=[2]int{min(int(c.x)+radius,nx-1),min(int(c.y)+radius,nz-1)}
    span:=2*int(s.chunk_cells)
    for z in a.y/span..=b.y/span {for x in a.x/span..=b.x/span {
        i:=quad_index(q,1,{x,z})
        if i<0 || slot_at(&owner.nodes,i)==nil || !slot_at(&owner.nodes,i).open {continue}
        low,high:=node_box(s,q,s.coarse.ranges,i)
        if !(scene.box_distance(low,high,p)<=max(f32(radius),f32(s.chunk_cells))*s.cell) {continue}
        first,last:=a-[2]int{x,z}*span,b-[2]int{x,z}*span
        for tz in max(first.y,0)/PAGE..=min(last.y,span-1)/PAGE {
            for tx in max(first.x,0)/PAGE..=min(last.x,span-1)/PAGE {
                slot_at(&place.source.chunks,i).wanted.tiles|=tile_bit(tx,tz)
            }
        }
    }}
}

// Whether node i of an owner holds a state that the next evaluation is to
// look at: what it wants, shows or is built.
@(private)
node_held :: proc "contextless" (owner:^Resident_Owner,place:^Lod_Place,i:int) -> bool {
    n:=slot_at(&owner.nodes,i)
    if n.want || n.open || n.cut || n.visible || n.can || n.resident {return true}
    c:=slot_at(&place.source.chunks,i)
    return c.resident || c.visible || c.shown || c.mesh!={} || c.working || c.urgent
}

// Looks at node i in this evaluation (pass): measures it the first time.
@(private)
visit_add :: proc(owner:^Resident_Owner,place:^Lod_Place,i:int,pass:u32,count:int,stream:bool) {
    if i<0 || i>=owner.nodes.count {return}
    node:=slot_at(&owner.nodes,i)
    if node!=nil && node.visit==pass {return}
    if node==nil {
        if !slots_hold(&owner.nodes,i) {place.failed=true;return}
        node=slot_at(&owner.nodes,i)
    }
    if !slots_hold(&place.source.chunks,i) {place.failed=true;return}
    if append(&owner.visit,u32(i))!=1 {place.failed=true;return}
    if node.visit+1!=pass {node.covered,node.covering=false,false}
    node.visit=pass
    node_measure(owner,place,i,count,stream)
}

// Looks at node i and at every node above it.
@(private)
visit_add_up :: proc(owner:^Resident_Owner,place:^Lod_Place,i:int,pass:u32,count:int,stream:bool) {
    for at:=i;at>=0;at=quad_parent(&place.source.quad,at) {
        if node:=slot_at(&owner.nodes,at);node!=nil && node.visit==pass {break}
        visit_add(owner,place,at,pass,count,stream)
    }
}

@(private)
focus_reaches :: proc "contextless" (focus:Terrain_Focus,low,high:[3]f32) -> bool {
    d:=[2]f32{max(low.x-focus.center.x,0,focus.center.x-high.x),max(low.z-focus.center.z,0,focus.center.z-high.z)}
    return d.x*d.x+d.y*d.y<=focus.radius*focus.radius
}

// Roots near a simulation source or under the brush may be needed even in
// solid ground. A side shared with another Volume reads its samples too.
@(private)
roots_in :: proc(owner:^Resident_Owner,place:^Lod_Place,low,high:[3]f32,pass:u32,count:int,stream:bool,ground:=false,focus:=Terrain_Focus{}) {
    s,q:=place.s,&place.source.quad
    origin:=source_origin(s)
    span:=s.cell*f32(int(s.chunk_cells)<<uint(q.depth))
    last:=[3]int{q.counts[q.depth].x,q.tall[q.depth],q.counts[q.depth].y}-1
    a,b:[3]int
    for axis in 0..<3 {
        if !(high[axis]>=origin[axis] && low[axis]<=-origin[axis]) {return}
        a[axis]=int(clamp(math.ceil((low[axis]-origin[axis])/span)-1,0,f32(last[axis]+1)))
        b[axis]=int(clamp(math.floor((high[axis]-origin[axis])/span),-1,f32(last[axis])))
    }
    for z in a.z..=b.z {for y in a.y..=b.y {for x in a.x..=b.x {
        i:=quad_index3(q,q.depth,{x,y,z})
        if ground || focus.radius>0 {
            from,to:=node_box(s,q,nil,i)
            if ground?scene.box_near(&place.ground,from,to)>GROUND_REACH:!focus_reaches(focus,from,to) {continue}
        }
        visit_add(owner,place,i,pass,count,stream)
    }}}
}

// Only the directory's possible surfaces and the roots with local demand
// start a Volume walk. A ground join can cross any of its roots.
@(private)
owner_walk :: proc(owner:^Resident_Owner,place:^Lod_Place,focus:Terrain_Focus,pass:u32,count:int,stream:bool) {
    s,q:=place.s,&place.source.quad
    first:=q.first[q.depth]
    brush:=focus.radius>0 && focus.source==owner.source
    if s.kind==.Volume && place.source.join.ground=={} {
        it:=base.bits_iterator(place.entry.roots)
        for bit in base.bits_iterate(&it) {
            if owner.far && place.horizon_count==0 {break}
            i:=first+bit
            if owner.far {
                low,high:=node_box(s,q,nil,i)
                pad:=s.cell*f32(s.chunk_cells)
                seen:=false
                for frustum in place.horizon[:place.horizon_count] {
                    if mm.frustum_overlaps_aabb(frustum,{low-pad,high+pad}) {seen=true;break}
                }
                if !seen {continue}
            }
            visit_add(owner,place,i,pass,count,stream)
        }
        for p,k in place.ground.points[:place.ground.count] {
            r:=GROUND_REACH*place.ground.reaches[k]
            roots_in(owner,place,p-r,p+r,pass,count,stream,true)
        }
        origin:=source_origin(s)
        if brush {
            a,b:=focus.center-focus.radius,focus.center+focus.radius
            a.y,b.y=origin.y,-origin.y
            roots_in(owner,place,a,b,pass,count,stream,focus=focus)
        }
        for neighbor,side in owner.sides {
            if neighbor.owner<0 {continue}
            a,b:=origin,-origin
            axis:=side_axis(side)
            if side&1==0 {b[axis]=a[axis]+VOLUME_HALO*s.cell} else {a[axis]=b[axis]-VOLUME_HALO*s.cell}
            roots_in(owner,place,a,b,pass,count,stream)
        }
        if owner.far && !brush {return}
    } else {
        for i in first..<quad_total(q) {visit_add(owner,place,i,pass,count,stream)}
    }
    for k:=0;k<len(owner.visit);k+=1 {
        i:=int(owner.visit[k])
        if i<q.first[1] {continue}
        node:=slot_at(&owner.nodes,i)
        down:=node.open || !stream || node.reach<=scene.RESIDENT_KEEP
        if !down && brush {
            low,high:=node_box(s,q,nil,i)
            down=focus_reaches(focus,low,high)
        }
        if down {for child in quad_children(q,i) {if child>=0 {visit_add(owner,place,child,pass,count,stream)}}}
    }
}

// What each terrain shows: the pieces it wants where they are built, and
// elsewhere what it showed, until all that replaces it is built. Marks as
// urgent, ahead of the rest, only what covers where nothing shows: of a
// Heightfield the first cut around the viewers and the ground they stand on
// (opening_cut), of a Volume its roots. A call that waits for them also
// takes the pieces it wants near a viewer. The rest arrives from
// jobs over the frames. No body and no simulation source
// makes a piece urgent: what they stand on collides apart from what shows
// (volume_collision.odin). It lets go of what it neither wants nor shows.
// It looks at the nodes the last evaluation of levels looked at.
@(private)
resident_cut :: proc(resident:^Terrain_Resident,data:^Terrain_Data) {
    if !resident.cut {return}
    resident.cut=false
    for &owner in resident.owners {
        entry:=data_find(data,owner.source)
        source:=entry!=nil?resident_source_find(resident,owner.source,owner.entity):nil
        if source==nil || source.chunks.count!=len(entry.dirty) || owner.nodes.count!=source.chunks.count {continue}
        stream:=resident.lod_distances[1]>0
        owner_cut(&owner,source,stream)
        field:=entry.source.kind==.Heightfield
        q:=&source.quad
        for at in owner.visit {
            i:=int(at)
            node:=slot_at(&owner.nodes,i)
            chunk:=slot_at(&source.chunks,i)
            chunk.visible,chunk.urgent=node.visible,false
            switch {
            case field:
                // What already covers is built again without haste as its tiles change.
                stale:=resident.entering && chunk.wanted.tiles!=0 && (chunk.built.tiles!=chunk.wanted.tiles || chunk.revision!=data_version(entry,i))
                chunk.urgent=node.preview && chunk.resident && (!chunk.shown || stale)
            case chunk.shown:
            case node.covered:
            case resident.wait: chunk.urgent=(!stream || node.reach<=URGENT_REACH) && (node.cut || node.open && !node.initial)
            case: chunk.urgent=chunk.resident && i>=q.first[q.depth]
            }
            chunk.covers=!node.covered && !chunk.shown && chunk.resident && i>=q.first[1]
            if owner.far {chunk.urgent=false;if !field {chunk.covers=false}}
            if !chunk.visible && !chunk.resident && (chunk.shown || chunk.mesh!={}) {source_pending(source,i)}
        }
    }
}

// The views the levels are chosen for: that of the frame and, on a split
// screen, that of each local slot, with the pose its camera draws from and
// the size of its part of the screen. A piece shows what the nearest of them
// needs.
LOD_VIEWS :: 1+len(camera.Camera_Views{}.slots)
Lod_Views :: struct {
    items:[LOD_VIEWS]core.View,
    count:int,
    cut:bool, // one of them jumped
}

lod_views_of :: proc(view:core.View,slots:core.Ref(camera.Camera_Views),app:^host.App) -> (views:Lod_Views) {
    views.items[0],views.count,views.cut=view,1,view.cut
    if slots.ptr==nil || app==nil {return}
    // The slots in play: those up to the last with a camera.
    count:=0
    for seen,slot in slots.slots {if seen.camera!=core.NONE {count=slot+1}}
    if count<2 {return}
    for seen,slot in slots.slots[:count] {
        if seen.camera==core.NONE {continue}
        rect:=host.app_player_rect(app,slot,count)
        local:=core.VIEW_DEFAULT
        local.camera,local.position,local.rotation=seen.camera,seen.pose.position,seen.pose.rotation
        local.fov,local.height,local.size=seen.pose.fov,seen.pose.height,{f32(rect.z),f32(rect.w)}
        local.near,local.far,local.shift=seen.pose.near,seen.pose.far,seen.pose.shift
        local.projection=seen.pose.projection==.Orthographic && seen.pose.height>0?.Orthographic:.Perspective
        views.items[views.count]=local
        views.cut||=seen.cut
        views.count+=1
    }
    return
}

// The view of an unloaded section, relative to the eye. Keep an infinite
// perspective infinite, so islands on the horizon still have a far form.
@(private)
horizon_lens :: proc(view:core.View) -> mm.Mat4 {
    if !(view.size.x>0 && view.size.y>0) {return {}}
    aspect:=view.size.x/view.size.y
    near:=view.near>0?view.near:0.1
    lens:mm.Mat4
    switch view.projection {
    case .Custom: lens=view.custom
    case .Orthographic:
        if !(view.height>0) {return {}}
        lens=mm.orthographic(view.height*aspect,view.height,near,max(near+1,view.far))
        if view.far<=0 {lens[2,2],lens[2,3]=0,0}
    case .Perspective:
        fov:=view.fov>0?view.fov:core.VIEW_DEFAULT.fov
        lens=view.far>near?mm.perspective(fov,aspect,near,view.far):mm.perspective_infinite(fov,aspect,near)
    }
    if view.projection!=.Custom {
        for col in 0..<4 {for axis in 0..<2 {lens[axis,col]+=view.shift[axis]*lens[3,col]}}
    }
    return lens*mm.view_matrix({},view.rotation)
}

// What an owner is seen from, in the space of its source; s nil for one
// whose pieces are not made yet.
@(private)
Lod_Place :: struct {
    entry:^Data_Source,
    source:^Resident_Source,
    horizon:[LOD_VIEWS]mm.Frustum,
    horizon_count:int,
    s:^Source,
    failed:bool,
    views:[LOD_VIEWS][3]f32,
    inverse:mm.Mat4,
    scale:f32,
    near:scene.Sources_Near,
    ground:scene.Sources_Near, // the simulation sources, a chunk width their reach
}

// Where each owner is seen from, before its nodes are measured.
@(private)
lod_places :: proc(resident:^Terrain_Resident,data:^Terrain_Data,worlds:^core.Table(core.World_Transform,.Read),terrains:^core.Table(Terrain,$A),views:Lod_Views,sources:core.Ref(scene.Streaming_Sources),simulated:[]scene.Source,resident_distance:f32,stream:bool) -> bool {
    views:=views
    places:=&resident.places
    // Room for every owner is made with it (resident_owner).
    if resize(places,len(resident.owners))!=nil {return false}
    for &owner,o in resident.owners {
        places[o]={}
        entry:=data_find(data,owner.source)
        source:=entry!=nil?resident_source_find(resident,owner.source,owner.entity):nil
        if source==nil || source.chunks.count!=len(entry.dirty) || owner.nodes.count!=source.chunks.count {continue}
        placed:=mm.MAT4_IDENTITY
        if world,known:=core.get(worlds,owner.entity);known {placed=mm.transform_matrix(world.transform)}
        inverse:=linalg.inverse(placed)
        place:=Lod_Place{entry=entry,source=source,inverse=inverse,s=&entry.source}
        place.scale=max(linalg.length(placed[0].xyz),linalg.length(placed[1].xyz),linalg.length(placed[2].xyz))
        for view,v in views.items[:views.count] {
            if owner.far && owner.kind==.Volume && resident.lod_lenses[v]!={} {
                relative:=placed
                relative[3].xyz-=view.position
                frustum:=mm.frustum_from_matrix(resident.lod_lenses[v]*relative)
                low:=source_origin(place.s)-place.s.cell*f32(place.s.chunk_cells)
                if mm.frustum_overlaps_aabb(frustum,{low,-low}) {
                    place.horizon[place.horizon_count]=frustum
                    place.horizon_count+=1
                }
            }
            place.views[v]=(inverse*[4]f32{view.position.x,view.position.y,view.position.z,1}).xyz
        }
        // Without a resident distance no reach is read: every source is kept for its place.
        place.near=scene.sources_near(sources.ptr,placed,stream?resident_distance:1)
        place.ground=scene.sources_near_of(simulated,placed,entry.source.cell*f32(entry.source.chunk_cells)*place.scale)
        places[o]=place
    }
    return true
}

// What node i of an owner is from its views and viewers: the distance of the
// nearest view.
@(private)
node_measure :: proc "contextless" (owner:^Resident_Owner,place:^Lod_Place,i,count:int,stream:bool) {
    node:=slot_at(&owner.nodes,i)
    s,q:=place.s,&place.source.quad
    low,high:=node_box(s,q,s.coarse.ranges,i)
    nearest:=max(f32)
    for local in place.views[:count] {nearest=min(nearest,scene.box_distance(low,high,local))}
    node.distance=nearest*place.scale
    node.reach=stream?scene.box_near(&place.near,low,high):0
    chunk:=slot_at(&place.source.chunks,i)
    chunk.distance,chunk.reach=node.distance,node.reach
}

@(private)
owner_cut :: proc(owner:^Resident_Owner,source:^Resident_Source,stream:bool) {
    q:=&owner.quad
    nodes:=&owner.nodes
    chunks:=q.first[1]
    // The nodes the last evaluation looked at, by index: chunks first, then
    // each depth. What it did not look at holds no state.
    visit:=owner.visit[:]
    // What can cover a region now: what is wanted there, or a node that is
    // built standing in for it until then.
    stands :: proc(source:^Resident_Source,nodes:^Slots(Owner_Node),chunks,i:int) -> bool {
        node:=slot_at(nodes,i)
        return node!=nil && (node.can || i>=chunks && slot_at(&source.chunks,i).shown)
    }
    // Whether what a node covers can show: a piece that is built, or children that stand.
    for at in visit {
        i:=int(at)
        node:=slot_at(nodes,i)
        node.can=false
        if node.cut {node.can=slot_at(&source.chunks,i).shown;continue}
        if i<chunks || !node.open {continue}
        // Branches beyond the first cut must be able to close immediately:
        // the parent stays built while its children use temporary origins.
        if !node.initial && !slot_at(&source.chunks,i).shown {continue}
        node.can=true
        for child in quad_children(q,i) {if child>=0 && !stands(source,nodes,chunks,child) {node.can=false;break}}
    }
    // From the roots down: a node shows its children once all of them stand,
    // a node in place of what is not built yet; until then what showed there
    // stays.
    #reverse for at in visit {
        i:=int(at)
        node:=slot_at(nodes,i)
        parent:=quad_parent(q,i)
        was:=node.visible
        // A root stands in for what it covers while that comes: its parent is the whole region.
        over:=parent>=0?slot_at(nodes,parent):nil
        opened:=over==nil || !over.covering && over.can && !over.cut
        node.blocked=over!=nil && (over.blocked || over.open && !over.initial && !slot_at(&source.chunks,parent).shown)
        switch {
        case over!=nil && over.covering: node.visible,node.covering=false,true
        case node.blocked:
            // A newly visited root may still be paging. No descendant may
            // spend a slot before the branch can give those slots back.
            node.can=false
            node.covering=node.visible
        case node.can: node.visible,node.covering=node.cut,node.cut
        case !node.initial && !node.open && node.covered && !node.covering && slot_at(&source.chunks,i).shown:
            node.visible,node.covering=true,true
        case opened && i>=chunks && slot_at(&source.chunks,i).shown: node.visible,node.covering=true,true
        case: node.covering=node.visible
        }
        if node.visible!=was {append(&owner.changed,u32(i))}
        if !stream && node.open && node.can && node.initial && slot_at(&source.chunks,i).wanted.preview {
            slot_at(&source.chunks,i).resident=false
        }
    }
    for at in visit {
        i:=int(at)
        node:=slot_at(nodes,i)
        node.covered=node.covering
        if node.covered || i<chunks {continue}
        node.covered=true
        for child in quad_children(q,i) {
            if child<0 {continue}
            under:=slot_at(nodes,child)
            if under==nil || under.visit!=node.visit || !under.covered {node.covered=false;break}
        }
    }
}

// The local box of chunk i: its region of the source, with the heights it
// reaches for a Heightfield.
chunk_box :: proc "contextless" (s:^Source,origin:[3]f32,i:int,heights:[2]f32) -> (low,high:[3]f32) {
    from,to,_:=chunk_region(s,chunk_coord(s,i))
    low=origin+[3]f32{f32(from.x),f32(from.y),f32(from.z)}*s.cell
    high=origin+[3]f32{f32(to.x),f32(to.y),f32(to.z)}*s.cell
    if s.kind==.Heightfield {low.y,high.y=heights.x,heights.y}
    return
}

// The chunks each terrain needs as chunks: those near its viewers when it
// streams, otherwise every one, within Terrain_Settings.chunks (resident_lod);
// and those under the brush of the editor. The walk looked at every chunk
// that may be one.
@(private)
resident_needed :: proc(resident:^Terrain_Resident,settings:Terrain_Settings,focus:=Terrain_Focus{}) {
    stream:=settings.resident_distance>0
    for &owner,o in resident.owners {
        place:=&resident.places[o]
        if place.s==nil {continue}
        s:=place.s
        chunks:=owner.quad.first[1]
        origin:=source_origin(s)
        for at in owner.visit {
            i:=int(at)
            if i>=chunks {continue}
            node:=slot_at(&owner.nodes,i)
            node.resident=(!owner.far || s.kind==.Heightfield) && (!stream || scene.resident(node.reach,node.resident))
            // The chunks under the brush of the editor.
            if focus.radius>0 && owner.source==focus.source {
                low,high:=chunk_box(s,origin,i,{})
                if focus_reaches(focus,low,high) {node.resident=true}
            }
        }
    }
}
