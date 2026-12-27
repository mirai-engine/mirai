package terrain

import "base:intrinsics"
import "base:runtime"
import "mirai:core"
import "mirai:std/base"

// An empty Volume node decides whether the next budget turn opens a
// branch. Keep it alongside the occupied nodes. Snapshots share immutable
// collider geometry. Only the resident touches the host's asset registry.
Ground_Record :: struct {
    owner:core.Entity,
    source:base.Asset_Id,
    node:int,
    entity:core.Entity,
    revision:u32,
    join:u64,
    exact,empty:bool,
    geometry:^Ground_Geometry,
}
Ground_Geometry :: struct {
    id:base.Asset_Id,
    holders:i32,
    allocator:runtime.Allocator,
    retired:bool,
}

@(private)
geometry_release :: proc(m:^Ground_Geometry) {
    if m!=nil && intrinsics.atomic_sub(&m.holders,1)==1 {free(m,m.allocator)}
}

@(private)
coverage_clear :: proc(g:^Terrain_Ground) {
    for r in g.cover {geometry_release(r.geometry)}
    clear(&g.cover)
}

@(private)
coverage_collect :: proc(resident:^Terrain_Resident,closing:=false) {
    for id,m in resident.geometry {
        if !closing && (!m.retired || intrinsics.atomic_load(&m.holders)>1) {continue}
        delete_key(&resident.geometry,id)
        resident_mesh_release(resident,id)
        geometry_release(m)
    }
    if closing {delete(resident.geometry)}
}

@(private)
coverage_keep :: proc(g:^Terrain_Ground,resident:^Terrain_Resident,terrains:^core.Table(Terrain,$A)) -> (ok:bool) {
    // Keep the old selection until every replacement has a geometry hold.
    old:=len(g.cover)
    context.allocator=resident.assets.allocator
    defer {
        dropped:=ok?g.cover[:old]:g.cover[old:]
        for r in dropped {geometry_release(r.geometry)}
        if ok {copy(g.cover[:],g.cover[old:])}
        base.truncate(&g.cover,ok?len(g.cover)-old:old)
    }
    for row in 0..<core.count(terrains) {
        owner:=core.entity_at(terrains,row)
        source:=resident_source_find(resident,core.at(terrains,row).source,owner)
        if source==nil {continue}
        cursor:=0
        for ground,i in slot_next(&source.grounds,&cursor) {
            if ground.entity==core.NONE && !ground.empty {continue}
            mesh:^Ground_Geometry
            if ground.mesh!={} {
                mesh=resident.geometry[ground.mesh]
                if mesh==nil {
                    allocation:runtime.Allocator_Error
                    mesh,allocation=new(Ground_Geometry)
                    if allocation!=nil {return false}
                    mesh^={id=ground.mesh,holders=1,allocator=context.allocator}
                    if _,err:=map_insert(&resident.geometry,ground.mesh,mesh);err!=nil {geometry_release(mesh);return false}
                }
            }
            if append(&g.cover,Ground_Record{owner,source.id,i,ground.entity,ground.revision,ground.join,ground.exact,ground.empty,mesh})!=1 {return false}
            if mesh!=nil {intrinsics.atomic_add(&mesh.holders,1)}
        }
    }
    return true
}

@(private)
coverage_restore :: proc(g:^Terrain_Ground,resident:^Terrain_Resident) {
    // A new resident must advance past the last mark the restored queries saw.
    resident.marks=max(resident.marks,g.marks)+1
    for r in g.cover {
        source:=resident_source_find(resident,r.source,r.owner)
        if source==nil || r.node>=source.grounds.count {continue}
        if !slots_hold(&source.grounds,r.node) {continue}
        ground:=slot_at(&source.grounds,r.node)
        if ground.mesh!={} {continue}
        source.collides=true
        ground.entity,ground.revision,ground.join,ground.empty,ground.exact=r.entity,r.revision,r.join,r.empty,r.exact
        if m:=r.geometry;m!=nil && resident.geometry[m.id]==m {
            m.retired=false
            ground.mesh=m.id
        }
    }
}
