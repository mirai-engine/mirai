package mirai_physics

import "base:runtime"
import "core:fmt"
import "core:testing"
import "mirai:std/spatial"

// The state of a world is hashed as its bytes lie (world_hash): none of them is padding, whose value a copy may leave
// undefined, in what state_arrays holds, the trees and World_State, or in any struct in them.
@(test)
the_state_of_a_world_has_no_padding :: proc(t:^testing.T) {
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
    w:World
    testing.expect(t,test_world(&w,1,1))
    defer world_destroy(&w)
    for array in state_arrays(&w) {unpadded(t,array.info,fmt.tprint(array.info.id))}
    unpadded(t,type_info_of(spatial.Tree_Node),"Tree_Node")
    unpadded(t,type_info_of(World_State),"World_State")
}
