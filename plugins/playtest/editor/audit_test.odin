package playtest_editor

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:cook/author"
import img "mirai:cook/image"
import "mirai:core"
import "mirai:editor"
import input "mirai:engine/input"
import "mirai:host"
import anim "mirai:std/anim"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:std/serial"

// What the audit flags is a trap and not what a game means: a black that no
// texture, light or metal changes, a scene nearly all blended, a cursor hidden
// over buttons and keys a screen takes from the player, a frame the player
// sees nothing in, a rig that plays and stands still and a bone that leaves
// its place in one tick.
@(test)
the_audit_tells_a_trap_from_what_a_game_means :: proc(t:^testing.T) {
    black:=asset.MATERIAL_DEFAULTS
    black.base_color={0.01,0.01,0.01}
    textured,metal,glowing,unlit,glass,grey:=black,black,black,black,black,asset.MATERIAL_DEFAULTS
    textured.maps.base_color.texture={1,2}
    metal.metallic=1
    glowing.emission={1,0,0}
    unlit.unlit=true
    glass.transmission=1
    grey.base_color={0.2,0.2,0.2}
    Material_Case :: struct {material:asset.Material_Info,black:bool,what:string}
    for c in ([]Material_Case{{black,true,"black dielectric"},{textured,false,"textured"},{metal,false,"metal"},{glowing,false,"emissive"},{unlit,false,"unlit"},{glass,false,"glass"},{grey,false,"grey"}}) {
        m:=c.material
        testing.expectf(t,(author.material_advice(&m,false)[0]!="")==c.black,"%s: black %v",c.what,!c.black)
    }
    Blend_Case :: struct {meshes,blended:int,ratio:f32,heavy:bool}
    for c in ([]Blend_Case{{19,19,0.25,false},{20,5,0.25,true},{20,4,0.25,false},{100,0,0,false},{40,40,1,true}}) {
        testing.expectf(t,audit_blend_heavy(c.meshes,c.blended,c.ratio)==c.heavy,"%v",c)
    }
    Input_Case :: struct {buttons:int,captured,modal,keyboard,driving:bool,cursor,keys:bool}
    for c in ([]Input_Case{
        {2,true,false,false,true,true,false},  // a menu over a game that holds the mouse
        {2,false,false,false,true,false,false},
        {0,true,false,false,true,false,false},  // a game that holds the mouse with no menu
        {0,false,false,true,true,false,true},   // a HUD that kept the focus while the player drives
        {0,false,true,true,true,false,false},   // a Modal screen takes the keys on purpose
        {0,false,false,true,false,false,false}, // no body to drive: the keys are the menu's
    }) {
        cursor,keys:=audit_input_traps(c.buttons,c.captured,c.modal,c.keyboard,c.driving)
        testing.expectf(t,cursor==c.cursor && keys==c.keys,"%v: cursor %v keys %v",c,cursor,keys)
    }
    Frame_Case :: struct {stats:img.Image_Stats,dark,blown:bool,what:string}
    for c in ([]Frame_Case{
        {{black_percent=99.5,mean_luma=0.001},true,false,"a camera inside a wall"},
        {{black_percent=93,mean_luma=0.004,p95=0.03},true,false,"an interior whose exposure is far too low"},
        {{black_percent=60,mean_luma=0.03,p5=0,p95=0.2},false,false,"a night scene with its lights"},
        {{saturated_percent=99,p5=0.95,p50=0.99,mean_luma=0.99},false,true,"a sun a thousand times too strong"},
        {{saturated_percent=72,p5=0.3,p50=0.92,mean_luma=0.8},false,true,"daylight at the exposure of an interior"},
        {{saturated_percent=99,p5=0.05,p50=0.2,mean_luma=0.2},false,false,"a red that saturates one channel"},
        {{saturated_percent=40,p5=0.5,p50=0.75,mean_luma=0.8},false,false,"snow under a bright sky"},
    }) {
        dark,blown:=audit_exposure(c.stats)
        testing.expectf(t,dark==c.dark && blown==c.blown,"%s: dark %v blown %v",c.what,dark,blown)
    }
    rest:=[][3]f32{{0,0,0},{0,1,0},{0,1.6,0},{0.3,1.4,0}}
    walked:=[][3]f32{{0,0,0},{0,1,0.02},{0,1.6,0.01},{0.32,1.38,0.05}}
    headless:=[][3]f32{{0,0,0},{0,1,0},{0,0,0},{0.3,1.4,0}}
    Rig_Case :: struct {before,after:[][3]f32,extent:f32,played:int,snap,frozen:bool,what:string}
    for c in ([]Rig_Case{
        {rest,walked,1.6,10,false,false,"a walk"},
        {rest,rest,1.6,10,false,true,"a clip that plays and does not move it"},
        {rest,rest,1.6,1,false,false,"a clip that just started"},
        {rest,headless,1.6,10,true,false,"a head that drops to the feet in one tick"},
        {rest,rest[:3],1.6,10,false,false,"another skeleton"},
    }) {
        most,bone,local:=audit_bones_moved(c.before,c.after,mm.TRANSFORM_IDENTITY,mm.TRANSFORM_IDENTITY)
        snap:=bone>=0 && audit_bone_snap(most,c.extent)
        frozen:=bone>=0 && audit_rig_frozen(c.played,local)
        testing.expectf(t,snap==c.snap && frozen==c.frozen,"%s: snap %v frozen %v (%.3f m, bone %d)",c.what,snap,frozen,most,bone)
    }
    _,headless_bone,_:=audit_bones_moved(rest,headless,mm.TRANSFORM_IDENTITY,mm.TRANSFORM_IDENTITY)
    testing.expect_value(t,headless_bone,2)
}

@(test)
a_socket_turn_is_distinct_from_a_bone_jumping_or_a_clip_freezing :: proc(t:^testing.T) {
    before:=[][3]f32{{0,0,0},{1,0,0}}
    after:=[][3]f32{{0,0,0},{0,0,1}}
    hand:=mm.Transform{position={0,1.4,0},rotation=1,scale=1}
    turned:=hand
    turned.rotation=mm.quat_axis_angle({0,1,0},mm.PI/2)
    jump,_,local:=audit_bones_moved(before,after,hand,turned)
    testing.expect(t,jump<1e-5 && local>1)
    shifted:=hand
    shifted.position.x+=0.8
    jump,_,local=audit_bones_moved(before,before,hand,shifted)
    testing.expect(t,audit_bone_snap(jump,1) && audit_rig_frozen(10,local))
}

@(test)
authored_fast_motion_is_allowed_while_unauthored_jumps_still_flag :: proc(t:^testing.T) {
    Case :: struct {jump,extent,authored:f32,snap:bool,what:string}
    for c in ([]Case{
        {2.03,2.05,2.02,false,"fast authored dash swing matching source clip"},
        {1.50,2.05,0.02,true,"modifier or IK pop far beyond sampled motion"},
        {1.50,2.05,0.00,true,"unblended cut or loop wrap with zero continuous authored budget"},
        {0.40,1.00,0.00,false,"normal step under snap share"},
    }) {
        testing.expectf(t,audit_bone_snap(c.jump,c.extent,c.authored)==c.snap,"%s: got %v",c.what,!c.snap)
    }
}

@(test)
an_effect_in_view_that_changes_no_pixel_is_unseen :: proc(t:^testing.T) {
    Case :: struct {covered,pixels:int,unseen:bool}
    for c in ([]Case{{0,0,false},{35,2,false},{63,0,false},{64,0,true},{64,15,true},{64,16,false}}) {
        testing.expect_value(t,audit_unseen(c.pixels,c.covered),c.unseen)
    }
}

// A mesh in other units is drawn far from its size; one a level scales by a
// few times is not; one far from the others of its mesh is out of place.
@(test)
a_mesh_drawn_far_from_its_size_is_flagged :: proc(t:^testing.T) {
    Far_Case :: struct {scale:[3]f32,far:bool,what:string}
    for c in ([]Far_Case{
        {{100,100,100},true,"a fish in meters drawn as if in centimeters"},
        {{-100,100,100},true,"the same fish mirrored"},
        {{0.01,0.01,0.01},false,"a mesh in centimeters drawn at its size"},
        {{3,3,3},false,"a rock three times its size"},
        {{500,1,500},false,"a ground stretched on two axes"},
        {{1,-1,1},false,"a mirrored prop"},
    }) {
        testing.expectf(t,audit_scale_far(c.scale)==c.far,"%s: far %v",c.what,!c.far)
    }
    Kin_Case :: struct {ratio:f32,odd:bool,what:string}
    for c in ([]Kin_Case{
        {12,true,"a fish twelve times its school"},
        {0.05,true,"one twenty times smaller"},
        {4,false,"a fish four times its school"},
        {0.49999997/5,false,"a half-scale instance among five-scale peers after matrix decomposition"},
        {10.000001,false,"the upper boundary rounded outward"},
        {0.09999,true,"smaller than the rounding margin"},
        {10.001,true,"larger than the rounding margin"},
    }) {
        _,odd:=mm.scale_beyond({c.ratio,c.ratio,c.ratio},AUDIT_SCALE_KIN)
        testing.expectf(t,odd==c.odd,"%s: odd %v",c.what,!c.odd)
    }
}

@(test)
audit_rejects_invalid_assets_until_repaired :: proc(t:^testing.T) {
    assets:=host.Assets{errors=make([dynamic]host.Assets_Error,context.temp_allocator)}
    app:=host.App{assets=&assets}
    session:=editor.Session{app=&app}
    for c in ([]struct{problem:host.Assets_Problem,detail:asset.Error,text:string}{
        {.Corrupt,.Hash,"hash"},{.Missing,.Not_Found,"Missing mesh"},{.Wrong_Kind,.Invalid,"not a mesh"},{},
    }) {
        failed:=c.text!=""
        if failed {append(&assets.errors,host.Assets_Error{id={1,2},kind=.Mesh,problem=c.problem,detail=c.detail})}
        a:=Audit{s=&session,allocator=context.temp_allocator}
        a.flags=make([dynamic]Audit_Flag,a.allocator)
        result:=audit_finish(&a)
        testing.expect_value(t,result.passed,!failed)
        if failed && testing.expect_value(t,len(result.flags),1) {
            testing.expect_value(t,result.flags[0].code,"asset.invalid")
            testing.expect(t,strings.contains(result.flags[0].message,c.text))
        }
        clear(&assets.errors)
    }
}

@(test)
audit_counts_all_findings_and_keeps_the_most_severe :: proc(t:^testing.T) {
    Case :: struct {info,warnings,spills,truncated:int}
    for c in ([]Case{
        {0,64,0,0}, {0,64,1,1}, {0,80,1,17}, {1,63,1,1}, {64,65,0,65}, {1,1,65,3},
    }) {
        a:=Audit{allocator=context.temp_allocator}
        a.flags=make([dynamic]Audit_Flag,a.allocator)
        for _ in 0..<c.info {audit_add(&a,{severity=.Info})}
        for _ in 0..<c.warnings {audit_add(&a,{severity=.Warn,code="render.placeholder_mesh"})}
        for _ in 0..<c.spills {audit_vram(&a,{host_memory=1})}
        report:=audit_finish(&a)
        testing.expect_value(t,report.passed,c.spills==0)
        testing.expect_value(t,report.total_errors,c.spills)
        testing.expect_value(t,report.total_warnings,c.warnings)
        testing.expect_value(t,report.total_info,c.info)
        testing.expect_value(t,report.truncated,c.truncated)
        testing.expect_value(t,len(report.flags),AUDIT_FLAGS)
        for flag,i in report.flags {
            want:=i<c.spills?"render.vram_spilled":"render.placeholder_mesh"
            testing.expect_value(t,flag.code,want)
        }
    }
}

@(test)
audit_vram_frame_and_placeholder_name_rules :: proc(t:^testing.T) {
    Vram_Case :: struct {mem:editor.Api_Gpu_Memory,flagged:bool,severity:Audit_Severity,what:string}
    for c in ([]Vram_Case{
        {{0,0,0},false,.Warn,"no driver data"},
        {{4000,8000,0},false,.Warn,"healthy usage"},
        {{7199,8000,0},false,.Warn,"just under 90%"},
        {{7200,8000,0},true,.Warn,"at 90% budget"},
        {{7800,8000,0},true,.Warn,"near budget"},
        {{4000,8000,1},true,.Error,"spilled to host memory"},
        {{0,0,2},true,.Error,"spilled without budget"},
        {{0,0,0},false,.Warn,"last spilled allocation released"},
    }) {
        flagged,sev:=audit_vram_severity(c.mem)
        testing.expectf(t,flagged==c.flagged && (!flagged || sev==c.severity),"%s: got (%v,%v)",c.what,flagged,sev)
    }

    Frame_Case :: struct {ms,budget:f32,flagged:bool,severity:Audit_Severity,what:string}
    for c in ([]Frame_Case{
        {20,0,false,.Warn,"budget off"},
        {33.3,33.3,false,.Warn,"at budget"},
        {40,33.3,true,.Warn,"over budget under 2x"},
        {66.6,33.3,true,.Warn,"exactly 2x budget"},
        {66.7,33.3,true,.Error,"over 2x budget"},
    }) {
        flagged,sev:=audit_frame_severity(c.ms,c.budget)
        testing.expectf(t,flagged==c.flagged && (!flagged || sev==c.severity),"%s: got (%v,%v)",c.what,flagged,sev)
    }

    Name_Case :: struct {name:string,placeholder:bool}
    for c in ([]Name_Case{
        {"",false},
        {"Cube",false},
        {"Cube_01",false},
        {"Floor",false},
        {"Wall",false},
        {"Wall_North_02",false},
        {"South wall west, inner",false},
        {"Thrown cube",false},
        {"Ground",false},
        {"Platform",false},
        {"Box",false},
        {"Pillar",false},
        {"Ramp",false},
        {"Hero",true},
        {"TreasureChest",true},
        {"Merchant",true},
        {"Door",true},
        {"Placeholder_Prop",true},
    }) {
        testing.expectf(t,audit_placeholder_name(c.name)==c.placeholder,"%q: got %v want %v",c.name,!c.placeholder,c.placeholder)
    }
}

@(test)
static_clip_playing_is_distinct_from_rig_frozen :: proc(t:^testing.T) {
    q_id:=mm.Vec4{0,0,0,1}
    q_neg:=mm.Vec4{0,0,0,-1}
    q_turn:=mm.Vec4{0,0.70710677,0,0.70710677}
    Clip_Case :: struct {
        what:string,
        property:anim.Property,
        encoding:anim.Key_Encoding,
        keys:[]anim.Keyframe,
        static:bool,
    }
    for c in ([]Clip_Case{
        {"zero keys",.Position,.Raw,nil,true},
        {"single keyframe",.Position,.Raw,{{time=0,value={1,2,3,0}}},true},
        {"two identical position keys",.Position,.Raw,{{time=0,value={1,2,3,0}},{time=1,value={1,2,3,0}}},true},
        {"two identical rotation keys",.Rotation,.Raw,{{time=0,value=q_id},{time=1,value=q_id}},true},
        {"two double-cover identical rotation keys",.Rotation,.Raw,{{time=0,value=q_id},{time=1,value=q_neg}},true},
        {"two moving position keys",.Position,.Raw,{{time=0,value={0,0,0,0}},{time=1,value={0,0.5,0,0}}},false},
        {"two moving rotation keys",.Rotation,.Raw,{{time=0,value=q_id},{time=1,value=q_turn}},false},
        {"constant keys with non-zero cubic slope",.Position,.Raw,{{time=0,value={0,0,0,0},interpolation=.Cubic,tangents=true,out_slope={1,0,0,0}},{time=1,value={0,0,0,0},interpolation=.Cubic,tangents=true}},false},
        {"sampled stream track",.Position,.Sampled,nil,false},
    }) {
        tracks:=[1]asset.Animation_Track{{property=c.property,encoding=c.encoding,first_key=0,key_count=u32(len(c.keys))}}
        clips:=[1]asset.Animation_Clip{{first_track=0,track_count=1}}
        view:=asset.Animation_View{clips=clips[:],tracks=tracks[:],keys=c.keys}
        testing.expectf(t,audit_clip_static(view,0)==c.static,"%s: got %v want %v",c.what,!c.static,c.static)
    }

    // A clip that moves can hold one pose over the ticks watched: before it starts, or before its end.
    raise:=[]anim.Keyframe{{time=0,value={0,0,0,0}},{time=0.2,value={0,0,0,0}},{time=0.4,value={0,1,0,0}},{time=0.6,value={0,0,0,0}},{time=1.5,value={0,0,0,0}}}
    Window_Case :: struct {what:string,from,to:f32,static:bool}
    for c in ([]Window_Case{
        {"the hold before its end",0.9,1.0,true},
        {"past its last key",1.6,1.7,true},
        {"before it moves",0,0.1,true},
        {"while it moves",0.25,0.3,false},
        {"over the whole move, back where it was",0.1,0.7,false},
        {"a clock that does not advance",0.9,0.9,false},
    }) {
        tracks:=[1]asset.Animation_Track{{property=.Position,key_count=u32(len(raise))}}
        clips:=[1]asset.Animation_Clip{{track_count=1}}
        view:=asset.Animation_View{clips=clips[:],tracks=tracks[:],keys=raise}
        testing.expectf(t,audit_clip_static(view,0,c.from,c.to,3)==c.static,"%s: want static %v",c.what,c.static)
    }

    Status_Case :: struct {played:int,moved:f32,static_clip:bool,want:Audit_Rig_Status,what:string}
    for c in ([]Status_Case{
        {10,0.05,false,.Moving,"moving animated rig"},
        {10,0.05,true,.Moving,"moving rig even if clip flagged static"},
        {2,0,false,.Moving,"under frozen tick threshold"},
        {5,0,true,.Static_Clip,"static 1-key clip playing=true"},
        {5,0,false,.Frozen,"animated clip with stuck rig"},
    }) {
        testing.expectf(t,audit_rig_status(c.played,c.moved,c.static_clip)==c.want,"%s: got %v want %v",c.what,audit_rig_status(c.played,c.moved,c.static_clip),c.want)
    }

    // End-to-end audit_rigs check against real .anim files in a registry.
    folder:=base.test_folder(t,"audit-static-clip")
    if folder=="" {return}
    assets_dir:=fmt.tprintf("%s/assets",folder)
    testing.expect(t,os.make_directory_all(assets_dir)==nil)

    assets:host.Assets
    asset.types_init(&assets.types)
    defer asset.types_destroy(&assets.types)
    STATIC_ANIM_ID :: base.Asset_Id{0x601,1}
    MOVING_ANIM_ID :: base.Asset_Id{0x602,1}
    {
        doc:asset.Document
        err:=asset.animation_document(&doc,&assets.types,{
            id=STATIC_ANIM_ID,
            clips={{name="pose",tracks={{target="Root",property=.Position,keys={{time=0,value={0,1,0,0}}}}}}},
        },context.temp_allocator)
        testing.expect_value(t,err,asset.Error.None)
        defer asset.document_destroy(&doc)
        testing.expect_value(t,asset.document_save(&doc,fmt.tprintf("%s/static.anim",assets_dir)),asset.Error.None)
    }
    {
        doc:asset.Document
        err:=asset.animation_document(&doc,&assets.types,{
            id=MOVING_ANIM_ID,
            clips={{name="walk",tracks={{target="Root",property=.Position,keys={{time=0,value={0,0,0,0}},{time=1,value={0,1,0,0}},{time=2,value={0,1,0,0}}}}}}},
        },context.temp_allocator)
        testing.expect_value(t,err,asset.Error.None)
        defer asset.document_destroy(&doc)
        testing.expect_value(t,asset.document_save(&doc,fmt.tprintf("%s/moving.anim",assets_dir)),asset.Error.None)
    }
    CHARACTER_ID :: base.Asset_Id{0x603,1}
    {
        doc:asset.Document
        asset.document_init(&doc,asset.fourcc("CHAR"),CHARACTER_ID)
        defer asset.document_destroy(&doc)
        info:=struct {animation:base.Asset_Id}{STATIC_ANIM_ID}
        _,err:=asset.document_put_row(&doc,&assets.types,"info",&info)
        testing.expect_value(t,err,asset.Error.None)
        path:=fmt.tprintf("%s/hero.character",assets_dir)
        testing.expect_value(t,asset.document_save(&doc,path),asset.Error.None)
    }
    testing.expect(t,asset.registry_init(&assets.registry,assets_dir,""))
    defer asset.registry_destroy(&assets.registry)
    testing.expect_value(t,asset.registry_scan(&assets.registry),asset.Error.None)

    Test_Anim :: struct {asset:base.Asset_Id,library:base.Asset_Id,clip:[64]u8}
    Test_Rig_World :: struct {
        entities:core.Entities,
        names:core.Table(core.Name),
        animations:core.Table(Test_Anim),
    }
    w:Test_Rig_World
    core.entities_init(&w.entities);defer core.entities_destroy(&w.entities)
    core.table_init(&w.names,"Name");defer core.table_destroy(&w.names)
    core.table_init(&w.animations,"Animation");defer core.table_destroy(&w.animations)
    e_static:=core.create(&w.entities)
    e_frozen:=core.create(&w.entities)
    core.add(&w.names,e_static,core.name_make("LifepodProp"))
    core.add(&w.names,e_frozen,core.name_make("StuckHero"))
    core.add(&w.animations,e_static,Test_Anim{asset=STATIC_ANIM_ID})
    core.add(&w.animations,e_frozen,Test_Anim{asset=MOVING_ANIM_ID})
    core.table_settle(&w.names,&w.entities)
    core.table_settle(&w.animations,&w.entities)

    tables:=[2]core.Table_Info{
        {name="Name",place=.World,type=core.Name,info=type_info_of(core.Name),offset=offset_of(Test_Rig_World,names)},
        {name="Animation",place=.World,type=Test_Anim,info=type_info_of(Test_Anim),offset=offset_of(Test_Rig_World,animations)},
    }
    info:=core.World_Info{entities=offset_of(Test_Rig_World,entities),tables=tables[:]}
    app:=host.App{assets=&assets}
    session:=editor.Session{app=&app}
    audit:=Audit{s=&session,w=core.world_ref(&w,&info),allocator=context.temp_allocator}
    audit.flags=make([dynamic]Audit_Flag,context.temp_allocator)
    bones:=[2][3]f32{{0,0,0},{0,1,0}}
    rigs:=[2]Audit_Rig{
        {entity=e_static,bones=bones[:],played=5,moved=0,jump_bone=-1},
        {entity=e_frozen,bones=bones[:],played=5,moved=0,jump_bone=-1},
    }
    audit_rigs(&audit,rigs[:])
    testing.expect_value(t,len(audit.flags),2)
    if len(audit.flags)==2 {
        testing.expect_value(t,audit.flags[0].code,"animation.static_clip_playing")
        testing.expect_value(t,audit.flags[0].entity,"LifepodProp")
        testing.expect_value(t,audit.flags[1].code,"animation.rig_frozen")
        testing.expect_value(t,audit.flags[1].entity,"StuckHero")
    }

    // The same clip in the ticks of its hold is no stuck rig.
    rigs[1].from,rigs[1].to=1.5,1.6
    clear(&audit.flags)
    audit_rigs(&audit,rigs[1:])
    if testing.expect_value(t,len(audit.flags),1) {testing.expect_value(t,audit.flags[0].code,"animation.static_clip_playing")}

    Test_Provider :: struct {provider:editor.Rig_Provider}
    active:=[1]core.Storage_Info{{
        place=.Editor,info=type_info_of(Test_Provider),
        default=proc(dst:rawptr) {
            (cast(^Test_Provider)dst).provider.clip=proc(
                s:^editor.Session,w:core.World_Ref,e:core.Entity,
            ) -> (library:base.Asset_Id,name:[asset.ANIMATION_NAME_CAPACITY]u8,ok:bool) {
                base.text_set(name[:],"pose")
                return STATIC_ANIM_ID,name,true
            }
        },
    }}
    session.info=&info
    Source_Case :: struct {library:base.Asset_Id,clip:string,playing:bool,code:string}
    for c in ([]Source_Case{
        {{},"",false,"animation.static_clip_playing"},
        {{},"pose",false,"animation.static_clip_playing"},
        {MOVING_ANIM_ID,"",false,"animation.rig_frozen"},
        {MOVING_ANIM_ID,"walk",false,"animation.rig_frozen"},
        {MOVING_ANIM_ID,"walk",true,"animation.static_clip_playing"},
    }) {
        description:=core.edit(&w.animations,e_static)
        description^={asset=CHARACTER_ID,library=c.library}
        base.text_set(description.clip[:],c.clip)
        info.storages=active[:] if c.playing else nil
        clear(&audit.flags)
        audit_rigs(&audit,rigs[:1])
        if testing.expect_value(t,len(audit.flags),1) {
            testing.expectf(t,audit.flags[0].code==c.code,"%v: %v",c,audit.flags[0])
        }
    }
}

@(test)
camera_player_distance_reports_distance_when_present_and_omits_when_absent :: proc(t:^testing.T) {
    Test_Cam_World :: struct {
        entities:core.Entities,
        revisions:[2]u64,
        transforms:core.Table(core.Transform),
        parents:core.Table(core.Parent),
        seats:core.Table(input.Seat),
        players:input.Seats,
        view:core.View,
    }
    tables:=[3]core.Table_Info{
        {name="Transform",place=.World,type=core.Transform,info=type_info_of(core.Transform),offset=offset_of(Test_Cam_World,transforms)},
        {name="Parent",place=.World,type=core.Parent,info=type_info_of(core.Parent),offset=offset_of(Test_Cam_World,parents)},
        {name="Seat",place=.World,type=input.Seat,info=type_info_of(input.Seat),offset=offset_of(Test_Cam_World,seats)},
    }
    storages:=[2]core.Storage_Info{
        {name="Seats",place=.World,type=input.Seats,info=type_info_of(input.Seats),offset=offset_of(Test_Cam_World,players)},
        {name="View",place=.World,type=core.View,info=type_info_of(core.View),offset=offset_of(Test_Cam_World,view)},
    }
    info:=core.World_Info{entities=offset_of(Test_Cam_World,entities),revisions=offset_of(Test_Cam_World,revisions),tables=tables[:],storages=storages[:]}

    Case :: struct {
        what:string,
        has_camera,has_player:bool,
        cam_pos,player_pos:[3]f32,
        want_ok:bool,
        want_dist:f32,
    }
    for c in ([]Case{
        {"third-person camera behind player",true,true,{0,2,5},{0,2,0},true,5},
        {"diagonal 3-4-0 offset",true,true,{4,3,0},{1,-1,0},true,5},
        {"no active camera",false,true,{0,2,5},{0,2,0},false,0},
        {"no focused player body",true,false,{0,2,5},{0,2,0},false,0},
        {"neither camera nor player",false,false,{0,0,0},{0,0,0},false,0},
        {"non-finite camera position",true,true,{math.nan_f32(),0,0},{0,0,0},false,0},
    }) {
        w:Test_Cam_World
        core.entities_init(&w.entities);defer core.entities_destroy(&w.entities)
        core.table_init(&w.transforms,"Transform");defer core.table_destroy(&w.transforms)
        core.table_init(&w.parents,"Parent");defer core.table_destroy(&w.parents)
        core.table_init(&w.seats,"Seat");defer core.table_destroy(&w.seats)
        w.players.local_count=1
        seat:=core.create(&w.entities)
        player:=core.NONE
        if c.has_player {
            player=core.create(&w.entities)
            core.add(&w.transforms,player,core.Transform{position=c.player_pos,rotation=1,scale={1,1,1}})
        }
        core.add(&w.seats,seat,input.Seat{body=player})
        cam:=core.NONE
        if c.has_camera {cam=core.create(&w.entities)}
        w.view=core.View{camera=cam,position=c.cam_pos,rotation=1}
        core.table_settle(&w.transforms,&w.entities)
        core.table_settle(&w.parents,&w.entities)
        core.table_settle(&w.seats,&w.entities)

        dist,ok:=audit_camera_player_distance(core.world_ref(&w,&info))
        testing.expectf(t,ok==c.want_ok,"%s: ok=%v want %v",c.what,ok,c.want_ok)
        if c.want_ok {
            testing.expectf(t,abs(dist-c.want_dist)<1e-4,"%s: dist=%v want %v",c.what,dist,c.want_dist)
        }
    }

    // Sparse JSON serialization keeps camera_player_distance when set and omits it when absent (0).
    present_bytes,present_ok:=serial.text_encode(Audit_Summary{camera_player_distance=4.5},.Line,context.temp_allocator,sparse=true)
    testing.expect(t,present_ok && strings.contains(string(present_bytes),`"camera_player_distance": 4.5`),string(present_bytes))
    absent_bytes,absent_ok:=serial.text_encode(Audit_Summary{},.Line,context.temp_allocator,sparse=true)
    testing.expect(t,absent_ok && !strings.contains(string(absent_bytes),"camera_player_distance"),string(absent_bytes))
}

@(test)
daylight_and_render_pressure_warnings :: proc(t:^testing.T) {
    m:=asset.MATERIAL_DEFAULTS
    m.emission={1,2,3}
    m.maps.base_color.texture={1,1}
    notes:=author.material_advice(&m,true)
    testing.expect(t,notes[1]!="" && notes[2]!="")
    m.maps.emission.texture={2,2}
    testing.expect(t,author.material_advice(&m,false)=={})
    a:=Audit{allocator=context.temp_allocator,flags=make([dynamic]Audit_Flag,context.temp_allocator)}
    audit_pressure(&a,100,16)
    testing.expect_value(t,len(a.flags),0)
    audit_pressure(&a,101,17)
    testing.expect_value(t,a.totals[.Warn],2)
}
