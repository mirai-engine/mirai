package terrain

import "base:intrinsics"
import "core:math/linalg"
import "core:slice"
import "mirai:core"
import "mirai:std/base"
import mm "mirai:std/math"
import phys "plugins:physics/runtime"

// The ground of the terrains of a world, for core.Ground_Queries: the probe
// reads the terrains as they are placed, and terrain_update pushes where each
// terrain comes, goes, moves, shows another source, its samples change (an
// edit, a page that comes: only the columns over them) or a stroke of the
// editor is held, and where its collision loads or goes. Far from every
// viewer, where the pages of a source are not in memory, a Heightfield
// answers from its coarse grid and a Volume answers Unloaded until the page
// that comes announces its columns.
// Another epoch of Terrain_Data (a swap, a scene loaded) starts its views
// anew, and with them every terrain is announced: they point into the sources
// of the Terrain_Data they were made from, so a swap of the world does not
// move them. A copy of the world has the ground of the one it copies, and what
// read it there: its views wait without a source for the first update, which
// announces only what differs.
@(storage)
Terrain_Ground :: struct {
    cover:[dynamic]Ground_Record,
    views:[dynamic]Ground_View,
    spacing:f32,
    seen:[2]core.Seen,    // of Terrain and World_Transform
    data:u64 `mirai:"transient"`,  // terrain_data_change when it last looked
    marks:u64 `mirai:"transient"`, // Terrain_Resident.marks when unloaded boxes were last made
    stroke:Terrain_Focus, // the stroke held, its center and radius left out; zero: none
    unloaded:[dynamic]mm.Aabb,
    copied:bool `mirai:"transient"`, // its views are those of the world it was copied from
}

terrain_ground_copy :: proc(dst,src:^Terrain_Ground) -> bool {
    if dst==src {return true}
    if reserve(&dst.views,len(src.views))!=nil || reserve(&dst.unloaded,len(src.unloaded))!=nil {return false}
    if reserve(&dst.cover,len(src.cover))!=nil {return false}
    coverage_clear(dst)
    append(&dst.cover,..src.cover[:])
    for r in dst.cover {if r.geometry!=nil {intrinsics.atomic_add(&r.geometry.holders,1)}}
    clear(&dst.views)
    append(&dst.views,..src.views[:])
    for &view in dst.views {view.source=nil}
    clear(&dst.unloaded)
    append(&dst.unloaded,..src.unloaded[:])
    dst.spacing,dst.seen,dst.data,dst.marks=src.spacing,{},0,0
    dst.stroke,dst.copied=src.stroke,true
    return true
}

terrain_ground_free :: proc(g:^Terrain_Ground) {
    coverage_clear(g)
    delete(g.cover)
    delete(g.views)
    delete(g.unloaded)
    g^={}
}

// Where the ground of a source changed: regions of its samples, each with the
// change of the source that marked it. When they do not fit, a new region
// joins the one it widens least.
GROUND_MARKS :: 32
Ground_Marks :: struct {
    regions:[GROUND_MARKS]Ground_Mark,
    count:int,
}
Ground_Mark :: struct {change:u32,low,high:[3]int}

// The samples around a changed one whose probe reads it: the normals of the
// layer rule at the samples of the cell under a line.
PROBE_REACH :: LAYER_RULE_SAMPLES+1

// The inclusive region of samples low..high of a source changed what its
// probe answers.
@(private)
data_ground_mark :: proc "contextless" (entry:^Data_Source,low,high:[3]int) {
    m:=&entry.ground
    if m.count<GROUND_MARKS {
        m.regions[m.count]={entry.change,low,high}
        m.count+=1
        return
    }
    size :: proc "contextless" (low,high:[3]int) -> int {return (high.x-low.x+1)*(high.y-low.y+1)*(high.z-low.z+1)}
    best,grow:=0,max(int)
    for r,i in m.regions {
        if g:=size(linalg.min(r.low,low),linalg.max(r.high,high))-size(r.low,r.high);g<grow {best,grow=i,g}
    }
    r:=&m.regions[best]
    r.change,r.low,r.high=entry.change,linalg.min(r.low,low),linalg.max(r.high,high)
}

// A terrain as the probe reads it.
Ground_View :: struct {
    entity:core.Entity,
    id:base.Asset_Id,
    source:^Source,
    transform:mm.Transform,
    to_local,to_world:mm.Mat4,
    low,high:[3]f32, // of the source, in its space
    change:u32,      // of the source when it was last looked at
}

ground_query_open :: proc(w:core.World_Read) -> (core.Ground_Query,bool) {
    g:=core.world_storage_read_of(w,Terrain_Ground).ptr
    if g==nil {return {},false}
    return {user=g,probe=ground_probe,spacing=g.spacing,unloaded=g.unloaded[:]},true
}

// What the ground of the world is now, at the end of terrain_update, and
// where it changed.
@(private)
ground_update :: proc(g:^Terrain_Ground,resident:^Terrain_Resident,data:^Terrain_Data,terrains:^core.Table(Terrain,$A),worlds:^core.Table(core.World_Transform,.Read),focus:Terrain_Focus,queries:^core.Ground_Queries) {
    // A terrain that came, went or moved: the transforms of the rest do not count.
    placed:=core.touched(terrains,&g.seen[0])
    moved:=core.changes(worlds,&g.seen[1])
    for e in moved.gone {placed||=core.has(terrains,e)}
    for row:=0;!placed && moved.written && row<core.count(terrains);row+=1 {
        at:=core.row_of(worlds,core.entity_at(terrains,row))
        placed=at>=0 && core.changed(worlds,moved,at)
    }
    change:=terrain_data_change({data})
    edited:=change!=g.data
    // Another epoch: the sources the views point at went, and every terrain is announced.
    if change>>32!=g.data>>32 && !g.copied {
        clear(&g.views)
        clear(&g.unloaded)
    }
    g.data,g.copied=change,false
    if placed || edited {
        views:=make([dynamic]Ground_View,0,len(g.views),context.temp_allocator)
        g.spacing=0
        for row in 0..<core.count(terrains) {
            e:=core.entity_at(terrains,row)
            id:=core.at(terrains,row).source
            entry:=data_find(data,id)
            world,placed:=core.get(worlds,e)
            if entry==nil || !placed || !source_valid(entry.source.info) {continue}
            to_local,inverted:=mm.transform_inverse_matrix(world.transform)
            if !inverted {continue}
            s:=&entry.source
            low,high:=source_box(s,{},s.field.size-1)
            append(&views,Ground_View{e,id,s,world.transform,to_local,mm.transform_matrix(world.transform),low,high,entry.change})
            spacing:=s.cell*max(abs(world.transform.scale.x),abs(world.transform.scale.z))
            if g.spacing==0 || spacing<g.spacing {g.spacing=spacing}
        }
        // A terrain that comes, goes, moves or shows another source: all it covered and covers.
        same :: proc(a,b:Ground_View) -> bool {return a.entity==b.entity && a.id==b.id && a.transform==b.transform}
        for &old in g.views {
            kept:=false
            for now in views {kept||=same(old,now)}
            if !kept {ground_change(&queries.changed,&old,old.low,old.high)}
        }
        for &now in views {
            old:^Ground_View
            for &seen in g.views {if same(seen,now) {old=&seen;break}}
            if old==nil {ground_change(&queries.changed,&now,now.low,now.high);continue}
            if old.change==now.change {continue}
            // A source let go and read again starts its changes anew: all of it.
            if now.change<old.change {ground_change(&queries.changed,&now,now.low,now.high);continue}
            entry:=data_find(data,now.id)
            for mark in entry.ground.regions[:entry.ground.count] {
                if mark.change<=old.change {continue}
                // The whole column: a line down reaches another surface where one came or went.
                s:=now.source
                last:=[3]int{int(s.samples.x)-1,int(s.samples.y)-1,int(s.samples.z)-1}
                low,high:=source_box(s,{max(mark.low.x-PROBE_REACH,0),0,max(mark.low.z-PROBE_REACH,0)},{min(mark.high.x+PROBE_REACH,last.x),last.y,min(mark.high.z+PROBE_REACH,last.z)})
                ground_change(&queries.changed,&now,low,high)
            }
        }
        clear(&g.views)
        append(&g.views,..views[:])
        // Every view took the change of its source: what was marked is announced.
        for &entry in data.entries {entry.ground.count=0}
    }
    stroke:=focus.stroke?focus:{}
    stroke.center,stroke.radius={},0
    if stroke!=g.stroke {
        for &view in g.views {
            for held in ([2]Terrain_Focus{g.stroke,stroke}) {
                if held.stroke && held.source==view.id {ground_change(&queries.changed,&view,{held.low.x,-HEIGHT_LIMIT,held.low.y},{held.high.x,HEIGHT_LIMIT,held.high.y})}
            }
        }
        g.stroke=stroke
    }
    if placed || edited || resident.marks!=g.marks {
        g.marks=resident.marks
        ground_unloaded(g,resident,data,worlds,&queries.unloaded)
    }
}

// A box of the space of a view that changed.
@(private)
ground_change :: proc(changed:^core.Events(mm.Aabb),view:^Ground_View,low,high:[3]f32) {
    core.push(changed,mm.aabb_transform({low,high},view.to_world))
}

// Reads each terrain only for lines that may meet it: a box around all of
// them first tells whether any does.
@(private)
ground_probe :: proc(user:rawptr,origins:[][3]f32,down:[3]f32,hits:[]core.Ground_Hit,found:[]core.Ground_Found) {
    finite :: proc "contextless" (p:[3]f32) -> bool {return abs(p.x)<max(f32) && abs(p.y)<max(f32) && abs(p.z)<max(f32)}
    g:=cast(^Terrain_Ground)user
    count:=min(len(origins),len(hits),len(found))
    box:=mm.AABB_EMPTY
    for origin,k in origins[:count] {
        hits[k],found[k]={},.None
        if finite(origin) {box=mm.aabb_add_point(box,origin)}
    }
    up:=-linalg.normalize0(down)
    if up=={} || linalg.is_nan(up.x) || mm.aabb_is_empty(box) {return}
    for &view in g.views {
        if view.source==nil {continue}
        d:=linalg.normalize0((view.to_local*[4]f32{-up.x,-up.y,-up.z,0}).xyz)
        low,high:=origins_box(view.to_local,box)
        if _,_,met:=view_span(&view,low,high,d);!met {continue}
        for origin,k in origins[:count] {
            if !finite(origin) {continue}
            hit,state:=view_probe(g,&view,mm.mat4_point(view.to_local,origin),d)
            if state==.Ground {
                if found[k]!=.Ground || linalg.dot(hit.point,up)>linalg.dot(hits[k].point,up) {hits[k],found[k]=hit,.Ground}
            } else if found[k]==.None || found[k]==.Empty && state==.Unloaded {found[k]=state}
        }
    }
}

// The bounds of mat4_point of the points of a box. Each row adds in the order
// mat4_point does, from the corners that take it lowest and highest, so
// rounding leaves no point out.
@(private)
origins_box :: proc "contextless" (m:mm.Mat4,box:mm.Aabb) -> (low,high:[3]f32) {
    for row in 0..<3 {
        a,b:=box.min,box.max
        for axis in 0..<3 {if m[row,axis]<0 {a[axis],b[axis]=b[axis],a[axis]}}
        low[row]=mm.mat4_point(m,a)[row]
        high[row]=mm.mat4_point(m,b)[row]
    }
    return
}

// Where lines along d enter and leave the box of a view, from origins between
// first and last in its space: exact for one origin, and for more no later
// and no sooner than any of them, rounding included. met: false when none
// meets the box.
@(private)
view_span :: proc "contextless" (view:^Ground_View,first,last,d:[3]f32) -> (near,far:f32,met:bool) {
    near,far=-max(f32),max(f32)
    for axis in 0..<3 {
        if abs(d[axis])<1e-6 {
            if !(last[axis]>=view.low[axis] && first[axis]<=view.high[axis]) {return}
            continue
        }
        a,b:=(view.low[axis]-last[axis])/d[axis],(view.high[axis]-first[axis])/d[axis]
        near,far=max(near,min(a,b)),min(far,max(a,b))
    }
    return near,far,near<=far
}

// The ground of one terrain along the line through o along d, both in its
// space, from above it.
@(private)
view_probe :: proc(g:^Terrain_Ground,view:^Ground_View,o,d:[3]f32) -> (hit:core.Ground_Hit,found:core.Ground_Found) {
    s:=view.source
    near,far,met:=view_span(view,o,o,d)
    if !met {return}
    origin_s:=source_origin(s)
    middle:=(o+d*((near+far)*0.5)-origin_s)/s.cell
    c,r:=clamp(int(middle.x),0,int(s.samples.x)-2),clamp(int(middle.z),0,int(s.samples.z)-2)
    if g.stroke.stroke && g.stroke.source==view.id && middle.x*s.cell+origin_s.x>=g.stroke.low.x && middle.x*s.cell+origin_s.x<=g.stroke.high.x && middle.z*s.cell+origin_s.z>=g.stroke.low.y && middle.z*s.cell+origin_s.z<=g.stroke.high.y {return {},.Empty}
    local,normal:[3]f32
    weights:Layer_Mix
    if s.kind==.Heightfield && d.y< -0.9999 {
        // Straight down a Heightfield: from its coarse grid where its pages are not in memory.
        held:=cell_held(s,c,r)
        if held && source_hole(s,c,r) {return {},.Empty}
        if held {
            local={o.x,source_height(s,o.x,o.z),o.z}
            normal=heightfield_normal(s,int(middle.x+0.5),int(middle.z+0.5),1)
            weights=shown_weights(s,local,normal)
        } else {
            height,coarse_normal,shown,known:=source_coarse_at(s,o.x,o.z)
            if !known {return {},.Empty}
            local,normal,weights={o.x,height,o.z},coarse_normal,shown
        }
    } else {
        ok:bool
        local,normal,ok=source_ray(s,o+d*(near-s.cell),d)
        if !ok {
            held:=source_region_held(s,{c,0,r},{c+1,int(s.samples.y)-1,r+1})
            return {},held?.Empty:.Unloaded
        }
        normal=linalg.normalize0(normal)
        if linalg.dot(normal,d)>0 {normal=-normal}
        weights=shown_weights(s,local,normal)
    }
    hit.point=mm.mat4_point(view.to_world,local)
    hit.normal=linalg.normalize0((view.to_world*[4]f32{normal.x,normal.y,normal.z,0}).xyz)
    hit.weights,hit.layers=layers_dominant(s,weights)
    return hit,.Ground
}

// The weights of the layers a source shows at a point of its surface, in its
// space: those painted with its automatic layers over them, at the slope and
// height there. A Heightfield as its pieces show it: bilinear between the
// weights of the four samples around, each with the rule at the slope and the
// height of its own, as its maps hold them.
shown_weights :: proc "contextless" (s:^Source,local,normal:[3]f32) -> Layer_Mix {
    count:=int(s.layer_count)
    if s.kind!=.Heightfield {
        return weights_float(weights_quantize(layers_vertex(s,source_weights_at(s,local),normal,local.y),count))
    }
    at :: proc "contextless" (s:^Source,x,z,count:int) -> Layer_Mix {
        p:=source_point(s,{x,0,z})
        return weights_float(weights_quantize(layers_vertex(s,weights_float(grid_get(&s.weights,x,z)),heightfield_normal(s,x,z,LAYER_RULE_SAMPLES),p.y),count))
    }
    origin:=source_origin(s)
    column,row:=clamp((local.x-origin.x)/s.cell,0,f32(s.samples.x-1)),clamp((local.z-origin.z)/s.cell,0,f32(s.samples.z-1))
    c,r:=min(int(column),int(s.samples.x)-2),min(int(row),int(s.samples.z)-2)
    u,v:=column-f32(c),row-f32(r)
    a,b:=at(s,c,r,count),at(s,c+1,r,count)
    d,e:=at(s,c,r+1,count),at(s,c+1,r+1,count)
    return (a*(1-u)+b*u)*(1-v)+(d*(1-u)+e*u)*v
}

// Where the collision of the terrains is not loaded, for navigation: the
// chunks of each solid terrain that nothing collides for now, neither they
// nor a node above them (beyond Terrain_Settings.collision_distance, or
// waiting for a slot), in runs along x, as boxes of the world. A chunk that
// holds no surface has nothing to load. Made again when the terrains, their
// places or their sources change, or an owner or a node that collides comes,
// goes or turns empty or not (Terrain_Resident.marks), and not for any other
// collider of the World; where it changed is pushed.
@(private)
ground_unloaded :: proc(g:^Terrain_Ground,resident:^Terrain_Resident,data:^Terrain_Data,worlds:^core.Table(core.World_Transform,.Read),unloaded:^core.Events(mm.Aabb)) {
    before:=slice.clone(g.unloaded[:],context.temp_allocator)
    clear(&g.unloaded)
    for &owner in resident.owners {
        if !owner.solid {continue}
        entry:=data_find(data,owner.source)
        shown:=resident_source_find(resident,owner.source,owner.entity)
        world,placed:=core.get(worlds,owner.entity)
        if entry==nil || shown==nil || !placed || owner.quad!=shown.quad {continue}
        unloaded_runs(&g.unloaded,&entry.source,shown,&owner,world.transform)
    }
    if slice.equal(before,g.unloaded[:]) {return}
    box:=mm.AABB_EMPTY
    for boxes in ([2][]mm.Aabb{before,g.unloaded[:]}) {for b in boxes {box=mm.aabb_merge(box,b)}}
    core.push(unloaded,box)
}

// The runs along x of the chunks of an owner whose collision is not loaded.
@(private)
unloaded_runs :: proc(out:^[dynamic]mm.Aabb,s:^Source,shown:^Resident_Source,owner:^Resident_Owner,placed:mm.Transform) {
    n:=chunk_counts(s)
    origin:=source_origin(s)
    m:=mm.transform_matrix(placed)
    loaded :: proc(shown:^Resident_Source,owner:^Resident_Owner,i:int) -> bool {
        // It collides by itself or within a node above it, whatever shows there.
        return i<shown.grounds.count && ground_covers(shown,&owner.quad,i)
    }
    for z in 0..<n.z {
        for y in 0..<n.y {
            for x:=0;x<n.x; {
                if loaded(shown,owner,chunk_index(s,{i32(x),i32(y),i32(z)})) {x+=1;continue}
                first:=x
                for x<n.x && !loaded(shown,owner,chunk_index(s,{i32(x),i32(y),i32(z)})) {x+=1}
                // A heightfield chunk reaches every height its ground may take.
                low,_:=chunk_box(s,origin,chunk_index(s,{i32(first),i32(y),i32(z)}),{-1e4,1e4})
                _,high:=chunk_box(s,origin,chunk_index(s,{i32(x-1),i32(y),i32(z)}),{-1e4,1e4})
                box:=mm.aabb_transform({low,high},m)
                if linalg.is_nan(box.min.x) {continue}
                append(out,box)
            }
        }
    }
}
