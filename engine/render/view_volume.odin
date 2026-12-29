package render

import "mirai:core"
import volume "mirai:engine/volume"
import "mirai:host"
import gpu "mirai:render"
import "mirai:std/base"

// How the views look where they are: a tunnel exposes darker, under water
// the image is tinted, a zone of the game has its effects. Each rules where
// the Volume of its entity says, by its priority. Without a Volume, in the
// whole world, or, on the entity of a Camera, in what is seen through that
// camera (volume.gather_view); without any, VIEW_VOLUME_DEFAULT. The view of
// the game takes them where it is once a frame (render_sync), as the exposure
// of the scene and its effects; a view of its own (a player of a split screen,
// a monitor) takes its exposure where it is (view_volume_expose); a player of
// a split screen, its effects too (view_postprocess_sync). The display
// transform is that of the view of the game, for every view, and so is
// sky_scale: the light of the sky is of the whole world, which changes as the
// camera goes in. The sun and the sky it sees do not change with them.

@(component,replicated,description="How the views look where its Volume is: their exposure, a tint of the image, its effects and how the display shows it. Without a Volume, in the whole world; on the entity of a Camera, only what is seen through that camera.")
View_Volume :: struct {
    exposure:Exposure `mirai:"section=Exposure"`,
    tint:[3]f32 `mirai:"color"`, // multiplies the image before the display: white leaves it as it is
    layers:[POST_PROCESS_CAPACITY]Post_Process_Layer `mirai:"section=Effects"`, // the effects of the image, in order
    display:Display_Transform `mirai:"section=Effects"`, // how the display shows the image: PBR Neutral keeps the colors of materials, AgX the hue of bright saturated light; the scene keeps its brightness with either
    sky_scale:f32 `mirai:"min=0,max=1,section=Light"`, // what of the light of the sky lights the world while the view of the game is in it: less inside a cave, a ship or a windowless room; the sky that shows keeps its own
    zone:volume.Zone,
}

VIEW_VOLUME_DEFAULT :: View_Volume{exposure=EXPOSURE_DEFAULT,tint={1,1,1},sky_scale=1,zone=volume.ZONE_DEFAULT}

// A volume that replaces blends the numbers of what is below into its own by
// its weight, and takes its modes, effects and display transform past half; one that adds adds
// its compensation, multiplies its tint and its sky_scale and puts its effects after.
view_volume_mix :: proc(value:^View_Volume,by:View_Volume,weight:f32,add:bool) {
    if add {
        value.exposure.compensation+=by.exposure.compensation*weight
        value.tint*=1+(by.tint-1)*weight
        value.sky_scale*=1+(by.sky_scale-1)*weight
        if weight<0.5 {return}
        layers:[POST_PROCESS_CAPACITY]Post_Process_Layer
        at:=0
        for layer in value.layers {if layer.enabled || layer.material!={} {layers[at]=layer;at+=1}}
        for layer in by.layers {
            if at==POST_PROCESS_CAPACITY {break}
            if layer.enabled && layer.material!={} {layers[at]=layer;at+=1}
        }
        value.layers=layers
        return
    }
    e,b:=&value.exposure,by.exposure
    lerp :: proc "contextless" (a:^f32,b,w:f32) {a^+=(b-a^)*w}
    lerp(&e.compensation,b.compensation,weight);lerp(&e.aperture,b.aperture,weight)
    lerp(&e.shutter,b.shutter,weight);lerp(&e.iso,b.iso,weight)
    lerp(&e.min_ev100,b.min_ev100,weight);lerp(&e.max_ev100,b.max_ev100,weight)
    lerp(&e.adaptation,b.adaptation,weight)
    value.tint+=(by.tint-value.tint)*weight
    lerp(&value.sky_scale,by.sky_scale,weight)
    if weight>=0.5 {
        e.mode=b.mode
        value.layers=by.layers
        value.display=by.display
    }
}

// How a view at point looks through the camera eye (NONE: none).
view_volume_at :: proc(views:^core.Table(View_Volume,.Read),at:volume.Where,cameras:^core.Table(Camera,$A),eye:core.Entity,point:[3]f32) -> View_Volume {
    return volume.at_view(at,views,cameras,eye,point,VIEW_VOLUME_DEFAULT,view_volume_mix)
}

// The exposure of a view that looks as v says.
view_exposure_of :: proc "contextless" (v:View_Volume) -> core.View_Exposure {
    e:=v.exposure
    if e.mode==.Manual {return {mode=.Manual,ev100=gpu.ev100_of(e.aperture,e.shutter,e.iso),compensation=e.compensation,own=true,tint=v.tint}}
    return {mode=.Auto,compensation=e.compensation,range={e.min_ev100,max(e.min_ev100,e.max_ev100)},adaptation=e.adaptation,own=true,tint=v.tint}
}

// A view of its own takes the exposure of its camera and of where it is.
view_volume_expose :: proc(view:^core.View,views:^core.Table(View_Volume,.Read),at:volume.Where,cameras:^core.Table(Camera,$A)) {
    view.exposure=view_exposure_of(view_volume_at(views,at,cameras,view.look,view.position))
}

// The effects of layers as the renderer runs them: those on whose material
// has a PostProcess program, in order. An enabled layer that cannot draw is a
// problem of the View_Volume that holds it, among views.
postprocess_effects :: proc(a:^host.Assets,layers:[POST_PROCESS_CAPACITY]Post_Process_Layer,views:^core.Table(View_Volume,.Read),problems:^core.Problems) -> (effects:gpu.Postprocess_List) {
    for layer in layers {
        if !layer.enabled || layer.material=={} {continue}
        effect,problem:=host.assets_postprocess(a,layer.material)
        if problem!=.None {
            postprocess_report(a,layer.material,problem,views,problems)
            continue
        }
        effect.after_tonemap,effect.fade=layer.after_tonemap,layer.fade
        effects.entries[effects.count]=effect
        effects.count+=1
    }
    host.assets_commit(a)
    return
}

// Says on the first View_Volume with an enabled layer of material why that
// layer draws nothing, and how to make it draw.
@(private)
postprocess_report :: proc(a:^host.Assets,material:base.Asset_Id,problem:host.Material_Program_Problem,views:^core.Table(View_Volume,.Read),problems:^core.Problems) {
    if views==nil || problems==nil {return}
    for row in 0..<core.count(views) {
        look:=core.at(views,row)
        for layer,i in look.layers {
            if !layer.enabled || layer.material!=material {continue}
            buffer:[base.ASSET_ID_TEXT]u8
            name:=host.assets_name(a,material,&buffer)
            e:=core.entity_at(views,row)
            switch problem {
            case .None:
            case .Material:
                core.report(problems,e,"render.postprocess","layer %d of its View_Volume draws nothing: its material %s does not load (engine.diagnostics says why); give the layer a material that loads, or turn it off",i,name)
            case .No_Program:
                core.report(problems,e,"render.postprocess","layer %d of its View_Volume draws nothing: its material %s names no program; give the material a PostProcess program (`//! mirai postprocess Name`), or turn the layer off",i,name)
            case .Program:
                program:=""
                if m:=host.assets_material(a,material);m!=nil {program=base.text_get(m.info.program[:])}
                core.report(problems,e,"render.postprocess","layer %d of its View_Volume draws nothing: its material %s names %q, which is not a PostProcess program of the project; declare it with `//! mirai postprocess %s` and build the shaders, or name one that is",i,name,program,program)
            }
            return
        }
    }
}

// What a view last gave the renderer of its effects.
View_Postprocess :: struct {
    layers:[POST_PROCESS_CAPACITY]Post_Process_Layer,
    revision,structure:u64, // of the assets then
    given:gpu.Postprocess_List,
}

// Gives the renderer the effects of layers for the view of slot, as
// render.Camera.slot names it (0: the main view; n: the local view of slot
// n - 1), when they, the assets they name (a material or a program loaded
// again or late) or what the renderer holds for the view changed since last.
view_postprocess_sync :: proc(assets:^host.Assets,renderer:^Renderer,slot:int,layers:[POST_PROCESS_CAPACITY]Post_Process_Layer,last:^View_Postprocess,views:^core.Table(View_Volume,.Read),problems:^core.Problems) {
    a,r:=assets,renderer
    if a==nil || r==nil || slot<0 || slot>len(r.view_postprocesses) {return}
    held:=r.postprocesses if slot==0 else r.view_postprocesses[slot-1]
    if last.layers==layers && last.revision==a.revision && last.structure==a.structure && held==last.given {return}
    last.given=postprocess_effects(a,layers,views,problems)
    if slot==0 {gpu.renderer_set_postprocesses(r,last.given)} else {gpu.renderer_set_view_postprocesses(r,slot-1,last.given)}
    last.layers=layers
    last.revision,last.structure=a.revision,a.structure
}
