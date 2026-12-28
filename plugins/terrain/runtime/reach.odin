package terrain

import "core:math"
import "core:math/linalg"
import "mirai:core"
import "mirai:engine/scene"
import "mirai:std/base"

// The distances Terrain_Settings leaves at 0, from what the terrains of the
// World hold and the room there is for it: a world that fits keeps all of it,
// and one that does not, what fits around its sources. They read only the
// settings, the sources as they were loaded and where their terrains are, so
// every end and every tick run again finds the same.

// Of Terrain_Settings.samples, what the pages around a source take: the rest is
// for whole pages at the border, where its motion takes it and the ground of
// what stands elsewhere.
RESIDENT_SHARE :: f32(0.5)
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

// Metres of the world in one of the source of a terrain, along its longest axis.
@(private)
terrain_scale :: proc(worlds:^core.Table(core.World_Transform,.Read),e:core.Entity) -> f32 {
    world,placed:=core.get(worlds,e)
    if !placed {return 1}
    scale:=linalg.abs(world.transform.scale)
    return max(scale.x,scale.y,scale.z)
}
