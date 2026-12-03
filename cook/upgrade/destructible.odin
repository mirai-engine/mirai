package upgrade

import "core:mem"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/serial"

// Scene 7 to 8: the damage of a Destructible is a speed now, mass apart.
//
//   - strength was N s per m2 of shared face and is m/s: times
//     FRACTURE_4_STRENGTH, the default of 500 being the default of 8.
//   - damage_threshold was an impulse (N s), which no speed stands for whatever
//     the mass: min_impact_speed takes the default, 4 m/s.
//   - propagation is brittleness, of the same meaning.
//   - debris_lifetime stays, 0 still keeping debris.
//   - hull_vertices, debris_volume, removal_lifetime and remove_on_sleep go.
//
// The strain of a Strain_Field was N s per second and is m/s per second:
// times FRACTURE_4_STRENGTH as well. An instance that fixed propagation fixes
// brittleness, and what it fixed of a field that went is gone.
@(private)
scene_7 :: proc(doc:^asset.Document,c:^Context) -> asset.Error {
    s:asset.Scene
    asset.scene_from_document(&s,c.types,doc,7) or_return
    defer asset.scene_destroy(&s)
    scene_7_destructibles(&s,c) or_return
    scene_7_strain_fields(&s) or_return
    return scene_give_back(&s,doc)
}

// The speed under which a contact does no damage, given to every Destructible.
@(private="file")
SCENE_7_MIN_IMPACT_SPEED :: f32(4)

@(private="file")
scene_7_destructibles :: proc(s:^asset.Scene,c:^Context) -> asset.Error {
    Destruct_Pattern :: enum u8 {Uniform,Clustered,Radial}
    Destructible_7 :: struct {
        pieces:u32,
        seed:u64,
        pattern:Destruct_Pattern,
        anchored:bool,
        fracture:base.Asset_Id,
        hull_vertices:u32,
        strength:f32,
        impact_damage:bool,
        damage_threshold:f32,
        propagation:f32,
        debris_volume:f32,
        debris_lifetime:f32,
        removal_lifetime:f32,
        remove_on_sleep:bool,
        interior:base.Asset_Id,
    }
    Destructible :: struct {
        fracture:base.Asset_Id,
        pieces:u32,
        seed:u64,
        pattern:Destruct_Pattern,
        anchored:bool,
        strength:f32,
        impact_damage:bool,
        min_impact_speed:f32,
        brittleness:f32,
        debris_lifetime:f32,
        interior:base.Asset_Id,
    }
    DESTRUCTIBLE :: "Destructible"

    table,found:=asset.scene_component(s,DESTRUCTIBLE)
    if !found {return .None}
    stored:=s.doc.tables[table].columns[1].type
    if s.doc.schema.types[stored].kind!=.Struct || serial.schema_field(&s.doc.schema,stored,base.name_hash("brittleness"))!=nil {return .None}

    allocator:=s.doc.allocator
    count:=s.doc.tables[table].rows
    old,no_old:=make([]Destructible_7,count,allocator);defer delete(old,allocator)
    destructibles,no_new:=make([]Destructible,count,allocator);defer delete(destructibles,allocator)
    rows,no_rows:=mem.make_slice([]u32,count,allocator);defer delete(rows,allocator)
    if no_old!=nil || no_new!=nil || no_rows!=nil {return .Out_Of_Memory}
    index,known:=asset.types_index(c.types,Destructible_7)
    if !known {return .Out_Of_Memory}
    migration:serial.Migration
    migration_error:=serial.migration_init(&migration,&s.doc.schema,stored,&c.types.schema,index,allocator)
    defer serial.migration_destroy(&migration)
    if migration_error!=.None {return migration_error==.Out_Of_Memory?.Out_Of_Memory:.Invalid}
    // A field a file older still did not store reads as the destructible started then.
    start:=Destructible_7{
        pieces=16,seed=1,hull_vertices=32,strength=500,impact_damage=true,damage_threshold=50,
        propagation=1,debris_volume=0.001,debris_lifetime=5,
    }
    serial.value_read(&migration,raw_data(old),s.doc.tables[table].columns[1].data,count,&start)
    copy(rows,mem.slice_data_cast([]u32,s.doc.tables[table].columns[0].data))
    for o,at in old {
        destructibles[at]={
            fracture=o.fracture,pieces=o.pieces,seed=o.seed,pattern=o.pattern,anchored=o.anchored,
            strength=o.strength*FRACTURE_4_STRENGTH,impact_damage=o.impact_damage,
            min_impact_speed=SCENE_7_MIN_IMPACT_SPEED,brittleness=o.propagation,
            debris_lifetime=o.debris_lifetime,interior=o.interior,
        }
    }
    asset.document_column_convert(&s.doc,c.types,table,1,Destructible) or_return
    asset.scene_fill(s,DESTRUCTIBLE,rows,destructibles) or_return

    // What instances fixed: propagation is brittleness, and a field that went is no longer fixed.
    destructible_hash:=base.name_hash(DESTRUCTIBLE)
    renamed:=make([dynamic]base.Entity_Id,allocator);defer delete(renamed)
    left:=0
    for override in s.overrides {
        if override.component==destructible_hash && override.kind==.Field {
            path:=override.path
            switch serial.text_field(path[:]) {
            case "propagation":
                if _,e:=append(&renamed,override.entity);e!=nil {return .Out_Of_Memory}
                continue
            case "hull_vertices","damage_threshold","debris_volume","removal_lifetime","remove_on_sleep":
                continue
            }
        }
        s.overrides[left]=override
        left+=1
    }
    resize(&s.overrides,left)
    for entity in renamed {asset.scene_override_add(s,entity,destructible_hash,"brittleness") or_return}
    return .None
}

@(private="file")
scene_7_strain_fields :: proc(s:^asset.Scene) -> asset.Error {
    table,found:=asset.scene_component(s,"Strain_Field")
    if !found {return .None}
    column:=&s.doc.tables[table].columns[1]
    field:=serial.schema_field(&s.doc.schema,column.type,base.name_hash("strain"))
    if field==nil {return .None}
    if type:=s.doc.schema.types[field.type];type.kind!=.Float || type.size!=size_of(f32) || int(field.offset)+size_of(f32)>column.size {return .Invalid}
    for row in 0..<s.doc.tables[table].rows {
        at:=&column.data[row*column.size+int(field.offset)]
        strain:f32
        mem.copy(&strain,at,size_of(f32))
        strain*=FRACTURE_4_STRENGTH
        mem.copy(at,&strain,size_of(f32))
    }
    return .None
}
