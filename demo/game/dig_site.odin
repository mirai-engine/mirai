package game

import "core:math"
import "core:math/linalg"
import "mirai:core"
import inp "mirai:engine/input"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import terrain "plugins:terrain/runtime"

// The dig of the scene dig. The Volume under it digs a pit by itself at the
// start of a Play, a ball every `interval` seconds from the surface down, and Use
// digs a ball where the player looks. What each dig takes (terrain.Terrain_Digs)
// goes to an inventory of cubic metres by material, and the ore drops that
// Terrain_Debris spawns are picked up by walking over them: the rules of a
// mining game are of the game, not of the engine.

DIG_MATERIALS :: 8
DIG_REACH :: f32(2.5) // metres from the eyes where Use digs
PICKUP_REACH :: f32(1.4)

@(component,description="Digs a pit into this Volume terrain at the start of a Play, and where the player looks with Use.")
Dig_Site :: struct {
    radius:f32 `mirai:"min=0.1,unit=m"`, // of each ball it digs
    digs:u32,                            // balls it digs by itself
    interval:f32 `mirai:"min=0,unit=s"`, // between those
    dug:u32 `mirai:"transient,readonly"`, // of those, the ones it dug
    next:core.Cooldown `mirai:"transient"`, // to the next one
}

DIG_SITE_DEFAULT :: Dig_Site{radius=1.6,digs=14,interval=1.0/6}

@(component,description="A drop of the dig: walking over it puts it in the inventory.")
Dig_Pickup :: struct {
    material:base.Asset_Id,
}

// What the players took, by material: cubic metres dug and drops picked up. On a
// core.Keep root: it passes to the next scene, and a save keeps it.
@(component)
Dig_Inventory :: struct {
    materials:[DIG_MATERIALS]base.Asset_Id,
    cubic_metres:[DIG_MATERIALS]f32,
    drops:[DIG_MATERIALS]u32,
    count:int,
}

@(step="fixed",stage="react",server)
dig_site :: proc(
    commands:core.Commands,sites:^core.Table(Dig_Site),pickups:^core.Table(Dig_Pickup,.Read),players:^core.Table(Player,.Read),
    controls:Demo_Controls,
    requests:^terrain.Terrain_Requests,digs:core.Ref(terrain.Terrain_Digs),inventories:^core.Table(Dig_Inventory),time:core.Time,
) {
    site_entity,found:=core.sole(sites)
    if !found {return}
    if core.count(inventories)==0 {
        run:=core.commands_create(commands)
        core.commands_add(commands,run,core.Keep{})
        core.commands_add(commands,run,Dig_Inventory{})
        return
    }
    site:=core.at(sites,0)
    if site.interval>0 && site.dug<site.digs && core.cooldown_ready(site.next,time) {
        // Down a spiral, a little deeper each time: a pit with walls through every stratum.
        i:=f32(site.dug)
        center:=[3]f32{math.cos(i*1.9)*1.5,0.3-i*0.42,math.sin(i*1.9)*1.5}
        site_world,_:=core.get(controls.aims.worlds,site_entity)
        terrain.dig(requests,{kind=.Carve,center=mm.transform_point(site_world.transform,center),radius=site.radius,amount=1,blend=0.3},site_entity)
        dug:=core.edit_at(sites,0)
        dug.dug+=1
        core.cooldown_start(&dug.next,time,site.interval)
    }
    people:=core.rows(players)
    for e in core.each(&people) {
        origin,ahead,_,aimed:=inp.aim(controls.aims,e)
        if !aimed || !inp.pressed(controls.actions,e,.Use) {continue}
        terrain.dig(requests,{kind=.Carve,center=origin+ahead*DIG_REACH,radius=site.radius*0.8,amount=1,blend=0.2})
    }
    for dig in digs.items {
        for taken,i in dig.layers {
            if taken<=0 {continue}
            inventory:=core.edit_at(inventories,0)
            inventory.cubic_metres[inventory_slot(inventory,dig.materials[i])]+=taken
        }
    }
    pickup_rows:=core.rows(pickups)
    for drop,pickup in core.each(&pickup_rows) {
        at,placed:=core.get(controls.aims.worlds,drop)
        if !placed {continue}
        people:=core.rows(players)
        for player in core.each(&people) {
            body,found:=core.get(controls.aims.worlds,player)
            if !found || linalg.length(body.position-at.position)>PICKUP_REACH {continue}
            inventory:=core.edit_at(inventories,0)
            inventory.drops[inventory_slot(inventory,pickup.material)]+=1
            core.commands_destroy(commands,drop)
            break
        }
    }
}

// The slot of a material: its own, or the last once every slot is taken.
@(private="file")
inventory_slot :: proc(inventory:^Dig_Inventory,material:base.Asset_Id) -> int {
    for i in 0..<inventory.count {if inventory.materials[i]==material {return i}}
    if inventory.count<DIG_MATERIALS {
        inventory.materials[inventory.count]=material
        inventory.count+=1
    }
    return inventory.count-1
}

// A material of the inventory, as dig_hud.ui lists it.
Dig_Hud_Row :: struct {
    name:[48]u8 `mirai:"text"`,
    cubic_metres:f32,
    drops:i32,
    picked:bool, // some of its drops were picked up
}

// What dig_hud.ui shows: what the player took, by material.
@(component,description="The HUD of a dig: what was dug and picked up, by material.")
Dig_Hud :: struct {
    rows:[DIG_MATERIALS]Dig_Hud_Row,
    count:i32,
}

@(step="frame")
dig_hud :: proc(huds:^core.Table(Dig_Hud),inventories:^core.Table(Dig_Inventory,.Read),assets:^host.Assets) {
    if core.count(huds)==0 {return}
    // The inventory is on the Keep root the first tick of a dig makes: none before it.
    inventory:Dig_Inventory
    if core.count(inventories)>0 {inventory=core.at(inventories,0)}
    next:=Dig_Hud{count=i32(inventory.count)}
    for i in 0..<inventory.count {
        row:=&next.rows[i]
        name:[base.ASSET_ID_TEXT]u8
        base.text_set(row.name[:],assets!=nil?host.assets_name(assets,inventory.materials[i],&name):"Material")
        row.cubic_metres=inventory.cubic_metres[i]
        row.drops,row.picked=i32(inventory.drops[i]),inventory.drops[i]>0
    }
    displays:=core.rows(huds)
    for _,hud in core.each(&displays) {
        if hud.ptr^!=next {core.edit_at(huds,displays.row)^=next}
    }
}
