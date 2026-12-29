package author

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "mirai:asset"
import "mirai:core"
import "mirai:host/uitree"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/serial"
import uf "mirai:std/ui_format"
import "mirai:ui"

DOCUMENT_NODE_SKIP :: [?]string{"kind","parent","name","text","style","image","anims","component","component_fields","layout","layout_own"}

Ui_Paths_Result :: struct {
    scope:Path_Scope_Kind `mirai:"label=What the entries are: the sources; the fields of a struct; or the components of an entity"`,
    entries:[]Ui_Path_Entry,
}
Ui_Path_Entry :: struct {
    name:string `mirai:"label=@ is the data an instance of the widget gives it"`,
    path:string `mirai:"label=What prefix takes, and a bind_ key of ui.write"`,
    type:string `mirai:"optional,label=Its type in the game; @ has none"`,
    fits:bool `mirai:"label=Whether the binding takes it"`,
    navigable:bool `mirai:"label=Whether it is a prefix that goes on"`,
    choices:[]string `mirai:"optional,label=Enum names in declaration order"`,
    write:string `mirai:"optional,label=Direct for writable fields, Changed for projections, Instance for widget data"`,
    storage:bool `mirai:"optional,label=A storage; absent: a component or a field"`,
}

@(private)
widget_inputs :: proc(linked:ui.Tree_Data) -> (nodes:[]ui.Tree_Node,text:[]u8,params:[]ui.Tree_Param) {
    expanded,pool,expanded_ok:=ui.tree_expand(linked,context.temp_allocator)
    if !expanded_ok {return}
    return expanded,pool[:],linked.params
}

// Resolve a widget input to the native control that consumes the path.
param_binding :: proc(nodes:[]ui.Tree_Node,param:^ui.Tree_Param) -> (target:ui.Node_Kind,binding:ui.Binding,ok:bool) {
    if param.param[0]!=0 {return}
    #partial switch param.field {
    case .Bind_Value: binding=.Value
    case .Bind_Visible: binding=.Visible
    case .Bind_Selected: binding=.Selected
    case .Bind_Disabled: binding=.Disabled
    case .Bind_Key: binding=.Key
    case .Bind_Items: binding=.Items
    case .Bind_Image: binding=.Image
    case .Bind_Tint: binding=.Tint
    case .Bind_Variant: binding=.Variant
    case .Bind_Action: binding=.Action
    case .Bind_Watch: binding=.Watch
    case .Bind_Target: binding=.Target
    case .Bind_Position: binding=.Position
    case .Bind_Col: binding=.Col
    case .Bind_Row: binding=.Row
    case .Bind_Col_Span: binding=.Col_Span
    case .Bind_Row_Span: binding=.Row_Span
    case: return
    }
    for &node,i in nodes {
        if (param.node[0]==0 && i==0 || param.node[0]!=0 && param.node==node.name) && binding in uf.node_bindings_allowed(node.kind) {
            return node.kind,binding,true
        }
    }
    return
}

ui_paths :: proc(assets:Assets,info:^core.World_Info,id:base.Asset_Id,node,requested,prefix:string) -> (result:Ui_Paths_Result,problem:string) {
    if info==nil {return {},"build the editor for this project first"}
    root:=ui_json_read(assets,id)
    if root==nil {return {},"expected a .ui that loads"}
    r,imports,why:=uitree.read_source(assets.registry,assets.types,id,root.raw,roots=host.ui_bind_roots(info))
    if why!="" {return {},why}
    row:=doc_row(ui_json_rows(root),node)
    if node=="" || row<0 || row>=len(r.nodes) {return {},fmt.tprintf("no node named '%s'",node)}
    binding:=requested
    k:=r.nodes[row].kind
    if k==.Component && r.nodes[row].component>0 && int(r.nodes[row].component)<=len(r.components) {
        widget:=imports[r.nodes[row].component-1]
        if len(widget.nodes)>0 {
            nodes,pool,params:=widget_inputs(widget)
            if len(nodes)==0 {return {},"could not resolve the widget"}
            k=nodes[0].kind
            for &param in params {
                if serial.text_field(param.name[:])!=requested {continue}
                if param.field==.Data {binding="Data"}
                if target,b,ok:=param_binding(nodes[:],&param);ok {k,binding=target,fmt.tprintf("%v",b)}
            }
            // A row widget can pass its data straight to a nested control.
            if binding=="Value" && (k==.Box || .Value not_in uf.node_bindings_allowed(k)) {
                for &child in nodes {
                    if ui.tree_string(pool,child.bind_value)=="@" {k=child.kind;break}
                }
                if k==nodes[0].kind {
                    found:=false
                    for &param in params {
                        target,b,ok:=param_binding(nodes[:],&param)
                        if !ok || b!=.Value {continue}
                        if found {return {},"multiple value inputs; use the parameter name from ui.describe"}
                        k,found=target,true
                    }
                }
            }
        }
    }
    kind:=ui.Bind_Kind.Data
    if binding=="Text" {kind=.Shown} else if binding!="Data" {
        known:=false
        for b in ui.Binding {
            if fmt.tprintf("%v",b)!=binding {continue}
            if b not_in uf.node_bindings_allowed(k) {return {},fmt.tprintf("%v does not take %s",k,binding)}
            kind,known=ui.bind_kind(b,k),true
        }
        if !known {
            return {},"expected Text, Value, Visible, Selected, Disabled, Items, Key, "+
                      "Image, Tint, Variant, Action, Watch or Data"
        }
    }
    widget:=widget_scope_of(assets,info,id)
    direct:=false
    scope,rooted:=node_scope(info,r.nodes[:],r.text[:],row+1 if kind==.Key else row,widget,&direct)
    if !rooted {return {},"bind Items of the surrounding List first"}
    if scope.kind==.Sources && strings.has_prefix(prefix,"@") && slice.contains(r.provider_roots,prefix[1:]) {
        scope={kind=.Provider,namespace=prefix[1:]}
    } else if prefix!="" {
        next,_,walked:=path_walk(info,scope,prefix,widget,direct=&direct)
        if !walked || next.kind==.Sources {return {},fmt.tprintf("'%s' is not a source, struct or entity",prefix)}
        scope=next
    }
    entries:=make([dynamic]Ui_Path_Entry,context.temp_allocator)
    if prefix=="" && widget.kind!=.Sources {append(&entries,Ui_Path_Entry{name="@",path="@",fits=type_fits(widget.info,kind),navigable=true})}
    control:=binding=="Value" && .Read_Only not_in r.nodes[row].flags && k in bit_set[ui.Node_Kind]{.Split_Pane,.Color_Picker,.Field,.Checkbox,.Radio,.Slider,.Selector,.Dropdown,.Number}
    if prefix=="" {
        for &s in r.states {
            t:=type_info_of(bool)
            switch s.value.kind {
            case .Number: t=type_info_of(f64)
            case .Text: t=type_info_of([ui.TREE_EVENT_TEXT]u8)
            case .Bool:
            case .Vector: continue
            }
            if !type_fits(t,kind) {continue}
            name:=fmt.tprintf("$%s",serial.text_field(s.path[:]))
            append(&entries,Ui_Path_Entry{name=name,path=name,type=fmt.tprintf("%v",s.value.kind),fits=true,write="Direct" if control else ""})
        }
    }
    for &e in path_entries(info,scope,kind,assets) {
        if !e.navigable && !e.fits {continue}
        if e.next.kind==.Provider {
            append(&entries,Ui_Path_Entry{name=e.name,path=e.name,navigable=true,type="Provider"})
            continue
        }
        entry:=Ui_Path_Entry{name=e.name,path=path_join(prefix,e.name),type=fmt.tprintf("%v",e.info),fits=e.fits,navigable=e.navigable,storage=e.storage}
        if named,ok:=e.info.variant.(^runtime.Type_Info_Named);ok {entry.type=named.name}
        if v,ok:=runtime.type_info_base(e.info).variant.(^runtime.Type_Info_Enum);ok {entry.choices=v.names}
        if control && e.fits && scope.kind!=.Provider {
            entry.write="Direct" if direct && !e.readonly else "Changed"
            if strings.has_prefix(prefix,"@") {entry.write="Instance"}
        }
        append(&entries,entry)
    }
    return {scope.kind,entries[:]},""
}

Ui_Property :: struct {name,type:string}
Ui_Parameter :: struct {name,target,type:string}
Ui_Description :: struct {
    kinds:[]string,
    widgets:[]string `mirai:"optional,label=Project UI paths. Pass a path or a unique widget name to describe it"`,
    source:string `mirai:"optional,label=Add this file to use"`,
    root:string `mirai:"optional,label=Native control of the widget"`,
    params:[]Ui_Parameter `mirai:"optional,label=Parameters and the fields they supply"`,
    slot:string `mirai:"optional,label=Container receiving children"`,
    children:bool,
    bindings,properties,layout,style:[]Ui_Property,
}

ui_describe :: proc(name:string,a:Assets={}) -> (result:Ui_Description,problem:string) {
    alloc:=context.temp_allocator
    kinds:=make([dynamic]string,alloc)
    selected:ui.Node_Kind
    for kind in ui.Node_Kind {
        if kind==.Component {continue}
        label:=fmt.tprintf("%v",kind)
        if name=="" || name==label {append(&kinds,label);selected=kind}
    }
    if name=="" {
        result.kinds=kinds[:]
        if a.registry!=nil {
            paths:=make([dynamic]string,alloc)
            used:=make(map[base.Asset_Id]bool,alloc)
            candidates:=make([dynamic]base.Asset_Id,alloc)
            for &file in a.registry.files {
                if file.state!=.Asset || file.kind!=asset.KIND_UI || asset.registry_outside(file.path) {continue}
                r,_,ok:=uitree.read(a.registry,a.types,file.id)
                if !ok {continue}
                for &n in r.nodes {
                    if n.kind==.Component && n.component>0 && int(n.component)<=len(r.components) {
                        used[r.components[n.component-1].widget]=true
                    }
                }
                if !single_root(r.nodes) {continue}
                if len(r.params)>0 || ui.widget_slot(r.nodes[:])>=0 || len(r.nodes)==1 {used[file.id]=true}
                append(&candidates,file.id)
            }
            for id in candidates {
                if used[id] {append(&paths,doc_path(a,id))}
            }
            result.widgets=paths[:]
        }
        return
    }
    if len(kinds)==0 {
        if a.registry==nil {return {},fmt.tprintf("unknown node kind '%s'; pass --project to inspect a widget",name)}
        path:=name
        if !strings.contains(name,"/") && !strings.has_suffix(name,".ui") {
            matches:=make([dynamic]string,alloc)
            for &file in a.registry.files {
                if file.state==.Asset && file.kind==asset.KIND_UI && !asset.registry_outside(file.path) && doc_use_name(a,file.id,"")==name {append(&matches,file.path)}
            }
            if len(matches)>1 {return {},fmt.tprintf("choose a widget path: %s",strings.join(matches[:],", ",alloc))}
            if len(matches)==1 {path=matches[0]}
        }
        id,why:=asset.registry_resolve(a.registry,path,".ui")
        if why!="" {return {},why}
        r,imports,ok:=uitree.read(a.registry,a.types,id)
        if !ok || !single_root(r.nodes) {
            return {},fmt.tprintf("'%s' needs one root to be a widget",name)
        }
        result.source=doc_path(a,id)
        append(&kinds,doc_use_name(a,id,name))
        linked,valid:=ui.tree_link(r,imports)
        if !valid {return {},"could not link widget"}
        nodes,_,inputs:=widget_inputs(linked)
        if len(nodes)==0 {return {},fmt.tprintf("cannot resolve widgets of '%s'",name)}
        selected=nodes[0].kind
        result.root=fmt.tprintf("%v",selected)
        fields:=ui.DOC_PARAM_FIELDS
        params:=make([dynamic]Ui_Parameter,alloc)
        takes:=BIND_KIND_TAKES
        for &p in inputs {
            target:=fields[p.field]
            kind:="text"
            if native,b,ok:=param_binding(nodes,&p);ok {
                kind=takes[ui.bind_kind(b,native)]
            } else if p.field==.Style {kind="style name"}
            else if p.field==.Data {kind=takes[.Data]}
            else if p.field!=.Text {kind=target}
            append(&params,Ui_Parameter{serial.text_field(p.name[:]),path_join(serial.text_field(p.node[:]),target),kind})
        }
        result.params=params[:]
        if slot:=ui.widget_slot(nodes);slot>=0 {
            result.children=true
            result.slot=serial.text_field(nodes[slot].name[:])
        }
    } else {result.children=ui.node_kind_holds(selected)}
    result.kinds=kinds[:]
    bindings,props,layout,style:=make([dynamic]Ui_Property,alloc),make([dynamic]Ui_Property,alloc),make([dynamic]Ui_Property,alloc),make([dynamic]Ui_Property,alloc)
    takes:=BIND_KIND_TAKES
    for b in ui.Binding {
        if b not_in uf.node_bindings_allowed(selected) {continue}
        append(&bindings,Ui_Property{fmt.tprintf("%v",b),takes[ui.bind_kind(b,selected)]})
    }
    allowed:=uf.node_bindings_allowed(selected)
    append(&props,Ui_Property{"name","string"},Ui_Property{"style","style name"},Ui_Property{"look","inline style"},Ui_Property{"events","animation map"})
    if uf.node_has_text(selected) {append(&props,Ui_Property{"text","string"},Ui_Property{"key","text key"})}
    if .Image in allowed {append(&props,Ui_Property{"image","asset or image object"})}
    if selected==.Field {append(&props,Ui_Property{"multiline","bool"},Ui_Property{"read_only","bool"})}
    if selected==.Text || selected==.Rich_Text {append(&props,Ui_Property{"selectable","bool"})}
    if selected==.Image || selected==.WorldMarker {append(&props,Ui_Property{"vector","path, view, stroke and fill"})}
    if selected==.Split_Pane {append(&props,Ui_Property{"min_pane","number"})}
    if result.children {append(&props,Ui_Property{"children","node array"})}
    if selected==.Button {append(&props,Ui_Property{"set","map of writable paths to expressions, scalars or vectors"})}
    fields:=runtime.type_info_base(type_info_of(ui.Tree_Node)).variant.(^runtime.Type_Info_Struct)
    skip:=DOCUMENT_NODE_SKIP
    for key,i in fields.names[:fields.field_count] {
        if slice.contains(skip[:],key) || strings.has_prefix(key,"bind_") {continue}
        label:=fmt.tprintf("%v",fields.types[i].id)
        switch key {
        case "locals","set_first","set_count","responsive": continue
        case "marker":
            if selected==.WorldMarker {
                append(&props,Ui_Property{"world_offset","[3]f32"},Ui_Property{"margin","number"},
                    Ui_Property{"clamp_to_screen","bool"},Ui_Property{"show_distance","bool"},
                    Ui_Property{"max_distance","number"},Ui_Property{"fade_distance","number"})
            }
            continue
        case "signal":
            if selected!=.Button && selected!=.Component {continue}
            label="action, optional component id and optional Activate index"
        case "index": if selected!=.Switcher && selected!=.Component {continue}
        case "segments": if selected!=.Progress && selected!=.Component {continue}
        case "count": if selected!=.List && selected!=.Component {continue}
        case "delay": if selected!=.Tooltip && selected!=.Component {continue}
        case "limit": if selected!=.Field && selected!=.Component {continue}
        case "hold": if selected!=.Button && selected!=.Prompt && selected!=.Component {continue}
        case "particle": if selected!=.Particles && selected!=.Component {continue}
        case "draw":
            if selected!=.Draw && selected!=.Custom && selected!=.Component {continue}
            label="procedure name"
        case "action":
            if selected!=.Button && selected!=.Prompt && selected!=.Component {continue}
            label="action name"
        case "value":
            if selected!=.Radio && selected!=.Component {continue}
            label="enum member, bool or number matching Value"
        case "back":
            if selected!=.Button && selected!=.Component {continue}
        case "data":
            if selected!=.Component {continue}
            label="path"
        case "drop_mode": label="None, Swap or Reorder"
        case "ghost","variant","tag","accepts": label="string"
        }
        append(&props,Ui_Property{key,label})
    }
    for k,i in ui.STYLE_KEYS {
        label:=fmt.tprintf("%v",k.type) if k.kind==.Enum else fmt.tprintf("%v",k.kind)
        if i==.Justify {label="start, center, end, space_between, space_around, space_evenly"}
        if i==.Z_Order {label="i16, higher siblings paint last"}
        field:=Ui_Property{path_join(k.group,k.name),label}
        if i in ui.LAYOUT_KEYS {append(&layout,field)} else {append(&style,field)}
    }
    append(&layout,Ui_Property{"tracks","column sizes including {minmax:[min,max]}"},
        Ui_Property{"row_tracks","array of row sizes"})
    rules:=Ui_Property{"responsive","ordered patches with min/max_width, height or aspect and scope surface or container"}
    append(&props,rules)
    append(&style,rules)
    result.bindings,result.properties,result.layout,result.style=bindings[:],props[:],layout[:],style[:]
    return
}

@(private)
single_root :: proc(nodes:[]ui.Tree_Node) -> bool {
    for n,i in nodes {if i>0 && n.parent<0 {return false}}
    return len(nodes)>0
}
