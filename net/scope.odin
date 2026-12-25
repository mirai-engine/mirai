package mirai_net

import "base:intrinsics"
import "core:math"
import "core:mem"
import "core:slice"
import "mirai:std/base"

// What each connection of a server sees, and in which order it is sent.
//
// Scope. An object is wanted by a connection according to its filter: always,
// only by its owner, by distance to the connection's view, or by none; of
// those, by the connections that have one of its groups and share one of its
// visibility bits, when it has any. An object with a parent follows its
// parent. Spatial objects update the grid only when their cell changes; those
// with a radius beyond a cell are in a list of their own that every view tests,
// so that one of them does not widen the cells a view looks in for the rest.
// One that is seen stays seen up to a margin beyond the view, and past it for a
// number of evaluations before its replica is destroyed.
//
// Priority. Every tick, each object with something to send to a connection
// adds its priority to an accumulator of that connection, more if the
// connection owns it or it is near the view. The highest accumulators are
// written until the byte budget of the tick runs out; being sent resets the
// accumulator, so nothing waits forever.

// The grid holds only the cells that have spatial objects, each the head of
// a list of its objects, so a lookup of an empty cell is short.
@(private)
cell_key :: #force_inline proc "contextless" (x,y,z:i32) -> u64 {
    return (u64(u32(x))&0x1fffff)<<43 | (u64(u32(y))&0x1fffff)<<22 | (u64(u32(z))&0x3fffff)
}

@(private)
grid_coordinate :: #force_inline proc "contextless" (position:f64,cell:f32) -> i32 {
    return i32(clamp(math.floor(position/f64(cell)),f64(min(i32)),f64(max(i32))))
}
@(private)
grid_position_key :: #force_inline proc "contextless" (position:[3]f32,cell:f32) -> u64 {
    return cell_key(grid_coordinate(f64(position.x),cell),grid_coordinate(f64(position.y),cell),grid_coordinate(f64(position.z),cell))
}

// Where a spatial object is found: in the list of its cell or, with a radius beyond a cell, in the one of large objects.
@(private)
Grid_Place :: enum u8 {None,Cell,Large}

@(private)
grid_mark :: #force_inline proc "contextless" (r:^Repl,o:int) {
    bitset_set(r.grid_dirty,o)
    r.grid_pending=true
}

@(private)
grid_remove :: proc(r:^Repl,o:int) {
    if r.grid_place[o]==.None {return}
    before,after:=r.grid_prev[o],r.grid_next[o]
    if before>=0 {
        r.grid_next[before]=after
    } else if r.grid_place[o]==.Large {
        r.grid_large=after
    } else if after>=0 {
        base.hash_map_set(&r.grid,r.grid_cell[o],after)
    } else {
        base.hash_map_remove(&r.grid,r.grid_cell[o])
    }
    if after>=0 {r.grid_prev[after]=before}
    r.grid_place[o],r.grid_prev[o],r.grid_next[o]=.None,-1,-1
}

@(private)
grid_update :: proc(h:^Host) {
    r:=&h.back.repl
    cell:=h.desc.replication.cell_size
    if r.grid_pending {
        for &word,index in r.grid_dirty {
            for rest:=word;rest!=0;rest&=rest-1 {
                o:=index*64+bitset_first(rest)
                r.grid_updates+=1
                if r.live[o]!=1 || r.filter[o]!=.Spatial {grid_remove(r,o);continue}
                place:Grid_Place=r.radius[o]>cell?.Large:.Cell
                key:=grid_position_key(r.position[o],cell)
                if r.grid_place[o]==place && (place==.Large || r.grid_cell[o]==key) {continue}
                grid_remove(r,o)
                head:=&r.grid_large
                if place==.Cell {
                    new_cell:bool
                    head,new_cell=base.hash_map_insert(&r.grid,key)
                    if head==nil {continue}
                    if new_cell {head^=-1}
                    r.max_radius=max(r.max_radius,r.radius[o])
                }
                r.grid_cell[o],r.grid_place[o],r.grid_next[o],r.grid_prev[o]=key,place,head^,-1
                if head^>=0 {r.grid_prev[head^]=i32(o)}
                head^=i32(o)
            }
            word=0
        }
        r.grid_pending=false
    }
    if r.radius_stale {
        r.max_radius=0
        for o in 0..<r.high {
            if r.grid_place[o]==.Cell {r.max_radius=max(r.max_radius,r.radius[o])}
        }
        r.radius_stale=false
    }
}

@(private) ORPHAN :: max(u32)

@(private)
parent_set :: proc(r:^Repl,o:int,parent:u32) {
    if old:=r.parent[o];old!=0 && old!=ORPHAN {
        link:=&r.child[old-1]
        for link^!=u32(o+1) {link=&r.next_child[link^-1]}
        link^=r.next_child[o]
    }
    r.parent[o],r.next_child[o]=parent,0
    if parent!=0 && parent!=ORPHAN {
        r.next_child[o],r.child[parent-1]=r.child[parent-1],u32(o+1)
    }
}

@(private)
scope_mark :: proc(r:^Repl,o:int) {
    if r.scope_dirty[o] {return}
    r.scope_dirty[o]=true
    r.changed[r.changed_count]=u32(o)
    r.changed_count+=1
}

// Expand changed subtrees once for all peers. Marking before traversal bounds cycles.
@(private)
scope_changes :: proc(r:^Repl) {
    for i:=0;i<r.changed_count;i+=1 {
        o:=r.changed[i]
        for child:=r.child[o];child!=0;child=r.next_child[child-1] {scope_mark(r,int(child-1))}
        special:=r.live[o]==1 && (r.filter[o]==.Owner || r.parent[o]!=0 || r.groups[o]!={} || r.visibility[o]!=0)
        slot:=r.special_slot[o]
        if special && slot==0 {
            r.special[r.special_count]=o
            r.special_count+=1
            r.special_slot[o]=u32(r.special_count)
        } else if !special && slot!=0 {
            r.special_count-=1
            moved:=r.special[r.special_count]
            r.special[slot-1]=moved
            r.special_slot[moved]=slot
            r.special_slot[o]=0
        }
    }
}

@(private)
scope_distance_squared :: #force_inline proc "contextless" (a,b:[3]f32) -> f64 {
    offset:=a-b
    squared:=offset.x*offset.x+offset.y*offset.y+offset.z*offset.z
    if squared<=max(f32) {return f64(squared)}
    x,y,z:=f64(a.x)-f64(b.x),f64(a.y)-f64(b.y),f64(a.z)-f64(b.z)
    return x*x+y*y+z*z
}
@(private)
view_reaches :: #force_inline proc "contextless" (r:^Repl,pr:^Peer_Repl,o:int) -> bool {
    reach:=f64(pr.view_radius)+f64(r.radius[o])
    return scope_distance_squared(r.position[o],pr.position)<=reach*reach
}

// Whether a connection has none of the groups of an object that has some.
@(private)
groups_lacks :: #force_inline proc "contextless" (pr:^Peer_Repl,groups:Groups) -> bool {
    if groups=={} {return false}
    for group in groups {
        if group!=0 && bitset_test(pr.groups,int(group)) {return false}
    }
    return true
}

// Whether a connection may not see an object for its groups or its visibility bits.
@(private)
scope_lacks :: #force_inline proc "contextless" (r:^Repl,pr:^Peer_Repl,o:int) -> bool {
    return r.visibility[o]!=0 && r.visibility[o]&pr.visibility==0 || groups_lacks(pr,r.groups[o])
}

// A child inherits its root's filter through every intervening visibility and group gate.
@(private)
scope_follows :: proc(r:^Repl,pr:^Peer_Repl,o:int,wanted:[]u64) -> bool {
    at:=o
    for _ in 0..<r.high {
        if r.live[at]!=1 || scope_lacks(r,pr,at) || r.parent[at]==ORPHAN {return false}
        if r.parent[at]==0 {return bitset_test(wanted,at)}
        at=int(r.parent[at]-1)
    }
    return false
}

@(private)
scope_lingers :: proc(r:^Repl,pr:^Peer_Repl,d:^Replication_Desc,o:int,age:bool) -> bool {
    if r.live[o]!=1 || r.filter[o]!=.Spatial || !pr.has_view {return false}
    reach:=(f64(pr.view_radius)+f64(r.radius[o]))*(1+f64(d.leave_margin))
    if scope_distance_squared(r.position[o],pr.position)<=reach*reach {pr.away[o]=0;return true}
    if !age {return true}
    if int(pr.away[o])+1>=d.hysteresis {return false}
    pr.away[o]+=1
    return true
}

@(private)
scope_incremental :: proc(h:^Host,p:^Peer,changed:[]u32) {
    r:=&h.back.repl
    pr:=&p.repl
    // Settle root filters before following them, independent of object slot order.
    for children in ([2]bool{false,true}) {
        for index in changed {
            o:=int(index)
            if (r.parent[o]!=0)!=children {continue}
            was:=bitset_test(pr.scope,o)
            inside:=false
            if !pr.held && r.live[o]==1 && !scope_lacks(r,pr,o) {
                if children {
                    inside=scope_follows(r,pr,o,pr.scope)
                } else {
                    switch r.filter[o] {
                    case .Always: inside=true
                    case .None:
                    case .Owner: inside=peer_owns(h,p,o)
                    case .Spatial:
                        inside=pr.has_view && (pr.everywhere || view_reaches(r,pr,o))
                        if inside {pr.away[o]=0}
                        else if was {inside=scope_lingers(r,pr,&h.desc.replication,o,false)}
                    }
                }
            }
            if was==inside {continue}
            if inside {bitset_set(pr.scope,o);pr.in_scope+=1}
            else {bitset_clear(pr.scope,o);pr.in_scope-=1}
            link_sync(h,p,o)
        }
    }
    p.stats.objects_in_scope=pr.in_scope
}

@(private)
scope_update :: proc(h:^Host,p:^Peer) {
    r:=&h.back.repl
    pr:=&p.repl
    d:=&h.desc.replication
    wanted:=r.wanted
    copy(wanted,r.always)
    if pr.has_view && pr.everywhere {
        for o in 0..<r.high {
            if r.live[o]==1 && r.filter[o]==.Spatial {bitset_set(wanted,o)}
        }
    } else if pr.has_view {
        cell:=d.cell_size
        reach:=f64(pr.view_radius)+f64(r.max_radius)
        x0,x1:=grid_coordinate(f64(pr.position.x)-reach,cell),grid_coordinate(f64(pr.position.x)+reach,cell)
        y0,y1:=grid_coordinate(f64(pr.position.y)-reach,cell),grid_coordinate(f64(pr.position.y)+reach,cell)
        z0,z1:=grid_coordinate(f64(pr.position.z)-reach,cell),grid_coordinate(f64(pr.position.z)+reach,cell)
        width,height,depth:=i64(x1)-i64(x0)+1,i64(y1)-i64(y0)+1,i64(z1)-i64(z0)+1
        // Past twice as many cells as objects, going over the objects is cheaper.
        cells:=i64(r.grid.capacity)*2
        if width>cells/height/depth {
            for o in 0..<r.high {
                if r.live[o]==1 && r.filter[o]==.Spatial && view_reaches(r,pr,o) {bitset_set(wanted,o)}
            }
        } else {
            for z in i64(z0)..=i64(z1) {
                for y in i64(y0)..=i64(y1) {
                    for x in i64(x0)..=i64(x1) {
                        head,found:=base.hash_map_get(&r.grid,cell_key(i32(x),i32(y),i32(z)))
                        if !found {continue}
                        for o:=head;o>=0;o=r.grid_next[o] {
                            if view_reaches(r,pr,int(o)) {bitset_set(wanted,int(o))}
                        }
                    }
                }
            }
            for o:=r.grid_large;o>=0;o=r.grid_next[o] {
                if view_reaches(r,pr,int(o)) {bitset_set(wanted,int(o))}
            }
        }
    }
    handle:=peer_handle(h,p)
    special:=r.special[:r.special_count]
    for index in special {
        o:=int(index)
        if r.live[o]!=1 {continue}
        inside:=bitset_test(wanted,o)
        #partial switch r.filter[o] {
        case .Owner:  inside=r.owner[o]==handle
        case .None:   inside=false
        }
        if inside {bitset_set(wanted,o)} else {bitset_clear(wanted,o)}
    }
    // Objects out of view linger before leaving: the count starts again whenever they come back.
    for &word,i in wanted {
        for rest:=word;rest!=0;rest&=rest-1 {pr.away[i*64+bitset_first(rest)]=0}
        for rest:=pr.scope[i]&~word;rest!=0;rest&=rest-1 {
            o:=i*64+bitset_first(rest)
            if scope_lingers(r,pr,d,o,true) {word|=1<<uint(o&63)}
        }
    }
    // An object of groups or of visibility bits the connection lacks is not seen, however near, nor what follows it.
    for index in special {
        o:=int(index)
        if scope_lacks(r,pr,o) {bitset_clear(wanted,o)}
    }
    for index in special {
        o:=int(index)
        if r.parent[o]==0 || r.live[o]!=1 {continue}
        if scope_follows(r,pr,o,wanted) {bitset_set(wanted,o)} else {bitset_clear(wanted,o)}
    }
    if pr.held {mem.zero_slice(wanted)}
    count:=0
    for word,i in wanted {
        changed:=word~pr.scope[i]
        pr.scope[i]=word
        count+=int(intrinsics.count_ones(word))
        for rest:=changed;rest!=0;rest&=rest-1 {link_sync(h,p,i*64+bitset_first(rest))}
    }
    pr.in_scope=u32(count)
    p.stats.objects_in_scope=u32(count)
}

// Once per tick with something to send, before any connection writes.
@(private)
repl_tick :: proc(h:^Host) {
    b:=&h.back
    r:=&b.repl
    if r.protocol==nil || !r.server {return}
    d:=&h.desc.replication
    if r.held>0 {
        for o in 0..<r.high {
            if r.holder[o]!=0 && r.live[o]==1 && i32(b.tick-r.lease[o])>0 {authority_set(h,o,0,0)}
        }
    }
    scope_changes(r)
    changed:=r.changed[:r.changed_count]
    built:=false
    for &p in b.peers {
        if p.state!=.Connected {continue}
        pr:=&p.repl
        if !pr.filter_due && (b.tick+p.index)%u32(d.filter_interval)!=0 {
            if len(changed)>0 {scope_incremental(h,&p,changed)}
            continue
        }
        if !built {grid_update(h);built=true}
        scope_update(h,&p)
        pr.filter_due=false
    }
    for o in r.changed[:r.changed_count] {r.scope_dirty[o]=false}
    r.changed_count=0
    for &p in b.peers {if p.state==.Connected && p.repl.events.used>0 {events_flush(h,&p)}}
    events_replay(h)
    for index in r.dying[:r.dying_count] {object_end(h,int(index))}
    r.dying_count=0
    for &p in b.peers {if p.state==.Connected {bundle_prepare(h,&p)}}
}

// A key of repl_budget is the accumulator of an object, an f64 whose bits sort
// like its value, with the object in the low bits: max_objects is at most 1<<20.
// Finite priorities in f64 do not overflow however long an object waits.
@(private) KEY_OBJECT :: u64(1<<20-1)

// Picks what the connection writes in this update, best last in the keys of s, and
// returns the bits of object data it may write.
@(private)
repl_budget :: proc(h:^Host,p:^Peer,s:^Send_Scratch) -> int {
    b:=&h.back
    r:=&b.repl
    s.key_count,s.key_cursor,s.key_overflow,s.key_wrote=0,0,false,false
    if r.protocol==nil {return 0}
    // What the path takes until the next tick.
    room:=int(p.stats.rate/f64(h.desc.tick_rate))
    if !r.server {return max(room,PAYLOAD_BYTES)*8}
    if !p.tick_due {return 0}
    pr:=&p.repl
    keys:=s.keys
    handle:=peer_handle(h,p)
    count:=0
    for word,i in pr.work {
        for rest:=word;rest!=0;rest&=rest-1 {
            o:=i*64+bitset_first(rest)
            if pr.link[o]==.None || pr.link[o]==.Creating || pr.link[o]==.Destroying {bitset_clear(pr.work,o);continue}
            if pr.link[o]==.Pending_Create && !create_inline(r,pr,o) {continue}
            gain:=f64(r.priority[o])
            if r.owner[o]==handle {gain*=2}
            if r.filter[o]==.Spatial && pr.has_view && !pr.everywhere {
                reach:=f64(pr.view_radius)+f64(r.radius[o])
                gain*=clamp(1.25-math.sqrt(scope_distance_squared(r.position[o],pr.position))/max(reach,1),0.25,1)
            }
            pr.accum[o]+=gain
            key:=transmute(u64)pr.accum[o]&~KEY_OBJECT|u64(o)
            if count<len(keys) {
                at:=count
                count+=1
                for at>0 && keys[(at-1)/2]>key {
                    keys[at]=keys[(at-1)/2]
                    at=(at-1)/2
                }
                keys[at]=key
                continue
            }
            s.key_overflow=true
            if key<=keys[0] {continue}
            at:=0
            for {
                child:=at*2+1
                if child>=count {break}
                if child+1<count && keys[child+1]<keys[child] {child+=1}
                if keys[child]>=key {break}
                keys[at]=keys[child]
                at=child
            }
            keys[at]=key
        }
    }
    slice.sort(keys[:count])
    s.key_count=count
    return min(h.desc.replication.budget_bytes,room)*8
}
