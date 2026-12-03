package upgrade

import "core:testing"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/serial"

// Destructible as a scene of version 7 stored it, and as one of version 8 does.
@(private="file") Pattern :: enum u8 {Uniform,Clustered,Radial}
@(private="file")
Destructible_7 :: struct {
    pieces:u32,seed:u64,pattern:Pattern,anchored:bool,fracture:base.Asset_Id,hull_vertices:u32,strength:f32,
    impact_damage:bool,damage_threshold:f32,propagation:f32,debris_volume:f32,debris_lifetime:f32,
    removal_lifetime:f32,remove_on_sleep:bool,interior:base.Asset_Id,
}
@(private="file")
Destructible_8 :: struct {
    fracture:base.Asset_Id,pieces:u32,seed:u64,pattern:Pattern,anchored:bool,strength:f32,impact_damage:bool,
    min_impact_speed:f32,brittleness:f32,debris_lifetime:f32,interior:base.Asset_Id,
}
// Of a Strain_Field, the fields the step reads; its filter stays as it was.
@(private="file") Strain_Field_7 :: struct {strain:f32,weakening:bool,blend:f32}

// A Destructible of a scene of version 7 takes its damage as speeds: its strength times 8/500,
// min_impact_speed 4 whatever its threshold was, brittleness its propagation; a Strain_Field
// strains by speed as well. What an instance fixed of propagation it fixes of brittleness, and
// what it fixed of a field that went is gone.
@(test)
a_scene_of_version_7_damages_its_destructibles_by_speed :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    destructible:=base.name_hash("Destructible")
    s:asset.Scene;asset.scene_init(&s,&types,{0x7d,1});defer asset.scene_destroy(&s)
    s.doc.kind_version=7
    // 1 and 2: members of an instance; 3: a destructible of its own; 4: a strain field.
    for entity in base.Entity_Id(1)..=2 {
        asset.scene_entity_add(&s,entity,entity==1?0:1,"member")
        asset.scene_member_set(&s,entity,1,entity+10)
    }
    asset.scene_instance_set(&s,1,{prefab={0x9,1},stamp=7})
    asset.scene_entity_add(&s,3,0,"own")
    asset.scene_entity_add(&s,4,0,"field")
    authored:=Destructible_7{
        pieces=24,seed=9,pattern=.Radial,anchored=true,fracture={0xf,1},hull_vertices=16,strength=500,
        impact_damage=true,damage_threshold=80,propagation=.25,debris_volume=.01,debris_lifetime=0,
        removal_lifetime=3,remove_on_sleep=true,interior={0xe,1},
    }
    weak:=authored
    weak.strength,weak.propagation,weak.debris_lifetime,weak.impact_damage=125,1,5,false
    testing.expect_value(t,asset.scene_set(&s,1,"Destructible",&authored),asset.Error.None)
    testing.expect_value(t,asset.scene_set(&s,2,"Destructible",&weak),asset.Error.None)
    testing.expect_value(t,asset.scene_set(&s,3,"Destructible",&weak),asset.Error.None)
    testing.expect_value(t,asset.scene_set(&s,4,"Strain_Field",&Strain_Field_7{strain=250,weakening=true,blend=.5}),asset.Error.None)
    for path in ([?]string{"propagation","strength","damage_threshold","hull_vertices"}) {
        testing.expect_value(t,asset.scene_override_add(&s,1,destructible,path),asset.Error.None)
    }
    testing.expect_value(t,asset.scene_override_add(&s,2,destructible,"remove_on_sleep"),asset.Error.None)
    old,_:=asset.scene_bytes(&s);defer delete(old)

    c:=Context{types=&types}
    out,changed,error:=bytes(old,&c,steps());defer delete(out)
    if !testing.expect(t,changed && error==.None) {return}
    new:asset.Scene
    if !testing.expect_value(t,asset.scene_read(&new,&types,out),asset.Error.None) {return}
    defer asset.scene_destroy(&new)
    Want :: struct {entity:base.Entity_Id,value:Destructible_8}
    for want in ([?]Want{
        {1,{fracture={0xf,1},pieces=24,seed=9,pattern=.Radial,anchored=true,strength=8,impact_damage=true,min_impact_speed=4,brittleness=.25,debris_lifetime=0,interior={0xe,1}}},
        {2,{fracture={0xf,1},pieces=24,seed=9,pattern=.Radial,anchored=true,strength=2,impact_damage=false,min_impact_speed=4,brittleness=1,debris_lifetime=5,interior={0xe,1}}},
        {3,{fracture={0xf,1},pieces=24,seed=9,pattern=.Radial,anchored=true,strength=2,impact_damage=false,min_impact_speed=4,brittleness=1,debris_lifetime=5,interior={0xe,1}}},
    }) {
        value,found:=asset.scene_get(&new,want.entity,"Destructible",Destructible_8)
        testing.expectf(t,found && value==want.value,"%d: %v",want.entity,value)
    }
    field,has_field:=asset.scene_get(&new,4,"Strain_Field",Strain_Field_7)
    testing.expectf(t,has_field && field==Strain_Field_7{strain=4,weakening=true,blend=.5},"%v",field)
    wanted:=[?]string{"brittleness","strength"}
    count:=0
    for &o in new.overrides {
        if o.component!=destructible {continue}
        count+=1
        path:=serial.text_field(o.path[:])
        testing.expectf(t,o.entity==1 && (path==wanted[0] || path==wanted[1]),"%d fixes %s",o.entity,path)
    }
    testing.expect_value(t,count,len(wanted))
    _,again,again_error:=bytes(out,&c,steps())
    testing.expect(t,!again && again_error==.None)
}
