package ui_cook

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:host/uitree"
import anim "mirai:std/anim"
import "mirai:std/base"
import "mirai:ui"

@(private="file") UI_CHECK_ID :: base.Asset_Id{0x41,2}

// A tree with what the structure of a .ui links: a use of a widget, a List, a grid, clips of
// several tracks, a sequence and a parallel, a track no clip plays, sets,
// styles with a variant, style infos, a font and a localized text.
@(private="file")
ui_check_base :: proc() -> (d:ui.Tree_Data) {
    a:=context.temp_allocator
    named :: proc(kind:ui.Node_Kind,parent:i32,name:string) -> (n:ui.Tree_Node) {
        n.kind,n.parent=kind,parent
        ui.tree_text_set(n.name[:],name)
        return
    }
    // "Hi" the key of node 1, "Yo" an override, "Card" the label.
    d.text=slice.clone(transmute([]u8)string("HiHolaYoCard"),a)
    d.nodes=make([]ui.Tree_Node,7,a)
    d.nodes[0]=named(.Box,-1,"root");d.nodes[0].style=1;d.nodes[0].anims=1
    d.nodes[1]=named(.Text,0,"title");d.nodes[1].style=2;d.nodes[1].text={0,2};d.nodes[1].flags={.Localized}
    d.nodes[2]=named(.Box,0,"grid");d.nodes[2].layout.direction=.Grid;d.nodes[2].layout.tracks=1;d.nodes[2].image=1
    d.nodes[3]=named(.Text,2,"card");d.nodes[3].text={8,4}
    d.nodes[4]=named(.List,2,"items")
    d.nodes[5]=named(.Text,4,"item")
    d.nodes[6]=named(.Button,0,"ok");d.nodes[6].anims=2
    d.styles=slice.clone([]ui.Node_Style{{},{text={font=ui.FONT_TREE,size=12}},{text={size=10}}},a)
    d.variants=slice.clone([]ui.Tree_Style_Variant{ui.tree_variant_record(1,"hot",{},{values={text={font=ui.FONT_TREE}}})},a)
    d.style_infos=make([]ui.Tree_Style_Info,3,a)
    ui.tree_text_set(d.style_infos[0].name[:],"base");ui.tree_text_set(d.style_infos[1].name[:],"accent")
    ui.tree_text_set(d.style_infos[2].name[:],"accent2")
    d.fonts=slice.clone([]ui.Tree_Font{{font={0xf0,2}}},a)
    d.images=slice.clone([]ui.Tree_Image{{texture={0x7e,2}}},a)
    d.keys=slice.clone([]anim.Keyframe{{time=0},{time=0.2,value={1,0,0,0}},{time=0},{time=0.1},{time=0.3},{time=0},{time=0},{time=0.5}},a)
    d.tracks=slice.clone([]ui.Tree_Track{{.Opacity,0,2},{.Offset,2,3},{.Scale,5,1},{.Opacity,6,2}},a)
    d.parts=slice.clone([]ui.Anim{1,2,1,3},a)
    d.anims=slice.clone([]ui.Tree_Anim{{kind=.Clip,first=0,count=2},{kind=.Clip,first=2,count=1},{kind=.Sequence,first=0,count=2},{kind=.Parallel,first=2,count=2}},a)
    d.anim_sets=slice.clone([]ui.Anim_Set{{shown=1,hidden=3,clicked=4},{shown=2,hidden=4,clicked=1}},a)
    d.responsive=slice.clone([]ui.Responsive_Rule{{keys={.Gap},layout={gap=6},high={600,800,2}}},a)
    d.nodes[2].responsive={0,1}
    d.grid_sizes=slice.clone([]ui.Size{ui.FIT,ui.GROW},a)
    d.grid_tracks=slice.clone([]ui.Grid_Tracks{{count=2}},a)
    return
}

@(private="file")
ui_check_clone :: proc(d:ui.Tree_Data) -> (c:ui.Tree_Data) {
    a:=context.temp_allocator
    c.nodes,c.styles,c.variants,c.components=slice.clone(d.nodes,a),slice.clone(d.styles,a),slice.clone(d.variants,a),slice.clone(d.components,a)
    c.overrides,c.images,c.anims=slice.clone(d.overrides,a),slice.clone(d.images,a),slice.clone(d.anims,a)
    c.tracks,c.keys,c.parts,c.anim_sets,c.fonts=slice.clone(d.tracks,a),slice.clone(d.keys,a),slice.clone(d.parts,a),slice.clone(d.anim_sets,a),slice.clone(d.fonts,a)
    c.grid_sizes,c.responsive=slice.clone(d.grid_sizes,a),slice.clone(d.responsive,a)
    c.style_infos,c.grid_tracks,c.text=slice.clone(d.style_infos,a),slice.clone(d.grid_tracks,a),slice.clone(d.text,a)
    return
}

// The field of a clone at the place of a field of the records it was cloned from.
@(private="file")
ui_check_moved :: proc(from,to:^ui.Tree_Data,field:any) -> any {
    tables :: proc(d:^ui.Tree_Data) -> [17][]u8 {
        to_bytes :: slice.to_bytes
        return {to_bytes(d.nodes),to_bytes(d.styles),to_bytes(d.variants),to_bytes(d.components),to_bytes(d.overrides),to_bytes(d.images),to_bytes(d.anims),
            to_bytes(d.tracks),to_bytes(d.keys),to_bytes(d.parts),to_bytes(d.anim_sets),to_bytes(d.fonts),to_bytes(d.style_infos),to_bytes(d.grid_tracks),d.text,to_bytes(d.grid_sizes),to_bytes(d.responsive)}
    }
    at:=uintptr(field.data)
    clone:=tables(to)
    for table,i in tables(from) {
        start:=uintptr(raw_data(table))
        if at>=start && at<start+uintptr(len(table)) {return any{&clone[i][at-start],field.id}}
    }
    panic("a field outside the records")
}

// A field of a record that names another row, a range or a name a path is made of.
@(private="file") Ui_Link :: struct {name:string,value:any}

@(private="file")
ui_check_links :: proc(d:^ui.Tree_Data,out:^[dynamic]Ui_Link) {
    add :: proc(out:^[dynamic]Ui_Link,value:any,format:string,args:..any) {append(out,Ui_Link{fmt.tprintf(format,..args),value})}
    {
        table:="nodes"
        for &n,i in d.nodes {
            add(out,n.kind,"%s[%d].kind",table,i);add(out,n.parent,"%s[%d].parent",table,i);add(out,n.name,"%s[%d].name",table,i)
            add(out,n.style,"%s[%d].style",table,i);add(out,n.image,"%s[%d].image",table,i);add(out,n.anims,"%s[%d].anims",table,i)
            add(out,n.component,"%s[%d].component",table,i);add(out,n.component_fields,"%s[%d].component_fields",table,i)
            add(out,n.text.offset,"%s[%d].text.offset",table,i);add(out,n.text.length,"%s[%d].text.length",table,i);add(out,n.layout.tracks,"%s[%d].layout.tracks",table,i)
        }
    }
    for &g,i in d.grid_tracks {
        add(out,g.first,"grid_tracks[%d].first",i);add(out,g.count,"grid_tracks[%d].count",i)
    }
    add(out,d.nodes[2].responsive.first,"nodes[2].responsive.first")
    add(out,d.nodes[2].responsive.count,"nodes[2].responsive.count")
    for &r,i in d.responsive {add(out,r.values.text.font,"responsive[%d].values.text.font",i)}
    for &s,i in d.styles {add(out,s.text.font,"styles[%d].text.font",i)}
    for &v,i in d.variants {add(out,v.style,"variants[%d].style",i);add(out,v.patch.values.text.font,"variants[%d].patch.values.text.font",i)}
    for &f,i in d.fonts {add(out,f.font,"fonts[%d].font",i)}
    for &an,i in d.anims {add(out,an.kind,"anims[%d].kind",i);add(out,an.first,"anims[%d].first",i);add(out,an.count,"anims[%d].count",i)}
    for &tr,i in d.tracks {add(out,tr.first_key,"tracks[%d].first_key",i);add(out,tr.key_count,"tracks[%d].key_count",i)}
    for &k,i in d.keys {add(out,k.time,"keys[%d].time",i)}
    for &p,i in d.parts {add(out,p,"parts[%d]",i)}
    for &set,i in d.anim_sets {
        for &state,s in (^[size_of(ui.Anim_Set)/size_of(ui.Anim)]ui.Anim)(&set) {add(out,state,"anim_sets[%d][%d]",i,s)}
    }
}

// Rows and counts of the tables, which hold up to 8 rows, and around the
// limits of the text, of the fonts and of the integers.
@(private="file") UI_CHECK_ROWS :: [?]i64{-2,-1,0,1,2,3,4,5,6,7,8,9,65535,1<<31}
@(private="file") UI_CHECK_TEXT :: [?]i64{0,1,2,4,6,8,11,12,13,1<<31}
@(private="file") UI_CHECK_FONTS :: [?]i64{0,1,15,16,17,255}
@(private="file") UI_CHECK_TIMES :: [?]f32{-1,0,0.05,0.1,0.2,0.3,0.5,1}
@(private="file") UI_CHECK_KINDS :: [?]ui.Node_Kind{.Box,.Text,.Image,.Component,.Scroll,.List,.Tooltip}
@(private="file") UI_CHECK_ANIM_KINDS :: [?]ui.Anim_Kind{.Clip,.Sequence,.Parallel}
@(private="file") UI_CHECK_FIELDS :: [?]u32{0,1<<u32(ui.Node_Field.Text),1<<u32(ui.Node_Field.Style),1<<u32(ui.Node_Field.Layout),1<<u32(ui.Node_Field.Image),1<<u32(ui.Node_Field.Animations),0x3f,1<<20}
@(private="file") UI_CHECK_NAMES :: [?]string{"","label","icon","icon/pic","slot","card","badge","x"}

@(private="file")
ui_check_ints :: proc(link:Ui_Link) -> []i64 {
    rows,text,fonts:=UI_CHECK_ROWS,UI_CHECK_TEXT,UI_CHECK_FONTS
    if link.value.id==u8 {return slice.clone(fonts[:],context.temp_allocator)}
    if strings.contains(link.name,"text.") {return slice.clone(text[:],context.temp_allocator)}
    return slice.clone(rows[:],context.temp_allocator)
}

// How many values ui_check_set gives a field.
@(private="file")
ui_check_values :: proc(link:Ui_Link) -> int {
    switch link.value.id {
    case f32: return len(UI_CHECK_TIMES)+3
    case ui.Node_Kind: return len(UI_CHECK_KINDS)
    case ui.Anim_Kind: return len(UI_CHECK_ANIM_KINDS)
    case ui.Node_Fields: return len(UI_CHECK_FIELDS)
    case base.Asset_Id: return 2
    case [ui.TREE_NAME_CAPACITY]u8: return len(UI_CHECK_NAMES)+2
    }
    return len(ui_check_ints(link))
}

// Sets value number at of a field and says what it set.
@(private="file")
ui_check_set :: proc(link:Ui_Link,value:any,at:int) -> string {
    switch value.id {
    case f32:
        times:=UI_CHECK_TIMES
        extra:=[3]f32{math.inf_f32(1),math.inf_f32(-1),math.nan_f32()}
        v:=times[at] if at<len(times) else extra[at-len(times)]
        (^f32)(value.data)^=v
        return fmt.tprint(v)
    case ui.Node_Kind:
        kinds:=UI_CHECK_KINDS
        (^ui.Node_Kind)(value.data)^=kinds[at]
        return fmt.tprint(kinds[at])
    case ui.Anim_Kind:
        kinds:=UI_CHECK_ANIM_KINDS
        (^ui.Anim_Kind)(value.data)^=kinds[at]
        return fmt.tprint(kinds[at])
    case ui.Node_Fields:
        fields:=UI_CHECK_FIELDS
        (^u32)(value.data)^=fields[at]
        return fmt.tprintf("%#x",fields[at])
    case base.Asset_Id:
        (^base.Asset_Id)(value.data)^=at==0?{}:{7,7}
        return at==0?"none":"an id"
    case [ui.TREE_NAME_CAPACITY]u8:
        names:=UI_CHECK_NAMES
        field:=(^[ui.TREE_NAME_CAPACITY]u8)(value.data)
        switch at {
        case len(UI_CHECK_NAMES): // fills the field but its terminator
            ui.tree_text_set(field[:],strings.repeat("n",ui.TREE_NAME_CAPACITY-1,context.temp_allocator))
            return "63 bytes"
        case len(UI_CHECK_NAMES)+1:
            for &b in field {b='n'}
            return "64 bytes without terminator"
        }
        ui.tree_text_set(field[:],names[at])
        return fmt.tprintf("%q",names[at])
    }
    v:=ui_check_ints(link)[at]
    switch value.id {
    case i32: (^i32)(value.data)^=i32(v)
    case u32: (^u32)(value.data)^=u32(v)
    case u16: (^u16)(value.data)^=u16(v)
    case ui.Anim: (^ui.Anim)(value.data)^=ui.Anim(v)
    case u8: (^u8)(value.data)^=u8(v)
    case: panic("a link of a type ui_check_set does not know")
    }
    return fmt.tprint(v)
}

// Writes the records unchecked and expects asset.ui_check to say what
// ui.tree_load says of the records read back.
@(private="file")
ui_check_same :: proc(t:^testing.T,types:^asset.Types,data:ui.Tree_Data,what:string,expected:Maybe(bool)=nil) -> bool {
    doc:asset.Document
    asset.document_init(&doc,asset.KIND_UI,UI_CHECK_ID,context.temp_allocator)
    defer asset.document_destroy(&doc)
    doc.kind_version=asset.UI_VERSION
    if !testing.expectf(t,tables(&doc,types,data)==.None,"%s: the records do not write",what) {return false}
    bytes,error:=asset.document_bytes(&doc,context.temp_allocator)
    if !testing.expectf(t,error==.None,"%s: %v",what,error) {return false}
    a:asset.Asset
    if !testing.expectf(t,asset.asset_open(&a,bytes,context.temp_allocator)==.None,"%s: the file does not open",what) {return false}
    defer asset.asset_close(&a)
    checked:=asset.ui_check(&a,types)
    loaded:=false
    if view,view_error:=uitree.view(&a,types);view_error==.None {
        if linked,ok:=ui.tree_link(view,nil);ok {
            tree:ui.Widget_Tree
            resources:=ui.Tree_Resources{textures=make([]u32,len(linked.images),context.temp_allocator),fonts=make([]u8,len(linked.fonts),context.temp_allocator)}
            loaded=ui.tree_load(&tree,linked,resources,context.temp_allocator)
            if loaded {ui.tree_destroy(&tree)}
        }
    }
    if want,known:=expected.?;known && !testing.expectf(t,loaded==want,"%s: ui.tree_load says %v",what,loaded) {return false}
    return testing.expectf(t,checked==loaded,"%s: asset.ui_check says %v and ui.tree_load %v",what,checked,loaded)
}

// The records of a tree as a file and back: the same rows, table by table.
@(test)
ui_records_come_back_from_their_file_row_by_row :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    data:=ui_check_base()
    doc:asset.Document
    if !testing.expect_value(t,document(&doc,&types,UI_CHECK_ID,data,allocator=context.temp_allocator),asset.Error.None) {return}
    defer asset.document_destroy(&doc)
    bytes,error:=asset.document_bytes(&doc,context.temp_allocator)
    if !testing.expect_value(t,error,asset.Error.None) {return}
    a:asset.Asset
    if !testing.expect_value(t,asset.asset_open(&a,bytes,context.temp_allocator),asset.Error.None) {return}
    defer asset.asset_close(&a)
    testing.expect(t,asset.ui_check(&a,&types))
    view,view_error:=uitree.view(&a,&types)
    if !testing.expect_value(t,view_error,asset.Error.None) {return}
    same :: proc(t:^testing.T,a,b:[]$T,table:string) {
        testing.expectf(t,len(a)==len(b) && mem.compare(slice.to_bytes(a),slice.to_bytes(b))==0,"%s does not come back as it was written",table)
    }
    same(t,view.nodes,data.nodes,"nodes");same(t,view.styles,data.styles,"styles");same(t,view.variants,data.variants,"variants")
    same(t,view.components,data.components,"components")
    same(t,view.overrides,data.overrides,"overrides");same(t,view.images,data.images,"images");same(t,view.anims,data.anims,"anims")
    same(t,view.tracks,data.tracks,"tracks");same(t,view.keys,data.keys,"keys");same(t,view.parts,data.parts,"parts")
    same(t,view.anim_sets,data.anim_sets,"anim_sets");same(t,view.fonts,data.fonts,"fonts");same(t,view.style_infos,data.style_infos,"style_infos")
    same(t,view.grid_sizes,data.grid_sizes,"grid_sizes");same(t,view.responsive,data.responsive,"responsive")
    same(t,view.grid_tracks,data.grid_tracks,"grid_tracks");same(t,view.text,data.text,"text")
}

// Every field that links rows, set to the values around its limits, one at a
// time, and every table cut short: the check of the file and the loader agree.
@(test)
ui_check_refuses_what_tree_load_refuses_case_by_case :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    base_data:=ui_check_base()
    if !ui_check_same(t,&types,base_data,"the tree as built",true) {return}
    links:=make([dynamic]Ui_Link,context.temp_allocator)
    ui_check_links(&base_data,&links)
    for link in links {
        for v in 0..<ui_check_values(link) {
            runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
            d:=ui_check_clone(base_data)
            what:=ui_check_set(link,ui_check_moved(&base_data,&d,link.value),v)
            ui_check_same(t,&types,d,fmt.tprintf("%s=%s",link.name,what))
        }
    }
    TABLES :: [?]string{"nodes","styles","variants","components","overrides","images","anims","tracks","keys","parts","anim_sets","fonts","style_infos","grid_tracks","text","grid_sizes","responsive"}
    for table,i in TABLES {
        for rows in 0..<64 {
            runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
            d:=ui_check_clone(base_data)
            cut :: proc(list:^[]$T,rows:int) -> bool {
                if rows>=len(list) {return false}
                list^=list[:rows]
                return true
            }
            cuts:bool
            switch i {
            case 0: cuts=cut(&d.nodes,rows)
            case 1: cuts=cut(&d.styles,rows)
            case 2: cuts=cut(&d.variants,rows)
            case 3: cuts=cut(&d.components,rows)
            case 4: cuts=cut(&d.overrides,rows)
            case 5: cuts=cut(&d.images,rows)
            case 6: cuts=cut(&d.anims,rows)
            case 7: cuts=cut(&d.tracks,rows)
            case 8: cuts=cut(&d.keys,rows)
            case 9: cuts=cut(&d.parts,rows)
            case 10: cuts=cut(&d.anim_sets,rows)
            case 11: cuts=cut(&d.fonts,rows)
            case 12: cuts=cut(&d.style_infos,rows)
            case 13: cuts=cut(&d.grid_tracks,rows)
            case 14: cuts=cut(&d.text,rows)
            case 15: cuts=cut(&d.grid_sizes,rows)
            case 16: cuts=cut(&d.responsive,rows)
            }
            if !cuts {break}
            ui_check_same(t,&types,d,fmt.tprintf("%s cut to %d rows",table,rows))
        }
    }
}

// Chains of boxes around the depth a tree is built to.
@(test)
ui_check_refuses_what_tree_load_refuses_at_the_depth_limit :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    base_data:=ui_check_base()
    for boxes in ui.TREE_DEPTH-6..=ui.TREE_DEPTH+1 {
        runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
        // boxes nested in a chain, a text in the last one.
        d:=ui_check_clone(base_data)
        d.nodes=make([]ui.Tree_Node,boxes+1,context.temp_allocator)
        for &n,i in d.nodes {n.kind,n.parent=.Box,i32(i-1)}
        d.nodes[boxes].kind=.Text
        ui_check_same(t,&types,d,fmt.tprintf("%d boxes over a text",boxes))
        d.nodes=d.nodes[:boxes]
        ui_check_same(t,&types,d,fmt.tprintf("%d boxes",boxes),boxes<=ui.TREE_DEPTH)
    }
}

// A component is a use of the widget of another file: a file holds no other.
@(test)
a_ui_file_has_no_components_of_its_own :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    d:ui.Tree_Data
    d.styles=make([]ui.Node_Style,1,context.temp_allocator)
    d.nodes=make([]ui.Tree_Node,2,context.temp_allocator)
    d.nodes[0]={kind=.Box,parent=-1}
    d.nodes[1]={kind=.Component,parent=0,component=1}
    ui.tree_text_set(d.nodes[1].name[:],"card")
    d.component_nodes=make([]ui.Tree_Node,1,context.temp_allocator)
    d.component_nodes[0]={kind=.Box,parent=-1}
    d.components=make([]ui.Tree_Component,1,context.temp_allocator)
    d.components[0]=ui.tree_component_record("card",0,1)
    doc:asset.Document
    testing.expect_value(t,document(&doc,&types,UI_CHECK_ID,d,allocator=context.temp_allocator),asset.Error.Invalid)
    asset.document_init(&doc,asset.KIND_UI,UI_CHECK_ID,context.temp_allocator)
    defer asset.document_destroy(&doc)
    doc.kind_version=asset.UI_VERSION
    if !testing.expect_value(t,tables(&doc,&types,d),asset.Error.None) {return}
    bytes,error:=asset.document_bytes(&doc,context.temp_allocator)
    if !testing.expect_value(t,error,asset.Error.None) {return}
    a:asset.Asset
    if !testing.expect_value(t,asset.asset_open(&a,bytes,context.temp_allocator),asset.Error.None) {return}
    defer asset.asset_close(&a)
    testing.expect(t,!asset.ui_check(&a,&types),"the check of the file refuses it")
}

// Duplicate node names and incompatible per-kind bindings (including visual-only
// bind_selected on value controls) are refused identically by document,
// ui.tree_load, and asset.ui_check.
@(test)
ui_validation_enforces_unique_names_and_binding_compatibility :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    Case :: struct {
        name:string,
        kind:ui.Node_Kind,
        node_name:string,
        bind_value,bind_selected,bind_items,bind_key:string,
        valid:bool,
    }
    cases:=[]Case{
        {"duplicate name rejected",.Box,"title","","","","",false},
        {"Checkbox bind_selected without bind_value rejected",.Checkbox,"cb","","S.on","","",false},
        {"Slider bind_selected without bind_value rejected",.Slider,"sl","","S.on","","",false},
        {"Number bind_selected without bind_value rejected",.Number,"nm","","S.on","","",false},
        {"Selector bind_selected without bind_value rejected",.Selector,"se","","S.on","","",false},
        {"Dropdown bind_selected without bind_value rejected",.Dropdown,"dd","","S.on","","",false},
        {"Field bind_selected without bind_value rejected",.Field,"fd","","S.on","","",false},
        {"Button bind_value rejected",.Button,"fd","S.x","","","",false},
        {"Box bind_items rejected",.Box,"bx","","","S.xs","",false},
        {"List bind_key without bind_items rejected",.List,"ls","","","","id",false},
        {"Checkbox with bind_value accepted",.Checkbox,"cb","S.on","","","",true},
        {"Checkbox with bind_value and bind_selected accepted",.Checkbox,"cb","S.on","S.hi","","",true},
        {"Button with bind_selected accepted",.Button,"bt","","S.hi","","",true},
        {"Box with bind_selected accepted",.Box,"bx","","S.hi","","",true},
        {"Field with bind_value accepted",.Field,"fd","S.name","","","",true},
    }
    base_data:=ui_check_base()
    for c in cases {
        d:=ui_check_clone(base_data)
        nodes:=make([]ui.Tree_Node,len(d.nodes)+1,context.temp_allocator)
        copy(nodes,d.nodes)
        pool:=make([dynamic]u8,context.temp_allocator)
        append(&pool,..d.text)
        n:=ui.tree_node_record(&pool,0,{kind=c.kind,name=c.node_name,bind_value=c.bind_value,
            bind_selected=c.bind_selected,bind_items=c.bind_items,bind_key=c.bind_key})
        d.text=pool[:]
        nodes[len(d.nodes)]=n
        d.nodes=nodes
        // List needs one child node to satisfy tree structure.
        if c.kind==.List {
            with_child:=make([]ui.Tree_Node,len(d.nodes)+1,context.temp_allocator)
            copy(with_child,d.nodes)
            child:=ui.Tree_Node{kind=.Text,parent=i32(len(d.nodes)-1)}
            ui.tree_text_set(child.name[:],"ls_row")
            with_child[len(d.nodes)]=child
            d.nodes=with_child
        }
        doc:asset.Document
        err:=document(&doc,&types,UI_CHECK_ID,d,allocator=context.temp_allocator)
        if err==.None {asset.document_destroy(&doc)}
        testing.expectf(t,(err==.None)==c.valid,"%s: document err=%v want valid=%v",c.name,err,c.valid)
        ui_check_same(t,&types,d,c.name,c.valid)
    }
}

@(test)
every_node_string_is_bounded_by_the_text_table :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    d:=ui_check_base()
    for field,i in ui.tree_string_refs(&d.nodes[1]) {
        saved:=field^
        for ref in ([]ui.Tree_String{{max(u32),0},{1,max(u32)},{u32(len(d.text)),1}}) {
            field^=ref
            ui_check_same(t,&types,d,fmt.tprintf("string %d: %v",i,ref),false)
            tree:ui.Widget_Tree
            testing.expect(t,!ui.tree_load(&tree,d,{textures={1},fonts={1}},context.temp_allocator))
        }
        field^=saved
    }
}

@(test)
cook_validation_checks_tree_structure_and_resource_links :: proc(t:^testing.T) {
    data:=ui_check_base()
    testing.expect_value(t,validate(data,nil),asset.Error.None)
    data.nodes[1].parent=1
    testing.expect_value(t,validate(data,nil),asset.Error.Invalid)
    data.nodes[1].parent=0
    data.nodes[2].image=u16(len(data.images)+1)
    testing.expect_value(t,validate(data,nil),asset.Error.Invalid)
}

@(test)
prompt_and_reaction_records_round_trip_and_reject_bad_references :: proc(t:^testing.T) {
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    for c in ([]struct{node:string,valid:bool}{
        {`"kind":"Prompt","bind_action":"Interaction.action","hold":1`,true},
        {`"kind":"Prompt","bind_action":"Interaction.action","action":"jump"`,false},
        {`"kind":"Prompt","bind_action":""`,false},
        {`"kind":"Prompt","bind_action":false`,false},
        {`"kind":"Button","bind_action":"Interaction.action"`,false},
        {`"kind":"Box","bind_watch":"Ship.hull < 0.2","events":{"on_increase":"flash"}`,true},
        {`"kind":"Box","bind_watch":"Ship.hull","events":{"on_change":"missing"}`,false},
        {`"kind":"Box","bind_watch":"Ship.hull","events":{"on_decrease":1}`,false},
    }) {
        reading:=ui.Reading{raw=fmt.tprintf(`{{"version":1,"id":"00000000000000410000000000000002",
            "animations":{{"flash":{{"opacity":[1,0]}}}},"nodes":[{{%s}}]}}`,c.node)}
        data,_,ok:=ui.tree_source_read(&reading)
        if ok {ok=validate(data,nil)==.None}
        if !testing.expectf(t,ok==c.valid,"%s: %s",c.node,reading.problem) || !ok {continue}
        ui_check_same(t,&types,data,c.node,true)
        if data.nodes[0].kind==.Prompt {
            testing.expect_value(t,data.nodes[0].action.length,u32(0))
            testing.expect_value(t,ui.tree_string(data.text,data.nodes[0].bind_action),
                                 "Interaction.action")
            data.nodes[0].bind_action.offset=max(u32)
        } else {
            testing.expect_value(t,data.anim_sets[0].on_increase,ui.Anim(1))
            data.anim_sets[0].on_increase=2
        }
        ui_check_same(t,&types,data,c.node,false)
    }
}

@(test)
marker_and_button_records_validate_in_source_and_binary :: proc(t:^testing.T) {
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    for c in ([]struct{node:string,valid:bool}{
        {`"kind":"WorldMarker","bind_position":"Hud.point","world_offset":[1,2,3]`,true},
        {`"kind":"WorldMarker","bind_target":"Hud.goal","clamp_to_screen":true,"margin":10`,true},
        {`"kind":"WorldMarker","bind_target":"Hud.goal","world_offset":2`,false},
        {`"kind":"WorldMarker","bind_target":"Hud.goal","vector":{"path":"M0 0L8 2L6 4Z"}`,true},
        {`"kind":"WorldMarker"`,false},
        {`"kind":"WorldMarker","bind_target":"Hud.goal","bind_position":"Hud.point"`,false},
        {`"kind":"WorldMarker","bind_target":"Hud.goal","margin":-1`,false},
        {`"kind":"WorldMarker","bind_target":"Hud.goal","fade_distance":2,"max_distance":1`,false},
        {`"kind":"Button","bind_target":"Hud.goal","signal":{"action":"Activate","index":0}`,true},
        {`"kind":"Button","signal":{"action":"Reset"}`,true},
        {`"kind":"Button","bind_target":"","signal":{"action":"Reset"}`,false},
        {`"kind":"Button","signal":{"action":"Toggle","index":0}`,false},
        {`"kind":"Button","signal":{"action":"Activate","index":-1}`,false},
        {`"kind":"Button","signal":{"action":"Unlock"}`,false},
        {`"kind":"Button","signal":{"component":1}`,false},
        {`"kind":"Button","bind_target":"Hud.goal"`,false},
        {`"kind":"Text","signal":{"action":"Toggle"}`,false},
    }) {
        reading:=ui.Reading{raw=fmt.tprintf(`{{"version":1,"id":"00000000000000410000000000000002",
            "nodes":[{{%s}}]}}`,c.node)}
        data,_,ok:=ui.tree_source_read(&reading)
        if ok {ok=validate(data,nil)==.None}
        if !testing.expectf(t,ok==c.valid,"%s: %s",c.node,reading.problem) || !ok {continue}
        ui_check_same(t,&types,data,c.node,true)
        n:=&data.nodes[0]
        if n.kind==.Button {n.signal.index=-1}
        else if n.bind_position.length>0 {n.bind_position.offset=max(u32)}
        else {n.marker.world_offset.y=math.nan_f32()}
        ui_check_same(t,&types,data,c.node,false)
    }
}

@(test)
grid_cells_and_what_binds_them_keep_in_source_and_binary :: proc(t:^testing.T) {
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    for keys in ([]string{`"col":2,"row":0,"col_span":2,"row_span":3`,
        `"bind_col":"Pack.col","bind_row":"Pack.row","bind_col_span":"Pack.wide","bind_row_span":"Pack.high"`}) {
        reading:=ui.Reading{raw=fmt.tprintf(`{{"version":1,"id":"00000000000000410000000000000002",
            "nodes":[{{"kind":"Box","columns":6,"direction":"grid","children":[{{"kind":"Box",%s}}]}}]}}`,keys)}
        data,_,ok:=ui.tree_source_read(&reading)
        if !testing.expect(t,ok,reading.problem) {continue}
        ui_check_same(t,&types,data,keys,true)
        n:=&data.nodes[1]
        if n.bind_col.length==0 {
            testing.expect(t,n.layout.col==ui.grid_at(2) && n.layout.row==ui.grid_at(0) && n.layout.col_span==2 && n.layout.row_span==3)
            continue
        }
        testing.expect_value(t,ui.tree_string(data.text,n.bind_row_span),"Pack.high")
        n.bind_row_span.offset=max(u32)
        ui_check_same(t,&types,data,keys,false)
    }
}

@(test)
fill_programs_survive_style_inheritance_and_cooking :: proc(t:^testing.T) {
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    reading:=ui.Reading{raw=`{"version":1,"id":"00000000000000410000000000000002",
        "styles":{"display":{"fill":"#50d9ff","program":"Ui_Phosphor",
                  "program_values":[0.4,64,0.2,0.3]},
                  "glass":{"program":"Ui_Frosted_Glass","fill":"#adcfe440","backdrop_blur":12,
                  "program_values":[0.25,0.1,0.4,3]},
                  "reveal":{"extends":"display","program":"Ui_Hologram",
                  "program_values":[1,0.2,3,0.8]}},
        "nodes":[{"kind":"Box","style":"display"},{"kind":"Box","style":"glass"},
                 {"kind":"Image","style":"reveal","bind_value":"Ship.power"},
                 {"kind":"Box","look":{"program":"Ui_Signal_Noise",
                  "program_values":[0.3,24,2,0.6]}}]}`}
    data,_,ok:=ui.tree_source_read(&reading)
    if !testing.expectf(t,ok,"%s",reading.problem) {return}
    bytes,err:=encode(&types,UI_CHECK_ID,data,{},context.temp_allocator)
    if !testing.expect_value(t,err,asset.Error.None) {return}
    file:asset.Asset
    if !testing.expect_value(t,asset.asset_take(&file,bytes,context.temp_allocator),asset.Error.None) {return}
    defer asset.asset_close(&file)
    read,problem:=uitree.view(&file,&types)
    if !testing.expect_value(t,problem,asset.Error.None) {return}
    linked,valid:=ui.tree_link(read,nil)
    if !testing.expect(t,valid) {return}
    tree:ui.Widget_Tree
    if !testing.expect(t,ui.tree_load(&tree,linked,{})) {return}
    defer ui.tree_destroy(&tree)
    for c,i in ([]struct{name:string,values:[4]f32}{
        {"Ui_Phosphor",{0.4,64,0.2,0.3}},{"Ui_Frosted_Glass",{0.25,0.1,0.4,3}},
        {"Ui_Hologram",{1,0.2,3,0.8}},{"Ui_Signal_Noise",{0.3,24,2,0.6}},
    }) {
        style:=tree.styles[tree.nodes[i].style]
        testing.expect_value(t,base.text_get(style.program[:]),c.name)
        testing.expect_value(t,style.program_values,c.values)
    }
    testing.expect_value(t,tree.styles[tree.nodes[1].style].backdrop_blur,f32(12))
    testing.expect_value(t,tree.styles[tree.nodes[2].style].fill,ui.Color{80,217,255,255})
    for &v in data.styles[data.nodes[0].style].program_values {
        saved:=v
        v=math.nan_f32()
        testing.expect_value(t,validate(data,nil),asset.Error.Invalid)
        v=saved
    }
}
