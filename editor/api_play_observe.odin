package editor

import "base:runtime"
import "core:fmt"
import "core:reflect"
import "core:strings"
import "mirai:host/uitree"
import mixer "mirai:audio"
import "mirai:core"
import "mirai:editor/api"
import eaudio "mirai:engine/audio"
import egui "mirai:engine/gui"
import input "mirai:engine/input"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:ui"

// What an agent observes of the game of the caller besides its world: the UI
// of the game as its last frame built it (play.ui) and the voices its sources
// play (play.audio). Both read the run of the caller and change nothing.

Api_Play_Ui_Params :: struct {
    player:int `mirai:"optional,min=0,max=3,label=The run of that player of a game a turn plays on the network"`,
    detail:bool `mirai:"optional,label=Include clipping and hit tests and the live style rules and values of each node"`,
    node:string `mirai:"optional,label=Exact expanded node name. Implies detail"`,
    all:bool `mirai:"optional,label=Also the interfaces the last frame did not build and the nodes it did not show; without it only what shows and can be clicked"`,
}

Api_Play_Ui :: struct {
    dropped_widgets:u64 `mirai:"optional,label=World widgets dropped across surfaces"`,
    problems:[]Api_Play_Ui_Problem `mirai:"optional,label=Outstanding gui reports for this run"`,
    contexts:[]Api_Play_Ui_Context `mirai:"label=The window and the part of each local player that showed interfaces"`,
    interfaces:[]Api_Play_Ui_Interface `mirai:"label=Each context from the bottom up: screens by order then World_Widgets"`,
}
Api_Play_Ui_Problem :: struct {entity:core.Entity,code,message:string,count:u64}
Api_Play_Ui_Drop :: struct {counter:string,count:u32}
Api_Play_Ui_Context :: struct {
    overflow:bool `mirai:"optional,label=A capacity was exceeded in the last frame"`,
    dropped:[]Api_Play_Ui_Drop `mirai:"optional,label=Nonzero counters since the context was created"`,
    player:int `mirai:"label=0: the window; n: the part of local player n"`,
    rect:[4]f32 `mirai:"label=Its part of the window in points: x y width height"`,
    scale:f32 `mirai:"label=Window points per layout unit"`,
    pointer_consumed:bool `mirai:"label=The pointer was over an interface or held by a widget"`,
    keyboard_consumed:bool `mirai:"label=A field or the navigation had the keyboard"`,
    hovered:Api_Play_Ui_Target `mirai:"optional,label=The deepest node under the pointer in the top interface"`,
    focused:Api_Play_Ui_Target `mirai:"optional,label=The node with the focus of navigation or a field being typed in"`,
}
Api_Play_Ui_Target :: struct {
    entity:core.Entity,
    row:int,
    name:string,
}
Api_Play_Ui_Kind :: enum u8 {UI_Screen,World_Widget}
Api_Play_Ui_Interface :: struct {
    entity:core.Entity `mirai:"label=The one with the UI_Screen or the World_Widget"`,
    id:base.Entity_Id `mirai:"optional,label=Its id in the scene; absent for one spawned while playing"`,
    kind:Api_Play_Ui_Kind,
    asset:base.Asset_Id,
    path:string `mirai:"label=Of the .ui under the assets folder"`,
    player:int `mirai:"label=The context it is built in"`,
    shown:bool `mirai:"label=The last frame built it and something of it shows"`,
    top:bool `mirai:"label=It takes the input of its player: the top screen that is not passive or the World_Widget the player points at"`,
    modal:bool `mirai:"label=A Modal on top: the seats it covers get no actions"`,
    nodes:[]Api_Play_Ui_Node `mirai:"optional,label=In pre-order; absent when the last frame did not build it"`,
}
Api_Play_Ui_Detail :: struct {
    clip,hit_rect:[4]f32,
    laid,clipped,overflow,visible:bool,
    opacity:f32,
    blocked_by:string `mirai:"optional,label=What prevents a click at the center of hit_rect"`,
    focus_blocked_by:string `mirai:"optional,label=What prevents navigation to this control"`,
    look:ui.Tree_Inspection,
}
Api_Play_Ui_Node :: struct {
    detail:Api_Play_Ui_Detail `mirai:"optional,label=Last frame geometry and style with current bindings and local state"`,
    row:int `mirai:"label=Of the node in the tree with its widgets expanded"`,
    parent:int `mirai:"label=The row of its container; -1: a root"`,
    name:string `mirai:"label=As the .ui names it; a node of a widget after its instance as in slot/icon; empty without one or when the file changed since it loaded"`,
    kind:ui.Node_Kind,
    shown:bool `mirai:"label=A copy of it showed in the last frame"`,
    hovered:bool `mirai:"label=The pointer was over a copy of it"`,
    focused:bool,
    disabled:bool `mirai:"label=By itself or by a container"`,
    rect:[4]f32 `mirai:"optional,label=Of a shown node of a screen: where the last frame laid it out in window points (x y width height) for the first element of the lists around it; play.step takes those points"`,
    text:string `mirai:"optional,label=The text it showed; absent when it shows none"`,
}

API_ONE_SHOTS :: 32 // the newest one-shot sounds play.audio gives by default

Api_Play_Audio_Params :: struct {
    player:int `mirai:"optional,min=0,max=3,label=The run of that player of a game a turn plays on the network"`,
    one_shots:int `mirai:"optional,min=0,max=512,clamp,label=How many of the newest one-shot sounds the requests of the game asked for to give"`,
}

Api_Play_Audio :: struct {
    voices:[]Api_Play_Audio_Voice `mirai:"label=One per Audio_Source that plays"`,
    listeners:[][3]f32 `mirai:"label=Where the game hears from in meters: its first Audio_Listeners with a place, at most 4, or else its View"`,
    one_shots:[]Api_Play_Audio_One_Shot `mirai:"label=The newest sounds the fixed ticks of the game asked audio.play for, oldest first, with what became of each"`,
    deduped:u64 `mirai:"label=Sounds a tick that ran again asked again and that did not play twice"`,
    stats:Api_Play_Audio_Stats `mirai:"label=Of the voices of this game"`,
    mixer:Api_Play_Audio_Mixer `mirai:"optional,label=The mixer of the editor that every game and the editor share; absent without one and then nothing plays"`,
}
Api_Play_Audio_One_Shot :: struct {
    tick:u64,
    sound:base.Asset_Id `mirai:"optional,label=A .sound or a .sound_set; absent for a path the assets do not have"`,
    path:string `mirai:"optional,label=Of the sound under the assets folder"`,
    entity:string `mirai:"optional,label=The handle of what played it; absent for none"`,
    position:[3]f32 `mirai:"optional,label=Of a placed one, in meters"`,
    distance:f32 `mirai:"optional,label=Meters from a placed one to the nearest listener"`,
    outcome:eaudio.One_Shot_Outcome,
}
Api_Play_Audio_Stats :: struct {
    started:u64 `mirai:"label=Voices its sources started"`,
    ended:u64 `mirai:"label=Of those the ones that ended without loop"`,
}
Api_Play_Audio_Mixer :: struct {
    voices_active,sounds:int,
    voices_played,voices_stolen,voices_rejected,commands_dropped,underruns,feeds_busy:u64,
    room_times:[mixer.BANDS]f32 `mirai:"label=s the room reverb rings for at each band, as measured (acoustics); 0: unmeasured"`,
    room_levels:[mixer.BANDS]f32 `mirai:"label=Energy of the tail of the room over the direct sound at 1 m, as measured; 0: unmeasured"`,
}
Api_Play_Audio_Voice :: struct {
    entity:core.Entity `mirai:"label=The one with the Audio_Source"`,
    id:base.Entity_Id `mirai:"optional,label=Its id in the scene; absent for one spawned while playing"`,
    name:string,
    sound:base.Asset_Id `mirai:"label=Of its Audio_Source: a .sound or a .sound_set"`,
    path:string `mirai:"label=Of the sound under the assets folder"`,
    bus:string,
    volume:f32 `mirai:"label=Linear gain the voice was given: that of its source by what its set drew; before its bus, its distance and what hides it"`,
    pitch:f32 `mirai:"label=Rate of playback the voice was given"`,
    pan:f32 `mirai:"optional,label=Of a voice that is not spatial"`,
    loop:bool,
    state:eaudio.Voice_State `mirai:"label=Playing on a voice of the mixer, virtual (out of the budget of voices or silent), fading out of the voice it lost, or its sound not loaded"`,
    effective_gain:f32 `mirai:"label=Linear gain at its nearest listener: volume, bus and distance, before what hides it; what ranks it for a voice"`,
    priority:u8 `mirai:"label=Of its Audio_Source: the higher keep their voices before the louder"`,
    layers:int `mirai:"label=Voices it plays on at once: the sounds of a Layered set, else 1"`,
    parameters:[eaudio.PARAMETERS]f32 `mirai:"label=Where the parameters of its set are now, on their way to those of its source"`,
    spatial:bool,
    position:[3]f32 `mirai:"optional,label=Of a spatial voice: where it was placed last in meters"`,
    distance:f32 `mirai:"optional,label=Of a spatial voice: meters to its nearest listener"`,
    occlusion:f32 `mirai:"optional,label=Of a spatial voice: how hidden it was told it is, 0 in sight to 1 hidden"`,
    transmission:[3]f32 `mirai:"optional,label=Of a spatial voice: the part of its lows, mids and highs what hides it lets through"`,
    reverb:f32 `mirai:"label=Share of it sent to the reverb"`,
}

@(private)
play_observe_api_register :: proc(s:^Session,st:^Api_State) {
    api_register(s,st,{name="play.ui",summary="The live tree of the UI of the game of the caller as its last frame built it: each interface with its nodes and where they are in the window, and what has the hover and the focus. Use detail or node for clips, input blockers, matching rules and live bindings.",params=type_info_of(Api_Play_Ui_Params),result=type_info_of(Api_Play_Ui),flags={.Read_Only},run=api_play_ui})
    audio_defaults:=Api_Play_Audio_Params{one_shots=API_ONE_SHOTS}
    api_register(s,st,{name="play.audio",summary="The voices the sources of the game of the caller play: sound, bus, gain, pitch, place, distance and state of each (playing, virtual, fading or unloaded), where its listeners are, the newest one-shot sounds of its fixed ticks with what became of each (played, culled by distance, refused by the mixer or missing), how many a tick that ran again did not play twice, and the counters of its voices and of the mixer.",params=type_info_of(Api_Play_Audio_Params),result=type_info_of(Api_Play_Audio),defaults=&audio_defaults,flags={.Read_Only},run=api_play_audio})
}

@(private)
api_play_ui :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Play_Ui_Params)
    r,_:=api_play_run(s,call,p.player)
    if r==nil {api_no_game(call);return}
    // The names come from the files of the interfaces, which can be larger than the scratch of a request.
    view:=Play_Ui_View{
        session=s,gui=host.app_world_storage(s.app,r.world,egui.Gui),world=core.world_ref(r.world,s.info),
        all=p.all,detail=p.detail || p.node!="",node=p.node,allocator=context.temp_allocator,
    }
    api.call_result(call,Api_Play_Ui)^=play_ui(&view)
}

@(private)
api_play_audio :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Play_Audio_Params)
    r,_:=api_play_run(s,call,p.player)
    if r==nil {api_no_game(call);return}
    heard:=Play_Audio_Heard{
        voices=host.app_world_storage(s.app,r.world,eaudio.Voices),played=host.app_world_storage(s.app,r.world,eaudio.Sounds_Played),
        world=core.world_ref(r.world,s.info),mixer=s.app.mixer,one_shots=p.one_shots,
    }
    api.call_result(call,Api_Play_Audio)^=play_audio(s,heard,call.allocator)
}

// The id of an entity of the game in the scene, when it has one.
@(private)
play_entity_id :: proc(w:core.World_Ref,e:core.Entity) -> base.Entity_Id {
    if w.data==nil || w.info==nil {return 0}
    return api_entity_id(w,e)
}

// ---------------------------------------------------------------- ui

@(private)
Play_Ui_View :: struct {
    session:^Session,
    gui:^egui.Gui,
    world:core.World_Ref,
    all,detail:bool,
    node:string,
    allocator:runtime.Allocator, // what the names read from the files live in
    names:[dynamic]Play_Ui_Names,
}

@(private)
Play_Ui_Names :: struct {
    asset:base.Asset_Id,
    tree:^ui.Widget_Tree,
    names:[]string,
}

// A node of an interface the last frame built.
@(private)
Play_Ui_Target :: struct {
    entity:core.Entity,
    row:int,
    asset:base.Asset_Id,
    tree:^ui.Widget_Tree,
}

// Whether something can be pressed: what the pointer of a button activates.
@(private)
play_ui_pressable :: proc "contextless" (kind:ui.Node_Kind) -> bool {
    #partial switch kind {
    case .Button,.Checkbox,.Radio,.Dropdown,.Selector: return true
    }
    return false
}

Play_Ui_Button :: struct {
    row:int,
    name,text:string,
    rect:[4]f32, // in window points, as play.step takes them
    laid,shown,disabled:bool,
}

Play_Ui_Top :: struct {
    screen:string,
    entity:core.Entity,
    modal:bool,
    focused:string,
    buttons:[]Play_Ui_Button,
}

// The screen that takes the input of a player and what can be pressed on it;
// with hidden also what is not showing, whose nodes have no rect.
@(private)
play_ui_top :: proc(v:^Play_Ui_View,player:int,hidden:bool) -> (top:Play_Ui_Top,found:bool) {
    g:=v.gui
    if g==nil {return}
    s:=v.session
    for &entry in g.plan {
        if !entry.top || entry.world || entry.player!=player {continue}
        at:=play_ui_instance_of(g,entry.entity,entry.world,entry.player)
        if at<0 {continue}
        instance:=&g.instances[at]
        tree:=play_ui_tree(instance,entry.content)
        if tree==nil || !instance.shown {continue}
        top.screen,top.entity,top.modal=asset_path(s,instance.asset),instance.entity,instance.modal
        names:=play_ui_names(v,instance.asset,tree)
        ctx:=g.surfaces[entry.player].ctx if entry.player>=0 && entry.player<len(g.surfaces) else nil
        shown:=make([]bool,tree.node_count,v.allocator)
        disabled:=make([]bool,tree.node_count,v.allocator)
        buttons:=make([dynamic]Play_Ui_Button,v.allocator)
        for row in 0..<tree.node_count {
            state,_:=ui.tree_node_state(tree,&instance.instance,row)
            parent:=int(tree.nodes[row].parent)
            shown[row]=state.shown && (parent<0 || shown[parent])
            disabled[row]=state.disabled || parent>=0 && disabled[parent]
            name:=row<len(names)?names[row]:""
            if shown[row] && state.focused {top.focused=name}
            if !play_ui_pressable(tree.nodes[row].kind) || !shown[row] && !hidden {continue}
            button:=Play_Ui_Button{row=row,name=name,text=state.text,shown=shown[row],disabled=disabled[row]}
            if shown[row] && ctx!=nil {
                if r,laid:=egui.screen_node_rect(ctx,tree,&instance.instance,instance.entity,row);laid {button.rect,button.laid={r.x,r.y,r.w,r.h},true}
            }
            append(&buttons,button)
        }
        top.buttons=buttons[:]
        return top,true
    }
    return
}

// The context of the screen of the focused local player: 0 is the window, n
// the part of the player of slot n-1 when they share the screen.
@(private)
play_ui_focused_context :: proc(w:core.World_Ref,g:^egui.Gui) -> int {
    state:=core.world_storage_of(w,input.Seats)
    if state==nil || g==nil {return 0}
    split:=state.focus+1
    if split<len(g.surfaces) && g.surfaces[split].ctx!=nil && g.surfaces[split].shown {return split}
    return 0
}

// The screen on top of the focused player of a run and what can be pressed on
// it, as its last frame laid it out, in allocator; with hidden also what is
// not showing.
play_ui_screen :: proc(s:^Session,r:^Run,hidden:bool,allocator:runtime.Allocator) -> (top:Play_Ui_Top,found:bool) {
    g:=host.app_world_storage(s.app,r.world,egui.Gui)
    if g==nil {return}
    w:=run_ref(s,r)
    view:=Play_Ui_View{session=s,gui=g,world=w,allocator=allocator}
    return play_ui_top(&view,play_ui_focused_context(w,g),hidden)
}

@(private)
play_ui_problems :: proc(v:^Play_Ui_View) -> []Api_Play_Ui_Problem {
    if v.world.data!=nil {
        problems:=host.app_world_storage(v.session.app,v.world.data,core.Problems)
        reports:=make([dynamic]Api_Play_Ui_Problem,v.allocator)
        for &p in core.problems_list(problems) {
            code:=core.problem_code(&p)
            if strings.has_prefix(code,"gui.") {append(&reports,Api_Play_Ui_Problem{p.entity,code,core.problem_text(&p),p.count})}
        }
        return reports[:]
    }
    return nil
}

// The interfaces of a world as its last frame built them.
@(private)
play_ui :: proc(v:^Play_Ui_View) -> (r:Api_Play_Ui) {
    g:=v.gui
    if g!=nil {r.dropped_widgets=g.dropped_widgets}
    r.problems=play_ui_problems(v)
    if g==nil {return}
    contexts:=make([dynamic]Api_Play_Ui_Context,v.allocator)
    for &surface,player in g.surfaces {
        ctx:=surface.ctx
        if ctx==nil || !surface.shown && !v.all {continue}
        row:=Api_Play_Ui_Context{player=player,rect=surface.rect,scale=ctx.scale,pointer_consumed=surface.pointer,keyboard_consumed=surface.keyboard}
        row.overflow=ctx.drops!={}
        drops:=make([dynamic]Api_Play_Ui_Drop,v.allocator)
        for f in reflect.struct_fields_zipped(ui.Stats) {
            if !strings.has_prefix(f.name,"dropped_") || f.type.id!=u32 {continue}
            count:=(^u32)(uintptr(&ctx.stats)+f.offset)^
            if count!=0 {append(&drops,Api_Play_Ui_Drop{f.name,count})}
        }
        row.dropped=drops[:]
        hovered,focused:=play_ui_targets(g,player)
        if hovered.tree!=nil {row.hovered=play_ui_target(v,hovered)}
        if focused.tree!=nil {row.focused=play_ui_target(v,focused)}
        append(&contexts,row)
    }
    interfaces:=make([dynamic]Api_Play_Ui_Interface,v.allocator)
    listed:=make([]bool,len(g.instances),v.allocator)
    for &entry in g.plan {
        at:=play_ui_instance_of(g,entry.entity,entry.world,entry.player)
        if at<0 || listed[at] {continue}
        listed[at]=true
        instance:=&g.instances[at]
        if !instance.shown && !v.all {continue}
        screen:=play_ui_interface(v,instance,play_ui_tree(instance,entry.content),&entry)
        if v.node=="" || len(screen.nodes)>0 {append(&interfaces,screen)}
    }
    if v.all && v.node=="" {
        for &instance,at in g.instances {
            if !listed[at] {append(&interfaces,play_ui_interface(v,&instance,nil,nil))}
        }
    }
    r.contexts,r.interfaces=contexts[:],interfaces[:]
    return
}

// The instance of the UI_Screen of an entity, or of its World_Widget in a context; -1: none.
@(private)
play_ui_instance_of :: proc(g:^egui.Gui,e:core.Entity,world:bool,player:int) -> int {
    slot:=egui.instance_slot(world,player)
    for &instance,at in g.instances {
        if instance.entity==e && instance.slot==slot {return at}
    }
    return -1
}

Play_Ui_Issue :: struct {
    screen,name,code,reason:string,
    entity:core.Entity,
    row:int,
    kind:ui.Node_Kind,
    rect:[4]f32,
}

// The kinds of node that show something of their own, which an area of 0 hides; a container,
// a spacer or a prompt is empty by design when it holds nothing.
PLAY_UI_CONTENT :: ui.Node_Kinds{.Text,.Rich_Text,.Image,.Progress,.Button,.Checkbox,.Radio,.Slider,.Field,.Selector,.Dropdown,.Number,.View,.Particles,.Draw}

// Whether a node that shows was laid out with nothing to see of what it shows: its own content
// (text for a text) in a rectangle of no width or no height.
play_ui_node_collapsed :: proc "contextless" (kind:ui.Node_Kind,text:string,rect:[4]f32) -> bool {
    if kind not_in PLAY_UI_CONTENT || (kind==.Text || kind==.Rich_Text) && text=="" {return false}
    return !(rect[2]>0) || !(rect[3]>0)
}

@(private)
Play_Ui_Measure :: struct {
    id:ui.Id,
    size:[2]f32,
    rect:[4]f32,
    widget:ui.Widget_Inspection,
    text:string,
    detail:Api_Play_Ui_Detail,
    interactive,scroll,shown,disabled:bool,
    overlay:int, // innermost explicitly layered ancestor plus one
}

@(private)
play_ui_measure :: proc(v:^Play_Ui_View,instance:^egui.Instance,entry:^egui.Planned,tree:^ui.Widget_Tree,ctx:^ui.Context,names:[]string) -> []Play_Ui_Measure {
    rows:=make([]Play_Ui_Measure,tree.node_count,v.allocator)
    scale:=ctx.scale if ctx.scale>0 else 1
    surface:=v.gui.surfaces[entry.player].rect/scale
    scope:=egui.screen_scope(ctx,instance.entity)
    if entry.world {
        scale=1
        surface={0,0,entry.panel.size.x,entry.panel.size.y}
        scope=ui.id(ctx,"world",core.entity_index(instance.entity))
    }
    label :: proc(names:[]string,i:int) -> string {
        return names[i] if i<len(names) && names[i]!="" else fmt.tprintf("row %d",i)
    }
    modal,cover:=false,""
    if !entry.top {
        for &other in v.gui.plan {
            if other.player==entry.player && other.top && !other.world {
                modal=other.input==.Modal
                cover=fmt.tprintf("covered_by:screen-%x",u64(other.entity))
            }
        }
    }
    ui.id_push(ctx,scope)
    defer ui.id_pop(ctx)
    for &m,row in rows {m.id=ui.tree_node_element(ctx,tree,&instance.instance,row)}
    for &m,row in rows {
        node:=&tree.nodes[row]
        m.size={surface.z,surface.w}
        state,_:=ui.tree_node_state(tree,&instance.instance,row)
        m.shown,m.disabled,m.text=instance.shown && state.shown,state.disabled,state.text
        if node.float.layer!=0 || node.layout.z_order!=0 || node.kind==.Modal || node.kind==.Popup {m.overlay=row+1}
        if node.parent>=0 {
            parent:=&rows[node.parent]
            p:=&tree.nodes[node.parent]
            m.shown&&=parent.shown
            m.disabled||=parent.disabled
            m.scroll=parent.scroll || p.kind==.Scroll || p.kind==.List && p.clip
            if m.overlay==0 {m.overlay=parent.overlay}
        }
        if !m.shown {m.detail.clipped=true;continue}
        m.interactive=node.kind in ui.TREE_FOCUSABLE || .Draggable in node.flags || .Drop in node.flags
        w:=ui.widget_inspect(ctx,m.id,{surface.x,surface.y,surface.z,surface.w},m.interactive)
        if !w.tracked && node.parent>=0 && node.float.to==.None {
            parent:=&rows[node.parent].widget
            w.clip,w.opacity=parent.clip,parent.opacity
            if tree.nodes[node.parent].clip && parent.laid {w.clip=ui.rect_intersect(w.clip,parent.rect)}
            w.area=ui.rect_intersect(w.rect,w.clip)
        }
        m.widget=w
        d:=&m.detail
        d.laid=w.laid
        if !w.laid {d.clipped=true;continue}
        m.rect={w.rect.x*scale,w.rect.y*scale,w.rect.w*scale,w.rect.h*scale}
        d.clip={w.clip.x*scale,w.clip.y*scale,w.clip.w*scale,w.clip.h*scale}
        d.hit_rect={w.area.x*scale,w.area.y*scale,w.area.w*scale,w.area.h*scale}
        d.opacity=w.opacity
        d.clipped=w.area.w<=0 || w.area.h<=0
        d.visible=!d.clipped && d.opacity>0
        d.overflow=w.overflow || w.area.w+0.01<w.rect.w || w.area.h+0.01<w.rect.h
        if !m.interactive {continue}
        switch {
        case m.disabled || w.disabled: d.blocked_by="disabled"
        case modal || w.modal: d.blocked_by="behind_modal"
        case !entry.top: d.blocked_by="passive_screen" if cover=="" || !entry.world && entry.input==.Passive else cover
        case w.rect.w<=0 || w.rect.h<=0: d.blocked_by="zero_size"
        case d.clipped: d.blocked_by="clipped"
        case w.blocker!=0:
            blocker:=fmt.tprintf("widget-%x",u64(w.blocker))
            for &other,i in rows {if other.id==w.blocker {blocker=label(names,i);break}}
            d.blocked_by=fmt.tprintf("covered_by:%s",blocker)
        }
        if !entry.top || w.modal || !w.navigable || d.clipped && !w.scrolled {
            d.focus_blocked_by=d.blocked_by
            if d.focus_blocked_by=="" || w.blocker!=0 && !w.focusable && !m.disabled && entry.top && !w.modal {
                d.focus_blocked_by="unfocusable"
            }
        }
    }
    return rows
}

// The audit uses the same clipped areas as play.ui, without formatting styles or bindings.
play_ui_issues :: proc(s:^Session,r:^Run,allocator:runtime.Allocator) -> []Play_Ui_Issue {
    v:=Play_Ui_View{session=s,gui=host.app_world_storage(s.app,r.world,egui.Gui),world=run_ref(s,r),allocator=allocator}
    return play_ui_issues_of(&v)
}

@(private)
play_ui_issues_of :: proc(v:^Play_Ui_View) -> []Play_Ui_Issue {
    found:=make([dynamic]Play_Ui_Issue,v.allocator)
    g:=v.gui
    if g==nil {return nil}
    for &entry in g.plan {
        if entry.world || entry.hiding || entry.player<0 || entry.player>=len(g.surfaces) || g.surfaces[entry.player].ctx==nil {continue}
        at:=play_ui_instance_of(g,entry.entity,false,entry.player)
        if at<0 {continue}
        instance:=&g.instances[at]
        tree:=play_ui_tree(instance,entry.content)
        if tree==nil || !instance.shown {continue}
        names:=play_ui_names(v,instance.asset,tree)
        rows:=play_ui_measure(v,instance,&entry,tree,g.surfaces[entry.player].ctx,names)
        for &m,i in rows {
            if !m.shown || !m.widget.laid {continue}
            node:=&tree.nodes[i]
            issue:=Play_Ui_Issue{screen=asset_path(v.session,instance.asset),entity=entry.entity,row=i,
                name=names[i] if i<len(names) else "",kind=node.kind,rect=m.rect}
            if play_ui_node_collapsed(node.kind,m.text,m.rect) {
                issue.code,issue.reason="ui.node_collapsed","zero_size"
            } else if m.widget.overflow && (node.kind in ui.Node_Kinds{.Text,.Rich_Text,.Button}) ||
                !m.scroll && m.overlay==0 && !m.detail.clipped && m.detail.overflow && (node.kind==.Text || node.kind==.Rich_Text) {
                issue.code,issue.reason="ui.text_overflow","text exceeds the available lines or width"
            } else if m.interactive && !m.disabled && m.detail.clipped && !m.widget.scrolled && !m.scroll {
                issue.code,issue.reason="ui.control_clipped","clipped"
            } else if m.interactive && entry.top && !m.disabled && !m.widget.modal && m.widget.focusable && m.detail.focus_blocked_by!="" {
                issue.code,issue.reason="ui.focus_unreachable",m.detail.focus_blocked_by
            }
            if issue.code!="" {
                if m.widget.focusable && entry.top && !m.widget.modal && m.detail.focus_blocked_by!="" && issue.code!="ui.focus_unreachable" {
                    issue.reason=fmt.tprintf("%s, navigation cannot focus it",issue.reason)
                }
                append(&found,issue)
            }
            if !m.interactive || m.disabled || m.detail.clipped {continue}
            for &peer,j in rows[:i] {
                if !peer.interactive || peer.disabled || peer.detail.clipped || peer.overlay!=m.overlay || !peer.widget.laid ||
                   peer.widget.layer!=m.widget.layer || j+int(tree.nodes[j].subtree)>=i {continue}
                hit,overlaps:=ui.audit_overlap(m.widget.area,peer.widget.area)
                if !overlaps {continue}
                name:=names[j] if j<len(names) && names[j]!="" else fmt.tprintf("row %d",j)
                issue.code,issue.reason="ui.control_overlap",fmt.tprintf("overlaps %s by %.1fx%.1f layout units",name,hit.w,hit.h)
                append(&found,issue)
                break
            }
        }
    }
    return found[:]
}

// The tree an interface was built from, while the content planned for it is still that one.
@(private)
play_ui_tree :: proc(instance:^egui.Instance,content:^host.Content_Ui) -> ^ui.Widget_Tree {
    if content==nil || content.id!=instance.asset || content.generation!=instance.generation || instance.failed {return nil}
    return &content.tree
}

// The deepest shown node under the pointer in the last interface of a
// context that has one, and the one with the focus.
@(private)
play_ui_targets :: proc(g:^egui.Gui,player:int) -> (hovered,focused:Play_Ui_Target) {
    for &entry in g.plan {
        if entry.player!=player {continue}
        at:=play_ui_instance_of(g,entry.entity,entry.world,entry.player)
        if at<0 {continue}
        instance:=&g.instances[at]
        tree:=play_ui_tree(instance,entry.content)
        if tree==nil || !instance.shown {continue}
        shown:=make([]bool,tree.node_count,context.temp_allocator)
        for row in 0..<tree.node_count {
            state,_:=ui.tree_node_state(tree,&instance.instance,row)
            parent:=int(tree.nodes[row].parent)
            shown[row]=state.shown && (parent<0 || shown[parent])
            if !shown[row] {continue}
            target:=Play_Ui_Target{entry.entity,row,instance.asset,tree}
            if state.hovered {hovered=target}
            if state.focused {focused=target}
        }
    }
    return
}

@(private)
play_ui_target :: proc(v:^Play_Ui_View,target:Play_Ui_Target) -> Api_Play_Ui_Target {
    names:=play_ui_names(v,target.asset,target.tree)
    return {target.entity,target.row,names[target.row] if target.row<len(names) else ""}
}

@(private)
play_ui_interface :: proc(v:^Play_Ui_View,instance:^egui.Instance,tree:^ui.Widget_Tree,entry:^egui.Planned) -> (r:Api_Play_Ui_Interface) {
    r={entity=instance.entity,id=play_entity_id(v.world,instance.entity),kind=.World_Widget if instance.world else .UI_Screen,asset=instance.asset,path=asset_path(v.session,instance.asset),player=instance.player,shown=tree!=nil && instance.shown,top=entry!=nil && entry.top,modal=instance.modal}
    if tree==nil {return}
    names:=play_ui_names(v,instance.asset,tree)
    ctx:=v.gui.surfaces[instance.player].ctx if instance.player>=0 && instance.player<len(v.gui.surfaces) else nil
    layout:[]Play_Ui_Measure
    variant:string
    if v.detail && ctx!=nil {
        layout=play_ui_measure(v,instance,entry,tree,ctx,names)
        if entry.variant!=0 && v.world.data!=nil {
            if table:=core.world_table_of(v.world,egui.UI_Screen);table!=nil {
                if screen,ok:=core.get(table,instance.entity);ok {variant=strings.clone(base.text_get(screen.variant[:]),v.allocator)}
            }
        }
    }
    shown:=make([]bool,tree.node_count,v.allocator)
    disabled:=make([]bool,tree.node_count,v.allocator)
    nodes:=make([dynamic]Api_Play_Ui_Node,v.allocator)
    for row in 0..<tree.node_count {
        state,_:=ui.tree_node_state(tree,&instance.instance,row)
        node:=&tree.nodes[row]
        parent:=int(node.parent)
        // A node shows while its containers do, and is disabled with them.
        shown[row]=state.shown && instance.shown && (parent<0 || shown[parent])
        disabled[row]=state.disabled || parent>=0 && disabled[parent]
        if !shown[row] && !v.all {continue}
        value:=Api_Play_Ui_Node{row=row,parent=parent,name=names[row] if row<len(names) else "",kind=node.kind,shown=shown[row],hovered=shown[row] && state.hovered,focused=shown[row] && state.focused,disabled=disabled[row],text=strings.clone(state.text,v.allocator)}
        if v.node!="" && value.name!=v.node {continue}
        if v.detail && ctx!=nil {
            m:=&layout[row]
            value.detail=m.detail
            value.detail.look=ui.tree_inspect(tree,&instance.instance,row,m.size,variant,ctx.game.language)
            if shown[row] && !instance.world {value.rect=m.rect}
        } else if shown[row] && !instance.world && ctx!=nil {
            if laid_out,laid:=egui.screen_node_rect(ctx,tree,&instance.instance,instance.entity,row);laid {value.rect={laid_out.x,laid_out.y,laid_out.w,laid_out.h}}
        }
        append(&nodes,value)
    }
    r.nodes=nodes[:]
    return
}

// The names of the nodes of the tree of a .ui by row, read once per call from
// its file; nil when the file is not what the tree was loaded from.
@(private)
play_ui_names :: proc(v:^Play_Ui_View,id:base.Asset_Id,tree:^ui.Widget_Tree) -> []string {
    for known in v.names {
        if known.asset==id && known.tree==tree {return known.names}
    }
    names:=play_ui_names_read(v.session,id,tree,v.allocator)
    if v.names.allocator.procedure==nil {v.names.allocator=v.allocator}
    append(&v.names,Play_Ui_Names{id,tree,names})
    return names
}

@(private)
play_ui_names_read :: proc(s:^Session,id:base.Asset_Id,tree:^ui.Widget_Tree,allocator:runtime.Allocator) -> []string {
    a:=s.app.assets
    if a==nil {return nil}
    records,imports,imported:=uitree.read(&a.registry,&a.types,id,allocator=allocator)
    if !imported {return nil}
    return play_ui_names_of(records,imports,tree,allocator)
}

// The names of the nodes of a tree by row as the records it was loaded from
// give them; nil when the records are not those.
@(private)
play_ui_names_of :: proc(records:ui.Tree_Data,imports:[]ui.Tree_Data,tree:^ui.Widget_Tree,allocator:runtime.Allocator) -> []string {
    data,linked:=ui.tree_link(records,imports,allocator)
    if !linked {return nil}
    nodes,_,expanded:=ui.tree_expand(data,allocator)
    if !expanded || len(nodes)!=tree.node_count {return nil}
    names:=make([]string,len(nodes),allocator)
    for &node,row in nodes {
        name:=serial.text_field(node.name[:])
        if (base.name_hash(name) if name!="" else 0)!=tree.nodes[row].name {return nil}
        names[row]=name
    }
    return names
}

// ---------------------------------------------------------------- audio

// What play.audio reads of a game.
@(private)
Play_Audio_Heard :: struct {
    voices:^eaudio.Voices,
    played:^eaudio.Sounds_Played,
    world:core.World_Ref,
    mixer:^mixer.Mixer,
    one_shots:int, // the newest one-shot sounds to give
}

@(private)
play_audio :: proc(s:^Session,heard:Play_Audio_Heard,allocator:=context.temp_allocator) -> (r:Api_Play_Audio) {
    w,m,voices:=heard.world,heard.mixer,heard.voices
    // What a voice was given is its source by what its set drew.
    sources:^core.Table(eaudio.Audio_Source)
    states:^core.Table(eaudio.Audio_Source_State)
    listeners:eaudio.Mixer_Listeners
    if w.data!=nil {
        sources,states=core.world_table_of(w,eaudio.Audio_Source),core.world_table_of(w,eaudio.Audio_Source_State)
        // A game without listeners or places hears from its View.
        none:core.Table(eaudio.Audio_Listener)
        placed,listening:=core.world_table_of(w,core.World_Transform),core.world_table_of(w,eaudio.Audio_Listener)
        if placed==nil || listening==nil {listening=&none}
        positions,count:=eaudio.listener_positions(core.read(placed),core.read(listening),core.ref(core.world_storage_of(w,core.View)))
        for position,i in positions[:count] {listeners.slots[i].position=position}
        listeners.count=count
    }
    r.listeners=make([][3]f32,listeners.count,allocator)
    for &position,i in r.listeners {position=listeners.slots[i].position}
    if voices!=nil {
        r.stats={voices.stats.started,voices.stats.ended}
        r.voices=make([]Api_Play_Audio_Voice,len(voices.entries.values),allocator)
        for &row,at in r.voices {
            entry:=&voices.entries.values[at]
            e:=voices.entries.entities[at]
            source:eaudio.Audio_Source
            state:eaudio.Audio_Source_State
            if sources!=nil {source,_=core.get(sources,e)}
            if states!=nil {state,_=core.get(states,e)}
            kind:=entry.kind
            bus:string
            if s.info!=nil {bus,_=core.name_of(s.info,eaudio.Audio_Bus,i64(kind.bus))}
            gain:=eaudio.entry_gain(m,source,entry,&listeners)
            row={entity=e,id=play_entity_id(w,e),name=entity_name(w,e) if w.data!=nil && w.info!=nil else "",sound=kind.sound,path=asset_path(s,kind.sound),bus=bus if bus!="" else fmt.tprintf("%d",int(kind.bus)),
                volume=source.volume*entry.sound.volume,pitch=(source.pitch>0?source.pitch:1)*entry.sound.pitch,loop=source.loop,state=eaudio.voice_state(m,entry,gain),effective_gain=gain,priority=source.priority,spatial=kind.spatial,reverb=source.reverb,
                layers=entry.sound.count,parameters=entry.values}
            if kind.spatial {
                row.position,row.occlusion,row.transmission=entry.position,state.occlusion,entry.transmission
                if listeners.count>0 {row.distance=eaudio.listeners_distance(&listeners,entry.position)}
            } else {
                row.pan=source.pan
            }
        }
    }
    r.one_shots=play_audio_one_shots(s,heard.played,heard.one_shots,allocator)
    if heard.played!=nil {r.deduped=heard.played.deduped}
    if m!=nil {
        c:=mixer.mixer_stats(m)
        r.mixer={c.voices_active,c.sounds,c.voices_played,c.voices_stolen,c.voices_rejected,c.commands_dropped,c.underruns,c.feeds_busy,mixer.room_times(m),mixer.room_levels(m)}
    }
    return
}

// The newest count sounds the requests of a game asked for, oldest first, their ids read as paths.
@(private)
play_audio_one_shots :: proc(s:^Session,played:^eaudio.Sounds_Played,count:int,allocator:=context.temp_allocator) -> []Api_Play_Audio_One_Shot {
    if played==nil || count<=0 {return make([]Api_Play_Audio_One_Shot,0,allocator)}
    older,newer:=eaudio.sounds_played(played)
    total:=len(older)+len(newer)
    out:=make([]Api_Play_Audio_One_Shot,min(count,total),allocator)
    skip:=total-len(out)
    for &row,i in out {
        at:=skip+i
        k:=older[at] if at<len(older) else newer[at-len(older)]
        row={tick=k.tick,sound=k.sound,outcome=k.outcome,entity=handle_text(k.by,allocator)}
        if k.sound!={} {row.path=asset_path(s,k.sound)}
        if k.placed {row.position,row.distance=k.at,k.distance}
    }
    return out
}
