package ui

import "core:fmt"
import "core:strings"
import "mirai:std/base"
import "mirai:std/serial"

// Read between frames. The surface and the result are in layout units.
Widget_Inspection :: struct {
    rect,clip,area:Rect,
    layer:i16,
    opacity:f32,
    laid,tracked,overflow,focusable,navigable,scrolled,disabled,modal:bool,
    blocker:Id,
}

widget_inspect :: proc(ctx:^Context,id:Id,surface:Rect,interactive:bool) -> (r:Widget_Inspection) {
    r.clip,r.opacity=surface,1
    w:=widget_previous(ctx,id)
    if w==nil {
        // A plain container participates in layout without taking input.
        if ctx.layout_started {r.rect,r.laid=layout_find(&ctx.layout,id)}
        r.area=rect_intersect(r.rect,r.clip)
        return
    }
    r.laid,r.tracked,r.layer,r.rect,r.overflow=true,true,w.layer,w.rect,w.text_overflow
    r.disabled,r.scrolled=.Disabled in w.flags,.Scrolled in w.flags
    r.focusable,r.navigable=.Focusable in w.flags,navigation_candidate(ctx,w)
    r.modal=ctx.modal_open && w.layer<ctx.modal_layer
    if .Kept in w.flags {
        if w.clip!=0 {r.clip=rect_intersect(r.clip,w.scissor)}
    } else {
        for at:=w.clip;at!=0;at=ctx.clips[at].parent {
            c:=&ctx.clips[at]
            scissor:=c.rect
            if c.scope!=0 {scissor=rect_through(ctx.scopes[c.scope].m,scissor)}
            r.clip=rect_intersect(r.clip,scissor)
        }
    }
    for at:=w.effect_clip;at!=0;at=ctx.previous_effects[at].parent {
        e:=&ctx.previous_effects[at]
        clip:=e.rect
        if e.scope!=0 {clip=rect_through(ctx.scopes[e.scope].m,clip)}
        r.clip=rect_intersect(r.clip,clip)
        r.opacity*=e.opacity if !e.suppressed else 0
    }
    area:=w.area
    if w.scope!=0 && int(w.scope)<ctx.previous_scope_count {
        r.opacity*=ctx.scopes[w.scope].tint.a
        m:=affine_inverse(ctx.previous_scopes[w.scope])
        r.rect,area=rect_through(m,w.rect),rect_through(m,area)
    }
    r.area=rect_intersect(area,r.clip)
    if interactive && !r.disabled && r.area.w>0 && r.area.h>0 {
        // Use input routing, including its layer, paint order and rounded effect tests.
        hit:=widget_hit(ctx,w.surface,rect_center(r.area))
        if hit!=nil && hit.id!=id {r.blocker=hit.id}
    }
    return
}

Tree_Inspection :: struct {
    states:Style_States,
    variant:string,
    matched:[]Tree_Match `mirai:"optional,label=In application order. Later matches win for the fields they set"`,
    fill,color:Color,
    radius,chamfer:[4]f32,
    font_size:f32,
    bindings:[]Tree_Binding_Value `mirai:"optional"`,
    state:[]Tree_Local_Value `mirai:"optional"`,
}
Tree_Match :: struct {
    source:string, // style or node responsive rule, or state rule of the style
    index:int,
    scope:string `mirai:"optional"`,
    size:[2]f32 `mirai:"optional"`,
    fields:[]string,
    states:Style_States `mirai:"optional"`,
}
Tree_Binding_Value :: struct {property,expression,value:string}
Tree_Local_Value :: struct {name,value:string}

// The first element of enclosing lists, as for tree_node_state. Strings and
// slices borrow the instance, tree and temporary allocator until the next frame.
tree_inspect :: proc(tree:^Widget_Tree,inst:^Tree_Instance,index:int,surface:[2]f32,variant:string,language:string) -> Tree_Inspection {
    return inspect_node(tree,inst,index,surface,variant,language,false)
}

@(private)
inspect_node :: proc(tree:^Widget_Tree,inst:^Tree_Instance,index:int,surface:[2]f32,variant,language:string,look_only:bool) -> (r:Tree_Inspection) {
    if tree==nil || inst==nil || index<0 || index>=tree.node_count || index>=len(inst.bounds) {return}
    c:=tree_node_copy(tree,inst,index,-1)
    if !c.present || c.slot>=len(inst.slot) {return}
    node:=tree.nodes[index]
    slot:=&inst.slot[c.slot]
    copy:=c.slot-int(inst.slots[index])
    plan:=&inst.bounds[index]
    if slot.last_build==inst.build_number && slot.shown {r.states=slot.plain.states}
    if plan.variant.bound {
        r.variant=expr_eval(inst,c.values,plan.variant,copy).text
    } else if ref:=node.variant_name;ref.length>0 {
        r.variant=string(tree.strings[ref.offset:][:ref.length])
    }
    if r.variant=="" {r.variant=variant}
    style:=tree.styles[node.style] if int(node.style)<tree.style_count else Node_Style{}
    matches:=make([dynamic]Tree_Match,context.temp_allocator)
    fields :: proc(keys:Style_Keys) -> []string {
        names:=make([dynamic]string,context.temp_allocator)
        for key in keys {append(&names,STYLE_KEYS[key].name)}
        return names[:]
    }
    if node.responsive!={} {
        responsive_apply(tree,&node,&style,surface,slot.container)
        for run,origin in node.responsive {
            if look_only {break}
            for &rule,i in tree.responsive[run.first:][:run.count] {
                size:=slot.container if rule.scope==.Container else surface
                if responsive_matches(&rule,size) {
                    append(&matches,Tree_Match{"style" if origin==0 else "node",i,fmt.tprint(rule.scope),size,fields(rule.keys),{}})
                }
            }
        }
    }
    variant_id:=style_variant(r.variant)
    if look_only {variant_id=slot.plain.variant}
    rules:=tree_style_rules(tree,node.style)
    for &rule,i in rules {
        if look_only {break}
        if style_rule_holds(&rule,node.style,variant_id,r.states) {
            append(&matches,Tree_Match{source="state",index=i,states=rule.states,fields=fields(style_fields_keys(rule.patch.fields))})
        }
    }
    style=style_resolve(style,rules,node.style,variant_id,r.states)
    if plan.tint.bound {style.fill=bound_color(c.values,plan.tint)}
    if slot.look.seen && style.transition>0 {
        elapsed:=max(slot.look.time-inst.last_dt,0)
        look:=style_look_mix(slot.look.from,slot.look.to,min(elapsed/style.transition,1))
        style.fill,style.text.color=look.fill,look.text
    }
    r.matched,r.fill,r.color,r.font_size,r.radius,r.chamfer=matches[:],style.fill,style.text.color,style.text.size,style.radius,style.chamfer
    if look_only {return}
    r.bindings=inspect_bindings(tree,inst,index,c.values,copy,language)
    locals:=make([dynamic]Tree_Local_Value,context.temp_allocator)
    scope:=node.locals[LOCAL_NODE]
    for &decl,i in inst.declarations[scope.first:][:scope.count] {
        v:=local_initial(&decl)
        for &region in inst.regions {
            if region.kind==.Local && region.src==scope.first+u32(i) && region.parent==i32(scope.owner) {
                v=inst.locals[region.local_start+u32(copy)/(inst.scopes[index].copies/region.count)]
                break
            }
        }
        value:string
        switch decl.value.kind {
        case .Text: value=strings.clone(serial.text_field(v.text[:]),context.temp_allocator)
        case .Bool: value=fmt.tprint(v.on)
        case .Number: value=fmt.tprint(v.number)
        case .Vector: continue
        }
        append(&locals,Tree_Local_Value{fmt.tprintf("$%s",serial.text_field(decl.path[:])),value})
    }
    r.state=locals[:]
    return
}

@(private)
inspect_bindings :: proc(tree:^Widget_Tree,inst:^Tree_Instance,index:int,values:rawptr,copy:int,language:string) -> []Tree_Binding_Value {
    node,p:=&tree.nodes[index],&inst.bounds[index]
    out:=make([dynamic]Tree_Binding_Value,context.temp_allocator)
    template:=inst.templates[index]
    parts:=inst.parts[template.first:][:template.count]
    labels:=BIND_NAMES
    for ref,key in node.binds {
        if ref.length==0 {continue}
        expr:=tree_binding(tree,node,key)
        value:string
        field:Bound
        switch key {
        case .Value:
            if node.kind==.View {value=fmt.tprintf("%x",u64(bound_entity(values,p.value)))}
            else if node.kind==.Color_Picker {value=fmt.tprint(bound_color(values,p.value))}
            else {field=p.value}
        case .Visible: field=p.visible
        case .Selected: field=p.selected
        case .Disabled: field=p.disabled
        case .Tint: value=fmt.tprint(bound_color(values,p.tint))
        case .Image: value=base.asset_id_format(bound_asset(values,p.image),make([]u8,32,context.temp_allocator))
        case .Variant: value=expr_eval(inst,values,p.variant,copy).text
        case .Action: value=bound_name(values,local_at(p.action,copy))
        case .Watch: field=p.watch
        case .Col: field=p.col
        case .Row: field=p.row
        case .Col_Span: field=p.col_span
        case .Row_Span: field=p.row_span
        case .Target: value=fmt.tprintf("%x",u64(bound_entity(values,p.target)))
        case .Position: value=fmt.tprint(bound_position(values,p.position))
        case .Items:
            if node.kind==.List {value=fmt.tprint(tree_list_count(inst,index,values,copy))}
            else {
                b:=Tree_Build{tree=tree,instance=inst}
                options:=tree_options(&b,index,values,inst.texts[index])
                names:=make([]string,options_count(options),context.temp_allocator)
                for &name,i in names {name=option(options,i)}
                value=strings.join(names," | ",context.temp_allocator)
            }
        case .Key:
            items:=&inst.items[index]
            if tree_list_count(inst,index,values,copy)>0 {
                first:=rawptr(uintptr(values)+uintptr(items.offset))
                value=inspect_scalar(inst,first,items.key,0)
            }
        }
        if field.bound {value=inspect_scalar(inst,values,field,copy)}
        if .Password in node.flags && key==.Value {value="[masked]"}
        append(&out,Tree_Binding_Value{labels[key],expr,value})
    }
    if template.template {
        b:=strings.builder_make(context.temp_allocator)
        template_write(&b,inst,values,copy,parts,language)
        append(&out,Tree_Binding_Value{"text",inst.texts[index],strings.to_string(b)})
    }
    return out[:]
}

@(private)
inspect_scalar :: proc(inst:^Tree_Instance,values:rawptr,field:Bound,copy:int) -> string {
    if field.ops==0 && field.local==nil && !field.text && field.kind!=.Enum {
        bytes:=([^]u8)(bound_address(values,field))[:field.size]
        out:serial.Writer
        serial.writer_init(&out,0,context.temp_allocator)
        serial.text_write(&out,inst.schema,field.type,bytes,.Line)
        return string(serial.writer_bytes(&out))
    }
    v:=expr_eval(inst,values,field,copy)
    if field.text || v.text!="" {return v.text}
    if field.kind==.Bool {return fmt.tprint(v.number!=0)}
    return fmt.tprint(v.number)
}

// Whether a node says a cell its parent has no Grid for: nothing would read it.
// The root of a widget says the one it takes where it is used.
tree_cell_ignored :: proc(tree:^Widget_Tree,index:int) -> bool {
    node:=&tree.nodes[index]
    l:=&node.layout
    says:=l.col!=0 || l.row!=0 || l.col_span>1 || l.row_span>1
    for key in CELL_BINDINGS {says||=node.binds[key].length>0}
    if !says {return false}
    if node.parent<0 {return true}
    parent:=&tree.nodes[node.parent]
    for run in parent.responsive {
        for &rule in tree.responsive[run.first:][:run.count] {
            if .Direction in rule.keys && rule.layout.direction==.Grid {return false}
        }
    }
    return parent.layout.direction!=.Grid
}

// Static checks on a loaded tree, after imports, tokens and inheritance resolve.
tree_style_warnings :: proc(tree:^Widget_Tree,style:u16,variant:u64,text:bool) -> (box_shadow:bool,unpaired:Style_States) {
    if int(style)>=tree.style_count {return}
    rules:=tree_style_rules(tree,style)
    if text {
        base:=style_resolve(tree.styles[style],rules,style,variant)
        box_shadow=base.shadow && !style_has_box(&base)
    }
    fields:[Style_State]Style_Fields
    for &rule in rules {
        if rule.states=={} || !style_rule_holds(&rule,style,variant,rule.states) {continue}
        if text && !box_shadow && rule.patch.fields&{.Shadow,.Fill,.Fill2,.Stroke}!={} {
            look:=style_resolve(tree.styles[style],rules,style,variant,rule.states)
            box_shadow=look.shadow && !style_has_box(&look)
        }
        // A combined rule can explicitly restore the color when both states hold.
        for state in rule.states {
            if rule.states=={state} || rule.states-{.Selected}=={state} {
                fields[state]+=rule.patch.fields
            }
        }
    }
    if .Fill in fields[.Selected] && .Text_Color in fields[.Selected] {
        for patch,state in fields {
            if .Fill in patch && .Text_Color not_in patch {unpaired+={state}}
        }
    }
    return
}
