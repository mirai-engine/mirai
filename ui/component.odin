package ui

import "base:runtime"
import "core:strings"
import "mirai:std/base"
import "mirai:std/serial"
import uf "mirai:std/ui_format"

Tree_Component :: struct {
    name:[TREE_NAME_CAPACITY]u8 `mirai:"text"`,
    first,count:u32, // the range of component_nodes tree_link expanded it into; 0 in a file
    widget:base.Asset_Id, // the .ui whose one root is the widget; empty only once linked
}
Tree_Override :: struct {
    instance:u32, // row in nodes, whose kind is Component
    node:[TREE_NAME_CAPACITY]u8 `mirai:"text"`, // local name; nested instances use name/child
    fields:Node_Fields,
    values:Tree_Node,
}
Tree_Style_Variant :: struct {
    style:u16,
    variant:[TREE_NAME_CAPACITY]u8 `mirai:"text"`,
    states:Style_States,
    patch:Style_Patch,
    own:Style_Keys,       // what it sets itself; none: every value it has, unless inherited
    inherited:bool,       // kept for a style that extends the one it came from: tree_settle makes it again
    extends:Style_States, // the states of another rule of its style and variant it starts from
}
TREE_EXPANDED_NODES :: 65535

// What of its layout v gives over what node has: what v has as its own, or
// all of it when v does not say.
@(private)
tree_layout_patch :: proc "contextless" (node,v:^Tree_Node) {
    if v.layout_own=={} {
        node.layout=v.layout
        node.layout_own=LAYOUT_KEYS
        return
    }
    if v.layout.tracks!=0 || .Columns in v.layout_own {node.layout.tracks=v.layout.tracks}
    if v.layout.row_tracks!=0 {node.layout.row_tracks=v.layout.row_tracks}
    for key in v.layout_own&LAYOUT_KEYS {layout_key_copy(&node.layout,&v.layout,key)}
    node.layout_own+=v.layout_own&LAYOUT_KEYS
}

@(private)
binding_slots :: proc "contextless" (n:^Tree_Node) -> [Binding]^Tree_String {
    return {
        .Value=&n.bind_value,.Visible=&n.bind_visible,.Selected=&n.bind_selected,
        .Disabled=&n.bind_disabled,.Items=&n.bind_items,.Key=&n.bind_key,
        .Image=&n.bind_image,.Tint=&n.bind_tint,.Variant=&n.bind_variant,
        .Action=&n.bind_action,.Watch=&n.bind_watch,.Target=&n.bind_target,.Position=&n.bind_position,
        .Col=&n.bind_col,.Row=&n.bind_row,.Col_Span=&n.bind_col_span,.Row_Span=&n.bind_row_span,
    }
}

tree_node_patch :: proc "contextless" (node:^Tree_Node,fields:Node_Fields,v:^Tree_Node) {
    if .Text in fields {
        node.locals[LOCAL_TEXT]=v.locals[LOCAL_TEXT]
        node.text=v.text
    }
    if v.responsive.count>0 {node.responsive=v.responsive}
    if .Style in fields {node.style=v.style}
    if .Layout in fields {tree_layout_patch(node,v)}
    if .Float in fields {node.float=v.float}
    if .Image in fields {node.image=v.image}
    if .Animations in fields {node.anims=v.anims}
    if .Bindings in fields {
        slots:=binding_slots(node)
        for field,key in binding_slots(v) {
            if field.length==0 {continue}
            slots[key]^=field^
            node.locals[int(key)]=v.locals[int(key)]
        }
        if v.bind_action.length!=0 {node.action={}}
        if v.bind_target.length!=0 {node.bind_position={}}
        if v.bind_position.length!=0 {node.bind_target={}}
        if v.data.length!=0 {node.data=v.data}
    }
    if .Visibility in fields {node.selected=v.selected;node.disabled=v.disabled}
    if .Variant in fields {node.variant=v.variant}
    if .Layer in fields {node.layer=v.layer}
    if .Clip in fields {node.clip=v.clip}
    if .Block in fields {node.block=v.block}
    if .Values in fields {
        // One flag names the group and nothing says which of its keys v wrote: those it left
        // at zero keep what node has (the range of a widget whose use sets segments), so a
        // use cannot take one of them back to zero. The scope is that of its assignments.
        if v.set_count>0 {
            node.locals[LOCAL_VALUES]=v.locals[LOCAL_VALUES]
            node.set_first,node.set_count=v.set_first,v.set_count
        }
        if v.signal.enabled {node.signal=v.signal}
        if v.index!=0 {node.index=v.index}
        if v.count!=0 {node.count=v.count}
        if v.segments!=0 {node.segments=v.segments}
        if v.value.length!=0 {node.value=v.value}
        if v.back {node.back=true}
        if v.limit!=0 {node.limit=v.limit}
        if v.delay!=0 {node.delay=v.delay}
        if v.range!={} {node.range=v.range}
        if v.particle!={} {node.particle=v.particle}
        if v.draw.length!=0 {node.draw=v.draw}
    }
    if .Action in fields {
        node.action,node.hold=v.action,v.hold
        if v.action.length!=0 {node.bind_action={}}
    }
    if .Focus in fields {node.nav=v.nav;node.order=v.order;node.flags=v.flags}
    if .Drag in fields {node.drop_mode,node.tag,node.accepts,node.ghost=v.drop_mode,v.tag,v.accepts,v.ghost}
}
@(private)
tree_path :: proc "contextless" (out:[]u8,prefix,name:string) -> (path:string,ok:bool) {
    length:=len(prefix)+len(name)+(1 if prefix!="" && name!="" else 0)
    if length>=len(out) {return "",false}
    copy(out,prefix)
    at:=len(prefix)
    if prefix!="" && name!="" {out[at]='/';at+=1}
    copy(out[at:],name)
    return string(out[:length]),true
}
// Dotted provider operands stay rooted at the screen entity even inside a widget.
tree_path_root :: proc(text:string) -> string {
    if len(text)<3 || text[0]!='@' || !expr_letter(text[1]) {return ""}
    i:=2
    for i<len(text) && (expr_letter(text[i]) || expr_digit(text[i])) {i+=1}
    return text[1:i] if i<len(text) && text[i]=='.' else ""
}

tree_semantic_path :: proc(text:string,roots:[]string) -> bool {
    name:=tree_path_root(text)
    for root in roots {if root==name {return true}}
    return false
}

// "@" names the widget's data, "@hp" its field hp and "@stats.hp" a nested field.
@(private)
tree_data_join :: proc(out:[]u8,path,data:string,roots:[]string) -> (joined:string,ok:bool) {
    if len(path)==0 || path[0]!='@' || data=="" || tree_semantic_path(path,roots) {return path,true}
    rest:=path[1:]
    sep:=len(rest)>0 && expr_letter(rest[0])
    length:=len(data)+len(rest)+(1 if sep else 0)
    if length>=len(out) {return "",false}
    copy(out,data)
    if sep {out[len(data)]='.';copy(out[len(data)+1:],rest)} else if rest!="" {copy(out[len(data):],rest)}
    return string(out[:length]),true
}

// Replace each relative operand, leaving quoted keys, literal text and formats intact.
@(private)
tree_data_expression :: proc(pool:^[dynamic]u8,field:^Tree_String,data:string,template:bool,roots:[]string) -> bool {
    text:=tree_string(pool[:],field^)
    changed,ok:=tree_expression_replace(text,"@",data,template,pool.allocator,roots)
    if !ok {return false}
    if changed==text {return true}
    defer delete(changed,pool.allocator)
    field^=tree_string_add(pool,changed)
    return field.offset!=max(u32)
}

// Rename complete paths in expressions. Quoted keys, label prose and formats are literals.
tree_expression_replace :: proc(text,from,to:string,template:bool,allocator:=context.temp_allocator,roots:[]string=nil) -> (string,bool) {
    if from=="" || !strings.contains(text,from) {return text,true}
    output:=make([dynamic]u8,allocator)
    defer delete(output)
    path_byte :: proc(c:u8) -> bool {return expr_letter(c) || expr_digit(c) || c=='.' || c=='$' || c=='@'}
    start:=0
    for i:=0;i<len(text); {
        end:=len(text)
        after:=end
        if template {
            if text[i]!='{' {i+=1;continue}
            if i+1<len(text) && text[i+1]=='{' {i+=2;continue}
            i+=1
            close,colon:=template_end(text[i:])
            if close<0 {return "",false}
            end=i+(colon if colon>=0 else close)
            after=i+close+1
        }
        for ;i<end;i+=1 {
            if text[i]=='"' || text[i]=='\'' {
                close:=strings.index_byte(text[i+1:end],text[i])
                if close<0 {return "",false}
                i+=close+1
                continue
            }
            if !strings.has_prefix(text[i:end],from) {continue}
            if from=="@" && tree_semantic_path(text[i:end],roots) {continue}
            stop:=i+len(from)
            if from!="@" && (i>0 && path_byte(text[i-1]) ||
                stop<end && text[stop]!='.' && path_byte(text[stop])) {continue}
            if _,err:=append(&output,text[start:i]);err!=nil {return "",false}
            if _,err:=append(&output,to);err!=nil {return "",false}
            if from=="@" && stop<end && expr_letter(text[stop]) {
                if _,err:=append(&output,u8('.'));err!=nil {return "",false}
            }
            start=stop
            i=stop-1
        }
        i=after
    }
    if start==0 {return text,true}
    if _,err:=append(&output,text[start:]);err!=nil {return "",false}
    cloned,err:=strings.clone(string(output[:]),allocator)
    return cloned,err==nil
}

@(private)
tree_data_paths :: proc(node:^Tree_Node,pool:^[dynamic]u8,data:string,roots:[]string=nil) -> bool {
    for field,key in binding_slots(node) {
        if key!=.Key {tree_data_expression(pool,field,data,false,roots) or_return}
    }
    return .Localized in node.flags || tree_data_expression(pool,&node.text,data,true,roots)
}

@(private)
Tree_Expansion :: struct {
    data:Tree_Data,
    output:[]Tree_Node,
    text:^[dynamic]u8,
    count:int,
    matched:[]bool,
    components:[TREE_DEPTH]u16,
    allocator:runtime.Allocator,
}
@(private)
tree_expand_range :: proc(e:^Tree_Expansion,nodes:[]Tree_Node,parent:i32,prefix,local_prefix:string,instance:i32,component_depth:int,root_patch:^Tree_Node=nil,inherited_variant:Tree_String={},parent_depth:int=0,data:string="") -> (first:i32,ok:bool) {
    first=i32(e.count)
    maps,error:=make([]i32,len(nodes),e.allocator)
    if error!=nil {return -1,false}
    defer delete(maps,e.allocator)
    subtree,error2:=make([]i32,len(nodes),e.allocator)
    if error2!=nil {return -1,false}
    defer delete(subtree,e.allocator)
    depths,error3:=make([]int,len(nodes),e.allocator)
    if error3!=nil {return -1,false}
    defer delete(depths,e.allocator)
    for &source,at in nodes {
        if source.parent<-1 || int(source.parent)>=at {return -1,false}
        if source.parent>=0 && (!node_kind_holds(nodes[source.parent].kind) && nodes[source.parent].kind!=.Component || int(source.parent+subtree[source.parent])+1!=at) {return -1,false}
        for ancestor:=source.parent;ancestor>=0;ancestor=nodes[ancestor].parent {subtree[ancestor]+=1}
        source:=source
        if (transmute(u32)source.component_fields)&NODE_FIELDS_UNKNOWN!=0 {return -1,false}
        depth:=depths[source.parent]+1 if source.parent>=0 else parent_depth
        if depth>=TREE_DEPTH {return -1,false}
        depths[at]=depth
        destination_parent:=maps[source.parent] if source.parent>=0 else parent
        name:=serial.text_field(source.name[:])
        path_buffer,local_buffer:[TREE_NAME_CAPACITY]u8
        path_name:=name if at!=0 || root_patch==nil else ""
        path,path_ok:=tree_path(path_buffer[:],prefix,path_name)
        local,local_ok:=tree_path(local_buffer[:],local_prefix,name)
        if !path_ok || !local_ok {return -1,false}
        if source.kind==.Component {
            if source.component==0 || int(source.component)>len(e.data.components) || name=="" || component_depth>=TREE_DEPTH || e.data.components[source.component-1].count==0 {return -1,false}
            for active in e.components[:component_depth] {if active==source.component {return -1,false}}
            e.components[component_depth]=source.component
            component:=e.data.components[source.component-1]
            top:=i32(at) if instance==-1 else instance
            next_local:=local if instance>=0 else ""
            next_variant:=source.variant if source.variant.length!=0 else inherited_variant
            // What its widget reads with @: its data, itself read from the data around it.
            data_buffer:[TREE_PATH_CAPACITY]u8
            inner,inner_ok:=tree_data_join(data_buffer[:],tree_string(e.data.text,source.data),data,e.data.provider_roots)
            if !inner_ok {return -1,false}
            root,expanded:=tree_expand_range(e,e.data.component_nodes[component.first:][:component.count],destination_parent,path,next_local,top,component_depth+1,&source,next_variant,depth,inner)
            if !expanded {return -1,false}
            maps[at]=root
            if e.output!=nil && at+1<len(nodes) && nodes[at+1].parent==i32(at) {
                slot:=widget_slot(e.output[root:e.count])
                if slot<0 {return -1,false}
                maps[at]=root+i32(slot)
            }
            continue
        }
        if source.component!=0 {return -1,false}
        node:=source
        for &scope in node.locals {if scope.owner!=0 {scope.owner+=u32(first)}}
        if at==0 && root_patch!=nil {
            tree_node_patch(&node,root_patch.component_fields,root_patch)
            path=prefix
        }
        if node.variant.length==0 {node.variant=inherited_variant}
        if instance>=0 {
            for &override,i in e.data.overrides {
                if int(override.instance)!=int(instance) || serial.text_field(override.node[:])!=local {continue}
                tree_node_patch(&node,override.fields,&override.values)
                e.matched[i]=true
            }
        }
        if int(node.style)>=max(len(e.data.styles),1) || int(node.image)>len(e.data.images) || int(node.anims)>len(e.data.anim_sets) {return -1,false}
        if !tree_layout_finite(node.layout,node.float) || !tree_finite(node.layer.opacity,node.layer.radius,node.layer.backdrop_blur) {return -1,false}
        if e.count>=TREE_EXPANDED_NODES {return -1,false}
        if e.output!=nil && data!="" && !tree_data_paths(&node,e.text,data,e.data.provider_roots) {return -1,false}
        node.parent=destination_parent
        node.component,node.component_fields=0,{}
        tree_text_set(node.name[:],path if name!="" || at==0 && root_patch!=nil else "")
        maps[at]=i32(e.count)
        if e.output!=nil {
            if !uf.node_strings_valid(&node,len(e.text)) {return -1,false}
            e.output[e.count]=node
        }
        e.count+=1
    }
    return first,true
}

// The nodes of linked records (tree_link) with their components expanded, as
// tree_load builds them: row i is node i of the Widget_Tree, named by its path.
tree_strings_valid :: proc(data:Tree_Data) -> bool {
    for &image in data.images {if !uf.vector_valid(image.vector,len(data.text)) {return false}}
    for &s,i in data.states {
        if !uf.assignment_valid(&s,true) {return false}
        for &other in data.states[:i] {if other.path==s.path {return false}}
    }
    for &s in data.component_states {if !uf.assignment_valid(&s,true) {return false}}
    for &s in data.sets {if !uf.assignment_valid(&s,false) {return false}}
    for nodes in ([2][]Tree_Node{data.nodes,data.component_nodes}) {
        for &n in nodes {if !uf.node_actions_valid(&n,len(data.sets)) || !uf.node_strings_valid(&n,len(data.text)) {return false}}
    }
    for &o in data.overrides {if !uf.node_actions_valid(&o.values,len(data.sets)) || !uf.node_strings_valid(&o.values,len(data.text)) {return false}}
    return true
}

tree_expand :: proc(data:Tree_Data,allocator:runtime.Allocator) -> (nodes:[]Tree_Node,text:[dynamic]u8,ok:bool) {
    if !tree_strings_valid(data) {return nil,nil,false}
    if len(data.components)>=int(max(u16)) || len(data.nodes)>TREE_EXPANDED_NODES {return nil,nil,false}
    for &component,i in data.components {
        // A widget names a file the records must be linked with first.
        if component.widget!={} || u64(component.first)+u64(component.count)>u64(len(data.component_nodes)) {return nil,nil,false}
        name:=serial.text_field(component.name[:])
        if name=="" || len(name)>=len(component.name) {return nil,nil,false}
        for &earlier in data.components[:i] {if serial.text_field(earlier.name[:])==name {return nil,nil,false}}
        if component.count==0 {continue}
        range:=data.component_nodes[component.first:][:component.count]
        if range[0].kind==.Component || range[0].parent!=-1 {return nil,nil,false}
        for node,at in range {if at>0 && node.parent<0 {return nil,nil,false}}
    }
    for &override in data.overrides {
        if int(override.instance)>=len(data.nodes) || data.nodes[override.instance].kind!=.Component || (transmute(u32)override.fields)&NODE_FIELDS_UNKNOWN!=0 {return nil,nil,false}
        name:=serial.text_field(override.node[:])
        if name=="" || len(name)>=len(override.node) {return nil,nil,false}
    }
    matched,error:=make([]bool,len(data.overrides),allocator)
    if error!=nil {return nil,nil,false}
    defer delete(matched,allocator)
    e:=Tree_Expansion{data=data,matched=matched,allocator=allocator}
    // Unused templates are validated too, including recursion cycles.
    for &component,i in data.components {
        if component.count==0 {continue}
        e.count=0;e.components[0]=u16(i+1)
        _,valid:=tree_expand_range(&e,data.component_nodes[component.first:][:component.count],-1,"","",-2,1)
        if !valid {return nil,nil,false}
    }
    e.count=0
    _,valid:=tree_expand_range(&e,data.nodes,-1,"","",-1,0)
    if !valid {return nil,nil,false}
    for found in matched {if !found {return nil,nil,false}}
    nodes,error=make([]Tree_Node,e.count,allocator)
    if error!=nil {return nil,nil,false}
    text=make([dynamic]u8,allocator)
    if _,err:=append(&text,..data.text);err!=nil {delete(nodes,allocator);return nil,nil,false}
    e.output,e.count,e.text=nodes,0,&text
    _,valid=tree_expand_range(&e,data.nodes,-1,"","",-1,0)
    if !valid {delete(text);delete(nodes,allocator);return nil,nil,false}
    return nodes,text,true
}

// Names remain local in a template; each instance exposes its own namespace.
tree_component_record :: proc(name:string,first,count:u32) -> (component:Tree_Component) {
    component.first,component.count=first,count
    tree_text_set(component.name[:],name)
    return
}
tree_override_record :: proc(text:^[dynamic]u8,instance:u32,node:string,fields:Node_Fields,values:Node_Desc) -> (override:Tree_Override) {
    override.instance=instance
    override.fields=fields
    override.values=tree_node_record(text,-1,values)
    tree_text_set(override.node[:],node)
    return
}
tree_variant_record :: proc(style:u16,variant:string,states:Style_States,patch:Style_Patch) -> (rule:Tree_Style_Variant) {
    rule.style=style
    rule.states=states
    rule.patch=patch
    tree_text_set(rule.variant[:],variant)
    return
}

// A bare Box has only one possible destination for instance children.
widget_slot :: proc(nodes:[]Tree_Node) -> int {
    if len(nodes)==1 && nodes[0].kind==.Box {return 0}
    for i:=len(nodes)-1;i>=0;i-=1 {if .Slot in nodes[i].flags {return i}}
    return -1
}
