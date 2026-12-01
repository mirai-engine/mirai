package mirai_render

import "core:math"
import "core:testing"
import "mirai:rhi"

@(private = "file")
srgb_decode :: proc(v: f32) -> f32 {return v / 12.92 if v <= 0.04045 else math.pow((v + 0.055) / 1.055, 2.4)}

// The image a frame draws shows the card a view exposes for as DISPLAY_GRAY,
// a midtone as authored less the offset of PBR Neutral, and its highlights
// rolling off along its curve.
@(test)
the_display_shows_the_card_it_is_exposed_for_as_the_display_gray :: proc(t: ^testing.T) {
	settings := DEFAULT_SETTINGS
	settings.taa = false
	f: Fixture
	if !fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r, device := f.renderer, f.device
	scene_given(r, nil, nil, {}, {})
	// What the display shows, in linear light, of a backdrop the view exposes to scene.
	seen :: proc(t: ^testing.T, r: ^Renderer, scene: Vec3) -> (shown: Vec3, ok: bool) {
		camera := Camera{position = {0, 1, 4}, forward = {0, 0, -4}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		renderer_set_backdrop(r, scene / exposure_of_ev100(UNIT_EXPOSURE.ev100))
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error) or_return
		pixels, _, _, captured := golden_capture(r)
		testing.expect(t, captured, r.error) or_return
		defer delete(pixels)
		center := (32 * 96 + 48) * 4
		return {srgb_decode(f32(pixels[center]) / 255), srgb_decode(f32(pixels[center + 1]) / 255), srgb_decode(f32(pixels[center + 2]) / 255)}, true
	}
	card := MIDDLE_GRAY * math.pow(f32(2), EXPOSURE_BIAS)
	gray, drawn := seen(t, r, {card, card, card})
	if !drawn {return}
	testing.expectf(t, abs(gray.x - gray.y) < 0.008 && abs(gray.y - gray.z) < 0.008, "the card shows neutral: %v", gray)
	testing.expectf(t, abs(gray.y - DISPLAY_GRAY) < 0.008, "the card shows as %v, not %v", gray.y, DISPLAY_GRAY)
	color := Vec3{0.5, 0.3, 0.2}
	out, colored := seen(t, r, color)
	if !colored {return}
	for c in 0 ..< 3 {testing.expectf(t, abs(out[c] - (color[c] - DISPLAY_NEUTRAL_OFFSET)) < 0.008, "%v shows as %v", color, out)}
	start := 0.8 - DISPLAY_NEUTRAL_OFFSET
	for step in 0 ..< 24 {
		white := math.pow(f32(2), f32(step) / 8)
		expected := 1 - (1 - start) * (1 - start) / (white - DISPLAY_NEUTRAL_OFFSET + 1 - 2 * start)
		bright, lit := seen(t, r, {white, white, white})
		if !lit {return}
		testing.expectf(t, abs(bright.y - expected) < 0.012 && abs(bright.x - bright.z) < 0.008, "a white of %v shows as %v, not %v", white, bright, expected)
	}
	testing.expectf(t, rhi.device_validation_errors(device) == 0, "validation: %s", rhi.device_validation_message(device))
}
