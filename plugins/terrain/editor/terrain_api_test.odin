package terrain_editor

import "core:math"
import "core:testing"
import "mirai:editor/api"
import terrain "plugins:terrain/runtime"

// A call that gives a layer a range of its rule turns the rule on; what automatic says wins, and a call about
// anything else leaves it.
@(test)
a_layer_given_a_range_becomes_automatic :: proc(t:^testing.T) {
    for c in ([]struct{raw:string,was,automatic,now:bool}{
        {`{"slope":[35,90]}`,false,false,true},{`{"height":[2,40]}`,false,false,true},
        {`{"slope":[35,90],"automatic":false}`,false,false,false},{`{"slope":[35,90],"automatic":false}`,true,false,false},
        {`{"automatic":true}`,false,true,true},{`{"tiling":2}`,false,false,false},{`{"softness":[1,2]}`,false,false,false},{`{"tiling":2}`,true,false,true},
    }) {
        call:=api.Call{raw=c.raw,allocator=context.temp_allocator}
        p:=Layer_Params{automatic=c.automatic,slope={90,35},height={2,40},tiling=2,softness={1,2}}
        layer:=terrain.LAYER_DEFAULT
        layer.auto.enabled=c.was
        testing.expectf(t,layer_values(&call,&p,&layer) && layer.auto.enabled==c.now,"%s: %v",c.raw,layer.auto.enabled)
        if c.now && !c.was && !c.automatic && layer.auto.slope!=terrain.LAYER_DEFAULT.auto.slope {
            testing.expect(t,abs(layer.auto.slope.x-math.to_radians(f32(35)))<1e-6 && abs(layer.auto.slope.y-math.to_radians(f32(90)))<1e-6)
        }
    }
}
