package game

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "mirai:core"
import destruct "plugins:destruct/runtime"
import gui "mirai:engine/gui"
import inp "mirai:engine/input"
import locomotion "plugins:locomotion/runtime"
import phys "plugins:physics/runtime"
import render "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"

// The game of the demo project, for the scenes in ../assets. The
// player is a character of the physics world that walks on the colliders of
// the level, driven by these input actions:
//   move   W A S D, left stick      look   mouse, right stick
//   jump   Space, South             use    E, West: opens or closes a door,
//   throw  left button, right              or changes the material of a
//          trigger: a glowing cube         sample, when you stand near it;
//          that breaks what is destructible  turns a light switch
//   flashlight  F, East: turns the flashlight of the horror house
// Escape frees the mouse and captures it again.

LOOK_SPEED :: inp.LOOK_SPEED
VIEW_FOV :: f32(70)*mm.RAD_PER_DEG     // vertical
THROW_SPEED :: f32(12)
CUBE_SECONDS :: f32(8)
PROJECTILE_MASS :: 60   // kg a thrown cube throws what it breaks off with
PROJECTILE_REACH :: 0.8 // m around the point of the hit that take the blow
// The lamp of a door of the portal chamber, a dim room: nits.
DOOR_OPEN_GLOW   :: [3]f32{3,48,10}
DOOR_CLOSED_GLOW :: [3]f32{48,4,2.4}
// The nose of the dog when it barks, nits, in the light of the control scene.
BARK_GLOW :: [3]f32{64,25,4.8}
// The materials a Swatch walks through, by their paths in the assets.
SWATCH_MATERIALS :: [?]string{
    "surfaces/metal/Chrome.mat","surfaces/metal/Satin metal.mat","surfaces/metal/Brushed steel.mat",
    "surfaces/paint/Lacquer.mat","surfaces/wood/Planks.mat","surfaces/glass/Stained glass.mat","surfaces/neon/Neon sign.mat",
}

THROWN_CUBE_SIZE :: f32(0.25) // m, the side of a thrown cube

// On a body that opens doors, changes samples and throws cubes: they are
// Interactables it uses with the use action (its Interactor).
@(component,replicated)
Player :: struct {
    thrown:i32 `mirai:"transient"`, // cubes thrown in this run, for the HUD
}

// The door's Mover drives the panel. Its destination drives the lamp and use hint.
@(component)
Door :: struct {
    lamp:core.Entity,
    open:bool `mirai:"transient,readonly"`,
}

// A thrown cube: a body that gets its velocity once it exists.
@(component)
Projectile :: struct {
    speed:f32 `mirai:"min=0,unit=m/s"`, // along the forward of the entity
    seconds_left:f32 `mirai:"min=0,unit=s"`, // it goes this long after it is launched
    flight:core.Countdown `mirai:"transient"`, // from its launch; not running before it
    velocity:[3]f32 `mirai:"transient"`,
}

CAPTION_CAPACITY :: 128

// Its caption is shown while the player stands near: the name of the object,
// or caption when the text is longer than a name can be.
@(component)
Exhibit :: struct {
    reach:f32 `mirai:"min=0,unit=m"`,
    caption:[CAPTION_CAPACITY]u8 `mirai:"text"`,
}

// A sample whose material the player changes by using its Interactable.
@(component)
Swatch :: struct {
    index:i32 `mirai:"min=0"`, // which of SWATCH_MATERIALS it shows
}

// Emission that breathes between two shares of what the object has in the scene.
@(component)
Pulse :: struct {
    speed:f32,
    low:f32 `mirai:"min=0"`,
    high:f32 `mirai:"min=0"`,
    base:[3]f32 `mirai:"transient"`, // the emission of the entity when it started
}

EXHIBIT_DEFAULT :: Exhibit{reach=4}
PULSE_DEFAULT :: Pulse{speed=2,low=0.3,high=1}
PROJECTILE_DEFAULT :: Projectile{speed=THROW_SPEED,seconds_left=CUBE_SECONDS}

// The actions the game reads, those of interface_demo.odin too; move and look are of the engine
// (inp.Move_Action, inp.Look_Action) and jump of the locomotion (locomotion.Walk_Action).
@(actions)
Action :: enum u8 {
    Use,Flashlight,Throw,Bark,Switch_Body,Overhead_View,
    Gallery_Previous,Gallery_Next,Gallery_Overview,Physics_Reset,
    Portal_Blue,Portal_Orange,Grab,Camera_Mode,Aim,
    Hud_Style,Interface_Menu,Inventory,Talk,Water_Lab,Gallery_Panel,
}

@(name="control") CONTROL_CONTEXT : inp.Input_Context : 1
@(name="portal") PORTAL_CONTEXT : inp.Input_Context : 2
@(name="interface") INTERFACE_CONTEXT : inp.Input_Context : 3

// A scene owns the bindings it borrows from the common player controls.
@(step="fixed",stage="begin",before="input_contexts",stale="Portal_Gun Interface_Demo")
demo_contexts :: proc(
    control:^core.Table(Control_Demo,.Read),guns:^core.Table(Portal_Gun,.Read),
    interfaces:^core.Table(Interface_Demo,.Read),contexts:core.Ref(inp.Input_Contexts),
    requests:^inp.Context_Requests,
) {
    enter :: proc(owners:^core.Table($T,.Read),active:^inp.Input_Contexts,
                  requests:^inp.Context_Requests,layer:inp.Input_Context) {
        if core.count(owners)==0 {return}
        owner:=core.entity_at(owners,0)
        if !inp.in_context(active,owner) {inp.input_context_enter(requests,owner,core.NONE,layer)}
    }
    enter(control,contexts.ptr,requests,CONTROL_CONTEXT)
    enter(guns,contexts.ptr,requests,PORTAL_CONTEXT)
    enter(interfaces,contexts.ptr,requests,INTERFACE_CONTEXT)
}

// Their bindings. The editor (Project Settings > Input), settings.set and the
// player keep in Input_Settings of settings.mirai only what they change of these.
action_defaults :: proc "contextless" () -> [Action]inp.Action_Bindings {
    return {
        .Use=inp.button(.E,.West),
        .Flashlight=inp.button(.F,.East),
        .Throw=inp.button(.Mouse_Left,.Right_Trigger),
        .Bark=inp.button_in(CONTROL_CONTEXT,.E,.West),
        .Switch_Body=inp.button(.Tab,.North),
        .Overhead_View=inp.button(.V,.Right_Shoulder),
        .Gallery_Previous=inp.button(.Left),
        .Gallery_Next=inp.button(.Right),
        .Gallery_Overview=inp.button(.Home),
        .Physics_Reset=inp.button(.R),
        .Portal_Blue=inp.button_in(PORTAL_CONTEXT,.Mouse_Left,.Left_Trigger),
        .Portal_Orange=inp.button_in(PORTAL_CONTEXT,.Mouse_Right,.Left_Shoulder),
        .Grab=inp.button_in(PORTAL_CONTEXT,.E,.West),
        .Camera_Mode=inp.button_in(CONTROL_CONTEXT,.C,.Left_Stick),
        .Aim=inp.button(.Mouse_Right,.Left_Trigger),
        .Hud_Style=inp.button(.H,.Dpad_Up),
        .Interface_Menu=inp.button(.M,.Dpad_Down),
        .Inventory=inp.button(.I,.Back),
        .Talk=inp.button_in(INTERFACE_CONTEXT,.T,.Right_Stick),
        .Water_Lab=inp.button(.L),
        .Gallery_Panel=inp.button(.G),
    }
}

// The Menu action blocks the actions of the focused seat, and a blocked look frees the mouse; again,
// it gives them back. The seat keeps driving its body.
@(step="frame")
game_menu :: proc(events:core.Ref(gui.UI_Events),state:core.Ref(inp.Seats),seats:^core.Table(inp.Seat,.Read),requests:^inp.Seat_Requests) {
    if !gui.menu_pressed(events) {return}
    seat:=inp.focused(state,seats)
    if seat==core.NONE {return}
    if inp.blocking(state,seat) {inp.input_unblock(requests,seat)} else {inp.input_block(requests,seat,seat)}
}

swatch_index :: proc(swatch:Swatch) -> int {return int(swatch.index)%%len(SWATCH_MATERIALS)}

@(params)
Demo_Controls :: struct {
    aims:inp.Aims,
    actions:inp.Input_Of(Action),
}

// A cube that the seat of a body throws where it aims.
@(step="fixed")
game_throw :: proc(players:^core.Table(Player),controls:Demo_Controls,spawner:scene.Spawner) {
    people:=core.rows(players)
    for e in core.each(&people) {
        if origin,aim,turn,aimed:=inp.aim(controls.aims,e);aimed && inp.pressed(controls.actions,e,.Throw) {
            scene.spawn(spawner,"characters/player/Thrown cube.prefab",
                        {origin+aim*0.8,turn,THROWN_CUBE_SIZE},transient=true)
            core.edit_at(players,people.row).thrown+=1
        }
    }
}

// A sample used shows the next material; what it shows follows its index, wherever the index was
// decided.
@(step="fixed")
game_swatches :: proc(meshes:^core.Table(render.Mesh_Renderer),swatches:^core.Table(Swatch),used:core.Ref(scene.Interaction_Events),assets:^host.Assets) {
    for event in used.items {
        if event.kind!=.Completed {continue}
        if swatch:=core.edit(swatches,event.target);swatch!=nil {swatch.index=i32((swatch_index(swatch^)+1)%len(SWATCH_MATERIALS))}
    }
    paths:=SWATCH_MATERIALS
    swatch_rows:=core.rows(swatches)
    for e,swatch in core.each(&swatch_rows) {
        at:=core.row_of(meshes,e)
        wanted,found:=host.assets_id(assets,paths[swatch_index(swatch.ptr^)])
        if at<0 || !found {continue}
        if core.view_at(meshes,at).material!=wanted {core.edit_at(meshes,at).material=wanted}
    }
}

// Emission: pulses breathe, the lamp of a door shows its state, the nose of a dog flashes when it barks.
@(step="fixed",stage="react")
game_glow :: proc(
    tints:^core.Table(render.Material_Values),pulses:^core.Table(Pulse),doors:^core.Table(Door),movers:^core.Table(scene.Mover_State,.Read),
    buttons:^core.Table(Floor_Button,.Read),barkers:^core.Table(Barker,.Read),
    hierarchy:core.Ref(core.Hierarchy),names:^core.Table(core.Name,.Read),time:core.Time,
) {
    seconds:=f32(time.seconds)
    pulse_rows:=core.rows(pulses)
    for entity,pulse in core.each(&pulse_rows) {
        at:=core.row_of(tints,entity)
        if at<0 {continue}
        tint:=core.view_at(tints,at)
        base_glow:=pulse.base
        if core.added(pulses,pulse_rows.row) {
            base_glow=tint.emission
            core.edit_at(pulses,pulse_rows.row).base=base_glow
        }
        wave:=0.5+0.5*math.sin(seconds*pulse.speed)
        glow_set(tints,entity,base_glow*(pulse.low+(pulse.high-pulse.low)*wave))
    }
    door_rows:=core.rows(doors)
    for e,door in core.each(&door_rows) {
        mover,_:=core.get(movers,e)
        open:=mover.destination!=0
        if door.open!=open {core.edit_at(doors,door_rows.row).open=open}
        glow_set(tints,door.lamp,open?DOOR_OPEN_GLOW:DOOR_CLOSED_GLOW)
    }
    button_rows:=core.rows(buttons)
    for _,button in core.each(&button_rows) {
        glow:=button.pressed?DOOR_OPEN_GLOW:DOOR_CLOSED_GLOW
        glow_set(tints,button.plate,glow)
    }
    barker_rows:=core.rows(barkers)
    for e,barker in core.each(&barker_rows) {
        flashing:=core.countdown_running(barker.flash,time)
        for child:=core.first_child(hierarchy,e);child!=core.NONE;child=core.next_sibling(hierarchy,child) {
            if core.name_get(names,child)!="Nose" {continue}
            glow_set(tints,child,flashing?BARK_GLOW:[3]f32{})
        }
    }
}

// A thrown cube is a body: it is launched the first tick its body exists,
// tumbles and bounces on its own, and goes after CUBE_SECONDS. A destructible
// it strikes takes damage of its speed before the strike, and what comes off
// shares its velocity times PROJECTILE_MASS; destruct leaves alone what is not one.
@(step="fixed",stage="react")
game_projectiles :: proc(
    es:core.Commands,projectiles:^core.Table(Projectile),transforms:^core.Table(core.Transform,.Read),body_states:^core.Table(core.Motion,.Read),
    events:core.Ref(phys.Physics_Events),bodies:^phys.Body_Requests,
    damage:^destruct.Destruct_Requests,time:core.Time,
) {
    strike :: proc(projectiles:^core.Table(Projectile),damage:^destruct.Destruct_Requests,cube,struck:core.Entity,point:[3]f32) {
        if projectile,found:=core.get(projectiles,cube);found && projectile.flight.active {
            destruct.damage(damage,struck,point,PROJECTILE_REACH,linalg.length(projectile.velocity),projectile.velocity*PROJECTILE_MASS)
        }
    }
    for contact in events.contact_begin.items {
        strike(projectiles,damage,contact.a,contact.b,contact.point)
        strike(projectiles,damage,contact.b,contact.a,contact.point)
    }
    projectile_rows:=core.rows(projectiles)
    for e,projectile in core.each(&projectile_rows) {
        motion,moving:=core.get(body_states,e)
        switch {
        case !projectile.flight.active:
            local,placed:=core.get(transforms,e)
            if !moving || !placed {continue}
            launched:=core.edit_at(projectiles,projectile_rows.row)
            launched.velocity=mm.quat_forward(local.rotation)*projectile.speed
            core.countdown_start(&launched.flight,time,projectile.seconds_left)
            phys.set_velocity(bodies,e,launched.velocity,{6,4,0})
        case core.countdown_ended(projectile.flight,time):
            core.destroy(es,e)
        case moving && projectile.velocity!=motion.linear:
            core.edit_at(projectiles,projectile_rows.row).velocity=motion.linear
        }
    }
}

// What the use action does at what the body focuses.
Player_Hint :: enum u8 {None,Open_Door,Close_Door,Swatch}

// What player_hud.ui shows of the body it is on, a person or the dog: the
// screen is on the body, so it shows in the view of its player, and only then.
@(component,description="The HUD of a body a seat drives: the crosshair, the cubes it threw, what the use action does where it stands and the caption of the nearest exhibit.")
Player_Hud :: struct {
    person:bool,      // it throws cubes
    thrown:i32,
    hint:Player_Hint,
    material:[24]u8 `mirai:"text"`, // of the sample it focuses
    captioned:bool,
    caption:[CAPTION_CAPACITY]u8 `mirai:"text"`,
    control:bool,     // the scene hands control between bodies
    dog:bool,
    barks:i32,
}

// The caption of the exhibit nearest to a point, within its reach: its own, or its name.
exhibit_caption :: proc(out:[]u8,exhibits:^core.Table(Exhibit,$A),worlds:^core.Table(core.World_Transform,$B),names:^core.Table(core.Name,$C),from:[3]f32) -> bool {
    found:=false
    distance:=max(f32)
    it:=core.rows(exhibits)
    for e,exhibit in core.each(&it) {
        placed,has:=core.get(worlds,e)
        if !has {continue}
        away:=linalg.distance(placed.position,from)
        if away>=exhibit.reach || away>=distance {continue}
        caption:=base.text_get(exhibit.caption[:])
        if caption=="" {caption=core.name_get(names,e)}
        if caption=="" {continue}
        distance,found=away,true
        base.text_set(out,caption)
    }
    return found
}

@(step="frame")
player_hud :: proc(
    huds:^core.Table(Player_Hud),players:^core.Table(Player,.Read),doors:^core.Table(Door,.Read),swatches:^core.Table(Swatch,.Read),exhibits:^core.Table(Exhibit,.Read),
    barkers:^core.Table(Barker,.Read),demos:^core.Table(Control_Demo,.Read),focus:^core.Table(scene.Interaction_State,.Read),
    worlds:^core.Table(core.World_Transform,.Read),names:^core.Table(core.Name,.Read),
) {
    displays:=core.rows(huds)
    for body,hud in core.each(&displays) {
        next:Player_Hud
        player,has_player:=core.get(players,body)
        barker,has_barker:=core.get(barkers,body)
        if placed,has_world:=core.get(worlds,body);has_world && (has_player || has_barker) {
            next.person,next.thrown=has_player,player.thrown
            next.control,next.dog,next.barks=core.count(demos)>0,has_barker,i32(barker.count)
            focused,_:=core.get(focus,body)
            if door,is_door:=core.get(doors,focused.target);is_door {next.hint=door.open?.Close_Door:.Open_Door}
            if swatch,is_swatch:=core.get(swatches,focused.target);is_swatch {
                next.hint=.Swatch
                // Its name is that of its file.
                materials:=SWATCH_MATERIALS
                path:=materials[swatch_index(swatch)]
                base.text_set(next.material[:],path[strings.last_index_byte(path,'/')+1:len(path)-len(".mat")])
            }
            next.captioned=exhibit_caption(next.caption[:],exhibits,worlds,names,placed.position)
        }
        if hud.ptr^!=next {core.edit_at(huds,displays.row)^=next}
    }
}

@(private)
glow_set :: proc(tints:^core.Table(render.Material_Values),entity:core.Entity,emission:[3]f32) {
    if at:=core.row_of(tints,entity);at>=0 && core.view_at(tints,at).emission!=emission {
        core.edit_at(tints,at).emission=emission
    }
}
