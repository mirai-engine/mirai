package mirai_physics

import "base:runtime"
import "core:fmt"
import "core:testing"

// The bytes of a fluid are state of the world, hashed as they lie (world_hash): none of them is padding, whose
// value a copy may leave undefined, in Fluid or in any struct it holds.
@(test)
the_state_of_a_fluid_has_no_padding :: proc(t:^testing.T) {
    unpadded :: proc(t:^testing.T,info:^runtime.Type_Info,name:string) {
        s,is_struct:=runtime.type_info_base(info).variant.(^runtime.Type_Info_Struct)
        if !is_struct {
            if a,is_array:=runtime.type_info_base(info).variant.(^runtime.Type_Info_Array);is_array {unpadded(t,a.elem,name)}
            return
        }
        sum:=0
        for i in 0..<int(s.field_count) {
            sum+=s.types[i].size
            unpadded(t,s.types[i],fmt.tprintf("%s.%s",name,s.names[i]))
        }
        testing.expectf(t,sum==info.size,"%s (%v): %d bytes of fields in %d",name,info.id,sum,info.size)
    }
    unpadded(t,type_info_of(Fluid),"Fluid")
    unpadded(t,type_info_of(Ripple_Grid),"Ripple_Grid")
    unpadded(t,type_info_of(Shallow_Grid),"Shallow_Grid")
    unpadded(t,type_info_of(Vof_Grid),"Vof_Grid")
}
