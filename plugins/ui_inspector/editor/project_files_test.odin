package ui_inspector_editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:host/uitree"
import "mirai:cook/author"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/api"
import "mirai:editor/kit"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:ui"

// A project whose .ui only the memory of the registry holds, as an editor
// holds them until their step is written.
@(private="file")
Project :: struct {
    root:string,
    assets:host.Assets,
}

@(private="file")
project_init :: proc(t:^testing.T,p:^Project,name:string) -> bool {
    p.root=base.test_folder(t,fmt.tprintf("ui-inspector-%s",name))
    return p.root!="" && testing.expect(t,host.assets_init(&p.assets,{root=p.root,capacity=8}))
}

@(private="file")
project_destroy :: proc(p:^Project) {
    host.assets_destroy(&p.assets)
}

@(private="file")
project_doc :: proc(t:^testing.T,p:^Project,path:string,id:base.Asset_Id,text:string,loc:=#caller_location) -> (root:^author.Ui_Json,ok:bool) {
    source:=strings.concatenate({`{"version":1,"id":"`,fmt.tprintf("%016x%016x",id[0],id[1]),`",`,text[1:]},context.temp_allocator)
    root=author.ui_json_parse(source)
    if !testing.expectf(t,root!=nil,"source %s",source,loc=loc) {return}
    bytes:=author.ui_json_bytes(root)
    ok=testing.expect_value(t,asset.registry_memory_set(&p.assets.registry,path,bytes),asset.Error.None,loc=loc)
    return
}

@(private="file") CARD_ID :: base.Asset_Id{0xca,1}

// ---------------------------------------------------------------- check

@(private="file") USES_ID :: base.Asset_Id{0x05e5,1}  // uses the widget and binds one path of its own
@(private="file") ALONE_ID :: base.Asset_Id{0xa1,1}   // binds a path, no widgets
@(private="file") QUIET_ID :: base.Asset_Id{0x9e,1}   // binds nothing

@(private="file")
Problem_Key :: struct {asset:base.Asset_Id,row,node:int,binding:ui.Binding,fault:author.Bind_Fault,path:string}

// Whether two lists have the same problems, in any order.
@(private="file")
same_problems :: proc(a,b:[]author.Bind_Problem) -> bool {
    key :: proc(p:^author.Bind_Problem) -> Problem_Key {return {p.asset,p.row,p.node,p.binding,p.fault,serial.text_field(p.path[:])}}
    if len(a)!=len(b) {return false}
    taken:=make([]bool,len(b),context.temp_allocator)
    outer: for &x in a {
        for &y,i in b {
            if !taken[i] && key(&x)==key(&y) {taken[i]=true;continue outer}
        }
        return false
    }
    return true
}

@(private="file")
full_check :: proc(p:^Project) -> []author.Bind_Problem {
    types:author.Bind_Types
    defer author.bind_types_free(&types)
    problems:=make([dynamic]author.Bind_Problem,context.temp_allocator)
    author.bind_check_all(&problems,&types,context.allocator,author.assets_of(&p.assets),nil)
    return problems[:]
}

@(private="file") MARK :: -77

@(test)
the_check_of_interfaces_reads_again_only_what_changed_and_finds_what_the_full_check_finds :: proc(t:^testing.T) {
    p:Project
    if !project_init(t,&p,"check") {return}
    defer project_destroy(&p)
    for f in ([]struct{path:string,id:base.Asset_Id,text:string}{
        {"card.ui",CARD_ID,`{"nodes":[{"name":"label","kind":"Text","text":"{Game.title}"}]}`},
        {"uses.ui",USES_ID,`{"use":["card.ui"],"nodes":[{"name":"slot","kind":"card"},{"kind":"Progress","bind_value":"Game.health"}]}`},
        {"alone.ui",ALONE_ID,`{"nodes":[{"kind":"Text","text":"{Game.time}"}]}`},
        {"quiet.ui",QUIET_ID,`{"nodes":[{"kind":"Spacer"}]}`},
    }) {if _,ok:=project_doc(t,&p,f.path,f.id,f.text);!ok {return}}

    u:=new(Ui_Inspector,context.temp_allocator)
    defer {delete(u.problems);delete(u.checked);delete(u.checked_uses);author.bind_types_free(&u.bind_types)}
    testing.expect(t,bind_check_changed(u,context.allocator,&p.assets,nil,true))
    testing.expect(t,same_problems(u.problems[:],full_check(&p)),"The first check finds what the full one finds")
    testing.expect_value(t,bind_files(u.problems[:]),3)
    testing.expect_value(t,len(u.checked),4)

    // Nothing changed: nothing is read.
    loads:=p.assets.stats.loads
    testing.expect(t,!bind_check_changed(u,context.allocator,&p.assets,nil,false))
    testing.expect_value(t,p.assets.stats.loads,loads)

    // The widget changes: it and what uses it are checked again, the rest keeps what it found.
    for &problem in u.problems {problem.node=MARK}
    if _,ok:=project_doc(t,&p,"card.ui",CARD_ID,`{"nodes":[{"name":"label","kind":"Text","text":"{Game.name}"}]}`);!ok {return}
    testing.expect(t,bind_check_changed(u,context.allocator,&p.assets,nil,false))
    for &problem in u.problems {
        testing.expectf(t,(problem.node==MARK)==(problem.asset==ALONE_ID),"%v checked again: %v",problem.asset,problem.node!=MARK)
        if problem.asset==CARD_ID {testing.expect_value(t,problem.fault,author.Bind_Fault.Template)}
    }
    for &problem in u.problems {
        if problem.node!=MARK {continue}
        // What was not checked again holds what the first check found.
        for &first in full_check(&p) {if first.asset==problem.asset {problem.node=first.node}}
    }
    testing.expect(t,same_problems(u.problems[:],full_check(&p)),"After a change it finds what the full check finds")

    // A .ui that goes is checked no more; another build checks every one again.
    testing.expect_value(t,asset.registry_memory_remove(&p.assets.registry,"alone.ui"),asset.Error.None)
    testing.expect(t,bind_check_changed(u,context.allocator,&p.assets,nil,false))
    testing.expect_value(t,len(u.checked),3)
    testing.expect_value(t,bind_files(u.problems[:]),2)
    testing.expect(t,same_problems(u.problems[:],full_check(&p)))
    for &problem in u.problems {problem.node=MARK}
    testing.expect(t,bind_check_changed(u,context.allocator,&p.assets,nil,true))
    for &problem in u.problems {testing.expect(t,problem.node!=MARK,"Another build checks every .ui again")}
}

// ---------------------------------------------------------------- the paths a write binds

@(private) Game_Slot :: struct {label:[16]u8,count:i32}
@(private) Game_Status :: struct {health:f32,hits:i32,message:[32]u8,slots:[3]Game_Slot}
@(private) Game_Hotbar :: struct {slots:[3]Game_Slot,chosen:i32}
@(private) Game_Enemy :: struct {label:[16]u8,health:f32}
@(private)
@(test_world)
Game_World :: struct {
    using world:Test_World,
    status:core.Table(Game_Status) `mirai:"game,name=Status"`,
    enemies:core.Table(Game_Enemy) `mirai:"game,name=Enemy"`,
    hotbar:Game_Hotbar `mirai:"game,name=Hotbar"`,
}

@(private="file") STAT_ID :: base.Asset_Id{0x57a7,1}
@(private="file") HUD_ID :: base.Asset_Id{0x4d,1}
@(private="file") STALE_ID :: base.Asset_Id{0x57a1e,1}

// A widget whose paths only its uses know: with @, inside a List of one and in the braces of a text.
@(private="file") PATHS_STAT :: `{"params":{"label":"name.text","amount":"amount.bind_value","of":"data"},"nodes":[{"name":"stat","kind":"Box","children":[{"name":"name","kind":"Text"},{"name":"amount","kind":"Number"},{"name":"now","kind":"Text","text":"{@hits} now"},{"name":"bar","kind":"Progress","bind_value":"@health"},{"name":"rows","kind":"List","bind_items":"@slots","children":[{"name":"row","kind":"Text","text":"{label}"}]}]}]}`
@(private="file") PATHS_HUD :: `{"use":["hud/stat.ui"],"nodes":[{"name":"root","kind":"Box","children":[` +
    `{"name":"health","kind":"Progress","bind_value":"Status.health"},` +
    `{"name":"second","kind":"Text","text":"{Hotbar.slots.1.count}"},` +
    `{"name":"count","kind":"Text","text":"{Status.hits} hits"},` +
    `{"name":"slots","kind":"List","bind_items":"Hotbar.slots","children":[{"name":"slot","kind":"Text","text":"{label}"}]},` +
    `{"name":"enemies","kind":"List","bind_items":"Enemy","children":[{"name":"enemy","kind":"Progress","bind_value":"health"}]},` +
    `{"name":"hits","kind":"stat","label":"Hits","amount":"Status.hits","of":"Status"}]}]}`
// Written before the game lost a field: one path of it resolves no more.
@(private="file") PATHS_STALE :: `{"styles":{"plain":{"size":12}},"nodes":[{"name":"root","kind":"Box","children":[{"name":"old","kind":"Progress","bind_value":"Status.fuel"},{"name":"fresh","kind":"Text","style":"plain"}]}]}`

@(private="file")
paths_hud :: proc(node:string) -> string {
    return strings.concatenate({`{"use":["hud/stat.ui"],"nodes":[{"name":"root","kind":"Box","children":[`,node,`]}]}`},context.temp_allocator)
}

@(test)
ui_inspect_returns_a_compact_summary_of_the_file_or_subtree :: proc(t:^testing.T) {
    p:Project
    if !project_init(t,&p,"summary") {return}
    defer project_destroy(&p)
    source :: `{"use":["hud/stat.ui"],"state":{"on":true},"params":{"title":"label.text"},
        "tokens":{"ink":"#123456"},"styles":{"plain":{"color":"ink"}},
        "animations":{"fade":{"opacity":[0,1]}},"nodes":[
        {"kind":"Box","name":"root","slot":true,"float":{"to":"Safe"},"children":[
          {"kind":"Text","name":"label","key":"hud.title","style":"plain","width":40},
          {"kind":"stat","label":"HP","amount":"Status.health","bind_visible":"$on","gap":2},
          {"kind":"Button","text":"Use","set":{"$on":false},"action":"use","flags":["Focus_First"],
           "events":{"clicked":"fade"},"look":{"fill":"ink"}}]},
        {"kind":"Draw","draw":"meter","height":20}]}`
    if _,made:=project_doc(t,&p,"hud/summary.ui",HUD_ID,source);!made {return}
    if !testing.expect_value(t,asset.registry_memory_write(&p.assets.registry,"hud/summary.ui"),asset.Error.None) {return}
    app:=host.App{allocator=context.allocator,assets=&p.assets}
    session:=editor.Session{app=&app,assets_root=p.root,headless=true}
    prefix :: `{"filtered":true,"use":["hud/stat.ui"],"params":{"title":"label.text"},"state":{"on":true},"nodes":[`
    label :: `{"kind":"Text","name":"label","key":"hud.title","style":"plain"}`
    tree :: `{"kind":"Box","name":"root","slot":true,"children":[`+label+
        `,{"kind":"stat","label":"HP","amount":"Status.health","bind_visible":"$on"},`+
        `{"kind":"Button","text":"Use","set":{"$on":false},"action":"use","flags":["Focus_First"],"events":{"clicked":"fade"}}]}`
    for c in ([]struct{node,nodes:string}{{"",tree+`,{"kind":"Draw","draw":"meter"}`},{"root",tree},{"#1",label}}) {
        params:=Ui_Inspect_Params{asset="hud/summary.ui",node=c.node,summary=true}
        result:Tree_Inspect
        method:=api.Method{params_id=Ui_Inspect_Params,result_id=Tree_Inspect}
        call:=api.Call{method=&method,params=&params,result=&result,allocator=context.temp_allocator}
        api_tree_inspect(&session,&call)
        if !testing.expect(t,!call.failed,call.error.message) {return}
        testing.expect_value(t,string(result.document),strings.concatenate({prefix,c.nodes,"]}"},context.temp_allocator))
    }
}

@(test)
a_write_refuses_the_paths_the_game_lacks_and_changes_nothing :: proc(t:^testing.T) {
    p:Project
    if !project_init(t,&p,"paths") {return}
    defer project_destroy(&p)
    info,described:=test_info(t,Game_World)
    if !described {return}
    defer test_info_destroy(&info)
    app:=host.App{allocator=context.allocator,assets=&p.assets,info=&info}
    s:=editor.Session{app=&app,assets_root=p.root,headless=true}
    write :: proc(s:^editor.Session,file,node,document:string) -> (message:string,ok:bool) {
        params:=Ui_Write_Params{asset=file,node=node,document=serial.Json(document)}
        answer:Tree_Write_Answer
        method:=api.Method{params_id=Ui_Write_Params,result_id=Tree_Write_Answer}
        call:=api.Call{method=&method,params=&params,result=&answer,allocator=context.temp_allocator}
        api_tree_write(s,&call)
        return call.error.message,!call.failed && answer.ok
    }
    // What the files hold before, on disk.
    files:=[?]struct{path:string,id:base.Asset_Id,document:string}{{"hud/stat.ui",STAT_ID,PATHS_STAT},{"hud/hud.ui",HUD_ID,PATHS_HUD},{"hud/stale.ui",STALE_ID,PATHS_STALE}}
    for f in files {
        if _,made:=project_doc(t,&p,f.path,f.id,f.document);!made {return}
        if !testing.expect_value(t,asset.registry_memory_write(&p.assets.registry,f.path),asset.Error.None) {return}
    }
    host.assets_scan(&p.assets)
    saved :: proc(p:^Project,path:string) -> string {
        bytes,_:=os.read_entire_file(fmt.tprintf("%s/%s",p.root,path),context.temp_allocator)
        return string(bytes)
    }
    hud_before:=saved(&p,"hud/hud.ui")
    if !testing.expect(t,hud_before!="") {return}

    refused:=[?]struct{asset,node,document:string,says:[]string}{
        {"hud/hud.ui","",paths_hud(`{"name":"input","kind":"Field","bind_value":"Status.hits"}`),
            {"'input'","bind_value 'Status.hits'","writable text buffer"}},
        {"hud/hud.ui","",paths_hud(`{"name":"volume","kind":"Slider","bind_value":"Status.message"}`),
            {"'volume'","bind_value 'Status.message'","integer or float"}},
        {"hud/hud.ui","",paths_hud(`{"name":"health","kind":"Progress","bind_value":"Statuz.health"}`),
            {"nodes[0].children[0] 'health'","bind_value 'Statuz.health'","no component or storage 'Statuz'","Status","Nothing changed","ui.paths"}},
        {"hud/hud.ui","",paths_hud(`{"name":"health","kind":"Progress","bind_value":"Status.helth"}`),
            {"nodes[0].children[0] 'health'","bind_value 'Status.helth'","no field 'helth'","health, hits, message"}},
        {"hud/hud.ui","",paths_hud(`{"name":"health","kind":"Progress","bind_value":"Status.message"}`),
            {"'health'","bind_value 'Status.message'","takes a number"}},
        {"hud/hud.ui","",paths_hud(`{"name":"second","kind":"Text","text":"{Hotbar.slots.3.count}"}`),
            {"'second'","{Hotbar.slots.3.count}","3 elements"}},
        {"hud/hud.ui","",paths_hud(`{"name":"slots","kind":"List","bind_items":"Hotbar.slots","children":[{"name":"slot","kind":"Text","text":"{nmae}"}]}`),
            {"nodes[0].children[0].children[0] 'slot'","{nmae}","no field 'nmae'","label, count"}},
        {"hud/hud.ui","",paths_hud(`{"name":"enemies","kind":"List","bind_items":"Enemy","children":[{"name":"enemy","kind":"Progress","bind_value":"helth"}]}`),
            {"'enemy'","bind_value 'helth'","no field 'helth'","label, health"}},
        {"hud/hud.ui","",paths_hud(`{"name":"count","kind":"Text","text":"{Status.hitz} of {most}"}`),
            {"'count'","{Status.hitz}","no field 'hitz'","{most}"}},
        {"hud/hud.ui","",paths_hud(`{"name":"hits","kind":"stat","label":"Hits","amount":"Status.hitz"}`),
            {"nodes[0].children[0] 'hits'","amount gives","'amount'","'Status.hitz'","no field 'hitz'"}},
        {"hud/hud.ui","",paths_hud(`{"name":"hits","kind":"stat","of":"Statuz"}`),
            {"'hits'","of gives","'Statuz.","no component or storage 'Statuz'"}},
        {"hud/hud.ui","health",`{"nodes":[{"name":"health","kind":"Progress","bind_value":"Status.helth"}]}`,
            {"nodes[0] 'health'","bind_value 'Status.helth'"}},
        {"hud/new.ui","",paths_hud(`{"name":"health","kind":"Progress","bind_value":"Status.helth"}`),
            {"'health'","bind_value 'Status.helth'"}},
        // A document that reads and a tree that does not load: a use holds a node and its widget has no slot.
        {"hud/held.ui","",paths_hud(`{"name":"hits","kind":"stat","children":[{"name":"inside","kind":"Text"}]}`),
            {"would not load","Nothing changed"}},
        {"hud/hud.ui","",paths_hud(`{"name":"slots","kind":"List","bind_items":"Hotbar.slots","children":[{"name":"slot","kind":"Text","text":"{label}"},{"name":"count","kind":"Text","text":"{count}"}]}`),
            {"nodes[0].children[0].children[","a List holds one node","put a Box there"}},
    }
    for c in refused {
        message,written:=write(&s,c.asset,c.node,c.document)
        if !testing.expectf(t,!written,"%s was written",c.document) {continue}
        for part in c.says {testing.expectf(t,strings.contains(message,part),"%s\nlacks: %s\nsays:  %s",c.document,part,message)}
        _,held:=asset.registry_memory_find(&p.assets.registry,c.asset)
        testing.expectf(t,!held,"the registry holds %s after a refused write",c.asset)
    }
    testing.expect(t,saved(&p,"hud/hud.ui")==hud_before,"the file is as it was")
    host.assets_scan(&p.assets)
    for path in ([]string{"hud/new.ui","hud/held.ui"}) {
        _,made:=asset.registry_find_path(&p.assets.registry,path)
        testing.expectf(t,!made && !os.exists(fmt.tprintf("%s/%s",p.root,path)),"%s was made by a refused write",path)
    }

    // What the game has, what only a use knows, and what the document does not declare.
    taken:=[?]struct{asset,node,document:string}{
        {"hud/hud.ui","",PATHS_HUD},
        {"hud/stat.ui","",PATHS_STAT},
        {"hud/stale.ui","fresh",`{"nodes":[{"name":"fresh","kind":"Text","text":"{Status.message}"}]}`},
        {"hud/stale.ui","",`{"styles":{"plain":{"size":14}}}`},
        // The node a List holds becomes another, which may hold the one it held.
        {"hud/hud.ui","slots",`{"nodes":[{"name":"slots","kind":"List","bind_items":"Hotbar.slots","children":[{"name":"cell","kind":"Box","children":[{"name":"slot","kind":"Text","text":"{label}"}]}]}]}`},
        {"hud/hud.ui","enemies",`{"nodes":[{"name":"enemies","kind":"List","bind_items":"Enemy","children":[{"name":"foe","kind":"Text","text":"{label}"}]}]}`},
    }
    for c in taken {
        message,written:=write(&s,c.asset,c.node,c.document)
        testing.expectf(t,written,"%s %s: %s",c.asset,c.node,message)
    }
    hud:=author.ui_json_rows(author.ui_json_read(author.assets_of(&p.assets),HUD_ID))
    holds :: proc(rows:[]^author.Ui_Json,holder,held:string) -> bool {
        node:=author.ui_json_find(rows,held)
        return node!=nil && node.parent.parent==author.ui_json_find(rows,holder)
    }
    testing.expect(t,holds(hud,"slots","cell") && holds(hud,"cell","slot") && holds(hud,"enemies","foe"))
    testing.expect(t,author.ui_json_find(hud,"enemy")==nil && len(author.ui_json_items(author.ui_json_find(hud,"enemies"),"children"))==1)
    _,held:=asset.registry_memory_find(&p.assets.registry,"hud/stale.ui")
    testing.expect(t,held,"the registry holds a write the game takes until its step is written")
    // Written whole, the file answers for every path it holds.
    stale_data,_,ok:=uitree.read(&p.assets.registry,&p.assets.types,STALE_ID)
    if !testing.expect(t,ok) {return}
    inspector:=Ui_Inspector{allocator=context.allocator,id=STALE_ID}
    defer author.bind_types_free(&inspector.bind_types)
    assets:=author.assets_of(&p.assets)
    why:=inspector_binding_error(&inspector,assets,&info,stale_data,nil)
    testing.expect(t,strings.contains(why,"Status.fuel"),why)
    inspector.problem_count=author.bind_check(&inspector.bind_types,inspector.allocator,assets,&info,stale_data,nil,true,inspector.problem[:])
    for &issue in inspector.problem[:inspector.problem_count] {issue.asset=STALE_ID}
    testing.expect_value(t,inspector_binding_error(&inspector,assets,&info,stale_data,nil),"")
    inspector.problem[0].row+=1
    inspector.problem[0].node+=1
    testing.expect_value(t,inspector_binding_error(&inspector,assets,&info,stale_data,nil),"")
    rename:Node_Rename
    ui.tree_text_set(rename.from[:],"prior")
    ui.tree_text_set(rename.to[:],"old")
    ui.tree_text_set(inspector.problem[0].name[:],"prior")
    testing.expect(t,inspector_binding_error(&inspector,assets,&info,stale_data,nil)!="")
    testing.expect_value(t,inspector_binding_error(&inspector,assets,&info,stale_data,nil,{rename}),"")
    message,written:=write(&s,"hud/stale.ui","",PATHS_STALE)
    testing.expectf(t,!written && strings.contains(message,"'old'") && strings.contains(message,"no field 'fuel'"),"%s",message)
}

@(test)
stage_picks_edits_and_saves_a_drag_as_one_undo_step :: proc(t:^testing.T) {
    p:Project
    if !project_init(t,&p,"stage") {return}
    defer project_destroy(&p)
    app:=host.App{assets=&p.assets,allocator=context.allocator}
    defer host.app_texts_destroy(&app)
    ctx:=new(ui.Context,context.temp_allocator)
    if !testing.expect(t,ui.context_init(ctx,{max_elements=512,max_widgets=256,max_vertices=16384})) {return}
    defer ui.context_destroy(ctx)
    gui:=editor.Editor_Ui{ctx=ctx}
    s:=editor.Session{app=&app,assets_root=p.root,headless=true,gui=&gui}
    d:=editor.Asset_Document{id=HUD_ID,kind=asset.KIND_UI}
    defer editor.asset_history_free(&d.history)
    u:=new(Ui_Inspector,context.temp_allocator)
    u.allocator=context.allocator
    defer ui_inspector_free(u)
    source :: `{"nodes":[{"name":"root","kind":"Box","float":{"to":"Safe"},"width":300,"height":120,"children":[{"name":"label","kind":"Text","text":"Original","width":100,"height":32}]}]}`
    if _,ok:=project_doc(t,&p,"hud.ui",HUD_ID,source);!ok {return}
    inspector_sync(&s,u,&p.assets,HUD_ID,0)
    if !testing.expect(t,u.read && len(u.rows)==2) {return}
    preview_update(u,&app,u.allocator)
    if !testing.expect(t,u.preview.valid) {return}
    input:=ui.Input{size={640,480},scale=1}
    ui.frame_begin(ctx,input)
    ui.tree_build(ctx,&u.preview.tree,&u.preview.instance,{passive=true,track=true})
    ui.frame_end(ctx)
    ui.frame_begin(ctx,input)
    rect,found:=ui.widget_rect(ctx,ui.tree_node_element(ctx,&u.preview.tree,&u.preview.instance,1))
    testing.expect(t,found)
    u.preview.scale=1
    stage_pick(&s,u,{rect.x+1,rect.y+1},true)
    if !testing.expect(t,u.selected==1 && u.editing.open) {return}
    testing.expect_value(t,string(u.editing.buffer[:u.editing.length]),"Original")
    inline_field(&s,u,rect,1)
    ui.frame_end(ctx)
    input.text_count=copy(input.text[:],"New text")
    ui.frame_begin(ctx,input)
    inline_field(&s,u,rect,1)
    ui.frame_end(ctx)
    input.text_count=0
    input.keys_pressed={.Enter}
    ui.frame_begin(ctx,input)
    inline_field(&s,u,rect,1)
    ui.frame_end(ctx)
    if !testing.expect(t,!u.editing.open && u.pending && inspector_write(&s,u,&p.assets,&d)) {return}
    inspector_sync(&s,u,&p.assets,HUD_ID,d.history.cursor)
    testing.expect_value(t,author.ui_json_value(u.rows[1],"text"),"New text")
    u.selected=0
    ctx.pointer={}
    gesture_begin(ctx,u,.Move,{0,0,300,120},false)
    ctx.input.down,ctx.input.modifiers={.Left},{.Shift}
    for i in 1..=3 {
        ctx.pointer={f32(10*i),5}
        gesture_update(&s,u,0)
        testing.expect_value(t,d.history.cursor,1)
    }
    ctx.input.down={}
    gesture_update(&s,u,0)
    testing.expect(t,u.pending && u.gesture.handle==.None)
    testing.expect(t,inspector_write(&s,u,&p.assets,&d))
    testing.expect_value(t,d.history.cursor,2)
    inspector_sync(&s,u,&p.assets,HUD_ID,2)
    testing.expect_value(t,u.data.nodes[0].float.offset,[2]f32{30,5})
    testing.expect(t,editor.asset_history_undo(&d.history))
    inspector_sync(&s,u,&p.assets,HUD_ID,1)
    testing.expect_value(t,u.data.nodes[0].float.offset,[2]f32{})
    testing.expect_value(t,author.ui_json_value(u.rows[1],"text"),"New text")
    testing.expect(t,editor.asset_history_redo(&d.history))
    inspector_sync(&s,u,&p.assets,HUD_ID,2)
    testing.expect_value(t,u.data.nodes[0].float.offset,[2]f32{30,5})
    testing.expect(t,author.ui_json_set(u.rows[0],"direction",`"Wrong"`))
    changed(u,"Layout")
    testing.expect(t,!inspector_write(&s,u,&p.assets,&d) && s.toast_length>0)
    testing.expect_value(t,d.history.cursor,2)
    inspector_sync(&s,u,&p.assets,HUD_ID,2)
    testing.expect(t,u.read && author.ui_json_get(u.rows[0],"direction")==nil)
}

@(test)
hierarchy_adds_widgets_and_keeps_parameter_targets_on_rename :: proc(t:^testing.T) {
    p:Project
    if !project_init(t,&p,"widgets") {return}
    defer project_destroy(&p)
    app:=host.App{assets=&p.assets,allocator=context.allocator}
    s:=editor.Session{app=&app,assets_root=p.root,headless=true}
    d:=editor.Asset_Document{id=HUD_ID,kind=asset.KIND_UI}
    defer editor.asset_history_free(&d.history)
    u:=new(Ui_Inspector,context.temp_allocator)
    u.allocator=context.allocator
    defer ui_inspector_free(u)
    if _,ok:=project_doc(t,&p,"card.ui",CARD_ID,`{"params":{"caption":"label.text"},"nodes":[{"name":"label","kind":"Text"}]}`);!ok {return}
    testing.expect_value(t,asset.registry_memory_set(&p.assets.registry,"hud.ui",ui_create(&s,asset.KIND_UI,HUD_ID)),asset.Error.None)
    inspector_sync(&s,u,&p.assets,HUD_ID,0)
    if !testing.expect(t,u.read && node_add(u,"Text","") && inspector_write(&s,u,&p.assets,&d)) {return}
    inspector_sync(&s,u,&p.assets,HUD_ID,d.history.cursor)
    testing.expect(t,node_add(u,"Text","") && inspector_write(&s,u,&p.assets,&d))
    inspector_sync(&s,u,&p.assets,HUD_ID,d.history.cursor)
    if !testing.expect(t,len(u.rows)==3 && u.selected==2) {return}
    testing.expect_value(t,author.ui_json_value(u.rows[2],"name"),"Text2")
    testing.expect(t,!author.ui_json_rename(u.root,u.rows[2],"Text"))
    testing.expect(t,author.ui_json_rename(u.root,u.rows[2],"title"))
    testing.expect(t,node_reorder(u,-1) && inspector_write(&s,u,&p.assets,&d))
    inspector_sync(&s,u,&p.assets,HUD_ID,d.history.cursor)
    testing.expect_value(t,author.ui_json_value(u.rows[1],"name"),"title")
    testing.expect(t,author.ui_json_delete(u.root,u.rows[1]) && inspector_write(&s,u,&p.assets,&d))
    inspector_sync(&s,u,&p.assets,HUD_ID,d.history.cursor)
    if !testing.expect(t,node_add(u,"card","card.ui")) {return}
    widget:=author.ui_json_find(author.ui_json_rows(u.root),"card")
    testing.expect(t,author.ui_json_set(widget,"caption",`"Hello"`))
    if !testing.expectf(t,inspector_write(&s,u,&p.assets,&d),"%s",string(s.toast[:s.toast_length])) {return}
    inspector_sync(&s,u,&p.assets,HUD_ID,d.history.cursor)
    testing.expect(t,len(u.imports)==1 && len(u.imports[0].params)==1)
    testing.expect_value(t,author.ui_json_value(u.rows[2],"caption"),"Hello")
}

@(test)
binding_choices_follow_the_node_and_reject_invalid_edits :: proc(t:^testing.T) {
    p:Project
    if !project_init(t,&p,"choices") {return}
    defer project_destroy(&p)
    info,described:=test_info(t,Game_World)
    if !described {return}
    defer test_info_destroy(&info)
    app:=host.App{allocator=context.allocator,assets=&p.assets,info=&info}
    s:=editor.Session{app=&app,assets_root=p.root,headless=true}
    d:=editor.Asset_Document{id=HUD_ID,kind=asset.KIND_UI}
    defer editor.asset_history_free(&d.history)
    u:=new(Ui_Inspector,context.temp_allocator)
    u.allocator=context.allocator
    defer ui_inspector_free(u)
    if _,ok:=project_doc(t,&p,"hud.ui",HUD_ID,`{"nodes":[{"kind":"Progress","bind_value":"Status.health"}]}`);!ok {return}
    inspector_sync(&s,u,&p.assets,HUD_ID,0)
    if !testing.expect(t,u.read && u.problem_count==0) {return}
    path_choices(&s,u,"Value","")
    source:string
    for c in u.choices {if c.path=="Status" && c.more {source=c.path}}
    if !testing.expect_value(t,source,"Status") {return}
    path_choices(&s,u,"Value",source)
    offered:=false
    for c in u.choices {
        if c.path=="Status.health" {offered=c.fits}
        if c.path=="Status.message" {testing.expect(t,!c.fits)}
    }
    testing.expect(t,offered)
    testing.expect(t,author.ui_json_set(u.rows[0],"bind_value",`"Status.missing"`))
    changed(u,"Binding")
    testing.expect(t,!inspector_write(&s,u,&p.assets,&d))
    testing.expect(t,strings.contains(string(s.toast[:s.toast_length]),"Status.missing"))
    testing.expect_value(t,d.history.cursor,0)
    inspector_sync(&s,u,&p.assets,HUD_ID,0)
    testing.expect_value(t,author.ui_json_value(u.rows[0],"bind_value"),"Status.health")
    if _,ok:=project_doc(t,&p,"hud.ui",HUD_ID,`{"nodes":[{"kind":"Text","name":"reloaded","text":"Edited elsewhere"}]}`);!ok {return}
    inspector_sync(&s,u,&p.assets,HUD_ID,0)
    testing.expect_value(t,author.ui_json_value(u.rows[0],"name"),"reloaded")
}

@(test)
property_swatch_previews_a_token_override_and_commits_one_undo_step :: proc(t:^testing.T) {
    p:Project
    if !project_init(t,&p,"swatch") {return}
    defer project_destroy(&p)
    app:=host.App{assets=&p.assets,allocator=context.allocator}
    defer host.app_texts_destroy(&app)
    ctx:=new(ui.Context,context.temp_allocator)
    if !testing.expect(t,ui.context_init(ctx,{max_vertices=65536})) {return}
    defer ui.context_destroy(ctx)
    if !testing.expect(t,kit.theme_set(ctx)) {return}
    gui:=editor.Editor_Ui{ctx=ctx}
    s:=editor.Session{app=&app,assets_root=p.root,headless=true,gui=&gui}
    d:=editor.Asset_Document{id=HUD_ID,kind=asset.KIND_UI}
    defer editor.asset_history_free(&d.history)
    u:=new(Ui_Inspector,context.temp_allocator)
    u.allocator=context.allocator
    defer ui_inspector_free(u)
    source :: `{"tokens":{"accent":"#ff000080"},"styles":{"card":{"fill":"accent"}},
        "nodes":[{"name":"one","kind":"Box","style":"card"},
                 {"name":"two","kind":"Box","style":"card"}]}`
    if _,ok:=project_doc(t,&p,"hud.ui",HUD_ID,source);!ok {return}
    build :: proc(s:^editor.Session,u:^Ui_Inspector,d:^editor.Asset_Document,input:ui.Input) {
        ctx,a:=s.gui.ctx,s.app.assets
        inspector_sync(s,u,a,d.id,d.history.cursor)
        preview_update(u,s.app,u.allocator)
        ui.frame_begin(ctx,input)
        if ui.box(ctx,{direction=.Column,width=ui.fixed(440),height=ui.FIT}) {
            pane:=Pane{s=s,u=u,ctx=ctx,node=u.rows[0]}
            styles(&pane)
        }
        inspector_commit(s,u,a,d)
        ui.frame_end(ctx)
    }
    input:=ui.Input{size={640,540},scale=1}
    build(&s,u,&d,input)
    for key in ([3]string{"color","stroke","fill"}) {
        rect,found:=ui.widget_rect(ctx,ui.id_derive(ctx,ui.id(ctx,key),"swatch"))
        if !testing.expect(t,found && rect.w>0) {return}
        input.pointer=ui.rect_center(rect)
    }
    input.pressed,input.released={.Left},{.Left}
    build(&s,u,&d,input)
    if !testing.expect(t,u.color_popup!=0 && u.picker.hsv=={0,1,1}) {return}
    picker:=ui.id_derive(ctx,u.color_popup,"channels")
    sv,found:=ui.widget_rect(ctx,ui.id_derive(ctx,picker,"sv"))
    if !testing.expect(t,found) {return}
    input.pointer=ui.rect_center(sv)
    input.released,input.down={},{.Left}
    build(&s,u,&d,input)
    input.pressed={}
    input.pointer.x=sv.x
    build(&s,u,&d,input)
    input.down,input.released={},{.Left}
    build(&s,u,&d,input)
    testing.expect_value(t,d.history.cursor,0)
    testing.expect_value(t,author.ui_json_value(author.ui_json_get(u.rows[0],"look"),"fill"),"#80808080")
    tree:=&u.preview.tree
    if !testing.expect(t,u.preview.valid && u.pending) {return}
    testing.expect_value(t,tree.styles[tree.nodes[0].style].fill,ui.Color{128,128,128,128})
    testing.expect_value(t,tree.styles[tree.nodes[1].style].fill,ui.Color{255,0,0,128})
    input.released,input.keys_pressed={},{.Escape}
    build(&s,u,&d,input)
    testing.expect_value(t,d.history.cursor,1)
    testing.expect(t,editor.asset_history_undo(&d.history))
    inspector_sync(&s,u,&p.assets,HUD_ID,0)
    testing.expect_value(t,author.ui_json_value(u.rows[0],"style"),"card")
    testing.expect(t,author.ui_json_get(u.rows[0],"look")==nil)
    testing.expect_value(t,ctx.stats.layout_errors,u32(0))
}
