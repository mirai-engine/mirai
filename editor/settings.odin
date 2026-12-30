package editor

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "mirai:core"
import "mirai:editor/api"
import input "mirai:engine/input"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:project"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:editor/kit"
import "mirai:ui"

// The settings: a section per @(storage,life="setting") of the engine, the active
// plugins and the game, with the rows of the Details panel. The dialog edits
// a layer of them (project.Settings_Layer): the project, whose values are
// those of the edited World, or the engine on this machine, which holds only the
// settings of the machine (@(storage,life="machine")) and which every
// project follows in what it does not set. A change takes effect at once and
// goes to the file of its layer when the gesture that makes it ends; a Play
// and the game read the files when they make their worlds.

SETTINGS_CATEGORY_INDENT :: f32(8) // of the categories of the list, under the name of their group
SETTINGS_SECTION_INDENT :: f32(14) // of the sections of a category in the list, under its name
SETTINGS_GROUP_SPACE :: f32(18)    // above the name of a group of the list but the first
SETTINGS_GLIDE :: 0.15             // seconds a card takes to glide to the top when its section is clicked

// Keep hidden entries for settings ownership and the installed catalog.
Settings_Plugin :: struct {
    name:project.Name,
    choice:Plugin_Choice,
    development:bool,
    icon_file:[project.RECENT_PATH]u8,
    icon:Plugin_Icon,
    origin:project.Origin,
    from_git:bool, // a checkout of a project source, or a companion in one
    companion:bool,
}

// Discovery includes automatic and available plugins beyond the limit on named ones.
@(private)
settings_plugins_load :: proc(s:^Session) {
    clear(&s.settings_plugins)
    if !s.has_project {return}
    p,error:=project.open(s.project_root,s.engine_root,context.temp_allocator)
    if error.code!=.None {return}
    if st:=api_state(s);st!=nil {api_plugin_choices(st,&p)}
    if s.app!=nil && s.app.allocator.procedure!=nil {context.allocator=s.app.allocator}
    if failure:=reserve(&s.settings_plugins,len(p.plugins));failure!=nil {
        notify(s,"Out of memory loading plugins")
        return
    }
    for &plugin,i in p.plugins {
        row:=Settings_Plugin{name=plugin.manifest.name,choice=plugin_choice(&p,i),development=plugin.manifest.development,origin=plugin.origin}
        base.text_set(row.icon_file[:],plugin_icon_file(plugin.folder,base.text_get(plugin.manifest.icon[:])))
        if plugin.origin==.Project {
            name:=base.text_get(row.name[:])
            // <root>/plugins/<plugin>/plugins/<name>
            if parts:=strings.split(strings.trim_prefix(plugin.folder,p.root),"/",context.temp_allocator);len(parts)==5 {
                row.companion=true
                name=parts[2]
            }
            row.from_git=project.source_find(&p.manifest,name)!=nil
        }
        append(&s.settings_plugins,row)
    }
}

// The settings of the edited World, as the file names them.
@(private)
settings_all :: proc(s:^Session) -> []project.Setting {
    return host.app_settings(s.info,s.edit_world,s.app.device)
}

// The graphics settings among list; nil for a project without the render library.
@(private)
settings_graphics :: proc(list:[]project.Setting) -> ^erender.Graphics_Settings {
    for setting in list {
        if setting.name=="Graphics_Settings" {return (^erender.Graphics_Settings)(setting.value)}
    }
    return nil
}

// Gives list what the code and the files of layers leave, with VSync and the
// frame limit settled: files that set both say VSync.
@(private)
settings_layers_read :: proc(s:^Session,list:[]project.Setting,layers:project.Settings_Layers) -> (error:project.Error,layer:project.Settings_Layer) {
    error,layer=project.settings_load(list,s.project_root,s.engine_root,layers,machine=s.settings_machine)
    if g:=settings_graphics(list);g!=nil {erender.graphics_pacing_settle(g,g^)}
    return
}

// Writes bytes at an offset of the value of a setting, and settles VSync and
// the frame limit by which of them it changes.
@(private)
setting_bytes_write :: proc(info:^core.Storage_Info,value:rawptr,offset:int,bytes:[]u8) {
    at:=rawptr(uintptr(value)+uintptr(offset))
    if info.type!=erender.Graphics_Settings {mem.copy(at,raw_data(bytes),len(bytes));return}
    g:=(^erender.Graphics_Settings)(value)
    before:=g^
    mem.copy(at,raw_data(bytes),len(bytes))
    erender.graphics_pacing_settle(g,before)
}

// Opens Project Settings, as the File menu does, on the setting of the world named name.
settings_open :: proc(s:^Session,name:string) {
    if command_state(s,"settings").disabled || s.info==nil {return}
    settings_show(s)
    d:=&s.settings_dialog
    for c in settings_categories(s) {
        for storage,k in c.storages {
            if s.info.storages[storage].name!=name {continue}
            d.current,d.jump,d.glide=c.storage,k,false
            return
        }
    }
}

// The settings of the edited World and of the application as the code and the files of the layers this process reads leave them.
@(private)
settings_load :: proc(s:^Session) {
    if !s.has_project {return}
    all:=settings_all(s)
    layers:=project.settings_layers_of_process()
    if error,layer:=settings_layers_read(s,all,layers);error.code!=.None {notify(s,settings_error_text(s,error,layer))}
    if s.render_scale>0 {settings_apply_scale(s,all)}
    if .Engine not_in layers {return}
    if misplaced:=project.settings_misplaced(all,s.project_root,s.engine_root);len(misplaced)>0 {
        notify(s,fmt.tprintf("%s: settings of the project, which %s does not read; move them to the settings of the project",strings.join(misplaced,", ",context.temp_allocator),project.settings_file(.Engine,s.project_root,s.engine_root,context.temp_allocator)))
    }
}

// The names of the settings of the machine, as settings.get and its errors list them.
@(private)
settings_machine_names :: proc(s:^Session) -> string {
    names:=make([dynamic]string,context.temp_allocator)
    for info in s.info.storages {
        if info.setting==.Machine {append(&names,info.name)}
    }
    return strings.join(names[:],", ",context.temp_allocator)
}

// What is wrong with the file of a layer, for whoever has to fix it.
@(private)
settings_error_text :: proc(s:^Session,error:project.Error,layer:project.Settings_Layer) -> string {
    return settings_file_error_text(project.settings_file(layer,s.project_root,s.engine_root,context.temp_allocator),error)
}

// What is wrong with a file of settings or of preferences.
@(private)
settings_file_error_text :: proc(file:string,error:project.Error) -> string {
    #partial switch error.code {
    case .Text:        return fmt.tprintf("%s: %s at line %d, column %d; fix the file or remove it",file,error.detail,error.line,error.column)
    case .Read_Failed: return fmt.tprintf("%s could not be read",file)
    }
    return fmt.tprintf("%s could not be written",file)
}

// Whether a person drives this editor: one with a window that no count of
// frames ends. Only such an editor writes the files of the machine (the engine
// layer, the recent projects, the preferences and the AI agents); any other
// reads them and keeps what it changes of them until it ends (settings_machine).
machine_kept :: proc(s:^Session) -> bool {return !s.headless && !s.hidden && s.frames==0}

// A person takes the editor (editor.show): the engine layer is the one of its
// file again, and what the editor kept of it in memory ends.
settings_machine_drop :: proc(s:^Session) {
    had:=s.settings_machine!="" || s.render_scale>0
    s.render_scale=0
    if !had {return}
    delete(s.settings_machine)
    s.settings_machine=""
    settings_engine_free(s)
    settings_load(s)
}

// Applies --render-scale (or --native-resolution, 100) in memory over all
// loaded settings layers so no settings file is mutated and project
// Graphics_Settings overrides stay intact: the resolution is Native, or Auto
// at that render scale.
settings_apply_scale :: proc(s:^Session,all:[]project.Setting) {
    g:=settings_graphics(all)
    if g==nil {return}
    if s.render_scale>=100 {g.resolution=gpu.RESOLUTION_NATIVE;return}
    g.resolution,g.render_scale=0,u32(s.render_scale)
}

// Writes the values of a layer into its file, or keeps the engine layer in
// memory (machine_kept). The engine layer lies under the project: the edited
// World takes it again with the project over it.
@(private)
settings_store :: proc(s:^Session,values:[]project.Setting,layer:project.Settings_Layer) -> (message:string) {
    if layer==.Project && !collab_can_configure(s) {return COLLAB_FIXED_SETTINGS}
    if !s.has_project {return "There is no project to keep the settings in"}
    if layer==.Engine && s.engine_root=="" {return "The root of the engine is not known: only the project layer can be written"}
    if layer==.Engine && !machine_kept(s) {
        text,error,failed:=project.settings_text_of(values,layer,s.project_root,s.engine_root)
        if error.code!=.None {return settings_error_text(s,error,failed)}
        delete(s.settings_machine)
        s.settings_machine=text
    } else if error,failed:=project.settings_save(values,layer,s.project_root,s.engine_root);error.code!=.None {return settings_error_text(s,error,failed)}
    if layer==.Engine {settings_load(s)}
    return ""
}

// Writes a layer: the project from the edited World and the application, the
// engine from the values the dialog holds of it.
settings_save :: proc(s:^Session,layer:=project.Settings_Layer.Project) -> bool {
    s.settings_unsaved=false
    if !s.has_project || layer==.Engine && s.settings_engine==nil {return false}
    if message:=settings_store(s,layer==.Engine?s.settings_engine:settings_all(s),layer);message!="" {
        notify(s,message)
        return false
    }
    return true
}

// The values of the code and of the file of the engine, for the dialog: what
// it edits in the engine layer, and what a field of the project goes back to.
@(private)
settings_engine_load :: proc(s:^Session) {
    settings_engine_free(s)
    s.settings_engine=project.settings_clone(settings_all(s))
    if error,layer:=settings_layers_read(s,s.settings_engine,{.Engine});error.code!=.None {notify(s,settings_error_text(s,error,layer))}
}

@(private)
settings_engine_free :: proc(s:^Session) {
    if s.settings_engine!=nil {free(raw_data(s.settings_engine))}
    s.settings_engine=nil
}

// The value of a setting in the engine layer the dialog holds; nil when it does not hold it.
@(private)
setting_engine_value :: proc(s:^Session,name:string) -> rawptr {
    for setting in s.settings_engine {
        if setting.name==name {return setting.value}
    }
    return nil
}

// The dialog edits another layer, once the one it edited has what changed in it.
@(private)
settings_layer_set :: proc(s:^Session,layer:project.Settings_Layer) {
    if s.settings_unsaved {settings_save(s,s.settings_layer)}
    s.settings_layer=layer
}

// The value the project gives a setting of the world, of its type: what a
// plugin shows as the game would. nil when the world has no setting of that
// type. Only read it.
setting_value :: proc(s:^Session,type:typeid) -> rawptr {
    if s.info==nil {return nil}
    for &info,i in s.info.storages {
        if info.type==type && info.setting!=.None {return setting_project_data(s,i)}
    }
    return nil
}

// Writes the whole value of a project setting of the world, of its type; with
// save the project file takes it now, as at the end of the gesture that
// changed it. False when the world has no setting of that type.
setting_set :: proc(s:^Session,type:typeid,value:rawptr,save:bool) -> bool {
    if !collab_can_configure(s) {return false}
    if s.info==nil || value==nil {return false}
    for &info,i in s.info.storages {
        if info.type!=type || info.setting==.None {continue}
        setting_bytes_write(&info,setting_project_data(s,i),0,mem.byte_slice(value,info.info.size))
        if save {settings_save(s,.Project)}
        return true
    }
    return false
}

// The edited World holds the project values regardless of the layer the dialog shows.
@(private)
setting_project_data :: proc(s:^Session,storage:int) -> rawptr {
    return core.world_storage_at(core.world_ref(s.edit_world,s.info),storage)
}

// The dialog edits either the World or the values of the engine layer.
@(private)
setting_data :: proc(s:^Session,storage:int) -> rawptr {
    info:=&s.info.storages[storage]
    if s.settings_layer==.Engine {
        if value:=setting_engine_value(s,info.name);value!=nil {return value}
    }
    return setting_project_data(s,storage)
}

// Writes bytes at an offset of a setting of the world info, where the dialog
// edits it. The file of its layer takes it when the gesture that changes it ends.
@(private)
setting_write :: proc(s:^Session,storage,offset:int,bytes:[]u8) {
    if s.settings_layer==.Project && !collab_can_configure(s) {notify(s,COLLAB_FIXED_SETTINGS);return}
    if storage<0 || storage>=len(s.info.storages) {return}
    info:=&s.info.storages[storage]
    if offset<0 || offset+len(bytes)>info.info.size {return}
    if info.setting==.None || s.settings_layer==.Engine && info.setting!=.Machine {return}
    setting_bytes_write(info,setting_data(s,storage),offset,bytes)
    s.settings_unsaved=true
}

// Writes the file of the layer the dialog edits once no gesture is changing it.
@(private)
settings_flush :: proc(s:^Session) {
    settings_project_flush(s)
    if s.settings_unsaved && s.inspector.gesture==0 {settings_save(s,s.settings_layer)}
}

// The dialog: the categories in groups on its left, the sections of the one
// shown as cards on its right. A category is the Plugins of the project or a
// setting; its sections are the titles of its fields (section=Title), and
// the fields before the first title make one with its name.
SETTINGS_SIZE :: [2]f32{1100,740}
SETTINGS_NAV :: f32(202)
SETTINGS_LABEL_WIDTH :: f32(260) // at most, of the column of the names of the fields
SETTINGS_CATEGORY_PLUGINS :: -1
SETTINGS_CATEGORY_INPUT :: -2
SETTINGS_CATEGORY_EDITOR :: -4 // the preferences of the editor in the machine (preferences.odin), not of the project

Settings_Dialog :: struct {
    current:int,          // the category shown: a storage of the world info, SETTINGS_CATEGORY_PROJECT, SETTINGS_CATEGORY_PLUGINS or SETTINGS_CATEGORY_INPUT
    jump:int,             // a card to bring to the top once it is laid out; -1: none
    glide:bool,           // the jump glides, from a section of the list
    glide_at:f64,         // ui time the cards began to glide to glide_to; 0: still
    glide_from,glide_to:f32,
    unfolded:[256]bool,   // categories whose sections the list shows, by settings_fold_slot
    search:[64]u8,
    search_length:int,
    scroll,nav_scroll:[2]f32,
    input:Input_Dialog,   // the category Input (input_settings.odin)
}

// Where unfolded keeps a category: a storage at its index +1, Input at the last.
@(private)
settings_fold_slot :: proc(storage:int) -> int {
    if storage==SETTINGS_CATEGORY_INPUT {return len(Settings_Dialog{}.unfolded)-1}
    if storage==SETTINGS_CATEGORY_PROJECT {return len(Settings_Dialog{}.unfolded)-2}
    if storage==SETTINGS_CATEGORY_EDITOR {return len(Settings_Dialog{}.unfolded)-3}
    return storage+1
}

@(private)
Settings_Category :: struct {
    storage:int,       // its first, or SETTINGS_CATEGORY_PROJECT or SETTINGS_CATEGORY_PLUGINS
    name,group:string,
    sections:[]string, // the cards; "" is the one of the fields before the first title
    storages:[]int,    // of settings: the storage each card shows, the settings of one package or plugin together
}

// A category of the list: its name and where it comes from, the engine, a plugin or the game.
@(private)
settings_categories :: proc(s:^Session) -> []Settings_Category {
    list:=make([dynamic]Settings_Category,context.temp_allocator)
    d:=&s.settings_dialog
    needle:=string(d.search[:d.search_length])
    if s.settings_layer==.Project && s.has_project {
        manifest:=Settings_Category{storage=SETTINGS_CATEGORY_PROJECT,name="Project",group="Project"}
        manifest.sections=settings_sections(s,type_info_of(project.Manifest),manifest.name,needle)
        if len(manifest.sections)>0 {append(&list,manifest)}
    }
    if s.settings_layer==.Project && len(s.settings_plugins)>0 {
        plugins:=Settings_Category{storage=SETTINGS_CATEGORY_PLUGINS,name="Plugins",group="Project"}
        found:=needle=="" || base.contains_fold("Plugins",needle) || base.contains_fold("Git",needle) || base.contains_fold("Catalog",needle)
        for &row in s.settings_plugins {found|=settings_plugin_visible(&row) && base.contains_fold(base.text_get(row.name[:]),needle)}
        if found {append(&list,plugins)}
    }
    if s.settings_layer==.Project && s.has_project {
        sections:=input_sections(s,needle)
        if len(sections)>0 {append(&list,Settings_Category{storage=SETTINGS_CATEGORY_INPUT,name="Input",group="Project",sections=sections})}
    }
    // The editor after the project: its preferences are of the machine.
    if needle=="" || base.contains_fold("Editor Panels Floating Docked",needle) {
        append(&list,Settings_Category{storage=SETTINGS_CATEGORY_EDITOR,name="Editor",group="Editor",sections=[]string{"Panels"}})
    }
    // The settings of one package or plugin are one category, each a part of it.
    for pass in 0..<3 {
        first:=len(list)
        for &info,index in s.info.storages {
            // The category Input shows Input_Settings.
            if info.setting==.None || s.settings_layer==.Engine && info.setting!=.Machine || info.type==input.Input_Settings {continue}
            group:=settings_group(s,&info)
            if pass==0 && group!="Engine" || pass==1 && (group=="Engine" || group=="Game") || pass==2 && group!="Game" {continue}
            owner:=settings_owner(&info)
            at:=-1
            for &c,i in list[first:] {
                if settings_owner(&s.info.storages[c.storage])==owner {at=first+i;break}
            }
            name:=settings_storage_name(&info)
            sections:=settings_sections(s,info.info,name,needle)
            if at<0 {
                append(&list,Settings_Category{storage=index,name=name,group=group})
                at=len(list)-1
            }
            c:=&list[at]
            joined:=make([dynamic]string,context.temp_allocator)
            storages:=make([dynamic]int,context.temp_allocator)
            append(&joined,..c.sections);append(&storages,..c.storages)
            for title in sections {append(&joined,title);append(&storages,index)}
            c.sections,c.storages=joined[:],storages[:]
        }
        // A plugin names its category; one of several of a package, the one it is named after.
        for &c in list[first:] {
            if plugin:=s.info.storages[c.storage].plugin;plugin!="" {
                c.name=readable(plugin)
                continue
            }
            if !settings_grouped(c) {continue}
            owner:=strings.to_lower(settings_owner(&s.info.storages[c.storage]),context.temp_allocator)
            c.name=readable(owner)
            for index in c.storages {
                if name:=settings_storage_name(&s.info.storages[index]);strings.contains(owner,strings.to_lower(name,context.temp_allocator)) {c.name=name;break}
            }
        }
        for i:=first;i<len(list); {
            if len(list[i].sections)==0 {ordered_remove(&list,i)} else {i+=1}
        }
    }
    return list[:]
}

@(private)
settings_owner :: proc(info:^core.Storage_Info) -> string {return info.plugin if info.plugin!="" else info.library}

@(private)
settings_storage_name :: proc(info:^core.Storage_Info) -> string {return readable(strings.trim_suffix(info.name,"_Settings"))}

// Whether a category holds the settings of more than one storage.
@(private)
settings_grouped :: proc(c:Settings_Category) -> bool {
    for index in c.storages {
        if index!=c.storage {return true}
    }
    return false
}

// What a card and its entry in the list say: the title of its section, or
// for the fields before the first title, the name of its setting when the
// category holds several, else the name of the category.
@(private)
settings_section_title :: proc(s:^Session,c:Settings_Category,k:int) -> string {
    if c.sections[k]!="" {return c.sections[k]}
    if !settings_grouped(c) {return c.name}
    // Under the category its name is not said again: Audio > Volumes, and General for its own.
    name:=settings_storage_name(&s.info.storages[c.storages[k]])
    if len(name)>=len(c.name) && strings.equal_fold(name[:len(c.name)],c.name) {name=strings.trim_space(name[len(c.name):])}
    if name=="" {return "General"}
    return readable(name)
}

// Where a setting comes from: the engine, a plugin or the game.
@(private)
settings_group :: proc(s:^Session,info:^core.Storage_Info) -> string {
    if info.plugin!="" {return "Plugins"}
    for &row in s.settings_plugins {
        if base.text_get(row.name[:])==info.library {return "Plugins"}
    }
    for &t in s.info.tables {
        if t.library==info.library && t.game {return "Game"}
    }
    return "Engine"
}

// The titles of the sections of a setting in the order of its fields, and
// of them those with a field whose name has needle; all of them when the
// title or the name of the setting has it.
@(private)
settings_sections :: proc(s:^Session,info:^runtime.Type_Info,name,needle:string) -> []string {
    titles:=make([dynamic]string,context.temp_allocator)
    every:=needle=="" || base.contains_fold(name,needle)
    current:=""
    found:=false
    for field in type_fields(s.info,info) {
        if title:=field.section;title!="" && title!=current {
            if found {append(&titles,current)}
            current,found=title,false
        }
        if !field_shown(field) {continue}
        found|=every || base.contains_fold(current,needle) || base.contains_fold(field_label(field),needle)
    }
    if found {append(&titles,current)}
    return titles[:]
}

// Whether the section title of a setting shows fields not tagged advanced,
// and fields tagged advanced, of those whose name has needle (all: empty).
@(private)
settings_section_fields :: proc(s:^Session,info:^runtime.Type_Info,title,needle:string) -> (plain,advanced:bool) {
    current:=""
    for field in type_fields(s.info,info) {
        if section:=field.section;section!="" {current=section}
        if current!=title || !field_shown(field) {continue}
        if needle!="" && !base.contains_fold(field_label(field),needle) {continue}
        if .Advanced in field.hints {advanced=true} else {plain=true}
    }
    return
}

// A repository still has update and removal actions even when it has no switch.
@(private)
settings_plugin_visible :: proc(row:^Settings_Plugin) -> bool {
    return !row.choice.hidden || row.from_git && !row.companion
}

@(private)
settings_plugins_rows :: proc(s:^Session,needle:string) {
    ctx:=s.gui.ctx
    ui.id_push(ctx,ui.id(ctx,"plugins"))
    defer ui.id_pop(ctx)
    Group :: enum u8 {Project,Git,Enabled,Available}
    titles:=[Group]string{.Project="Project",.Git="Git",.Enabled="Enabled",.Available="Available"}
    enabled:=false
    for group in Group {
        titled,open:=false,true
        defer if titled && open {fold_band_end(s)}
        for &row in s.settings_plugins {
            name:=base.text_get(row.name[:])
            choice:=&row.choice
            in_group:Group=row.from_git?.Git:row.origin==.Project?.Project:choice.named?.Enabled:.Available
            if in_group!=group || !settings_plugin_visible(&row) || needle!="" && !base.contains_fold(name,needle) && !base.contains_fold("Plugins",needle) {continue}
            if !titled {
                enabled|=group==.Enabled
                open=fold_section(s,ui.id(ctx,"origin",int(group)+1),base.hash_combine(0x706c7567696e73,u64(group)),titles[group],folded=group==.Available && enabled,searching=needle!="")
                if open {fold_band_begin(s)}
                titled=true
            }
            if !open {break}
            needed:=base.text_get(choice.needed_by[:])
            on:=choice.named
            if ui.box(ctx,{width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),gap=6,align_y=.Center}) {
                plugin_icon_draw(s,&row.icon,base.text_get(row.icon_file[:]))
                ui.label(ctx,name,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_label"))
                if row.development {
                    if ui.box(ctx,{width=ui.FIT,height=ui.fixed(18),padding={6,0,6,0},align_y=.Center,fill={242,184,75,20},stroke={242,184,75,85},radius=ui.metric(ctx,"radius_control")}) {ui.label(ctx,"dev",ui.metric(ctx,"font_caption"),{242,184,75,255})}
                }
                if !choice.hidden && needed!="" {ui.label(ctx,fmt.tprintf("needed by %s",needed),ui.metric(ctx,"font_label"),ui.tone(ctx,"text_faint"))}
                ui.spacer(ctx)
                if group==.Git && !row.companion {plugins_git_row_actions(s,name)}
                if !choice.hidden && kit.toggle_switch(ctx,ui.id(ctx,name),&on,disabled=needed!="" || s.build.phase==.Running || plugins_git_busy(s)) {settings_plugin_set(s,row.name,on);return}
            }
        }
    }
    if needle=="" || base.contains_fold("Plugins",needle) || base.contains_fold("Git",needle) || base.contains_fold("Catalog",needle) {settings_plugins_git(s)}
}

// How the right panel sits: the mode of every document, and under it each
// type of document with the mode of its own or the global one. An asset
// document draws its own right side.
@(private)
settings_panels_card :: proc(s:^Session) {
    ctx:=s.gui.ctx;l:=&s.gui.layout
    modes:=[]string{"Floating","Docked"}
    choices:=[]string{"Global","Floating","Docked"}
    column:=f32(190)
    ui.id_push(ctx,ui.id(ctx,"panels"))
    defer ui.id_pop(ctx)
    if kit.property(ctx,"Right panel") {
        value:=int(l.right_mode)
        if kit.tabs(ctx,ui.id(ctx,"right"),modes,&value,ui.fixed(column),ui.metric(ctx,"control")) {l.right_mode=Panel_Mode(value)}
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),gap=4,align_y=.End}) {
        if ui.box(ctx,{width=ui.fixed(ui.metric(ctx,"label_width")),height=ui.FIT}) {ui.label(ctx,"BY DOCUMENT",ui.metric(ctx,"font_caption"),ui.tone(ctx,"text_caption"),font=ui.FONT_SEMIBOLD)}
        ui.label(ctx,"Right",ui.metric(ctx,"font_caption"),ui.tone(ctx,"text_faint"),column)
    }
    names:=#partial [Document_Type]string{.Scene="Scene",.Prefab="Prefab"}
    for type in Document_Type {
        if type==.Asset {continue}
        if kit.property(ctx,names[type]) {
            right:=int(l.right_modes[type])
            if kit.tabs(ctx,ui.id(ctx,"right_of",int(type)+1),choices,&right,ui.fixed(column),ui.metric(ctx,"control")) {l.right_modes[type]=Panel_Choice(right)}
        }
    }
}


// What the fields of the layer the dialog edits go back to: the layers under it.
@(private)
settings_defaults :: proc(s:^Session,info:^core.Storage_Info,defaults:^[INSPECTOR_COMPONENT_BYTES]u8) -> [^]u8 {
    if engine:=setting_engine_value(s,info.name);s.settings_layer==.Project && engine!=nil {return cast([^]u8)engine}
    if info.info.size>len(defaults) {return nil}
    if info.for_device!=nil && s.app!=nil && s.app.device!=nil {info.for_device(&defaults[0],rhi.device_info(s.app.device))} else if info.default!=nil {info.default(&defaults[0])}
    return raw_data(defaults[:])
}

// The dialog and project panels edit the same layer and revert to the same defaults.
@(private)
setting_inspect :: proc(s:^Session,w:core.World_Ref,storage:int,defaults:^[INSPECTOR_COMPONENT_BYTES]u8) -> Inspect {
    info:=&s.info.storages[storage]
    c:=Inspect{s=s,w=w,index=SETTING_INDEX+storage,storage=storage+1,name=info.name,type=info.type,value=cast([^]u8)setting_data(s,storage),size=info.info.size}
    if defaults!=nil {c.defaults=settings_defaults(s,info,defaults)}
    inspect_schema(&c,info.info)
    return c
}

// Whether a field of the layer the dialog edits differs from the layers under it.
@(private)
settings_changed :: proc(s:^Session) -> bool {
    for &info,index in s.info.storages {
        if info.setting==.None || s.settings_layer==.Engine && info.setting!=.Machine {continue}
        defaults:[INSPECTOR_COMPONENT_BYTES]u8
        under:=settings_defaults(s,&info,&defaults)
        if under!=nil && mem.compare_ptrs(under,setting_data(s,index),info.info.size)!=0 {return true}
    }
    return false
}

// Every setting of the layer the dialog edits back to the layers under it: its file keeps none.
@(private)
settings_reset :: proc(s:^Session) {
    for &info,index in s.info.storages {
        if info.setting==.None || s.settings_layer==.Engine && info.setting!=.Machine {continue}
        defaults:[INSPECTOR_COMPONENT_BYTES]u8
        if under:=settings_defaults(s,&info,&defaults);under!=nil {setting_write(s,index,0,under[:info.info.size])}
    }
    settings_save(s,s.settings_layer)
}

// The size of the dialog in a window of ctx.size, and the width of the fields of its cards.
@(private)
settings_size :: proc(ctx:^ui.Context) -> [2]f32 {
    margin:=2*ui.metric(ctx,"margin")
    return {min(SETTINGS_SIZE.x,ctx.size.x-margin),min(SETTINGS_SIZE.y,ctx.size.y-margin)}
}
@(private)
settings_fields_width :: proc(ctx:^ui.Context) -> f32 {return max(settings_size(ctx).x-SETTINGS_NAV-60,0)}

@(private)
settings_modal :: proc(s:^Session) {
    g:=s.gui
    ctx:=g.ctx
    d:=&s.settings_dialog
    if s.settings_engine==nil {settings_engine_load(s)}
    // The dialog edits the project; the settings of the machine are the Graphics popup's and the preferences'.
    if s.settings_layer==.Engine {settings_layer_set(s,.Project)}
    closed:=false
    defer if closed {g.modal,d.input.listen=.None,{}}
    size:=settings_size(ctx)
    needle:=strings.trim_space(string(d.search[:d.search_length]))
    categories:=settings_categories(s)
    shown:=-1
    for category,i in categories {
        if category.storage==d.current {shown=i}
    }
    if shown<0 && len(categories)>0 {
        shown=0
        d.current,d.scroll,d.jump,d.glide_at=categories[0].storage,0,-1,0
    }
    if d.input.listen.active {input_listen_poll(s)}
    if ui.modal(ctx,shell_id(g,"settings"),{width=size.x,padding=-1,close=&closed,own_cross=true,fill=ui.tone(ctx,"panel")}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(size.y)}) {
            settings_nav(s,categories,shown,needle,size.y)
            if ui.box(ctx,{width=ui.fixed(1),height=ui.GROW,fill=ui.tone(ctx,"border")}) {}
            if ui.box(ctx,{width=ui.GROW,height=ui.GROW,direction=.Column}) {
                if ui.box(ctx,{width=ui.GROW,height=ui.fixed(57),padding={20,0,14,0},gap=10,align_y=.Center}) {
                    ui.label(ctx,shown>=0?categories[shown].name:"No results",ui.metric(ctx,"font_heading"),ui.tone(ctx,"text"),0,font=ui.FONT_SEMIBOLD)
                    search:=shell_id(g,"settings_search")
                    if ui.box(ctx,{width=ui.fixed(220),height=ui.fixed(ui.metric(ctx,"control")),padding={9,0,4,0},gap=6,align_y=.Center,fill=ui.tone(ctx,"well"),stroke=ctx.edit.id==search?ui.tone(ctx,"accent"):ui.tone(ctx,"well_stroke"),radius=ui.metric(ctx,"radius_control")}) {
                        ui.icon(ctx,ui.icon_user(u8(User_Icon.Search)),ui.tone(ctx,"text_muted"),13)
                        if ui.text_field(ctx,search,d.search[:],&d.search_length,{placeholder="Search settings",live=true,keep_caret=true,height=ui.metric(ctx,"control"),text={size=ui.metric(ctx,"font")},bare=true}).changed {d.scroll,d.glide_at=0,0}
                        if d.search_length>0 && ui.button(ctx,shell_id(g,"settings_search_clear"),{icon=.Cross,icon_size=10,icon_color=ui.tone(ctx,"text_muted"),variant="ghost",width=20,height=20}).clicked {d.search_length,d.scroll,d.glide_at=0,0,0}
                    }
                    if ui.button(ctx,shell_id(g,"settings_close"),{icon=.Cross,icon_size=12,icon_color=ui.tone(ctx,"text_muted"),variant="ghost",width=25,height=ui.metric(ctx,"control")}).clicked {closed=true}
                }
                if ui.box(ctx,{width=ui.GROW,height=ui.fixed(1),fill=ui.tone(ctx,"border")}) {}
                if shown<0 {
                    if ui.box(ctx,{width=ui.GROW,height=ui.GROW,padding={18,54,18,0},align_x=.Center}) {
                        ui.label(ctx,fmt.tprintf("No setting matches \"%s\".",needle),ui.metric(ctx,"font"),ui.tone(ctx,"text_muted"))
                    }
                } else {
                    settings_cards(s,categories[shown],needle,size.y-58)
                }
            }
        }
    }
}

// The list of the categories: the name of the dialog and the project, a
// title per group and, under a category unfolded, its sections.
@(private)
settings_nav :: proc(s:^Session,categories:[]Settings_Category,shown:int,needle:string,height:f32) {
    g:=s.gui
    ctx:=g.ctx
    d:=&s.settings_dialog
    unfolded :: proc(d:^Settings_Dialog,c:Settings_Category,needle:string) -> bool {
        slot:=settings_fold_slot(c.storage)
        return len(c.sections)>1 && (needle!="" || slot>=0 && slot<len(d.unfolded) && d.unfolded[slot])
    }
    any_open:=false
    foldable:=false
    for c in categories {
        foldable|=len(c.sections)>1
        any_open|=unfolded(d,c,needle)
    }
    if ui.box(ctx,{width=ui.fixed(SETTINGS_NAV),height=ui.GROW,direction=.Column,padding={10,14,10,11},gap=4}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(ui.metric(ctx,"control")+4),padding={5,0,0,0},gap=8,align_y=.Center}) {
            if ui.box(ctx,{width=ui.fixed(28),height=ui.fixed(28),fill=ui.tone(ctx,"accent"),radius=ui.metric(ctx,"radius_popup"),align_x=.Center,align_y=.Center}) {ui.icon(ctx,ui.icon_user(u8(User_Icon.Gear)),ui.tone(ctx,"on_accent"),15)}
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column}) {
                ui.label(ctx,"Settings",ui.metric(ctx,"font"),ui.tone(ctx,"text"),0,font=ui.FONT_SEMIBOLD)
                ui.label(ctx,project_name(s),ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted"),0,fade=true)
            }
            if ui.button(ctx,shell_id(g,"settings_unfold"),{icon=ui.icon_user(u8(any_open?User_Icon.Collapse:User_Icon.Expand)),icon_size=13,icon_color=ui.tone(ctx,"text_muted"),variant="ghost",width=25,height=ui.metric(ctx,"control"),disabled=!foldable || needle!=""}).clicked {
                for c in categories {
                    if slot:=settings_fold_slot(c.storage);slot>=0 && slot<len(d.unfolded) {d.unfolded[slot]=!any_open}
                }
            }
        }
        // The bar of the scroll goes in its own gutter at the right, over no item.
        if ui.scroll_area(ctx,shell_id(g,"settings_nav"),&d.nav_scroll,{height=ui.GROW,padding={0,6,10,0},gap=2,fade=ui.tone(ctx,"panel")}) {
            group:=""
            row:=ui.metric(ctx,"control")
            for c,i in categories {
                // A group opens with its name in caption type, with room above it.
                if c.group!=group {
                    group=c.group
                    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,padding={9,i==0?2:SETTINGS_GROUP_SPACE,0,4}}) {
                        ui.text(ctx,strings.to_upper(group,context.temp_allocator),kit.caption_style(ctx),ui.GROW,ui.fixed(ui.metric(ctx,"font_caption")+6))
                    }
                }
                open:=unfolded(d,c,needle)
                current:=i==shown
                ui.box_begin(ctx,{width=ui.GROW,height=ui.FIT,padding={SETTINGS_CATEGORY_INDENT,0,0,0},direction=.Column,gap=1})
                // The row shows the category; only its arrow folds it.
                id:=shell_id(g,"settings_category",i+1)
                it:=ui.interact(ctx,id,{.Focusable})
                if ui.box(ctx,{id=id,width=ui.GROW,height=ui.fixed(row),padding={9,0,2,0},align_y=.Center,fill=current?ui.tone(ctx,"accent_soft"):it.hot?ui.tone(ctx,"field_hover"):ui.Color{},radius=ui.metric(ctx,"radius_control")}) {
                    ui.label(ctx,c.name,ui.metric(ctx,"font"),ui.tone(ctx,"text" if current || it.hot else "text_body"),0,font=current?ui.FONT_MEDIUM:ui.FONT_REGULAR,fade=true)
                    if len(c.sections)>1 {
                        side:=row-4
                        if ui.button(ctx,shell_id(g,"settings_fold",i+1),{icon=open?.Chevron_Down:.Chevron_Right,icon_size=11,icon_color=ui.tone(ctx,"text_muted"),variant="ghost",width=side,height=side,center=true,disabled=needle!=""}).clicked {
                            if slot:=settings_fold_slot(c.storage);slot>=0 && slot<len(d.unfolded) {d.unfolded[slot]=!d.unfolded[slot]}
                        }
                    }
                }
                if it.clicked && d.current!=c.storage {d.current,d.scroll,d.jump,d.glide_at=c.storage,0,-1,0}
                // Its sections go further in, smaller and dimmer, and are never
                // the one selected: one glides its card to the top.
                if open {
                    for _,k in c.sections {
                        sub:=shell_id(g,"settings_section",(i+1)*64+k)
                        on:=ui.interact(ctx,sub,{.Focusable})
                        if ui.box(ctx,{id=sub,width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),padding={9+SETTINGS_SECTION_INDENT,0,4,0},align_y=.Center,fill=on.hot?ui.tone(ctx,"field_hover"):ui.Color{},radius=ui.metric(ctx,"radius_control")}) {
                            ui.label(ctx,settings_section_title(s,c,k),ui.metric(ctx,"font_small"),on.hot?ui.tone(ctx,"text"):ui.tone(ctx,"text_muted"),0,fade=true)
                        }
                        if on.clicked {
                            if d.current!=c.storage {d.current,d.scroll=c.storage,0}
                            d.jump,d.glide=k,true
                        }
                    }
                }
                ui.box_end(ctx,{})
            }
        }
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(1),fill=ui.tone(ctx,"border")}) {}
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(ui.metric(ctx,"control")),padding={6,0,0,0},align_y=.Center}) {
            changed:=(s.settings_layer!=.Project || collab_can_configure(s)) && settings_changed(s)
            appearance:=ui.Node_Style{text={size=ui.metric(ctx,"font_label"),color=changed?ui.tone(ctx,"accent_hover"):ui.tone(ctx,"text_faint")}}
            reset,confirm:=shell_id(g,"settings_reset"),shell_id(g,"settings_reset_confirm")
            if ui.button(ctx,reset,{label="Reset to default",width=0,height=ui.metric(ctx,"row"),size=ui.metric(ctx,"font_label"),padding=0,disabled=!changed,look=&appearance}).clicked {
                anchor,_:=ui.widget_rect(ctx,reset)
                ui.popup_open(ctx,confirm,anchor)
            }
            // What it undoes cannot be got back: it asks first.
            if ui.popup(ctx,confirm,{width=280,padding=12,gap=8}) {
                ui.label(ctx,"Reset to default?",ui.metric(ctx,"font"),ui.tone(ctx,"text"),font=ui.FONT_SEMIBOLD)
                ui.text(ctx,"Every setting of the project goes back to those of the engine and the code.",ui.prose(ctx,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted")))
                if ui.box(ctx,{width=ui.GROW,height=ui.fixed(ui.metric(ctx,"control")),gap=8,align_x=.End,align_y=.Center}) {
                    if ui.button(ctx,shell_id(g,"settings_reset_cancel"),{label="Cancel",variant="field",width=84,height=ui.metric(ctx,"control"),center=true}).clicked {ui.popup_close(ctx,confirm)}
                    if ui.button(ctx,shell_id(g,"settings_reset_yes"),{label="Reset",variant="accent",width=84,height=ui.metric(ctx,"control"),center=true}).clicked {
                        settings_reset(s)
                        ui.popup_close(ctx,confirm)
                    }
                }
            }
        }
    }
}

// The id of the card k of a category, the same wherever it is built: the
// list finds it to bring it to the top, and its fold is its own.
@(private)
settings_card_id :: proc(s:^Session,category,k:int) -> ui.Id {
    return ui.id_derive(s.gui.ctx,shell_id(s.gui,"settings_cards"),"card",(category+8)*256+k+1)
}

// The sections of the category shown, a card each.
@(private)
settings_cards :: proc(s:^Session,category:Settings_Category,needle:string,height:f32) {
    g:=s.gui
    ctx:=g.ctx
    d:=&s.settings_dialog
    area:=shell_id(g,"settings_cards")
    // The card asked for comes to the top as far as the area scrolls, once the
    // cards of its category are laid out; one they do not have is dropped.
    if view,found:=ui.widget_rect(ctx,area);found && d.jump>=0 && category.storage==d.current {
        content,_:=ui.widget_rect(ctx,ui.id_derive(ctx,area,"content"))
        laid:=false
        for k in 0..<len(category.sections) {
            card_rect,placed:=ui.widget_rect(ctx,settings_card_id(s,category.storage,k))
            laid|=placed
            if !placed || k!=d.jump {continue}
            to:=clamp(d.scroll.y+card_rect.y-view.y-14,0,max(content.h-view.h,0))
            if d.glide {d.glide_at,d.glide_from,d.glide_to=max(ctx.time,1e-6),d.scroll.y,to} else {d.scroll.y=to}
        }
        if laid {d.jump=-1}
    }
    if d.glide_at>0 {
        t:=clamp(f32((ctx.time-d.glide_at)/SETTINGS_GLIDE),0,1)
        d.scroll.y=d.glide_from+(d.glide_to-d.glide_from)*(1-(1-t)*(1-t)*(1-t))
        if t>=1 {d.glide_at=0} else {ui.redraw_at(ctx,ctx.time)}
    }
    // The bands of the sections reach both edges; their rows are set in.
    if ui.scroll_area(ctx,area,&d.scroll,{height=ui.fixed(height),padding={0,14,0,18},gap=10,fade=ui.tone(ctx,"panel")}) {
        // The fields read at the size of the rest of the dialog, with the room
        // it has for the column of labels.
        small:=ui.metric_set(ctx,"font_small",ui.metric(ctx,"font"))
        labels:=ui.metric_set(ctx,"label_width",min(settings_fields_width(ctx)*0.3,SETTINGS_LABEL_WIDTH))
        defer {ui.metric_set(ctx,"font_small",small);ui.metric_set(ctx,"label_width",labels)}
        if category.storage==SETTINGS_CATEGORY_EDITOR {
            if section_card(s,settings_card_id(s,category.storage,0),"Panels") {settings_panels_card(s)}
            return
        }
        if s.settings_layer==.Project && !collab_can_configure(s) {
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,padding={18,0,18,0}}) {
                ui.label(ctx,COLLAB_FIXED_SETTINGS,ui.metric(ctx,"font"),ui.tone(ctx,"text_muted"))
            }
            return
        }
        if category.storage==SETTINGS_CATEGORY_PLUGINS {
            if section_card(s,settings_card_id(s,category.storage,0),"") {settings_plugins_rows(s,needle)}
            return
        }
        if category.storage==SETTINGS_CATEGORY_PROJECT {
            for title,k in category.sections {
                if section_card(s,settings_card_id(s,category.storage,k),title) {settings_project_card(s,title,needle,needle=="" || base.contains_fold(category.name,needle))}
            }
            return
        }
        if category.storage==SETTINGS_CATEGORY_INPUT {
            input_settings_cards(s,needle)
            return
        }
        w:=edited_world(s)
        grouped:=settings_grouped(category)
        // The name of the category is the title of the dialog: a card says only the title of its section.
        for title,k in category.sections {
            storage:=category.storages[k]
            info:=&s.info.storages[storage]
            every:=needle=="" || base.contains_fold(category.name,needle) || base.contains_fold(settings_storage_name(info),needle)
            if section_card(s,settings_card_id(s,category.storage,k),settings_section_title(s,category,k) if grouped || title!="" else "") {
                // The ids of the rows are those of their setting: two of a category do not share them.
                ui.id_push(ctx,ui.id(ctx,info.name))
                defer ui.id_pop(ctx)
                defaults:[INSPECTOR_COMPONENT_BYTES]u8
                c:=setting_inspect(s,w,storage,&defaults)
                if c.schema==nil {continue}
                c.width,c.sections,c.section,c.ruled=settings_fields_width(ctx),true,title,true
                if !every && !base.contains_fold(title,needle) {c.needle=needle}
                fields_rows(&c,c.of,0,0,"")
                // The fields tagged advanced go last, under a fold that starts closed.
                if plain,advanced:=settings_section_fields(s,info.info,title,c.needle);advanced {
                    if plain {
                        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(1),fill=ui.tone(ctx,"row_rule")}) {}
                    }
                    key:=base.hash_combine(base.hash_combine(u64(c.index),base.hash64(transmute([]u8)title)),0x616476616e636564)
                    if fold_section(s,ui.id(ctx,"settings_advanced",k+1),key,ADVANCED_SECTION,folded=true,searching=needle!="") {
                        fold_band_begin(s)
                        c.advanced=true
                        fields_rows(&c,c.of,0,0,"")
                        fold_band_end(s)
                    }
                }
            }
        }
    }
}

// The name of the project, as its folder.
@(private)
project_name :: proc(s:^Session) -> string {
    root:=strings.trim_right(s.project_root,"/\\")
    if slash:=strings.last_index_any(root,"/\\");slash>=0 {return root[slash+1:]}
    return root
}

// ---------------------------------------------------------------- API

API_SECTIONS :: 32 // how many sections, areas or actions a get names

Api_Settings_Get_Params :: struct {
    sections:[API_SECTIONS][64]u8 `mirai:"text,optional,label=Only these sections, by the names settings gives them; none: every section"`,
}

Api_Settings :: struct {
    machine:[]string `mirai:"optional,label=The settings of the machine: the only ones the file of the engine holds; only without sections"`,
    settings:serial.Json `mirai:"label=Every value in effect: a section per setting with its fields"`,
    engine:serial.Json `mirai:"label=The sections and fields the file of the engine sets over the values of the code"`,
    project:serial.Json `mirai:"label=The sections and fields the file of the project sets over the engine and the code"`,
}

Api_Settings_Set_Params_Graphics_Preset :: enum u8 {Low,Medium,High,Ultra}
Api_Settings_Set_Params_Layer :: enum u8 {project,engine}
Api_Settings_Set_Params :: struct {
    graphics_preset:Api_Settings_Set_Params_Graphics_Preset `mirai:"optional,label=Sets every field of the quality of Graphics_Settings as that preset of the Graphics popup does, before what settings says"`,
    layer:Api_Settings_Set_Params_Layer `mirai:"optional,label=project, the default, may set any setting; engine holds only the settings of the machine (machine in settings.get), which every project follows in what it does not set"`,
    settings:serial.Json `mirai:"optional,label={'<Section>': {'<field>': value}}: an object of sections, each with the fields to change"`,
}

@(private)
settings_api_register :: proc(s:^Session,st:^Api_State) {
    api_register(s,st,{name="settings.get",summary="The settings of the engine, the active plugins and the game: the values in effect and what the file of each layer sets over the layers under it.",params=type_info_of(Api_Settings_Get_Params),result=type_info_of(Api_Settings),flags={.Read_Only},run=api_settings_get})
    api_register(s,st,{name="settings.set",params=type_info_of(Api_Settings_Set_Params),summary="Changes settings in a layer, whose file keeps what differs from the layers under it; the edited World and the games that play take the result at once and it answers with the sections changed.",result=type_info_of(Api_Settings),run=api_settings_set})
}

@(private)
api_settings_get :: proc(s:^Session,call:^api.Call) {
    keep,named:=api_sections_kept(call,api.call_params(call,Api_Settings_Get_Params).sections[:],settings_all(s),"setting")
    if named {api_settings_write(s,call,keep)}
}

// The settings each mask entry keeps of a list: every one with no mask.
@(private)
settings_kept :: proc(list:[]project.Setting,keep:[]bool) -> []project.Setting {
    if keep==nil {return list}
    kept:=make([dynamic]project.Setting,context.temp_allocator)
    for setting,i in list {
        if keep[i] {append(&kept,setting)}
    }
    return kept[:]
}

// The sections a get of settings or preferences names, as a mask over list:
// nil for every section. False after failing the call.
@(private)
api_sections_kept :: proc(call:^api.Call,given:[][64]u8,list:[]project.Setting,what:string) -> (keep:[]bool,named:bool) {
    for &name in given {
        wanted:=base.text_get(name[:])
        if wanted=="" {continue}
        if keep==nil {keep=make([]bool,len(list),context.temp_allocator)}
        found:=false
        for setting,i in list {
            if setting.name==wanted {keep[i],found=true,true}
        }
        if !found {
            names:=make([dynamic]string,context.temp_allocator)
            for setting in list {append(&names,setting.name)}
            api.call_failf(call,api.INVALID_PARAMS,"%s is not a %s: they are %s",wanted,what,strings.join(names[:],", ",context.temp_allocator))
            return
        }
    }
    return keep,true
}

// The mask of a change: the sections of its text.
@(private)
settings_touched :: proc(list:[]project.Setting,sections:string,also:="") -> []bool {
    keep:=make([]bool,len(list),context.temp_allocator)
    for setting,i in list {keep[i]=also!="" && setting.name==also}
    for name in settings_section_names(sections) {
        for setting,i in list {
            if setting.name==name {keep[i]=true}
        }
    }
    return keep
}

// The answer of settings.get for the sections of a mask (nil: all), and of
// settings.set for those it changed.
@(private)
api_settings_write :: proc(s:^Session,call:^api.Call,keep:[]bool) {
    current:=settings_all(s)
    code:=project.settings_clone(current,context.temp_allocator)
    engine:=project.settings_clone(current,context.temp_allocator)
    if len(code)!=len(current) || len(engine)!=len(current) {
        api.call_fail(call,api.SERVER_ERROR,"There is no memory to read the settings")
        return
    }
    project.settings_default(code)
    if error,layer:=settings_layers_read(s,engine,{.Engine});error.code!=.None {
        api.call_fail(call,api.SERVER_ERROR,settings_error_text(s,error,layer))
        return
    }
    r:=api.call_result(call,Api_Settings)
    if keep==nil {
        machine:=make([dynamic]string,call.allocator)
        for info in s.info.storages {
            if info.setting==.Machine {append(&machine,info.name)}
        }
        r.machine=machine[:]
    }
    shown,under,top:=settings_kept(current,keep),settings_kept(engine,keep),settings_kept(code,keep)
    r.settings=serial.Json(strings.trim_space(project.settings_text(shown,{},{},call.allocator)))
    r.engine=serial.Json(strings.trim_space(project.settings_text(under,top,{},call.allocator)))
    r.project=serial.Json(strings.trim_space(project.settings_text(shown,under,{},call.allocator)))
}

// The names of the sections of an object of settings, as far as it reads.
@(private)
settings_section_names :: proc(text:string) -> []string {
    names:=make([dynamic]string,context.temp_allocator)
    r:serial.Text_Reader
    serial.text_reader_init(&r,text,context.temp_allocator)
    defer serial.text_reader_destroy(&r)
    if !serial.text_accept(&r,'{') || serial.text_accept(&r,'}') {return names[:]}
    for {
        name,named:=serial.text_string(&r)
        if !named || !serial.text_expect(&r,':') {break}
        append(&names,strings.clone(name,context.temp_allocator))
        if !serial.text_skip(&r) || !serial.text_accept(&r,',') {break}
    }
    return names[:]
}

// Read into copies of the layer and checked against the fields of each type:
// a change that fails leaves every setting as it was.
@(private)
api_settings_set :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Settings_Set_Params)
    layer:=project.Settings_Layer.Engine if p.layer==.engine else .Project
    if layer==.Project && !collab_can_configure(s) {api.call_fail(call,api.SERVER_ERROR,COLLAB_FIXED_SETTINGS);return}
    sections:=string(p.settings)
    preset:=api.call_given(call,"graphics_preset")?fmt.tprint(p.graphics_preset):""
    if sections=="" && preset=="" {
        api.call_fail(call,api.INVALID_PARAMS,`settings is missing: give {"settings": {"<Section>": {"<field>": value}}} or graphics_preset`)
        return
    }
    if layer==.Engine && s.engine_root=="" {
        api.call_fail(call,api.INVALID_PARAMS,"The root of the engine is not known: only the project layer can be written")
        return
    }
    current:=settings_all(s)
    next:=project.settings_clone(current,context.temp_allocator)
    if len(next)!=len(current) {
        api.call_fail(call,api.SERVER_ERROR,"There is no memory to read the settings")
        return
    }
    if layer==.Engine {
        for name in settings_section_names(sections) {
            machine:=false
            for info in s.info.storages {
                if info.name==name && info.setting==.Machine {machine=true;break}
            }
            if !machine {
                held:=settings_machine_names(s)
                api.call_failf(call,api.INVALID_PARAMS,`%s is not a setting of this machine: the engine layer holds only %s; set it with "layer": "project"`,name,held!=""?held:"the settings of the machine, and this project has none")
                return
            }
        }
        if error,failed:=settings_layers_read(s,next,{.Engine});error.code!=.None {
            api.call_fail(call,api.SERVER_ERROR,settings_error_text(s,error,failed))
            return
        }
    }
    for name in settings_section_names(sections) {
        known:=false
        for setting in next {
            if setting.name==name {known=true;break}
        }
        if known {continue}
        names:=make([dynamic]string,context.temp_allocator)
        for setting in next {append(&names,setting.name)}
        api.call_failf(call,api.INVALID_PARAMS,"%s is not a setting of the project: they are %s",name,strings.join(names[:],", ",context.temp_allocator))
        return
    }
    if preset!="" {
        if layer==.Engine && !strings.contains(settings_machine_names(s),"Graphics_Settings") {
            api.call_fail(call,api.INVALID_PARAMS,`Graphics_Settings is not a setting of this machine: set it with "layer": "project"`)
            return
        }
        if problem:=settings_graphics_preset(next,preset);problem!="" {
            api.call_fail(call,api.INVALID_PARAMS,problem)
            return
        }
    }
    if sections!="" {
        graphics:=settings_graphics(next)
        before:erender.Graphics_Settings
        if graphics!=nil {before=graphics^}
        if error:=project.settings_parse(sections,next,strict=true);error.code!=.None {
            api.call_failf(call,api.INVALID_PARAMS,"settings: %s at line %d, column %d",error.detail,error.line,error.column)
            return
        }
        if graphics!=nil {erender.graphics_pacing_settle(graphics,before)}
    }
    for setting in next {
        if problem:=setting_problem(s,setting.info,setting.value);problem!="" {
            api.call_failf(call,api.INVALID_PARAMS,"%s: %s",setting.name,problem)
            return
        }
        schema:serial.Schema
        serial.schema_init(&schema,context.temp_allocator)
        type,_:=serial.schema_add_type_info(&schema,setting.info)
        check,valid:=api.value_check(&schema,type,([^]u8)(setting.value)[:setting.info.size],setting.name,context.temp_allocator)
        serial.schema_destroy(&schema)
        if !valid {
            api.call_fail(call,api.INVALID_PARAMS,check)
            return
        }
    }
    if layer==.Project {
        for setting,i in next {mem.copy(current[i].value,setting.value,setting.info.size)}
        next=current
    }
    if message:=settings_store(s,next,layer);message!="" {
        api.call_fail(call,api.SERVER_ERROR,message)
        return
    }
    if layer==.Engine {
        for setting in next {
            if value:=setting_engine_value(s,setting.name);value!=nil {mem.copy(value,setting.value,setting.info.size)}
        }
    }
    touched:=settings_touched(settings_all(s),sections,preset!=""?"Graphics_Settings":"")
    settings_runs_take(s,touched)
    api_settings_write(s,call,touched)
}

// The sections settings.set changed, in the games that play: each run holds
// its own copy of the settings of the World, and the edited World already has
// the new values. keep is settings_touched over settings_all.
@(private)
settings_runs_take :: proc(s:^Session,keep:[]bool) {
    list:=settings_all(s)
    for &r in s.runs {
        if r.world==nil {continue}
        for setting,i in list {
            if !keep[i] {continue}
            for info,index in s.info.storages {
                if info.name==setting.name && info.setting!=.None {
                    mem.copy(core.world_storage_at(core.world_ref(r.world,s.info),index),rawptr(uintptr(s.edit_world)+info.offset),info.info.size)
                }
            }
        }
    }
}
