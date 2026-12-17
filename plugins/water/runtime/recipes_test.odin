package water

import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import phys "plugins:physics/runtime"

// The seas of the Create menu (recipes/) rise under a wind of 10 m/s as their papers say: each is a sea of
// the model Fourier; the ocean holds Hs = 4 sqrt(m0) of the JONSWAP form with the fetch laws of Hasselmann et
// al. 1973 (alpha, the peak, gamma 3.3) within 5 %, the shallow sea less (TMA), the swell more (the distant sea
// adds its energy), the storm as much (it spreads otherwise and is choppier).
@(test)
the_seas_of_the_recipes_rise_as_their_papers_say :: proc(t:^testing.T) {
    root,found:=os.lookup_env("MIRAI_ROOT",context.temp_allocator)
    if !testing.expect(t,found,"MIRAI_ROOT names the engine: mirai test sets it") {return}
    types:asset.Types
    asset.types_init(&types,context.temp_allocator)
    heights:map[string]f32
    defer delete(heights)
    for name in ([?]string{"water_ocean","water_swell","water_storm","water_shallow_sea"}) {
        scene:asset.Scene
        path:=fmt_path(root,name)
        if !testing.expectf(t,asset.scene_load(&scene,&types,path,context.temp_allocator)==.None && asset.scene_entity_count(&scene)==1,"%s loads, one entity",path) {continue}
        record:=asset.scene_entity(&scene,0)
        default:=phys.FLUID_WAVES_DEFAULT
        waves,has:=asset.scene_get(&scene,record.id,"Fluid_Waves",phys.Fluid_Waves,&default)
        if !testing.expectf(t,has && waves.model==.Fourier,"%s: a sea of the model Fourier",name) {continue}
        sea:=phys.fluid_waves_of(waves,0,{0,10})
        heights[name]=4*phys.spectrum_measure(&sea.spectrum,context.temp_allocator)
        testing.expectf(t,heights[name]>0 && heights[name]<100,"%s: a sea that rises, Hs %v m",name,heights[name])
    }
    U,g:=f64(10),f64(9.81)
    x:=g*f64(phys.FLUID_WAVES_DEFAULT.fetch)/(U*U)
    alpha,peak:=0.076*math.pow(x,-0.22),2*math.PI*3.5*(g/U)*math.pow(x,-0.33)
    m0:f64
    for i in 0..<200000 {
        omega:=0.05+(f64(i)+0.5)*0.0005
        width:=omega<=peak?0.07:0.09
        r:=math.exp(-(omega-peak)*(omega-peak)/(2*width*width*peak*peak))
        m0+=alpha*g*g*math.pow(omega,-5)*math.exp(-1.25*math.pow(peak/omega,4))*math.pow(3.3,r)*0.0005
    }
    law:=f32(4*math.sqrt(m0))
    testing.expectf(t,abs(heights["water_ocean"]/law-1)<0.05,"the ocean: Hs %v m, JONSWAP %v m",heights["water_ocean"],law)
    testing.expectf(t,abs(heights["water_storm"]/heights["water_ocean"]-1)<0.05,"the storm %v m and the ocean %v m",heights["water_storm"],heights["water_ocean"])
    testing.expectf(t,heights["water_swell"]>heights["water_ocean"],"the swell %v m over the ocean %v m",heights["water_swell"],heights["water_ocean"])
    testing.expectf(t,heights["water_shallow_sea"]<heights["water_ocean"],"the shallow sea %v m under the ocean %v m",heights["water_shallow_sea"],heights["water_ocean"])
}

@(private="file")
fmt_path :: proc(root,name:string) -> string {
    return strings.concatenate({root,"/plugins/water/recipes/",name,".prefab"},context.temp_allocator)
}
