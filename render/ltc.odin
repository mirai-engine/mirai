package mirai_render

import "mirai:rhi"
import "mirai:render/abi"

// LTC_SIZE and LTC_TEXTURE of lighting.slang.
LTC_SIZE :: abi.LTC_SIZE
LTC_TEXTURE :: abi.LTC_TEXTURE

// The inverse transforms of the linearly transformed cosines that stand for
// the GGX lobe (Heitz, Dupuy, Hill and Neubelt 2016, the fit of their
// ltc_code): LTC_SIZE x LTC_SIZE texels of four half floats, the perceptual
// roughness along x and sqrt(1 - nov) along y, each from 0 to 1. A texel
// (a, b, c, d) is the inverse [a 0 c; 0 1 0; b 0 d] in the frame of the view
// (x towards it in the plane of the normal, z the normal).
@(rodata)
LTC_TABLE := #load("ltc_ggx.bin")

// The table of the lobe that rectangles light (ltc_rect of lighting.slang),
// uploaded once into the entry LTC_TEXTURE of the texture table.
@(private)
ltc_build :: proc(r: ^Renderer) -> bool {
	d := r.device
	if len(LTC_TABLE) != LTC_SIZE * LTC_SIZE * 4 * size_of(f16) {
		set_error(r, "ltc table: %d bytes, not %d", len(LTC_TABLE), LTC_SIZE * LTC_SIZE * 4 * size_of(f16))
		return false
	}
	r.ltc = rhi.texture_create(d, {width = LTC_SIZE, height = LTC_SIZE, format = .RGBA16_Float, usage = {.Sampled}, name = "ltc"})
	if r.ltc == 0 || !rhi.texture_upload(d, r.ltc, LTC_TABLE[:], LTC_SIZE * 4 * size_of(f16)) || !rhi.texture_table_set(d, LTC_TEXTURE, r.ltc) {
		set_error(r, "ltc table: %s", rhi.device_error(d))
		return false
	}
	return true
}
