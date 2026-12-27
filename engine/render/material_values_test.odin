package render

import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import gpu "mirai:render"
import "mirai:std/base"

@(test)
each_writer_of_material_values_changes_only_the_names_it_gives :: proc(t:^testing.T) {
    o:=MATERIAL_VALUES_DEFAULT
    emission,strength,offset:=base.name_hash("emission"),base.name_hash("strength"),base.name_hash("noise_offset")
    // One function owns the emission of slot 1, another the parameters of slot 0.
    testing.expect(t,material_value(&o,"emission",{2,2,2,0},1))
    testing.expect(t,material_value(&o,"strength",0.5) && material_value(&o,offset,{0.25,0.75,0,0}))
    testing.expect(t,material_value(&o,strength,{0.1,0,0,0}),"a name set again keeps its place")
    testing.expect_value(t,o.count,u32(3))
    testing.expect_value(t,o.values[material_value_find(&o,1,emission)],[4]f32{2,2,2,0})
    testing.expect_value(t,o.values[material_value_find(&o,0,strength)],[4]f32{0.1,0,0,0})
    testing.expect_value(t,material_value_find(&o,0,emission),-1)
    testing.expect(t,material_values_slot(&o,0) && material_values_slot(&o,1) && !material_values_slot(&o,2))

    material_value_drop(&o,strength)
    testing.expect_value(t,material_value_find(&o,0,strength),-1)
    testing.expect_value(t,o.values[material_value_find(&o,1,emission)],[4]f32{2,2,2,0})
    testing.expect_value(t,o.values[material_value_find(&o,0,offset)],[4]f32{0.25,0.75,0,0})
    material_value_drop(&o,strength)
    testing.expect_value(t,o.count,u32(2))

    // Full, it refuses a new name, and still takes those it has; an invalid slot and a value that is not finite are refused.
    for i in o.count..<MATERIAL_VALUES_CAPACITY {testing.expect(t,material_value(&o,u64(i)+1,{},2))}
    testing.expect(t,!material_value(&o,"strength",1))
    testing.expect(t,material_value(&o,"emission",{3,3,3,0},1))
    material_value_drop(&o,emission,1)
    testing.expect(t,!material_value(&o,"strength",1,asset.MESH_MAX_SLOTS) && !material_value(&o,"strength",1,-1))
    nan:=f32(0);nan/=nan
    testing.expect(t,!material_value(&o,"strength",nan) && !material_value(&o,"strength",{0,max(f32)*2,0,0}))
    testing.expect(t,material_value(&o,"strength",1))
}

// A value or a texture past what an entity holds is a problem of that entity
// where it is drawn, whoever let the false of the setter go, and is none once
// there is room.
@(test)
values_past_what_an_entity_holds_are_a_problem_of_the_entity :: proc(t:^testing.T) {
    Case :: struct {name:string,values,textures,live,inherited:int,over:bool,want:[]string}
    FULL,MAPS :: MATERIAL_VALUES_CAPACITY,MATERIAL_VALUES_TEXTURES
    for c in ([]Case{
        {"full",FULL,MAPS,0,0,false,{}},
        {"a value too many",FULL+1,0,0,0,false,{"render.material_values"}},
        {"a texture too many",0,MAPS+1,0,0,false,{"render.material_textures"}},
        {"both",FULL+1,MAPS+1,0,0,false,{"render.material_values","render.material_textures"}},
        {"given over its own",FULL+1,MAPS+1,0,0,true,{"render.material_values","render.material_textures"}},
        {"live",0,0,FULL+1,0,false,{"render.material_values"}},
        {"live and authored, each full",FULL,0,FULL,0,false,{}},
        {"live beside those of its parent",0,0,FULL-1,2,false,{"render.material_values"}},
        {"live that its parent refused",0,0,0,FULL+1,false,{"render.material_values"}},
    }) {
        f:=new(Sync_Fixture);defer free(f)
        if !sync_fixture_init(t,f) {return}
        defer sync_fixture_destroy(f)
        problems:=new(core.Problems);defer free(problems)
        w:=&f.world
        parent:=core.create(&w.entities)
        e:=sync_cube(f,0)
        core.add(&w.parents,e,core.Parent{entity=parent})
        given:=MATERIAL_VALUES_DEFAULT
        for i in 0..<c.values {testing.expect_value(t,material_value(&given,u64(i)+1,1),i<FULL)}
        for i in 0..<c.textures {testing.expect_value(t,material_texture(&given,u64(i)+1,0,{}),i<MAPS)}
        for i in 0..<c.live {testing.expect_value(t,material_value(&w.lives,e,u64(i)+1,1),i<FULL)}
        for i in 0..<c.inherited {testing.expect_value(t,material_value(&w.lives,parent,u64(i)+100,1),i<FULL)}
        own:=given
        if c.over {
            own=MATERIAL_VALUES_DEFAULT
            material_values_over(&own,&given)
        }
        if given!=MATERIAL_VALUES_DEFAULT {core.add(&w.values,e,own)}
        sync_frame(f,problems=problems)
        testing.expectf(t,len(core.problems_list(problems))==len(c.want),"%s: %d problems",c.name,len(core.problems_list(problems)))
        for code in c.want {testing.expectf(t,core.problem_find(problems,e,code)!=nil,"%s: no %s",c.name,code)}
        // With room again nothing is lost, and what goes leaves the component as it was.
        for i in 0..<c.values {material_value_drop(&given,u64(i)+1)}
        for i in 0..<c.textures {material_texture_drop(&given,u64(i)+1,0)}
        testing.expectf(t,given==MATERIAL_VALUES_DEFAULT,"%s: what was taken away leaves something",c.name)
    }
}

// What an entity gives its materials by name, and its fade, are held by its
// instance, which is traced and drawn by them; only a texture makes it show
// a row of its own.
@(test)
only_a_texture_makes_an_entity_show_a_row_of_its_own :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    e:=sync_cube(f,0)
    values:=MATERIAL_VALUES_DEFAULT
    for name in ([]string{"ior","transmission","opacity","roughness","coat","dissolve"}) {testing.expect(t,material_value(&values,name,0.5))}
    core.add(&f.world.values,e,values)
    sync_frame(f)
    s:=&f.renderer.scene
    testing.expect(t,f.assets.stats.derived==0 && s.instances[0].material_values!=0 && len(s.translucent)==1,"its transmission makes the instance glass")
    testing.expect(t,material_value(core.edit(&f.world.values,e),"transmission",0))
    sync_frame(f)
    testing.expect(t,f.assets.stats.derived==0 && len(s.translucent)==0)
    core.edit(&f.world.values,e).color.a=0.5
    sync_frame(f)
    testing.expect(t,f.assets.stats.derived==0 && len(s.translucent)==0 && s.instances[0].meta.w&gpu.INSTANCE_FLAG_BLENDED==0,"a fade leaves the instance opaque, and derives no row")
    testing.expect(t,material_value(core.edit(&f.world.values,e),"alpha_mode",f32(asset.Alpha_Mode.Mask)))
    sync_frame(f)
    testing.expect(t,f.assets.stats.derived==0 && len(s.translucent)==0,"a masked one stays masked as it fades")
    material_screen(&f.world.lives,e,{texture=7})
    sync_frame(f)
    testing.expect_value(t,f.assets.stats.derived,1)
}

// The names an entity gives a slot, and the textures it gives and takes away.
@(test)
values_and_textures_are_of_their_slot :: proc(t:^testing.T) {
    o:=MATERIAL_VALUES_DEFAULT
    testing.expect(t,material_values_plain(&o))
    o.color.g=0.5
    testing.expect(t,!material_values_plain(&o) && !material_values_slot(&o,0),"a color is of no slot")
    emission,normal:=base.name_hash("maps.emission"),base.name_hash("maps.normal")
    testing.expect(t,material_texture(&o,emission,2,{7,7}) && material_values_slot(&o,2))
    testing.expect(t,material_texture(&o,emission,2,{9,9}) && o.texture_count==1 && o.textures[0]==base.Asset_Id{9,9},"a texture given again takes its place")
    for i in 1..<MATERIAL_VALUES_TEXTURES {testing.expect(t,material_texture(&o,normal,i%asset.MESH_MAX_SLOTS,{3,3}))}
    testing.expect(t,!material_texture(&o,base.name_hash("maps.coat"),0,{3,3}) && !material_texture(&o,emission,asset.MESH_MAX_SLOTS,{3,3}))
    material_texture_drop(&o,emission,2)
    _,kept:=material_texture_of(&o,2,emission)
    testing.expect(t,o.texture_count==MATERIAL_VALUES_TEXTURES-1 && !kept && material_texture(&o,base.name_hash("maps.coat"),0,{3,3}))
}

// What a frame gives an entity goes over its own: its color times, its light
// plus, and each name in place of the same.
@(test)
values_given_over_those_of_an_entity_compose_with_them :: proc(t:^testing.T) {
    own:=Material_Values{color={0.5,1,1,0.5},emission={1,0,0}}
    testing.expect(t,material_value(&own,"roughness",0.2) && material_value(&own,"metallic",1,1))
    over:=MATERIAL_VALUES_DEFAULT
    over.emission={0,2,0}
    testing.expect(t,material_value(&over,"roughness",0.9) && material_value(&over,"emission",{4,4,4,0},2) && material_texture(&over,base.name_hash("maps.base_color"),2,{5,5}))
    material_values_over(&own,&over)
    testing.expect_value(t,own.color,[4]f32{0.5,1,1,0.5})
    testing.expect_value(t,own.emission,[3]f32{1,2,0})
    testing.expect_value(t,own.count,u32(3))
    testing.expect_value(t,own.values[material_value_find(&own,0,base.name_hash("roughness"))].x,f32(0.9))
    testing.expect_value(t,own.values[material_value_find(&own,1,base.name_hash("metallic"))].x,f32(1))
    testing.expect(t,own.texture_count==1 && own.textures[0]==base.Asset_Id{5,5} && own.texture_slots[0]==2)
}

// What shows a row through an instance without drawing it (the rectangle a
// screen lights) is given the row with what the entity gives its slot: the
// row those values derive from its material, and the row itself without any.
@(test)
a_light_that_shows_the_row_of_an_instance_is_given_it_with_its_values :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    e:=sync_cube(f,0)
    core.add(&f.world.rects,e,RECT_LIGHT_DEFAULT)
    core.add(&f.world.emissions,e,Light_Emission{})
    sync_frame(f)
    s:=&f.renderer.scene
    if !testing.expect_value(t,len(s.lights),1) {return}
    plain:=transmute(u32)s.lights[0].size.w
    values:=MATERIAL_VALUES_DEFAULT
    testing.expect(t,material_value(&values,"emission",{40,20,10,0}))
    core.add(&f.world.values,e,values)
    sync_frame(f)
    shown:=transmute(u32)s.lights[0].size.w
    testing.expect(t,shown!=plain && host.assets_material_values(&f.assets,shown).emission==[3]f32{40,20,10},"the row its values derive")
    core.remove(&f.world.values,e)
    sync_frame(f)
    testing.expect_value(t,transmute(u32)s.lights[0].size.w,plain)
}

// What a step gives an entity at run time is its Material_Live, over what
// the entity authors: a value wins over the authored one of its name and
// leaves it as it was, and a screen shows in its slot, also on an entity
// without Material_Values, in a world that does not play. What stops takes
// the component away with the last of it.
@(test)
what_is_live_goes_over_what_an_entity_authors_and_leaves_it :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    w:=&f.world
    authored,bare:=sync_cube(f,0),sync_cube(f,2)
    own:=MATERIAL_VALUES_DEFAULT
    roughness:=base.name_hash("roughness")
    testing.expect(t,material_value(&own,roughness,{0.2,0,0,0}))
    core.add(&w.values,authored,own)
    sync_frame(f)
    // The row the instance of an entity shows.
    row :: proc(f:^Sync_Fixture,e:core.Entity) -> gpu.Material_Desc {
        sync_frame(f)
        material,_,_,_:=gpu.scene_instance_materials(&f.renderer,u32(instance_of(&f.sync,e)))
        return host.assets_material_values(&f.assets,u32(material))
    }
    testing.expect(t,material_value(material_live(&w.lives,authored),roughness,{0.9,0,0,0}))
    material_screen(&w.lives,authored,{texture=9,lit=true,emission=200})
    // A monitor on an entity that authors nothing: its instance shows a row with the image.
    material_screen(&w.lives,bare,{texture=7,lit=true,emission=100})
    testing.expect(t,row(f,authored).textures[.Emission]==9 && row(f,bare).textures[.Emission]==7,"each shows its screen, also the one without Material_Values")
    look,_:=core.get(&w.values,authored)
    live,_:=core.get(&w.lives,authored)
    given:=gpu.DEFAULT_MATERIAL
    material_values_apply(&f.assets,&given,&look,0,true,&live)
    testing.expect(t,given.roughness==0.9 && given.base_color==[3]f32{} && given.emission==[3]f32{200,200,200},"what is live wins over what is authored")
    testing.expect(t,look==own && !core.has(&w.values,bare),"what the entities author is as it was")
    material_value_drop(material_live(&w.lives,authored),roughness)
    material_screen(&w.lives,authored,{})
    material_screen(&w.lives,bare,{})
    testing.expect(t,row(f,authored).textures[.Emission]==0 && row(f,bare).textures[.Emission]==0,"without them their own show again")
    testing.expect(t,!core.has(&w.lives,bare) && !core.has(&w.lives,authored),"what stops takes the component with it")
}

// Prefab inheritance: Outline and Material_Live named values inherit down
// Parent (by parameter hash, not slot index), with closer ancestors and the
// entity itself overriding farther ones, while screen stays entity-local; and
// writing an unchanged value via material_value is a no-op that leaves
// Material_Live undirtied.
@(test)
outline_and_material_live_inherit_down_parent_and_unchanged_is_noop :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    w:=&f.world
    root:=core.create(&w.entities)
    core.add(&w.worlds,root,core.World_Transform{transform={rotation=1,scale=1},previous={rotation=1,scale=1}})
    mid:=core.create(&w.entities)
    core.add(&w.worlds,mid,core.World_Transform{transform={rotation=1,scale=1},previous={rotation=1,scale=1}})
    core.add(&w.parents,mid,core.Parent{entity=root})
    leaf:=sync_cube(f,0)
    sibling:=sync_cube(f,2)
    core.add(&w.parents,leaf,core.Parent{entity=mid})
    core.add(&w.parents,sibling,core.Parent{entity=root})
    sync_frame(f)
    s:=&f.renderer.scene

    outline_of :: proc(f:^Sync_Fixture,e:core.Entity) -> u8 {
        at:=instance_of(&f.sync,e)
        return u8((f.renderer.scene.instances[at].meta.w&gpu.INSTANCE_HIGHLIGHT_MASK)>>gpu.INSTANCE_HIGHLIGHT_SHIFT)
    }

    // 1. Outline inheritance down Parent + subtree sync propagation.
    core.add(&w.outlines,root,Outline{style=2})
    sync_frame(f)
    testing.expect_value(t,outline_of(f,leaf),u8(HIGHLIGHT_LEVELS+2))
    testing.expect_value(t,outline_of(f,sibling),u8(HIGHLIGHT_LEVELS+2))
    // Closer ancestor overrides root.
    core.add(&w.outlines,mid,Outline{style=1})
    sync_frame(f)
    testing.expect_value(t,outline_of(f,leaf),u8(HIGHLIGHT_LEVELS+1))
    testing.expect_value(t,outline_of(f,sibling),u8(HIGHLIGHT_LEVELS+2))
    // Removing parent outline clears descendants back to root / none.
    core.remove(&w.outlines,mid)
    sync_frame(f)
    testing.expect_value(t,outline_of(f,leaf),u8(HIGHLIGHT_LEVELS+2))
    core.remove(&w.outlines,root)
    sync_frame(f)
    testing.expect_value(t,outline_of(f,leaf),u8(0))
    testing.expect_value(t,outline_of(f,sibling),u8(0))

    // 2. Material_Live named value inheritance by parameter hash across slots.
    roughness:=base.name_hash("roughness")
    metallic:=base.name_hash("metallic")
    testing.expect(t,material_value(&w.lives,root,"roughness",0.85))
    testing.expect(t,material_value(&w.lives,root,"metallic",0.5,1))
    material_screen(&w.lives,root,{texture=9,lit=true,emission=100})
    sync_frame(f)
    testing.expect(t,s.instances[instance_of(&f.sync,leaf)].material_values!=0,"descendant inherits parent Material_Live")
    tables:=Sync_Tables{values=core.read(&w.values),lives=core.read(&w.lives),parents=core.read(&w.parents)}
    _,resolved_live:=entity_values(tables,leaf)
    testing.expect(t,resolved_live.count>0)
    testing.expect(t,resolved_live.screen.texture==0,"screen is not inherited from ancestors")
    slot0,slot1:=gpu.DEFAULT_MATERIAL,gpu.DEFAULT_MATERIAL
    material_values_apply(&f.assets,&slot0,nil,0,true,&resolved_live)
    material_values_apply(&f.assets,&slot1,nil,1,true,&resolved_live)
    testing.expect_value(t,slot0.roughness,f32(0.85))
    testing.expect_value(t,slot1.roughness,f32(0.85))
    testing.expect_value(t,slot0.metallic,f32(0.5))
    testing.expect_value(t,slot1.metallic,f32(0.5))

    // Child's own Material_Live on slot 0 overrides parent on slot 0 while keeping parent on slot 1.
    testing.expect(t,material_value(&w.lives,leaf,"roughness",0.25,0))
    sync_frame(f)
    _,resolved_live=entity_values(tables,leaf)
    testing.expect(t,resolved_live.count>0)
    slot0,slot1=gpu.DEFAULT_MATERIAL,gpu.DEFAULT_MATERIAL
    material_values_apply(&f.assets,&slot0,nil,0,true,&resolved_live)
    material_values_apply(&f.assets,&slot1,nil,1,true,&resolved_live)
    testing.expect_value(t,slot0.roughness,f32(0.25))
    testing.expect_value(t,slot1.roughness,f32(0.85))
    testing.expect_value(t,slot0.metallic,f32(0.5))

    // Closer ancestor overrides farther ancestor.
    testing.expect(t,material_value(&w.lives,mid,"metallic",0.9,2))
    sync_frame(f)
    _,resolved_live=entity_values(tables,leaf)
    slot0=gpu.DEFAULT_MATERIAL
    material_values_apply(&f.assets,&slot0,nil,0,true,&resolved_live)
    testing.expect_value(t,slot0.metallic,f32(0.9))

    // 3. material_value is a no-op when the value is unchanged (does not dirty Material_Live).
    seen:core.Seen
    _ = core.changes(&w.lives,&seen)
    testing.expect(t,material_value(&w.lives,root,"roughness",0.85))
    testing.expect(t,!core.changes(&w.lives,&seen).written,"setting an unchanged value does not dirty Material_Live")
    testing.expect(t,material_value(&w.lives,root,"roughness",0.4))
    testing.expect(t,core.changes(&w.lives,&seen).written,"setting a changed value dirties Material_Live")
    // Clearing ancestor live values propagates removal to descendants.
    material_value_drop(material_live(&w.lives,root),roughness)
    material_value_drop(material_live(&w.lives,root),metallic,1)
    material_screen(&w.lives,root,{})
    material_value_drop(material_live(&w.lives,mid),metallic,2)
    material_value_drop(material_live(&w.lives,leaf),roughness,0)
    sync_frame(f)
    testing.expect_value(t,s.instances[instance_of(&f.sync,leaf)].material_values,u32(0))
}

@(test)
released_materials_reach_only_the_instances_showing_their_own_layers :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    ids:[3]base.Asset_Id
    for &id,i in ids {
        made,ok:=host.assets_material_generate(&f.assets,asset.MATERIAL_DEFAULTS)
        if !testing.expect(t,ok) {return}
        id=made
        e:=sync_cube(f,f32(i))
        look:=MATERIAL_VALUES_DEFAULT
        look.own_overlays,look.overlay_count=true,1
        look.overlays[0]={id=1,enabled=true,material=id}
        core.add(&f.world.values,e,look)
    }
    sync_frame(f)
    sync_frame(f)
    s:=&f.renderer.scene
    if !testing.expect(t,len(s.overlays)-s.absent_count==3) {return}
    for e in f.sync.drawn.entities {testing.expect(t,s.overlays[instance_of(&f.sync,e)].count==1)}
    for id in ids[:2] {testing.expect(t,host.assets_material_release(&f.assets,id))}
    testing.expect_value(t,sync_frame(f),2)
    kept:=0
    for layer in s.overlays {
        if layer.count==0 {continue}
        kept+=1
        testing.expect_value(t,u32(layer.entries[0].material),host.assets_material_row(&f.assets,ids[2]))
    }
    testing.expect_value(t,kept,1)
    testing.expect_value(t,sync_frame(f),0)
}

// Added, a Light_Emission finds the one slot that emits; with none or several
// it shows slot 0, and several are a problem. A slot given wins.
@(test)
a_light_emission_finds_the_one_slot_that_emits :: proc(t:^testing.T) {
    Case :: struct {name:string,emitting:bit_set[0..<3],emission:Light_Emission,slot:int,problem:bool}
    for c in ([]Case{
        {"the last alone",{2},LIGHT_EMISSION_DEFAULT,2,false},
        {"the first alone",{0},LIGHT_EMISSION_DEFAULT,0,false},
        {"none",{},LIGHT_EMISSION_DEFAULT,0,false},
        {"two",{1,2},LIGHT_EMISSION_DEFAULT,0,true},
        {"a slot given",{2},{slot=1},1,false},
        {"slot 0 given",{2},{slot=0},0,false},
        {"one of two given",{1,2},{slot=2},2,false},
    }) {
        f:=new(Sync_Fixture);defer free(f)
        if !sync_fixture_init(t,f) {return}
        defer sync_fixture_destroy(f)
        f.assets.shapes[.Cube].slot_count=3
        e:=sync_cube(f,0)
        values:=MATERIAL_VALUES_DEFAULT
        roughness:=[3]f32{0.2,0.4,0.6} // tells the slots apart
        for slot in 0..<3 {
            testing.expect(t,material_value(&values,"roughness",roughness[slot],slot))
            if slot in c.emitting {testing.expect(t,material_value(&values,"emission",{9,9,9,0},slot))}
        }
        core.add(&f.world.values,e,values)
        core.add(&f.world.rects,e,RECT_LIGHT_DEFAULT)
        core.add(&f.world.emissions,e,c.emission)
        problems:=new(core.Problems);defer free(problems)
        sync_frame(f,problems=problems)
        if !testing.expect_value(t,len(f.renderer.scene.lights),1) {return}
        shown:=host.assets_material_values(&f.assets,transmute(u32)f.renderer.scene.lights[0].size.w)
        testing.expectf(t,shown.roughness==roughness[c.slot],"%s: slot %d, not one of roughness %v",c.name,c.slot,shown.roughness)
        testing.expectf(t,(core.problem_find(problems,e,"render.light_emission")!=nil)==c.problem,"%s",c.name)
    }
}
