package bioforge_editor

import "mirai:editor"

@(storage)
Bioforge_Api :: struct {provider:editor.Api_Provider}
BIOFORGE_API_DEFAULT :: Bioforge_Api{provider={register=register}}

Recipe_Slot :: struct {
    name:[64]u8,
    folder:[512]u8,
    data:[8192]u8,
    size:int,
    baked:bool,
}

@(storage)
Bioforge_Recipes :: struct {slots:[32]Recipe_Slot}

@(storage)
Bioforge_Panel :: struct {
    fields:Actor_Fields,
    scroll:[2]f32,
    body,face,appearance:bool,
}

BIOFORGE_PANEL_DEFAULT :: Bioforge_Panel{fields=ACTOR_DEFAULT,body=true}
