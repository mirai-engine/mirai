package mirai_physics

import "mirai:std/geom"
import math "mirai:std/math"

// What a breakable has become, as data small enough to send: the cuts by their plane, the body and the
// flags of every piece, and every bond. No geometry: whoever reads it made the same breakable
// from the same description and repeats the cuts. Pieces and bonds are named by their place in the
// lists of the breakable, which is the same wherever the same events were applied. Where its bodies are
// travels apart, by group (Breakable_Pose), so that a recording of it keeps a state only when it changes.

// Where a body of a breakable is and how it moves, named by its group (Piece_Info.group).
Breakable_Pose :: struct {
    rotation:Quat,       // zero means identity
    position:Vec3,
    group:u32,
    linear,angular:Vec3, // m/s of its center of mass, rad/s
    remaining:u32,       // steps until its pieces expire; max: never, or as they are
}

// Packed records can start at any byte in a journal. A cut creates two consecutive
// pieces, front first. Its plane and parent are shared. Bond centers are inherited
// unchanged from the two original pieces, even through repeated cuts.
@(private) BREAK_STATE_FORMAT :: u32(0x024b5242) // BRK, version 2
@(private) BOND_BROKEN :: u32(1<<31) // piece ordinals fit in a nonnegative i32
@(private) Break_State_Header :: struct #packed {format,pieces,connections,original,revision:u32}
@(private) Break_State_Piece :: struct #packed {remaining:u64,group:u32,flags:Piece_Flags}
@(private) Break_State_Cut :: struct #packed {parent:i32,normal:Vec3,offset:f32}
@(private) Break_State_Bond :: struct #packed {a,b:u32,area,strain,strength:f32}
#assert(size_of(Break_State_Header)==20 && size_of(Break_State_Piece)==16)
#assert(size_of(Break_State_Cut)==20 && size_of(Break_State_Bond)==20)

@(private)
state_bytes :: proc(header:Break_State_Header) -> int {
    return size_of(Break_State_Header)+int(header.pieces)*size_of(Break_State_Piece)+
        (int(header.pieces)-int(header.original))/2*size_of(Break_State_Cut)+
        int(header.connections)*size_of(Break_State_Bond)
}

@(private)
state_records :: proc(data:[]u8,h:Break_State_Header) -> (
    pieces:[]Break_State_Piece,cuts:[]Break_State_Cut,bonds:[]Break_State_Bond,
) {
    at:=size_of(Break_State_Header)
    pieces=([^]Break_State_Piece)(raw_data(data[at:]))[:h.pieces]
    at+=len(pieces)*size_of(Break_State_Piece)
    cuts=([^]Break_State_Cut)(raw_data(data[at:]))[:(h.pieces-h.original)/2]
    at+=len(cuts)*size_of(Break_State_Cut)
    bonds=([^]Break_State_Bond)(raw_data(data[at:]))[:h.connections]
    return
}

@(private)
state_header :: proc(w:^World,d:^Breakable) -> (header:Break_State_Header) {
    header={BREAK_STATE_FORMAT,u32(d.piece_count),u32(d.bond_count),0,d.revision}
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        if w.piece_origins[slot].parent>=0 {break}
        header.original+=1
    }
    return
}

// Counts every group that left, every cut and every piece removed: whoever mirrors the pieces of the
// breakable looks at them again when it changes. Zero while it is as created.
breakable_revision :: proc(w:^World,h:Breakable_Handle) -> u32 {
    d,_:=breakable_read(w,h)
    return d!=nil?d.revision:0
}

// Cuts the hull of a piece by a plane of its frame into two new pieces, the one in front first, which
// are not in the list of the breakable nor on a body yet. False, with nothing made, when a side has no
// volume or a capacity runs out. It builds them with the scratch of the cuts, which a repeated cut
// finds as large as it needs.
@(private)
piece_cut :: proc(w:^World,index,current:i32,n:Vec3,offset:f32) -> (halves:[2]i32,ok:bool) {
    halves={-1,-1}
    hull:=hull_get(w,w.pieces[current].hull)
    if hull==nil {return}
    buffers:=&w.breaking.buffers
    hull_to_mesh(hull,&buffers[0])
    result,error:=geom.mesh_slice(&w.breaking.slicer,geom.mesh_buffer_view(&buffers[0]),geom.Plane{n,offset},&buffers[1],&buffers[2])
    if error!=.None || result.front.triangles==0 || result.back.triangles==0 {return}
    halves[0]=piece_build(w,index,buffers[1].positions[:])
    if halves[0]<0 {return}
    halves[1]=piece_build(w,index,buffers[2].positions[:])
    if halves[1]<0 {
        piece_release(w,halves[0])
        halves[0]=-1
        return
    }
    for half,k in halves {
        w.piece_origins[half]={source=-1,parent=current,plane=n,offset=offset,front=k==0}
        w.pieces[half].group=w.pieces[current].group
        w.pieces[half].expire=w.pieces[current].expire
    }
    return halves,true
}

// Place of each piece in the list of its breakable, into the scratch.
@(private)
piece_ordinals :: proc(w:^World,d:^Breakable) -> []i32 {
    ordinals:=w.breaking.parent
    ordinal:i32
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        ordinals[slot]=ordinal
        ordinal+=1
    }
    return ordinals
}

// Hash of what the breakable has become: the body and the flags of every piece and which bonds
// are broken. Two worlds that applied the same events to equal breakables give the same; strains and
// poses are left out, and so is whether a piece of debris expired, which each world decides.
breakable_check :: proc(w:^World,h:Breakable_Handle) -> u32 {
    d,_:=breakable_read(w,h)
    if d==nil {return 0}
    mix :: #force_inline proc "contextless" (hash:^u32,value:u32) {hash^ = (hash^~value)*16777619}
    ordinals:=piece_ordinals(w,d)
    hash:=u32(2166136261)
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        piece:=&w.pieces[slot]
        flags:=piece.flags
        if .Debris in flags {flags-={.Gone}}
        mix(&hash,piece.group)
        mix(&hash,transmute(u32)flags)
    }
    for slot:=d.bond_list;slot>=0;slot=w.bonds[slot].next {
        c:=&w.bonds[slot]
        mix(&hash,u32(ordinals[c.a])<<16|u32(ordinals[c.b]))
        mix(&hash,transmute(u32)c.flags)
    }
    return hash
}

// Bytes breakable_state_write needs now.
breakable_state_size :: proc(w:^World,h:Breakable_Handle) -> int {
    d,_:=breakable_read(w,h)
    if d==nil {return 0}
    return state_bytes(state_header(w,d))
}

// Changes when what breakable_state_write writes changes, the passing of time aside: what a recording of
// the breakable writes again.
breakable_state_version :: proc(w:^World,h:Breakable_Handle) -> u32 {
    d,_:=breakable_read(w,h)
    return d!=nil?d.version:0
}

// Writes what the breakable has become since it was created: its cuts, the body and the flags of
// every piece and the strain of every bond. Debris is written as gone, since it is of each world, unless
// debris asks for it, as a recording of this world does. Returns the bytes written; zero when `out` is
// too small.
breakable_state_write :: proc(w:^World,h:Breakable_Handle,out:[]u8,debris:=false) -> int {
    d,_:=breakable_read(w,h)
    if d==nil {return 0}
    header:=state_header(w,d)
    size:=state_bytes(header)
    if len(out)<size {return 0}
    (^Break_State_Header)(raw_data(out))^=header
    pieces,cuts,bonds:=state_records(out,header)
    ordinals:=piece_ordinals(w,d)
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        piece:=&w.pieces[slot]
        origin:=w.piece_origins[slot]
        at:=ordinals[slot]
        remaining:=piece.expire==max(u64)?max(u64):piece.expire>w.tick?piece.expire-w.tick:0
        flags:=piece.flags
        if !shape_valid(w,piece.shape) || .Debris in flags && !debris {flags+={.Gone}}
        pieces[at]={remaining,piece.group,flags}
        if origin.parent>=0 && origin.front {
            cuts[(at-i32(header.original))/2]={ordinals[origin.parent],origin.plane,origin.offset}
        }
    }
    at:=0
    for slot:=d.bond_list;slot>=0;slot=w.bonds[slot].next {
        c:=&w.bonds[slot]
        a:=u32(ordinals[c.a])
        if .Broken in c.flags {a|=BOND_BROKEN}
        bonds[at]={a,u32(ordinals[c.b]),c.area,c.strain,c.strength}
        at+=1
    }
    return size
}

// Makes a breakable made from the same description as another one what breakable_state_write described
// of that one, in place: the same cuts, pieces gone, groups, bonds and strains. The cuts both share stay
// and the others are undone; the body of a group both have stays where it is, with its velocity, and a
// group it lacks starts in the frame of the breakable, at rest: whoever wrote the state says where its
// bodies are (breakable_poses_apply). Only repeating a cut allocates, and not even that when the hull
// slots it builds over hold hulls of the same size, as going back and forth through a cut finds them, and
// the scratch of the cuts is as large as it needs. Pool capacity failures leave the
// destination unchanged. A geometry failure while rebuilding a cut requires destruction.
breakable_state_apply :: proc(
    w:^World,h:Breakable_Handle,state:[]u8,capacity:^Break_Capacities=nil,
) -> bool {
    if capacity!=nil {capacity^={}}
    d,index:=breakable_read(w,h)
    if d==nil || len(state)<size_of(Break_State_Header) {return false}
    header:=(^Break_State_Header)(raw_data(state))^
    pieces,original,connections:=int(header.pieces),int(header.original),int(header.connections)
    if header.format!=BREAK_STATE_FORMAT || original!=int(state_header(w,d).original) ||
       pieces<original || (pieces-original)%2!=0 || len(state)!=state_bytes(header) {return false}
    s:=&w.breaking
    refused:Break_Capacities
    defer if refused!={} {
        w.stats.breakable_capacity_exhausted+=1
        s.refused[index]+=refused
        if capacity!=nil {capacity^=refused}
    }
    count:=int(d.piece_count)
    if int(w.piece_count)-count+pieces>len(w.pieces) {refused+={.Pieces}}
    if int(w.bond_count-d.bond_count)+connections>len(w.bonds) {refused+={.Bonds}}
    if refused!={} {return false}
    records,cuts,bonds:=state_records(state,header)
    for bond in bonds {
        if bond.a&~BOND_BROKEN>=header.pieces || bond.b>=header.pieces ||
           !finite(bond.area,bond.strain,bond.strength) ||
           bond.area<0 || bond.strain<0 || bond.strength<0 {return false}
    }
    slots,roots:=s.source,s.group
    live,attached:=0,0
    for record in records {
        if record.flags-{.Anchor,.Debris,.Gone}!={} {return false}
        live+=int(.Gone not_in record.flags)
    }
    at:=0
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        slots[at]=slot
        roots[at]=slot
        attached+=int(shape_valid(w,w.pieces[slot].shape))
        at+=1
    }
    keep:=original
    for cut,k in cuts {
        first:=original+2*k
        if cut.parent<0 || int(cut.parent)>=first || .Gone not_in records[cut.parent].flags ||
           !finite(cut.offset,cut.normal.x,cut.normal.y,cut.normal.z) {return false}
        roots[first],roots[first+1]=roots[cut.parent],roots[cut.parent]
        if keep!=first || first>=count {continue}
        origin:=w.piece_origins[slots[first]]
        if origin.parent==slots[cut.parent] && origin.plane==cut.normal && origin.offset==cut.offset {
            keep+=2
        }
    }
    // Released slots are reused first, in list order. A hull referenced by
    // another shape cannot be rebuilt even after its own piece detaches.
    extra:=0
    for slot in slots[keep:min(count,pieces)] {
        piece:=w.pieces[slot]
        hull,_:=hull_slot(w,w.piece_hulls[slot])
        if hull==nil || int(hull.refs)>int(shape_valid(w,piece.shape)) {extra+=1}
    }
    if !piece_hulls_available(w,max(0,pieces-count),extra) {refused+={.Hulls}}
    stats:=world_stats(w)
    if stats.shapes-attached+live>w.desc.shape_capacity {refused+={.Shapes}}
    // The bodies it has, by group, and each group of the state once with the body it keeps: the one of
    // that group, of the same kind.
    break_bodies(w,d)
    ids,bodies:=s.ids,s.made_body
    have:=0
    for at in 0..<count {
        body:=s.body[slots[at]]
        group:=w.pieces[slots[at]].group
        if body=={} || body==d.body {continue}
        known:=false
        for id in ids[:have] {known||=id==group}
        if !known {ids[have],bodies[have]=group,body;have+=1}
    }
    wanted,to:=s.parent,s.from
    groups:=0
    mark:=break_mark(s)
    for record in records {
        if .Gone in record.flags || record.group==0 {continue}
        known:=false
        for group in wanted[:groups] {known||=group==i32(record.group)}
        if known {continue}
        wanted[groups],to[groups]=i32(record.group),{}
        for id,k in ids[:have] {
            if id!=record.group || body_is_debris(w,bodies[k])!=(.Debris in record.flags) || s.marks[body_slot(bodies[k])]==mark {continue}
            to[groups]=bodies[k]
            s.marks[body_slot(bodies[k])]=mark
        }
        groups+=1
    }
    if stats.bodies-have+groups>w.desc.body_capacity {refused+={.Bodies}}
    if refused!={} {return false}
    breakable_stamp(w,index)
    defer break_settle(w)
    // The bodies of the groups it keeps no more go first, with their shapes, and so do the cuts it undoes.
    for body in bodies[:have] {
        if s.marks[body_slot(body)]!=mark {body_destroy(w,body)}
    }
    #reverse for slot in slots[keep:count] {
        piece_detach(w,slot)
        piece_release(w,slot)
    }
    if keep<count {
        d.piece_tail,d.piece_count=slots[keep-1],i32(keep)
        w.pieces[d.piece_tail].next=-1
    }
    for at:=keep;at<pieces;at+=2 {
        front:=cuts[(at-original)/2]
        parent:=slots[front.parent]
        if hull_get(w,w.pieces[parent].hull)==nil {return false}
        halves:=piece_cut(w,index,parent,front.normal,front.offset) or_return
        piece_detach(w,parent)
        for half,k in halves {
            piece_append(w,d,half)
            slots[at+k]=half
        }
    }
    // Release every obsolete shape before break_place can attach an earlier piece
    // that needs its slot. A group keeps its body if the state has one of its kind.
    xf:=body_transform(w,d.body)
    for record,at in records {
        slot:=slots[at]
        piece:=&w.pieces[slot]
        piece.group,piece.flags=record.group,record.flags
        piece.expire=record.remaining==max(u64)?max(u64):w.tick+min(record.remaining,max(u64)-w.tick)
        s.body[slot]={}
        if .Gone in record.flags {piece_detach(w,slot);continue}
        if hull_get(w,piece.hull)==nil {return false}
        s.body[slot]=d.body
        for group,k in wanted[:groups] {
            if group!=i32(record.group) {continue}
            if to[k]=={} {
                if to[k]=break_body_create(w,d,xf,.Debris in record.flags);to[k]=={} {
                    w.stats.breakable_capacity_exhausted+=1
                    s.refused[index]+={.Bodies}
                    return false
                }
            }
            s.body[slot]=to[k]
            break
        }
    }
    for slot:=d.bond_list;slot>=0; {
        next:=w.bonds[slot].next
        stamp(w,.Bonds,slot)
        w.bonds[slot]={next=w.bond_free}
        w.bond_free=slot
        w.bond_count-=1
        slot=next
    }
    d.bond_list,d.bond_tail,d.bond_count=-1,-1,0
    for bond in bonds {
        a,b:=bond.a&~BOND_BROKEN,bond.b
        flags:Bond_Flags
        if bond.a&BOND_BROKEN!=0 {flags+={.Broken}}
        center:=0.5*(w.pieces[roots[a]].center+w.pieces[roots[b]].center)
        bond_append(w,d,{a=slots[a],b=slots[b],flags=flags,area=bond.area,strain=bond.strain,
                         center=center,strength=bond.strength})
    }
    d.revision=header.revision
    d.version+=1
    return break_place(w,d)
}

// The pose of every body of the breakable, the one it was created as first, written to `out`; returns
// how many there are.
breakable_poses :: proc(w:^World,h:Breakable_Handle,out:[]Breakable_Pose) -> int {
    d,_:=breakable_read(w,h)
    if d==nil {return 0}
    s:=&w.breaking
    mark:=break_mark(s)
    s.marks[body_slot(d.body)]=mark
    pose :: proc(w:^World,body:Body_Handle,group:u32,remaining:u32) -> Breakable_Pose {
        xf:=body_transform(w,body)
        return {rotation=xf.q,position=xf.p,group=group,linear=body_linear_velocity(w,body),angular=body_angular_velocity(w,body),remaining=remaining}
    }
    if len(out)>0 {out[0]=pose(w,d.body,0,max(u32))}
    count:=1
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        piece:=&w.pieces[slot]
        body:=shape_body(w,piece.shape)
        if body=={} || s.marks[body_slot(body)]==mark {continue}
        s.marks[body_slot(body)]=mark
        if count<len(out) {
            remaining:=max(u32)
            if piece.expire!=max(u64) {remaining=u32(min(u64(max(u32)-1),piece.expire>w.tick?piece.expire-w.tick:0))}
            out[count]=pose(w,body,piece.group,remaining)
        }
        count+=1
    }
    return count
}

// Puts each body of the breakable where the pose of its group says, with its velocities, and the pieces
// of a group that expires that many steps from their end; a body without a pose, or static, stays as it
// is. hold keeps them there from now on: held (body_hold) at rest, taking no hits and not expiring, for
// the next poses to move them, as a replay of a recording of the breakable does; let go, they have their
// own type again, with the velocities of these poses, unless something else holds them. False, with
// nothing changed, for a value that is not finite.
breakable_poses_apply :: proc(w:^World,h:Breakable_Handle,poses:[]Breakable_Pose,hold:bool) -> bool {
    d,_:=breakable_get(w,h)
    if d==nil {return false}
    for p in poses {
        if !finite(p.position) || !finite(p.rotation) || !finite(p.linear,p.angular) {return false}
    }
    s:=&w.breaking
    if hold!=(.Held in d.flags) {
        break_hold(w,d,hold)
        if hold {d.flags+={.Held}} else {d.flags-={.Held}}
    }
    mark:=break_mark(s)
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        piece:=&w.pieces[slot]
        body:=shape_body(w,piece.shape)
        if body=={} {continue}
        at:=body_slot(body)
        if s.marks[at]!=mark {
            s.marks[at],s.keeper[at]=mark,-1
            for p,k in poses {
                if p.group==piece.group {s.keeper[at]=i32(k);break}
            }
            if k:=s.keeper[at];k>=0 && body_type(w,body)!=.Static {
                p:=poses[k]
                moving:=!hold && body_type(w,body)==body_own_type(w,body) // what else holds it keeps it at rest
                body_set_transform(w,body,p.position,p.rotation==0?QUAT_IDENTITY:p.rotation)
                body_set_velocity(w,body,moving?p.linear:{},moving?p.angular:{})
            }
        }
        if k:=s.keeper[at];k>=0 && piece.group!=0 && piece.expire!=max(u64) && poses[k].remaining!=max(u32) {
            piece.expire=w.tick+u64(poses[k].remaining)
        }
    }
    return true
}

// The poses between two lists of the poses of one breakable, at t from 0 (from) to 1 (to), into `out`: a
// group in both goes between them, and one in only one of them is where that one says. Returns how many
// there are.
breakable_poses_blend :: proc(from,to:[]Breakable_Pose,t:f32,out:[]Breakable_Pose) -> int {
    t:=t
    if !(t>0) {t=0} else if t>1 {t=1}
    count:=0
    for b in to {
        p:=b
        for a in from {
            if a.group!=b.group {continue}
            p.position=a.position+(b.position-a.position)*t
            p.rotation=math.quat_slerp(a.rotation==0?QUAT_IDENTITY:a.rotation,b.rotation==0?QUAT_IDENTITY:b.rotation,t)
            p.linear,p.angular=a.linear+(b.linear-a.linear)*t,a.angular+(b.angular-a.angular)*t
            if a.remaining==max(u32) || b.remaining==max(u32) {
                p.remaining=t<0.5?a.remaining:b.remaining
            } else {
                p.remaining=u32(f64(a.remaining)+(f64(b.remaining)-f64(a.remaining))*f64(t)+0.5)
            }
            break
        }
        if count<len(out) {out[count]=p}
        count+=1
    }
    for a in from {
        alone:=true
        for b in to {alone&&=a.group!=b.group}
        if !alone {continue}
        if count<len(out) {out[count]=a}
        count+=1
    }
    return count
}
