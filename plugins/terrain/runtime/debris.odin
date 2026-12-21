package terrain

import "core:math"
import "mirai:core"
import "mirai:engine/scene"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import phys "plugins:physics/runtime"

// What a game's digs of a terrain leave besides the hole: pieces, prefabs
// with a body that fly out of it, and drops, prefabs to pick up. Each
// material of a Terrain_Debris says which a layer of that material gives
// and how many cubic metres taken give one; what a dig takes short of one is
// owed to the next dig of that terrain. A prefab with Replicate is born on
// the server and replicated: in a network session nothing is born on a
// client, which sees what the server sends.

DEBRIS_TERRAINS :: 16 // terrains of a world whose owed cubic metres are kept
DEBRIS_MATERIALS :: 16

@(component,description="Pieces with physics and drops to pick up that a game's digs of this terrain spawn, by the material of each layer taken.")
Terrain_Debris :: struct {
    materials:[DEBRIS_MATERIALS]Debris_Material `mirai:"trim"`, // by material_entry
    pieces_per_tick:u32,                     // pieces it spawns in a tick at most
    drops_per_tick:u32,                      // drops it spawns in a tick at most
    speed:f32 `mirai:"min=0,unit=m/s"`,      // pieces leave the middle of what was taken this fast, up and out
}

Debris_Material :: struct {
    material:base.Asset_Id `mirai:"kind=.mat"`, // none: every material no entry names
    piece:base.Asset_Id `mirai:"kind=.prefab"`, // a prefab with a Rigid_Body; none: no pieces
    piece_volume:f32 `mirai:"min=0,unit=m3"`, // cubic metres taken for each piece
    drop:base.Asset_Id `mirai:"kind=.prefab"`,  // a prefab to pick up; none: no drops
    drop_volume:f32 `mirai:"min=0,unit=m3"`,  // cubic metres taken for each drop
}

TERRAIN_DEBRIS_DEFAULT :: Terrain_Debris{
    materials={0={piece_volume=0.5,drop_volume=2}},
    pieces_per_tick=8,
    drops_per_tick=4,
    speed=3,
}

// Cubic metres taken that did not reach a piece or a drop yet, by terrain.
@(storage)
Debris_Owed :: struct {
    terrains:[DEBRIS_TERRAINS]Owed_Debris,
    count:int,
}

Owed_Debris :: struct {
    owner:core.Entity,
    pieces,drops:[DEBRIS_MATERIALS]f32, // by entry of its Terrain_Debris
}

@(step="fixed",loops="game",stage="react")
terrain_debris :: proc(
    commands:core.Commands,assets:^host.Assets,digs:core.Ref(Terrain_Digs),debris:^core.Table(Terrain_Debris,.Read),
    owed:^Debris_Owed,bodies:^phys.Body_Requests,network:core.Network,time:core.Time,problems:^core.Problems,
) {
    if network.role==.Client || len(digs.items)==0 {return}
    rooms:[DEBRIS_TERRAINS][2]u32
    touched:[DEBRIS_TERRAINS]bool
    for dig in digs.items {
        config,found:=core.get(debris,dig.owner)
        if !found {continue}
        slot:=owed_of(owed,dig.owner,debris)
        if slot<0 {
            core.report(problems,dig.owner,"terrain.debris_terrains","more than %d terrains with Terrain_Debris are dug in this world; what this one takes spawns nothing: give Terrain_Debris to fewer terrains",DEBRIS_TERRAINS)
            continue
        }
        if !touched[slot] {rooms[slot],touched[slot]={config.pieces_per_tick,config.drops_per_tick},true}
        o:=&owed.terrains[slot]
        for taken,i in dig.layers {
            at:=material_entry(config.materials[:],dig.materials[i])
            if at<0 || !(taken>0) {continue}
            layer:=config.materials[at]
            rng:=base.rng_make(base.hash_combine(u64(time.tick),u64(i)),u64(dig.owner))
            if layer.piece!={} {
                for _ in 0..<debris_count(&o.pieces[at],taken,layer.piece_volume,&rooms[slot][0]) {
                    direction:=debris_direction(&rng)
                    root,ok:=debris_spawn(commands,assets,layer.piece,dig.center+direction*dig.radius*0.2,problems)
                    if ok && config.speed>0 {phys.set_velocity(bodies,root,(direction+{0,1,0})*config.speed*0.5)}
                }
            }
            if layer.drop!={} {
                for _ in 0..<debris_count(&o.drops[at],taken,layer.drop_volume,&rooms[slot][1]) {
                    debris_spawn(commands,assets,layer.drop,dig.center+debris_direction(&rng)*dig.radius*0.1,problems)
                }
            }
        }
    }
}

// How many prefabs of volume cubic metres each what is owed and taken gives,
// up to the room left in the tick. What the room did not take is owed only up
// to one more: a dig larger than the tick holds does not pour out after it.
debris_count :: proc "contextless" (owed:^f32,taken,volume:f32,room:^u32) -> (count:u32) {
    if !(volume>0) || !(taken>0) {return 0}
    owed^+=taken
    whole:=u32(min(owed^/volume,f32(room^)+1))
    count=min(whole,room^)
    room^-=count
    owed^-=f32(count)*volume
    if count<whole {owed^=min(owed^,volume)}
    return
}

// The slot of the owed cubic metres of a terrain; one of a terrain that lost
// its Terrain_Debris is taken back. -1 when all are taken.
@(private)
owed_of :: proc(owed:^Debris_Owed,owner:core.Entity,debris:^core.Table(Terrain_Debris,$A)) -> int {
    for i in 0..<owed.count {if owed.terrains[i].owner==owner {return i}}
    for i in 0..<owed.count {
        if !core.has(debris,owed.terrains[i].owner) {owed.terrains[i]={owner=owner};return i}
    }
    if owed.count>=DEBRIS_TERRAINS {return -1}
    owed.terrains[owed.count]={owner=owner}
    owed.count+=1
    return owed.count-1
}

// A direction out of a hemisphere a little above the horizon.
@(private)
debris_direction :: proc "contextless" (rng:^base.Rng) -> [3]f32 {
    turn:=mm.random_f32(rng)*math.TAU
    up:=0.2+mm.random_f32(rng)*0.6
    side:=math.sqrt(1-up*up)
    return {math.cos(turn)*side,up,math.sin(turn)*side}
}

@(private)
debris_spawn :: proc(commands:core.Commands,assets:^host.Assets,prefab:base.Asset_Id,at:[3]f32,problems:^core.Problems) -> (root:core.Entity,ok:bool) {
    transform:=core.TRANSFORM_IDENTITY
    transform.position=at
    root=scene.spawn(scene.Spawner{commands,assets,problems},prefab,transform)
    return root,root!=core.NONE
}
