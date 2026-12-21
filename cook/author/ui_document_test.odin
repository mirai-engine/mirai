package author

import "core:fmt"
import "mirai:host/uitree"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:ui"

// The texts the sample shows: what its keys say.
@(private="file")
sample_texts :: proc() -> Texts {
    texts:=texts_read({},"en")
    texts_set(&texts,"hud.trips","en","Trips")
    texts_set(&texts,"hud.trips","es","Viajes")
    texts_set(&texts,"fuel","en","Fuel")
    for &file in texts.files {file.changed=false}
    return texts
}

@(private="file")
SAMPLE :: `{"styles":{"card":{"fill":"#14141e","radius":8,"hover":{"fill":"#28283c"}}},
"animations":{"pop":{"opacity":[0,1]}},
"nodes":[{"kind":"Box","name":"hud","style":"card","float":{"to":"Safe"},"children":[
{"name":"title","kind":"Text","key":"hud.trips","look":{"size":18}},
{"name":"bar","kind":"Box","children":[{"name":"fuel","kind":"Progress","bind_value":"fuel"},
{"kind":"Text","key":"fuel"}]}]},{"name":"menu","kind":"Button","text":"Menu","events":{"shown":"pop"}}]}`

@(private)
Test_Source :: struct {
    using data:ui.Tree_Data,
    bytes:[]u8,
    written:Written,
}

// Exercise both the actual edit transaction and the next load from source.
@(private)
edit_source :: proc(r:^Test_Source,text:string,node:="",texts:^Texts=nil) -> string {
    reg:asset.Registry
    asset.registry_init(&reg,"")
    defer asset.registry_destroy(&reg)
    id:=base.Asset_Id{0x99,1}
    if r.bytes!=nil && asset.registry_memory_set(&reg,"test.ui",r.bytes)!=.None {return "registry failure"}
    written:Written
    bytes,_,why:=ui_apply({registry=&reg},nil,id,node,text,texts,&written,r.bytes==nil,false)
    if why!="" {return why}
    data,_,problem:=uitree.read_source(&reg,nil,id,string(bytes))
    if problem=="" {r^={data,bytes,written}}
    return problem
}

@(private)
document_of :: proc(t:^testing.T,r:^Test_Source,text:string) -> bool {
    why:=edit_source(r,text)
    return testing.expectf(t,why=="","%s",why)
}

@(private)
compact :: proc(bytes:[]u8) -> string {
    out:serial.Writer
    serial.writer_init(&out,0,context.temp_allocator)
    json_emit(&out,ui_json_parse(string(bytes)))
    return string(serial.writer_bytes(&out))
}

@(private)
style_row :: proc(r:^Test_Source,name:string) -> int {
    for &info,i in r.style_infos {if serial.text_field(info.name[:])==name {return i}}
    return -1
}

@(test)
a_document_written_back_leaves_the_file_as_it_was :: proc(t:^testing.T) {
    r:Test_Source
    if !document_of(t,&r,SAMPLE) {return}
    texts:=sample_texts()
    before:=string(r.bytes)
    if !testing.expect_value(t,edit_source(&r,before,"",&texts),"") {return}
    testing.expect_value(t,string(r.bytes),before)
    testing.expect(t,r.written.made==0 && r.written.removed==0)
    testing.expect(t,!texts.files[0].changed && len(texts.rows)==2)
    testing.expect(t,.Localized in r.nodes[1].flags && ui.tree_string(r.text,r.nodes[1].text)=="hud.trips")
    testing.expect(t,r.nodes[4].name[0]==0 && ui.tree_string(r.text,r.nodes[4].text)=="fuel")
}

@(test)
a_noop_keeps_source_spacing_but_spaces_inside_text_are_an_edit :: proc(t:^testing.T) {
    r:Test_Source
    if !document_of(t,&r,`{"nodes":[{"kind":"Text","text":"One two"}]}`) {return}
    pretty:=string(r.bytes)
    original:=strings.concatenate({" \t",compact(r.bytes)," "},context.temp_allocator)
    for ending in ([]string{"\r\n",""}) {
        source:=strings.concatenate({original,ending},context.temp_allocator)
        r.bytes=transmute([]u8)source
        if !document_of(t,&r,pretty) {return}
        want:=source if ending!="" else strings.concatenate({source,"\n"},context.temp_allocator)
        testing.expect_value(t,string(r.bytes),want)
    }
    if !document_of(t,&r,`{"nodes":[{"kind":"Text","text":"One  two"}]}`) {return}
    testing.expect(t,strings.contains(string(r.bytes),`"text": "One  two"`))
}

@(test)
a_document_of_a_node_changes_that_node_alone :: proc(t:^testing.T) {
    r:Test_Source
    if !document_of(t,&r,SAMPLE) {return}
    menu:=ui_json_items(ui_json_parse(string(r.bytes)),"nodes")[1].raw
    why:=edit_source(&r,`{"nodes":[{"name":"hud","kind":"Box","style":"card","children":[
        {"name":"fuel","kind":"Progress","bind_value":"fuel"},
        {"name":"note","kind":"Text","text":"Hi"}]}]}`,"hud")
    if !testing.expect_value(t,why,"") {return}
    testing.expect_value(t,r.written.made,1)
    testing.expect_value(t,r.written.removed,3)
    expected:=[?]string{"hud","fuel","note","menu"}
    if !testing.expect_value(t,len(r.nodes),len(expected)) {return}
    for name,i in expected {testing.expect_value(t,serial.text_field(r.nodes[i].name[:]),name)}
    testing.expect(t,r.nodes[1].parent==0 && r.nodes[2].parent==0)
    testing.expect_value(t,r.nodes[0].float,ui.node_default(.Box).float)
    testing.expect_value(t,ui.tree_string(r.text,r.nodes[2].text),"Hi")
    testing.expect_value(t,ui_json_items(ui_json_parse(string(r.bytes)),"nodes")[1].raw,menu)
}

@(test)
a_document_without_nodes_changes_only_the_styles_and_animations_it_names :: proc(t:^testing.T) {
    r:Test_Source
    if !document_of(t,&r,SAMPLE) {return}
    nodes:=len(r.nodes)
    if !document_of(t,&r,`{"styles":{"card":{"family":"Box","radius":4},"panel":{"family":"Box","defaults":["Box"]}},"animations":{"pop":null}}`) {return}
    testing.expect_value(t,len(r.nodes),nodes)
    card:=style_row(&r,"card")
    testing.expect(t,r.styles[card].radius==[4]f32{4,4,4,4} && r.styles[card].fill==ui.Color{})
    for &v in r.variants {testing.expect(t,int(v.style)!=card)}
    testing.expect(t,.Box in r.style_infos[style_row(&r,"panel")].defaults)
    testing.expect_value(t,len(r.anims),0)
    testing.expect_value(t,r.anim_sets[r.nodes[5].anims-1].shown,ui.Anim(0))
}

@(test)
a_node_with_a_key_reads_and_writes_its_text_in_the_texts_of_the_game :: proc(t:^testing.T) {
    r:Test_Source
    if !document_of(t,&r,SAMPLE) {return}
    texts:=sample_texts()
    write :: proc(t:^testing.T,r:^Test_Source,texts:^Texts,node,document:string) -> bool {
        return testing.expect_value(t,edit_source(r,document,node,texts),"")
    }
    key_of :: proc(r:^Test_Source,node:string) -> string {
        for &n in r.nodes {if serial.text_field(n.name[:])==node {return ui.tree_string(r.text,n.text)}}
        return ""
    }
    if !write(t,&r,&texts,"title",`{"nodes":[{"name":"title","kind":"Text","text":"Hi","key":"hud.trips"}]}`) {return}
    testing.expect(t,.Localized in r.nodes[1].flags && key_of(&r,"title")=="hud.trips")
    testing.expect_value(t,texts_text(&texts,"hud.trips","en"),"Hi")
    testing.expect_value(t,texts_text(&texts,"hud.trips","es"),"Viajes")
    testing.expect(t,texts.files[0].changed)
    // A key alone shows what it already says.
    if !write(t,&r,&texts,"menu",`{"nodes":[{"name":"menu","kind":"Button","key":"hud.trips"}]}`) {return}
    testing.expect_value(t,key_of(&r,"menu"),"hud.trips")
    // Without a key it is not localized, and the key keeps its texts.
    if !write(t,&r,&texts,"title",`{"nodes":[{"name":"title","kind":"Text","text":"Hi"}]}`) {return}
    testing.expect(t,.Localized not_in r.nodes[1].flags && key_of(&r,"title")=="Hi" && texts_text(&texts,"hud.trips","es")=="Viajes")
    // A key made from the text: shared by the nodes that say it, numbered where another text has the name.
    if !write(t,&r,&texts,"title",`{"nodes":[{"name":"title","kind":"Text","text":"Start","key":""}]}`) {return}
    if !write(t,&r,&texts,"menu",`{"nodes":[{"name":"menu","kind":"Button","text":"Start","key":""}]}`) {return}
    if !write(t,&r,&texts,"fuel",`{"nodes":[{"name":"fuel","kind":"Progress","text":"Start!","key":""}]}`) {return}
    testing.expect(t,key_of(&r,"title")=="start" && key_of(&r,"menu")=="start" && key_of(&r,"fuel")=="start_2")
    testing.expect(t,texts_text(&texts,"start","en")=="Start" && texts_text(&texts,"start_2","en")=="Start!")
    made:=[]struct{text,key:string}{
        {"Score: {coins}","score_coins"},
        {"...","text"},
        {"Start","start"},
        {"The quick brown fox jumps over the lazy dog again","the_quick_brown_fox_jumps_over_the_lazy"},
    }
    for c in made {testing.expect_value(t,texts_key(&texts,c.text),c.key)}
    again:=string(r.bytes)
    if !write(t,&r,&texts,"",again) {return}
    testing.expect_value(t,string(r.bytes),again)
}

@(test)
a_document_says_where_it_cannot_be_written :: proc(t:^testing.T) {
    Case :: struct {node,document,message:string}
    cases:=[?]Case{
        {"hud",`{"nodes":[{"name":"hud","kind":"Button"}]}`,"nodes[0].kind: a node keeps its kind"},
        {"hud",`{"nodes":[{"name":"hud","kind":"Box","children":[{"name":"menu","kind":"Button"}]}]}`,"nodes[0].children[0].name: the node 'menu' is outside"},
        {"hud",`{"nodes":[{"name":"hud","kind":"Box"},{"name":"other","kind":"Box"}]}`,"nodes: with node, the document declares that node alone"},
        {"",`{"nodes":[{"name":"x","kind":"Box","colour":1}]}`,"nodes[0]: the node has no field 'colour'"},
        {"",`{"nodes":[{"name":"x","kind":"Box","style":"nope"}]}`,"nodes[0]: style: 'nope' is no style"},
        {"",`{"nodes":[{"name":"x","kind":"Text","children":[{"name":"y","kind":"Text"}]}]}`,"nodes[0].children[0]: parent: a Text holds no nodes"},
        {"",`{"nodes":[{"name":"x","kind":"Box"},{"name":"x","kind":"Text"}]}`,"nodes[1].name: 'x' is declared twice, first at nodes[0]"},
        {"",`{"nodes":[{"name":"bar","kind":"Box","children":[{"name":"icon","kind":"Image"},{"name":"label","kind":"Text"},{"name":"icon","kind":"Image"}]}]}`,
            "nodes[0].children[2].name: 'icon' is declared twice, first at nodes[0].children[0]; names are unique in a file: rename one of them (as 'icon_2')"},
        {"",`{"items":[]}`,"document has no 'items'"},
        {"",`{"styles":{"card":{"family":"Box","rules":[{"states":["Hovered"],"colour":1}]}}}`,"styles.card: rules[0]: a state has no 'colour'"},
        {"",`{"styles":{"card":null}}`,"styles.card: nodes still take it"},
        {"",`{"nodes":[{"name":"x","kind":"Text","style":"card","look":{"radius":1}}]}`,"nodes[0]: look: a node has a style or a look"},
        {"",`{"nodes":[{"name":"x","kind":"Text","key":""}]}`,"nodes[0]: key: \"\" makes the key from the text of the node, and it has none"},
        {"",`{"nodes":[{"name":"x","kind":"Text","text":"Hi","key":7}]}`,"nodes[0]: key must be a string"},
        {"",`{"nodes":[{"name":"x","kind":"Text","text":"Hi","key":"a_key_that_goes_on_and_on_past_the_sixty_three_bytes_a_key_can_have"}]}`,"nodes[0]: key: a key is a name shorter than 64 bytes"},
        {"",`{"nodes":[{"name":"x","kind":"Text","text":"Hi","translations":{"es":"Hola"}}]}`,"nodes[0]: the node has no field 'translations'"},
        {"",`{"nodes":[{"name":"x","kind":"Text","flags":["Localized"]}]}`,"nodes[0]: flags: a node is Localized by its key"},
    }
    for c in cases {
        r:Test_Source
        if !document_of(t,&r,SAMPLE) {return}
        texts:=sample_texts()
        why:=edit_source(&r,c.document,c.node,&texts)
        testing.expectf(t,strings.has_prefix(why,c.message),"%s gave '%s'",c.document,why)
    }
}

@(private="file")
THEME_DOCUMENT :: `{"tokens":{"ink":"#102030","round":8},
"styles":{
"base":{"fill":"ink","radius":"round","width":"grow","gap":6,"padding":4,"size":14,"color":"#ffffff","text_x":"center"},
"button":{"extends":"base","height":40,"transition":0.1,"hover":{"fill":"#ff0000","move_y":-2,"shadow":{"color":"ink","y":4}},
    "focus":{"extends":"hover","stroke":"#00ff00","border":3},"pressed":{"scale":0.9},"variants":{"gold":{"fill":"#ffd700"}}},
"row":{"width":"grow","gap":22,"align_y":"center"},
"label":{"size":12,"color":"#000000"}},
"animations":{"pulse":{"scale":[1,1.2],"seconds":0.6,"ease":"Quad_In_Out","loop":"Ping_Pong"}},
"nodes":[{"name":"panel","kind":"Box","style":"base","float":{"to":"Surface"},"children":[
    {"name":"play","kind":"Button","style":"button","text":"Play","height":64,"events":{"shown":"pulse"}}]}]}`

@(private="file")
check_round_trip :: proc(t:^testing.T,r:^Test_Source,expected:[]string,loc:=#caller_location) -> bool {
    first:=compact(r.bytes)
    for part in expected {
        testing.expectf(t,strings.contains(first,part),"the document says %s: %s",part,first,loc=loc)
    }
    if !document_of(t,r,first) {return false}
    return testing.expect_value(t,compact(r.bytes),first,loc=loc)
}

@(test)
a_document_with_names_comes_back_the_same_and_changes_nothing_when_written :: proc(t:^testing.T) {
    r:Test_Source
    if !document_of(t,&r,THEME_DOCUMENT) {return}
    testing.expect(t,!strings.contains(compact(r.bytes),"#ff0000\",\"fields"),"no field masks")
    if !check_round_trip(t,&r,{`"extends":"base"`,`"fill":"ink"`,`"focus":{"extends":"hover"`,`"pressed":{"scale":0.9`,`"width":"grow"`,`"radius":"round"`,`"pulse":{"scale":[1,1.2]`,`"height":64`}) {return}
    testing.expect(t,r.written.made==0 && r.written.removed==0,"writing what it gave makes and takes nothing")
}

@(test)
a_look_that_extends_a_style_follows_it_and_comes_back_the_same :: proc(t:^testing.T) {
    r:Test_Source
    if !document_of(t,&r,`{"styles":{"label":{"size":12,"color":"#112233","hover":{"color":"#ffffff"}}},"nodes":[
        {"name":"a","kind":"Text","style":"label"},
        {"name":"b","kind":"Text","look":{"extends":"label","radius":9,"hover":{"scale":1.1}}}]}`) {return}
    b:=int(r.nodes[1].style)
    testing.expect_value(t,serial.text_field(r.style_infos[b].extends[:]),"label")
    testing.expect_value(t,r.styles[b].text.color,ui.Color{0x11,0x22,0x33,255})
    testing.expect_value(t,r.styles[b].radius,[4]f32{9,9,9,9})
    testing.expect(t,!strings.contains(compact(r.bytes),`"radius":9,"hover":{"color"`),"it does not copy the style's own")
    if !check_round_trip(t,&r,{`"look":{"extends":"label","radius":9`,`"hover":{"scale":1.1`}) {return}
    // A later change of the style reaches the look.
    if !document_of(t,&r,`{"styles":{"label":{"size":20,"color":"#445566","hover":{"color":"#000000"}}}}`) {return}
    b=int(r.nodes[1].style)
    testing.expect_value(t,r.styles[b].text.size,f32(20))
    testing.expect_value(t,r.styles[b].text.color,ui.Color{0x44,0x55,0x66,255})
    testing.expect_value(t,r.styles[b].radius,[4]f32{9,9,9,9})
    hover:^ui.Tree_Style_Variant
    for &v in r.variants {if int(v.style)==b && v.states=={.Hovered} {hover=&v}}
    testing.expect(t,hover!=nil && hover.patch.values.text.color==ui.Color{0,0,0,255} && hover.patch.values.scale==1.1)
}

@(test)
what_a_style_extends_reaches_its_values_rules_and_nodes_when_they_change :: proc(t:^testing.T) {
    r:Test_Source
    if !document_of(t,&r,THEME_DOCUMENT) {return}
    button:=style_row(&r,"button")
    testing.expect_value(t,r.styles[button].fill,ui.Color{0x10,0x20,0x30,255})
    testing.expect_value(t,r.styles[button].text.color,ui.Color{255,255,255,255})
    rule :: proc(r:^Test_Source,style:int,states:ui.Style_States) -> ^ui.Tree_Style_Variant {
        for &v in r.variants {if int(v.style)==style && v.states==states && v.variant[0]==0 {return &v}}
        return nil
    }
    focus:=rule(&r,button,{.Focused})
    testing.expect(t,focus!=nil && focus.patch.values.fill==ui.Color{255,0,0,255} && focus.patch.values.move.y==-2,"focus starts from hover")
    testing.expect_value(t,focus.patch.values.stroke,ui.Color{0,255,0,255})
    testing.expect(t,.Shadow in focus.patch.fields && focus.patch.values.shadow_offset.y==4 && focus.patch.values.shadow_color==ui.Color{0x10,0x20,0x30,255},"its shadow took what hover says and its color from the token")
    // A token changed: every style that names it, however far.
    if !document_of(t,&r,`{"tokens":{"ink":"#aabbcc"},"styles":{"base":{"fill":"ink","radius":"round","width":"grow","gap":6,"padding":4,"size":14,"color":"#ffffff","text_x":"center"}}}`) {return}
    testing.expect_value(t,r.styles[button].fill,ui.Color{0xaa,0xbb,0xcc,255})
    focus=rule(&r,button,{.Focused})
    testing.expect(t,focus.patch.values.shadow_color==ui.Color{0xaa,0xbb,0xcc,255},"the token reaches a state too")
    // A node takes the layout of its style where it does not say otherwise: 40 high from its style, 64 of its own.
    play:=1
    testing.expect_value(t,r.nodes[play].layout.height,ui.fixed(64))
    testing.expect_value(t,r.nodes[play].layout.width,ui.GROW)
    panel:=0
    testing.expect_value(t,r.nodes[panel].layout.padding,[4]f32{4,4,4,4})
}

// The arc of a radial gauge and the tint a node's own look gives an image are
// said by name and read back the same.
@(test)
a_gauge_says_its_arc_and_an_image_its_tint_and_both_come_back_the_same :: proc(t:^testing.T) {
    r:Test_Source
    if !document_of(t,&r,`{"styles":{"gauge":{"fill":"#30c0ff","track":"#ffffff33","fill_mode":"radial","border":10,"radius":5,"arc_start":-0.375,"arc_sweep":0.75},
        "icon":{"width":32,"height":32}},"nodes":[
        {"name":"depth","kind":"Progress","style":"gauge"},
        {"name":"badge","kind":"Image","look":{"extends":"icon","fill":"#ff8000"}}]}`) {return}
    gauge:=r.styles[style_row(&r,"gauge")]
    testing.expect_value(t,gauge.fill_mode,ui.Progress_Fill.Radial)
    testing.expect_value(t,gauge.arc,[2]f32{-0.375,0.75})
    testing.expect_value(t,gauge.stroke_width,f32(10))
    testing.expect_value(t,r.styles[r.nodes[1].style].fill,ui.Color{0xff,0x80,0x00,255})
    if !check_round_trip(t,&r,{`"arc_start":-0.375`,`"arc_sweep":0.75`,`"look":{"extends":"icon","fill":"#ff8000"`}) {return}
}

// A style names the cursor of its nodes, and a state another; the document
// says them by name and reads back the same, and a name of no shape is refused.
@(test)
a_style_says_its_cursor_by_name_and_comes_back_the_same :: proc(t:^testing.T) {
    r:Test_Source
    if !document_of(t,&r,`{"styles":{"link":{"cursor":"pointer","disabled":{"cursor":"not_allowed"}}},"nodes":[{"name":"go","kind":"Button","style":"link"}]}`) {return}
    link:=style_row(&r,"link")
    testing.expect_value(t,r.styles[link].cursor,ui.Cursor.Pointer)
    disabled:^ui.Tree_Style_Variant
    for &v in r.variants {if int(v.style)==link && v.states=={.Disabled} {disabled=&v}}
    testing.expect(t,disabled!=nil && .Cursor in disabled.patch.fields && disabled.patch.values.cursor==.Not_Allowed)
    if !check_round_trip(t,&r,{`"cursor":"pointer"`,`"cursor":"not_allowed"`}) {return}

    for bad in ([]string{`"hand"`,`3`,`true`}) {
        refused:Test_Source
        why:=edit_source(&refused,fmt.tprintf(`{{"styles":{{"link":{{"cursor":%s}}}}}}`,bad))
        testing.expectf(t,strings.contains(why,"cursor"),"cursor %s: %s",bad,why)
    }
}

@(test)
document_rejects_duplicate_names_and_incompatible_bindings :: proc(t:^testing.T) {
    for c in ([]struct{doc,reason:string}{
        {`{"nodes":[{"name":"root","kind":"Box","children":[{"name":"dup","kind":"Text"},{"name":"dup","kind":"Text"}]}]}`,"declared twice"},
        {`{"nodes":[{"name":"root","kind":"Box","children":[{"name":"cb","kind":"Checkbox","bind_selected":"S.on"}]}]}`,"bind_value"},
        {`{"nodes":[{"name":"root","kind":"Box","children":[{"name":"f","kind":"Button","bind_value":"S.name"}]}]}`,"bind_value"},
    }) {
        r:Test_Source
        why:=edit_source(&r,c.doc)
        testing.expectf(t,strings.contains(why,c.reason),"%s: expected %q, got %q",c.doc,c.reason,why)
    }
    image,text:Test_Source
    if document_of(t,&image,`{"nodes":[{"name":"root","kind":"Box","children":[{"name":"pic","kind":"Image","look":{"radius":4}}]}]}`) {
        testing.expect_value(t,image.styles[image.nodes[1].style].fill,ui.WHITE)
    }
    if document_of(t,&text,`{"nodes":[{"name":"root","kind":"Box","children":[{"name":"hud","kind":"Text","text":"{S.hp:0}/{S.max:0}"}]}]}`) {
        testing.expect(t,strings.contains(compact(text.bytes),`"text":"{S.hp:0}/{S.max:0}"`))
    }
}

@(test)
path_picker_and_runtime_agree_on_binding_types :: proc(t:^testing.T) {
    Choice :: enum u8 {First,Second}
    schema:serial.Schema
    serial.schema_init(&schema)
    defer serial.schema_destroy(&schema)
    schema.unsized=true
    for id in ([]typeid{bool,u8,i32,f32,f64,Choice,base.Asset_Id,base.Entity,[1]u8,[4]u8,[3]f32,[8]Choice,[4][16]u8,[]i32,[dynamic]f32}) {
        info:=type_info_of(id)
        index,ok:=serial.schema_add_type_info(&schema,info)
        if !testing.expectf(t,ok,"schema for %v",id) {continue}
        for want in ui.Bind_Kind {
            accepts:=ui.binding_schema_accepts(&schema,serial.schema_type(&schema,index),want)
            testing.expectf(t,type_fits(info,want)==accepts,"%v for %v",id,want)
        }
    }
}

@(test)
an_empty_interface_is_a_root_box_that_grows_to_the_surface :: proc(t:^testing.T) {
    r:Test_Source
    if !document_of(t,&r,`{}`) || !testing.expect_value(t,len(r.nodes),1) {return}
    root:=&r.nodes[0]
    testing.expect(t,root.kind==.Box && root.parent==-1 && root.style==0 && len(r.styles)==1)
    testing.expect(t,root.layout.width.kind==.Grow && root.layout.height.kind==.Grow)
    testing.expect_value(t,root.float.to,ui.Float_To.Surface)
}

@(test)
world_markers_and_signals_round_trip :: proc(t:^testing.T) {
    r:Test_Source
    if !document_of(t,&r,`{"nodes":[{"kind":"Box","children":[
        {"kind":"WorldMarker","bind_position":"Hud.point","text":"Airlock","show_distance":true,
         "margin":24,"clamp_to_screen":true,"max_distance":50,"fade_distance":5},
        {"kind":"Button","bind_target":"Hud.lift",
         "signal":{"action":"Activate","component":1,"index":0}}]}]}`) {return}
    check_round_trip(t,&r,{`"bind_position":"Hud.point"`,`"show_distance":true`,`"index":0`})
}
