package author

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:ui"

// One arena per document. Members keep source order, scalars retain their spelling.
// Pointers survive edits to sibling arrays. The arena also owns the source bytes.
Ui_Json :: struct {
    key,raw,value:string,
    kind:u8, // first byte, including '{', '[' and '"'
    items:[dynamic]^Ui_Json,
    parent:^Ui_Json,
}

ui_json_get :: proc(obj:^Ui_Json,key:string) -> ^Ui_Json {
    if obj!=nil {for child in obj.items {if child.key==key {return child}}}
    return nil
}

ui_json_value :: proc(obj:^Ui_Json,key:string) -> string {
    if v:=ui_json_get(obj,key);v!=nil {return v.value}
    return ""
}

ui_json_items :: proc(obj:^Ui_Json,key:string) -> []^Ui_Json {
    if v:=ui_json_get(obj,key);v!=nil {return v.items[:]}
    return nil
}

@(private)
json_parse_value :: proc(r:^serial.Text_Reader,parent:^Ui_Json,key:string,depth:int) -> ^Ui_Json {
    if depth>serial.TEXT_MAX_DEPTH {return nil}
    v,err:=new(Ui_Json,r.values)
    if err!=nil {return nil}
    v.key,v.kind,v.parent=key,serial.text_peek(r),parent
    v.items.allocator=r.values
    start:=r.offset
    switch v.kind {
    case '{','[':
        r.offset+=1
        close:=u8('}') if v.kind=='{' else u8(']')
        if !serial.text_accept(r,close) {
            for {
                name:string
                if v.kind=='{' {
                    k,ok:=serial.text_string(r)
                    if !ok || !serial.text_accept(r,':') || ui_json_get(v,k)!=nil {return nil}
                    name=k
                    if len(r.scratch)>0 {name=strings.clone(k,r.values)}
                }
                item:=json_parse_value(r,v,name,depth+1)
                if item==nil {return nil}
                if _,e:=append(&v.items,item);e!=nil {return nil}
                if !serial.text_accept(r,',') {break}
            }
            if !serial.text_accept(r,close) {return nil}
        }
    case '"':
        text,ok:=serial.text_string(r)
        if !ok {return nil}
        v.value=text
        if len(r.scratch)>0 {v.value=strings.clone(text,r.values)}
    case:
        if !serial.text_skip(r,depth) {return nil}
        v.value=r.text[start:r.offset]
    }
    v.raw=r.text[start:r.offset]
    return v
}

ui_json_parse :: proc(text:string,allocator:=context.temp_allocator) -> ^Ui_Json {
    if !utf8.valid_string(text) {return nil}
    r:serial.Text_Reader
    serial.text_reader_init(&r,text,allocator)
    root:=json_parse_value(&r,nil,"",0)
    return root if serial.text_end(&r) && r.offset==len(text) else nil
}

ui_json_new :: proc(id:base.Asset_Id) -> ^Ui_Json {
    if id=={} {return nil}
    return ui_json_parse(strings.concatenate({`{"version":`,fmt.tprint(asset.UI_SOURCE_VERSION),`,"id":"`,fmt.tprintf("%016x%016x",id[0],id[1]),`","nodes":[{"name":"root","kind":"Box","width":"grow","height":"grow","float":{"to":"Surface"}}]}`},context.temp_allocator))
}

ui_json_read :: proc(a:Assets,id:base.Asset_Id,allocator:=context.temp_allocator) -> ^Ui_Json {
    file,found:=asset.registry_find(a.registry,id)
    if !found || !file.ui_source {return nil}
    bytes,err:=asset.registry_read(a.registry,file.path,allocator)
    if err!=.None {return nil}
    root:=ui_json_parse(string(bytes),allocator)
    parsed,ok:=base.asset_id_parse(ui_json_value(root,"id"))
    if !ok || parsed!=id {return nil}
    root.raw=string(bytes) // The whole file includes space outside the object.
    return root
}

@(private)
json_emit :: proc(w:^serial.Writer,v:^Ui_Json) {
    if v.kind!='{' && v.kind!='[' {serial.text_write_raw(w,v.raw);return}
    serial.write_u8(w,v.kind)
    for item,i in v.items {
        if v.kind=='{' {serial.json_key(w,item.key,i==0)}
        else if i>0 {serial.write_u8(w,',')}
        json_emit(w,item)
    }
    serial.write_u8(w,'}' if v.kind=='{' else ']')
}

ui_json_bytes :: proc(root:^Ui_Json,source:="") -> []u8 {
    if root==nil {return nil}
    w:serial.Writer
    serial.writer_init(&w,0,context.temp_allocator)
    json_emit(&w,root)
    if w.overflow!=0 {return nil}
    pretty:=serial.json_pretty(string(serial.writer_bytes(&w)),context.temp_allocator)
    if pretty=="" {return nil}
    // A read followed by a write keeps the author's layout and ends the file with LF.
    if source!="" && serial.json_pretty(source,context.temp_allocator)==pretty {
        if strings.has_suffix(source,"\n") {return transmute([]u8)source}
        pretty=source
    }
    return transmute([]u8)strings.concatenate({pretty,"\n"},context.temp_allocator)
}

ui_json_quote :: proc(text:string) -> string {
    w:serial.Writer
    serial.writer_init(&w,0,context.temp_allocator)
    serial.text_write_string(&w,text)
    return string(serial.writer_bytes(&w)) if w.overflow==0 else ""
}

// Empty input removes a member. Only the file creator supplies an asset id.
ui_json_set :: proc(obj:^Ui_Json,key,raw:string) -> bool {
    if obj==nil || obj.kind!='{' || obj.parent==nil && key=="id" {return false}
    old:=ui_json_get(obj,key)
    if raw=="" {
        for child,i in obj.items {if child==old {ordered_remove(&obj.items,i);break}}
        return true
    }
    a:=obj.items.allocator
    v:=ui_json_parse(strings.clone(raw,a),a)
    if v==nil {return false}
    v.parent,v.key=obj,strings.clone(key,a)
    if old!=nil {
        for child,i in obj.items {if child==old {obj.items[i]=v;break}}
    } else if _,err:=append(&obj.items,v);err!=nil {return false}
    return true
}

ui_json_ensure :: proc(obj:^Ui_Json,key:string,empty:="{}") -> ^Ui_Json {
    if v:=ui_json_get(obj,key);v!=nil && v.kind!='n' {return v}
    if !ui_json_set(obj,key,empty) {return nil}
    return ui_json_get(obj,key)
}

ui_json_rows :: proc(root:^Ui_Json,allocator:=context.temp_allocator) -> []^Ui_Json {
    rows:=make([dynamic]^Ui_Json,allocator)
    visit :: proc(list:[]^Ui_Json,out:^[dynamic]^Ui_Json) -> bool {
        for child in list {
            if _,err:=append(out,child);err!=nil {return false}
            if !visit(ui_json_items(child,"children"),out) {return false}
        }
        return true
    }
    return rows[:] if visit(ui_json_items(root,"nodes"),&rows) else nil
}

ui_json_find :: proc(rows:[]^Ui_Json,name:string) -> ^Ui_Json {
    if name!="" {for row in rows {if ui_json_value(row,"name")==name {return row}}}
    return nil
}

// Parent is the document for roots. A nil sibling means append.
ui_json_move :: proc(node,parent:^Ui_Json,before:^Ui_Json=nil) -> bool {
    if node==nil || parent==nil || node==before || node.kind!='{' || parent.kind!='{' {return false}
    if node.items.allocator!=parent.items.allocator {return false}
    for p:=parent;p!=nil;p=p.parent {if p==node {return false}}
    key:="nodes" if parent.parent==nil else "children"
    if before!=nil && (before.parent==nil || before.parent!=ui_json_get(parent,key) || !slice.contains(before.parent.items[:],before)) {return false}
    list:=ui_json_ensure(parent,key,"[]")
    if list==nil || list.kind!='[' {return false}
    old:=node.parent
    at:=len(list.items)
    for child,i in list.items {if child==before {at=i;break}}
    old_at:=-1
    if old!=nil {
        if old.kind!='[' {return false}
        for child,i in old.items {if child==node {old_at=i;break}}
        if old_at<0 {return false}
    }
    if _,err:=inject_at(&list.items,at,node);err!=nil {return false}
    if old!=nil {ordered_remove(&old.items,old_at+int(old==list && at<=old_at))}
    node.parent=list
    return true
}

ui_json_insert :: proc(parent:^Ui_Json,raw:string,before:^Ui_Json=nil) -> ^Ui_Json {
    if parent==nil {return nil}
    a:=parent.items.allocator
    node:=ui_json_parse(strings.clone(raw,a),a)
    return node if ui_json_move(node,parent,before) else nil
}

ui_json_use :: proc(root:^Ui_Json,path:string) -> bool {
    for item in ui_json_items(root,"use") {if item.value==path {return true}}
    list:=ui_json_ensure(root,"use","[]")
    if list==nil || list.kind!='[' {return false}
    a:=list.items.allocator
    item:=ui_json_parse(strings.clone(ui_json_quote(path),a),a)
    if item==nil {return false}
    item.parent=list
    _,err:=append(&list.items,item)
    return err==nil
}

@(private)
json_retarget :: proc(root:^Ui_Json,rows:[]^Ui_Json,from,to:string,keep_targets:=false) -> bool {
    if from=="" {return true}
    raw:=ui_json_quote(to)
    page:=""
    if node:=ui_json_find(rows,from);node!=nil && node.parent!=nil {
        owner:=node.parent.parent
        if ui_json_value(owner,"kind")=="Switcher" {
            page=ui_json_value(owner,"bind_value")
            if !strings.has_prefix(page,"$") {page=""}
        }
    }
    if page!="" {
        state:=ui_json_get(root,"state")
        if ui_json_value(state,page[1:])==from && (to=="" || !ui_json_set(state,page[1:],raw)) {return false}
    }
    for row in rows {
        if ui_json_value(row,"ghost")==from && !ui_json_set(row,"ghost",raw if to!="" else "") {return false}
        if page!="" {
            set:=ui_json_get(row,"set")
            if ui_json_value(set,page)==from && (to=="" || !ui_json_set(set,page,raw)) {return false}
        }
        for nav in ui_json_items(row,"nav") {
            if nav.value==from {
                nav.raw=strings.clone(raw,nav.items.allocator)
                nav.value=strings.clone(to,nav.items.allocator)
            }
        }
    }
    params:=ui_json_get(root,"params")
    if params!=nil && !keep_targets {
        for i:=len(params.items)-1;i>=0;i-=1 {
            p:=params.items[i]
            if p.value!=from && (strings.last_index_byte(p.value,'.')!=len(from) || !strings.has_prefix(p.value,from)) {continue}
            target:=ui_json_quote(fmt.tprintf("%s%s",to,p.value[len(from):])) if to!="" else ""
            if !ui_json_set(params,p.key,target) {return false}
        }
    }
    return true
}

ui_json_rename :: proc(root,node:^Ui_Json,name:string) -> bool {
    if name=="" || len(name)>=ui.TREE_NAME_CAPACITY || strings.index_byte(name,0)>=0 {return false}
    rows:=ui_json_rows(root)
    if !slice.contains(rows,node) {return false}
    if other:=ui_json_find(rows,name);other!=nil && other!=node {return false}
    from:=ui_json_value(node,"name")
    return json_retarget(root,rows,from,name) && ui_json_set(node,"name",ui_json_quote(name))
}

ui_json_delete :: proc(root,node:^Ui_Json,keep_targets:=false) -> bool {
    if node==nil || node.parent==nil || node.parent.kind!='[' {return false}
    rows:=ui_json_rows(root)
    if !slice.contains(rows,node) {return false}
    for row in rows {
        for p:=row;p!=nil;p=p.parent {
            if p!=node {continue}
            if !json_retarget(root,rows,ui_json_value(row,"name"),"",keep_targets) {return false}
            break
        }
    }
    for child,i in node.parent.items {
        if child==node {ordered_remove(&node.parent.items,i);node.parent=nil;return true}
    }
    return false
}
