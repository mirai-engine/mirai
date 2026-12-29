package asset

import "mirai:std/base"
import "mirai:std/serial"
import uf "mirai:std/ui_format"

// .ui: a tree of widgets as records.
//
//   nodes       the widgets in pre-order: kind, parent, name, text, layout, style, image, animations and bindings
//   styles      colors, radius and the style of the text of a node
//   images      texture (an asset id), the part of it shown and the borders of its nine slice
//   anims       animations: tracks that play together, or other animations in sequence or in parallel
//   tracks      a property and its keys
//   keys        those of std/anim: time, value, ease and interpolation
//   parts       the animations a sequence or a parallel plays
//   anim_sets   the animation a node plays on visibility, clicks or bound changes
//   fonts       the .font assets the styles name
//   grid_tracks  ranges of column widths and row heights in grid_sizes
//   responsive   conditional layout and look patches of nodes and styles
//   tokens       values by name that styles and other files take
//   token_uses   which values of styles name them
//   params       the parameters of the widget this file is, and where each goes
//   text        bulk u8: the texts of nodes, UTF-8, by offset and length; that of a localized node is its key in the .strings
//
// A component names another .ui, once: nodes are uses of the widget that file
// is, and a style or a token can come from it. What a use expands into joins
// the records when they are loaded; no file holds it.
//
// The rows are the records of ui.Tree_Data: the ui package declares and
// loads them, and this one stores them as it does any typed table. What the
// structure of both is judged by is in std/ui_format. Only cook/uitree writes these tables.

UI_VERSION :: 28

UI_TABLE_STATES :: "states"
UI_TABLE_SETS :: "sets"
UI_TABLE_NODES :: "nodes"
UI_TABLE_STYLES :: "styles"
UI_TABLE_VARIANTS :: "variants"
UI_TABLE_COMPONENTS :: "components"
UI_TABLE_OVERRIDES :: "overrides"
UI_TABLE_IMAGES :: "images"
UI_TABLE_ANIMS :: "anims"
UI_TABLE_TRACKS :: "tracks"
UI_TABLE_KEYS :: "keys"
UI_TABLE_PARTS :: "parts"
UI_TABLE_ANIM_SETS :: "anim_sets"
UI_TABLE_FONTS :: "fonts"
UI_TABLE_STYLE_INFOS :: "style_infos"
UI_TABLE_GRID_TRACKS :: "grid_tracks"
UI_TABLE_GRID_SIZES :: "grid_sizes"
UI_TABLE_RESPONSIVE :: "responsive"
UI_TABLE_TOKENS :: "tokens"
UI_TABLE_TOKEN_USES :: "token_uses"
UI_TABLE_PARAMS :: "params"
UI_TABLE_TEXT :: "text"

// The fields of the records that refer to other rows, read by name whatever
// the layout of the file.
@(private="file") Ui_Layout_Links :: struct {tracks,row_tracks:u16}
@(private="file") Ui_Range :: struct {first,count:u32}
@(private="file") Ui_Node_Links :: struct {
    responsive:Ui_Range,
    set_first,set_count:u32,back:bool,drop_mode:u8,
    kind:u8,parent:i32,style,image,anims,component:u16,component_fields:u32,
    name:[64]u8 `mirai:"text"`,layout:Ui_Layout_Links,flags:u16,
    text,value,tag,accepts,ghost,draw,variant,data,action:uf.Tree_String,
    bind_value,bind_visible,bind_selected,bind_disabled:uf.Tree_String,
    bind_items,bind_key,bind_image,bind_tint,bind_variant,bind_action,bind_watch:uf.Tree_String,
    bind_target,bind_position:uf.Tree_String,
    bind_col,bind_row,bind_col_span,bind_row_span:uf.Tree_String,
    marker:uf.Marker,
    signal:uf.Button_Signal,
    nav:[4]uf.Tree_String,
}
@(private="file") Ui_Component_Links :: struct {name:[64]u8 `mirai:"text"`,widget:base.Asset_Id}
@(private="file") Ui_Override_Links :: struct {instance:u32,node:[64]u8 `mirai:"text"`,fields:u32,values:Ui_Node_Links}
@(private="file") Ui_Font_Links :: struct {font:u8}
@(private="file") Ui_Image_Links :: struct {vector:uf.Vector_Path,texture:base.Asset_Id}
@(private="file") Ui_Font_Row :: struct {font:base.Asset_Id}
@(private="file") Ui_Style_Links :: struct {text:Ui_Font_Links}
@(private="file") Ui_Patch_Links :: struct {values:Ui_Style_Links}
@(private="file") Ui_Variant_Links :: struct {style:u16,patch:Ui_Patch_Links}
@(private="file") Ui_Style_Info_Links :: struct {from:u16,responsive:Ui_Range}
@(private="file") Ui_Responsive_Links :: struct {values:Ui_Style_Links}

@(private="file") Ui_Anim_Links :: struct {kind:u8,first,count:u32}
@(private="file") Ui_Track_Links :: struct {first_key,key_count:u32}
@(private="file") Ui_Key_Time :: struct {time:f32}
@(private="file") Ui_Set_Links :: struct {
    shown,hidden,clicked,on_change,on_decrease,on_increase:u16,
}

// Whether the records of a .ui are a tree that can be built (ui.tree_load
// asks the same): the nodes come in pre-order under boxes, no deeper than
// uf.TREE_DEPTH, and a List holds one node; a node built names a style, an
// image, a set of animations, a text and grid tracks that exist; a clip names
// tracks and a track keys that exist, in time order; a sequence or a parallel
// plays animations of earlier rows; the clips together name no more tracks
// and keys, and the groups no more parts, than their tables hold; and a set
// names animations that exist. The values themselves (enums, numbers, texts)
// are for whoever checks them against the schema.
ui_check :: proc(a:^Asset,types:^Types) -> bool {
    if kind_check(a,KIND_UI,UI_VERSION)!=.None {return false}
    rows :: proc(a:^Asset,types:^Types,name:string,$T:typeid) -> (list:[]T,ok:bool) {
        if _,found:=asset_table(a,name);!found {return nil,true}
        error:Error
        list,error=asset_rows(a,types,name,"",T)
        return list,error==.None
    }
    count :: proc(a:^Asset,name:string) -> int {
        table,found:=asset_table(a,name)
        return found?table.rows:0
    }
    nodes:=rows(a,types,UI_TABLE_NODES,Ui_Node_Links) or_return
    states:=rows(a,types,UI_TABLE_STATES,uf.Assignment) or_return
    actions:=rows(a,types,UI_TABLE_SETS,uf.Assignment) or_return
    for &s,i in states {
        if !uf.assignment_valid(&s,true) {return false}
        for &other in states[:i] {if other.path==s.path {return false}}
    }
    for &s in actions {if !uf.assignment_valid(&s,false) {return false}}
    for &n in nodes {if !uf.node_actions_valid(&n,len(actions)) {return false}}
    anims:=rows(a,types,UI_TABLE_ANIMS,Ui_Anim_Links) or_return
    tracks:=rows(a,types,UI_TABLE_TRACKS,Ui_Track_Links) or_return
    keys:=rows(a,types,UI_TABLE_KEYS,Ui_Key_Time) or_return
    parts:=rows(a,types,UI_TABLE_PARTS,u16) or_return
    sets:=rows(a,types,UI_TABLE_ANIM_SETS,Ui_Set_Links) or_return
    components:=rows(a,types,UI_TABLE_COMPONENTS,Ui_Component_Links) or_return
    overrides:=rows(a,types,UI_TABLE_OVERRIDES,Ui_Override_Links) or_return
    for &o in overrides {if !uf.node_actions_valid(&o.values,len(actions)) {return false}}
    variants:=rows(a,types,UI_TABLE_VARIANTS,Ui_Variant_Links) or_return
    styled:=rows(a,types,UI_TABLE_STYLES,Ui_Style_Links) or_return
    infos:=rows(a,types,UI_TABLE_STYLE_INFOS,Ui_Style_Info_Links) or_return
    font_rows:=rows(a,types,UI_TABLE_FONTS,Ui_Font_Row) or_return
    styles,images,fonts:=count(a,UI_TABLE_STYLES),count(a,UI_TABLE_IMAGES),len(font_rows)
    image_rows:=rows(a,types,UI_TABLE_IMAGES,Ui_Image_Links) or_return
    grids:=rows(a,types,UI_TABLE_GRID_TRACKS,Ui_Range) or_return
    rules:=rows(a,types,UI_TABLE_RESPONSIVE,Ui_Responsive_Links) or_return
    text,sizes:=count(a,UI_TABLE_TEXT),count(a,UI_TABLE_GRID_SIZES)
    for &image in image_rows {
        if !uf.vector_valid(image.vector,text) || image.vector.path.length>0 && image.texture!={} {return false}
    }
    fits :: proc(run:Ui_Range,limit:int) -> bool {return u64(run.first)+u64(run.count)<=u64(limit)}
    if len(grids)>int(max(u16)) {return false}
    for grid in grids {if grid.count==0 || !fits(grid,sizes) {return false}}
    for rule in rules {if !uf.style_font_exists(rule.values.text.font,fonts) {return false}}
    for node in nodes {if !fits(node.responsive,len(rules)) {return false}}
    for o in overrides {if !fits(o.values.responsive,len(rules)) {return false}}
    for font in font_rows {if font.font=={} {return false}}
    for variant in variants {if int(variant.style)>=max(styles,1) || !uf.style_font_exists(variant.patch.values.text.font,fonts) {return false}}
    for style in styled {if !uf.style_font_exists(style.text.font,fonts) {return false}}
    if len(infos)>styles {return false}
    for info in infos {if int(info.from)>len(components) || !fits(info.responsive,len(rules)) {return false}}
    if !ui_components_check(nodes,components,overrides,styles,images,len(sets),text,len(grids)) {return false}
    if len(anims)>=int(max(u16)) {return false}
    clip_tracks,clip_keys,group_parts:=0,0,0
    for anim,at in anims {
        switch uf.Anim_Kind(anim.kind) {
        case .Clip:
            if u64(anim.first)+u64(anim.count)>u64(len(tracks)) || anim.count>uf.TREE_CLIP_TRACKS {return false}
            clip_tracks+=int(anim.count)
            for track in tracks[anim.first:][:anim.count] {
                if u64(track.first_key)+u64(track.key_count)>u64(len(keys)) {return false}
                run:=keys[track.first_key:][:track.key_count]
                for key,k in run {
                    if !finite(key.time) || key.time<0 || k>0 && key.time<run[k-1].time {return false}
                }
                clip_keys+=len(run)
            }
        case .Sequence,.Parallel:
            if u64(anim.first)+u64(anim.count)>u64(len(parts)) {return false}
            group_parts+=int(anim.count)
            for part in parts[anim.first:][:anim.count] {
                if part==0 || int(part)>at {return false}
            }
        case:
            return false
        }
    }
    // ui.tree_load sizes the library the animations are copied into by these tables.
    if clip_tracks>max(len(tracks),1) || clip_keys>max(len(keys),1) || group_parts>max(len(parts),1) {return false}
    for set in sets {
        set:=set
        for state in (^[size_of(Ui_Set_Links)/size_of(u16)]u16)(&set) {
            if int(state)>len(anims) {return false}
        }
    }
    return true
}

@(private="file")
ui_components_check :: proc(nodes:[]Ui_Node_Links,components:[]Ui_Component_Links,overrides:[]Ui_Override_Links,styles,images,sets,text,grids:int) -> bool {
    if len(components)>=int(max(u16)) || len(nodes)>65535 {return false}
    for &component,i in components {
        name:=serial.text_field(component.name[:])
        if name=="" || len(name)>=len(component.name) || component.widget=={} {return false}
        for &earlier in components[:i] {if serial.text_field(earlier.name[:])==name {return false}}
    }
    for &override in overrides {
        if !uf.node_strings_valid(&override.values,text) || int(override.instance)>=len(nodes) || uf.Node_Kind(nodes[override.instance].kind)!=.Component || override.fields&uf.NODE_FIELDS_UNKNOWN!=0 {return false}
        name:=serial.text_field(override.node[:])
        if name=="" || len(name)>=len(override.node) {return false}
    }
    subtree:=make([]i32,len(nodes),context.temp_allocator)
    depths:=make([]int,len(nodes),context.temp_allocator)
    for &source,at in nodes {
        if source.parent<-1 || int(source.parent)>=at {return false}
        kind:=uf.Node_Kind(source.kind)
        if kind>max(uf.Node_Kind) || !uf.world_fields_valid(kind,source.bind_target.length>0,
            source.bind_position.length>0,source.marker,source.signal) {return false}
        if source.parent>=0 {
            holder:=uf.Node_Kind(nodes[source.parent].kind)
            if !uf.node_kind_holds(holder) && holder!=.Component || int(source.parent+subtree[source.parent])+1!=at {return false}
        }
        if !uf.child_count_valid(nodes,at) {return false}
        for ancestor:=source.parent;ancestor>=0;ancestor=nodes[ancestor].parent {subtree[ancestor]+=1}
        depth:=depths[source.parent]+1 if source.parent>=0 else 0
        if depth>=uf.TREE_DEPTH || source.component_fields&uf.NODE_FIELDS_UNKNOWN!=0 {return false}
        depths[at]=depth
        name:=serial.text_field(source.name[:])
        if len(name)>=len(source.name) {return false}
        if name!="" {
            for &earlier in nodes[:at] {if serial.text_field(earlier.name[:])==name {return false}}
        }
        if !uf.node_strings_valid(&source,text) {return false}
        if problem,_:=uf.node_bindings_check(kind,uf.node_bindings(&source));problem!=.None {return false}
        if kind==.Component {
            // Its nodes, what overrides them and the Slot that takes what it holds are checked when the two load together.
            if source.component==0 || int(source.component)>len(components) || name=="" {return false}
            continue
        }
        if source.component!=0 || int(source.style)>=max(styles,1) || int(source.image)>images || int(source.anims)>sets {return false}
        if int(max(source.layout.tracks,source.layout.row_tracks))>grids {return false}
    }
    return true
}
