package terrain

import "core:math"
import "core:math/linalg"
import "mirai:core"
import "mirai:engine/scene"
import "mirai:std/base"
import phys "plugins:physics/runtime"

// The distances Terrain_Settings leaves at 0, from what the terrains of the
// World hold and the room there is for it: a world that fits keeps all of it,
// and one that does not, what fits around its sources. They read only the
// settings, the sources as they were loaded and where their terrains are, so
// every end and every tick run again finds the same.

// Of Terrain_Settings.samples, what the pages around a source take: the rest is
// for whole pages at the border, where its motion takes it and the ground of
// what stands elsewhere.
RESIDENT_SHARE :: f32(0.5)
// Of the mesh slots of Physics_Settings, what Volumes take around the sources:
// the rest is for the ground under bodies elsewhere and for moves between levels.
COLLISION_SHARE :: f32(0.5)
// Chunks with surface over each column of a Volume: more than one, as it rises and folds.
SURFACE_CHUNKS :: f32(1.5)

// The settings with the resident distance the terrains stream at; 0: they do not.
@(private)
settings_reach :: proc(settings:Terrain_Settings,data:^Terrain_Data,terrains:^core.Table(Terrain,$A),worlds:^core.Table(core.World_Transform,.Read)) -> Terrain_Settings {
    settings:=settings
    switch {
    case settings.resident_distance<0:  settings.resident_distance=0
    case settings.resident_distance==0: settings.resident_distance=resident_reach(data,terrains,worlds)
    }
    return settings
}

@(private)
sources_whole_cost :: proc "contextless" (data:^Terrain_Data) -> (whole:int) {
    for &entry in data.entries {whole+=entry.whole_cost}
    return
}

// In Play a World that does not stream holds every page of its sources, as far as they fit. What
// collides reads them once and which it has built outlives a rollback: were its pages to come and go
// with it, a tick run again would find another ground (ground_probe) than the first time.
@(private)
sources_hold :: proc(data:^Terrain_Data,resident:^Terrain_Resident,settings:Terrain_Settings,terrains:^core.Table(Terrain,$A),problems:^core.Problems) {
    room:=int(data.settings.samples)-sources_whole_cost(data)
    holds:=settings.resident_distance==0 && room>=0
    resident.hold_room=holds?room:0
    for &entry in data.entries {
        s:=&entry.source
        if !source_paged(s) || entry.held==holds {continue}
        entry.held=holds
        if !holds {source_let_go(&entry);continue}
        before:=source_cost(s)
        if !source_region_read(s,{},s.field.size-1,&entry) {page_unread(problems,source_owner(terrains,entry.id),resident.assets,entry.id)}
        data.samples+=u32(source_cost(s)-before)
    }
}

// How far from a source chunks stay so that their pages fit in Terrain_Settings.samples, in whole chunks and
// one at least; 0 while every page of every source fits.
@(private)
resident_reach :: proc(data:^Terrain_Data,terrains:^core.Table(Terrain,$A),worlds:^core.Table(core.World_Transform,.Read)) -> f32 {
    if sources_whole_cost(data)<=int(data.settings.samples) {return 0}
    // The densest ground there is: samples in a square metre of the world.
    densest,width:=f32(0),f32(0)
    for row in 0..<core.count(terrains) {
        entry:=data_find(data,core.at(terrains,row).source)
        if entry==nil {continue}
        s:=&entry.source
        scale:=terrain_scale(worlds,core.entity_at(terrains,row))
        area:=f32(s.samples.x-1)*f32(s.samples.z-1)*(s.cell*scale)*(s.cell*scale)
        if !(area>0) {continue}
        densest=max(densest,f32(entry.whole_cost)/area)
        width=max(width,s.cell*f32(s.chunk_cells)*scale)
    }
    if !(densest>0) {return 0}
    reach:=math.sqrt(RESIDENT_SHARE*f32(data.settings.samples)/(math.PI*densest))/scene.RESIDENT_KEEP
    return width*max(math.floor(reach/width),1)
}

// How far from a simulation source Volumes collide, m, when Terrain_Settings.collision_distance leaves it to
// them: 0, everywhere, while the physics has slots for all they may collide with, or without a source to
// measure it from. Else the chunks far away would hold the slots of those the simulation comes to. A
// Heightfield needs none: its slots go to its nearest chunks in every call (grounds_room).
@(private)
volumes_reach :: proc(resident:^Terrain_Resident,data:^Terrain_Data,terrains:^core.Table(Terrain,$A),worlds:^core.Table(core.World_Transform,.Read),sources:int,settings:Terrain_Settings,physics:phys.Physics_Settings) -> f32 {
    if settings.collision_distance!=0 || sources<=0 {return 0}
    pieces,width:=f32(0),f32(0)
    for &owner in resident.owners {
        marker,known:=core.get(terrains,owner.entity)
        if !known || !marker.solid || owner.far || owner.kind!=.Volume {continue}
        entry:=data_find(data,owner.source)
        if entry==nil {continue}
        s:=&entry.source
        across:=s.cell*f32(s.chunk_cells)*terrain_scale(worlds,owner.entity)
        if !(across>0) {continue}
        width=max(width,across)
        roots:=f32(base.bits_count(entry.roots))
        // Each root over its columns of chunks, or once it streams, whole but near the sources.
        all:=roots*SURFACE_CHUNKS*f32(int(1)<<uint(2*owner.quad.depth))
        if settings.resident_distance>0 {
            chunks:=scene.RESIDENT_KEEP*settings.resident_distance/across
            all=min(all,roots+f32(sources)*SURFACE_CHUNKS*math.PI*chunks*chunks)
        }
        pieces+=all
    }
    slots:=f32(phys.settings_capacities(physics).meshes)
    if pieces<=slots {return 0}
    reach:=math.sqrt(COLLISION_SHARE*slots/(f32(sources)*SURFACE_CHUNKS*math.PI))/LOD_HYSTERESIS
    return width*max(reach,2*GROUND_REACH)
}

// Metres of the world in one of the source of a terrain, along its longest axis.
@(private)
terrain_scale :: proc(worlds:^core.Table(core.World_Transform,.Read),e:core.Entity) -> f32 {
    world,placed:=core.get(worlds,e)
    if !placed {return 1}
    scale:=linalg.abs(world.transform.scale)
    return max(scale.x,scale.y,scale.z)
}
