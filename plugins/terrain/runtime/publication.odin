package terrain

import "core:slice"
import "mirai:core"
import render "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:std/base"

// Only the inputs that came from outside the fixed simulation. Collision is
// selected again from the restored rows, edits and corrected body positions.
@(private)
Terrain_History :: struct {
    ticks:[dynamic]Publication,
    replay:^Terrain_Resident,
    suspended:Terrain_Data, // completed jobs of the live pass during an immediate check
}

@(private)
Publication :: struct {
    tick:u64,
    valid,failed:bool,
    loaded:[dynamic]Data_Source,
    registry:u64,
    waiting,named,unread:[dynamic]base.Asset_Id,
    pages:[dynamic]Published_Page,
    before_edits,after_edits,before_draw:int,
    draws:[dynamic]Published_Draw,
    empty:[dynamic]Empty_Leaf,
}

@(private)
Empty_Leaf :: struct {
    source:base.Asset_Id,
    owner:core.Entity,
    index:int,
}

@(private)
Published_Page :: struct {
    source:base.Asset_Id,
    grid:Grid_Kind,
    index:int,
    hash:u64,
    values:[]u8, // held by the same copy-on-write mechanism as a prediction slot
    returning:bool,
}

@(private)
Published_Draw :: struct {
    entity:core.Entity,
    source:base.Asset_Id,
    chunk:Terrain_Chunk,
    mesh:render.Generated_Mesh,
    enable,hide:bool,
    maps:Piece_Maps,
    table:base.Asset_Id,
}

@(private)
publication_clear :: proc(resident:^Terrain_Resident,p:^Publication) {
    for &draw in p.draws {
        resident_mesh_release(resident,draw.mesh.renderer.mesh)
        resident_maps_release(resident,&draw.maps)
        resident_texture_release(resident,draw.table)
    }
    for &entry in p.loaded {data_entry_free(&entry)}
    for page in p.pages {shared_free(page.values)}
    clear(&p.pages)
    clear(&p.loaded)
    clear(&p.named)
    clear(&p.unread)
    clear(&p.waiting)
    clear(&p.draws)
    clear(&p.empty)
    p.before_edits,p.after_edits,p.before_draw=0,0,0
    p.valid,p.failed=false,false
}

@(private)
history_free :: proc(resident:^Terrain_Resident) {
    h:=&resident.history
    terrain_data_free(&h.suspended)
    for &p in h.ticks {
        publication_clear(resident,&p)
        delete(p.loaded)
        delete(p.pages)
        delete(p.named)
        delete(p.unread)
        delete(p.waiting)
        delete(p.draws)
        delete(p.empty)
    }
    if h.replay!=nil {
        terrain_resident_free(h.replay)
        free(h.replay,h.ticks.allocator)
    }
    delete(h.ticks)
    h^={}
}

@(private)
publication_begin :: proc(resident:^Terrain_Resident,time:core.Time,slots:int) -> ^Publication {
    h:=&resident.history
    if slots<=0 {return nil}
    if len(h.ticks)!=slots {
        if time.resimulating {return nil}
        history_free(resident)
        if resize(&h.ticks,slots)!=nil {return nil}
    }
    p:=&h.ticks[time.tick%u64(slots)]
    if time.resimulating {
        if !p.valid || p.tick!=time.tick || p.failed {return nil}
    } else {
        publication_clear(resident,p)
        p.tick=time.tick
    }
    return p
}

@(private)
publish_source :: proc(p:^Publication,entry:^Data_Source) {
    if p==nil || entry==nil {return}
    if append(&p.loaded,Data_Source{})!=1 || !entry_copy(&p.loaded[len(p.loaded)-1],entry) {
        p.failed=true
    }
}

@(private)
publish_page :: proc(p:^Publication,id:base.Asset_Id,grid:Grid_Kind,index:int,
                     hash:u64,values:[]u8,returning:bool) {
    if p==nil || p.valid {return}
    page:=Published_Page{id,grid,index,hash,values,returning}
    if append(&p.pages,page)!=1 {p.failed=true;return}
    shared_hold(values)
}

@(private)
replay_pages :: proc(data:^Terrain_Data,pages:[]Published_Page) {
    apply :: proc(g:^Grid($T),entry:^Data_Source,data:^Terrain_Data,page:Published_Page) {
        if !g.paged || uint(page.index)>=uint(g.counts.x*g.counts.y*g.counts.z) {return}
        if page.values==nil {
            slot:=grid_slot(g,page.index)
            if slot<0 || g.pages[slot].values==nil {return}
            count:=len(g.pages[slot].values)
            if grid_page_leave(g,slot,entry.source.allocator) {
                g.blocks[slot].returning=page.returning
                data.samples-=u32(count)
            }
            return
        }
        // A correction may have already read or edited this block.
        if !grid_absent(g,page.index) || grid_block(g,page.index).hash!=page.hash {return}
        _,count:=grid_page_extent(g,page.index)
        if count*size_of(T)!=len(page.values) {return}
        grid_page_install(g,page.index,slice.reinterpret([]T,shared_hold(page.values)))
        data.samples+=u32(count)
        low,high:=grid_page_region(g,page.index)
        data_pages_arrived(entry,low,high,page.returning)
    }
    for page in pages {
        entry:=data_find(data,page.source)
        if entry==nil {continue}
        s:=&entry.source
        switch page.grid {
        case .Field:   apply(&s.field,entry,data,page)
        case .Weights: apply(&s.weights,entry,data,page)
        case .Holes:   apply(&s.holes,entry,data,page)
        case .Paint:   apply(&s.paint,entry,data,page)
        }
    }
}

@(private)
replay_sources :: proc(p:^Publication,data:^Terrain_Data,waits:^scene.Load_Waits,
                       terrains:^core.Table(Terrain)) -> bool {
    data.registry=p.registry
    if resize(&data.unread,len(p.unread))!=nil {return false}
    copy(data.unread[:],p.unread[:])
    for id in p.waiting {scene.load_wait(waits,id)}
    replay_pages(data,p.pages[:p.before_edits])
    for &from in p.loaded {
        entry:=data_find(data,from.id)
        if entry==nil {
            if len(data.entries)>=cap(data.entries) || append(&data.entries,Data_Source{})!=1 {return false}
            entry=&data.entries[len(data.entries)-1]
        } else {data.samples-=u32(source_cost(&entry.source))}
        if !entry_copy(entry,&from) {return false}
        data.samples+=u32(source_cost(&entry.source))
        for shared,row in terrains.values[:core.count(terrains)] {
            if shared.source==entry.id && shared.revision!=entry.source.revision {
                core.edit_at(terrains,row).revision=entry.source.revision
            }
        }
    }
    return true
}

@(private)
replay_draws :: proc(c:^Chunk_Tables,resident:^Terrain_Resident,data:^Terrain_Data,draws:[]Published_Draw) {
    for &draw in draws {
        // A corrected cover can consume different handles before draw_slots.
        owner:=resident_owner_find(resident,draw.chunk.owner,draw.source)
        entry:=data_find(data,draw.source)
        if owner==nil || entry==nil {continue}
        slot:=chunk_index(&entry.source,draw.chunk.coord)
        if slot<0 || slot>=len(owner.chunks) {continue}
        e:=owner.chunks[slot]
        if draw.hide {
            if e==core.NONE {continue}
            core.disable(c.chunks,e)
            piece_hide(c,e)
            owner.chunks[slot]=core.NONE
            append(&owner.spare,e)
            continue
        }
        if e==core.NONE {
            if len(owner.spare)==0 {continue}
            at:=len(owner.spare)-1
            for at>0 && owner.spare[at]!=draw.entity {at-=1}
            if owner.spare[at]!=draw.entity {at=len(owner.spare)-1}
            e=owner.spare[at]
            unordered_remove(&owner.spare,at)
            owner.chunks[slot]=e
        }
        core.add(c.chunks,e,draw.chunk)
        if draw.enable {core.enable(c.chunks,e)}
        if draw.mesh.renderer.mesh=={} {piece_hide(c,e);continue}
        if core.has(c.meshes,e) {core.remove(c.meshes,e)}
        if core.has(c.looks,e) {core.remove(c.looks,e)}
        core.add(c.generated,e,draw.mesh)
    }
}

// Empty leaves outside collision coverage are known ground even under a
// coarser visual cut. They need not have a drawing row or a draw this tick.
@(private)
publication_empty :: proc(p:^Publication,resident:^Terrain_Resident,replay:bool) {
    for &source in resident.sources {
        for &chunk,i in source.chunks[:source.quad.first[1]] {
            if replay {chunk.shown=false;continue}
            if chunk.shown && chunk.mesh=={} {
                if append(&p.empty,Empty_Leaf{source.id,source.owner,i})!=1 {p.failed=true;return}
            }
        }
    }
    if !replay {return}
    for leaf in p.empty {
        source:=resident_source_find(resident,leaf.source,leaf.owner)
        if source!=nil && leaf.index<source.quad.first[1] {source.chunks[leaf.index].shown=true}
    }
}

// An earlier cut may be retired before its publication leaves the ring.
@(private)
draw_hold :: proc(resident:^Terrain_Resident,draw:^Published_Draw,mesh:render.Generated_Mesh,
                  maps:Piece_Maps,table:base.Asset_Id) -> bool {
    ids:=[6]base.Asset_Id{mesh.renderer.mesh,maps.control,maps.normal,maps.paint,maps.mask,table}
    if !shares_room(resident,len(ids),resident.assets.allocator) {return false}
    for id in ids {if id!={} {resident.shares.holds[id]+=1}}
    draw.mesh,draw.maps,draw.table=mesh,maps,table
    return true
}

// A one-slot check continues from the replayed World. Keep jobs started by
// the live tick for the next tick, or a slow build would restart forever.
// Finish reads before detaching the slots from the outgoing source buffers.
@(private)
publication_suspend :: proc(data:^Terrain_Data) {
    if data.link==nil || data.link.resident==nil {return}
    live:=data.link.resident
    h:=&live.history
    if live.epoch!=data.epoch || len(h.ticks)!=1 || !h.ticks[0].valid {return}
    work_wait(data,nil)
    kept:=&h.suspended
    for slot in data.work {
        if slot.kind==.None {continue}
        if slot.epoch!=data.epoch {work_release(slot);continue}
        slot.source,slot.file,slot.join=nil,"",{}
    }
    kept.work,data.work=data.work,kept.work
    kept.loads,data.loads=data.loads,kept.loads
}

@(private)
publication_resume :: proc(live:^Terrain_Resident,data:^Terrain_Data) {
    kept:=&live.history.suspended
    if len(kept.work)==0 {return}
    work_wait(data,nil)
    for slot in data.work {if slot.kind!=.None {work_release(slot)}}
    kept.work,data.work=data.work,kept.work
    kept.loads,data.loads=data.loads,kept.loads
    for slot in data.work {
        if slot.kind==.None {continue}
        entry:=data_find(data,slot.id)
        if entry==nil {work_release(slot);continue}
        slot.source,slot.epoch=&entry.source,data.epoch
    }
    // The checker continues with the replayed rows. Transfer ownership of
    // newly rebuilt collision meshes so the next tick can reuse them.
    for &source in live.sources {
        replay:=resident_source_find(live.history.replay,source.id,source.owner)
        if replay==nil || replay.quad!=source.quad {continue}
        for &ground,i in source.grounds {
            other:=&replay.grounds[i]
            if ground.entity==core.NONE || ground.entity!=other.entity {continue}
            if other.mesh=={} || ground.mesh==other.mesh {continue}
            resident_mesh_release(live,ground.mesh)
            ground.mesh,other.mesh=other.mesh,{}
        }
    }
    live.epoch=data.epoch
    live.grounds_full=true
    data_link_set(data,live.link)
}
