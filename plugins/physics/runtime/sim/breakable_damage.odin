package mirai_physics

import "core:math/linalg"
import "core:mem"
import "mirai:std/geom"

// How much of a region a point of the world is in.
@(private)
break_region_weight :: proc "contextless" (r:^Break_Region,point:Vec3) -> f32 {
    depth:=r.radius-length(point-r.point)
    if r.half_extents!={} {
        inside:=r.half_extents-linalg.abs(q_inv_rotate(r.rotation==0?QUAT_IDENTITY:q_normalize(r.rotation),point-r.point))
        depth=min(inside.x,inside.y,inside.z)
    }
    if !(depth>=0) {return 0}
    return r.blend>0?min(depth/r.blend,1):1
}

// Strains every breakable that `filter` meets in a region by `amount` m/s, body by body, so that the event of
// each body can travel in its frame: those that reached a bond are listed in world_events(w).breaks with the
// events of the last step. Debris and filter.ignore_body are left alone. Returns the bodies strained.
breakables_strain :: proc(w:^World,region:Break_Region,amount:f32,impulse:Vec3={},weaken:=false,filter:=QUERY_FILTER_DEFAULT) -> (strained:int) {
    s:=&w.breaking
    if !s.made || w.kept || w.breakable_count==0 {return}
    for &d,slot in w.breakables[:w.breakable_high] {
        if d.generation&1==0 || query_filter_response(filter,d.filter)==.Ignore {continue}
        // One event for each body, applied at once.
        mark:=break_mark(s)
        bodies:=0
        for piece:=d.piece_list;piece>=0;piece=w.pieces[piece].next {
            body:=shape_body(w,w.pieces[piece].shape)
            if body=={} || .Debris in w.pieces[piece].flags || body==filter.ignore_body || s.marks[body_slot(body)]==mark {continue}
            s.marks[body_slot(body)]=mark
            s.batched[bodies]={breakable=breakable_handle(w,i32(slot)),piece=piece,region=region,vector=impulse,strain=amount,kind=weaken?.Weaken:.Damage}
            bodies+=1
        }
        for event in break_strains(w,s.batched[:bodies]) {
            break_push(w,i32(slot),event)
            strained+=1
        }
    }
    return
}

// The breakable a body is of, and one of its pieces on that body; zero and -1 for any other body.
breakable_of :: proc(w:^World,body:Body_Handle) -> (h:Breakable_Handle,piece:i32) {
    b,_:=body_read(w,body)
    if b==nil || !w.breaking.made || w.kept {return {},-1}
    for shape:=b.shape_list;shape>=0;shape=w.shapes[shape].next {
        tag:=w.shapes[shape].tag
        if tag==0 || tag-1>=u32(w.piece_high) || w.pieces[tag-1].shape!=shape_handle(w,shape) {continue}
        return breakable_handle(w,w.pieces[tag-1].breakable),i32(tag-1)
    }
    return {},-1
}

@(private)
break_source_valid :: proc(desc:Breakable_Desc,source:^geom.Fracture) -> bool {
    count:=len(source.pieces)
    if len(desc.piece_anchors)!=0 && len(desc.piece_anchors)!=count || len(desc.bond_strength)!=0 && len(desc.bond_strength)!=len(source.connections) {return false}
    for piece in source.pieces {
        if u64(piece.first_vertex)+u64(piece.vertex_count)>u64(len(source.mesh.positions)) || u64(piece.first_index)+u64(piece.index_count)>u64(len(source.mesh.indices)) {return false}
        if u64(piece.first_index/3)+u64(piece.index_count/3)>u64(len(source.mesh.materials)) ||
           len(source.mesh.normals)>0 && u64(piece.first_vertex)+u64(piece.vertex_count)>u64(len(source.mesh.normals)) ||
           len(source.mesh.uvs)>0 && u64(piece.first_vertex)+u64(piece.vertex_count)>u64(len(source.mesh.uvs)) ||
           len(source.mesh.colors)>0 && u64(piece.first_vertex)+u64(piece.vertex_count)>u64(len(source.mesh.colors)) {return false}
        for point in source.mesh.positions[piece.first_vertex:][:piece.vertex_count] {if !finite(point.x,point.y,point.z) {return false}}
        for index in source.mesh.indices[piece.first_index:][:piece.index_count] {if index>=piece.vertex_count {return false}}
    }
    for bond in source.connections {if bond.a>=bond.b || int(bond.b)>=count || !(bond.area>0) || !finite(bond.area) {return false}}
    for strength in desc.bond_strength {if strength<0 || !finite(strength) {return false}}
    return true
}

// A crack runs along the bonds: the strain a bond that broke had left over, times the brittleness of its
// breakable, goes to the unbroken bonds of its two pieces by their area, in waves until none breaks. What is left
// over counts up to BOND_PASSES strengths of the bond: a bond that breaks takes its own strength off what goes on,
// so a hit far beyond the strength breaks around where it lands and not the whole breakable. The bonds
// that broke are breaking.ids[:broken], in the order they broke; those that break here follow them. Each bond
// breaks once, so the waves end. It walks the links of the pieces a wave reaches (links_build), not every bond.
@(private)
break_propagate :: proc(w:^World,index:i32,broken:int) {
    d:=&w.breakables[index]
    s:=&w.breaking
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {s.spread[slot]={}}
    first,last:=0,broken
    for first<last {
        // The area of the unbroken bonds of each piece the wave reaches, once.
        for encoded in s.ids[first:last] {
            c:=&w.bonds[encoded]
            for end in ([2]i32{c.a,c.b}) {
                if s.spread[end].x!=0 {continue}
                area:f32
                for link in piece_links(s,end) {
                    if .Broken not_in w.bonds[link].flags {area+=w.bonds[link].area}
                }
                s.spread[end].x=area>0?area:-1
            }
        }
        for encoded in s.ids[first:last] {
            c:=&w.bonds[encoded]
            area:=max(s.spread[c.a].x,0)+max(s.spread[c.b].x,0)
            if !(area>0) {continue}
            strength:=bond_strength(d,c)
            per_area:=d.brittleness*min(c.strain-strength,BOND_PASSES*strength)/area
            s.spread[c.a].y+=per_area
            s.spread[c.b].y+=per_area
        }
        s.bond_mark+=1
        if s.bond_mark==0 {
            mem.zero_slice(s.bond_marks)
            s.bond_mark=1
        }
        wave:=last
        for encoded in s.ids[first:wave] {
            ends:=[2]i32{w.bonds[encoded].a,w.bonds[encoded].b}
            for end in ends {
                for link in piece_links(s,end) {
                    c:=&w.bonds[link]
                    if .Broken in c.flags || s.bond_marks[link]==s.bond_mark {continue}
                    s.bond_marks[link]=s.bond_mark
                    arriving:=c.area*(s.spread[c.a].y+s.spread[c.b].y)
                    if !(arriving>0) || !bond_strain(d,c,arriving) {continue}
                    s.ids[last]=u32(link)
                    last+=1
                }
            }
        }
        for encoded in s.ids[first:wave] {
            s.spread[w.bonds[encoded].a]={}
            s.spread[w.bonds[encoded].b]={}
        }
        first=wave
    }
}

@(private)
break_remove_body :: proc(w:^World,index,piece_slot:i32) -> bool {
    body:=piece_body(w,index,piece_slot)
    if body=={} || w.pieces[piece_slot].group==0 {return false}
    cosmetic:=.Debris in w.pieces[piece_slot].flags
    d:=&w.breakables[index]
    break_bodies(w,d)
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        if w.breaking.body[slot]==body {piece_remove(w,slot)}
    }
    if cosmetic {return true}
    for slot:=d.bond_list;slot>=0;slot=w.bonds[slot].next {
        c:=&w.bonds[slot]
        if w.pieces[c.a].shape=={} || w.pieces[c.b].shape=={} {c.flags+={.Broken}}
    }
    return true
}
