package author

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "mirai:asset"
import ui_cook "mirai:cook/uitree"
import "mirai:core"
import "mirai:host/uitree"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:ui"

doc_color_text :: proc(c:ui.Color) -> string {
    if c[3]==255 {return fmt.tprintf("#%02x%02x%02x",c[0],c[1],c[2])}
    return fmt.tprintf("#%02x%02x%02x%02x",c[0],c[1],c[2],c[3])
}

doc_path :: proc(a:Assets,id:base.Asset_Id) -> string {
    if a.registry!=nil {
        if file,found:=asset.registry_find(a.registry,id);found {return file.path}
    }
    return fmt.tprintf("%016x%016x",id[0],id[1])
}

doc_use_name :: proc(a:Assets,id:base.Asset_Id,fallback:string) -> string {
    if a.registry==nil {return fallback}
    file,found:=asset.registry_find(a.registry,id)
    if !found {return fallback}
    return uitree.file_name(file.path)
}

@(private)
doc_row :: proc(rows:[]^Ui_Json,name:string) -> int {
    if strings.has_prefix(name,"#") && len(name)>1 {
        i,ok:=strconv.parse_int(name[1:],10)
        return i if ok && i>=0 && i<len(rows) else -1
    }
    for row,i in rows {if ui_json_value(row,"name")==name {return i}}
    return -1
}

@(private)
doc_place :: proc(row:^Ui_Json,root:^Ui_Json=nil) -> string {
    if row==root {return "nodes[0]"}
    list:=row.parent
    i,_:=slice.linear_search(list.items[:],row)
    if list.key=="nodes" {return fmt.tprintf("nodes[%d]",i)}
    return fmt.tprintf("%s.children[%d]",doc_place(list.parent,root),i)
}

// An instance can use any unreserved key as an input, even a style key such as color.
// Use the loader's field groups so inspection works with unresolved imports too.
@(private)
doc_summary_key :: proc(key:string,widget:bool) -> bool {
    switch key {
    case "name","kind","key","style","slot","children","multiline","read_only","selectable",
         "sets","custom","drag","step":
        return true
    case "look","vector","responsive","tracks","row_tracks","min_pane","particle","segments":
        return false
    }
    if strings.has_prefix(key,"bind_") {return true}
    if field,known:=ui.doc_instance_field(key);known {
        return field not_in ui.Node_Fields{.Layout,.Float,.Image,.Layer,.Clip,.Style}
    }
    return widget
}

@(private)
doc_summary :: proc(a:Assets,root:^Ui_Json,rows:[]^Ui_Json,out:^serial.Writer) -> string {
    widgets:=make(map[string]bool,context.temp_allocator)
    for item in ui_json_items(root,"use") {
        name:=uitree.file_name(item.value)
        if id,ok:=base.asset_id_parse(item.value);ok {name=doc_use_name(a,id,name)}
        if _,err:=map_insert(&widgets,name,true);err!=nil {return ui.READING_MEMORY}
    }
    for row in rows {
        widget:=widgets[ui_json_value(row,"kind")]
        kept:=0
        for item in row.items {
            if !doc_summary_key(item.key,widget) {continue}
            row.items[kept]=item
            kept+=1
        }
        resize(&row.items,kept)
    }
    serial.text_write_raw(out,`{"filtered":true`)
    for key in ([]string{"use","params","state","states","nodes"}) {
        if section:=ui_json_get(root,key);section!=nil {
            serial.json_key(out,key)
            json_emit(out,section)
        }
    }
    serial.write_u8(out,'}')
    return ui.READING_MEMORY if out.overflow>0 else ""
}

// Whole files are inspectable even with unresolved imports. An editable subtree carries its
// local styles and animations in declaration order, including parts of animation groups.
document_read :: proc(a:Assets,id:base.Asset_Id,node:string,out:^serial.Writer,source:string,summary:=false) -> string {
    file,found:=asset.registry_find(a.registry,id)
    if why:=asset.registry_version_problem(file);why!="" {return why}
    if !found || !file.ui_source {return "expected an interface source"}
    if node=="" && !summary {
        bytes,e:=asset.registry_read(a.registry,file.path,context.temp_allocator)
        if e!=.None {return asset.error_text(e)}
        serial.write_bytes(out,bytes)
        return ""
    }
    root:=ui_json_read(a,id)
    if root==nil {return "the .ui could not be read"}
    rows:=ui_json_rows(root)
    if len(rows)==0 && len(ui_json_items(root,"nodes"))>0 {return ui.READING_MEMORY}
    if node=="" {return doc_summary(a,root,rows,out)}
    at:=doc_row(rows,node)
    if at<0 {return fmt.tprintf("the .ui has no node named '%s'; ui.inspect lists them, and #row names one without a name",node)}
    texts:=texts_read(a,source)
    styles,anims:=make(map[string]bool,context.temp_allocator),make(map[string]bool,context.temp_allocator)
    end:=at
    for row in rows[at:] {
        if row!=rows[at] && !json_inside(row,rows[at]) {break}
        end+=1
        if key:=ui_json_value(row,"key");key!="" {
            if text:=texts_text(&texts,key,source);text!="" && !ui_json_set(row,"text",ui_json_quote(text)) {return ui.READING_MEMORY}
        }
        if summary {continue}
        styles[ui_json_value(row,"style")]=true
        styles[ui_json_value(ui_json_get(row,"look"),"extends")]=true
        for event in ui_json_items(row,"events") {anims[event.value]=true}
    }
    if summary {
        nodes:=ui_json_get(root,"nodes")
        nodes.items[0]=rows[at]
        resize(&nodes.items,1)
        return doc_summary(a,root,rows[at:end],out)
    }
    animations:=ui_json_items(root,"animations")
    for i:=len(animations)-1;i>=0;i-=1 {
        if anims[animations[i].key] {
            for part in ui_json_items(animations[i],"parts") {anims[part.value]=true}
        }
    }
    result:=ui_json_parse(`{"styles":{},"animations":{},"nodes":[]}`)
    if result==nil {return ui.READING_MEMORY}
    for key in ([]string{"styles","animations"}) {
        wanted:=styles if key=="styles" else anims
        dest:=ui_json_get(result,key)
        for item in ui_json_items(root,key) {
            if wanted[item.key] {if _,err:=append(&dest.items,item);err!=nil {return ui.READING_MEMORY}}
        }
    }
    if !ui_json_move(rows[at],result) {return ui.READING_MEMORY}
    json_emit(out,result)
    return ""
}

@(private)
json_inside :: proc(row,root:^Ui_Json) -> bool {
    for p:=row;p!=nil;p=p.parent {if p==root {return true}}
    return false
}

// Match named nodes anywhere in the declared subtree. Anonymous siblings match in order.
@(private)
doc_counts :: proc(old,new:[]^Ui_Json,target:^Ui_Json,written:^Written) -> string {
    named:=make(map[string]^Ui_Json,context.temp_allocator)
    matched:=make(map[^Ui_Json]^Ui_Json,context.temp_allocator)
    for row in old {
        if name:=ui_json_value(row,"name");name!="" {named[name]=row}
        if target==nil || json_inside(row,target) {written.removed+=1}
    }
    for row,i in new {
        name,kind:=ui_json_value(row,"name"),ui_json_value(row,"kind")
        prev:=named[name]
        if prev!=nil && target!=nil && !json_inside(prev,target) {
            return fmt.tprintf("%s.name: the node '%s' is outside the part this write declares",doc_place(row),name)
        }
        if i==0 && target!=nil {
            prev=target
        } else if name=="" {
            parent:=matched[row.parent.parent]
            for other in old {
                if matched[other]!=nil || ui_json_value(other,"name")!="" || ui_json_value(other,"kind")!=kind {continue}
                if row.parent.key=="nodes" && other.parent.key=="nodes" || parent!=nil && other.parent.parent==parent {prev=other;break}
            }
        }
        if prev!=nil && matched[prev]==nil && ui_json_value(prev,"kind")==kind {
            matched[row],matched[prev]=prev,row
            written.removed-=1
        } else {written.made+=1}
    }
    return ""
}

@(private)
doc_drop_anim :: proc(root:^Ui_Json,name:string) {
    for row in ui_json_rows(root) {
        events:=ui_json_get(row,"events")
        if events==nil {continue}
        for i:=len(events.items)-1;i>=0;i-=1 {
            if events.items[i].value==name {ordered_remove(&events.items,i)}
        }
    }
    for anim in ui_json_items(root,"animations") {
        parts:=ui_json_get(anim,"parts")
        if parts==nil {continue}
        for i:=len(parts.items)-1;i>=0;i-=1 {if parts.items[i].value==name {ordered_remove(&parts.items,i)}}
    }
}

@(private)
doc_declare :: proc(root,target,input:^Ui_Json,written:^Written) -> string {
    if input.kind!='{' {return "document must be an object"}
    if ui_json_get(input,"filtered")!=nil {return "a UI summary is read-only; read without summary before writing or use ui.patch"}
    for section in input.items {
        key:=section.key
        switch key {
        case "version":
            if section.raw!=fmt.tprint(asset.UI_SOURCE_VERSION) {return "unsupported interface version"}
        case "id":
            id,ok:=base.asset_id_parse(section.value)
            want,_:=base.asset_id_parse(ui_json_value(root,"id"))
            if !ok || id!=want {return "id must match the interface being edited"}
        case "styles","tokens","animations","state":
            if section.kind!='{' {return fmt.tprintf("%s must be an object",key)}
            dest:=ui_json_get(root,key)
            for item in section.items {
                if dest==nil {
                    if item.kind=='n' {continue}
                    dest=ui_json_ensure(root,key)
                }
                if !ui_json_set(dest,item.key,"" if item.kind=='n' else item.raw) {return ui.READING_MEMORY}
            }
        case "nodes":
            if section.kind!='[' {return "nodes must be an array"}
            if why:=doc_counts(ui_json_rows(root),ui_json_rows(input),target,written);why!="" {return why}
            if target==nil {
                if !ui_json_set(root,key,section.raw) {return ui.READING_MEMORY}
                continue
            }
            if len(section.items)!=1 {return "nodes: with node, the document declares that node alone, and what it holds as its children"}
            next:=section.items[0]
            if ui_json_value(next,"kind")!=ui_json_value(target,"kind") {return "nodes[0].kind: a node keeps its kind; write the node that holds it to put another in its place"}
            if name:=ui_json_value(target,"name");name!="" && ui_json_value(next,"name")=="" {
                if !ui_json_set(next,"name",ui_json_quote(name)) {return ui.READING_MEMORY}
            }
            target.items=next.items
            for item in target.items {item.parent=target}
        case "use","params":
            if target!=nil {
                if key=="use" {
                    if section.kind!='[' {return "use must be an array"}
                    for item in section.items {if item.kind!='"' || !ui_json_use(root,item.value) {return "use needs widget paths"}}
                }
            } else if !ui_json_set(root,key,section.raw) {return ui.READING_MEMORY}
        case: return fmt.tprintf("document has no '%s'; it has version, id, use, state, params, tokens, styles, animations and nodes",key)
        }
    }
    for anim in ui_json_items(input,"animations") {if anim.kind=='n' {doc_drop_anim(root,anim.key)}}
    return ""
}

// Localized source stores the key alone. Only submitted text updates the source language.
@(private)
doc_localize :: proc(rows:[]^Ui_Json,target:^Ui_Json,texts:^Texts) -> string {
    for row in rows {
        if target!=nil && !json_inside(row,target) {continue}
        key:=ui_json_get(row,"key")
        if key==nil {continue}
        if key.kind!='"' {return fmt.tprintf("%s: key must be a string",doc_place(row,target))}
        text:=ui_json_get(row,"text")
        if text!=nil && text.kind!='"' {return fmt.tprintf("%s: text must be a string",doc_place(row,target))}
        value:=ui_json_value(row,"text")
        name:=key.value
        if name=="" {
            if value=="" {return fmt.tprintf("%s: key: \"\" makes the key from the text of the node, and it has none",doc_place(row,target))}
            name=texts_key(texts,value)
            if !ui_json_set(row,"key",ui_json_quote(name)) {return ui.READING_MEMORY}
        }
        if value!="" {
            if why:=texts_set(texts,name,texts.languages[0],value);why!="" {return fmt.tprintf("%s: key: %s",doc_place(row,target),why)}
        }
        if !ui_json_set(row,"text","") {return ui.READING_MEMORY}
    }
    return ""
}

// CLI and RPC validate the exact source bytes they will commit, including partial edits.
ui_apply :: proc(a:Assets,info:^core.World_Info,id:base.Asset_Id,node,text:string,texts:^Texts,written:^Written,fresh,patch:bool) -> (bytes:[]u8,changes:[]Follow_File,problem:string) {
    input:=ui_json_parse(text)
    if input==nil {return nil,nil,"malformed JSON or duplicate key"}
    root:=ui_json_new(id) if fresh else ui_json_read(a,id)
    if root==nil {return nil,nil,"the .ui could not be loaded for editing"}
    before:=ui_json_get(root,"params")
    target:^Ui_Json
    if node!="" {
        rows:=ui_json_rows(root)
        at:=doc_row(rows,node)
        if at<0 {return nil,nil,fmt.tprintf("the .ui has no node named '%s'",node)}
        target=rows[at]
    }
    if patch {problem=document_patch(root,input,written)} else {problem=doc_declare(root,target,input,written)}
    if problem!="" {return}
    rows:=ui_json_rows(root)
    nodes:=patch || ui_json_get(input,"nodes")!=nil
    if nodes && texts!=nil {
        if why:=doc_localize(rows,target,texts);why!="" {return nil,nil,why}
    }
    encoded:=ui_json_bytes(root,fresh?"":root.raw)
    if encoded==nil {return nil,nil,ui.READING_MEMORY}
    data,imports,why:=uitree.read_source(a.registry,a.types,id,string(encoded),roots=host.ui_bind_roots(info))
    if why!="" {
        for item in ui_json_items(input,"styles") {
            if item.kind!='n' {continue}
            for row in rows {
                if ui_json_value(row,"style")==item.key || ui_json_value(ui_json_get(row,"look"),"extends")==item.key {
                    return nil,nil,fmt.tprintf("styles.%s: nodes still take it or change it; give them another style in the same document",item.key)
                }
            }
        }
        return nil,nil,why
    }
    if ui_cook.validate(data,imports,context.temp_allocator)!=.None {
        return nil,nil,fmt.tprintf("the interface would not load: %s. Nothing changed.",load_why(a,data,imports))
    }
    if (nodes || ui_json_get(input,"state")!=nil) && info!=nil {
        if why:=document_paths_check(a,info,id,data,imports,rows,target);why!="" {return nil,nil,why}
    }
    changes,problem=widget_params_follow(a,id,encoded,params_changes(before,ui_json_get(root,"params")))
    return encoded,changes,problem
}

// What a use says, by the key of the document, that makes a node of its
// widget bind path: a parameter that gives it, or the data its @ paths start
// at. Empty: the widget binds it by itself.
doc_use_key :: proc(imports:[]ui.Tree_Data,r:^ui.Tree_Data,use:int,path:string) -> string {
    n:=&r.nodes[use]
    component:=int(n.component)-1
    data:=ui.tree_string(r.text,n.data)
    from_data:=data!="" && (path==data || strings.has_prefix(path,fmt.tprintf("%s.",data)))
    if component>=0 && component<len(imports) {
        for &p in imports[component].params {
            if ui.doc_param_group(p.field)!=.Bindings {continue}
            target:=n
            if node:=serial.text_field(p.node[:]);node!="" {
                target=nil
                for &o in r.overrides {
                    if int(o.instance)==use && serial.text_field(o.node[:])==node {target=&o.values;break}
                }
            }
            if target==nil {continue}
            given:=ui.tree_string(r.text,ui.doc_param_slot(target,p.field)^)
            if given==path || from_data && p.field==.Data && given==data {return serial.text_field(p.name[:])}
        }
    }
    return "data" if from_data else ""
}

document_paths_check :: proc(a:Assets,info:^core.World_Info,id:base.Asset_Id,data:ui.Tree_Data,imports:[]ui.Tree_Data,rows:[]^Ui_Json,target:^Ui_Json) -> string {
    data:=data
    r:=&data
    types:Bind_Types
    defer bind_types_free(&types)
    found:[BIND_PROBLEMS]Bind_Problem
    count:=bind_check(&types,context.allocator,a,info,data,imports,true,found[:],id)
    b:=strings.builder_make(context.temp_allocator)
    failed:=0
    path_error:=false
    for &problem in found[:count] {
        if problem.fault!=.Path && problem.fault!=.Template {continue}
        row:=problem.row if problem.row>=0 else problem.use
        if row<0 || row>=len(rows) || target!=nil && !json_inside(rows[row],target) {continue}
        n:=&r.nodes[row]
        path:=serial.text_field(problem.path[:])
        key:=fmt.tprintf("bind_%s",ui.doc_enum_text(problem.binding))
        // A key is a field of the element of its List: where the node it holds starts.
        scope,scoped:=node_scope(info,r.nodes[:],r.text[:],row+1 if problem.binding==.Key else row)
        why:=path_why(info,scope,path,problem.takes) if scoped else "the game does not have it"
        if failed>0 {strings.write_string(&b,"; ")}
        failed+=1
        path_error||=problem.reason[0]==0
        fmt.sbprintf(&b,"%s '%s': ",doc_place(rows[row],target),serial.text_field(n.name[:]))
        inner:=strings.trim_prefix(strings.trim_prefix(serial.text_field(problem.name[:]),serial.text_field(n.name[:])),"/")
        file:=doc_path(a,r.components[n.component-1].widget) if problem.use>=0 && int(n.component)>0 && int(n.component)<=len(r.components) else ""
        switch {
        case problem.reason[0]!=0: strings.write_string(&b,serial.text_field(problem.reason[:]))
        case problem.fault==.Template && problem.use>=0:
            fmt.sbprintf(&b,"the text of node '%s' of its widget %s names in braces a path the game does not have or cannot show",inner,file)
            if given:=ui.tree_string(r.text,n.data);given!="" {
                fmt.sbprintf(&b," from the data '%s' this use gives its @ paths",given)
            } else {
                strings.write_string(&b,"; write that file with expressions the game provides")
            }
        case problem.fault==.Template:
            text:=ui.tree_string(r.text,n.text)
            fmt.sbprintf(&b,"text '%s': ",text)
            said:=false
            for path in text_field_names(text) {
                if !scoped {continue}
                _,leaf,walked:=path_walk(info,scope,path)
                if walked && type_fits(leaf,.Shown) {continue}
                fmt.sbprintf(&b,"%s{{%s}}: %s","; " if said else "",path,path_why(info,scope,path,.Shown))
                said=true
            }
            if !said {strings.write_string(&b,"check the expression and its format")}
        case problem.use>=0:
            if given:=doc_use_key(imports,r,row,path);given!="" {
                fmt.sbprintf(&b,"%s gives node '%s' of %s the %s '%s': %s",given,inner,file,key,path,why)
            } else {
                fmt.sbprintf(&b,"node '%s' of its widget %s has %s '%s': %s; write that file with a path the game has",inner,file,key,path,why)
            }
        case:
            fmt.sbprintf(&b,"%s '%s': %s",key,path,why)
        }
    }
    if failed==0 {return ""}
    return fmt.tprintf("%s. Nothing changed.%s",strings.to_string(b)," Use ui.paths to find compatible bindings." if path_error else "")
}
