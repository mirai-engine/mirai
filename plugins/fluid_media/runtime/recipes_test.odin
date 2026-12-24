package fluid_media

import "core:fmt"
import "core:math"
import "core:os"
import "core:testing"
import "mirai:asset"
import phys "plugins:physics/runtime"

// The vessels of the Create menu (recipes/, prefabs of one entity) hold the mass of liquid that fills them to their level at the
// density of their medium (within the 0.5 % of the rounded densities fits/recipes_scene.py takes), at a
// temperature their medium's models hold for.
@(test)
the_vessels_of_the_recipes_fill_to_their_level :: proc(t:^testing.T) {
    root,found:=os.lookup_env("MIRAI_ROOT",context.temp_allocator)
    if !testing.expect(t,found,"MIRAI_ROOT names the engine: mirai test sets it") {return}
    Recipe :: struct {name,medium:string,level:f64}
    recipes:=[?]Recipe{
        {"fluid_media_glass_of_water","water",0.08},
        {"fluid_media_wine_glass","ethanol_water_12_vol",0.06},
        {"fluid_media_wine_bottle","ethanol_water_12_vol",0.27},
        {"fluid_media_beaker_of_mercury","mercury",0.04},
        {"fluid_media_crucible_of_iron","iron",0.08},
    }
    types:asset.Types
    asset.types_init(&types,context.temp_allocator)
    for r in recipes {
        scene:asset.Scene
        path:=fmt.tprintf("%s/plugins/fluid_media/recipes/%s.prefab",root,r.name)
        if !testing.expectf(t,asset.scene_load(&scene,&types,path,context.temp_allocator)==.None && asset.scene_entity_count(&scene)==1,"%s loads, a prefab of one entity (what Create places)",path) {continue}
        record:=asset.scene_entity(&scene,0)
        vessel_default,substance_default:=phys.FLUID_VESSEL_DEFAULT,FLUID_SUBSTANCE_DEFAULT
        vessel,has_vessel:=asset.scene_get(&scene,record.id,"Fluid_Vessel",phys.Fluid_Vessel,&vessel_default)
        substance,has_substance:=asset.scene_get(&scene,record.id,"Fluid_Substance",Fluid_Substance,&substance_default)
        if !testing.expectf(t,has_vessel && has_substance,"%s: a vessel and a substance",r.name) {continue}
        medium:Fluid_Medium
        for m in TEST_MEDIA {if m.name==r.medium {medium=m.medium}}
        T:=f64(substance.temperature)
        testing.expectf(t,medium_holds(medium,T),"%s: %v K is in the range of %s",r.name,T,r.medium)
        held:=f64(vessel.mass)/medium_density(medium,T,f64(substance.pressure))
        // The volume of the profile to the level: frusta, pi (r0^2 h + r0 s h^2 + s^2 h^3 / 3).
        wanted:f64
        for i in 0..<int(vessel.count)-1 {
            a,b:=vessel.profile[i],vessel.profile[i+1]
            if r.level<=f64(a[1]) {break}
            h:=min(r.level,f64(b[1]))-f64(a[1])
            s:=f64(b[0]-a[0])/f64(b[1]-a[1])
            wanted+=math.PI*(f64(a[0])*f64(a[0])*h+f64(a[0])*s*h*h+s*s*h*h*h/3)
        }
        testing.expectf(t,abs(held/wanted-1)<0.005,"%s: %v m3 of liquid, %v to its level",r.name,held,wanted)
    }
}
