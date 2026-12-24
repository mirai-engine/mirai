package editor

import "core:fmt"
import "core:mem"
import "core:os"
import "mirai:asset"
import "mirai:cook/author"
import "mirai:cook/workspace"
import "mirai:core"
import "mirai:editor/api"
import "mirai:editor/history"
import "mirai:engine/gui"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:ui"

@(private)
author_register :: proc(s:^Session,st:^Api_State) {
    api_register(s,st,{name="author.revision",flags={.Read_Only},
        summary="Returns the workspace and revision to pass to author.apply.",
        result=type_info_of(api.Author_Revision),run=api_author_revision})
    api_register(s,st,{name="author.read",flags={.Read_Only},
        summary="Reads a scene or prefab and its workspace revision together.",
        params=type_info_of(api.Author_Read),result=type_info_of(api.Author_Read_Result),run=api_author_read})
    api_register(s,st,{name="author.apply",flags={.Destructive},
        summary="Applies CLI documents in one undo step or previews a scene patch at the expected revision.",
        params=type_info_of(api.Author_Apply),result=type_info_of(author.Apply_Result),run=api_author_apply})
}

// Include the document and the lifetime of the editor. A tab switch, undo,
// reload or external asset change between the two calls invalidates the edit.
@(private)
author_revision :: proc(s:^Session) -> string {
    return fmt.tprintf("%d-%d-%d-%d-%d-%d-%016x",os.get_pid(),s.ready_ns,s.library_generation,s.edits.epoch,
        s.edits.turns,s.app.assets.registry.revision,base.name_hash(document_file(s.document)))
}

@(private)
author_busy :: proc(s:^Session,before_sync:=false) -> string {
    if s.live!=nil || !collab_can_configure(s) {return "Leave Live before editing the workspace"}
    if playing(s) {return "Stop Play before editing files"}
    if s.edits==nil || files_registry(s)==nil || s.document==nil {return "No writable project"}
    if s.edits.open || s.edits.commit || s.edits.preview {return "Finish the open gesture first"}
    for &d in s.asset_documents {if d.history.open {return "Finish the open asset gesture first"}}
    if kai_job_holds_project(s) {return "Wait for Kai to finish changing the workspace"}
    if !before_sync && document_file_conflict(s) {return document_error_text(.External_Change)}
    return import_busy(s)
}

@(private)
api_author_revision :: proc(s:^Session,call:^api.Call) {
    if why:=author_busy(s);why!="" {api.call_fail(call,api.NOT_NOW,why);return}
    api.call_result(call,api.Author_Revision)^={s.project_root,os.get_pid(),author_revision(s)}
}

@(private)
api_author_read :: proc(s:^Session,call:^api.Call) {
    if why:=author_busy(s);why!="" {api.call_fail(call,api.NOT_NOW,why);return}
    params:=api.call_params(call,api.Author_Read)
    path:=author.asset_path(params.asset)
    if !live_stage_path_valid(path) {api.call_fail(call,api.INVALID_PARAMS,"Expected a project asset path or id");return}
    p:=author.Project{info=s.info,assets=author.assets_of(s.app.assets)}
    named,exists,why:=author.scene_path(&p,path)
    if why!="" {api.call_fail(call,api.INVALID_PARAMS,why);return}
    file:=asset.registry_file_path(p.assets.registry,named,context.temp_allocator)
    out:serial.Writer
    serial.writer_init(&out,0,call.allocator)
    revision:=author_revision(s)
    filter:=author.Scene_Read_Filter{
        root=params.root,
        entity=params.entity,
        name=params.name,
        component=params.component,
        summary=params.summary,
    }
    if project.path_same(file,document_file(s.document)) {
        a:=Api_Write{s=s,call=call,w=edited_world(s)}
        target,ready:=api_write_target(&a)
        if !ready {return}
        if problem:=author.scene_document_write(&target,&out,s.document.prefab,revision,filter);problem!="" {
            api.call_fail(call,api.INVALID_PARAMS,problem)
            return
        }
    } else {
        if exists && document_holds_file(s,file) {api.call_fail(call,api.NOT_NOW,"Activate that document first");return}
        if problem:=author.scene_read(&p,named,&out,revision,filter);problem!="" {
            api.call_fail(call,api.INVALID_PARAMS,problem)
            return
        }
    }
    if out.overflow!=0 {api.call_fail(call,api.SERVER_ERROR,"The scene exceeds the reply limit");return}
    api.call_result(call,api.Author_Read_Result)^={
        owner={s.project_root,os.get_pid(),revision},document=serial.Json(string(serial.writer_bytes(&out))),
    }
}

@(private)
api_author_apply :: proc(s:^Session,call:^api.Call) {
    request:=api.call_params(call,api.Author_Apply)
    if why:=author_busy(s);why!="" {api.call_fail(call,api.NOT_NOW,why);return}
    if request.expected!=author_revision(s) {
        api.call_fail(call,api.NOT_NOW,"The workspace changed. Read it again before applying the edit")
        return
    }
    if !workspace.author_writes(request.kind,request.verb) || len(request.edits)==0 {
        api.call_fail(call,api.INVALID_PARAMS,"Expected a supported mutation and at least one edit")
        return
    }
    manifest,error:=project.manifest_read(project.path(s.project_root,project.PROJECT_FILE,allocator=context.temp_allocator))
    if error.code!=.None {api.call_fail(call,api.SERVER_ERROR,"Cannot read the project manifest");return}
    p:=author.Project{root=s.project_root,name=base.text_get(manifest.name[:]),assets_root=s.assets_root,
        info=s.info,assets=author.assets_of(s.app.assets),user=s,put=author_put}
    defer author.scratch_world_free(&p.scratch)
    defer author.scene_levels_destroy(&p.levels)
    if request.dry_run {
        if request.kind!="scene" || request.verb!="patch" {
            api.call_fail(call,api.INVALID_PARAMS,"dry_run requires scene patch")
            return
        }
        if why:=author_preview(s,call,&p,request);why!="" {api.call_fail(call,api.INVALID_PARAMS,why)}
        return
    }
    settings:=gui.UI_SETTINGS_DEFAULT
    if value:=cast(^gui.UI_Settings)setting_value(s,gui.UI_Settings);value!=nil {settings=value^}
    p.source=serial.text_field(settings.source[:])
    if !api_edit_begin(s,call,fmt.tprintf("%s %s",request.kind,request.verb)) {return}
    for edit,i in request.edits {
        if why:=author_change(s,call,&p,request,edit);why!="" {
            api.call_failf(call,api.INVALID_PARAMS,"edits[%d]: %s",i,why)
        }
        if call.failed {break}
    }
    if !call.failed && request.kind=="scene" {prefabs_follow(s,joined=true)}
    if !api_edit_end(s,call,!call.failed) {return}
    api.call_result(call,author.Apply_Result).applied=len(request.edits)
}

@(private)
author_put :: proc(user:rawptr,path:string,bytes:[]u8) -> string {
    s:=(^Session)(user)
    r:=files_registry(s)
    if !collab_file_path(r,path) {return "Only project asset paths can be edited"}
    if len(bytes)>history.EDITS_FILE_BYTES {return "This file exceeds the undo limit"}
    file:=asset.registry_file_path(r,path,context.temp_allocator)
    if !file_write(s,file,bytes,"Author") {return fmt.tprintf("Could not write %s",path)}
    return ""
}

@(private)
author_change :: proc(s:^Session,call:^api.Call,p:^author.Project,request:^api.Author_Apply,edit:api.Author_Edit) -> string {
    patch:=request.verb=="patch"
    path:=author.asset_path(edit.asset)
    if request.kind!="texts" && !live_stage_path_valid(path) {return "Expected a project asset path or id"}
    problem:string
    switch request.kind {
    case "scene":
        named,exists,why:=author.scene_path(p,path)
        if why!="" {return why}
        file:=asset.registry_file_path(p.assets.registry,named,context.temp_allocator)
        if project.path_same(file,document_file(s.document)) {
            a:=Api_Write{s=s,call=call,w=edited_world(s)}
            target,ready:=api_write_target(&a)
            if !ready {return "The scene is not writable"}
            return author_apply_scene(&a,&target,edit.text,!patch)
        }
        if exists && document_holds_file(s,file) {return "Activate that document first"}
        p.recipes=recipes(s)
        _,problem=author.scene_write(p,named,edit.text,patch)
    case "ui":
        _,problem=author.ui_write(p,path,edit.text,patch=patch)
    case "records":
        if request.verb=="create" {_,problem=author.table_create(p,path,edit.text)}
        else {_,problem=author.table_write(p,path,edit.text,patch)}
    case "texts":
        texts:=author.texts_read(p.assets,p.source)
        if request.verb=="set" {problem=author.texts_set(&texts,edit.asset,edit.language,edit.text)}
        else {_,problem=author.texts_csv_take(&texts,edit.text)}
        if problem=="" {problem=author.texts_put(p,&texts)}
    }
    return problem
}

@(private)
author_apply_scene :: proc(a:^Api_Write,target:^author.Scene_Target,text:string,replace:bool) -> string {
    // Resolve against the checked revision. A rescan would advance it even during a preview.
    reading:=ui.Reading{allocator=a.call.allocator,raw=text,assets=asset.registry_assets(target.assets.registry)}
    _,ok:=author.scene_apply(target,&reading,text,replace,{"revision"})
    core.world_settle(a.w)
    return "" if ok else reading.problem
}

@(private)
author_preview :: proc(s:^Session,call:^api.Call,p:^author.Project,request:^api.Author_Apply) -> string {
    result:=api.call_result(call,author.Apply_Result)
    edit:=request.edits[0]
    path:=author.asset_path(edit.asset)
    if !live_stage_path_valid(path) {return "Expected a project asset path or id"}
    named,exists,why:=author.scene_path(p,path)
    if why!="" {return why}
    file:=asset.registry_file_path(p.assets.registry,named,context.temp_allocator)
    if !project.path_same(file,document_file(s.document)) {
        if len(request.edits)!=1 {return "Preview one scene patch at a time"}
        if exists && document_holds_file(s,file) {return "Activate that document first"}
        p.recipes=recipes(s)
        _,problem:=author.scene_write(p,named,edit.text,true,result,call.allocator,request.expected)
        return problem
    }

    // Use the editor target (including copy, group and section rules) with its own
    // world, id generator, document, selection and already-open scratch gesture.
    scratch,made:=author.scratch_world_make(s.info)
    if !made {return "Cannot allocate the preview world"}
    defer author.scratch_world_free(&scratch)
    if !core.world_copy(s.info,scratch.w.data,s.edit_world) {return "Cannot copy the edited world"}
    // Placing a prefab refreshes its bases and stamps in the editor world.
    editor,allocation:=mem.alloc(s.info.sizes[.Editor],max(s.info.aligns[.Editor],1))
    if allocation!=nil {return "Cannot allocate the preview editor world"}
    defer {core.world_destroy(s.info,.Editor,editor);mem.free(editor)}
    if !core.world_init(s.info,.Editor,editor,context.allocator) {
        return "Cannot initialize the preview editor world"
    }
    preview,err:=new(Session,context.temp_allocator)
    if err!=nil {return "Cannot allocate the preview session"}
    document:=s.document^
    edits:=history.Edits{world=scratch.w.data,open=true,cancel_ready=true}
    selection:history.Selection
    defer delete(selection.entities)
    catalog:=recipes(s)
    preview^=Session{app=s.app,info=s.info,api=api_of(s),editor_world=editor,
        edit_world=scratch.w.data,document=&document,edits=&edits,selection=&selection,
        id_state=s.id_state,providers=s.providers,recipes=catalog,recipes_library=s.recipes_library,
        library_generation=s.library_generation,assets_root=s.assets_root,project_root=s.project_root}
    defer prefabs_free(prefabs_of(preview))
    a:=Api_Write{s=preview,call=call,w=scratch.w}
    target,ready:=api_write_target(&a)
    if !ready {return "The scene is not writable"}
    before,ok:=author.scene_snapshot(&target)
    if !ok {return "Cannot snapshot the scene"}
    for item in request.edits {
        if item.asset!=edit.asset {return "Preview one scene at a time"}
        if problem:=author_apply_scene(&a,&target,item.text,false);problem!="" {return problem}
    }
    after,captured:=author.scene_snapshot(&target)
    if !captured {return "Cannot snapshot the patched scene"}
    result^=author.scene_diff(before,after,request.expected,call.allocator)
    return ""
}
