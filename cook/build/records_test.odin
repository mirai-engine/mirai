package build

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:core"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"

@(private="file")
Records_Fixture :: struct {
    p:project.Project,
    game,assets:string,
}

@(private="file")
records_fixture :: proc(t:^testing.T,f:^Records_Fixture,game_source:string,editor_source:="") -> bool {
    folder:=base.test_folder(t,"records")
    if folder=="" {return false}
    engine:=project.path(folder,"engine",allocator=context.temp_allocator)
    root:=project.path(folder,"project",allocator=context.temp_allocator)
    f.game=project.path(root,"game",allocator=context.temp_allocator)
    f.assets=project.path(root,"assets",allocator=context.temp_allocator)
    folders:=[]string{project.path(engine,"core",allocator=context.temp_allocator),f.game,project.path(root,"editor",allocator=context.temp_allocator),f.assets}
    for path in folders {
        if !testing.expect(t,os.make_directory_all(path)==nil) {return false}
    }
    core_source:=`package core
Record :: struct($T:typeid) {table:[2]u64,row:u64}
Records :: struct($T:typeid) {set:rawptr}
Text :: struct {key:[64]u8}
@(component)
Spin :: struct {speed:f32}
`
    testing.expect(t,os.write_entire_file(project.path(folders[0],"core.odin",allocator=context.temp_allocator),core_source)==nil)
    testing.expect(t,os.write_entire_file(project.path(f.game,"game.odin",allocator=context.temp_allocator),game_source)==nil)
    if editor_source!="" {testing.expect(t,os.write_entire_file(project.path(folders[2],"editor.odin",allocator=context.temp_allocator),editor_source)==nil)}
    f.p=project.Project{root=root,engine_root=engine}
    return true
}

@(private="file")
column :: proc(name:string,kind:asset.Records_Kind,type:="",description:="") -> (c:asset.Records_Column) {
    base.text_set(c.name[:],name)
    c.kind=kind
    base.text_set(c.type[:],type)
    base.text_set(c.description[:],description)
    return
}

// Writes a table of the assets: one that declares type with columns and the
// default given, whose layout T has, or one that holds rows of type.
@(private="file")
records_put :: proc(t:^testing.T,f:^Records_Fixture,path,type:string,columns:[]asset.Records_Column,default:^$T,description:="",declares:=true) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    schema:serial.Schema
    serial.schema_init(&schema,context.temp_allocator)
    defer serial.schema_destroy(&schema)
    value_type,_:=serial.schema_add_type_info(&schema,type_info_of(T))
    info:asset.Records_Info
    base.text_set(info.type[:],type)
    base.text_set(info.description[:],description)
    info.declares=declares
    bytes,error:=asset.records_bytes(&types,{id={u64(len(path)),7},info=info,columns=columns,schema=&schema,value_type=value_type,defaults=mem.ptr_to_bytes(default) if declares else nil},context.temp_allocator)
    testing.expect_value(t,error,asset.Error.None)
    testing.expect(t,os.write_entire_file(project.path(f.assets,path,allocator=context.temp_allocator),bytes)==nil)
}

@(private="file") Rarity_Row :: enum u8 {Common,Rare}
@(private="file") Weapon_Row :: struct {damage:f32,rarity:Rarity_Row,ammo:core.Record(int),title:core.Text}
@(private="file") Ammo_Row :: struct {count:i32}

// A .records that declares its type generates, into the package of the game,
// the struct of its rows with the tags (mode among them) and descriptions of its columns, the
// enums of its enum columns and its default; the generator reads it as a
// record type of both worlds, whose steps receive core.Records(T); a table of
// rows of another's type generates nothing.
@(test)
a_records_file_generates_its_type_and_reaches_the_world_info :: proc(t:^testing.T) {
    source:=`package game
import "mirai:core"
@(component)
Holder :: struct {weapon:core.Record(Weapon)}
Stats :: struct {speed:f32}
@(private) Hidden :: struct {x:f32}
@(step="fixed")
fire :: proc(weapons:core.Records(Weapon),holders:^core.Table(Holder,.Read)) {}
`
    f:Records_Fixture
    if !records_fixture(t,&f,source) {return}
    damage:=column("damage",.Float,description="per hit")
    damage.has_min=true
    base.text_set(damage.unit[:],"hp")
    base.text_set(damage.mode[:],"rarity:Rare") // a column that applies only to some rows: their tag says which
    rarity:=column("rarity",.Enum,"Weapon_Rarity")
    base.text_set(rarity.values[:],"Common Rare")
    weapon:=[]asset.Records_Column{damage,rarity,column("ammo",.Record,"Ammo"),column("title",.Text)}
    default:=Weapon_Row{damage=10,rarity=.Rare}
    records_put(t,&f,"weapons.records","Weapon",weapon,&default,"A weapon a player can hold")
    ammo:=Ammo_Row{}
    records_put(t,&f,"ammo.records","Ammo",[]asset.Records_Column{column("count",.Int)},&ammo)
    records_put(t,&f,"more_ammo.records","Ammo",nil,&ammo,declares=false)
    if errors:=records_write(&f.p);!testing.expectf(t,len(errors)==0,"%v",errors) {return}
    generated,read:=os.read_entire_file(project.path(f.game,RECORDS_FILE,allocator=context.temp_allocator),context.temp_allocator)
    if !testing.expect(t,read==nil) {return}
    text:=string(generated)
    for wanted in ([]string{
        "package game\n",
        `import "mirai:core"`,
        "Weapon_Rarity :: enum u8 {Common,Rare}",
        `@(record="weapons.records",description="A weapon a player can hold")`,
        "    damage:f32 `mirai:\"min=0,unit=hp,mode=rarity:Rare\"`, // per hit\n",
        "    rarity:Weapon_Rarity,\n",
        "    ammo:core.Record(Ammo),\n",
        "    title:core.Text,\n",
        "WEAPON_DEFAULT :: Weapon{damage=10,rarity=.Rare}",
        `@(record="ammo.records")`,
    }) {testing.expectf(t,strings.contains(text,wanted),"%q not in\n%s",wanted,text)}
    testing.expect(t,!strings.contains(text,"AMMO_DEFAULT"),"A default of zeros is no constant")

    output:=world_generate(&f.p,context.temp_allocator)
    if !testing.expectf(t,len(output.errors)==0,"%v",output.errors) {return}
    for world in ([]string{output.game_world,output.editor_world}) {
        testing.expectf(t,strings.contains(world,`records[1]={"Weapon","game",typeid_of(p_game.Weapon),type_info_of(p_game.Weapon),typeid_of(p_core.Record(p_game.Weapon)),record_default_game_weapon,true}`),"%s",world)
        testing.expect(t,strings.contains(world,`record_default_game_weapon :: proc(dst:rawptr) {(cast(^p_game.Weapon)dst)^=p_game.WEAPON_DEFAULT}`))
        testing.expect(t,strings.contains(world,`p_core.Records(p_game.Weapon){p_host.app_record_set(app,1)}`))
        testing.expect(t,strings.contains(world,`{"Weapon_Rarity","",type_info_of(p_game.Weapon_Rarity)}`) && !strings.contains(world,"type_info_of(p_game.Stats)"),"Only a type referenced by a record is offered")
        testing.expect(t,!strings.contains(world,"p_game.Hidden") && !strings.contains(world,`{"Holder",""`),"Neither a private type nor a component")
        testing.expect(t,strings.contains(world,"info.records,info.record_codes=records,record_codes"))
        testing.expect(t,!strings.contains(world,"weapon:p_game.Weapon"),"A record is no data of the World")
    }

    // Without tables that declare a type, the file goes.
    testing.expect(t,os.remove(project.path(f.assets,"weapons.records",allocator=context.temp_allocator))==nil)
    testing.expect(t,os.remove(project.path(f.assets,"ammo.records",allocator=context.temp_allocator))==nil)
    testing.expect(t,os.remove(project.path(f.assets,"more_ammo.records",allocator=context.temp_allocator))==nil)
    testing.expect_value(t,len(records_write(&f.p)),0)
    testing.expect(t,!os.exists(project.path(f.game,RECORDS_FILE,allocator=context.temp_allocator)))
}

// A struct of code marked @(record), a type two tables declare and a column
// that names a record type no table declares are errors that say what to
// do instead.
@(test)
records_declared_where_they_are_not_are_errors :: proc(t:^testing.T) {
    f:Records_Fixture
    if !records_fixture(t,&f,"package game\n@(record)\nLine :: struct {text:f32}\n") {return}
    output:=world_generate(&f.p,context.temp_allocator)
    found:=false
    for message in output.errors {found||=strings.contains(message,"Line is a @(record) in code") && strings.contains(message,"columns of its .records")}
    testing.expectf(t,found,"%v",output.errors)

    g:Records_Fixture
    if !records_fixture(t,&g,"package game\n") {return}
    ammo:=Ammo_Row{}
    records_put(t,&g,"a.records","Ammo",[]asset.Records_Column{column("count",.Int)},&ammo)
    records_put(t,&g,"b.records","Ammo",[]asset.Records_Column{column("count",.Int)},&ammo)
    errors:=records_write(&g.p)
    testing.expectf(t,len(errors)==1 && strings.contains(errors[0],"both declare the record type Ammo"),"%v",errors)

    h:Records_Fixture
    if !records_fixture(t,&h,"package game\n") {return}
    lost:=Weapon_Row{}
    choice:=column("rarity",.Enum,"R")
    base.text_set(choice.values[:],"Common Rare")
    records_put(t,&h,"w.records","Weapon",[]asset.Records_Column{column("damage",.Float),choice,column("ammo",.Record,"Bullet"),column("title",.Text)},&lost)
    errors=records_write(&h.p)
    testing.expectf(t,len(errors)>0 && strings.contains(errors[0],"names the record type Bullet, which no .records declares"),"%v",errors)
}

// What a step cannot receive as rows is an error that says what to do instead.
@(test)
records_of_a_component_are_errors :: proc(t:^testing.T) {
    f:Records_Fixture
    if !records_fixture(t,&f,"package game\nimport \"mirai:core\"\n@(component)\nHeld :: struct {value:f32}\n@(step=\"fixed\")\nread :: proc(rows:core.Records(Held)) {}\n") {return}
    output:=world_generate(&f.p,context.temp_allocator)
    found:=false
    for message in output.errors {found||=strings.contains(message,"the parameter rows of read is core.Records(Held)")}
    testing.expectf(t,found,"%v",output.errors)
}

// A procedure @(draw="name") of the game is in World_Info.draws of both
// worlds, by the name the Draw nodes of the interfaces say.
@(test)
a_draw_procedure_reaches_the_world_info_by_its_name :: proc(t:^testing.T) {
    source:=`package game
import "mirai:ui"
@(draw="minimap")
minimap_draw :: proc(ctx:^ui.Context,node:ui.Draw_Node) {}
@(ui="graph")
graph_draw :: proc(ctx:^ui.Context,node:ui.Draw_Node) {}
`
    f:Records_Fixture
    if !records_fixture(t,&f,source) {return}
    plugins:=[1]project.Plugin{}
    plugins[0].manifest.development=true
    plugins[0].folder=project.path(f.p.root,"plugins","dev",allocator=context.temp_allocator)
    f.p.plugins,f.p.active=plugins[:],[]int{0}
    output:=world_generate(&f.p,context.temp_allocator,true)
    if !testing.expectf(t,len(output.errors)==0,"%v",output.errors) {return}
    for text in ([]string{output.game_world,output.editor_world,output.shipped_world}) {
        testing.expectf(t,strings.contains(text,`draws[0]={"minimap",rawptr(p_game.minimap_draw),false}`) && strings.contains(text,`draws[1]={"graph",rawptr(p_game.graph_draw),true}`),"%s",text)
        testing.expect(t,strings.contains(text,"draws:=make([]p_core.Draw_Info,2)") && strings.contains(text,"info.draws=draws"))
    }
}

@(test)
generate_writes_the_binary_schema_of_components_and_storages_without_compiling :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    source:=`package game
Mode :: enum u8 {Off,On=3}
@(names="ROLE_") Role :: distinct u8
ROLE_LEAD :: Role(2)
@(name_bits="Role") Roles :: distinct u16
Pair :: struct {flag:bool,value:f32}
@(component,was="Old") Row :: struct {
    mode:Mode,
    pairs:[2]Pair,
    scale:f32 `+"`mirai:\"min=1,unit=m\"`"+`,
}
@(storage) State :: struct {tick:u64,roles:Roles}
@(storage,life="host") Cache :: struct {values:[dynamic]Row}
broken :: proc() {missing()}
`
    f:Records_Fixture
    if !records_fixture(t,&f,source) {return}
    out,written:=world_write_files(&f.p)
    if !testing.expectf(t,written,"%v",out.errors) {return}
    bytes,read:=os.read_entire_file(project.path(generated_root(f.p.root),WORLD_SCHEMA_FILE),context.temp_allocator)
    if !testing.expect(t,read==nil && len(bytes)>0) {return}
    schema:serial.Schema
    roots,_,err:=core.world_schema_read(bytes,&schema)
    if !testing.expect_value(t,err,serial.Schema_Error.None) {return}
    defer serial.schema_destroy(&schema)
    if !testing.expect_value(t,len(roots),4) {return}
    testing.expect(t,roots[1].name=="Row" && !roots[1].storage && roots[1].library=="game")
    testing.expect(t,roots[2].storage && roots[2].name=="State" && roots[2].place==.World)
    testing.expect(t,roots[3].storage && roots[3].type==serial.TYPE_NONE && roots[3].place==.Shared)
    mode:=serial.schema_field(&schema,roots[1].type,base.name_hash("mode"))
    scale:=serial.schema_field(&schema,roots[1].type,base.name_hash("scale"))
    tick:=serial.schema_field(&schema,roots[2].type,base.name_hash("tick"))
    if !testing.expect(t,mode!=nil && scale!=nil && tick!=nil) {return}
    testing.expect(t,scale.offset==20 && scale.min==1 && scale.unit=="m")
    testing.expect(t,schema.types[tick.type].kind==.Uint && schema.types[tick.type].size==8)
    testing.expect(t,schema.types[roots[1].type].was=="Old")
    choices:=serial.schema_choices(&schema,mode.type)
    testing.expect(t,len(choices)==2 && choices[1].name=="On" && choices[1].value==3)
    roles:=serial.schema_field(&schema,roots[2].type,base.name_hash("roles"))
    if !testing.expect(t,roles!=nil) {return}
    bits:=schema.types[roles.type]
    testing.expect(t,bits.named==.Bits && bits.count==1 && schema.choices[bits.first]==serial.Choice{"lead",2})
    for cut in ([]int{0,1,len(bytes)/2,len(bytes)-1}) {
        partial:serial.Schema
        _,_,problem:=core.world_schema_read(bytes[:cut],&partial)
        testing.expect(t,problem!=.None)
    }
}

@(test)
demo_component_schemas_and_core_layouts_match_the_runtime :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=project.path_absolute(#directory+"../..")
    p,problem:=project.open(project.path(root,"demo"),root)
    if !testing.expectf(t,problem.code==.None,"%v",problem) {return}
    defer project.close(&p)
    out:=world_generate(&p,shipped=true,schema=true)
    if !testing.expectf(t,len(out.errors)==0,"%v",out.errors) {return}
    schema,expected:serial.Schema
    roots,_,err:=core.world_schema_read(out.schema,&schema)
    if !testing.expect_value(t,err,serial.Schema_Error.None) {return}
    defer serial.schema_destroy(&schema)
    serial.schema_init(&expected)
    defer serial.schema_destroy(&expected)
    cases:=[]struct{name:string,id:typeid}{
        {"Transform",core.Transform},{"World_Transform",core.World_Transform},{"Id",core.Id},
        {"Input",core.Input},{"Time",core.Time},{"View",core.View},
    }
    checked,progress:=0,0
    for entry in roots {
        if !entry.storage {
            testing.expectf(t,entry.type!=serial.TYPE_NONE,"%s.%s",entry.library,entry.name)
        }
        switch entry.name {
        case "Ability_Local","Ability_State","Ability_Tracking","Animation_Progress":
            testing.expect(t,entry.derived,entry.name)
            progress+=1
        }
        if entry.library!="core" {continue}
        for c in cases {
            if entry.name!=c.name {continue}
            i,ok:=serial.schema_add_type_info(&expected,type_info_of(c.id))
            testing.expectf(t,ok && serial.schema_layout_hash(&schema,entry.type)==serial.schema_layout_hash(&expected,i),"%s",c.name)
            checked+=1
        }
    }
    testing.expect_value(t,checked,len(cases))
    testing.expect_value(t,progress,4)
}

@(test)
offline_defaults_evaluate_engine_and_plugin_components :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=project.path_absolute(#directory+"../..")
    folder:=base.test_folder(t,"offline-defaults")
    if folder=="" {return}
    if !testing.expect(t,os.make_directory_all(project.path(folder,"game"))==nil) {return}
    if !testing.expect(t,os.write_entire_file(project.path(folder,"game","game.odin"),"package game\n")==nil) {return}
    if !testing.expect(t,os.write_entire_file(project.path(folder,"project.mirai"),`{
  "name": "Audit",
  "version": "0.1.0",
  "plugins": ["abilities","animation","behavior","cinematics","cloth","decals","deform","destruct","echo","fog","foliage","fsr","hair_fiber","imprint","inventory","lens","locomotion","modular","monitors","multiplayer","navigation","paint","pcg","physics","physics_cache","playtest","portals","previews","prompts_kenney","ragdoll","shapes","spawn","streaming","t3","terrain","tracy","ui_controls","ui_inspector","vehicles","vfx","water"]
}`)==nil) {return}
    p,problem:=project.open(folder,root)
    if !testing.expectf(t,problem.code==.None,"%v",problem) {return}
    defer project.close(&p)
    out:=world_generate(&p,schema=true)
    if !testing.expectf(t,len(out.errors)==0,"%v",out.errors) {return}
    schema:serial.Schema
    roots,_,err:=core.world_schema_read(out.schema,&schema)
    if !testing.expect_value(t,err,serial.Schema_Error.None) {return}
    defer serial.schema_destroy(&schema)
    unlocked:=[]struct{library,name,want:string}{
        {"render","Sky",`"tint": [1, 1, 1]`},
        {"physics","Character",`"mass": 80`},
        {"input","Mount",`"exit_count": 1`},
        {"volume","Spline",`"count": 2`},
        {"navigation","Nav_Area",`"area": "blocked"`},
        {"navigation","Nav_Link",`"enabled": true`},
        {"decals","Decal",`"fade": 0.35`},
        {"shapes","Shape",`"point_count": 4`},
        {"terrain","Terrain_Dust",`"channel": "dust"`},
        {"terrain","Terrain_Debris",`"pieces_per_tick": 8`},
        {"pcg_shapes","Pcg_Shapes_Output",`"form": "Shape"`},
        {"pcg_terrain","Pcg_Terrain_Stamp",`"radius": 0, "layer": -1`},
        {"destruct","Destructible",`"min_impact_speed": 4`},
    }
    found:=make([]bool,len(unlocked))
    for e in roots {
        if e.storage || e.derived || e.place!=.World {continue}
        testing.expectf(t,e.type!=serial.TYPE_NONE,"%s.%s has no schema type",e.library,e.name)
        if !testing.expectf(t,!e.default_unavailable,"unexpected unavailable default: %s.%s",e.library,e.name) {continue}
        for c,i in unlocked {
            if e.library!=c.library || e.name!=c.name {continue}
            found[i]=true
            def:=schema.types[e.type].default
            if !testing.expectf(t,len(def)>0,"%s.%s has empty default",c.library,c.name) {continue}
            w:serial.Writer
            serial.writer_init(&w)
            serial.text_write(&w,&schema,e.type,def,.Line)
            text:=string(serial.writer_bytes(&w))
            testing.expectf(t,strings.contains(text,c.want),"%s.%s default missing %q: %s",c.library,c.name,c.want,text)
            if c.library=="volume" && c.name=="Spline" {
                testing.expectf(t,strings.contains(text,`[0, 0, -12]`) && strings.contains(text,`"width": 3`) && strings.contains(text,`"height": 0.05`),"volume.Spline default points: %s",text)
            }
        }
    }
    for ok,i in found {
        testing.expectf(t,ok,"expected %s.%s in schema",unlocked[i].library,unlocked[i].name)
    }
}

@(test)
offline_schema_evaluates_len_and_constant_expressions :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    source:=`package game
Tag :: enum u8 {Alpha,Beta,Gamma}
Tags :: bit_set[Tag;u8]
Fixed_Arr :: [5]f32
INFERRED :: [?]i32{10,20,30}
KEYED_INFERRED :: [?]i32{0=1,4=9}
LABEL :: "hello"
ESCAPED :: "a\nb"
RAW :: ` + "`xyz`" + `
Base_Cfg :: struct {weight:f32,step:i32}
Tint_Cfg :: struct {tint:[2]i32}
SCALAR :: f32(0.5)
BASE_CFG_DEFAULT :: Base_Cfg{weight=2.5,step=4}
UNKNOWN_CFG :: MISSING_CFG
@(component)
Unknown_Owner :: struct {step:i32}
UNKNOWN_OWNER_DEFAULT :: Unknown_Owner{step=UNKNOWN_CFG.step}
@(names="CODE_") Code :: distinct u8
RAW_CODE :: u8(7)
CODE_OK :: Code(RAW_CODE)

@(component)
Const_Eval :: struct {
    enum_len:i32,
    arr_len:i32,
    inline_arr_len:i32,
    inferred_len:i32,
    keyed_len:i32,
    lit_len:i32,
    const_str_len:i32,
    esc_str_len:i32,
    raw_str_len:i32,
    slots:[len(Tag)]i32,
    ranged:[4]i32,
    letters:[4]u8 ` + "`mirai:\"text\"`" + `,
    mask:Tags,
    weight:f32,
    step:i32,
    code:Code,
    tint:[3]f32,
    looks:[2]Tint_Cfg,
    scalar_const:[2]f32,
    turned:quaternion128,
}
CONST_EVAL_DEFAULT :: Const_Eval{
    enum_len=len(Tag),
    arr_len=len(Fixed_Arr),
    inline_arr_len=len([3]u8),
    inferred_len=len(INFERRED),
    keyed_len=len(KEYED_INFERRED),
    lit_len=len("abcd"),
    const_str_len=len(LABEL),
    esc_str_len=len(ESCAPED),
    raw_str_len=len(RAW),
    slots={0=11,2=33},
    ranged={0..<2=5,2..=3=9},
    letters={0='o',1='k'},
    mask={.Alpha,.Gamma},
    weight=BASE_CFG_DEFAULT.weight+0.5,
    step=BASE_CFG_DEFAULT.step,
    code=CODE_OK,
    tint=1,
    looks={{tint=-3},{}},
    scalar_const=SCALAR,
    turned=1,
}
`
    f:Records_Fixture
    if !records_fixture(t,&f,source) {return}
    out:=world_generate(&f.p,schema=true)
    if !testing.expectf(t,len(out.errors)==0,"%v",out.errors) {return}
    schema:serial.Schema
    roots,_,err:=core.world_schema_read(out.schema,&schema)
    if !testing.expect_value(t,err,serial.Schema_Error.None) {return}
    defer serial.schema_destroy(&schema)
    found,unavailable:=false,false
    for e in roots {
        if e.name=="Unknown_Owner" {unavailable=e.default_unavailable}
        if e.name!="Const_Eval" {continue}
        found=true
        if !testing.expect(t,!e.default_unavailable && e.type!=serial.TYPE_NONE,"Const_Eval default evaluated offline") {return}
        def:=schema.types[e.type].default
        if !testing.expect(t,len(def)>0,"Const_Eval has default bytes") {return}
        w:serial.Writer
        serial.writer_init(&w)
        serial.text_write(&w,&schema,e.type,def,.Line)
        text:=string(serial.writer_bytes(&w))
        for want in ([]string{
            `"enum_len": 3`,
            `"arr_len": 5`,
            `"inline_arr_len": 3`,
            `"inferred_len": 3`,
            `"keyed_len": 5`,
            `"lit_len": 4`,
            `"const_str_len": 5`,
            `"esc_str_len": 3`,
            `"raw_str_len": 3`,
            `"slots": [11, 0, 33]`,
            `"ranged": [5, 5, 9, 9]`,
            `"letters": "ok"`,
            `"mask": ["Alpha", "Gamma"]`,
            `"weight": 3`,
            `"step": 4`,
            `"code": "ok"`,
            `"tint": [1, 1, 1]`,
            `"tint": [-3, -3]`,
            `"scalar_const": [0.5, 0.5]`,
            `"turned": [0, 0, 0, 1]`,
        }) {
            testing.expectf(t,strings.contains(text,want),"missing %q in %s",want,text)
        }
    }
    testing.expect(t,found,"Const_Eval found in schema")
    testing.expect(t,unavailable,"selector through an unknown alias has no offline default")
}

// The world is generated from the sources once: while no source, folder or
// manifest it reads changes, the next generation is the one kept, and one
// that changed says what. A source written within the settling window keeps
// no generation.
@(test)
the_world_is_generated_again_only_when_what_it_reads_changed :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    f:Records_Fixture
    if !records_fixture(t,&f,"package game\n@(component) Hunter :: struct {speed:f32}\n") {return}
    game_file:=project.path(f.game,"game.odin")
    core_file:=project.path(f.p.engine_root,"core","core.odin")
    old:=time.time_add(time.now(),-time.Minute)
    for file in ([]string{game_file,core_file}) {testing.expect(t,os.change_times(file,old,old)==nil)}
    first,written:=world_write_files(&f.p)
    if !testing.expectf(t,written,"%v",first.errors) {return}
    testing.expect_value(t,first.reparsed,"no generation kept")
    again:=world_generate(&f.p,context.temp_allocator)
    testing.expect_value(t,again.reparsed,"")
    testing.expect(t,again.editor_world==first.editor_world && again.game_world==first.game_world && string(again.schema)==string(first.schema))
    later:=time.time_add(old,time.Second)
    testing.expect(t,os.write_entire_file(game_file,"package game\n@(component) Hunter :: struct {speed:f32,range:f32}\n")==nil && os.change_times(game_file,later,later)==nil)
    changed:=world_generate(&f.p,context.temp_allocator)
    testing.expect_value(t,changed.reparsed,"game changed")
    testing.expect(t,len(changed.errors)==0)
    testing.expect_value(t,generate(&f.p,.Editor),strings.concatenate({changed.editor_world,changed.editor_main}))
    testing.expect_value(t,world_generate(&f.p).reparsed,"game changed")
    _=generate(&f.p,.Editor,update_cache=true)
    cached:=world_generate(&f.p,schema=true)
    testing.expect_value(t,cached.reparsed,"")
    testing.expect(t,len(cached.schema)>0 && string(cached.schema)!=string(first.schema))
    testing.expect(t,os.write_entire_file(game_file,"package game\n@(component) Hunter :: struct {speed:f32}\n")==nil)
    _=generate(&f.p,.Editor)
    testing.expect(t,base.is_file(world_cache_file(f.p.root)),"a read-only query leaves the cache alone")
    _,written=world_write_files(&f.p)
    testing.expect(t,written)
    fresh:=world_generate(&f.p,context.temp_allocator)
    testing.expect_value(t,fresh.reparsed,"no generation kept")
}
