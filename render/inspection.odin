package mirai_render

import "mirai:render/abi"

// The modes of inspection of a view: a part of its surfaces shown instead of
// the lit image, without display transform; what is light, exposed as the view
// is. The Shade stage shows them (shade.comp). An extension shows one of its
// own in the Inspect stage of the view.

// What the shaders of the engine show instead of the lit image.
Debug_View :: abi.Debug_View

// What a view shows instead of its lit image: a mode of the engine, and over
// the image of that mode the passes an extension records in the Inspect stage
// of this view alone. Zero: the lit image. A view inspected leaves out what is
// blended over the opaque scene.
View_Inspection :: struct {
	mode:        Debug_View,
	record:      Stage_Proc,
	user:        rawptr,
	postprocess: Postprocess_Inspect,
}

// Gpu_Frame.debug_view of a view an extension inspects over its lit image:
// past every Debug_View, so that the tonemap shows it as it is.
@(private)
DEBUG_VIEW_EXTENSION :: u32(len(Debug_View))

@(private)
view_inspected :: proc "contextless" (inspection: View_Inspection) -> bool {
	return inspection.mode != .None || inspection.record != nil
}
