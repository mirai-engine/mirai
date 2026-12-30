package playtest_editor

import "base:runtime"
import "core:fmt"
import "core:math/linalg"
import "core:slice"
import "core:strings"
import "mirai:asset"
import "mirai:cook/author"
import img "mirai:cook/image"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/api"
import egui "mirai:engine/gui"
import input "mirai:engine/input"
import erender "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:host"
import "mirai:std/anim"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:std/serial"

// A preflight of a scene or of the game that plays, read from the world and
// its assets: the red flags a person sees in the first minute (problems,
// materials that draw black or nearly all blended, a material, effect or
// post-process layer whose program the shaders do not have, a mesh drawn far
// from its size or from that of the others of its mesh, animations without
// their asset, a menu whose cursor the game holds, a transform that is not
// finite, a frame over budget, a frame mostly clipped or crushed, an exposure
// still adapting in the first frames, an effect that shows nothing, a rig that
// plays and does not move, a bone that jumps, an attachment off its bone), each
// with its entity, what is wrong and the fix. What the plugins simulate they
// check through editor.Audit_Provider.

AUDIT_FLAGS :: 64
@(private) AUDIT_BLEND_MESHES :: 20      // mesh entities from which the share of blended ones counts
@(private) AUDIT_COSTS :: 3               // costliest parts a frame over budget names
@(private) AUDIT_STATUS_ANSWER :: 256*1024
// A frame is crushed when this share of it is under img.BLACK_LUMA (0.02
// linear, about 38 of 255 shown): a night scene keeps more than a tenth of it
// above that in its lights, its sky and the ground they light.
@(private) AUDIT_CRUSHED_PERCENT :: f32(90)
// A frame is clipped when more than half of it has a channel at 254 or more
// and its median pixel is near white: snow and an overcast sky stay under half,
// and a saturated color clips one channel at a darker luminance.
@(private) AUDIT_CLIPPED_PERCENT :: f32(50)
@(private) AUDIT_CLIPPED_LUMA :: f32(0.8) // linear luminance of the median pixel of a clipped frame
@(private) AUDIT_FRAME_SIZE :: 256        // pixels of the width of the frame the audit measures
@(private) AUDIT_FRAME_FILE :: ".mirai/captures/audit-frame.png"
// Pixels of the frame of AUDIT_FRAME_SIZE an effect changes under which nobody
// sees it: a spot of 4 by 4. A pixel changes when a channel moves by more than
// AUDIT_PIXEL_STEP of 255: past the noise of dithering and the shift of the
// whole frame (up to 9) when an effect leaves what the exposure meters.
// Judged only of an effect whose particles cover AUDIT_SHOWN_PIXELS or more: far
// away, a few pixels are all an effect should take.
@(private) AUDIT_UNSEEN_PIXELS :: 16
@(private) AUDIT_SHOWN_PIXELS :: 4*AUDIT_UNSEEN_PIXELS
@(private) AUDIT_PIXEL_STEP :: 16
@(private) AUDIT_EFFECTS :: 8             // effects in view the audit measures, each with two frames more
// A mesh drawn evenly more than this many times larger than its size is in
// other units: inches for meters are 39, centimeters 100; what a level scales a
// prop by stays under it. Smaller is not: a mesh in centimeters is drawn at
// 0.01 of them by the import, at its size; and a ground stretched on two axes
// is not even.
@(private) AUDIT_SCALE_UNITS :: f32(30)
// Of the median scale of the others of its mesh, past which one is out of
// place among them (a fish 100 times its school); from AUDIT_SCALE_KIN_COUNT of them.
@(private) AUDIT_SCALE_KIN :: f32(10)
@(private) AUDIT_SCALE_KIN_COUNT :: 3
@(private) AUDIT_STILL :: f32(1e-5)       // m a bone moves in a tick under which it stays
@(private) AUDIT_FROZEN_TICKS :: 3        // ticks a rig plays with no bone moving before it is frozen
@(private) AUDIT_SNAP_SHARE :: f32(0.5)   // of the size of a rig, a bone moving more in one tick jumps
@(private) AUDIT_SNAP_LEAST :: f32(0.25)  // m, the least move in one tick that is a jump
@(private) AUDIT_VRAM_WARN_SHARE :: f32(0.9) // share of driver VRAM budget from which audit warns
@(private) AUDIT_SHADOW_LIGHTS_WARN :: 16    // shadow-casting Point_Light / Spot_Light entities above which audit warns

Audit_World :: enum u8 {Auto,Document,Game}

Audit_Severity :: enum u8 {Error,Warn,Info}

Audit_Flag :: struct {
    severity:Audit_Severity,
    area:editor.Audit_Area,
    code:string `mirai:"label=The cause as <area>.<cause>, or the code of a core.report problem"`,
    entity:string `mirai:"optional,label=The name of the entity it is about; absent when it is about the world"`,
    message:string `mirai:"label=What is wrong"`,
    fix:string `mirai:"optional,label=How to fix it; absent when message says it"`,
}

Audit_Summary :: struct {
    entities:int,
    mesh_entities:int `mirai:"label=Entities with a Mesh_Renderer"`,
    blend_entities:int `mirai:"label=Of those, the ones that draw a material of alpha_mode Blend"`,
    textures_pending:int `mirai:"label=Textures still streaming"`,
    problems:int `mirai:"label=core.report problems of the world"`,
    mouse_captured:bool `mirai:"label=The game holds the mouse (hidden cursor, relative motion) as it does in its own window"`,
    ui_buttons_visible:int `mirai:"label=Buttons of the top screen of the focused player that show and can be pressed"`,
    keyboard_consumed:bool `mirai:"label=An interface of the game has the keyboard"`,
    frame_luma:f32 `mirai:"optional,label=Mean linear luminance of the frame of the game, 0 to 1; absent without a GPU"`,
    gpu_ms:f32 `mirai:"optional,label=GPU time of the last viewport frame in ms; absent without a GPU"`,
    gpu_used_mb:f32 `mirai:"optional,label=GPU memory held by the editor in MB"`,
    gpu_budget_mb:f32 `mirai:"optional,label=Driver GPU memory budget in MB"`,
    host_memory:int `mirai:"optional,label=GPU-local resources spilled to system RAM because VRAM was full"`,
    effects_measured:int `mirai:"optional,label=Effects in view whose pixels the audit counted, each by a frame without it"`,
    rigs:int `mirai:"optional,label=Rigs whose bones the ticks watched"`,
    camera_player_distance:f32 `mirai:"optional,unit=m,label=Euclidean distance in meters from the active camera to the focused player body; absent when no player body or camera exists"`,
}

Api_Scene_Audit_Params :: struct {
    world:Audit_World `mirai:"optional,label=Auto: the game of the caller while one plays, else the document"`,
    blend_ratio_warn:f32 `mirai:"optional,min=0,max=1,label=Share of the mesh entities drawing a Blend material from which it warns"`,
}

Api_Play_Audit_Params :: struct {
    ticks:int `mirai:"optional,min=0,max=300,label=Fixed ticks to run first as play.step runs them with no input; the checks read the game after them"`,
    frame_ms_budget:f32 `mirai:"optional,min=0,unit=ms,label=Longest whole frame of the application; 0: off"`,
    blend_ratio_warn:f32 `mirai:"optional,min=0,max=1,label=Share of the mesh entities drawing a Blend material from which it warns"`,
    player:int `mirai:"optional,min=0,max=3,label=The run of that player of a game a turn plays on the network"`,
}

Api_Audit :: struct {
    passed:bool `mirai:"label=No flag of severity Error"`,
    flags:[]Audit_Flag `mirai:"label=Errors first"`,
    total_errors:int,
    total_warnings:int,
    total_info:int,
    truncated:int `mirai:"optional,label=Findings omitted from flags but included in the totals"`,
    summary:Audit_Summary,
}

@(private)
audit_api_register :: proc(s:^editor.Session) {
    scene:=Api_Scene_Audit_Params{blend_ratio_warn=0.25}
    play:=Api_Play_Audit_Params{frame_ms_budget=33.3,blend_ratio_warn=0.25}
    // play.audit draws the game and times its frames: as capture, it waits for the GPU work of the
    // other programs no person runs, and its turn says it works meanwhile (Draws).
    editor.api_method_register(s,{params=type_info_of(Api_Scene_Audit_Params),result=type_info_of(Api_Audit),name="scene.audit",summary="Red flags of the document or of the game that plays, read from its world and assets, each with its entity and fix: core.report problems, transforms that are not finite, materials that draw black or a scene nearly all blended, a material, effect or post-process layer whose program the shaders do not have, a mesh drawn far from its size or from the others of its mesh, animations whose asset is missing or of another kind, and an attachment far from its bone.",defaults=&scene,flags={.Read_Only},run=api_scene_audit})
    editor.api_method_register(s,{params=type_info_of(Api_Play_Audit_Params),result=type_info_of(Api_Audit),name="play.audit",summary="The checks of scene.audit on the game of the caller and those of a game that plays: buttons on screen while the game holds the mouse, a screen that is not modal holding the keyboard, collapsed UI nodes, clipped or overlapping controls, unreachable focus and overflowing text, textures still streaming, a frame over budget with its costliest parts and, with a GPU, a frame mostly clipped white or crushed black, a window whose exposure is still adapting while the frame metered at once is not clipped, and an effect in view with particles alive that changes no pixel of the frame; with ticks it first runs those ticks, watching for a stuck player, a rig that plays and does not move and a bone that jumps in one tick.",defaults=&play,flags={.Draws},run=api_play_audit})
}

@(private)
Audit :: struct {
    s:^editor.Session,
    w:core.World_Ref,
    allocator:runtime.Allocator,
    flags:[dynamic]Audit_Flag,
    totals:[Audit_Severity]int,
    summary:Audit_Summary,
}

@(private)
Audit_Cost :: struct {name:string,ms:f32}

// What engine.status says that the audit reads.
@(private)
Audit_Status :: struct {
    gpu_ms:f32,
    gpu_memory:editor.Api_Gpu_Memory,
    textures:struct {pending:int},
    gpu_timings:[]Audit_Cost,
    functions:[]Audit_Cost,
}

@(private)
audit_add :: proc(a:^Audit,f:Audit_Flag) {
    a.totals[f.severity]+=1
    // Keep the first findings of each severity, dropping the least severe tail.
    if len(a.flags)<AUDIT_FLAGS {
        if _,err:=append(&a.flags,f);err!=nil {return}
    } else if f.severity>=a.flags[AUDIT_FLAGS-1].severity {return}
    at:=len(a.flags)-1
    for at>0 && a.flags[at-1].severity>f.severity {
        a.flags[at]=a.flags[at-1]
        at-=1
    }
    a.flags[at]=f
}

@(private)
audit_entity :: proc(a:^Audit,e:core.Entity) -> string {
    return strings.clone(editor.entity_label(a.w,e,context.temp_allocator),a.allocator)
}

// What engine.status answers; empty when it does not. A call of the API runs
// inside this one, so it goes before anything else lives in the scratch.
@(private)
audit_status :: proc(call:^api.Call) -> (status:Audit_Status) {
    buffer:=make([]u8,AUDIT_STATUS_ANSWER,call.allocator)
    text,_,ok:=editor.api_scenario_call(call.server,"engine.status","{}",buffer)
    if !ok {return}
    if serial.text_decode(text,&status,call.allocator,skip_unknown=true)!="" {return {}}
    return
}

// The checks of scene.audit on a world.
@(private)
audit_world :: proc(a:^Audit,blend_ratio:f32) {
    a.summary.entities=len(editor.api_entities_ordered(a.w))
    audit_problems(a)
    audit_non_finite(a)
    sunlit:=false
    if suns:=core.world_table_of(a.w,erender.Sun);suns!=nil {
        for sun,row in suns.values[:core.count(suns)] {
            if core.row_off(suns,row) || sun.illuminance<=0 {continue}
            sunlit ||= sun.illuminance>=10000
            if !sun.shadows && sun.indirect==0 {
                audit_add(a,{severity=.Warn,area=.Render,code="render.sun_flat",entity=audit_entity(a,suns.entities[row]),
                    message="Sun has neither shadows nor indirect light",fix="Enable shadows or increase indirect"})
            }
        }
    }
    audit_materials(a,blend_ratio,sunlit)
    audit_placeholders(a)
    audit_interactions(a)
    audit_shadow_lights(a)
    audit_post_layers(a)
    audit_scales(a)
    audit_animations(a)
    audit_provided(a)
    if distance,ok:=audit_camera_player_distance(a.w);ok {a.summary.camera_player_distance=distance}
}

// Euclidean distance in meters from the active camera to the focused player
// body; false when no camera or focused player body exists or either position
// is non-finite. While a portal has taken the camera and not yet the body, the
// body counts from where the portal takes it in the next tick.
@(private)
audit_camera_player_distance :: proc(w:core.World_Ref) -> (distance:f32,ok:bool) {
    seen:=core.world_storage_of(w,core.View)
    if seen==nil {return}
    entities:=core.world_entities(w)
    if !core.alive(entities,seen.camera) {return}
    _,body:=editor.play_focused(w)
    if !core.alive(entities,body) {return}
    cam:=seen.position
    player:=editor.entity_world(w,body).position
    if seen.ahead!={} {player=(seen.ahead*[4]f32{player.x,player.y,player.z,1}).xyz}
    if !qa_finite(cam[:]) || !qa_finite(player[:]) {return}
    return linalg.length(cam-player),true
}

// What the plugins check of what they simulate.
@(private)
audit_provided :: proc(a:^Audit) {
    found:[editor.PROVIDER_CAPACITY]editor.Audit_Provider
    findings:=make([dynamic]editor.Audit_Finding,context.temp_allocator)
    for provider in found[:editor.provided_all(a.s,found[:])] {
        if provider.audit!=nil {provider.audit(a.s,a.w,&findings,a.allocator)}
    }
    for f in findings {
        flag:=Audit_Flag{severity=f.severity==.Error?.Error:.Warn,area=f.area,code=f.code,message=f.message,fix=f.fix}
        if f.entity!=core.NONE {flag.entity=audit_entity(a,f.entity)}
        audit_add(a,flag)
    }
}

@(private)
audit_problems :: proc(a:^Audit) {
    problems:=host.app_world_storage(a.s.app,a.w.data,core.Problems)
    list:=slice.clone(core.problems_list(problems),context.temp_allocator)
    a.summary.problems=len(list)
    slice.sort_by(list,proc(x,y:core.Problem) -> bool {return x.first<y.first})
    for &p in list {
        f:=Audit_Flag{severity=.Error,area=.Problems,code=strings.clone(core.problem_code(&p),a.allocator),message=strings.clone(core.problem_text(&p),a.allocator)}
        if p.entity!=core.NONE {f.entity=audit_entity(a,p.entity)}
        audit_add(a,f)
    }
}

@(private)
audit_non_finite :: proc(a:^Audit) {
    transforms:=core.world_table_of(a.w,core.Transform)
    if transforms==nil {return}
    first:=core.NONE
    count:=0
    for &t,row in transforms.values[:core.count(transforms)] {
        p,o,e:=t.position,transmute([4]f32)t.rotation,t.scale
        if qa_finite(p[:]) && qa_finite(o[:]) && qa_finite(e[:]) {continue}
        if count==0 {first=transforms.entities[row]}
        count+=1
    }
    if count==0 {return}
    audit_add(a,{severity=.Error,area=.Physics,code="physics.non_finite_transform",entity=audit_entity(a,first),
        message=fmt.aprintf("Its Transform is NaN or infinite (%d entities in all): it vanishes and spreads to what it touches",count,allocator=a.allocator),
        fix="play.history with trace finds the tick and the function that wrote it: guard divisions by a zero length and normalizations of a zero vector"})
}

// Whether so many of the mesh entities draw blended that the scene is: it
// sorts per object, casts no proper shadow and costs the most.
@(private)
audit_blend_heavy :: proc "contextless" (meshes,blended:int,ratio:f32) -> bool {
    return meshes>=AUDIT_BLEND_MESHES && blended>0 && f32(blended)/f32(meshes)>=ratio
}

// The material an id names, when it is loaded; the audit loads nothing.
@(private)
audit_material :: proc(assets:^host.Assets,id:base.Asset_Id) -> ^host.Assets_Material {
    if assets==nil || id=={} {return nil}
    ref,known:=assets.index[id]
    if !known || ref.kind!=.Material {return nil}
    m:=&assets.materials[ref.index]
    return nil if m.failed else m
}

@(private)
audit_mesh :: proc(assets:^host.Assets,id:base.Asset_Id) -> ^host.Assets_Mesh {
    if assets==nil || id=={} {return nil}
    ref,known:=assets.index[id]
    if !known || ref.kind!=.Mesh {return nil}
    m:=&assets.meshes[ref.index]
    return nil if m.failed || m.arriving else m
}

@(private)
audit_materials :: proc(a:^Audit,blend_ratio:f32,sunlit:=false) {
    seen:=make(map[base.Asset_Id]bool,context.temp_allocator)
    renderers:=core.world_table_of(a.w,erender.Mesh_Renderer)
    if renderers==nil {return}
    assets:=a.s.app.assets
    Black :: struct {id:base.Asset_Id,entity:core.Entity,count:int,info:asset.Material_Info}
    black:=make([dynamic]Black,context.temp_allocator)
    unbuilt:=make([dynamic]Black,context.temp_allocator)
    known:=audit_programs_known(a.s.app)
    for &r,row in renderers.values[:core.count(renderers)] {
        e:=renderers.entities[row]
        a.summary.mesh_entities+=1
        mesh:=audit_mesh(assets,r.mesh)
        // A mesh that is not loaded shows the material of its renderer, if any.
        slots:=mesh!=nil?min(int(mesh.slot_count),len(mesh.slot_materials)):1
        given,_:=editor.entity_get(a.w,e,erender.Material_Slots)
        blended:=false
        for i in 0..<slots {
            id:=erender.slot_material(r,given,mesh,i)
            m:=audit_material(assets,id)
            if m==nil {continue}
            if m.info.alpha_mode==.Blend {blended=true}
            if known && audit_program_missing(assets,m,.Surface) {audit_count(&unbuilt,Black{id,e,1,m.info})}
            notes:=author.material_advice(&m.info,sunlit)
            if id not_in seen {
                seen[id]=true
                for note,j in notes[1:] {
                    if note!="" {audit_add(a,{severity=.Warn,area=.Material,entity=audit_entity(a,e),
                        code="material.flat_emission" if j==0 else "material.dim_emission",
                        message=fmt.aprintf("%s: %s",editor.asset_path(a.s,id),note,allocator=a.allocator)})}
                }
            }
            if notes[0]=="" {continue}
            known:=false
            for &b in black {
                if b.id==id {b.count+=1;known=true;break}
            }
            if !known {append(&black,Black{id,e,1,m.info})}
        }
        if blended {a.summary.blend_entities+=1}
    }
    if audit_blend_heavy(a.summary.mesh_entities,a.summary.blend_entities,blend_ratio) {
        audit_add(a,{severity=.Warn,area=.Material,code="material.blend_heavy",
            message=fmt.aprintf("%d of %d mesh entities draw a material of alpha_mode Blend: blended surfaces sort per object, cast no proper shadow and cost the most",a.summary.blend_entities,a.summary.mesh_entities,allocator=a.allocator),
            fix="Give opaque surfaces alpha_mode Opaque and cut-outs Mask; keep Blend for glass, smoke and fades"})
    }
    for &b in black {
        audit_add(a,{severity=.Warn,area=.Material,code="material.black_dielectric",entity=audit_entity(a,b.entity),
            message=fmt.aprintf("%s has base color %.3v, metallic %.2f and no base_color texture: it draws black under any light (%d entities)",editor.asset_path(a.s,b.id),b.info.base_color,b.info.metallic,b.count,allocator=a.allocator),
            fix="Give it its base color or a base_color texture (an import of specular-glossiness that lost the diffuse is the usual cause); a metal takes metallic 1"})
    }
    for &b in unbuilt {
        audit_add(a,{severity=.Error,area=.Material,code="material.program_missing",entity=audit_entity(a,b.entity),
            message=fmt.aprintf("%s names the program %s, which the shaders do not have: it draws with its row of values instead (%d entities)",editor.asset_path(a.s,b.id),base.text_get(b.info.program[:]),b.count,allocator=a.allocator),
            fix="material.program.check says why its source does not compile; fix it, or name a Surface program the shaders have"})
    }
}

// Whether a name reads as a non-primitive gameplay/prop name rather than a
// whitebox, structural or primitive cube (such as Cube, Floor, Wall, Ground,
// Platform, Box, Pillar, Ramp).
@(private)
audit_placeholder_name :: proc(name:string) -> bool {
    if name=="" {return false}
    PRIMITIVE_WORDS :: [?]string{
        "cube","box","floor","wall","ground","platform","pillar","ramp","block","slab","column",
        "ceiling","roof","stair","stairs","step","steps","ledge","panel","tile","beam","post",
        "pedestal","plinth","stand","base","bridge","deck","rail","railing","barrier","blocker",
        "collider","whitebox","greybox","graybox","blockout","primitive","shape","plane","quad",
        "bar","frame","border","trim","cover","divider","support","strut","brace","marker","pad",
        "room","corridor","hall","arch","test","debug","wedge","prism","sphere","cylinder","capsule","cone",
    }
    has_alpha:=false
    lower:=strings.to_lower(name,context.temp_allocator)
    for i:=0;i<len(lower); {
        for i<len(lower) && !((lower[i]>='a' && lower[i]<='z') || (lower[i]>='0' && lower[i]<='9')) {i+=1}
        start:=i
        for i<len(lower) && ((lower[i]>='a' && lower[i]<='z') || (lower[i]>='0' && lower[i]<='9')) {i+=1}
        if start==i {continue}
        word:=lower[start:i]
        // Split trailing digits (e.g. "wall2", "cube01") so numbered primitives match.
        alpha_end:=len(word)
        for alpha_end>0 && word[alpha_end-1]>='0' && word[alpha_end-1]<='9' {alpha_end-=1}
        if alpha_end==0 {continue}
        has_alpha=true
        stem:=word[:alpha_end]
        for prim in PRIMITIVE_WORDS {
            if stem==prim {return false}
        }
    }
    return has_alpha
}

@(private)
audit_has_gameplay_component :: proc(w:core.World_Ref,e:core.Entity) -> bool {
    if w.info==nil || w.data==nil {return false}
    GAMEPLAY_TABLES :: [?]string{
        "Interactable","Interactor","Character","Mind","Smart_Object","Inventory",
        "Equipment","Ability_User","Mount","Agent","Spawn_Point",
    }
    for &ti in w.info.tables {
        if ti.place!=.World || ti.derived || ti.base {continue}
        is_gameplay:=ti.game
        if !is_gameplay {
            for known in GAMEPLAY_TABLES {
                if ti.name==known {is_gameplay=true;break}
            }
        }
        if !is_gameplay {continue}
        t:=cast(^core.Raw_Table)(uintptr(w.data)+ti.offset)
        if row:=core.raw_row(t,e);row>=0 && !core.raw_off(t,row) {return true}
    }
    return false
}

// Entities drawing the bare default cube (no mesh, shape Cube, no material and
// no Material_Slots) that carry gameplay/interaction components or a
// non-primitive name: likely forgotten placeholder art.
@(private)
audit_placeholders :: proc(a:^Audit) {
    renderers:=core.world_table_of(a.w,erender.Mesh_Renderer)
    if renderers==nil {return}
    hidden:=core.world_table_of(a.w,erender.Hidden)
    names:=core.world_table_of(a.w,core.Name)
    for &r,row in renderers.values[:core.count(renderers)] {
        if core.row_off(renderers,row) || r.mesh!={} || r.shape!=.Cube || r.material!={} {continue}
        e:=renderers.entities[row]
        if hidden!=nil && core.has(hidden,e) {continue}
        if slots,has_slots:=editor.entity_get(a.w,e,erender.Material_Slots);has_slots {
            any_slot:=false
            for id in slots.materials {if id!={} {any_slot=true;break}}
            if any_slot {continue}
        }
        // Whitebox cubes intentionally styled with Material_Values (tint/emission/overrides) are not placeholders.
        if mv,has_mv:=editor.entity_get(a.w,e,erender.Material_Values);has_mv {
            authored:=(mv.color!={} && mv.color!=erender.MATERIAL_VALUES_DEFAULT.color) ||
                mv.emission!={} || mv.count>0 || mv.texture_count>0 || mv.overlay_count>0
            if authored {continue}
        }
        name:string
        if names!=nil {
            if n,ok:=core.get(names,e);ok {name=base.text_get(n.text[:])}
        }
        gameplay:=audit_has_gameplay_component(a.w,e)
        if !gameplay && !audit_placeholder_name(name) {continue}
        why:="carries gameplay/interaction components" if gameplay else "has a non-primitive name"
        audit_add(a,{severity=.Warn,area=.Render,code="render.placeholder_mesh",entity=audit_entity(a,e),
            message=fmt.aprintf("It draws a default untextured Cube (no mesh, no material) and %s: looks like placeholder art",why,allocator=a.allocator),
            fix="Assign a .mesh asset or an authored .mat material on Mesh_Renderer"})
    }
}

// A Look target can be a point in the view cone. Sight only tests occlusion.
@(private)
audit_interactions :: proc(a:^Audit) {
    interactables:=core.world_table_of(a.w,scene.Interactable)
    if interactables==nil {return}
    for &it,row in interactables.values[:core.count(interactables)] {
        if core.row_off(interactables,row) || !it.enabled || it.reach>0 {continue}
        audit_add(a,{severity=.Warn,area=.Input,code="interaction.invalid_reach",
            entity=audit_entity(a,interactables.entities[row]),
            message=fmt.aprintf("No player can focus this Interactable with reach %g m",
                it.reach,allocator=a.allocator),
            fix="Set Interactable.reach to a positive distance in meters"})
    }
}

// Scenes with many shadow-casting Point_Light / Spot_Light entities: each local
// shadow caster adds shadow map work.
@(private)
audit_shadow_lights :: proc(a:^Audit) {
    hidden:=core.world_table_of(a.w,erender.Hidden)
    count:=0
    if points:=core.world_table_of(a.w,erender.Point_Light);points!=nil {
        for &l,row in points.values[:core.count(points)] {
            if !core.row_off(points,row) && l.shadows && (hidden==nil || !core.has(hidden,points.entities[row])) {count+=1}
        }
    }
    if spots:=core.world_table_of(a.w,erender.Spot_Light);spots!=nil {
        for &l,row in spots.values[:core.count(spots)] {
            if !core.row_off(spots,row) && l.shadows && (hidden==nil || !core.has(hidden,spots.entities[row])) {count+=1}
        }
    }
    if count<=AUDIT_SHADOW_LIGHTS_WARN {return}
    audit_add(a,{severity=.Warn,area=.Render,code="render.shadow_lights_many",
        message=fmt.aprintf("%d Point_Light/Spot_Light entities cast shadows (threshold %d): local shadow maps add heavy per-frame GPU cost",count,AUDIT_SHADOW_LIGHTS_WARN,allocator=a.allocator),
        fix="Disable shadows (shadows: false) on fill and ambient lights; keep shadows on hero key lights"})
}

@(private)
audit_vram_severity :: proc "contextless" (mem:editor.Api_Gpu_Memory) -> (flagged:bool,severity:Audit_Severity) {
    if mem.host_memory>0 {return true,.Error}
    if mem.budget_mb>0 && mem.used_mb>=AUDIT_VRAM_WARN_SHARE*mem.budget_mb {return true,.Warn}
    return false,.Warn
}

@(private)
audit_vram :: proc(a:^Audit,mem:editor.Api_Gpu_Memory) {
    flagged,severity:=audit_vram_severity(mem)
    if !flagged {return}
    if severity==.Error {
        audit_add(a,{severity=.Error,area=.Render,code="render.vram_spilled",
            message=fmt.aprintf("%d GPU-local resources spilled to system RAM (VRAM %.0f / %.0f MB): frames stall paging over PCIe",mem.host_memory,mem.used_mb,mem.budget_mb,allocator=a.allocator),
            fix="profile.gpu_memory shows the largest allocations; lower texture pool, shadow map or render target budgets"})
        return
    }
    audit_add(a,{severity=.Warn,area=.Render,code="render.vram_spilled",
        message=fmt.aprintf("GPU memory is near driver budget (%.0f / %.0f MB, %.0f%%): further allocations may spill to system RAM",mem.used_mb,mem.budget_mb,mem.used_mb/mem.budget_mb*100,allocator=a.allocator),
        fix="profile.gpu_memory shows the largest allocations; trim texture pool or shadow budgets before VRAM spills"})
}

// Counts one more of what a list holds by its id, or adds it.
@(private)
audit_count :: proc(list:^[dynamic]$T,item:T) {
    for &known in list {
        if known.id==item.id {known.count+=1;return}
    }
    append(list,item)
}

// Whether a material names a program the shaders have not in that domain
// (nor, for a Surface, as a PostProcess one); false without a renderer.
@(private)
audit_program_missing :: proc(assets:^host.Assets,m:^host.Assets_Material,domain:erender.Program_Domain) -> bool {
    if assets==nil || assets.renderer==nil || m.info.program[0]==0 {return false}
    if host.assets_material_program(assets,m,domain)!=nil {return false}
    return domain!=.Surface || host.assets_material_program(assets,m,.Postprocess)==nil
}

// Whether the renderer knows the programs of the project: not while their
// shaders are loaded or compiled, when every program would seem missing.
@(private)
audit_programs_known :: proc(app:^host.App) -> bool {
    return app!=nil && app.renderer!=nil && app.renderer.programs.loaded && host.app_pending(app).programs==0
}

// The layers of the View_Volumes whose material draws no PostProcess program:
// the effect is never drawn. A volume the renderer already reported as
// render.postprocess while the game plays comes through audit_problems instead.
@(private)
audit_post_layers :: proc(a:^Audit) {
    volumes:=core.world_table_of(a.w,erender.View_Volume)
    assets:=a.s.app.assets
    if volumes==nil || assets==nil || !audit_programs_known(a.s.app) {return}
    problems:=host.app_world_storage(a.s.app,a.w.data,core.Problems)
    for &volume,row in volumes.values[:core.count(volumes)] {
        e:=volumes.entities[row]
        if problems!=nil && core.problem_find(problems,e,"render.postprocess")!=nil {continue}
        for layer,at in volume.layers {
            if !layer.enabled || layer.material=={} {continue}
            m:=audit_material(assets,layer.material)
            if m==nil || m.info.program[0]!=0 && !audit_program_missing(assets,m,.Postprocess) {continue}
            program:=base.text_get(m.info.program[:])
            why:=fmt.tprintf("names the program %s, which the shaders do not have as a PostProcess program",program) if program!="" else "names no program"
            audit_add(a,{severity=.Error,area=.Render,code="render.post_process_program",entity=audit_entity(a,e),
                message=fmt.aprintf("Its post-process layer %d draws %s, which %s: the layer draws nothing",at,editor.asset_path(a.s,layer.material),why,allocator=a.allocator),
                fix="material.program.check says why its source does not compile; give the material a program of the shaders made with `//! mirai postprocess`"})
        }
    }
}

// Whether a scale draws a mesh in other units: beyond AUDIT_SCALE_UNITS
// (mm.scale_beyond), growing it about as much on every axis.
@(private)
audit_scale_far :: proc "contextless" (scale:[3]f32) -> bool {
    far,beyond:=mm.scale_beyond(scale,AUDIT_SCALE_UNITS)
    smallest:=min(abs(scale.x),abs(scale.y),abs(scale.z))
    return beyond && far>1 && far<=2*smallest
}

// Mesh entities drawn far from the size of their mesh (audit_scale_far) or
// from the others that draw the same mesh.
@(private)
audit_scales :: proc(a:^Audit) {
    renderers:=core.world_table_of(a.w,erender.Mesh_Renderer)
    if renderers==nil {return}
    Drawn :: struct {mesh:base.Asset_Id,entity:core.Entity,scale:f32}
    drawn:=make([dynamic]Drawn,context.temp_allocator)
    Far :: struct {id:base.Asset_Id,entity:core.Entity,count:int,scale:f32}
    far:=make([dynamic]Far,context.temp_allocator)
    for &r,row in renderers.values[:core.count(renderers)] {
        if r.mesh=={} || core.row_off(renderers,row) {continue}
        e:=renderers.entities[row]
        scale:=editor.entity_world(a.w,e).scale
        if !qa_finite(scale[:]) {continue}
        if audit_scale_far(scale) {audit_count(&far,Far{r.mesh,e,1,max(abs(scale.x),abs(scale.y),abs(scale.z))})}
        append(&drawn,Drawn{r.mesh,e,max(abs(scale.x),abs(scale.y),abs(scale.z))})
    }
    for &f in far {
        audit_add(a,{severity=.Error,area=.Render,code="render.scale_far",entity=audit_entity(a,f.entity),
            message=fmt.aprintf("It draws %s at %g times its size (%d entities): a scale of other units",editor.asset_path(a.s,f.id),f.scale,f.count,allocator=a.allocator),
            fix="Give it the scale of its size, or export its source in meters and import it again: the import puts only the scale of a file's root into its meshes"})
    }
    slice.sort_by(drawn[:],proc(x,y:Drawn) -> bool {return x.mesh[0]<y.mesh[0] || x.mesh[0]==y.mesh[0] && x.mesh[1]<y.mesh[1]})
    for first:=0;first<len(drawn);{
        end:=first+1
        for end<len(drawn) && drawn[end].mesh==drawn[first].mesh {end+=1}
        kin:=drawn[first:end]
        first=end
        if len(kin)<AUDIT_SCALE_KIN_COUNT {continue}
        scales:=make([]f32,len(kin),context.temp_allocator)
        for d,i in kin {scales[i]=d.scale}
        slice.sort(scales)
        median:=scales[len(scales)/2]
        if !(median>0) {continue}
        for d in kin {
            relative:=d.scale/median
            ratio,odd:=mm.scale_beyond({relative,relative,relative},AUDIT_SCALE_KIN)
            if !odd {continue}
            audit_add(a,{severity=.Error,area=.Render,code="render.scale_odd",entity=audit_entity(a,d.entity),
                message=fmt.aprintf("It draws %s at %g times the scale of the %d others of that mesh: it is out of place among them",editor.asset_path(a.s,d.mesh),ratio,len(kin)-1,allocator=a.allocator),
                fix="Give it the scale of the others, or of the size it should have"})
        }
    }
}

// The offset of a field of an asset id in a struct a library declares, by name.
@(private)
audit_asset_field :: proc(type:^runtime.Type_Info,name:string) -> (offset:uintptr,found:bool) {
    if type==nil {return}
    s,is_struct:=runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct)
    if !is_struct {return}
    for i in 0..<int(s.field_count) {
        if s.names[i]==name && s.types[i].size==size_of(base.Asset_Id) {return s.offsets[i],true}
    }
    return
}

// The Animation of the animation plugin, read by its fields: whether each
// names a clip or a set the project has.
@(private)
audit_animations :: proc(a:^Audit) {
    table,info:=core.world_table_named(a.w,"Animation")
    if table==nil || info==nil || a.s.app.assets==nil {return}
    source,has_source:=audit_asset_field(info.info,"asset")
    library,has_library:=audit_asset_field(info.info,"library")
    if !has_source {return}
    registry:=&a.s.app.assets.registry
    for row in 0..<core.raw_count(table) {
        value:=uintptr(core.raw_value(table,info.info,row))
        e:=table.entities[row]
        clip:=(cast(^base.Asset_Id)(value+source))^
        if clip=={} {
            audit_add(a,{severity=.Warn,area=.Animation,code="animation.no_source",entity=audit_entity(a,e),message="Its Animation names no asset: it plays nothing",fix="Give asset a .anim clip or a .character set"})
            continue
        }
        audit_animation_asset(a,registry,e,clip,"asset")
        if has_library {
            if names:=(cast(^base.Asset_Id)(value+library))^;names!={} {audit_animation_asset(a,registry,e,names,"library")}
        }
    }
}

@(private)
audit_animation_asset :: proc(a:^Audit,registry:^asset.Registry,e:core.Entity,id:base.Asset_Id,field:string) {
    file,found:=asset.registry_find(registry,id)
    if !found {
        text:[base.ASSET_ID_TEXT]u8
        audit_add(a,{severity=.Error,area=.Animation,code="animation.asset_missing",entity=audit_entity(a,e),
            message=fmt.aprintf("Its Animation %s is %s, which no asset of the project is",field,base.asset_id_format(id,text[:]),allocator=a.allocator),
            fix="Point it at a .anim or a .character that asset.list gives, or import the missing file"})
        return
    }
    path:=file.path
    if file.state!=.Asset {
        audit_add(a,{severity=.Error,area=.Animation,code="animation.asset_broken",entity=audit_entity(a,e),
            message=fmt.aprintf("Its Animation %s is %s, which is broken and does not load",field,path,allocator=a.allocator),fix="Import it again from its source"})
        return
    }
    if !strings.has_suffix(path,".anim") && !(field=="asset" && strings.has_suffix(path,".character")) {
        audit_add(a,{severity=.Error,area=.Animation,code="animation.wrong_kind",entity=audit_entity(a,e),
            message=fmt.aprintf("Its Animation %s is %s, which is no %s",field,path,field=="asset"?".anim or .character":".anim",allocator=a.allocator),fix="Point it at a .anim clip or, for asset, a .character set"})
    }
}

// The traps of input a screen sets: buttons on screen while the game holds
// the mouse, which hides the cursor; and the keyboard held by a screen that
// is not modal while the player drives a body, which takes the keys from it.
@(private)
audit_input_traps :: proc "contextless" (buttons:int,captured,modal,keyboard,driving:bool) -> (cursor,keys:bool) {
    return buttons>0 && captured,keyboard && !modal && driving
}

// Whether the game holds the mouse, as engine/gui decides it in its window.
@(private)
audit_mouse_held :: proc(s:^editor.Session,w:core.World_Ref,modal:bool) -> bool {
    seats:=core.world_table_of(w,input.Seat)
    state:=core.world_storage_of(w,input.Seats)
    runtime:=core.world_storage_of(w,input.Seat_States)
    bindings:=core.world_storage_of(w,input.Input_Map)
    actions:=core.actions_of(s.info,input.Look_Action)
    if seats==nil || state==nil || bindings==nil || actions==nil {return false}
    return egui.mouse_wanted(core.read(seats),state,core.ref(runtime),bindings,input.Action(actions.base)+input.Action(input.Look_Action.Look),modal)
}

@(private)
audit_ui_fix :: proc(code:string) -> string {
    switch code {
    case "ui.control_overlap": return "Separate the controls or give an intentional overlay its own z_order."
    case "ui.control_clipped": return "Check the parent clip and screen bounds. Move the control into view or use a Scroll."
    case "ui.text_overflow": return "Allow more width or height, wrap the label or shorten the bound text."
    case "ui.focus_unreachable": return "Inspect play.ui with detail and check the focus scope and blocking layer."
    }
    return "Give the node a width and height or content that sizes it. Hide it while empty."
}

@(private)
audit_ui :: proc(a:^Audit,r:^editor.Run) {
    s:=a.s
    g:=host.app_world_storage(s.app,r.world,egui.Gui)
    if g==nil {return}
    top,shown:=editor.play_ui_screen(s,r,false,context.temp_allocator)
    if shown {
        for b in top.buttons {
            if b.shown && !b.disabled {a.summary.ui_buttons_visible+=1}
        }
    }
    for &surface in g.surfaces {
        if surface.ctx!=nil && surface.shown && surface.keyboard {a.summary.keyboard_consumed=true}
    }
    a.summary.mouse_captured=audit_mouse_held(s,a.w,g.modal_up)
    _,body:=editor.play_focused(a.w)
    cursor,keys:=audit_input_traps(a.summary.ui_buttons_visible,a.summary.mouse_captured,top.modal,a.summary.keyboard_consumed,body!=core.NONE)
    if cursor {
        audit_add(a,{severity=.Error,area=.Input,code="input.cursor_hidden_on_ui",entity=audit_entity(a,top.entity),
            message=fmt.aprintf("%s shows %d buttons while the game holds the mouse: the cursor is hidden and they cannot be clicked",top.screen,a.summary.ui_buttons_visible,allocator=a.allocator),
            fix="Make the screen Modal, which frees the mouse; or, while it shows, let its seat drive no body or bind look to no mouse motion"})
    }
    for node in editor.play_ui_issues(s,r,context.temp_allocator) {
        name:=node.name if node.name!="" else fmt.tprintf("row %d",node.row)
        audit_add(a,{severity=.Warn,area=.Ui,code=node.code,entity=audit_entity(a,node.entity),
            message=fmt.aprintf("%s: %v %s (%.1fx%.1f points) %s",node.screen,node.kind,name,node.rect[2],node.rect[3],node.reason,allocator=a.allocator),
            fix=audit_ui_fix(node.code)})
    }
    if keys {
        audit_add(a,{severity=.Warn,area=.Ui,code="ui.keyboard_held",entity=shown?audit_entity(a,top.entity):"",
            message="A screen that is not Modal holds the keyboard (a field or the focus of navigation) while the player drives a body: the keys go to the interface, not to the game",
            fix="Clear the focus when the screen is not in use or make it Passive; make it Modal while it should take the keys"})
    }
}

@(private)
audit_frame_severity :: proc "contextless" (frame_ms,budget:f32) -> (flagged:bool,severity:Audit_Severity) {
    if budget<=0 || frame_ms<=budget {return false,.Warn}
    return true,.Error if frame_ms>2*budget else .Warn
}

@(private)
audit_frame :: proc(a:^Audit,frame_ms,budget:f32,status:^Audit_Status) {
    measured:=max(frame_ms,status.gpu_ms)
    flagged,severity:=audit_frame_severity(measured,budget)
    if !flagged {return}
    costs:=make([dynamic]Audit_Cost,context.temp_allocator)
    for c in status.functions {append(&costs,Audit_Cost{fmt.tprintf("cpu %s",c.name),c.ms})}
    for c in status.gpu_timings {append(&costs,Audit_Cost{fmt.tprintf("gpu %s",c.name),c.ms})}
    slice.sort_by(costs[:],proc(x,y:Audit_Cost) -> bool {return x.ms>y.ms})
    b:=strings.builder_make(a.allocator)
    if status.gpu_ms>0 {
        fmt.sbprintf(&b,"The last viewport frame took %.1f ms (GPU %.1f ms), over %.1f ms budget",measured,status.gpu_ms,budget)
    } else {
        fmt.sbprintf(&b,"The last frame took %.1f ms, over %.1f",measured,budget)
    }
    for c,i in costs[:min(len(costs),AUDIT_COSTS)] {fmt.sbprintf(&b,"%s %s %.2f ms",i==0?"; costliest:":",",c.name,c.ms)}
    audit_add(a,{severity=severity,area=.Performance,code="performance.frame_over_budget",message=strings.to_string(b),fix="profile.capture says where the time goes; start with the costliest part"})
}

@(private)
audit_finish :: proc(a:^Audit) -> Api_Audit {
    if a.s!=nil && a.s.app!=nil {
        if problem:=host.assets_load_problem(a.s.app.assets);problem!="" {
            audit_add(a,{severity=.Error,area=.Problems,code="asset.invalid",
                message=strings.clone(problem,a.allocator)})
        }
    }
    n:=a.totals
    return {
        passed=n[.Error]==0,flags=a.flags[:],summary=a.summary,
        total_errors=n[.Error],total_warnings=n[.Warn],total_info=n[.Info],
        truncated=n[.Error]+n[.Warn]+n[.Info]-len(a.flags),
    }
}

@(private)
api_scene_audit :: proc(s:^editor.Session,call:^api.Call) {
    p:=api.call_params(call,Api_Scene_Audit_Params)
    r,_:=editor.api_play_run(s,call,0)
    game:=p.world==.Game || p.world==.Auto && r!=nil
    if game && r==nil {editor.api_no_game(call,"or give world Document");return}
    status:=audit_status(call)
    a:=Audit{s=s,w=editor.run_ref(s,r) if game else editor.edited_world(s),allocator=call.allocator}
    a.flags=make([dynamic]Audit_Flag,call.allocator)
    a.summary.textures_pending=status.textures.pending
    a.summary.gpu_ms=status.gpu_ms
    a.summary.gpu_used_mb=status.gpu_memory.used_mb
    a.summary.gpu_budget_mb=status.gpu_memory.budget_mb
    a.summary.host_memory=status.gpu_memory.host_memory
    audit_world(&a,p.blend_ratio_warn)
    audit_vram(&a,status.gpu_memory)
    api.call_result(call,Api_Audit)^=audit_finish(&a)
}

@(private)
api_play_audit :: proc(s:^editor.Session,call:^api.Call) {
    p:=api.call_params(call,Api_Play_Audit_Params)
    r,_:=editor.api_play_run(s,call,p.player)
    if r==nil {editor.api_no_game(call);return}
    stuck:f64
    rigs:=make([dynamic]Audit_Rig,call.allocator)
    if p.ticks>0 {
        stepped:bool
        if stuck,stepped=audit_step(s,call,r,p.ticks,p.player,&rigs);!stepped {return}
        if r,_=editor.api_play_run(s,call,p.player);r==nil {api.call_failf(call,api.SERVER_ERROR,"The game ended during the %d ticks of the audit",p.ticks);return}
    }
    // Capture viewport frame_ms and GPU stats BEFORE api_audit_frame renders the 256px thumbnail.
    draws,overlap:u32
    viewport_frame_ms:=s.app.stats.frame_ms
    status:=audit_status(call)
    if renderer:=s.app.renderer;renderer!=nil {
        for pass in renderer.stats.timings {
            if pass.name=="translucent" {draws+=pass.commands.draws+pass.commands.indirect_draws}
        }
        overlap=renderer.stats.light_lists.longest
    }
    frame,measured:=editor.api_audit_frame(s,call,r,AUDIT_FRAME_SIZE,AUDIT_FRAME_FILE)
    if call.failed {return}
    defer if measured {delete(frame.pixels,s.app.allocator)}
    a:=Audit{s=s,w=editor.run_ref(s,r),allocator=call.allocator}
    a.flags=make([dynamic]Audit_Flag,call.allocator)
    a.summary.textures_pending=status.textures.pending
    a.summary.gpu_ms=status.gpu_ms
    a.summary.gpu_used_mb=status.gpu_memory.used_mb
    a.summary.gpu_budget_mb=status.gpu_memory.budget_mb
    a.summary.host_memory=status.gpu_memory.host_memory
    a.summary.rigs=len(rigs)
    audit_world(&a,p.blend_ratio_warn)
    audit_pressure(&a,draws,overlap)
    audit_vram(&a,status.gpu_memory)
    audit_ui(&a,r)
    if status.textures.pending>0 {
        audit_add(&a,{severity=.Warn,area=.Render,code="render.textures_pending",
            message=fmt.aprintf("%d textures are still streaming: what shows is coarser than it will be",status.textures.pending,allocator=call.allocator),
            fix="Judge the image once they arrive (capture waits for them); if the count stays, the pool of textures is short"})
    }
    if stuck>=API_OBSERVE_STUCK_SECONDS {
        _,body:=editor.play_focused(a.w)
        audit_add(&a,{severity=.Warn,area=.Physics,code="physics.player_stuck",entity=audit_entity(&a,body),
            message=fmt.aprintf("The player asked to move for %.1f s of the ticks and did not move",stuck,allocator=call.allocator),
            fix="play.observe and capture show what holds it: a collider in the way or the ground it stands on"})
    }
    audit_rigs(&a,rigs[:])
    audit_frame(&a,viewport_frame_ms,p.frame_ms_budget,&status)
    if measured {
        stats,_:=img.image_stats(frame,{},context.temp_allocator)
        a.summary.frame_luma=stats.mean_luma
        dark,blown:=audit_exposure(stats)
        if dark {
            audit_add(&a,{severity=.Error,area=.Render,code="render.frame_dark",
                message=fmt.aprintf("The frame of the game is mostly crushed black (%.0f%% of it under %.2f linear, mean luminance %.4f; %s shows it): the player sees next to nothing",stats.black_percent,img.BLACK_LUMA,stats.mean_luma,AUDIT_FRAME_FILE,allocator=call.allocator),
                fix="world exposure in the docs: a camera inside a mesh or with no View, no light or sky, or an exposure far too low; render.inspect_entity tells what draws"})
        }
        if blown {
            audit_add(&a,{severity=.Error,area=.Render,code="render.frame_blown",
                message=fmt.aprintf("The frame of the game is mostly clipped white (%.0f%% of it clipped, median luminance %.2f; %s shows it): the player sees next to nothing",stats.saturated_percent,stats.p50,AUDIT_FRAME_FILE,allocator=call.allocator),
                fix="world exposure in the docs: a light or emission thousands of times too strong, a manual exposure far too high, or an Auto max_ev100 under the light of the scene (about 15 in direct sun)"})
        }
        audit_window_exposure(&a,r,blown)
        audit_effects(&a,call,r,frame)
    }
    api.call_result(call,Api_Audit)^=audit_finish(&a)
}

// Whether a frame is mostly crushed black or mostly clipped white: what the
// player sees is next to nothing, whatever the scene holds.
@(private)
audit_exposure :: proc "contextless" (stats:img.Image_Stats) -> (dark,blown:bool) {
    return stats.black_percent>=AUDIT_CRUSHED_PERCENT,stats.saturated_percent>=AUDIT_CLIPPED_PERCENT && stats.p50>=AUDIT_CLIPPED_LUMA
}

// The first frames of Play in the window: a capture meters its view at once,
// the window adapts its exposure from where it started, its floor or the
// exposure of the editor. Clipped there while the capture is not, the player
// sees white until it adapts.
@(private)
audit_window_exposure :: proc(a:^Audit,r:^editor.Run,captured_blown:bool) {
    app:=a.s.app
    if captured_blown || r.owner!=0 || app.renderer==nil || app.scene[2]<=0 || app.scene[3]<=0 {return}
    pixels,width,height,ok:=host.app_capture_pixels(app,context.temp_allocator)
    if !ok {return}
    window:=img.Image{pixels=pixels,width=width,height=height}
    area:=img.Region{int(app.scene[0]),int(app.scene[1]),int(app.scene[2]),int(app.scene[3])}
    stats,error:=img.image_stats(window,area,context.temp_allocator)
    if error!=.None {return}
    if _,blown:=audit_exposure(stats);!blown {return}
    audit_add(a,{severity=.Error,area=.Render,code="render.exposure_adapting",
        message=fmt.aprintf("The game in the window is mostly clipped white (%.0f%% clipped, exposed at EV100 %.1f) while the same view metered at once is not: its auto exposure starts far below the light of the scene, at the floor of its range, and the first frames of Play are white until it adapts",stats.saturated_percent,app.renderer.stats.ev100,allocator=a.allocator),
        fix="Raise min_ev100 of the exposure of its View_Volume near the EV100 of the scene (about 15 in direct sun), or shorten its adaptation"})
}

// The effects in view with particles alive that change no pixel of the frame:
// each is left out of a frame drawn just before one with it, and the pixels it
// drew are those that differ. Frames further apart differ by what still
// settles (shadows, indirect light). An effect too dim for the exposure, drawn
// behind the scene or with a program that draws nothing shows nothing.
@(private)
audit_effects :: proc(a:^Audit,call:^api.Call,r:^editor.Run,first:img.Image) {
    found:[editor.PROVIDER_CAPACITY]editor.Audit_Provider
    providers:=found[:editor.provided_all(a.s,found[:])]
    views:[]editor.Audit_View
    shown:=make([dynamic]editor.Audit_Shown,call.allocator)
    ends:[editor.PROVIDER_CAPACITY+1]int
    for provider,i in providers {
        if provider.shown!=nil && provider.leave_out!=nil {
            if views==nil {
                ok:bool
                views,ok=editor.audit_views(a.s.app,a.w,first.width,first.height)
                if !ok {api.call_fail(call,api.SERVER_ERROR,"Could not read the game depth for the audit");return}
            }
            if !provider.shown(a.s,a.w,views,&shown) {
                api.call_fail(call,api.SERVER_ERROR,"Could not read the effects of the captured frame")
                return
            }
        }
        ends[i+1]=len(shown)
    }
    for provider,i in providers {
        for &item in shown[ends[i]:ends[i+1]] {
            if a.summary.effects_measured>=AUDIT_EFFECTS {return}
            covered:=item.covered
            if covered<AUDIT_SHOWN_PIXELS {continue}
            provider.leave_out(a.s,a.w,item.entity)
            without,left:=editor.api_audit_frame(a.s,call,r,AUDIT_FRAME_SIZE)
            provider.leave_out(a.s,a.w,core.NONE)
            if !left {return}
            defer delete(without.pixels,a.s.app.allocator)
            frame,measured:=editor.api_audit_frame(a.s,call,r,AUDIT_FRAME_SIZE)
            if !measured {return}
            defer delete(frame.pixels,a.s.app.allocator)
            a.summary.effects_measured+=1
            diff,error:=img.image_diff(frame,without,{},AUDIT_PIXEL_STEP,allocator=context.temp_allocator)
            if error!=.None {continue}
            pixels:=int(diff.over_threshold_percent*f64(diff.pixels)/100+0.5)
            if !audit_unseen(pixels,covered) {continue}
            audit_add(a,{severity=.Error,area=.Render,code="render.effect_unseen",entity=audit_entity(a,item.entity),
                message=fmt.aprintf("Effect %s covers about %d pixels. Removing it changed %d pixels above threshold across the frame (%s).",item.what,covered,pixels,AUDIT_FRAME_FILE,allocator=a.allocator),
                fix="Use particle.instance.inspect to check active layers, occlusion and the draw program. Compare distortion against a contrasting edge in the background."})
        }
    }
}

// Whether an effect that should cover covered pixels of the frame the audit
// measures and changed pixels of it shows nothing.
@(private)
audit_unseen :: proc "contextless" (pixels,covered:int) -> bool {return covered>=AUDIT_SHOWN_PIXELS && pixels<AUDIT_UNSEEN_PIXELS}

// A rig as the ticks of the audit saw it.
@(private)
Audit_Rig :: struct {
    entity,reference:core.Entity,
    placement:mm.Transform,
    bones:[][3]f32,    // m, of the last tick watched, in the space of the entity
    sampled:[][3]f32,  // m, sampled clip pose of the last tick watched, before modifiers
    names:[]string,
    source:u64,
    time:f32,
    from,to:f32,       // s, of the clock of its clip in the ticks it played
    continuous:bool,   // true on the last tick when clip playback advanced without a cut or wrap
    playing:bool,      // in the last tick watched
    extent:f32,        // m, the farthest a bone was from its reference frame
    played:int,        // ticks it played from one to the next with the same bones
    moved:f32,         // m, the most a bone moved in one of those
    jump:f32,          // m, the worst unexpected bone move in one tick
    jump_authored:f32, // m, authored clip move on that tick (0 if cut/wrap/unknown)
    jump_bone,jump_tick:int,
}

@(private) AUDIT_CLIP_STEP_MAX :: f32(0.15) // s, max monotonic clip advance counted as continuous playback

// Judge jumps in the carrier's frame. For a frozen clip the socket moving
// does not count: the rig has to change its own pose.
@(private)
audit_bones_moved :: proc(before,after:[][3]f32,from,to:mm.Transform) -> (most:f32,bone:int,local:f32) {
    if len(before)!=len(after) || len(before)==0 {return 0,-1,0}
    for at,i in before {
        move:=mm.transform_point(to,after[i])-mm.transform_point(from,at)
        if moved:=linalg.length(move);moved>most {most,bone=moved,i}
        local=max(local,linalg.length(after[i]-at))
    }
    return
}

// The offset and byte size of a fixed text array field in a struct, by name.
@(private)
audit_text_field :: proc(type:^runtime.Type_Info,name:string) -> (offset:uintptr,size:int,found:bool) {
    if type==nil {return}
    s,is_struct:=runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct)
    if !is_struct {return}
    for i in 0..<int(s.field_count) {
        if s.names[i]!=name {continue}
        arr,is_arr:=runtime.type_info_base(s.types[i]).variant.(^runtime.Type_Info_Array)
        if is_arr && arr.elem.id==u8 && arr.count>0 {return s.offsets[i],arr.count,true}
    }
    return
}

// Whether a clip holds one pose from a time to another, or over its whole
// length when to is not past from: no value of its keys there is still further
// from the first than AUDIT_STILL for each of the ticks that took.
@(private)
audit_clip_static :: proc(view:asset.Animation_View,clip_index:int,from:f32=0,to:f32=0,ticks:=1) -> bool {
    if clip_index<0 || clip_index>=len(view.clips) {return false}
    clip:=view.clips[clip_index]
    if u64(clip.first_track)+u64(clip.track_count)>u64(len(view.tracks)) {return false}
    still:=AUDIT_STILL*f32(max(ticks,1))
    for &track in view.tracks[clip.first_track:][:clip.track_count] {
        if track.encoding==.Sampled {return false}
        if track.key_count<=1 {continue}
        if u64(track.first_key)+u64(track.key_count)>u64(len(view.keys)) {return false}
        keys:=view.keys[track.first_key:][:track.key_count]
        low,high:=from,to
        if !(high>low) {low,high=keys[0].time,keys[len(keys)-1].time}
        first:=anim.track_evaluate(keys,track.property,low)
        moves :: proc(property:anim.Property,first,value:mm.Vec4,still:f32) -> bool {
            if property==.Rotation {return abs(linalg.dot(first,value))<1-still}
            d:=value-first
            return max(abs(d.x),abs(d.y),abs(d.z),abs(d.w))>still
        }
        // Between its keys a curve can leave the value both have.
        CURVE_STEPS :: 8
        for step in 1..=CURVE_STEPS {
            if moves(track.property,first,anim.track_evaluate(keys,track.property,low+(high-low)*f32(step)/CURVE_STEPS),still) {return false}
        }
        for &k in keys {
            if k.time>low && k.time<high && moves(track.property,first,k.value,still) {return false}
        }
    }
    return true
}

@(private)
Audit_Rig_Status :: enum u8 {Moving,Static_Clip,Frozen}

// Classifies a rig watched across ticks: moving, playing a clip that holds one
// pose in them, or genuinely frozen on a clip that moves.
@(private)
audit_rig_status :: proc "contextless" (played:int,moved:f32,static_clip:bool) -> Audit_Rig_Status {
    if !audit_rig_frozen(played,moved) {return .Moving}
    return .Static_Clip if static_clip else .Frozen
}

// A chooser or a play request can replace both the initial library and clip.
@(private)
audit_rig_source :: proc(a:^Audit,e:core.Entity) -> (library:base.Asset_Id,clip:string) {
    providers:[editor.PROVIDER_CAPACITY]editor.Rig_Provider
    for provider in providers[:editor.provided_all(a.s,providers[:])] {
        if provider.clip==nil {continue}
        if id,name,ok:=provider.clip(a.s,a.w,e);ok {
            return id,strings.clone(base.text_get(name[:]),context.temp_allocator)
        }
    }
    table,info:=core.world_table_named(a.w,"Animation")
    if table==nil || info==nil {return}
    row:=core.raw_row(table,e)
    if row<0 || core.raw_off(table,row) {return}
    source,has_source:=audit_asset_field(info.info,"asset")
    if !has_source {return}
    value:=uintptr(core.raw_value(table,info.info,row))
    id:=(cast(^base.Asset_Id)(value+source))^
    if id=={} {return}
    if off,size,ok:=audit_text_field(info.info,"clip");ok {
        clip=base.text_get((cast([^]u8)(value+off))[:size])
    }
    registry:=&a.s.app.assets.registry
    record,found:=asset.registry_find(registry,id)
    if !found || record.state!=.Asset {return}
    if record.kind==asset.KIND_ANIMATION {return id,clip}
    if record.kind!=asset.fourcc("CHAR") {return}
    if off,ok:=audit_asset_field(info.info,"library");ok {
        if override:=(cast(^base.Asset_Id)(value+off))^;override!={} {return override,clip}
    }
    file:asset.Asset
    if asset.registry_open(registry,record.path,&file)!=.None {return}
    defer asset.asset_close(&file)
    return asset.character_default_library(&file),clip
}

// Whether the clip a rig plays holds one pose over the ticks watched: all of it
// (an idle of one pose) or the part they played (a hold before its end).
@(private)
audit_rig_clip_static :: proc(a:^Audit,rig:^Audit_Rig) -> (static:bool,clip_name:string) {
    if a==nil || a.s==nil || a.s.app==nil || a.s.app.assets==nil {return}
    id,clip_filter:=audit_rig_source(a,rig.entity)
    if id=={} {return}
    registry:=&a.s.app.assets.registry
    record,found:=asset.registry_find(registry,id)
    if !found || record.state!=.Asset || record.kind!=asset.KIND_ANIMATION {return}
    file:asset.Asset
    if asset.registry_open(registry,record.path,&file)!=.None {return}
    defer asset.asset_close(&file)
    view,view_err:=asset.animation_view(&file,&a.s.app.assets.types)
    if view_err!=.None || len(view.clips)==0 {return}
    idx:=-1
    if clip_filter!="" {
        for &c,i in view.clips {
            if base.text_get(c.name[:])==clip_filter {idx=i;break}
        }
    } else {
        idx=0
    }
    if idx<0 {return}
    name:=strings.clone(base.text_get(view.clips[idx].name[:]),context.temp_allocator)
    return audit_clip_static(view,idx,rig.from,rig.to,rig.played),name
}

// Whether a rig that played that many ticks with none of its bones moving
// more than moved shows one pose while it should move.
@(private)
audit_rig_frozen :: proc "contextless" (played:int,moved:f32) -> bool {return played>=AUDIT_FROZEN_TICKS && moved<=AUDIT_STILL}

// Whether a bone that moved jump in one tick, in a rig that reaches extent
// from its reference frame, jumped beyond its continuous authored motion.
@(private)
audit_bone_snap :: proc "contextless" (jump,extent:f32,authored:f32=0) -> bool {
    return jump>max(AUDIT_SNAP_SHARE*extent,AUDIT_SNAP_LEAST) && jump>authored*1.25+AUDIT_SNAP_LEAST
}

// Takes the poses of the rigs of a run after a tick into rigs, through the plugins that pose them.
@(private)
audit_rigs_watch :: proc(s:^editor.Session,r:^editor.Run,tick:int,rigs:^[dynamic]Audit_Rig,allocator:runtime.Allocator) {
    found:[editor.PROVIDER_CAPACITY]editor.Rig_Provider
    poses:=make([dynamic]editor.Rig_Pose,context.temp_allocator)
    w:=editor.run_ref(s,r)
    for provider in found[:editor.provided_all(s,found[:])] {
        if provider.poses!=nil {provider.poses(s,w,&poses,context.temp_allocator)}
    }
    // First determine each rig's clip continuity before checking attached children against carriers.
    rig_index := proc(rigs:[]Audit_Rig,entity:core.Entity) -> int {
        for &known,i in rigs {if known.entity==entity {return i}}
        return -1
    }
    step_continuous:=make([]bool,len(poses),context.temp_allocator)
    for &pose,pi in poses {
        if idx:=rig_index(rigs[:],pose.entity);idx>=0 {
            rig:=&rigs[idx]
            dt_clip:=pose.time-rig.time
            step_continuous[pi]=rig.reference==pose.reference && rig.source==pose.source && !pose.cut && dt_clip>=0 && dt_clip<=AUDIT_CLIP_STEP_MAX
        }
    }
    for &pose,pi in poses {
        idx:=rig_index(rigs[:],pose.entity)
        if idx<0 {
            append(rigs,Audit_Rig{entity=pose.entity,jump_bone=-1})
            idx=len(rigs)-1
        }
        rig:=&rigs[idx]
        most,bone,local:=audit_bones_moved(rig.bones,pose.bones,rig.placement,pose.placement)
        if bone<0 {
            rig.bones=slice.clone(pose.bones,allocator)
            rig.sampled=slice.clone(pose.sampled,allocator)
            rig.names=make([]string,len(pose.names),allocator)
            for name,i in pose.names {rig.names[i]=strings.clone(name,allocator)}
        } else {
            if rig.playing && pose.playing {
                // The clock is of one clip: what it plays next is watched from its own start.
                if rig.source!=pose.source {rig.played,rig.from,rig.to=0,pose.time,pose.time} else {
                    if rig.played==0 {rig.from,rig.to=rig.time,rig.time}
                    rig.played+=1
                    rig.from,rig.to=min(rig.from,pose.time),max(rig.to,pose.time)
                }
                rig.moved=max(rig.moved,local)
            }
            if rig.reference==pose.reference {
                cont:=step_continuous[pi]
                if cont && pose.reference!=pose.entity {
                    carrier_cont:=false
                    for &other,oi in poses {
                        if other.entity==pose.reference {carrier_cont=step_continuous[oi];break}
                    }
                    cont=carrier_cont
                }
                authored:f32
                if cont && len(rig.sampled)==len(pose.sampled) && bone<len(pose.sampled) {
                    authored=linalg.length(mm.transform_point(pose.placement,pose.sampled[bone])-mm.transform_point(rig.placement,rig.sampled[bone]))
                }
                if excess:=most-authored*1.25;excess>rig.jump-rig.jump_authored*1.25 || (rig.jump_bone<0 && most>rig.jump) {
                    rig.jump,rig.jump_authored,rig.jump_bone,rig.jump_tick=most,authored,bone,tick
                }
            }
            copy(rig.bones,pose.bones)
            if len(rig.sampled)==len(pose.sampled) {
                copy(rig.sampled,pose.sampled)
            } else {
                rig.sampled=slice.clone(pose.sampled,allocator)
            }
        }
        rig.playing,rig.reference,rig.placement=pose.playing,pose.reference,pose.placement
        rig.source,rig.time,rig.continuous=pose.source,pose.time,step_continuous[pi]
        for at in pose.bones {rig.extent=max(rig.extent,linalg.length(mm.transform_point(pose.placement,at)))}
    }
}

@(private)
audit_rigs :: proc(a:^Audit,rigs:[]Audit_Rig) {
    for &rig in rigs {
        if audit_bone_snap(rig.jump,rig.extent,rig.jump_authored) {
            name:=rig.jump_bone<len(rig.names) && rig.names[rig.jump_bone]!=""?rig.names[rig.jump_bone]:fmt.tprintf("%d",rig.jump_bone)
            audit_add(a,{severity=.Error,area=.Animation,code="animation.bone_snap",entity=audit_entity(a,rig.entity),
                message=fmt.aprintf("Bone %s moved %.2f m relative to the carrier in tick %d of the audit. The rig extends %.2f m from its origin.",name,rig.jump,rig.jump_tick,rig.extent,allocator=a.allocator),
                fix="Compare animation.history and animation.inspect with the source motion. Check for a loop with root motion, an unblended cut or a sudden change of socket."})
        }
        if audit_rig_frozen(rig.played,rig.moved) {
            static_clip,clip_name:=audit_rig_clip_static(a,&rig)
            switch audit_rig_status(rig.played,rig.moved,static_clip) {
            case .Moving:
            case .Static_Clip:
                named:=fmt.tprintf(" '%s'",clip_name) if clip_name!="" else ""
                audit_add(a,{severity=.Warn,area=.Animation,code="animation.static_clip_playing",entity=audit_entity(a,rig.entity),
                    message=fmt.aprintf("It has playing=true on clip%s, which holds one pose over what was watched of it (%d ticks)",named,rig.played,allocator=a.allocator),
                    fix="Set Animation.playing to false if a static pose is intended, or assign a clip with keyframe motion if it should animate"})
            case .Frozen:
                audit_add(a,{severity=.Warn,area=.Animation,code="animation.rig_frozen",entity=audit_entity(a,rig.entity),
                    message=fmt.aprintf("It played an animation for %d ticks and none of its %d bones moved: it shows one pose",rig.played,max(len(rig.bones)-1,0),allocator=a.allocator),
                    fix="animation.inspect says what it plays and animation.analyze whether its tracks reach the bones of its skeleton: a time that does not advance, or tracks bound to no bone"})
            }
        }
    }
}

// Runs ticks of the run by play.step one at a time, watching the focused body
// and the rigs: the seconds it asked to move without moving, or false after
// failing the call.
@(private)
audit_step :: proc(s:^editor.Session,call:^api.Call,r:^editor.Run,ticks,player:int,rigs:^[dynamic]Audit_Rig) -> (stuck:f64,ok:bool) {
    slot:=playtest_run(s,r)
    watch :: proc(s:^editor.Session,r:^editor.Run,slot:^Playtest_Run) -> f64 {
        if slot==nil {return 0}
        w:=editor.run_ref(s,r)
        _,body:=editor.play_focused(w)
        seconds:f64
        if t:=core.world_storage_of(w,core.Time);t!=nil {seconds=t.seconds}
        at:[3]f32
        if body!=core.NONE {at=editor.entity_world(w,body).position}
        return stuck_watch(&slot.stuck,w,body,at,seconds)
    }
    watch(s,r,slot)
    audit_rigs_watch(s,r,0,rigs,call.allocator)
    buffer:=make([]u8,OBSERVE_STEP_ANSWER,call.allocator)
    after:=r
    for tick in 1..=ticks {
        _,error,called:=editor.api_scenario_call(call.server,"play.step",`{"for":1}`,buffer)
        if !called {api.call_fail(call,error.code,error.message);return}
        after,_=editor.api_play_run(s,call,player)
        if after==nil || after.id!=r.id {return 0,true}
        audit_rigs_watch(s,after,tick,rigs,call.allocator)
    }
    return watch(s,after,playtest_run(s,after)),true
}

@(private)
audit_pressure :: proc(a:^Audit,draws,lights:u32) {
    if draws>100 {
        audit_add(a,{severity=.Warn,area=.Render,code="render.translucent_draws",
            message=fmt.aprintf("%d translucent draws in one frame",draws,allocator=a.allocator),
            fix="Use Mask for cutouts and Opaque for solid surfaces"})
    }
    if lights>16 {
        audit_add(a,{severity=.Warn,area=.Render,code="render.overlapping_lights",
            message=fmt.aprintf("%d lights overlap one light grid cell",lights,allocator=a.allocator),
            fix="Reduce local light ranges or remove redundant fill lights"})
    }
}
