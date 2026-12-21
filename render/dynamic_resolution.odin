package mirai_render

import "core:math"

// Dynamic resolution. Under a frame budget (Settings.frame_budget_ms) the
// views of the window draw a share of their targets at the internal
// resolution, from the top-left corner, which follows the time the GPU took
// for the frames before: the targets keep their size, so nothing is made
// again, and the temporal resolve (TAA or the upscaler of a plugin) takes
// what is drawn to the size the image is shown at. Every pass reads what is
// drawn: dispatches and viewports over Targets.width, loads within
// Gpu_Frame.resolution, samples at screen_uv (scene.slang), the pyramid and
// the upscalers of the frame before at the resolution that frame drew. A
// frame no window shows (a capture) draws all of them, and so does a view
// into a texture.

Dynamic_Resolution :: struct {
	scale:  f32, // of each side of the targets, what the views of the window draw; 0: 1
	gpu_ms: f32, // what the frames before took on the GPU, smoothed, as at scale
	held:   u32, // frames since the scale last changed
}

// The least share of a side of the targets a frame budget may come to.
DYNAMIC_LEAST_MIN :: f32(0.25)
// Of each side of the image a view of the window resolves to, the least share
// dynamic resolution draws, whatever share of it the targets hold: a frame
// budget never multiplies the render scale down past it.
DYNAMIC_SHOWN_LEAST :: f32(0.67)
// Pixels, the longer side first, that the drawn image of a larger view keeps
// while it takes less than DYNAMIC_SHOWN_LEAST of what it is shown at.
DYNAMIC_SHOWN_KEPT :: [2]f32{1920, 1080}
// Of the budget, under what share of it the scale rises: the frames have room.
DYNAMIC_RISE_UNDER :: f32(0.85)
// What the scale rises toward: this share of the budget, short of its edge.
DYNAMIC_RISE_TO :: f32(0.92)
// Frames the scale holds before it falls again, as many as the GPU takes to
// report the frame it changed in, and before it rises, which waits longer so
// that a scene that has just grown dearer does not swing it back and forth.
DYNAMIC_FALL_FRAMES :: u32(4)
DYNAMIC_RISE_FRAMES :: u32(30)
// The most a step takes from each side and gives back to it.
DYNAMIC_FALL_MOST :: f32(0.85)
DYNAMIC_RISE_MOST :: f32(1.05)
// The least change of the scale: smaller ones wait.
DYNAMIC_STEP :: f32(0.01)
// Of a frame slower than the smoothed time, and of a faster one, the share it moves it by.
DYNAMIC_SMOOTH_SLOWER :: f32(0.5)
DYNAMIC_SMOOTH_FASTER :: f32(0.1)

// The scale after a frame that took gpu_ms on the GPU against budget_ms,
// within least and 1: what the frame costs goes with its pixels, the square
// of the scale, so the scale that meets the budget is the square root of
// their ratio. It falls at once past the budget, a step every
// DYNAMIC_FALL_FRAMES, and rises slowly well under it; a frame of no
// measure keeps it. No budget, or a least of 1: all of each side.
dynamic_resolution_next :: proc "contextless" (d: Dynamic_Resolution, gpu_ms, budget_ms, least: f32) -> Dynamic_Resolution {
	least := clamp(least, DYNAMIC_LEAST_MIN, 1) if least == least else 1
	if !(budget_ms > 0) || least >= 1 {return {scale = 1}}
	scale := clamp(d.scale if d.scale > 0 else 1, least, 1)
	next := Dynamic_Resolution{scale = scale, gpu_ms = d.gpu_ms, held = d.held + 1}
	if !(gpu_ms > 0) || math.is_inf(gpu_ms) {return next}
	weight := DYNAMIC_SMOOTH_SLOWER if gpu_ms > d.gpu_ms else DYNAMIC_SMOOTH_FASTER
	next.gpu_ms = gpu_ms if !(d.gpu_ms > 0) else d.gpu_ms + (gpu_ms - d.gpu_ms) * weight
	target := scale
	switch {
	case next.gpu_ms > budget_ms && next.held >= DYNAMIC_FALL_FRAMES:
		target = max(scale * math.sqrt(budget_ms / next.gpu_ms), scale * DYNAMIC_FALL_MOST)
	case next.gpu_ms < budget_ms * DYNAMIC_RISE_UNDER && next.held >= DYNAMIC_RISE_FRAMES:
		target = min(scale * math.sqrt(budget_ms * DYNAMIC_RISE_TO / next.gpu_ms), scale * DYNAMIC_RISE_MOST)
	}
	target = clamp(target, least, 1)
	// A small change waits, but for the last one to either end.
	if abs(target - scale) < DYNAMIC_STEP && target != least && target != 1 {return next}
	if target == scale {return next}
	// The frames after it take what the new scale costs, until they report it.
	next.gpu_ms *= (target / scale) * (target / scale)
	next.scale, next.held = target, 0
	return next
}

// Whether the views of the window follow the frame budget in this frame:
// one no window shows draws all of their targets, as does an image that is
// stretched, not resolved in time.
@(private)
dynamic_resolution_active :: proc "contextless" (r: ^Renderer, frame: Frame_Desc) -> bool {
	return !frame.offscreen && !frame.ui_only && r.settings.taa && r.settings.frame_budget_ms > 0 && r.settings.dynamic_least < 1
}

// What the views of the window draw of their targets this frame, by what the
// GPU took for the last frame it finished (Stats.gpu_ms).
@(private)
dynamic_resolution_apply :: proc(r: ^Renderer, frame: Frame_Desc) {
	active := dynamic_resolution_active(r, frame)
	if active {r.dynamic_resolution = dynamic_resolution_next(r.dynamic_resolution, r.stats.gpu_ms, r.settings.frame_budget_ms, window_dynamic_least(r))}
	scale := r.dynamic_resolution.scale if active && r.dynamic_resolution.scale > 0 else 1
	views_draw_share(&r.main.targets, scale)
	for &view in r.views[:r.view_count] {views_draw_share(&view.targets, scale)}
}

// The share of each side of its targets a view draws: at least 8 pixels, at most all of them.
@(private)
views_draw_share :: proc "contextless" (t: ^Targets, scale: f32) {
	if t.full_width == 0 || t.full_height == 0 {return}
	t.width, t.height = drawn_extent(t.full_width, scale), drawn_extent(t.full_height, scale)
}

// What a side of `full` pixels of the targets draws at scale.
@(private)
drawn_extent :: proc "contextless" (full: u32, scale: f32) -> u32 {return clamp(render_extent(full, scale), 1, full)}

// Of targets of `full` pixels that resolve to `shown`, the least share of
// each side a frame budget draws: least (Settings.dynamic_least) or, when it
// is more, DYNAMIC_SHOWN_LEAST of what is shown, lower only as far as the
// image keeps DYNAMIC_SHOWN_KEPT; never past all of the targets, so a render
// scale under it draws all of them.
dynamic_resolution_least :: proc "contextless" (least: f32, full, shown: [2]u32) -> f32 {
	least := clamp(least, DYNAMIC_LEAST_MIN, 1) if least == least else 1
	if full.x == 0 || full.y == 0 || shown.x == 0 || shown.y == 0 {return least}
	kept := DYNAMIC_SHOWN_KEPT
	long, short := f32(max(shown.x, shown.y)), f32(min(shown.x, shown.y))
	share := min(DYNAMIC_SHOWN_LEAST, max(kept.x / long, kept.y / short))
	need := max(share * f32(shown.x) / f32(full.x), share * f32(shown.y) / f32(full.y))
	return min(max(least, need), 1)
}

// The least share of their targets the views of the window draw together
// under a frame budget: the most of those of each (dynamic_resolution_least).
@(private)
window_dynamic_least :: proc "contextless" (r: ^Renderer) -> f32 {
	of :: proc "contextless" (r: ^Renderer, t: ^Targets) -> f32 {
		return dynamic_resolution_least(r.settings.dynamic_least, {t.full_width, t.full_height}, {t.resolved_width, t.resolved_height})
	}
	if r.view_count == 0 {return of(r, &r.main.targets)}
	least := f32(0)
	for &view in r.views[:r.view_count] {least = max(least, of(r, &view.targets))}
	return least
}

// Of the targets of a view, the least share of a side a frame of it may draw.
@(private)
view_scale_min :: proc "contextless" (r: ^Renderer, view: ^View_State) -> f32 {
	if view == nil || view.texture != 0 || !r.settings.taa || !(r.settings.frame_budget_ms > 0) {return 1}
	return window_dynamic_least(r)
}
