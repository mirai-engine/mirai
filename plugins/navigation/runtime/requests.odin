package navigation

import "mirai:core"
import mm "mirai:std/math"

// Asks the meshes to be built again inside a box (all of them when empty),
// for what the build does not see change by itself.
Nav_Spaces :: bit_set[Nav_Space]

Nav_Build_Request :: struct {
    box:mm.Aabb,
    want:bool,         // builds nothing again: only asks for the meshes (nav_want)
    spaces:Nav_Spaces, // spaces asked for by nav_want; empty defaults to every space
    class:Nav_Class,   // with a radius: builds nothing again, asks for a class (class_ask)
}

@(storage,queue)
Nav_Build_Requests :: struct {
    using queue:core.Queue(Nav_Build_Request),
}

// Builds again the tiles inside a box, even those whose input did not change; the empty box: every tile.
nav_rebuild :: proc(r:^Nav_Build_Requests,box:=mm.Aabb{}) {
    core.push(&r.queue,Nav_Build_Request{box=box})
}

// Asks for the meshes of `spaces` (all spaces by default) for the next NAV_WANT_TICKS,
// for a game that reads them in a world where nothing asks by itself (Nav_Demand).
nav_want :: proc(r:^Nav_Build_Requests,spaces:=Nav_Spaces{.Surface,.Air,.Water}) {
    core.push(&r.queue,Nav_Build_Request{want=true,spaces=spaces})
}
