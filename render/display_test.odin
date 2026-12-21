package mirai_render

import "core:math"
import "core:testing"
import "mirai:rhi"

@(private = "file")
srgb_decode :: proc(v: f32) -> f32 {return v / 12.92 if v <= 0.04045 else math.pow((v + 0.055) / 1.055, 2.4)}

// What the display shows, in linear light, of a backdrop the view exposes to scene.
@(private = "file")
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

// The image a frame draws shows the card a view exposes for as DISPLAY_GRAY,
// a midtone as authored less the offset of PBR Neutral, and its highlights
// rolling off along its curve.
@(test)
the_display_shows_the_card_it_is_exposed_for_as_the_display_gray :: proc(t: ^testing.T) {
	settings := DEFAULT_SETTINGS
	settings.gi_enabled, settings.taa = false, false
	f: Fixture
	if !fixture_init(t, &f, 96, 64, settings, hardware_rt = false) {return}
	defer fixture_destroy(&f)
	r, device := f.renderer, f.device
	scene_given(r, nil, nil, {}, {})
	card := MIDDLE_GRAY * math.pow(f32(2), EXPOSURE_BIAS)
	gray, drawn := seen(t, r, {card, card, card})
	if !drawn {return}
	testing.expectf(t, abs(gray.x - gray.y) < 0.008 && abs(gray.y - gray.z) < 0.008, "the card shows neutral: %v", gray)
	testing.expectf(t, abs(gray.y - DISPLAY_GRAY) < 0.008, "the card shows as %v, not %v", gray.y, DISPLAY_GRAY)
	// On flat cards across a ramp the triangular dither has variance
	// 1/4 in 8-bit levels, independent of the fractional part of the signal.
	for level in ([6]f32{card, 0, 0.012, 0.016, 0.04, 0.08}) {
		if level != card {seen(t, r, {level, level, level})}
		pixels, _, _, ok := golden_capture(r)
		if !testing.expect(t, ok) {return}
		defer delete(pixels)
		low, high, total, squares := u8(255), u8(0), 0, 0
		for i := 1; i < len(pixels); i += 4 {
			low, high = min(low, pixels[i]), max(high, pixels[i])
			total += int(pixels[i])
			squares += int(pixels[i]) * int(pixels[i])
		}
		mean := f64(total) / f64(len(pixels) / 4)
		variance := f64(squares) / f64(len(pixels) / 4) - mean * mean
		if level == 0 {testing.expect_value(t, high, u8(0)); continue}
		testing.expectf(t, high - low <= 2 && abs(variance - 0.25) < 0.025,
			"card %v: levels %v to %v, mean %v, variance %v", level, low, high, mean, variance)
		if level == card {testing.expect(t, abs(srgb_decode(f32(mean) / 255) - DISPLAY_GRAY) < 0.001)}
	}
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

// AgX shows the card a view is exposed for as DISPLAY_GRAY too, the same
// frame after frame under a manual exposure; it shows what Godot's AgX shows
// (tonemap_agx for an SDR display, with Blender's white and contrast) of what
// enters its curve, the card as AGX_CARD; and it darkens a midtone that PBR
// Neutral shows as authored.
@(test)
agx_shows_the_card_as_the_display_gray_and_what_godot_shows :: proc(t: ^testing.T) {
	settings := DEFAULT_SETTINGS
	settings.gi_enabled, settings.taa = false, false
	f: Fixture
	if !fixture_init(t, &f, 96, 64, settings, hardware_rt = false) {return}
	defer fixture_destroy(&f)
	r, device := f.renderer, f.device
	scene_given(r, nil, nil, {}, {})
	scene_set_display(r, .AgX)
	card := MIDDLE_GRAY * math.pow(f32(2), EXPOSURE_BIAS)
	gray, drawn := seen(t, r, {card, card, card})
	if !drawn {return}
	testing.expectf(t, abs(gray.x - gray.y) < 0.008 && abs(gray.y - gray.z) < 0.008, "the card shows neutral: %v", gray)
	testing.expectf(t, abs(gray.y - DISPLAY_GRAY) < 0.008, "the card shows as %v, not %v", gray.y, DISPLAY_GRAY)
	for _ in 0 ..< 3 {
		again, ok := seen(t, r, {card, card, card})
		if !ok {return}
		testing.expectf(t, again == gray, "a manual exposure shows the same each frame: %v, then %v", gray, again)
	}
	// What enters Godot's curve and the linear Rec.709 it shows, clamped to the display.
	reference := [?]struct {godot, shown: Vec3}{
		{{0.18, 0.18, 0.18}, {0.18, 0.18, 0.18}},
		{{0.02, 0.02, 0.02}, {0.0139, 0.0139, 0.0139}},
		{{0.05, 0.05, 0.05}, {0.0424, 0.0424, 0.0424}},
		{{0.5, 0.5, 0.5}, {0.4145, 0.4145, 0.4145}},
		{{1, 1, 1}, {0.5961, 0.5961, 0.5961}},
		{{2, 2, 2}, {0.7528, 0.7528, 0.7528}},
		{{4, 4, 4}, {0.8660, 0.8660, 0.8660}},
		{{16.29, 16.29, 16.29}, {1, 1, 1}},
		{{1, 0.1, 0.05}, {0.6932, 0.1514, 0.0713}},
		{{4, 0.2, 0.1}, {1, 0.4362, 0.3047}},
		{{0.05, 0.2, 1}, {0.0825, 0.2721, 0.6513}},
		{{0.2, 0.6, 0.1}, {0.2519, 0.4431, 0.1284}},
		{{0.3, 0.2, 0.1}, {0.2884, 0.1935, 0.0990}},
	}
	for c in reference {
		shown, ok := seen(t, r, c.godot * (card / AGX_CARD))
		if !ok {return}
		for k in 0 ..< 3 {testing.expectf(t, abs(shown[k] - c.shown[k]) <= 0.01 + 0.02 * c.shown[k], "Godot's AgX shows %v as %v, this one as %v", c.godot, c.shown, shown)}
	}
	authored, mid := seen(t, r, {0.5, 0.3, 0.2})
	scene_set_display(r, .PBR_Neutral)
	neutral_mid, shown_mid := seen(t, r, {0.5, 0.3, 0.2})
	if !mid || !shown_mid {return}
	testing.expectf(t, authored.x < neutral_mid.x - 0.05, "a midtone of AgX is darker than as authored: AgX %v, PBR Neutral %v", authored, neutral_mid)
	testing.expectf(t, rhi.device_validation_errors(device) == 0, "validation: %s", rhi.device_validation_message(device))
}
