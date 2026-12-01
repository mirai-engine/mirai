package render

import gpu "mirai:render"

// The look of the images of the project, over what each scene and camera ask
// of theirs.
@(storage,setting)
Look_Settings :: struct {
    exposure_bias:f32 `mirai:"min=-4,max=4,unit=EV"`, // every view is exposed this much above what its meter or its camera gives: +1 doubles its light
}

@(step="render",loops="game editor",before="render_sync")
look_apply :: proc(look:Look_Settings,renderer:^Renderer) {
    if renderer!=nil {gpu.renderer_set_exposure_bias(renderer,look.exposure_bias)}
}
