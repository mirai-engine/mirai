package platform

import "core:testing"

// macOS always says how hot it runs; the other systems never do.
@(test)
the_system_says_its_heat_on_macos_alone :: proc(t:^testing.T) {
    state:=thermal_state()
    when ODIN_OS==.Darwin {
        testing.expectf(t,state!=.Unknown,"macOS gave %v",state)
    } else {
        testing.expect_value(t,state,Thermal_State.Unknown)
    }
}
