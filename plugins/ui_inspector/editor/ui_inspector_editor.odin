package ui_inspector_editor

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "mirai:asset"
import ui_cook "mirai:cook/uitree"
import "mirai:host/uitree"
import "mirai:cook/author"
import "mirai:core"
import "mirai:editor"
import "mirai:engine/gui"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:ui"

SCOPE :: ui.Id(0x75696e73)
TEXT_EDIT :: 1024
UI_VIEWS :: 8
NODE_DRAG :: f32(4)

// The cards of Create that put interfaces in the scene: one over the screen,
// a panel that keeps its rotation in the world and one that always faces the
// camera. Each shows the .ui chosen in the content browser, if any.

@(storage)
Ui_Cards :: struct {provider:editor.Card_Provider}

ui_cards_default :: proc() -> (cards:Ui_Cards) {
    cards.provider.cards[0]={
        recipe="interface",group="UI",color={130,190,255,255},component=gui.UI_Screen,chosen=true,
        // A screen with a bar and a button.
        drawing=ui.icon_drawing(
            ui.icon_part(.Loop,{{-6.5,-5},{6.5,-5},{6.5,5},{-6.5,5}}),
            ui.icon_part(.Line,{{-4.5,-2.5},{4.5,-2.5}}),
            ui.icon_part(.Fill,{{-1.5,1},{4.5,1},{4.5,3},{-1.5,3}},shade=70),
        ),
    }
    cards.provider.cards[1]={
        recipe="panel",group="UI",color={130,190,255,255},component=gui.World_Widget,chosen=true,facing=true,
        // A panel seen at an angle.
        drawing=ui.icon_drawing(
            ui.icon_part(.Loop,{{-6,-4},{5,-6},{5,4},{-6,6}}),
            ui.icon_part(.Line,{{-3.5,-1.5},{2.5,-2.5}}),
            ui.icon_part(.Line,{{-3.5,1.5},{2.5,0.5}}),
        ),
    }
    cards.provider.cards[2]={
        recipe="billboard",group="UI",color={130,190,255,255},component=gui.World_Widget,chosen=true,
        // A panel on a post, facing whoever looks.
        drawing=ui.icon_drawing(
            ui.icon_part(.Loop,{{-6,-6},{6,-6},{6,1},{-6,1}}),
            ui.icon_part(.Line,{{0,1},{0,6.5}}),
            ui.icon_part(.Disc,{{0,-2.5}},radius=1.5,shade=70),
        ),
    }
    return
}

@(storage)
Ui_Documents :: struct {provider:editor.Asset_Document_Provider}
ui_documents_default :: proc() -> Ui_Documents {
    return {provider={kinds={0=asset.KIND_UI},count=1,hierarchy={0},flat={0},creates={0},create=ui_create}}
}

ui_create :: proc(s:^editor.Session,kind:asset.Fourcc,id:base.Asset_Id) -> []u8 {
    if kind!=asset.KIND_UI || id=={} {return nil}
    return author.ui_json_bytes(author.ui_json_new(id))
}

Node_Rename :: struct {from,to:[ui.TREE_NAME_CAPACITY]u8}

@(storage)
Ui_Inspector :: struct {
    allocator:runtime.Allocator,
    id:base.Asset_Id,
    read,failed,pending:bool,
    stamp:[2]i64,
    cursor:int,
    revision,change:u64,
    arena:virtual.Arena,
    allocated:bool,
    root:^author.Ui_Json,
    rows:[]^author.Ui_Json,
    data:ui.Tree_Data,
    imports:[]ui.Tree_Data,
    selected,scrolled:int,
    folded:[]bool,
    label:string,
    rename:Node_Rename,
    preview:Preview,
    stage:Stage,
    gesture:Stage_Gesture,
    picker:ui.Color_Picker,
    color_popup:ui.Id,
    editing:Inline_Edit,
    input:Preview_Input,
    languages:Texts_Languages,
    views:[UI_VIEWS]Ui_View,
    view_clock:u64,
    nodes_scroll,properties_scroll,add_scroll,pick_scroll:[2]f32,
    search,filter:[64]u8,
    buffer:[TEXT_EDIT]u8,
    search_length,filter_length:int,
    choices:[]Path_Choice,
    pick_note,prefix:string,
    widgets,style_names,token_lines:[]string,
    bind_keys:[ui.Binding]string,
    bind_types:author.Bind_Types,
    problems:[dynamic]author.Bind_Problem,
    checked:[dynamic]Ui_Checked,
    checked_uses:[dynamic]base.Asset_Id,
    checked_info:^core.World_Info,
    checked_revision:u64,
    problem:[author.BIND_PROBLEMS]author.Bind_Problem,
    problem_count:int,
    info:^core.World_Info,
}

ui_inspector_free :: proc(u:^Ui_Inspector) {
    if u.allocated {virtual.arena_destroy(&u.arena)}
    preview_free(&u.preview)
    delete(u.input.actions)
    for choice in u.choices {delete(choice.path,u.allocator)}
    delete(u.choices,u.allocator);delete(u.prefix,u.allocator);delete(u.pick_note,u.allocator)
    author.bind_types_free(&u.bind_types)
    delete(u.problems);delete(u.checked);delete(u.checked_uses)
    u^={}
}

@(step="ui",after="editor_panels")
ui_inspector_document :: proc(s:^editor.Session,u:^Ui_Inspector,app:^host.App,input:core.Frame_Input) {
    g:=s.gui
    d:=editor.asset_document_active(s)
    if u.pending && (d==nil || d.id!=u.id || d.kind!=asset.KIND_UI || editor.playing(s)) {inspector_flush(s,u)}
    if !g.begun || editor.playing(s) {return}
    if d==nil || d.kind!=asset.KIND_UI {return}
    a:=app.assets
    if a==nil {return}
    if u.allocator.procedure==nil {
        u.allocator=app.allocator
        u.selected=-1
        u.stage=STAGE_DEFAULT
    }
    inspector_sync(s,u,a,d.id,d.history.cursor)
    // What the AI is told the user picked: the node chosen, by name, or by kind and row.
    if n:=selected_node(u);n!=nil {
        kind:=author.ui_json_value(u.rows[u.selected],"kind")
        name:=serial.text_field(n.name[:])
        editor.asset_document_pick(d,{fmt.tprintf("%s (%s)",name,kind) if name!="" else fmt.tprintf("%s %d",kind,u.selected)})
    } else {editor.asset_document_pick(d,nil)}
    ctx:=g.ctx
    // Auto: the prompts of the device used last, as a game shows them.
    if !u.stage.fixed {
        gamepads:=input.gamepads
        gui.family_update(&u.stage.family,input.device,gamepads[:],true,-1)
    }
    stage_toolbar(s,u)
    hierarchy_build(s,u,a)
    document,details,room:=editor.asset_workspace_details(s)
    id:=ui.id_derive(ctx,SCOPE,"document")
    if ui.panel(ctx,id,document) {
        ui.id_push(ctx,id)
        defer ui.id_pop(ctx)
        if ui.box(ctx,{width=ui.GROW,height=ui.GROW,align_x=.Center,align_y=.Center}) {
            switch {
            case u.failed:          ui.label(ctx,"The file cannot be read",ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted"))
            case !u.read:
            case:                   preview_column(s,u,app)
            }
        }
    }
    // The properties, as Details shows an entity.
    properties_id:=ui.id_derive(ctx,SCOPE,"properties")
    if u.read {
        if ui.panel(ctx,properties_id,details) {
            ui.id_push(ctx,properties_id)
            defer ui.id_pop(ctx)
            properties_head(s,u)
            origin:=editor.ai_provenance_asset_row(s)
            if ui.box(ctx,{width=ui.GROW,height=ui.fixed(editor.SEARCH_BAR),padding={8,0,8,6},align_y=.Center}) {
                if editor.search_field(s,ui.id(ctx,"search"),u.search[:],&u.search_length,"Search properties") {u.properties_scroll=0}
                editor.scroll_shadow(s,u.properties_scroll.y>0)
            }
            // What another node shows has another length: kept, the offset could show nothing.
            if u.scrolled!=u.selected {u.properties_scroll,u.scrolled={},u.selected}
            if ui.scroll_area(ctx,ui.id(ctx,"properties"),&u.properties_scroll,{height=ui.FIT,max_height=max(room-editor.INSPECTOR_HEAD-origin-editor.SEARCH_BAR,40),padding={8,7,8,8},gap=7,fade=ui.tone(ctx,"panel")}) {
                properties(s,u,a,details.width.value)
            }
        }
    }
    inspector_commit(s,u,a,d)
}

@(private)
inspector_commit :: proc(s:^editor.Session,u:^Ui_Inspector,a:^host.Assets,d:^editor.Asset_Document) {
    if u.color_popup!=0 && !ui.popup_is_open(s.gui.ctx,u.color_popup) {u.color_popup=0}
    if u.read && u.pending && u.gesture.handle==.None && u.color_popup==0 {inspector_write(s,u,a,d)}
}

selected_node :: proc(u:^Ui_Inspector) -> ^ui.Tree_Node {
    if !u.read || u.selected<0 || u.selected>=len(u.data.nodes) {return nil}
    return &u.data.nodes[u.selected]
}

changed :: proc(u:^Ui_Inspector,label:string) {
    if !u.pending {u.label=label}
    u.pending=true
    u.change+=1
}

@(private)
inspector_sync :: proc(s:^editor.Session,u:^Ui_Inspector,a:^host.Assets,id:base.Asset_Id,cursor:int) {
    stamp:=file_stamp(a,id)
    if u.id!=id {
        view_keep(u)
        preview_free(&u.preview)
        u.id,u.read,u.failed,u.pending=id,false,false,false
        u.folded=nil
        view_take(u)
    } else if u.pending || (u.read || u.failed) && u.stamp==stamp && u.cursor==cursor && u.revision==a.revision && u.info==s.app.info {return}
    name:string
    if n:=selected_node(u);n!=nil {name=strings.clone(serial.text_field(n.name[:]),context.temp_allocator)}
    closed:=make([dynamic]string,context.temp_allocator)
    for folded,i in u.folded {
        if folded {append(&closed,strings.clone(author.ui_json_value(u.rows[i],"name"),context.temp_allocator))}
    }
    if u.allocated {virtual.arena_destroy(&u.arena)}
    u.root,u.rows,u.data,u.imports,u.folded=nil,nil,{},nil,nil
    u.widgets=nil
    u.read,u.failed,u.stamp,u.cursor,u.revision,u.info=false,true,stamp,cursor,a.revision,s.app.info
    if u.color_popup!=0 {
        ui.popup_close(s.gui.ctx,u.color_popup)
        u.color_popup=0
    }
    u.editing,u.gesture,u.rename={},{},{}
    u.allocated=virtual.arena_init_growing(&u.arena)==nil
    if !u.allocated {return}
    alloc:=virtual.arena_allocator(&u.arena)
    u.root=author.ui_json_read(author.assets_of(a),id,alloc)
    if u.root==nil {return}
    why:string
    u.data,u.imports,why=uitree.read_source(&a.registry,&a.types,id,u.root.raw,alloc,roots=host.ui_bind_roots(u.info,alloc))
    if why!="" {editor.notify(s,why);return}
    u.rows=author.ui_json_rows(u.root,alloc)
    if len(u.rows)!=len(u.data.nodes) {return}
    u.folded=make([]bool,len(u.rows),alloc)
    if len(u.folded)!=len(u.rows) {return}
    for name in closed {
        if name!="" {for row,i in u.rows {if author.ui_json_value(row,"name")==name {u.folded[i]=true;break}}}
    }
    u.selected=min(max(u.selected,0),len(u.rows)-1)
    if name!="" {for row,i in u.rows {if author.ui_json_value(row,"name")==name {u.selected=i;break}}}
    u.change+=1
    u.read,u.failed=true,false
    property_choices(u)
    u.problem_count=author.bind_check(&u.bind_types,u.allocator,author.assets_of(a),s.app.info,u.data,u.imports,true,u.problem[:],u.id)
    for &problem in u.problem[:u.problem_count] {problem.asset=id}
}

// The size and time of the file of an asset, which change with every write.
@(private)
file_stamp :: proc(a:^host.Assets,id:base.Asset_Id) -> [2]i64 {
    if file,found:=asset.registry_find(&a.registry,id);found {return {file.size,file.time}}
    return {}
}

// Where a .ui was left: the node chosen, the scrolls and the stage.
Ui_View :: struct {
    id:base.Asset_Id,
    selected:int,
    nodes_scroll,properties_scroll:[2]f32,
    stage:Stage,
    used:u64, // view_clock when it was left; the oldest gives its place
}

// Keeps where the .ui of the document was left, in its place or the oldest.
@(private)
view_keep :: proc(u:^Ui_Inspector) {
    if u.id=={} {return}
    at:=0
    for &v,i in u.views {
        if v.id==u.id {at=i;break}
        if v.used<u.views[at].used {at=i}
    }
    u.view_clock+=1
    u.views[at]={u.id,u.selected,u.nodes_scroll,u.properties_scroll,u.stage,u.view_clock}
}

// Where the .ui of the document was left; the first time nothing is chosen
// and the stage is as it starts.
@(private)
view_take :: proc(u:^Ui_Inspector) {
    u.stage=STAGE_DEFAULT
    u.selected,u.nodes_scroll,u.properties_scroll=-1,0,0
    for &v in u.views {
        if v.id==u.id {
            u.stage=v.stage
            u.selected,u.nodes_scroll,u.properties_scroll=v.selected,v.nodes_scroll,v.properties_scroll
        }
    }
    u.scrolled=u.selected
}

inspector_flush :: proc(s:^editor.Session,u:^Ui_Inspector) {
    a:=s.app.assets
    if !u.pending || a==nil {return}
    for &d in s.asset_documents {
        if d.id==u.id && d.kind==asset.KIND_UI {
            inspector_write(s,u,a,&d)
            return
        }
    }
    u.pending=false
}

// Before the API reads or writes a .ui, what the document holds unwritten goes to its file.
api_flush :: proc(s:^editor.Session) {
    if s.editor_world==nil || s.info==nil {return}
    if u:=core.world_storage_of(core.world_ref(s.editor_world,s.info,.Editor),Ui_Inspector);u!=nil {inspector_flush(s,u)}
}

// Pre-existing problems must be repairable one gesture at a time.
@(private)
inspector_binding_error :: proc(u:^Ui_Inspector,a:author.Assets,info:^core.World_Info,data:ui.Tree_Data,imports:[]ui.Tree_Data,renames:[]Node_Rename=nil) -> string {
    if info==nil {return ""}
    found:[author.BIND_PROBLEMS]author.Bind_Problem
    count:=author.bind_check(&u.bind_types,u.allocator,a,info,data,imports,true,found[:],u.id)
    previous:=u.problem[:u.problem_count]
    // The display limit can hide the next failure until the user repairs one.
    if len(previous)==len(u.problem) {
        if before,deps,ok:=uitree.read(a.registry,a.types,u.id,roots=host.ui_bind_roots(info));ok {
            for {
                more,err:=make([]author.Bind_Problem,len(previous)*2,context.temp_allocator)
                if err!=nil {return "Could not check the previous bindings"}
                n:=author.bind_check(&u.bind_types,u.allocator,a,info,before,deps,ok,more,u.id)
                previous=more[:n]
                if n<len(more) {break}
            }
        }
    }
    for &issue in found[:count] {
        if issue.fault!=.Path && issue.fault!=.Template {continue}
        issue.asset=u.id
        known:=false
        for &old in previous {
            if old.fault!=issue.fault || old.binding!=issue.binding || old.path!=issue.path ||
               old.takes!=issue.takes || old.reason!=issue.reason {continue}
            name,sep,inner:=strings.partition(serial.text_field(old.name[:]),"/")
            for &rename in renames {
                if name==serial.text_field(rename.from[:]) {name=serial.text_field(rename.to[:])}
            }
            if sep!="" {name=fmt.tprintf("%s/%s",name,inner)}
            if name==serial.text_field(issue.name[:]) {known=true;break}
        }
        if !known {return author.bind_problem_text(a,&issue)}
    }
    return ""
}

@(private)
inspector_write :: proc(s:^editor.Session,u:^Ui_Inspector,a:^host.Assets,d:^editor.Asset_Document) -> bool {
    u.pending,u.read=false,false
    if u.stamp!=file_stamp(a,u.id) || u.cursor!=d.history.cursor {
        editor.notify(s,"The interface changed during this edit. Reloading the latest version.")
        return false
    }
    if u.gesture.moved && !gesture_store(u) {editor.notify(s,"Could not save the layout");return false}
    bytes:=author.ui_json_bytes(u.root)
    if why:=source_write(s,u.id,bytes,u.label,d,u);why!="" {editor.notify(s,why);return false}
    return true
}

@(private)
source_write :: proc(s:^editor.Session,id:base.Asset_Id,bytes:[]u8,label:string,document:^editor.Asset_Document=nil,inspector:^Ui_Inspector=nil) -> string {
    a:=s.app.assets
    file,found:=asset.registry_find(&a.registry,id)
    if !found {return "the .ui is not in the assets"}
    data,imports,why:=uitree.read_source(&a.registry,&a.types,id,string(bytes),roots=host.ui_bind_roots(s.app.info))
    if why!="" {return why}
    if ui_cook.validate(data,imports,context.temp_allocator)!=.None {
        return author.load_why(author.assets_of(a),data,imports)
    }
    if inspector!=nil {
        if why=inspector_binding_error(inspector,author.assets_of(a),s.app.info,data,imports,{inspector.rename});why!="" {return why}
    }
    path:=asset.registry_file_path(&a.registry,file.path,context.temp_allocator)
    doc:=document
    if doc==nil {
        for &open in s.asset_documents {if open.id==id && open.kind==asset.KIND_UI {doc=&open;break}}
    }
    if doc!=nil {return "" if editor.asset_document_write(s,doc,path,bytes,label) else "could not save the document"}
    return "" if editor.file_write(s,path,bytes,label) else "could not save the interface"
}
