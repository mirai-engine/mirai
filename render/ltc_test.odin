package mirai_render

import "core:math"
import "core:testing"

@(private = "file")
ltc_texel :: proc(x, y: int) -> [4]f32 {
	m: [4]f32
	for c in 0 ..< 4 {
		at := ((y * LTC_SIZE + x) * 4 + c) * size_of(f16)
		m[c] = f32(transmute(f16)(u16(LTC_TABLE[at]) | u16(LTC_TABLE[at + 1]) << 8))
	}
	return m
}

// The table rectangles light the GGX lobe through holds the fit as its
// source gives it, (a, b, c, d) of the inverse [a 0 c; 0 1 0; b 0 d] by
// roughness along x and sqrt(1 - nov) along y; every texel is finite, with a
// and d at least 0 and b and c within 1; wherever a lobe reads it (from
// MIN_DIRECT_ROUGHNESS of brdf.slang, 0.08) its transform is invertible; and
// seen face on, the lobe is the same all around the normal (no shear, x as
// y), narrower as it is smoother.
@(test)
ltc_table_holds_invertible_lobes_alike_around_the_normal_face_on :: proc(t: ^testing.T) {
	if !testing.expect_value(t, len(LTC_TABLE), LTC_SIZE * LTC_SIZE * 4 * size_of(f16)) {return}
	cases := [?]struct {x, y: int, m: [4]f32}{
		{5, 0, {1, 0, 0, 0.012596}},
		{32, 32, {0.62598, -0.2196, 0.53174, 0.31226}},
		{48, 16, {0.96924, -0.15076, 0.22437, 0.88281}},
		{16, 48, {0.1792, -0.04834, 0.38477, 0.024384}},
		{63, 63, {0.99658, -0.080811, 0.048889, 1.6572}},
	}
	for c in cases {
		m := ltc_texel(c.x, c.y)
		for k in 0 ..< 4 {testing.expectf(t, abs(m[k] - c.m[k]) <= 1e-3 * max(abs(c.m[k]), 1), "texel %v, %v: %v, not %v", c.x, c.y, m, c.m)}
	}
	first := int(math.ceil(f32(0.08) * (LTC_SIZE - 1)))
	for y in 0 ..< LTC_SIZE {
		for x in 0 ..< LTC_SIZE {
			m := ltc_texel(x, y)
			finite := true
			for v in m {finite &&= !math.is_nan(v) && !math.is_inf(v)}
			if !testing.expectf(t, finite && m[0] >= 0 && m[3] >= 0 && abs(m[1]) <= 1 && abs(m[2]) <= 1, "texel %v, %v: %v", x, y, m) {return}
			if x >= first {testing.expectf(t, m[0] * m[3] - m[1] * m[2] > 0, "texel %v, %v is not invertible: %v", x, y, m)}
			if y == 0 {
				testing.expectf(t, abs(m[0] - 1) < 1e-3 && abs(m[1]) < 1e-3 && abs(m[2]) < 1e-3, "face on, roughness texel %v leans: %v", x, m)
				if x > 0 {testing.expectf(t, m[3] > ltc_texel(x - 1, 0)[3], "face on, roughness texel %v is not wider than the one before: %v", x, m)}
			}
		}
	}
}
