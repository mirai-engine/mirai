package build

import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:project"
import "mirai:render/abi"
import "mirai:std/base"

@(private="file")
uses_write :: proc(t:^testing.T,parts:..string,text:="") {
    file:=project.path(..parts,allocator=context.temp_allocator)
    directory:=file[:strings.last_index_byte(file,'/')]
    testing.expect(t,os.make_directory_all(directory)==nil || os.is_dir(directory))
    testing.expect(t,os.write_entire_file(file,text)==nil,file)
}

// A material draws its program by its alpha mode, the material of an overlay
// of another as an overlay, an entity of a scene the materials it gives
// overlays and those its values make blended or opaque, and an asset of a kind whose plugin declares
// program_uses so the program of the material it depends on. A transmissive
// material draws glass, without a program too; a decal, decals.
@(test)
program_uses_are_what_the_assets_draw_each_program_as :: proc(t:^testing.T) {
    root:=base.test_folder(t,"build-uses")
    if root=="" {return}
    m:=project.manifest_default("Uses Game")
    base.text_set(m.plugins[0][:],"glow")
    uses_write(t,root,project.PROJECT_FILE,text=project.manifest_text(&m,context.temp_allocator))
    plugin:project.Plugin_Manifest
    base.text_set(plugin.name[:],"glow")
    base.text_set(plugin.version[:],"1.0.0")
    plugin.parts={.Assets}
    base.text_set(plugin.asset_kinds[0].extension[:],".spark")
    base.text_set(plugin.asset_kinds[0].kind[:],"SPRK")
    plugin.asset_kinds[0].version=1
    base.text_set(plugin.asset_kinds[0].program_uses[0][:],"particle_sprite")
    uses_write(t,root,"plugins","glow",project.PLUGIN_FILE,text=project.plugin_text(&plugin,context.temp_allocator))

    types:asset.Types
    asset.types_init(&types,context.temp_allocator)
    GLASS,STONE,MOSS,EMBER,PLAIN,RUNE,TILE :: base.Asset_Id{1,1},base.Asset_Id{1,2},base.Asset_Id{1,3},base.Asset_Id{1,4},base.Asset_Id{1,5},base.Asset_Id{1,6},base.Asset_Id{1,7}
    material :: proc(t:^testing.T,types:^asset.Types,path:string,id:base.Asset_Id,program:string,alpha:asset.Alpha_Mode,overlays:[]asset.Material_Overlay={},transmission:f32=0) {
        info:=asset.MATERIAL_DEFAULTS
        info.alpha_mode,info.transmission=alpha,transmission
        base.text_set(info.program[:],program)
        uses_write(t,path,text="")
        testing.expect_value(t,asset.material_save(path,types,{id=id,info=info,overlays=overlays}),asset.Error.None)
    }
    assets:=project.path(root,"assets",allocator=context.temp_allocator)
    material(t,&types,project.path(assets,"glass.mat",allocator=context.temp_allocator),GLASS,"Glass",.Opaque,transmission=1)
    material(t,&types,project.path(assets,"stone.mat",allocator=context.temp_allocator),STONE,"Stone",.Opaque,{{id=1,material=MOSS,enabled=true}})
    material(t,&types,project.path(assets,"moss.mat",allocator=context.temp_allocator),MOSS,"Moss",.Mask)
    material(t,&types,project.path(assets,"ember.mat",allocator=context.temp_allocator),EMBER,"Ember",.Opaque)
    material(t,&types,project.path(assets,"plain.mat",allocator=context.temp_allocator),PLAIN,"",.Blend,transmission=0.5)
    material(t,&types,project.path(assets,"stain.mat",allocator=context.temp_allocator),base.Asset_Id{1,10},"",.Decal)
    material(t,&types,project.path(assets,"rune.mat",allocator=context.temp_allocator),RUNE,"Rune",.Opaque)
    material(t,&types,project.path(assets,"tile.mat",allocator=context.temp_allocator),TILE,"Tile",.Opaque)
    // One entity lays rune over a cube; another shows tile blended; a third
    // shows stone in its twelfth slot alone, blended there: the glass layers
    // draw a blend (abi.material_features).
    scene:asset.Scene
    testing.expect_value(t,asset.scene_init(&scene,&types,{1,8},context.temp_allocator),asset.Error.None)
    // The components of engine/render, with fields the cook does not read.
    Renderer :: struct {mesh:base.Asset_Id,material:base.Asset_Id,shape:u8,shadows:bool}
    Values :: struct {
        color:[4]f32,
        emission:[3]f32,
        count:u32,
        slots:[abi.INSTANCE_VALUES_MAX]u8,
        names:[abi.INSTANCE_VALUES_MAX]u64,
        values:[abi.INSTANCE_VALUES_MAX][4]f32,
        own_overlays:bool,
        overlay_count:u32,
        overlays:[asset.MATERIAL_MAX_OVERLAYS]asset.Material_Overlay,
    }
    Slots :: struct {materials:[asset.MESH_MAX_SLOTS]base.Asset_Id}
    looks:[3]struct{renderer:Renderer,slots:Slots,values:Values}
    looks[0].values.own_overlays,looks[0].values.overlay_count=true,1
    looks[0].values.overlays[0]={id=1,material=RUNE,enabled=true}
    looks[1].renderer.material=TILE
    looks[1].values.count=1
    looks[1].values.names[0]=base.name_hash("alpha_mode")
    looks[1].values.values[0]={f32(asset.Alpha_Mode.Blend),0,0,0}
    looks[2].slots.materials[11]=STONE
    looks[2].values.count=1
    looks[2].values.slots[0]=11
    looks[2].values.names[0]=base.name_hash("alpha_mode")
    looks[2].values.values[0]={f32(asset.Alpha_Mode.Blend),0,0,0}
    for &look,i in looks {
        id:=base.Entity_Id(i+1)
        asset.scene_entity_add(&scene,id,0,"look")
        testing.expect_value(t,asset.scene_set(&scene,id,"Mesh_Renderer",&look.renderer),asset.Error.None)
        testing.expect_value(t,asset.scene_set(&scene,id,"Material_Values",&look.values),asset.Error.None)
        if look.slots!={} {testing.expect_value(t,asset.scene_set(&scene,id,"Material_Slots",&look.slots),asset.Error.None)}
    }
    level:=project.path(assets,"level.scene",allocator=context.temp_allocator)
    uses_write(t,level,text="")
    testing.expect_value(t,asset.scene_save(&scene,level),asset.Error.None)
    Spark :: struct {material:base.Asset_Id}
    doc:asset.Document
    asset.document_init(&doc,asset.Fourcc(u32('S')|u32('P')<<8|u32('R')<<16|u32('K')<<24),{1,6},context.temp_allocator)
    doc.kind_version=1
    spark:=Spark{EMBER}
    _,put:=asset.document_put_row(&doc,&types,"spark",&spark)
    testing.expect_value(t,put,asset.Error.None)
    fire:=project.path(root,"plugins/glow/assets/fire.spark",allocator=context.temp_allocator)
    uses_write(t,fire,text="")
    testing.expect_value(t,asset.document_save(&doc,fire),asset.Error.None)

    p,error:=project.open(root,"")
    defer project.close(&p)
    testing.expect_value(t,error.code,project.Error_Code.None)
    uses,features,layered,problem:=program_uses(&p,context.temp_allocator)
    testing.expect_value(t,problem,"")
    testing.expect_value(t,features,abi.Render_Features{.Glass,.Decals})
    testing.expect(t,!layered,"no material draws layers")
    want:=[]struct{program:string,uses:abi.Program_Uses}{{"Ember",{.Opaque,.Particle_Sprite}},{"Glass",{.Glass}},{"Moss",{.Opaque,.Overlay}},{"Rune",{.Opaque,.Overlay}},{"Stone",{.Opaque,.Glass}},{"Tile",{.Opaque,.Glass}}}
    testing.expect_value(t,len(uses),len(want))
    for each,i in want {
        if i>=len(uses) {break}
        testing.expect_value(t,uses[i].program,each.program)
        testing.expect_value(t,uses[i].uses,each.uses)
    }
}

// A material draws layers by those of the OpenPBR model it has, but Unlit
// and on a decal: the generation leaves out the stages that write them while
// no material of the project has any.
@(test)
program_uses_say_whether_a_material_draws_layers :: proc(t:^testing.T) {
    Case :: struct{name:string,info:asset.Material_Info,layered:bool}
    plain:=asset.MATERIAL_DEFAULTS
    coat:=plain
    coat.coat.weight=0.5
    unlit:=plain
    unlit.unlit=true
    decal:=coat
    decal.alpha_mode=.Decal
    fuzz:=plain
    fuzz.fuzz.weight=1
    fuzz.alpha_mode=.Blend
    for c in ([]Case{{"plain",plain,false},{"coat",coat,true},{"unlit",unlit,false},{"a decal with a coat",decal,false},{"blended fuzz",fuzz,true}}) {
        root:=base.test_folder(t,"build-layers")
        if root=="" {return}
        m:=project.manifest_default("Layers Game")
        uses_write(t,root,project.PROJECT_FILE,text=project.manifest_text(&m,context.temp_allocator))
        types:asset.Types
        asset.types_init(&types,context.temp_allocator)
        path:=project.path(root,"assets","look.mat",allocator=context.temp_allocator)
        uses_write(t,path,text="")
        testing.expect_value(t,asset.material_save(path,&types,{id={2,1},info=c.info}),asset.Error.None)
        p,error:=project.open(root,"")
        testing.expect_value(t,error.code,project.Error_Code.None)
        _,_,layered,problem:=program_uses(&p,context.temp_allocator)
        project.close(&p)
        testing.expect_value(t,problem,"")
        testing.expectf(t,layered==c.layered,"%s: layered %v",c.name,layered)
    }
}
