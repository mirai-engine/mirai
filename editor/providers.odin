package editor

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:reflect"
import "core:strings"
import "mirai:asset"
import "mirai:core"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:project"
import "mirai:std/base"
import "mirai:ui"
import mm "mirai:std/math"

// What a plugin gives the editor for what it simulates, as it gives cards:
// an Editor storage whose sole field is the provider, filled by its default
// procedure. Without the plugin, what it provides is not there.

// The bodies of Simulate (physics): the gizmo drives a body without changing
// what the scene saves, and a Simulate limited to some entities moves them alone.
Simulation_Provider :: struct {
    owner:proc(w:core.World_Ref,e:core.Entity) -> core.Entity,                          // the entity whose body e is part of; none without a body
    move:proc(w:core.World_Ref,e:core.Entity,position:[3]f32,rotation:mm.Quat) -> bool, // heads the body of its owner e there while held
    release:proc(w:core.World_Ref,e:core.Entity) -> bool,
    step:proc(w:core.World_Ref,app:^host.App,dt:f32) -> bool, // advances its simulation alone by dt; 0 takes what was written as its own
    prepare:proc(w:core.World_Ref,app:^host.App) -> bool, // step with dt 0, and waits for the collision that loads: w is about to play
    // Readies a copy of the document so that only moving move, each with a core.Motion that says
    // when it rests, and every other body is still. A problem names what is wrong and how to fix
    // it; at is the index in moving it is about, -1 for none.
    limit:proc(w:core.World_Ref,app:^host.App,moving:[]core.Entity) -> (at:int,problem:string),
}

// What a plugin adds to Play: a game of its own that the Play button starts
// (multiplayer: a game on the network, with players in other processes), the
// runs a turn plays it with, and what a shared session tells its guests of it.
// The editor asks it at these points; a nil procedure is a point it does not
// take.
Play_Provider :: struct {
    // Play was asked from Edit: taken when the plugin starts its game instead,
    // with why it could not. players, online and ping come from play.start
    // (players 0, online and ping -1: what the menu says) and hold for this
    // game only: what the menu keeps does not change.
    start:proc(s:^Session,players,online,ping:int) -> (taken:bool,error:string),
    menu:proc(s:^Session),      // its rows in the menu of the Play button; drawing them changes nothing
    active:proc(s:^Session) -> bool, // its game runs: Play and Simulate wait, and Stop ends it
    stop:proc(s:^Session),
    label:proc(s:^Session) -> string, // what the bar says of its game; empty: nothing
    poll:proc(s:^Session),            // between frames
    play_begin:proc(s:^Session,r:^Run) -> bool, // the run of the user begins, before its first tick
    play_end:proc(s:^Session),          // the run of the user ended
    pump:proc(w:core.World_Ref,app:^host.App), // a run whose game is paused keeps what it holds open
    // Adds the online players of a turn to its primary run. Returns why it could not.
    turn:proc(s:^Session,r:^Run,online,ping:int) -> string,
    offer:proc(s:^Session,out:[]u8) -> int, // what a shared session tells its guests of the game it serves; 0: none
    game:proc(s:^Session) -> u32,           // the game it serves now, whose scene guests copy; 0: none
    host_menu:proc(s:^Session,offered:bool), // a guest: its rows in the menu of the host, which offers a game or not
    joined:proc(s:^Session) -> bool,         // a guest: it plays the game the host serves
    scene_arrived:proc(s:^Session,game:u32,snapshot:^asset.Asset), // borrowed for the call, nil on failure
}

// What a plugin is told of the runs the API drives tick by tick (play.step, a
// scenario, a filmstrip, play_tick): what each tick receives and what it left.
// A nil procedure is a point it does not take.
Run_Provider :: struct {
    input:proc(s:^Session,r:^Run,step:^Api_Step_Input,at:int), // before a tick; at: that tick of its segment
    ticked:proc(s:^Session,r:^Run),
    call:proc(s:^Session,r:^Run,method,params:string),         // a method changed the run between two ticks; params is its JSON
    focus:proc(s:^Session,r:^Run,slot:int),                    // the keys and the mouse go to that local seat from the next tick
    ended:proc(s:^Session,r:^Run),                             // the run goes away, or stays only as the past of the last Play
}

// An overlay a plugin draws of a world over an image capture takes with debug
// (the colliders of its bodies, the bones of its rigs) when debug names it: the
// lines of w as it is now, added to those of the image.
Capture_Overlay_Provider :: struct {
    name:string, // lowercase, unique in the project; bounds and trajectory are of the editor
    draw:proc(s:^Session,w:core.World_Ref,lines:^erender.Debug_Lines),
}

// What a plugin derives from a gesture of the edited World before the history
// records it (the bed a terrain takes under a spline that moved): what follow
// changes joins the step of that gesture, so its undo takes both back.
Edit_Follow_Provider :: struct {
    follow:proc(s:^Session),
}

// An area of the preferences of the editor a plugin keeps: the editor reads
// it from the file and writes it there as its own.
Preferences_Provider :: struct {
    name:string,
    info:^runtime.Type_Info,
    value:proc(s:^Session) -> rawptr,
    default:proc(dst:rawptr),
}

// A kind of asset of a plugin that the content browser lists, as the
// manifest of the plugin declares it (project.Asset_Kind): the name of each in
// the list and on its filter, its icon and the color of its cards.
Asset_Kind :: struct {
    kind:asset.Fourcc,
    label:string,
    color:ui.Color,
    icon:ui.Icon,
    extension:string, // of its files, with the dot: asset.list names the kind by it
    field:string,     // a word: an Asset_Id field whose name has it takes the kind; empty: none
    scene_data:bool,  // what a scene makes of itself: the browser lists it with the Plugins filter or a search
}

// A click on the card of an asset of a kind in the content browser, out of
// Play and with the scene in front: what it does to the selection.
Asset_Click_Provider :: struct {
    kind:asset.Fourcc,
    clicked:proc(s:^Session,w:core.World_Ref,file:^asset.Registry_File),
}

// What a plugin adds to the menu of a card of the content browser: its items
// (ui.menu_item) for the asset of file.
Asset_Menu_Provider :: struct {
    menu:proc(s:^Session,file:^asset.Registry_File),
}

// What a plugin knows of the way from a body to a goal in a game: the drive of
// play.step takes its next point when one is given.
Route_State :: enum u8 {
    None,    // no way known: the drive goes straight
    Waiting, // not known yet: the meshes are still being made
    Found,
}

Route :: struct {
    state:Route_State,
    next:[3]f32, // the next point of the way
    left:f32,    // m of the way that are left
}

Route_Provider :: struct {
    next:proc(s:^Session,w:core.World_Ref,body:core.Entity,goal:[3]f32) -> Route,
}

// What the plugins that move a body of a game say of it (physics, locomotion:
// characters): the drive of play.step and the playtest plugin read it with
// play_stance and play_body_measure, never by the name of a component. known
// is false for a body that is not one it moves.
Body_Provider :: struct {
    standing:proc(w:core.World_Ref,body:core.Entity) -> (standing,known:bool),
    measure:proc(w:core.World_Ref,body:core.Entity) -> (measure:Body_Measure,known:bool),
}

// The size of a body and how it moves, for what steers it; 0: it does not say.
Body_Measure :: struct {
    height:f32,      // m from its feet to the top of its head
    step_height:f32, // m it walks up without a jump
    speed:f32,       // m/s it walks at the most
    jump_height:f32, // m a jump of it rises
}

// What the plugins that pose rigs say of their poses (animation): the audit of
// the playtest plugin reads them along the ticks, never by the name of a
// component. poses appends one a rig posed in its last tick, in allocator.
Rig_Provider :: struct {
    poses:proc(s:^Session,w:core.World_Ref,out:^[dynamic]Rig_Pose,allocator:runtime.Allocator),
    // Source of the sampled base clip, queried only when a rig appears frozen.
    clip:proc(s:^Session,w:core.World_Ref,e:core.Entity) ->
        (library:base.Asset_Id,name:[asset.ANIMATION_NAME_CAPACITY]u8,ok:bool),
}

Rig_Pose :: struct {
    entity:core.Entity,
    reference:core.Entity, // the rig carrying this one, or itself
    placement:mm.Transform, // entity space to the rigid frame of reference, in metres
    playing:bool,    // it plays what should move it: a clip of some length or a .character, at a speed, not ended
    bones:[][3]f32,  // m, where each bone is in the space of the entity, which moves none of them
    sampled:[][3]f32, // m, pose sampled from clips/layers before modifiers; empty if unavailable
    names:[]string,  // of each bone, "" when unknown
    source:u64,      // identity of active clip(s) and attachment socket
    time:f32,        // s, primary clip clock
    cut:bool,        // true when an unblended cut or clip wrap happened on this tick
}

// What the plugins that draw or place things in a game say is wrong with them
// (vfx: an effect whose program is missing; animation: an attachment far from
// its bone), for the audit of the playtest plugin, never by the name of a
// component. A nil procedure is a point it does not take.
Audit_Provider :: struct {
    // Appends what is wrong in w, in allocator; without a GPU too.
    audit:proc(s:^Session,w:core.World_Ref,out:^[dynamic]Audit_Finding,allocator:runtime.Allocator),
    // Appends the effects and their expected pixels in the captured views.
    shown:proc(s:^Session,w:core.World_Ref,views:[]Audit_View,out:^[dynamic]Audit_Shown) -> bool,
    // The frames drawn next leave out what e draws, NONE none of it: the audit
    // counts the pixels e drew by the difference. What it keeps lives with the
    // renderer, never in the simulated world.
    leave_out:proc(s:^Session,w:core.World_Ref,e:core.Entity),
}

Audit_Severity :: enum u8 {Error,Warn}
Audit_Area :: enum u8 {Input,Ui,Render,Material,Animation,Physics,Performance,Problems}

Audit_Finding :: struct {
    severity:Audit_Severity,
    area:Audit_Area,
    entity:core.Entity, // NONE: about the world
    code:string,        // <area>.<cause>
    message,fix:string,
}

Audit_Shown :: struct {
    entity:core.Entity,
    covered:int,     // union of the visible footprints in the audit image
    what:string,     // what it draws, as the message names it (an effect asset)
}

// The body what steers is told for when none says its own: the character physics makes by default.
BODY_PERSON :: Body_Measure{height=1.8,step_height=0.3,speed=5,jump_height=1.2}

Stance :: enum u8 {
    Unknown, // no plugin moves the body: nothing says whether it stands
    Standing,
    Airborne,
}

PROVIDER_CAPACITY :: 32 // of a kind the editor holds at once

@(private)
Providers :: struct {
    library:int, // library_generation+1 of what it holds
    simulation:Simulation_Provider,
    play:Play_Provider,
    route:Route_Provider,
    simulates,plays,routes:bool,
    bodies:[PROVIDER_CAPACITY]Body_Provider,
    body_count:int,
    inspectors:[PROVIDER_CAPACITY]Inspector_Provider,
    inspector_count:int,
    components:[PROVIDER_CAPACITY]Component_Provider,
    component_count:int,
    declared:[PROVIDER_CAPACITY]project.Asset_Kind, // of the manifests: what kinds names
    kinds:[PROVIDER_CAPACITY]Asset_Kind,
    documents:[PROVIDER_CAPACITY]Asset_Document_Provider,
    document_count:int,
    kind_count:int,
    clicks:[PROVIDER_CAPACITY]Asset_Click_Provider,
    click_count:int,
    menus:[PROVIDER_CAPACITY]Asset_Menu_Provider,
    menu_count:int,
    runs:[PROVIDER_CAPACITY]Run_Provider,
    run_count:int,
    follows:[PROVIDER_CAPACITY]Edit_Follow_Provider,
    follow_count:int,
    names:[PROVIDER_CAPACITY]Names_Provider,
    name_count:int,
}

// The providers of the plugins of the library in use, looked for again when it changes.
@(private)
providers :: proc(s:^Session) -> ^Providers {
    p:=&s.providers
    if p.library==s.library_generation+1 {return p}
    p^={library=s.library_generation+1}
    p.simulation,p.simulates=provided(s,Simulation_Provider)
    play,plays:=provided(s,Play_Provider)
    p.play=play
    p.plays=plays
    p.route,p.routes=provided(s,Route_Provider)
    p.body_count=provided_all(s,p.bodies[:])
    p.inspector_count=provided_all(s,p.inspectors[:])
    p.component_count=provided_all(s,p.components[:])
    p.menu_count=provided_all(s,p.menus[:])
    p.document_count=provided_all(s,p.documents[:])
    for &d in p.documents[:p.document_count] {d.count=clamp(d.count,0,len(d.kinds))}
    p.run_count=provided_all(s,p.runs[:])
    p.click_count=provided_all(s,p.clicks[:])
    p.follow_count=provided_all(s,p.follows[:])
    p.name_count=provided_all(s,p.names[:])
    if !s.has_project {return p}
    opened,error:=project.open(s.project_root,s.engine_root,context.temp_allocator)
    if error.code!=.None {return p}
    for index in opened.active {
        for &kind in opened.plugins[index].manifest.asset_kinds {
            if base.text_len(kind.label[:])==0 || p.kind_count>=len(p.kinds) {continue}
            p.declared[p.kind_count]=kind
            d:=&p.declared[p.kind_count]
            icon,known:=reflect.enum_from_name(ui.Icon,base.text_get(d.icon[:]))
            if !known {
                if user,is_user:=reflect.enum_from_name(User_Icon,base.text_get(d.icon[:]));is_user {icon=ui.icon_user(u8(user))}
            }
            p.kinds[p.kind_count]={
                kind=asset.Fourcc(u32(d.kind[0])|u32(d.kind[1])<<8|u32(d.kind[2])<<16|u32(d.kind[3])<<24),
                label=base.text_get(d.label[:]),color={d.color.r,d.color.g,d.color.b,255},icon=icon,
                extension=base.text_get(d.extension[:]),field=base.text_get(d.field[:]),scene_data=d.scene_data,
            }
            p.kind_count+=1
        }
    }
    return p
}

// What the plugins derive from the gesture about to be recorded, and the
// sections it moved: run right before the history records a gesture.
@(private)
edits_follow :: proc(s:^Session) {
    sections_sync(s)
    if s.mode!=.Edit {return}
    p:=providers(s)
    for &each in p.follows[:p.follow_count] {if each.follow!=nil {each.follow(s)}}
}

@(private)
run_tell_input :: proc(s:^Session,r:^Run,step:^Api_Step_Input,at:int) {
    p:=providers(s)
    for &each in p.runs[:p.run_count] {if each.input!=nil {each.input(s,r,step,at)}}
}

@(private)
run_tell_ticked :: proc(s:^Session,r:^Run) {
    p:=providers(s)
    for &each in p.runs[:p.run_count] {if each.ticked!=nil {each.ticked(s,r)}}
}

@(private)
run_tell_call :: proc(s:^Session,r:^Run,method,params:string) {
    p:=providers(s)
    for &each in p.runs[:p.run_count] {if each.call!=nil {each.call(s,r,method,params)}}
}

@(private)
run_tell_focus :: proc(s:^Session,r:^Run,slot:int) {
    p:=providers(s)
    for &each in p.runs[:p.run_count] {if each.focus!=nil {each.focus(s,r,slot)}}
}

@(private)
run_tell_ended :: proc(s:^Session,r:^Run) {
    host.load_play_end(s.app,r.load_id)
    p:=providers(s)
    for &each in p.runs[:p.run_count] {if each.ended!=nil {each.ended(s,r)}}
}

// The kinds of asset the manifests of the active plugins declare with a label.
asset_plugin_kinds :: proc(s:^Session) -> []Asset_Kind {
    p:=providers(s)
    return p.kinds[:p.kind_count]
}

// What a plugin declares of a kind of asset; nil for a kind of the engine or of none.
asset_plugin_kind :: proc(s:^Session,kind:asset.Fourcc) -> ^Asset_Kind {
    return asset_declared(providers(s),kind)
}

@(private)
asset_declared :: proc(p:^Providers,kind:asset.Fourcc) -> ^Asset_Kind {
    for &each in p.kinds[:p.kind_count] {if each.kind==kind {return &each}}
    return nil
}

// The kind of a plugin whose files have an extension (".particle").
asset_plugin_kind_of_extension :: proc(s:^Session,extension:string) -> ^Asset_Kind {
    for &each in asset_plugin_kinds(s) {if each.extension==extension {return &each}}
    return nil
}

// Does what a click on the card of an asset of a plugin does; false when no
// plugin takes the clicks of its kind.
asset_kind_click :: proc(s:^Session,w:core.World_Ref,file:^asset.Registry_File) -> bool {
    p:=providers(s)
    for each in p.clicks[:p.click_count] {
        if each.kind!=file.kind || each.clicked==nil {continue}
        each.clicked(s,w,file)
        return true
    }
    return false
}

// The kind of a plugin a field takes by a word of its name.
@(private)
asset_kind_of_word :: proc(s:^Session,lower:string) -> (kind:asset.Fourcc,found:bool) {
    for &each in asset_plugin_kinds(s) {
        if each.field!="" && strings.contains(lower,each.field) {return each.kind,true}
    }
    return
}

// The items the plugins add to the menu of a card of the content browser.
@(private)
asset_plugin_menus :: proc(s:^Session,file:^asset.Registry_File) {
    p:=providers(s)
    for provider in p.menus[:p.menu_count] {if provider.menu!=nil {provider.menu(s,file)}}
}

// Every provider of the type of out the plugins give, as many as fit; in
// plugins, when given, the plugin that gives each.
provided_all :: proc(s:^Session,out:[]$T,plugins:[]string=nil) -> (count:int) {
    return provided_in(s.info,out,plugins)
}

// provided_all for the library a World_Info is of, with no session.
provided_in :: proc(info:^core.World_Info,out:[]$T,plugins:[]string=nil) -> (count:int) {
    if info==nil {return}
    for &storage in info.storages {
        if !host.provider_is(&storage,.Editor,T) {continue}
        if count>=len(out) {
            log.errorf("the plugins declare more than %d providers of %v: raise PROVIDER_CAPACITY in editor/providers.odin",len(out),typeid_of(T))
            break
        }
        storage.default(&out[count])
        if count<len(plugins) {plugins[count]=storage.plugin}
        count+=1
    }
    return
}

// The provider of type T a plugin of the library in use gives.
provided :: proc(s:^Session,$T:typeid) -> (provider:T,found:bool) {
    one:[1]T
    found=provided_all(s,one[:])>0
    return one[0],found
}

// The way from a body to a goal, as the plugin that knows it says; None without one.
route_of_body :: proc(s:^Session,w:core.World_Ref,body:core.Entity,goal:[3]f32) -> Route {
    p:=providers(s)
    return p.routes && p.route.next!=nil?p.route.next(s,w,body,goal):{}
}

// Whether a body of a game stands, as the plugin that moves it says.
play_stance :: proc(s:^Session,w:core.World_Ref,body:core.Entity) -> Stance {
    p:=providers(s)
    for &each in p.bodies[:p.body_count] {
        if each.standing==nil {continue}
        if standing,known:=each.standing(w,body);known {return standing?.Standing:.Airborne}
    }
    return .Unknown
}

// The measures of a body of a game, as the plugin that moves it says; those
// of BODY_PERSON for a body none answers for and for what it leaves at 0.
play_body_measure :: proc(s:^Session,w:core.World_Ref,body:core.Entity) -> Body_Measure {
    said:Body_Measure
    p:=providers(s)
    for &each in p.bodies[:p.body_count] {
        if each.measure==nil {continue}
        if measure,known:=each.measure(w,body);known {said=measure;break}
    }
    person:=BODY_PERSON
    return {
        height=said.height>0?said.height:person.height,
        step_height=said.step_height>0?said.step_height:person.step_height,
        speed=said.speed>0?said.speed:person.speed,
        jump_height=said.jump_height>0?said.jump_height:person.jump_height,
    }
}

// The body a selected entity moves while Simular runs; none without one, or without physics.
simulation_owner :: proc(s:^Session,w:core.World_Ref,e:core.Entity) -> core.Entity {
    p:=providers(s)
    return p.simulates?p.simulation.owner(w,e):core.NONE
}

// What was written becomes the simulation's own, without simulating time.
simulation_settle :: proc(s:^Session,w:core.World_Ref) {
    if p:=providers(s);p.simulates {p.simulation.step(w,s.app,0)}
}

// simulation_settle for a world about to play, with all its collision.
simulation_prepare :: proc(s:^Session,w:core.World_Ref) {
    if p:=providers(s);p.simulates {p.simulation.prepare(w,s.app)}
}

// The game of the plugin that plays one runs (Play_Provider.active).
play_plugin_active :: proc(s:^Session) -> bool {
    p:=providers(s)
    return p.plays && p.play.active!=nil && p.play.active(s)
}

// Ends the game of the plugin, when one runs.
play_plugin_stop :: proc(s:^Session) {
    if p:=providers(s);p.plays && p.play.stop!=nil {p.play.stop(s)}
}

// Between frames: the game of the plugin follows its build, its players and its sessions.
@(private)
play_plugin_poll :: proc(s:^Session) {
    if p:=providers(s);p.plays && p.play.poll!=nil {p.play.poll(s)}
}

// Play from Edit: the game of the plugin when it takes it. taken is false for a Play alone.
@(private)
play_plugin_start :: proc(s:^Session,players,online,ping:int) -> (taken:bool,error:string) {
    p:=providers(s)
    if !p.plays || p.play.start==nil {return}
    taken,error=p.play.start(s,players,online,ping)
    // A new Play of the user, on the network: the last one kept goes.
    if taken {replay_free(s)}
    return
}
