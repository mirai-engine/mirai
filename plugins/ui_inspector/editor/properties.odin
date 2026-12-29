package ui_inspector_editor

import "core:fmt"
import "core:reflect"
import "core:strings"
import "core:mem/virtual"
import "core:slice"
import "mirai:asset"
import "mirai:cook/author"
import "mirai:editor"
import "mirai:editor/kit"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/serial"
import uf "mirai:std/ui_format"
import "mirai:ui"

properties_head :: proc(s:^editor.Session,u:^Ui_Inspector) {
    ctx:=s.gui.ctx
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(editor.INSPECTOR_HEAD),padding={11,0,7,0},gap=6,align_y=.Center}) {
        n:=selected_node(u)
        if n==nil {ui.label(ctx,"Properties",ui.metric(ctx,"font_heading"),ui.tone(ctx,"text"));return}
        ui.icon(ctx,node_icon(n),ui.tone(ctx,"text_muted"),15)
        buffer:=u.buffer[:ui.TREE_NAME_CAPACITY]
        copy(buffer,n.name[:])
        length:=len(serial.text_field(buffer[:]))
        if ui.text_field(ctx,ui.id(ctx,"name",u.selected),buffer[:len(buffer)-1],&length,{width=ui.GROW,inline=true,placeholder="Node name",text={size=ui.metric(ctx,"font_heading"),font=ui.FONT_SEMIBOLD}}).changed {
            if author.ui_json_rename(u.root,u.rows[u.selected],string(buffer[:length])) {
                u.rename.from,u.rename.to=n.name,{}
                base.text_set(u.rename.to[:],string(buffer[:length]))
                changed(u,"Rename node")
            } else {editor.notify(s,"Choose a nonempty, unique node name")}
        }
    }
}

Pane :: struct {s:^editor.Session,u:^Ui_Inspector,ctx:^ui.Context,node:^author.Ui_Json,needle:string}

@(deferred_in=group_end)
group :: proc(p:^Pane,title:string) -> bool {
    ui.id_push(p.ctx,ui.id(p.ctx,title))
    editor.card_begin(p.s)
    open:=editor.section(p.s,title,folded=title=="Tokens" && p.node!=nil) || p.needle!=""
    editor.card_body_begin(p.s)
    return open
}

@(private)
group_end :: proc(p:^Pane,title:string) {
    editor.card_body_end(p.s)
    editor.card_end(p.s)
    ui.id_pop(p.ctx)
}

put :: proc(p:^Pane,obj:^author.Ui_Json,key,raw:string) {
    if !p.u.read {return}
    if author.ui_json_set(obj,key,raw) && (raw=="" || author.ui_grid_choice(obj,key)) {changed(p.u,"Edit property")}
    else {editor.notify(p.s,fmt.tprintf("Invalid value for %s",key));p.u.read,p.u.pending=false,false}
}

@(private)
color_swatch :: proc(p:^Pane,color:ui.Color,shown:string) -> (text:string,edited:bool) {
    ctx,u:=p.ctx,p.u
    swatch,popup:=ui.id(ctx,"swatch"),ui.id(ctx,"picker")
    rgb:=[3]f32{f32(color.r),f32(color.g),f32(color.b)}/255
    if kit.color_swatch(ctx,swatch,rgb,ui.popup_is_open(ctx,popup),ui.metric(ctx,"row")).clicked {
        anchor,_:=ui.widget_rect(ctx,swatch)
        ui.color_picker_set(&u.picker,rgb)
        ui.popup_open(ctx,popup,anchor)
        u.color_popup=popup
    }
    if ui.popup(ctx,popup,{width=240,padding=12,align_right=true}) {
        if kit.color_picker(ctx,ui.id_derive(ctx,popup,"channels"),&u.picker).changed {
            alpha:=color.a if color.a!=0 || shown!="" else 255
            return author.doc_color_text(ui.rgb_color(ui.color_picker_rgb(&u.picker),alpha)),true
        }
    }
    return
}

field :: proc(p:^Pane,key,label:string,section:="",binding:="",options:[]string=nil,typed:=false,hint:="",color:^ui.Color=nil) {
    if !base.contains_fold(label,p.needle) && !base.contains_fold(key,p.needle) {return}
    ctx,u:=p.ctx,p.u
    obj:=p.node if section=="" else author.ui_json_get(p.node,section)
    value:=author.ui_json_get(obj,key)
    shown:=""
    if value!=nil {shown=value.value if value.kind=='"' else value.raw}
    ui.id_push(ctx,ui.id(ctx,key))
    defer ui.id_pop(ctx)
    if kit.property(ctx,label) {
        text,edited:=shown,false
        if len(options)>0 {
            at:=-1
            for name,i in options {if strings.equal_fold(name,shown) {at=i}}
            if ui.dropdown(ctx,ui.id(ctx,"choice"),{list=options},&at,{width=-1,empty="Default"}) {text,edited=options[at],true}
        } else {
            if color!=nil {
                if picked,ok:=color_swatch(p,color^,shown);ok {text,edited=picked,true}
            }
            buffer:=u.buffer[:]
            length:=copy(buffer[:],text)
            if ui.text_field(ctx,ui.id(ctx,"value"),buffer[:],&length,{width=ui.GROW,placeholder=hint,disabled=len(shown)>len(buffer)}).changed {
                text,edited=strings.clone(string(buffer[:length]),context.temp_allocator),true
            }
            if binding!="" {
                if path,chosen:=path_picker(p.s,u,binding);chosen {text,edited=path,true}
            }
        }
        if value!=nil && ui.button(ctx,ui.id(ctx,"clear"),{icon=.Cross,tip="Reset",variant="ghost",width=20}).clicked {text,edited="",true}
        if !edited {return}
        raw:=author.ui_json_quote(text) if text!="" else ""
        if typed && text!="" && (text[0]=='[' || text[0]=='{' || text[0]=='-' || text[0]>='0' && text[0]<='9' && !strings.has_suffix(text,"%")) {raw=text}
        if section!="" {
            obj=author.ui_json_ensure(p.node,section)
            if section=="look" {
                if style:=author.ui_json_get(p.node,"style");style!=nil {
                    put(p,obj,"extends",style.raw)
                    put(p,p.node,"style","")
                }
            }
        }
        put(p,obj,key,raw)
        if section!="" && obj!=nil && len(obj.items)==0 {put(p,p.node,section,"")}
    }
}

styles :: proc(p:^Pane) {
    ctx,u:=p.ctx,p.u
    names:=u.style_names
    obj,key:=p.node,"style"
    if look:=author.ui_json_get(p.node,"look");look!=nil {obj,key=look,"extends"}
    at:=0
    for name,i in names {if name==author.ui_json_value(obj,key) {at=i}}
    if kit.property(ctx,"Style") {
        if ui.dropdown(ctx,ui.id(ctx,"style"),{list=names[:]},&at,{width=-1,searchable=true}) {
            put(p,obj,key,author.ui_json_quote(names[at]) if at>0 else "")
        }
    }
    // The preview has already resolved tokens, imported styles and inheritance.
    look:ui.Node_Style
    preview:=&u.preview
    if at:=preview_node_of(preview,u.selected);preview.valid && at>=0 && at<preview.tree.node_count {
        look=preview.tree.styles[preview.tree.nodes[at].style]
    }
    field(p,"color","Text color","look",hint="#RRGGBB or token",color=&look.text.color)
    field(p,"fill","Fill","look",hint="#RRGGBB or token",color=&look.fill)
    field(p,"stroke","Stroke","look",hint="#RRGGBB or token",color=&look.stroke)
    field(p,"radius","Radius","look",typed=true)
    field(p,"size","Font size","look",typed=true)
}

// Named choices follow source order, with the local declaration first.
property_choices :: proc(u:^Ui_Inspector) {
    alloc:=virtual.arena_allocator(&u.arena)
    names:=make([dynamic]string,alloc)
    tokens:=make([dynamic]string,alloc)
    append(&names,"None")
    for i in -1..<len(u.imports) {
        data:=u.data if i<0 else u.imports[i]
        for &info in data.style_infos {
            name:=serial.text_field(info.name[:])
            if name!="" && !slice.contains(names[:],name) {append(&names,name)}
        }
        for &token in data.tokens {
            value:=fmt.tprintf("%v",token.number) if token.numeric else author.doc_color_text(token.color)
            line:=fmt.aprintf("%s   %s",serial.text_field(token.name[:]),value,allocator=alloc)
            if !slice.contains(tokens[:],line) {append(&tokens,line)}
        }
    }
    u.style_names,u.token_lines=names[:],tokens[:]
    for b in ui.Binding {
        name:=fmt.tprintf("%v",b)
        u.bind_keys[b]=fmt.aprintf("bind_%s",strings.to_lower(name,context.temp_allocator),allocator=alloc)
    }
}

properties :: proc(s:^editor.Session,u:^Ui_Inspector,a:^host.Assets,width:f32) {
    n:=selected_node(u)
    ctx:=s.gui.ctx
    p:=Pane{s=s,u=u,ctx=ctx,needle=string(u.search[:u.search_length])}
    defer if len(u.token_lines)>0 {
        if group(&p,"Tokens") {
            for line in u.token_lines {
                if base.contains_fold(line,p.needle) {ui.label(ctx,line,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted"))}
            }
        }
    }
    if n==nil {return}
    p.node=u.rows[u.selected]
    ui.id_push(ctx,ui.id(ctx,"node",u.selected))
    defer ui.id_pop(ctx)
    for &problem in u.problem[:u.problem_count] {
        if problem.row==u.selected || problem.use==u.selected {ui.text(ctx,author.bind_problem_text(author.assets_of(a),&problem),ui.prose(ctx,ui.metric(ctx,"font_small"),ui.tone(ctx,"danger")))}
    }
    kind:=n.kind
    if c:=int(n.component)-1;kind==.Component && c>=0 && c<len(u.imports) {
        widget:=u.imports[c]
        if len(widget.nodes)>0 {kind=widget.nodes[0].kind}
        if group(&p,"Widget") {
            field(&p,"data","Data",binding="Data")
            for &param in widget.params {
                name:=serial.text_field(param.name[:])
                field(&p,name,name,binding=name if binding_param(param.field) else "")
            }
        }
    }
    allowed:=uf.node_bindings_allowed(kind)
    if uf.node_has_text(kind) {
        if group(&p,"Content") {
            if .Localized in n.flags {
                language:=serial.text_field(u.stage.language[:])
                text:=base.text(host.app_texts(s.app),ui.tree_string(u.data.text,n.text),language) or_else ""
                if kit.property(ctx,"Text") {
                    buffer:=u.buffer[:]
                    length:=copy(buffer[:],text)
                    if ui.text_field(ctx,ui.id(ctx,"translation"),buffer[:],&length,{width=ui.GROW,disabled=len(text)>len(buffer)}).changed {
                        if language=="" {language=texts_languages(s,u)[0]}
                        node_text_set(s,u,n,language,string(buffer[:length]))
                    }
                }
            } else {field(&p,"text","Text")}
            field(&p,"key","Localized key")
            if n.kind==.Field {
                field(&p,"multiline","Multiline",typed=true)
                field(&p,"read_only","Read only",typed=true)
            }
            if n.kind==.Text || n.kind==.Rich_Text {field(&p,"selectable","Selectable",typed=true)}
            if kind==.Prompt {
                if n.bind_action.length==0 {field(&p,"action","Action")}
                field(&p,"hold","Hold (seconds)",typed=true)
            }
        }
    }
    if .Image in allowed {
        if group(&p,"Image") {
            if n.kind==.Image {field(&p,"vector","Vector",typed=true)}
            texture:base.Asset_Id
            if n.image>0 && int(n.image)<=len(u.data.images) {texture=u.data.images[n.image-1].texture}
            if kit.property(ctx,"Texture") {
                room:=max(width-ui.metric(ctx,"label_width")-54,80)
                key:=base.hash_combine(base.hash_combine(u.id[0],u.id[1]),u64(u.selected)+1)
                if editor.held_asset_button(s,ui.id(ctx,"texture"),key,{0=asset.KIND_TEXTURE},&texture,room) {
                    image:=author.ui_json_ensure(p.node,"image")
                    put(&p,image,"texture",author.ui_json_quote(editor.asset_path(s,texture)) if texture!={} else "")
                    if image!=nil && len(image.items)==0 {put(&p,p.node,"image","")}
                }
            }
            field(&p,"fit","Fit","image",options=reflect.enum_field_names(ui.Image_Fit))
        }
    }
    if group(&p,"Layout") {
        field(&p,"width","Width",typed=true,hint="fit, grow, 50%, 120")
        field(&p,"height","Height",typed=true,hint="fit, grow, 50%, 120")
        field(&p,"z_order","Z order",typed=true)
        field(&p,"col","Grid column",typed=true)
        field(&p,"row","Grid row",typed=true)
        field(&p,"col_span","Column span",typed=true)
        field(&p,"row_span","Row span",typed=true)
        field(&p,"responsive","Responsive",typed=true,hint="Array of rules")
        if ui.node_kind_holds(kind) {
            field(&p,"justify","Justify",options=reflect.enum_field_names(ui.Justify))
            field(&p,"direction","Direction",options=reflect.enum_field_names(ui.Direction))
            if n.kind==.Split_Pane {field(&p,"min_pane","Minimum pane",typed=true)}
            field(&p,"gap","Gap",typed=true)
            field(&p,"padding","Padding",typed=true,hint="8 or [L,T,R,B]")
            field(&p,"align_x","Align X",options=reflect.enum_field_names(ui.Align))
            field(&p,"align_y","Align Y",options=reflect.enum_field_names(ui.Align))
            field(&p,"columns","Columns",typed=true)
            field(&p,"tracks","Column tracks",typed=true,hint=`[120,"grow"]`)
            field(&p,"row_tracks","Row tracks",typed=true,hint="[32,40]")
            field(&p,"auto_fit_min","Auto-fit minimum",typed=true)
            field(&p,"to","Float","float",options=reflect.enum_field_names(ui.Float_To))
            if n.float.to!=.None {
                field(&p,"anchor","Anchor","float",options=reflect.enum_field_names(ui.Anchor))
                field(&p,"pivot","Pivot","float",options=reflect.enum_field_names(ui.Anchor))
                field(&p,"offset","Offset","float",typed=true,hint="[X,Y]")
            }
        }
    }
    if group(&p,"Appearance") {styles(&p)}
    if group(&p,"Bindings") {
        for b in ui.Binding {
            if b not_in allowed {continue}
            name:=reflect.enum_field_names(ui.Binding)[b]
            field(&p,u.bind_keys[b],name,binding=name)
        }
        if kind==.Radio {field(&p,"value","Value",typed=true)}
        if kind==.Button {field(&p,"set","Set",typed=true)}
    }
}
