package mirai_render

import "core:math"
import "core:testing"

// PBR Neutral shows the card a meter takes as average as DISPLAY_GRAY: a
// midtone, where it takes its constant offset and has not started to roll off.
@(test)
the_display_shows_the_meters_gray_as_the_display_gray :: proc(t: ^testing.T) {
	offset := math.log2((DISPLAY_GRAY + DISPLAY_NEUTRAL_OFFSET) / MIDDLE_GRAY)
	testing.expectf(t, abs(EXPOSURE_BIAS - offset) < 1e-6, "EXPOSURE_BIAS is %v, not %v", EXPOSURE_BIAS, offset)
	card := MIDDLE_GRAY * math.pow(f32(2), EXPOSURE_BIAS)
	testing.expectf(t, card >= 0.08 && card - DISPLAY_NEUTRAL_OFFSET < 0.76, "the card is a midtone of Neutral: %v", card)
	testing.expectf(t, abs(card - DISPLAY_NEUTRAL_OFFSET - DISPLAY_GRAY) < 1e-5, "Neutral shows the card as %v, not %v", card - DISPLAY_NEUTRAL_OFFSET, DISPLAY_GRAY)
	testing.expect_value(t, exposure_of_ev100(10), exposure_of_ev100(10, EXPOSURE_BIAS))
}
