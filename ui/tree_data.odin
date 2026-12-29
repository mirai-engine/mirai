package ui

import "base:runtime"
import "core:fmt"
import "core:reflect"
import "mirai:std/base"
import "mirai:std/serial"
import std_anim "mirai:std/anim"
import uf "mirai:std/ui_format"

// Flat tables shared by the JSON loader and cooked assets. tree_load builds a Widget_Tree.
TREE_NAME_CAPACITY :: 64

// The structure of the records, which the check of a .ui file judges by too.
Node_Kind :: uf.Node_Kind
Marker :: uf.Marker
Button_Signal :: uf.Button_Signal
world_fields_valid :: uf.world_fields_valid
Drop_Mode :: uf.Drop_Mode
Node_Kinds :: uf.Node_Kinds
node_kind_holds :: uf.node_kind_holds
Node_Field :: uf.Node_Field
Node_Fields :: uf.Node_Fields
NODE_FIELDS_UNKNOWN :: uf.NODE_FIELDS_UNKNOWN
Anim_Kind :: uf.Anim_Kind
TREE_DEPTH :: uf.TREE_DEPTH
TREE_CLIP_TRACKS :: uf.TREE_CLIP_TRACKS
FONT_CAPACITY :: uf.FONT_CAPACITY
FONT_TREE :: uf.FONT_TREE

// A text of the records: bytes of Tree_Data.text, UTF-8.
Tree_String :: uf.Tree_String
tree_string_refs :: uf.node_strings

Tree_State :: uf.Assignment
Local_Scope :: struct {first,count,owner:u32} // owner: component root plus one, zero for the file

// Each binding, template and assignment reads locals from the file that supplied it.
LOCAL_TEXT :: len(Binding)
LOCAL_VALUES :: LOCAL_TEXT+1
LOCAL_NODE :: LOCAL_VALUES+1
Local_Scopes :: [LOCAL_NODE+1]Local_Scope
Tree_Node :: struct {
    set_first,set_count:u32,
    locals:Local_Scopes `mirai:"transient"`,
    kind:Node_Kind,
    parent:i32, // row of the Box that holds it; -1: a root. Rows go in pre-order
    name:[TREE_NAME_CAPACITY]u8 `mirai:"text"`,
    text:Tree_String, // Localized: its key in the .strings of the game
    layout:Layout,
    responsive:Style_Rules,
    layout_own:Style_Keys, // what of its layout is its own: the rest comes from its style when that gives it
    float:Float,
    clip:bool,
    block:bool,
    layer:Layer_Style,
    selected,disabled:bool,
    variant:Tree_String,
    component:u16, // component row plus one; Component nodes only
    component_fields:Node_Fields,
    data:Tree_String, // Component: the path the paths of its widget that start with @ start at
    style:u16, // row of styles
    image:u16, // row of images plus one; 0: none
    anims:u16, // row of anim_sets plus one; 0: none
    // Paths of the data of the game (tree_bind): what the node shows and does by them.
    bind_value:Tree_String,
    bind_visible:Tree_String,
    bind_selected,bind_disabled:Tree_String,
    bind_items:Tree_String, // a List: an array of structs or of entities, whose elements the node it holds binds
    bind_key:Tree_String,   // a List: the field of its element that tells its items apart; an entity tells itself apart
    bind_image:Tree_String, // an Image: a texture, as an asset id
    bind_tint:Tree_String,  // a color in place of its fill, linear RGBA in floats or display RGBA in bytes
    bind_variant:Tree_String, // a text or an enum: the name of the variant
    bind_action:Tree_String, // input action name of a Prompt
    bind_target,bind_position:Tree_String,
    bind_col,bind_row,bind_col_span,bind_row_span:Tree_String, // in place of its cell in a Grid: whole numbers, the first column and row 0
    marker:Marker,
    signal:Button_Signal,
    bind_watch:Tree_String, // expression for change events, defaults to bind_value
    index:u16,  // what a Switcher builds when it binds no value
    count:u16,  // how many times a List builds its node when it binds no array
    segments:u8, // Progress, zero inherits the style
    value:Tree_String, // scalar a Radio writes
    back:bool,
    limit:u16,  // bytes a Field takes; 0: as many as its value holds
    delay:f32,  // seconds a Tooltip waits; 0: TOOLTIP_DELAY
    drop_mode:Drop_Mode,
    tag,accepts:Tree_String, // what a Draggable carries; what a Drop takes, empty for anything
    ghost:Tree_String, // the node built under the pointer while it is dragged; empty: a copy of it
    particle:base.Asset_Id, // the .particle a Particles plays
    draw:Tree_String, // a Draw: the name a procedure of the game draws it by, @(draw="name")
    flags:Node_Flags,
    action:Tree_String, // the input action a Button takes or a Prompt shows
    hold:f32,
    range:[3]f32,
    nav:[4]Tree_String, // up, right, down, left
    order:i16,
}
// A name in braces of the text of a node, "{coins}" or "{time:mm:ss}", and
// the path of the game it shows: the text names it the same in every language.
TREE_FIELD_NAME_CAPACITY :: 32

// The nodes a named style is for: a node is offered the styles of its family.
Style_Family :: enum u8 {Box, Text, Control}

// What is known of a style by its row: its name and what its names resolve
// to when a tree is written and linked (tree_settle). Only its layout and
// blur reach the nodes, at load.
Tree_Style_Info :: struct {
    name:[TREE_NAME_CAPACITY]u8 `mirai:"text"`, // empty: no style, the own look of the node that has it, or the override of the style it extends
    family:Style_Family,
    defaults:Node_Kinds, // the kinds whose new nodes take this style; a kind is in one style of a file at most
    from:u16, // row plus one of the component whose file has the style of this name: this row is that style once linked; 0: its own
    extends:[TREE_NAME_CAPACITY]u8 `mirai:"text"`, // the style it takes what it does not set from, here or in a file its tree links; empty: none
    sets:Style_Keys, // what it sets itself, with an extends; its layout and blur also without
    layout:Layout,   // of the nodes that take it, in what layout_keys says
    responsive:Style_Rules,
    layout_keys:Style_Keys, // what of layout it gives: what it sets and what it extends
    blur:f32,        // of what is behind the nodes that take it
}
// A value of a file by name: changing it reaches every style that names it.
Tree_Token :: struct {
    name:[TREE_NAME_CAPACITY]u8 `mirai:"text"`,
    numeric:bool, // a number, not a color
    color:Color,
    number:f32,
}
// A value of a style, or of a rule of it (variant and states), that a token
// gives.
Tree_Token_Use :: struct {
    style:u16, // row of styles
    variant:[TREE_NAME_CAPACITY]u8 `mirai:"text"`,
    states:Style_States,
    key:Style_Key,
    token:[TREE_NAME_CAPACITY]u8 `mirai:"text"`,
}
// A parameter of the widget of this file: what a use says by name and where it
// goes, a field of one of its nodes (empty node: its root) or, past a use it
// holds, a parameter of that widget. tree_link leaves them flat: each a path of
// names and a field, as an override reaches them.
Tree_Param :: struct {
    name:[TREE_NAME_CAPACITY]u8 `mirai:"text"`,
    node:[TREE_NAME_CAPACITY]u8 `mirai:"text"`,
    field:Tree_Param_Field,
    param:[TREE_NAME_CAPACITY]u8 `mirai:"text"`, // a parameter of the use at node; empty: field of node
}
Tree_Param_Field :: enum u8 {
    Text,Style,Data,Bind_Value,Bind_Visible,Bind_Selected,Bind_Disabled,Bind_Items,Bind_Key,
    Bind_Image,Bind_Tint,Bind_Variant,Variant,Action,Tag,Accepts,Bind_Action,Bind_Watch,Bind_Target,Bind_Position,
    Bind_Col,Bind_Row,Bind_Col_Span,Bind_Row_Span,
}
Tree_Font :: struct {
    font:base.Asset_Id, // a .font
}
Tree_Image :: struct {
    vector:uf.Vector_Path,
    name:[TREE_NAME_CAPACITY]u8 `mirai:"text"`, // what <img=name> of a Rich_Text shows
    texture:base.Asset_Id,
    uv:Rect, // the part of the texture shown; all zero: the whole
    border,border_uv:[4]f32,
    fit:Image_Fit,
    mode:Image_Mode, // how it takes the fill of its node
    frames:[2]u16, // columns and rows of a sheet of sprites; 0: one
}
Tree_Track :: struct {
    property:Anim_Property,
    first_key,key_count:u32, // rows of keys, in time order
}
Tree_Anim :: struct {
    kind:Anim_Kind,
    loop:std_anim.Loop,
    first,count:u32, // rows of tracks for a Clip, of parts for a Sequence or a Parallel
    name:[TREE_NAME_CAPACITY]u8 `mirai:"text"`, // what the game names to play it on a node
}

Tree_Data :: struct {
    provider_roots:[]string, // namespaces supplied by the host during widget expansion
    states,sets:[]Tree_State,
    component_states:[]Tree_State, // linked declarations, shared by the uses of each widget
    nodes:[]Tree_Node,
    styles:[]Node_Style,
    variants:[]Tree_Style_Variant,
    components:[]Tree_Component,
    component_nodes:[]Tree_Node, // what tree_link expands the widgets of components into; no file holds it
    overrides:[]Tree_Override,
    images:[]Tree_Image,
    anims:[]Tree_Anim,     // an Anim is its row plus one
    tracks:[]Tree_Track,
    keys:[]std_anim.Keyframe,
    parts:[]Anim,          // what the groups play: animations of earlier rows
    anim_sets:[]Anim_Set,
    fonts:[]Tree_Font,
    style_infos:[]Tree_Style_Info, // by row of styles; fewer rows: the rest have none
    responsive:[]Responsive_Rule,
    grid_sizes:[]Size,
    grid_tracks:[]Grid_Tracks, // the columns and rows named by a Grid
    text:[]u8, // the texts of nodes
    tokens:[]Tree_Token,         // values by name that styles and other files take
    token_uses:[]Tree_Token_Use, // which values of styles name them
    params:[]Tree_Param,         // of the widget of this file
}

// A text of the records; empty when it is outside them.
tree_string :: proc "contextless" (text:[]u8,s:Tree_String) -> string {
    if u64(s.offset)+u64(s.length)>u64(len(text)) {return ""}
    return string(text[s.offset:][:s.length])
}
// Adds a text to the texts of records under construction.
tree_string_add :: proc(text:^[dynamic]u8,s:string) -> Tree_String {
    if s=="" {return {}}
    at:=len(text)
    if len(s)>int(max(u32))-at {return {max(u32),1}}
    if _,err:=append(text,s);err!=nil {return {max(u32),1}}
    return {u32(at),u32(len(s))}
}

// What the records name and the renderer holds, by row: for each image, what
// Quad.data is for its texture and the size of that texture in texels (none:
// unknown, as a fit that keeps proportions then stretches); for each font, the
// index of its face in the font of the context; for each style, the id of the
// ui program its fill names (0: none, or not found).
Tree_Resources :: struct {
    textures:[]u32,
    sizes:[][2]f32,
    fonts:[]u8,
    programs:[]u32,
}

// Fills a text field of a record, cut at a character boundary when longer.
tree_text_set :: proc "contextless" (field:[]u8,text:string) {
    if len(field)==0 {return}
    // A resolved path may still refer to the same field.
    count:=min(len(text),len(field)-1)
    for count>0 && count<len(text) && text[count]&0xc0==0x80 {count-=1}
    copy(field,text[:count])
    for &b in field[count:] {b=0}
}

@(private)
tree_finite :: proc "contextless" (values:..f32) -> bool {
    for value in values {if value-value!=0 {return false}}
    return true
}
@(private)
tree_layout_finite :: proc "contextless" (l:Layout,f:Float) -> bool {
    return l.auto_fit_min>=0 && tree_finite(l.aspect,l.auto_fit_min,l.width.value,l.width.min,l.width.max,l.height.value,l.height.min,l.height.max,l.gap,
        l.padding[0],l.padding[1],l.padding[2],l.padding[3],f.offset.x,f.offset.y)
}

// Whether every enum inside a value of the type holds one of its named
// values: a file holds any number where its record has an enum.
@(private)
tree_enums_named :: proc(value:rawptr,type:^runtime.Type_Info) -> bool {
    #partial switch variant in runtime.type_info_base(type).variant {
    case ^runtime.Type_Info_Enum:
        _,named:=reflect.enum_name_from_value_any(any{value,type.id})
        return named
    case ^runtime.Type_Info_Struct:
        for i in 0..<variant.field_count {
            if !tree_enums_named(rawptr(uintptr(value)+variant.offsets[i]),variant.types[i]) {return false}
        }
    case ^runtime.Type_Info_Array:
        #partial switch _ in runtime.type_info_base(variant.elem).variant {
        case ^runtime.Type_Info_Enum,^runtime.Type_Info_Struct,^runtime.Type_Info_Array:
            for i in 0..<variant.count {
                if !tree_enums_named(rawptr(uintptr(value)+uintptr(i*variant.elem_size)),variant.elem) {return false}
            }
        }
    }
    return true
}
@(private)
tree_rows_named :: proc(rows:[]$T) -> bool {
    for &row in rows {if !tree_enums_named(&row,type_info_of(T)) {return false}}
    return true
}

Tree_Problem_Kind :: enum u8 {
    None,
    Duplicate_Name,
    Invalid_Progress_Range,
    Invalid_Navigation,
    Invalid_Radio,
    Invalid_World_Fields,
    Unsupported_Binding,
    Selected_Without_Value,
    Key_Without_Items,
}

Tree_Problem :: struct {
    kind:Tree_Problem_Kind,
    node:int,        // row in data.nodes; -1 if none
    other:int,       // Duplicate_Name: earlier row with the same name
    binding:Binding, // binding problem: which binding failed
}

// The set of non-empty bindings on a node record.
tree_node_bindings :: uf.node_bindings

// Single shared structural validator for .ui records, called by tree_load,
// cook/uitree, and mirai ui write/check: enforces unique
// non-empty node names and binding compatibility per Node_Kind.
tree_validate :: proc(nodes:[]Tree_Node,text:[]u8) -> (problem:Tree_Problem,ok:bool) {
    for &n,i in nodes {
        if !world_fields_valid(n.kind,n.bind_target.length>0,n.bind_position.length>0,n.marker,n.signal) {
            return {kind=.Invalid_World_Fields,node=i},false
        }
        if !navigation_valid(nodes,i,text) {return {kind=.Invalid_Navigation,node=i},false}
        if n.kind!=.Component && (n.value.length!=0 && (n.kind!=.Radio || n.bind_value.length==0) ||
           n.kind==.Radio && n.bind_value.length!=0 && n.value.length==0) {
            return {kind=.Invalid_Radio,node=i},false
        }
        if n.kind==.Progress && !progress_range_valid(n.range) {return {kind=.Invalid_Progress_Range,node=i},false}
        name:=serial.text_field(n.name[:])
        if name!="" {
            for &earlier,j in nodes[:i] {
                if serial.text_field(earlier.name[:])==name {
                    return {kind=.Duplicate_Name,node=i,other=j},false
                }
            }
        }
        kind,bad:=uf.node_bindings_check(n.kind,tree_node_bindings(&n))
        switch kind {
        case .None:
        case .Unsupported:            return {kind=.Unsupported_Binding,node=i,binding=bad},false
        case .Selected_Without_Value: return {kind=.Selected_Without_Value,node=i,binding=bad},false
        case .Key_Without_Items:      return {kind=.Key_Without_Items,node=i,binding=bad},false
        }
    }
    return {node=-1},true
}

BIND_NAMES :: [Binding]string{
    .Value="bind_value",.Visible="bind_visible",.Selected="bind_selected",
    .Disabled="bind_disabled",.Items="bind_items",.Key="bind_key",.Image="bind_image",
    .Tint="bind_tint",.Variant="bind_variant",.Action="bind_action",.Watch="bind_watch",
    .Target="bind_target",.Position="bind_position",
    .Col="bind_col",.Row="bind_row",.Col_Span="bind_col_span",.Row_Span="bind_row_span",
}

// Human-readable explanation of a Tree_Problem for CLI, editor and tests.
tree_problem_text :: proc(nodes:[]Tree_Node,text:[]u8,p:Tree_Problem) -> string {
    if p.kind==.None || p.node<0 || p.node>=len(nodes) {return ""}
    n:=&nodes[p.node]
    name:=serial.text_field(n.name[:])
    label:=fmt.tprintf("'%s'",name) if name!="" else fmt.tprintf("#%d",p.node)
    names:=BIND_NAMES
    switch p.kind {
    case .None:
        return ""
    case .Duplicate_Name:
        return fmt.tprintf("node %s is declared twice (rows #%d and #%d); node names must be unique in a file",label,p.other,p.node)
    case .Invalid_Navigation:
        return fmt.tprintf("node %s: back requires a Button in a local Switcher",label)
    case .Invalid_World_Fields:
        if n.kind==.WorldMarker {
            return fmt.tprintf("WorldMarker %s needs bind_target or bind_position and valid distances",label)
        }
        return fmt.tprintf("node %s needs a Button signal with an index only for Activate",label)
    case .Invalid_Radio:
        return fmt.tprintf("node %s: Radio needs bind_value and a matching value",label)
    case .Invalid_Progress_Range:
        return fmt.tprintf("Progress %s needs a range [min, max, 0] with min below max or no range for 0 to 1",label)
    case .Unsupported_Binding:
        return fmt.tprintf("node %s (%v): %s is not supported on %v",label,n.kind,names[p.binding],n.kind)
    case .Selected_Without_Value:
        want:="bind_value"
        return fmt.tprintf("node %s (%v): bind_selected is visual-only on a value control; bind its value with %s",label,n.kind,want)
    case .Key_Without_Items:
        return fmt.tprintf("node %s (List): bind_key requires bind_items",label)
    }
    return ""
}

// Check references before relocation so an invalid offset cannot name another file's rows.
@(private)
tree_layout_links :: proc(data:^Tree_Data) -> bool {
    if len(data.grid_tracks)>int(max(u16)) {return false}
    for grid in data.grid_tracks {
        if grid.count==0 || u64(grid.first)+u64(grid.count)>u64(len(data.grid_sizes)) {return false}
    }
    for &info in data.style_infos {if !responsive_valid(info.responsive,data.responsive) {return false}}
    for &rule in data.responsive {if !uf.style_font_exists(rule.values.text.font,len(data.fonts)) {return false}}
    valid :: proc(node:^Tree_Node,data:^Tree_Data) -> bool {
        return int(max(node.layout.tracks,node.layout.row_tracks))<=len(data.grid_tracks) &&
            responsive_valid(node.responsive,data.responsive)
    }
    for &node in data.nodes {if !valid(&node,data) {return false}}
    for &node in data.component_nodes {if !valid(&node,data) {return false}}
    for &o in data.overrides {if !valid(&o.values,data) {return false}}
    return true
}

// Builds the tree the records describe, sized to hold exactly them.
// textures: for each row of images, what Quad.data is for its texture in the
// renderer that will draw the tree. A transaction: false, leaving no tree,
// when a row refers outside its table, the rows of nodes are not in
// pre-order, an enum holds a value without a name, a number is not finite, a
// text is not terminated, a style names a font fonts does not have or memory
// runs out.
tree_load :: proc(tree:^Widget_Tree,data:Tree_Data,resources:Tree_Resources,allocator:=context.allocator) -> bool {
    data:=data
    tree^={}
    if len(resources.textures)!=len(data.images) || len(resources.fonts)!=len(data.fonts) || len(data.anims)>=int(max(u16)) {return false}
    if len(resources.programs)!=0 && len(resources.programs)!=len(data.styles) {return false}
    if !tree_rows_named(data.nodes) || !tree_rows_named(data.styles) || !tree_rows_named(data.images) || !tree_rows_named(data.anims) {return false}
    if !tree_rows_named(data.variants) || !tree_rows_named(data.components) || !tree_rows_named(data.component_nodes) || !tree_rows_named(data.overrides) {return false}
    if !tree_rows_named(data.tracks) || !tree_rows_named(data.keys) || !tree_rows_named(data.anim_sets) || !tree_rows_named(data.style_infos) {return false}
    if !tree_rows_named(data.responsive) || !tree_rows_named(data.grid_sizes) {return false}
    if !tree_layout_links(&data) {return false}
    for track in data.grid_sizes {
        if !tree_finite(track.value,track.min,track.max) {return false}
    }
    for font in data.fonts {if font.font=={} {return false}}
    // An info is that of a style, of this tree: what files lend is linked by then.
    if len(data.style_infos)>len(data.styles) {return false}
    for info in data.style_infos {if info.from!=0 {return false}}
    if _,valid:=tree_validate(data.nodes,data.text);!valid {return false}
    expanded,text,ok:=tree_expand(data,allocator)
    if !ok {return false}
    defer delete(expanded,allocator)
    defer delete(text)
    data.text=text[:]
    if _,valid:=tree_validate(expanded,data.text);!valid {return false}
    tree_nodes_take_styles(expanded,data.style_infos)
    data.nodes=expanded
    strings:=0
    for &node in data.nodes {
        desc:=tree_node_desc(&node,data.text)
        strings+=tree_node_strings(&desc,node.parent>=0 && data.nodes[node.parent].kind==.Switcher)
    }
    groups:=0
    for a in data.anims {if a.kind!=.Clip {groups+=1}}
    desc:=Widget_Tree_Desc{
        allocator=allocator,max_nodes=max(len(data.nodes),1),max_styles=max(len(data.styles),1),max_images=max(len(data.images),1),
        max_anim_sets=max(len(data.anim_sets),1),max_strings=max(strings,1),max_variants=max(len(data.variants),1),max_grid_tracks=max(len(data.grid_tracks),1),
        anims={max_keys=max(len(data.keys),1),max_tracks=max(len(data.tracks),1),max_anims=max(len(data.anims),1),max_children=max(len(data.parts),1)},
    }
    if !tree_init(tree,desc) {return false}
    if !tree_fill(tree,data,resources) {
        tree_destroy(tree)
        return false
    }
    return true
}

@(private)
tree_fill :: proc(tree:^Widget_Tree,data:Tree_Data,resources:Tree_Resources) -> bool {
    textures:=resources.textures
    tree.locals.allocator=tree.allocator
    tree.sets.allocator=tree.allocator
    if _,err:=append(&tree.locals,..data.states);err!=nil {return false}
    if _,err:=append(&tree.locals,..data.component_states);err!=nil {return false}
    if _,err:=append(&tree.sets,..data.sets);err!=nil {return false}
    // A font of the tree becomes the face the resources give it.
    font_of :: proc(font:^u8,fonts:[]u8) -> bool {
        if !uf.style_font_exists(font^,len(fonts)) {return false}
        if font^>=FONT_TREE {font^=fonts[font^-FONT_TREE]}
        return true
    }
    if _,err:=append(&tree.responsive,..data.responsive);err!=nil {return false}
    for &rule in tree.responsive {
        if !responsive_rule_valid(&rule) || !font_of(&rule.values.text.font,resources.fonts) {return false}
    }
    for &style,i in data.styles {
        if !tree_style_valid(style) || len(serial.text_field(style.program[:]))>=len(style.program) {return false}
        added:=style
        if !font_of(&added.text.font,resources.fonts) {return false}
        _=tree_style(tree,added) or_return
        if len(resources.programs)>0 {tree.programs[i]=resources.programs[i]}
    }
    for &rule in data.variants {
        if int(rule.style)>=max(len(data.styles),1) || !tree_style_valid(rule.patch.values) || len(serial.text_field(rule.variant[:]))>=len(rule.variant) || !tree_style_patch_valid(rule.patch) || (transmute(u8)rule.states)&~STYLE_STATES_NAMED!=0 {return false}
        patch:=rule.patch
        if !font_of(&patch.values.text.font,resources.fonts) {return false}
        if !tree_rule_add(tree,{style=rule.style,variant=style_variant(serial.text_field(rule.variant[:])),states=rule.states,patch=patch}) {return false}
    }
    tree_rules_order(tree)
    vectors:=0
    for &image in data.images {if image.vector.path.length>0 {vectors+=1}}
    if vectors>0 {
        allocated,err:=make([]Vector,vectors,tree.allocator)
        if err!=nil {return false}
        tree.vectors=allocated
    }
    at_vector:=0
    for &image,i in data.images {
        if image.mode>max(Image_Mode) || !tree_finite(image.uv.x,image.uv.y,image.uv.w,image.uv.h) || len(serial.text_field(image.name[:]))>=len(image.name) {return false}
        for side in 0..<4 {if !tree_finite(image.border[side],image.border_uv[side]) {return false}}
        named:=serial.text_field(image.name[:])
        stored:=Node_Image{name=base.name_hash(named) if named!="" else 0,border=image.border,border_uv=image.border_uv,fit=image.fit,mode=image.mode,frames=image.frames}
        if i<len(resources.sizes) {
            uv:=image.uv if image.uv!={} else Rect{0,0,1,1}
            stored.size=resources.sizes[i]*{uv.w,uv.h}
        }
        if image.texture!={} {stored.quad={.Image,textures[i],image.uv if image.uv!={} else Rect{0,0,1,1}}}
        if image.vector.path.length>0 {
            stored.vector=&tree.vectors[at_vector]
            if image.texture!={} || !vector_parse(stored.vector,image.vector,data.text,tree.allocator) {return false}
            stored.size=image.vector.view
            at_vector+=1
        }
        if _,ok:=tree_image(tree,stored);!ok {return false}
    }
    lib:=&tree.anims
    for &a,i in data.anims {
        if u64(a.first)+u64(a.count)>u64(len(data.tracks) if a.kind==.Clip else len(data.parts)) {return false}
        added:Anim
        switch a.kind {
        case .Clip:
            if a.count>TREE_CLIP_TRACKS {return false}
            tracks:[TREE_CLIP_TRACKS]Track
            for track,at in data.tracks[a.first:][:a.count] {
                if u64(track.first_key)+u64(track.key_count)>u64(len(data.keys)) {return false}
                keys:=data.keys[track.first_key:][:track.key_count]
                for key,k in keys {
                    if !tree_finite(key.time,key.value[0],key.value[1],key.value[2],key.value[3]) || key.time<0 {return false}
                    if k>0 && key.time<keys[k-1].time {return false}
                }
                tracks[at]={track.property,keys}
            }
            added=anim_clip(lib,tracks[:a.count],a.loop)
        case .Sequence,.Parallel:
            parts:=data.parts[a.first:][:a.count]
            for part in parts {if part==0 || int(part)>i {return false}}
            added=anim_group(lib,a.kind,parts,a.loop)
        case:
            return false
        }
        if int(added)!=i+1 {return false}
        if len(serial.text_field(a.name[:]))>=len(a.name) {return false}
        if name:=serial.text_field(a.name[:]);name!="" {tree.anim_names[i]=base.name_hash(name)}
    }
    for set in data.anim_sets {
        states:=transmute([size_of(Anim_Set)/size_of(Anim)]Anim)set
        for state in states {if int(state)>len(data.anims) {return false}}
        _=tree_anim_set(tree,set) or_return
    }
    for &node,i in data.nodes {
        if int(node.style)>=max(len(data.styles),1) || int(node.image)>len(data.images) || int(node.anims)>len(data.anim_sets) {return false}
        if !tree_layout_finite(node.layout,node.float) || !tree_finite(node.layer.opacity,node.layer.radius,node.layer.backdrop_blur) {return false}
        if !tree_finite(node.hold,node.range[0],node.range[1],node.range[2],node.delay) || node.hold<0 || node.delay<0 {return false}
        added:=tree_node(tree,node.parent,tree_node_desc(&node,data.text))
        if int(added)!=i || !uf.node_actions_valid(&node,len(data.sets)) {return false}
        slot:=&tree.nodes[i]
        slot.set_first,slot.set_count=node.set_first,node.set_count
        slot.locals=node.locals
        slot.responsive[1]=node.responsive
        if int(node.style)<len(data.style_infos) {slot.responsive[0]=data.style_infos[node.style].responsive}
        if node.parent>=0 {
            for run in slot.responsive {
                for &rule in tree.responsive[run.first:][:run.count] {
                    if rule.scope==.Container {tree.nodes[node.parent].queried=true}
                }
            }
        }
        for &scope in slot.locals {
            if scope.owner==0 {
                scope={count=u32(len(data.states))}
            } else {
                if int(scope.owner)>i+1 || u64(scope.first)+u64(scope.count)>u64(len(data.component_states)) {return false}
                scope.first+=u32(len(data.states))
            }
        }
    }
    if _,err:=append(&tree.grid_sizes,..data.grid_sizes);err!=nil {return false}
    tree.grid_track_count=copy(tree.grid_tracks,data.grid_tracks)
    for &node,i in data.nodes {
        if !uf.child_count_valid(data.nodes,i) {return false}
        if node.kind==.Split_Pane && (node.range.x<0 || node.layout.direction!=.Row && node.layout.direction!=.Column) {return false}
    }
    // tree_build opens no box deeper than TREE_DEPTH.
    for node in data.nodes {
        depth:=0
        for parent:=node.parent;parent>=0;parent=data.nodes[parent].parent {
            depth+=1
            if depth>=TREE_DEPTH {return false}
        }
    }
    return true
}

// Changes what the images of a loaded tree sample, after their textures moved
// in the renderer. textures: as in tree_load.
tree_textures_set :: proc(tree:^Widget_Tree,textures:[]u32) {
    for &image,i in tree.images[:min(tree.image_count,len(textures))] {
        if image.quad.kind==.Image {image.quad.data=textures[i]}
    }
}

// Changes the ui programs the styles of a loaded tree color with, after the
// shaders of the renderer changed. programs: as Tree_Resources.programs.
tree_programs_set :: proc(tree:^Widget_Tree,programs:[]u32) {
    copy(tree.programs[:min(tree.style_count,len(tree.programs))],programs)
}

// The lowest and the highest layer of the nodes of a tree that float, counted
// from the layer it is built in: 0 and 0 when none floats.
tree_layers :: proc "contextless" (tree:^Widget_Tree) -> (low,high:i16) {
    for node in tree.nodes[:tree.node_count] {
        if node.float.to!=.None {low,high=min(low,node.float.layer),max(high,node.float.layer)}
    }
    return
}

// A node record, as tree_node takes it, with its text added to text.
tree_node_record :: proc(text:^[dynamic]u8,parent:i32,desc:Node_Desc) -> (node:Tree_Node) {
    node={kind=desc.kind,parent=parent,layout=desc.layout,float=desc.float,clip=desc.clip,block=desc.block,style=desc.style,image=desc.image,anims=desc.anims,layer=desc.layer,selected=desc.selected,disabled=desc.disabled,component=desc.component,component_fields=desc.component_fields,
        index=desc.index,count=desc.count,segments=desc.segments,back=desc.back,limit=desc.limit,delay=desc.delay,particle=desc.particle,
        flags=desc.flags,hold=desc.hold,range=desc.range,order=desc.order}
    node.text=tree_string_add(text,desc.text)
    node.drop_mode=desc.drop_mode
    node.value=tree_string_add(text,desc.value)
    node.tag=tree_string_add(text,desc.tag)
    node.accepts=tree_string_add(text,desc.accepts)
    node.ghost=tree_string_add(text,desc.ghost)
    node.draw=tree_string_add(text,desc.draw)
    node.data=tree_string_add(text,desc.data)
    node.bind_items=tree_string_add(text,desc.bind_items)
    node.bind_key=tree_string_add(text,desc.bind_key)
    node.bind_image=tree_string_add(text,desc.bind_image)
    node.bind_tint=tree_string_add(text,desc.bind_tint)
    node.bind_variant=tree_string_add(text,desc.bind_variant)
    node.bind_action=tree_string_add(text,desc.bind_action)
    node.marker,node.signal=desc.marker,desc.signal
    node.bind_target=tree_string_add(text,desc.bind_target)
    node.bind_position=tree_string_add(text,desc.bind_position)
    node.bind_col,node.bind_row=tree_string_add(text,desc.bind_col),tree_string_add(text,desc.bind_row)
    node.bind_col_span,node.bind_row_span=tree_string_add(text,desc.bind_col_span),tree_string_add(text,desc.bind_row_span)
    node.bind_watch=tree_string_add(text,desc.bind_watch)
    node.action=tree_string_add(text,desc.action)
    for side in 0..<4 {node.nav[side]=tree_string_add(text,desc.nav[side])}
    tree_text_set(node.name[:],desc.name)
    node.variant=tree_string_add(text,desc.variant)
    node.bind_value=tree_string_add(text,desc.bind_value)
    node.bind_visible=tree_string_add(text,desc.bind_visible)
    node.bind_selected=tree_string_add(text,desc.bind_selected)
    node.bind_disabled=tree_string_add(text,desc.bind_disabled)
    return
}


@(private)
tree_node_desc :: proc(node:^Tree_Node,text:[]u8) -> Node_Desc {
    return {
        kind=node.kind,name=serial.text_field(node.name[:]),layout=node.layout,float=node.float,clip=node.clip,block=node.block,
        style=node.style,image=node.image,anims=node.anims,text=tree_string(text,node.text),layer=node.layer,variant=tree_string(text,node.variant),selected=node.selected,disabled=node.disabled,
        bind_value=tree_string(text,node.bind_value),bind_visible=tree_string(text,node.bind_visible),bind_selected=tree_string(text,node.bind_selected),bind_disabled=tree_string(text,node.bind_disabled),
        bind_items=tree_string(text,node.bind_items),bind_key=tree_string(text,node.bind_key),bind_image=tree_string(text,node.bind_image),bind_tint=tree_string(text,node.bind_tint),bind_variant=tree_string(text,node.bind_variant),
        marker=node.marker,signal=node.signal,bind_target=tree_string(text,node.bind_target),
        bind_position=tree_string(text,node.bind_position),
        bind_col=tree_string(text,node.bind_col),bind_row=tree_string(text,node.bind_row),
        bind_col_span=tree_string(text,node.bind_col_span),bind_row_span=tree_string(text,node.bind_row_span),
        bind_action=tree_string(text,node.bind_action),bind_watch=tree_string(text,node.bind_watch),
        index=node.index,count=node.count,segments=node.segments,value=tree_string(text,node.value),back=node.back,limit=node.limit,delay=node.delay,particle=node.particle,
        drop_mode=node.drop_mode,tag=tree_string(text,node.tag),accepts=tree_string(text,node.accepts),ghost=tree_string(text,node.ghost),draw=tree_string(text,node.draw),
        flags=node.flags,action=tree_string(text,node.action),hold=node.hold,range=node.range,order=node.order,
        nav={tree_string(text,node.nav[0]),tree_string(text,node.nav[1]),tree_string(text,node.nav[2]),tree_string(text,node.nav[3])},
    }
}

@(private)
tree_style_valid :: proc "contextless" (s:Node_Style) -> bool {
    if s.fill_mode>max(Progress_Fill) || !tree_finite(s.chamfer.x,s.chamfer.y,s.chamfer.z,s.chamfer.w) {return false}
    for cut in s.chamfer {if cut<0 {return false}}
    return s.cursor<=max(Cursor) && s.gradient<=max(Fill_Gradient) && tree_finite(s.radius[0],s.radius[1],s.radius[2],s.radius[3],s.transition,s.layout_transition,s.stroke_width,s.shadow_blur,s.shadow_offset.x,s.shadow_offset.y,s.text.size,s.text.line_height,s.text.outline,s.text.shadow.x,s.text.shadow.y,s.text.letter_spacing,s.move.x,s.move.y,s.scale,s.rotate,s.skew,s.arc.x,s.arc.y,s.gradient_angle,s.stops[0],s.stops[1],s.stops[2],s.stops[3],
        s.program_values[0],s.program_values[1],s.program_values[2],s.program_values[3])
}
@(private)
tree_style_patch_valid :: proc "contextless" (p:Style_Patch) -> bool {return (transmute(u32)p.fields)&~u32(1<<len(Style_Field)-1)==0}
