package ui_inspector_editor

import "core:strings"
import "mirai:asset"
import "mirai:cook/author"
import "mirai:editor"
import "mirai:editor/api"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/serial"

// Agents author interfaces as the document does: ui.inspect gives a .ui, or
// one of its nodes, as a document and ui.write makes the file say what a
// document declares. The document is read and written below the editor
// (cook/author); here its methods find the file among the assets of the
// session and write it as a step of its history. A node is named by its name,
// or by "#row". Each call is one step of the history of the file; a call that
// would leave a tree that does not load changes nothing and says why.

@(storage)
Ui_Tree_Api :: struct {provider:editor.Api_Provider}
ui_tree_api_default :: proc() -> Ui_Tree_Api {return {provider={register=tree_api_register}}}

Ui_Ok :: struct {ok:bool}

Tree_Inspect :: struct {
    document:serial.Json `mirai:"label=A read-only summary when requested, otherwise what ui.write takes back in the grammar of the .ui as text: use (the paths of the .ui it takes styles, tokens and widgets from), params of the widget of this file, tokens, styles and animations by name, and nodes: the roots in order, each with name, kind (a ui.Node_Kind or the file of a widget it uses), text, key (the key of the .strings it shows), style or look, image, events, slot and children, and the keys of ui.Tree_Node and of its layout that differ from a new node of its kind"`,
}

Ui_Inspect_Params :: struct {
    asset:string `mirai:"label=the path of a .ui of the project (hud/hud.ui), or its id"`,
    node:string `mirai:"optional,label=name or #row for a subtree, otherwise the whole file"`,
    summary:bool `mirai:"optional,label=Read-only tree with bindings, actions and widget inputs. Omits layout, visuals and style definitions. Use ui.patch for edits or read without summary for ui.write"`,
}

Ui_Patch_Params :: struct {
    asset:string `mirai:"label=Path or id of an existing .ui"`,
    patch:serial.Json `mirai:"label=One edit or ordered array of edits. Each names node and one of set (properties, null resets), insert (child object), move (parent name), rename (new name), remove (true). Optional before names a sibling for insert or move"`,
}

Ui_Write_Params :: struct {
    asset:string `mirai:"label=the path of a .ui of the project (hud/hud.ui), or its id"`,
    node:string `mirai:"optional,label=name or #row: the document declares that node and what it holds, and nothing else of the file changes; absent: the whole file"`,
    document:serial.Json `mirai:"label=as ui.inspect gives it: use (paths of the .ui it takes styles and tokens from, and widgets), params of the widget this file is (name to node.field, node.parameter of a use, or field of its root), tokens, styles and animations by name, and nodes nested, each {name, kind (a Node_Kind, or the name of the file of a widget it uses), text (in the language texts are written in), key (the key of the .strings it shows, which then says that text; '' makes one from the text; absent: the same text in every language), style, look (its own style instead), image, vector, multiline, read_only, selectable, min_pane, the keys of its layout (width, height, gap...), events, slot, children}; a use also the parameters of its widget. tokens, styles and animations it names become what it says, null takes one away, the others stay; the nodes of the file, or of node, become these, matched by name and kind. Without nodes, no node changes"`,
}

@(private)
tree_api_register :: proc(s:^editor.Session) {
    editor.api_method_register(s,{name="ui.inspect",summary="Read a .ui or one subtree as a document for ui.write, or request a read-only summary of structure and behavior.",params=type_info_of(Ui_Inspect_Params),result=type_info_of(Tree_Inspect),flags={.Read_Only},run=api_tree_inspect})
    editor.api_method_register(s,{name="ui.write",summary="Makes a .ui, or one of its nodes, say what a document declares, as ui.inspect gives it; a widget is a .ui of its own and another uses it by name through use. Nodes are matched by name, the others are made and those it does not declare go; a node with key shows that key of the .strings of the project, and its text is what the key says in the language texts are written in. A path its nodes bind that the game of this build lacks fails with what the game has there, and changes nothing. One step of history. On the command line document=@file reads it from a file, and a path that does not exist yet makes the .ui.",params=type_info_of(Ui_Write_Params),result=type_info_of(Tree_Write_Answer),run=api_tree_write})
    editor.api_method_register(s,{name="ui.patch",summary="Edits named nodes without replacing siblings or children. All edits validate and save together as one history step.",params=type_info_of(Ui_Patch_Params),result=type_info_of(Tree_Write_Answer),run=api_tree_patch})
    capture_api_register(s)
}

@(private)
api_tree_inspect :: proc(s:^editor.Session,call:^api.Call) {
    api_flush(s)
    p:=api.call_params(call,Ui_Inspect_Params)
    id,why:=editor.asset_resolve(s,tree_asset_path(p.asset),".ui")
    if why!="" {api.call_fail(call,api.INVALID_PARAMS,why);return}
    texts:=editor.texts_open(s)
    document:serial.Writer
    serial.writer_init(&document,0,call.allocator)
    if problem:=author.document_read(author.assets_of(s.app.assets),id,p.node,&document,texts.languages[0],p.summary);problem!="" {
        api.call_fail(call,api.INVALID_PARAMS,problem)
        return
    }
    api.call_result(call,Tree_Inspect).document=serial.Json(string(serial.writer_bytes(&document)))
}

Tree_Write_Answer :: struct {
    ok:bool,
    made:int `mirai:"label=Nodes the document made"`,
    removed:int `mirai:"label=Nodes it took away, with what they held"`,
}

@(private)
api_tree_write :: proc(s:^editor.Session,call:^api.Call) {
    p:=api.call_params(call,Ui_Write_Params)
    tree_edit(s,call,p.asset,p.node,string(p.document),false)
}

@(private)
api_tree_patch :: proc(s:^editor.Session,call:^api.Call) {
    p:=api.call_params(call,Ui_Patch_Params)
    tree_edit(s,call,p.asset,"",string(p.patch),true)
}

@(private)
tree_edit :: proc(s:^editor.Session,call:^api.Call,named,node,text:string,patch:bool) {
    api_flush(s)
    a:=s.app.assets
    if a==nil {api.call_fail(call,api.SERVER_ERROR,"the editor has no assets");return}
    path:=tree_asset_path(named)
    host.assets_scan(a)
    _,exists:=asset.registry_find_path(&a.registry,path)
    fresh:=!exists && strings.has_suffix(path,".ui") && !strings.contains_rune(path,':')
    if patch && fresh {api.call_fail(call,api.INVALID_PARAMS,"patch needs an existing interface");return}
    id:base.Asset_Id
    if fresh {id=editor.asset_id_new(s)} else {
        problem:string
        if id,problem=editor.asset_resolve(s,path,".ui");problem!="" {api.call_fail(call,api.INVALID_PARAMS,problem);return}
    }
    texts:=editor.texts_open(s)
    written:author.Written
    bytes,changes,why:=author.ui_apply(author.assets_of(a),s.app.info,id,node,text,&texts,&written,fresh,patch)
    if why!="" {api.call_fail(call,api.INVALID_PARAMS,why);return}
    if fresh {
        if problem:=editor.asset_create(s,asset.KIND_UI,path,id);problem!="" {api.call_failf(call,api.INVALID_PARAMS,"asset: %s",problem);return}
    }
    if problem:=source_write(s,id,bytes,"Write");problem!="" {api.call_fail(call,api.SERVER_ERROR,problem);return}
    if problem:=editor.texts_write(s,&texts,"Write");problem!="" {api.call_fail(call,api.SERVER_ERROR,problem);return}
    for change in changes {
        if why:=source_write(s,change.id,change.bytes,"Follow widget parameters");why!="" {api.call_fail(call,api.SERVER_ERROR,why);return}
    }
    api.call_result(call,Tree_Write_Answer)^={ok=true,made=written.made,removed=written.removed}
}

// The path of a .ui as the registry names it: under the folder of the assets.
@(private)
tree_asset_path :: proc(path:string) -> string {return strings.trim_prefix(path,"assets/")}
