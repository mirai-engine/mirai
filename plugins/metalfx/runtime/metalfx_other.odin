#+build !darwin
package metalfx

// MetalFX is a service of macOS: elsewhere no device has it.
@(private)
metalfx_supported :: proc(device:rawptr) -> bool {return false}

@(private)
metalfx_scaler_make :: proc(device:rawptr,frame:Metalfx_Frame) -> (made:Metalfx_Scaler,problem:string) {return {},"MetalFX is a service of macOS"}

@(private)
metalfx_encode :: proc(scaler:Metalfx_Scaler,frame:Metalfx_Frame,command:rawptr,textures:Metalfx_Textures) {}

@(private)
metalfx_native_release :: proc(handle:rawptr) {}
