package mirai_ui_format

import "mirai:std/base"

Marker :: struct {
    world_offset:[3]f32,
    clamp_to_screen,show_distance:bool,
    margin,max_distance,fade_distance:f32,
}

Button_Signal :: struct {
    enabled,indexed:bool,
    component:u8,
    action:base.Signal_Action,
    index:i32,
}

marker_valid :: proc "contextless" (m:Marker) -> bool {
    for x in m.world_offset {if x-x!=0 {return false}}
    for x in ([3]f32{m.margin,m.max_distance,m.fade_distance}) {
        if x-x!=0 || x<0 {return false}
    }
    return m.fade_distance<=m.max_distance
}

world_fields_valid :: proc "contextless" (kind:Node_Kind,target,position:bool,
                                         m:Marker,s:Button_Signal) -> bool {
    if kind==.Component {return true} // resolved after expansion
    if kind==.WorldMarker {
        return target!=position && s=={} && marker_valid(m)
    }
    if position || m!={} {return false}
    if !s.enabled {return s=={} && !target}
    return kind==.Button && s.action<=max(base.Signal_Action) &&
        (s.index>=0 && s.action==.Activate if s.indexed else s.index==0)
}

// What the structure of a .ui is judged by: the kinds of its nodes and which
// of them hold others, the fields a use of a widget overrides, the kinds of
// its animations and the limits of the tree its records are built into. The
// ui package builds the tree and the asset package checks its file, both by
// these: neither imports the other.

Node_Kind :: enum u8 {
    Box,      // a container
    Text,
    Image,
    Progress, // shows its bound value, 0 to 1
    Button,   // reports Clicked; executes its assignments; what it holds follows its text
    Checkbox, // edits its bound bool and reports Changed
    Spacer,
    Component, // authoring only: expanded into a Box subtree at load
    Scroll,   // a container whose content moves with the wheel when it does not fit
    Switcher, // a container that builds one of the nodes it holds: bound to an enum or a text, the one of that name; bound to a number, the one at that position; else index
    List,     // a container that builds the one node it holds once per element of the array bind_items names
    Prompt,   // the prompts of its action, as the device the player holds shows them
    Slider,   // edits its bound number between range[0] and range[1], in steps of range[2]
    Field,    // edits its bound text, as an ASCII keyboard types it, with its own text as the placeholder; Enter reports Submitted
    Selector, // steps through its options (bind_items, or its text separated by '|'): its bound value is the index, or, for options written Label=Value, the value of the one chosen (a number, the name of a member of an enum, or a text for a text field)
    Dropdown, // picks one of its options, as a Selector has them, from a list that opens under it
    Radio,    // selected while its bound value equals value; choosing it writes value there
    Tooltip,  // a container built next to the node that holds it while that one is hovered or focused
    Rich_Text, // text with markup: <b>, <i>, <u>, <s>, <color=#rrggbb>, <size=n>, <link=name>, <img=name>, <prompt=action>
    View,     // what the camera its bound entity is sees
    Action_Bar, // the prompts and texts of the buttons of its tree that an action clicks
    Number,   // edits its bound number in a field with arrows, between range[0] and range[1], in steps of range[2]
    Popup,    // a container that floats from its parent while its bound value, or its parent clicked, opens it
    Modal,    // a container centered over a backdrop that takes all input while it is shown
    Context_Menu, // a container that opens at the pointer when its parent is clicked with the right button
    Radial,   // a container that places what it holds on a circle, chosen by direction
    Particles, // a .particle of the project, playing in its rectangle
    Draw,     // a rectangle the procedure of the game its draw names draws, with the colors of its style and the bytes of the value it binds
    Custom,   // widgets built during layout by the named @(ui) procedure
    Split_Pane,
    Color_Picker,
    WorldMarker,
}
Drop_Mode :: enum u8 {None,Swap,Reorder}
Node_Kinds :: bit_set[Node_Kind;u32]

// The kinds that hold other nodes.
node_kind_holds :: #force_inline proc "contextless" (kind:Node_Kind) -> bool {
    switch kind {
    case .Split_Pane,.Box,.Button,.Scroll,.Switcher,.List,.Tooltip,.Popup,.Modal,.Context_Menu,.Radial: return true
    case .WorldMarker,.Color_Picker,.Text,.Image,.Progress,.Checkbox,.Spacer,.Component,.Prompt,.Slider,.Field,.Selector,.Dropdown,.Radio,.Rich_Text,.View,.Action_Bar,.Number,.Particles,.Draw,.Custom:
    }
    return false
}

// What a use of a widget, or an override of one of its nodes, sets.
Node_Field :: enum u8 {
    Text, Style, Layout, Float, Image, Animations, Bindings, Visibility, Variant, Layer, Clip, Block,
    Values, // index, count, value, range, limit, delay, particle and draw
    Action, // action and hold
    Focus,  // nav, order and flags
    Drag,   // tag, accepts and ghost
}
Node_Fields :: bit_set[Node_Field; u32]
NODE_FIELDS_UNKNOWN :: ~u32(1<<len(Node_Field)-1) // bits of Node_Fields that name no field

Anim_Kind :: enum u8 {
    Clip,     // tracks that play together
    Sequence, // animations one after another
    Parallel, // animations together
}

TREE_DEPTH :: 32       // nodes one inside another
TREE_CLIP_TRACKS :: 16 // tracks of one clip

FONT_REGULAR  :: 0
FONT_MEDIUM   :: 1
FONT_SEMIBOLD :: 2
FONT_MONO     :: 3

builtin_font :: proc "contextless" (name:string) -> (index:u8,ok:bool) {
    switch name {
    case "regular":  return FONT_REGULAR,true
    case "medium":   return FONT_MEDIUM,true
    case "semibold": return FONT_SEMIBOLD,true
    case "mono":     return FONT_MONO,true
    }
    return 0,false
}

FONT_CAPACITY :: 16 // fonts of a context
// A style whose text has a font of FONT_TREE or more takes the font of row
// font-FONT_TREE of the fonts of its file; a lower one, that font of the context.
FONT_TREE :: 16

// Whether the font a style names exists, in a file with that many rows of fonts.
style_font_exists :: proc "contextless" (font:u8,rows:int) -> bool {
    if font<FONT_TREE {return font<FONT_CAPACITY}
    return int(font)-FONT_TREE<rows
}

Binding :: enum u8 {Value,Visible,Selected,Disabled,Items,Key,Image,Tint,Variant,Action,Watch,Target,Position,Col,Row,Col_Span,Row_Span}
Bindings :: bit_set[Binding;u32]

Binding_Problem :: enum u8 {
    None,
    Unsupported,            // this node kind does not take that binding
    Selected_Without_Value, // visual-only bind_selected on a value control without its value binding
    Key_Without_Items,      // bind_key on a List without bind_items
}

// Whether the bindings present on a node are compatible with its kind.
// Component nodes are checked once expanded.
node_bindings_check :: proc "contextless" (kind:Node_Kind,present:Bindings) -> (problem:Binding_Problem,bad:Binding) {
    if kind==.Component || present=={} {return .None,.Value}
    allowed:=node_bindings_allowed(kind)
    if extra:=present&~allowed;extra!={} {
        for b in Binding {if b in extra {return .Unsupported,b}}
    }
    if .Key in present && .Items not_in present {return .Key_Without_Items,.Key}
    #partial switch kind {
    case .Field,.Color_Picker,.Split_Pane,.Checkbox,.Slider,.Number,.Selector,.Dropdown:
        if .Selected in present && .Value not_in present {return .Selected_Without_Value,.Selected}
    }
    return .None,.Value
}

node_has_text :: proc "contextless" (kind:Node_Kind) -> bool {
    return kind in Node_Kinds{.Text,.Rich_Text,.Button,.Radio,.Checkbox,.Field,.Selector,.Dropdown,.Prompt,.WorldMarker,.Component}
}

node_bindings_allowed :: proc "contextless" (kind:Node_Kind) -> Bindings {
    if kind==.Component {return ~Bindings{}}
    allowed:=Bindings{.Visible,.Selected,.Disabled,.Tint,.Variant,.Watch,.Col,.Row,.Col_Span,.Row_Span}
    #partial switch kind {
    case .Box,.Image:
        allowed+={.Image,.Value}
    case .Scroll,.Tooltip,.Modal,.Context_Menu,.Radial:
        allowed+={.Image}
    case .Prompt:
        allowed+={.Action}
    case .Progress:
        allowed+={.Value,.Image}
    case .Button:
        allowed+={.Image,.Target}
    case .WorldMarker:
        allowed+={.Image,.Target,.Position}
    case .Field,.Color_Picker,.Split_Pane,.Checkbox,.Slider,.Number,.Radio:
        allowed+={.Value}
    case .Selector,.Dropdown:
        allowed+={.Value,.Items}
    case .Switcher,.Popup:
        allowed+={.Value,.Image}
    case .List:
        allowed+={.Value,.Items,.Key,.Image}
    case .View,.Draw,.Custom:
        allowed+={.Value}
    }
    return allowed
}

SOURCE_VERSION :: 1

Scalar_Kind :: enum u8 {Bool,Number,Text,Vector}
Scalar :: struct {
    kind:Scalar_Kind,
    number:f64,
    vector:[4]f32,
    text:[256]u8 `mirai:"text"`,
}
Assignment :: struct {
    path:[128]u8 `mirai:"text"`,
    value:Scalar,
}

assignment_valid :: proc "contextless" (a:^Assignment,state:bool) -> bool {
    if a.path[0]==0 || a.path[len(a.path)-1]!=0 || a.value.text[len(a.value.text)-1]!=0 ||
       a.value.number-a.value.number!=0 || a.value.kind>max(Scalar_Kind) {return false}
    if a.value.kind==.Bool && a.value.number!=0 && a.value.number!=1 {return false}
    if a.value.kind==.Vector {
        if state || a.value.number!=2 && a.value.number!=3 && a.value.number!=4 {return false}
        for v in a.value.vector {if v-v!=0 {return false}}
    }
    if state {
        for c,i in a.path {
            if c==0 {break}
            if c!='_' && !(c>='a' && c<='z' || c>='A' && c<='Z' || i>0 && c>='0' && c<='9') {return false}
        }
    }
    return true
}

node_actions_valid :: proc "contextless" (n:^$T,count:int) -> bool {
    if n.bind_action.length!=0 && n.action.length!=0 {return false}
    if Drop_Mode(n.drop_mode)>max(Drop_Mode) {return false}
    if u64(n.set_first)+u64(n.set_count)>u64(count) {return false}
    if n.set_count==0 {return true}
    kind:=Node_Kind(n.kind)
    return (kind==.Button || kind==.Component) && n.bind_value.length==0 && !n.back
}

Tree_String :: struct {offset,length:u32}

// The same traversal checks, relocates and compacts nodes and override values.
node_strings :: proc "contextless" (n:^$T) -> [30]^Tree_String {
    return {&n.text,&n.value,&n.tag,&n.accepts,&n.ghost,&n.draw,
        &n.variant,&n.data,&n.bind_value,&n.bind_visible,
        &n.bind_selected,&n.bind_disabled,&n.bind_items,&n.bind_key,&n.bind_image,&n.bind_tint,
        &n.bind_variant,&n.bind_action,&n.bind_watch,&n.bind_target,&n.bind_position,&n.action,
        &n.bind_col,&n.bind_row,&n.bind_col_span,&n.bind_row_span,
        &n.nav[0],&n.nav[1],&n.nav[2],&n.nav[3]}
}

node_strings_valid :: proc "contextless" (n:^$T,size:int) -> bool {
    for s in node_strings(n) {if u64(s.offset)+u64(s.length)>u64(size) {return false}}
    return true
}

node_bindings :: proc "contextless" (n:^$T) -> (present:Bindings) {
    for field,binding in ([Binding]Tree_String{
        .Value=n.bind_value,.Visible=n.bind_visible,
        .Selected=n.bind_selected,.Disabled=n.bind_disabled,.Items=n.bind_items,.Key=n.bind_key,
        .Image=n.bind_image,.Tint=n.bind_tint,.Variant=n.bind_variant,
        .Action=n.bind_action,.Watch=n.bind_watch,.Target=n.bind_target,.Position=n.bind_position,
        .Col=n.bind_col,.Row=n.bind_row,.Col_Span=n.bind_col_span,.Row_Span=n.bind_row_span,
    }) {if field.length!=0 {present+={binding}}}
    return
}

// Preorder keeps the direct children interleaved with their descendants.
child_count_valid :: proc "contextless" (nodes:[]$T,index:int) -> bool {
    if index<0 || index>=len(nodes) {return false}
    kind:=Node_Kind(nodes[index].kind)
    if kind!=.List && kind!=.Split_Pane {return true}
    count:=0
    for &child in nodes[index+1:] {
        if int(child.parent)<index {break}
        if int(child.parent)==index {count+=1}
    }
    return count==(2 if kind==.Split_Pane else 1)
}

Vector_Path :: struct {
    path:Tree_String,
    origin,view:[2]f32,
    stroke:f32,
    fill:bool,
}

vector_valid :: proc "contextless" (v:Vector_Path,size:int) -> bool {
    if v.path.length==0 {return v=={}}
    if v.path.length>65536 || u64(v.path.offset)+u64(v.path.length)>u64(size) {return false}
    for i in 0..<2 {
        if !(v.view[i]>=0.001 && v.view[i]<=1e6 && abs(v.origin[i])<=1e6) {return false}
    }
    return v.stroke>=0 && v.stroke<=1e6 && (v.fill || v.stroke>0)
}
