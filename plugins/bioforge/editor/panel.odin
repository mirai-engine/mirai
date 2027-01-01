package bioforge_editor

import "core:encoding/json"
import "core:fmt"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/history"
import "mirai:editor/kit"
import "mirai:std/base"
import "mirai:ui"
import "eval"

Actor_Fields :: struct {
    name:[64]u8 `mirai:"text"`,
    mode:enum {Human,Creature},
    archetype:eval.Archetype_Kind,
    species:Species,
    limb_graft:Donor,
    seed:u32,
    detail:int `mirai:"min=0,max=2"`,
    activation:f32 `mirai:"min=0,max=1"`,
    stature:f32 `mirai:"min=1450,max=2050,unit=mm"`,
    gender,muscle,weight,shoulders,waist,hips:f32 `mirai:"min=-1,max=1"`,
    head_scale,eye_size,eye_spacing,jaw:f32 `mirai:"min=-1,max=1"`,
    melanin,redness:f32 `mirai:"min=0,max=1"`,
    hair_style:eval.Hair_Kind,
    hair_tint,eye_tint:[3]f32 `mirai:"color"`,
    reuse_outfit_prefab:[1024]u8 `mirai:"text"`,
}

ACTOR_DEFAULT :: Actor_Fields{
    name={0='A',1='c',2='t',3='o',4='r'},stature=1740,melanin=.33,redness=.45,
    hair_tint={.18,.105,.065},eye_tint={.21,.34,.31},detail=1,
}

panel_recipe :: proc(f:^Actor_Fields) -> (r:eval.Recipe) {
    r=eval.recipe_default(f.archetype,0,context.temp_allocator)
    r.name=base.text_get(f.name[:])
    r.hair,r.stature_mm=f.hair_style,f.stature
    r.skin.melanin,r.skin.redness=f.melanin,f.redness
    r.skin.hair_color,r.skin.eye_color=f.hair_tint,f.eye_tint
    r.reuse_outfit_prefab=base.text_get(f.reuse_outfit_prefab[:])
    for t in ([]eval.Trait_Entry{
        {"gender",f.gender},{"muscle",f.muscle},{"weight",f.weight},
        {"shoulder_width",f.shoulders},{"waist_width",f.waist},{"hip_width",f.hips},
        {"head_scale",f.head_scale},{"eye_size",f.eye_size},{"eye_spacing",f.eye_spacing},
        {"jaw_width",f.jaw},
    }) {
        if !eval.recipe_set_trait(&r,t.name,t.value) {return {}}
    }
    return
}

Panel_Action :: enum {Bake,Export}
panel_apply :: proc(s:^editor.Session,state:^Bioforge_Recipes,f:^Actor_Fields,
                    action:Panel_Action) -> (path,problem:string) {
    context.allocator=context.temp_allocator
    name:=base.text_get(f.name[:])
    if !valid_part(name) {return "","Use letters, numbers, '-' or '_' for the actor name"}
    folder:=fmt.tprintf("bioforge/%s",name)
    if f.mode==.Creature {
        params:=Creature_Params{name=f.name,species=f.species,seed=f.seed,detail=f.detail,
                                activation=f.activation,grafts={limbs=f.limb_graft}}
        result:Creature_Result
        problem=write_creature(s,&params,&result)
        return result.sidecar,problem
    }
    r:=panel_recipe(f)
    if !valid_recipe(&r) {return "","Invalid actor settings"}
    switch action {
    case .Export:
        result:Export_Result
        path=fmt.tprintf("source/bioforge/%s.glb",name)
        return path,write_glb(s,&r,path,&result)
    case .Bake:
        actor,valid:=evaluate(&r,2048,context.temp_allocator)
        if !valid || !actor.report.valid {return "","Actor evaluation failed"}
        data,e:=json.marshal(r)
        if e!=nil || len(data)>len(Recipe_Slot{}.data) {return "","Cannot encode recipe"}
        b,issue:=bake_actor(s,&actor,&r,folder,data)
        if issue!="" {return "",issue}
        for &slot in state.slots {if slot.name==f.name {slot={}}}
        return fmt.tprintf("%s.prefab",b.prefix),""
    }
    return
}

@(step="ui",after="editor_panels")
bioforge_panel :: proc(s:^editor.Session,p:^Bioforge_Panel,state:^Bioforge_Recipes,
                       world:core.World_Ref) {
    g:=s.gui
    if !g.begun || editor.playing(s) || editor.watching(s) || !editor.tool_on(s,"bioforge") {return}
    ctx:=g.ctx
    id:=ui.id_derive(ctx,0x62696f66,"panel")
    panel:=editor.tool_panel(g,id)
    room:=ctx.size.y-panel.offset.y-ui.metric(ctx,"margin")-panel.padding[1]-panel.padding[3]
    if ui.panel(ctx,id,panel) {
        ui.id_push(ctx,id);defer ui.id_pop(ctx)
        if ui.scroll_area(ctx,ui.id(ctx,"scroll"),&p.scroll,
                        {height=ui.FIT,max_height=max(room,ui.metric(ctx,"row")),gap=panel.gap}) {
            f:=&p.fields
            defaults:=ACTOR_DEFAULT
            h:=editor.Held_Values{key=u64(id)<<32|1,info=type_info_of(Actor_Fields),
                                  value=f,defaults=&defaults,width=editor.tool_panel_inner(g)}
            kit.section(ctx,"BioForge","Actor & Mode",110)
            for field in ([2]string{"name","mode"}) {editor.held_field_row(s,h,field)}
            if f.mode==.Creature {
                for field in ([5]string{"species","limb_graft","seed","detail","activation"}) {
                    editor.held_field_row(s,h,field)
                }
            } else {
                editor.held_field_row(s,h,"archetype")
                if kit.collapsible(ctx,ui.id(ctx,"body"),"Body",&p.body).open {
                    for field in ([7]string{"stature","gender","muscle","weight",
                                            "shoulders","waist","hips"}) {
                        editor.held_field_row(s,h,field)
                    }
                }
                if kit.collapsible(ctx,ui.id(ctx,"face"),"Face",&p.face).open {
                    for field in ([4]string{"head_scale","eye_size","eye_spacing","jaw"}) {
                        editor.held_field_row(s,h,field)
                    }
                }
                if kit.collapsible(ctx,ui.id(ctx,"appearance"),"Appearance",&p.appearance).open {
                    for field in ([6]string{"melanin","redness","hair_style","hair_tint","eye_tint",
                                            "reuse_outfit_prefab"}) {
                        editor.held_field_row(s,h,field)
                    }
                }
            }
            kit.section(ctx,"Actions")
            for label,i in ([2]string{"Bake Native Assets","Export GLB"}) {
                action:=Panel_Action(i)
                if f.mode==.Creature && action!=.Bake {continue}
                if ui.button(ctx,ui.id(ctx,label),
                             {label=label,variant="field",width=-1,center=true}).clicked {
                    selection:=editor.document_selection(s)
                    if action!=.Export && !history.edits_begin(s.edits,selection,label) {
                        editor.notify(s,"Cannot start BioForge edit");return
                    }
                    path,problem:=panel_apply(s,state,f,action)
                    if action!=.Export {
                        if problem!="" {history.edits_cancel(s.edits,world)}
                        else {history.edits_end(s.edits)}
                    }
                    editor.notify(s,problem if problem!="" else fmt.tprintf("Wrote %s",path))
                }
            }
        }
    }
}
