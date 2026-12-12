package navigation

import "mirai:core"
import mm "mirai:std/math"

// Asks the meshes to be built again inside a box (all of them when empty),
// for what the build does not see change by itself.
Nav_Build_Request :: struct {
    box:mm.Aabb,
    want:bool, // builds nothing again: only asks for the meshes (nav_want)
}

@(storage,queue)
Nav_Build_Requests :: struct {
    using queue:core.Queue(Nav_Build_Request),
}

// Builds again the tiles inside a box, even those whose input did not change; the empty box: every tile.
nav_rebuild :: proc(r:^Nav_Build_Requests,box:=mm.Aabb{}) {
    core.push(&r.queue,Nav_Build_Request{box=box})
}

// Asks for the meshes of every class for the next NAV_WANT_TICKS, for a game that reads them
// with no Nav_Agent, Nav_Source or Navigation_Bake in the world, which ask by themselves: with
// nothing asking, the meshes build nothing. Asked again while it reads them, they follow the
// collision as it changes.
nav_want :: proc(r:^Nav_Build_Requests) {
    core.push(&r.queue,Nav_Build_Request{want=true})
}
