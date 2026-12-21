package editor

import "core:math"
import "core:sync"
import "mirai:asset"
import "mirai:core"
import "mirai:platform"
import gpu "mirai:render"
import "mirai:std/base"
import "mirai:ui"

// A command or a background result can replace state private to a panel.
@(private)
editor_ui_wake :: proc(s:^Session) {
    if g:=s.gui;g!=nil && g.ctx!=nil {ui.redraw_at(g.ctx,g.ctx.time)}
}

// Only persistent input survives a skipped frame. Edges (including repeated
// identical ones) and the frame that clears them must reach the widgets.
@(private)
Editor_Idle :: struct {
    settle:bool,
    input:platform.Input_Frame,
    drawable:[2]i32,
    density:f32,
    state:Editor_Ui_State,
}

@(private)
editor_ui_input :: proc(s:^Session,f:^platform.Input_Frame,input:ui.Input) -> bool {
    g,v,app:=s.gui,s.viewport,s.app
    ctx,last:=g.ctx,&g.idle
    last.input.index,last.input.dt=f.index,f.dt
    changed:=f^!=last.input || app.drawable!=last.drawable || app.density!=last.density
    last.input,last.drawable,last.density=f^,app.drawable,app.density
    // Tools and plugin inspection modes also submit per-frame meshes and
    // lines in the frame phase, before editor_panels can open the context.
    if v.plugin_tool!=0 || v.overlay_count>0 || v.view_mode[0]!=0 && !view_mode_reserved(view_mode_current(v)) ||
       platform.dialog_result(app.platform).state!=.None {return true}
    if changed || last.settle || ctx.stats.frame==0 || playing(s) || v.capture!=.None ||
       g.drag.kind!=.None || g.placement.active || g.splitter!=.None || ctx.active!=0 ||
       ctx.edit_request!=0 || ctx.drag.id!=0 || s.view_cut {return true}
    if len(platform.input_events(app.platform))>0 || f.events_dropped>0 || f.drop_count>0 ||
       f.keys_pressed!={} || f.keys_repeated!={} || f.keys_released!={} || f.keys_down!={} ||
       f.mouse_down!={} || f.mouse_pressed!={} || f.mouse_released!={} || f.mouse_delta!={} ||
       f.wheel!={} || f.text_count>0 || f.text_dropped>0 ||
       f.window.resized || f.window.focus_lost || f.window.focus_gained || f.window.exposed {return true}
    for &pad in f.gamepads {if pad.pressed!={} || pad.released!={} {return true}}
    previous:=ctx.input
    previous.dt=input.dt
    return input!=previous || input.pressed!={} || input.released!={} || input.down!={} ||
           input.wheel!={} || input.keys_pressed!={} || input.keys_repeated!={} ||
           input.pad!={} || input.scroll!={} || input.text_count>0
}

@(private)
editor_ui_open :: proc(g:^Editor_Ui,input:ui.Input) {
    if g.ctx.growth!={} && !ui.context_grow(g.ctx) {g.dropped+=1}
    if n:=len(g.ctx.draw.commands);n>len(g.draws) && resize(&g.draws,n)!=nil {g.dropped+=1}
    ui.frame_begin(g.ctx,input)
    g.begun=true
    g.named_count=0
}

// Hit tests and panels that measure their room use the preceding layout.
// frame_end has just swapped the two widget buffers.
@(private)
editor_widgets_live :: proc(ctx:^ui.Context,count:int) -> bool {
    if ctx.previous_count!=count {return true}
    for &w,i in ctx.previous[:count] {
        if w!=ctx.widgets[i] {return true}
        // A plugin can embed a game surface. Its interactive controls and
        // nested animation scopes can animate without setting a deadline.
        if w.scope!=0 && (w.group!=0 || ctx.scopes[w.scope].parent!=0) {return true}
    }
    return false
}

// Sample before building. A change made by a later panel or by a service
// after frame_end must still wake the next frame.
@(private)
Editor_Ui_State :: struct {
    layout:Layout,
    modal:Modal,
    popups:int,
    hot,focus,edit,popup:ui.Id,
    orbit:Orbit,
    preferences:Viewport_Preferences,
    tool:Tool,
    plugin:u64,
    aside,hovered,sun,studio:bool,
    pick:Entity_Pick,
    handle:Handle,
    view_mode:[VIEW_MODE_NAME_BYTES]u8,
    exposure:Viewport_Exposure,
    camera_exposure:core.View_Exposure,
    size,origin:[2]f32,
    ev100:f32,
    world:rawptr,
    info:^core.World_Info,
    panel:^Project_Panel,
    panel_revision,panel_settings:u64,
    panel_scroll:[2]f32,
    panel_attributes:bool,
    panel_kept:int,
    tables,activity,selection,epoch,turns,serial,written,path:u64,
    cursor,steps,tab,tabs,asset_tab,asset_tabs,asset_cursor,asset_steps:int,
    document,asset_id,selected,reveal:base.Asset_Id,
    source_stamp,asset_stamp:[2]i64,
    asset_hash:u64,
    part:[64]u8,
    stale,prefab:bool,
    section:core.Entity,
    assets,structure,registry,shaders,content,thumbnails,console:u64,
    font:u32,
    library,recording,profiles:int,
    ignored_revision:u64,
    paused:bool,
    sample,capture:int,
    fps:f32,
    toast:u64,
    build:Build_Phase,
    imports:int,
    projects,launcher,cooling:bool,
    kai:Kai_Workspace_Status,
    team:u64,
    download:[3]i64,
    hearing:bool,
    invites:int,
    ai,landed,external_status:u64,
    data_version:i64,
    transcript:[3]int,
    chat,expanded,remote,picking,focus_chat,agents:bool,
    task,tasks,permissions,thread,threads:int,
    operation:External_Operation,
    loaded:[48]u8,
    material:[2]i64,
    material_loaded:bool,
    programs,pipelines:u64,
}

@(private)
editor_ui_state :: proc(s:^Session,w:core.World_Ref) -> (k:Editor_Ui_State,live:bool) {
    if s.panels!=nil {panels_sync(s,s.panels)}
    if playing(s) {return {},true}
    g,v,e,app:=s.gui,s.viewport,s.edits,s.app
    ctx:=g.ctx
    k.layout,k.modal,k.popups=g.layout,g.modal,ctx.popup.count
    k.info,k.panel=app.info,panel_shown(s.panels)
    if k.popups>0 {k.popup=ctx.popup.stack[k.popups-1].id}
    k.hot,k.focus,k.edit=ctx.hot,ctx.focus,ctx.edit.id
    k.orbit,k.preferences,k.tool,k.plugin,k.aside=v.orbit,v.preferences,v.tool,v.plugin_tool,v.plugin_aside
    k.hovered,k.sun,k.studio,k.pick,k.handle=v.hovered,v.preview_sun,v.studio_light,v.pick,v.gizmo.hot
    k.view_mode,k.exposure,k.ev100=v.view_mode,v.exposure_source,v.ev100
    k.camera_exposure,k.size,k.origin=v.exposure,v.size,v.origin
    k.world,k.activity=w.data,core.world_entities(w).activity_tree
    // Each counter only grows within a world, including on removal and undo.
    for &info in w.info.tables {
        if info.place!=w.place {continue}
        t:=core.world_table_at(w,&info)
        k.tables+=t.version+t.layout
    }
    k.selection=s.selection.serial
    k.epoch,k.turns,k.serial,k.cursor,k.steps=e.epoch,e.turns,e.serial,e.cursor,len(e.steps)
    k.tab,k.tabs,k.asset_tab,k.asset_tabs=s.active_document,len(s.documents),s.asset_shown,len(s.asset_documents)
    if d:=s.document;d!=nil {
        k.document,k.written,k.stale,k.prefab,k.section=d.id,d.written,d.stale,d.prefab,d.sections.edit
        k.path,k.source_stamp=base.hash64(d.path[:d.path_length]),d.source_stamp
    }
    live=v.mover.preview.running || play_plugin_active(s) || e.open || e.commit || e.preview ||
         s.requests!={} || app.load_profile.loading || plugins_git_busy(s) || collab_active(s) ||
         ui.popup_is_open(ctx,stats_popup(g)) || ui.popup_is_open(ctx,graphics_popup(g))
    if s.panels!=nil {k.panel_revision=s.panels.revision}
    if p:=k.panel;p!=nil && !scene_covered(s) {
        k.panel_scroll,k.panel_attributes=p.scroll,p.attributes
        k.panel_kept=panel_kept_count(s,p)
        k.panel_settings=panel_settings_stamp(s)
    }
    if d:=asset_document_active(s);d!=nil {
        k.asset_id,k.asset_cursor,k.asset_steps=d.id,d.history.cursor,len(d.history.steps)
        k.part=d.part
        if a:=app.assets;a!=nil && d.id!={} {
            if file,ok:=asset.registry_find(&a.registry,d.id);ok {
                k.asset_stamp,k.asset_hash={file.size,file.time},file.content_hash
            }
        }
        live||=d.history.open
        if material_document_shown(s) {
            m:=&s.materials.document
            k.material,k.material_loaded=m.stamp,m.loaded
            live||=m.timed
        }
    }
    if a:=app.assets;a!=nil {k.assets,k.structure,k.registry=a.revision,a.structure,a.registry.revision}
    if c:=s.content;c!=nil {k.content,k.selected,k.reveal=c.revision,c.selected,c.reveal}
    if p:=s.thumbnails;p!=nil {
        k.thumbnails=p.drawn
        live||=p.dirty || p.picture.key!=0
    }
    if c:=s.console;c!=nil {
        sync.mutex_lock(&c.mutex)
        k.console=c.serial
        sync.mutex_unlock(&c.mutex)
    }
    k.font,k.shaders,k.fps=app.ui_font.revision,app.shaders.identity,math.round(app.stats.fps)
    k.ignored_revision=s.profiles.ignored_revision
    k.library,k.recording,k.profiles=s.library_generation,s.profiles.recording,s.profiles.next_id
    if p:=s.profiler;p!=nil {k.paused,k.sample,k.capture=p.paused,p.selected,p.capture}
    live||=profiler_shown(s) && !k.paused
    k.hearing=s.heard_sound.sound!={} && sound_heard(s,s.heard_sound.sound)
    if s.toast_seconds>0 {k.toast=base.hash64(s.toast[:s.toast_length])}
    if app.renderer!=nil {k.pipelines=gpu.renderer_pipelines_made(app.renderer)}
    if b:=s.build;b!=nil {
        k.build,k.programs=b.phase,b.programs.serial
        live||=build_busy(b) || b.programs.job!=nil
    }
    if i:=s.importer;i!=nil {k.imports=i.imports;live||=i.running!=nil}
    if p:=s.projects;p!=nil {
        k.projects,k.launcher,k.cooling=p.shown,p.launcher,projects_refresh_cooling(p)
        live||=p.run!=nil || p.install!=nil || p.size_task!=nil
    }
    if st:=api_state(s);st!=nil && st.library_generation==s.library_generation {
        for &b in st.commands.bindings[:st.commands.count] {
            if b.menu==.View && b.group==MENU_GROUP_PLUGINS && b.view!=nil && b.state!=nil &&
               b.state(s,&b).checked {live=true;break}
        }
    }
    if c:=collab_of(s);c!=nil {k.invites=c.invites.incoming_count}
    if kai:=s.kai;kai!=nil {
        k.kai=kai.status
        if t:=kai.team;t!=nil {
            k.team=t.moved
            if q:=t.account.task;game_transfer_active(q) {
                k.download={sync.atomic_load(&q.transfer.size),sync.atomic_load(&q.transfer.progress.bytes),
                            i64(sync.atomic_load(&q.transfer.phase))}
            }
            live||=kai_job_busy(&t.job) || kai_request_busy(s)
        }
    }
    if m:=s.ai;m!=nil {
        k.agents=m.show_agents_in_scene
        k.ai,k.chat,k.expanded,k.picking,k.focus_chat=m.scene_serial,m.chat_open,m.chat_expanded,m.picking,m.focus
        k.task,k.tasks,k.permissions=m.selected,m.task_count,m.permission_count
        k.data_version,k.landed=m.store.data_version,m.store.landed
        c:=&m.external
        k.remote,k.operation,k.thread,k.threads,k.loaded=c.active,c.operation,c.selected,c.count,c.loaded
        k.external_status=base.name_hash(c.error,base.name_hash(c.label))
        selected:=&c.task if c.active else ai_task_find(m,m.selected)
        if selected!=nil {
            t:=&selected.transcript
            k.transcript={t.count,t.used,t.dropped}
        }
        live||=m.pending || m.capture_next || m.probe.active || m.login || m.installer.pid!=0
        for &task in m.tasks[:m.task_count] {
            if !ai_task_finished(&task) || ai_scene_task_visible(s,w,&task) {live=true;break}
        }
    }
    return
}

// Component changes advance table versions. Settings only expose their current bytes.
@(private)
panel_settings_stamp :: proc(s:^Session) -> (stamp:u64) {
    stamp=u64(s.settings_layer)
    for r in s.panels.watched[:s.panels.watch_count] {
        data:=([^]u8)(setting_data(s,r.storage))
        if data!=nil {stamp=base.hash_combine(stamp,base.hash64(data[r.offset:][:r.size]))}
    }
    return
}
