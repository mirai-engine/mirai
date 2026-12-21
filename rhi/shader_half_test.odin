package rhi

import "core:math"
import "core:strings"
import "core:testing"

@(test)
half_bits_become_the_float_of_the_same_value :: proc(t: ^testing.T) {
	Case :: struct {half, float: u32}
	for c in ([]Case{
		{0x0000, 0x00000000}, {0x8000, 0x80000000}, // zeros
		{0x3C00, 0x3F800000}, {0xC000, 0xC0000000}, // 1, -2
		{0x7BFF, 0x477FE000},                       // 65504, the largest
		{0x0400, 0x38800000},                       // 2^-14, the smallest normal
		{0x03FF, 0x387FC000}, {0x0001, 0x33800000}, // the largest and the smallest subnormal
		{0x7C00, 0x7F800000}, {0xFC00, 0xFF800000}, // infinities
		{0x7E00, 0x7FC00000},                       // NaN
	}) {
		testing.expectf(t, half_bits_float(c.half) == c.float, "%04x: %08x != %08x", c.half, half_bits_float(c.half), c.float)
	}
}

// The bits of the half nearest a finite float, ties to even, as a GPU rounds
// a float it converts (halves.slang half_nearest).
@(private = "file")
test_half_nearest :: proc(value: f32) -> u32 {
	bits := transmute(u32)value
	sign := (bits >> 16) & 0x8000
	exponent := (bits >> 23) & 0xFF
	mantissa := (bits & 0x7FFFFF) | (0x800000 if exponent != 0 else 0)
	if exponent > 142 {return sign | 0x7C00}
	normal := exponent >= 113
	shift := u32(13) if normal else min(126 - exponent, 25)
	half := ((exponent - 112) << 10) + ((mantissa >> 13) & 0x3FF) if normal else mantissa >> shift
	rest, middle := mantissa & ((1 << shift) - 1), u32(1) << (shift - 1)
	if rest > middle || rest == middle && half & 1 != 0 {half += 1}
	return sign | half
}

@(private = "file")
test_half :: proc(value: f32) -> f32 {return transmute(f32)half_bits_float(test_half_nearest(value))}

// What a Shading holds as half (brdf.slang) keeps its precision: unit
// directions turn by under 0.05 degrees, colors and the terms of a lobe keep
// eleven bits, and none of them, at the extremes shading_make gives, reaches
// the subnormals or the infinity of a half.
@(test)
shading_halves_keep_directions_colors_and_terms_within_a_bound :: proc(t: ^testing.T) {
	directions := [][3]f32{{0, 0, 1}, {0.57735, 0.57735, 0.57735}, {0.999, 0.0447, 0}, {0.6, -0.8, 0}, {0.0123, 0.7071, -0.7070}}
	for d in directions {
		n := d / math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z)
		h := [3]f32{test_half(n.x), test_half(n.y), test_half(n.z)}
		length := math.sqrt(h.x * h.x + h.y * h.y + h.z * h.z)
		angle := math.acos(min((h.x * n.x + h.y * n.y + h.z * n.z) / length, 1)) * 180 / math.PI
		testing.expectf(t, angle < 0.05, "%v turns by %f degrees", n, angle)
	}
	// Colors and reflectances in [0, 1]; the energy of a lobe up to 1 / 1e-3;
	// nov down to 1e-4.
	terms := []f32{1, 0.5, 0.04, 0.0031308, 1.0 / 255, 1e-3, 1e-4, 1000}
	for value in terms {
		h := test_half(value)
		testing.expectf(t, abs(h - value) <= value / 2048, "%f as half is %f", value, h)
		testing.expectf(t, value >= 1.0 / 16384 && value <= 65504, "%f is a normal half", value)
	}
}

// The words of a module: its header and its instructions after it.
@(private = "file")
test_module :: proc(bound: u32, instructions: ..[]u32) -> []u32 {
	words := make([dynamic]u32, context.temp_allocator)
	append(&words, SPIRV_MAGIC, 0x00010500, 0, bound, 0)
	for instruction in instructions {append(&words, ..instruction)}
	return words[:]
}

@(private = "file")
op :: proc(code: u32, operands: ..u32) -> []u32 {
	words := make([]u32, len(operands) + 1, context.temp_allocator)
	words[0] = u32(len(words)) << 16 | code
	copy(words[1:], operands)
	return words
}

@(private = "file")
test_concat :: proc(groups: ..[][]u32) -> [][]u32 {
	all := make([dynamic][]u32, context.temp_allocator)
	for group in groups {append(&all, ..group)}
	return all[:]
}

@(private = "file")
test_equal :: proc(a, b: []u32) -> bool {
	for x, i in a {if x != b[i] {return false}}
	return true
}

// The types of half floats become those of floats, each declared once, their
// constants the same values and their conversions copies; what is not a half
// stays as it is.
@(test)
spirv_halves_widen_to_floats :: proc(t: ^testing.T) {
	MAIN :: 0x6E69616D // "main"
	head := [][]u32{op(17, 1), op(17, 9), op(14, 0, 1), op(15, 5, 13, MAIN, 0), op(16, 13, 17, 1, 1, 1)}
	types := [][]u32{
		op(19, 1),            // %1 void
		op(33, 2, 1),         // %2 fn void
		op(22, 3, 32),        // %3 float
		op(22, 4, 16),        // %4 half
		op(23, 5, 3, 3),      // %5 float3
		op(23, 6, 4, 3),      // %6 half3
		op(33, 7, 6, 6),      // %7 fn half3(half3)
		op(33, 8, 5, 5),      // %8 fn float3(float3)
		op(32, 9, 7, 6),      // %9 Function pointer to half3
		op(43, 4, 10, 0x3C00),     // %10 half 1
		op(43, 3, 11, 0x40000000), // %11 float 2
		op(44, 6, 12, 10, 10, 10), // %12 half3 of %10
	}
	body := [][]u32{
		op(54, 1, 13, 0, 2), op(248, 14), op(59, 9, 15, 7),
		op(115, 5, 16, 12), // half3 to float3
		op(115, 6, 17, 16), // and back
		op(62, 15, 17),
		op(115, 4, 18, 11), // float to half
		op(253), op(56),
	}
	module := test_module(19, ..test_concat(head, types, body))
	testing.expect(t, spirv_declares_half(module))
	widened, problem := spirv_widen_half(module, context.temp_allocator)
	testing.expect_value(t, problem, "")
	expected := test_module(19, ..test_concat(
		[][]u32{op(17, 1), op(14, 0, 1), op(15, 5, 13, MAIN, 0), op(16, 13, 17, 1, 1, 1)},
		[][]u32{op(19, 1), op(33, 2, 1), op(22, 3, 32), op(23, 5, 3, 3), op(33, 7, 5, 5), op(32, 9, 7, 5),
		 op(43, 3, 10, 0x3F800000), op(43, 3, 11, 0x40000000), op(44, 5, 12, 10, 10, 10)},
		[][]u32{op(54, 1, 13, 0, 2), op(248, 14), op(59, 9, 15, 7), op(83, 5, 16, 12), op(83, 5, 17, 16), op(62, 15, 17), op(83, 3, 18, 11), op(253), op(56)},
	))
	testing.expectf(t, len(widened) == len(expected) && test_equal(widened, expected), "widened:\n%v\nexpected:\n%v", widened, expected)
	testing.expect(t, !spirv_declares_half(widened))
	plain := test_module(4, op(17, 1), op(14, 0, 1), op(22, 3, 32))
	testing.expect(t, !spirv_declares_half(plain))

	// What a half float is more than computed cannot run as a float.
	Refused :: struct {name: string, extra: [][]u32, says: string}
	for c in ([]Refused{
		{"16-bit storage", {op(17, 4433)}, "buffers"},
		{"a texture of halves", {op(25, 19, 4, 1, 0, 0, 0, 1, 0)}, "textures"},
		{"halves in a buffer", {op(32, 19, 12, 6)}, "memory"},
		{"the bits of a half", {op(21, 19, 16, 0), op(124, 19, 20, 10)}, "bits"},
		{"float controls of halves", {op(16, 13, 4460, 16)}, "float controls"},
	}) {
		extended := test_module(21, ..test_concat(head, types, c.extra, body))
		_, said := spirv_widen_half(extended, context.temp_allocator)
		testing.expectf(t, strings.contains(said, c.says), "%s: %q", c.name, said)
	}
	broken := test_module(19, ..test_concat(head, types, body))
	broken[len(broken) - 1] = 2 << 16 | 56
	_, said := spirv_widen_half(broken, context.temp_allocator)
	testing.expect(t, strings.contains(said, "past"), said)
	module[0] = 0
	_, said = spirv_widen_half(module, context.temp_allocator)
	testing.expect(t, strings.contains(said, "not SPIR-V"), said)
}
