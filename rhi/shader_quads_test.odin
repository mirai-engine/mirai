package rhi

import "core:slice"
import "core:testing"

// The words of a name of SPIR-V, with the zero that ends it.
@(private = "file")
test_name :: proc(code: u32, name: string) -> []u32 {
	operands := make([]u32, len(name) / 4 + 1, context.temp_allocator)
	copy(slice.to_bytes(operands), name)
	return op(code, ..operands)
}

// Without quads a stage asks for none and each lane is its own neighbor, with
// the rest of its code as it was; one that needs more of a quad is refused.
@(test)
spirv_without_quads_reads_its_own_lane :: proc(t: ^testing.T) {
	MAIN :: 0x6E69616D // "main"
	Case :: struct {name: string, code, expected: [][]u32, refused: bool}
	for c in ([]Case{
		{"a swap",
			{op(17, 1), op(17, 61), op(17, 68), op(17, 5350), test_name(10, "SPV_KHR_storage_buffer_storage_class"), test_name(10, "SPV_KHR_compute_shader_derivatives"),
			 op(14, 0, 1), op(15, 5, 9, MAIN, 0), op(16, 9, 5290), op(16, 9, 17, 64, 1, 1), op(366, 3, 12, 6, 11, 7), op(131, 3, 13, 12, 11)},
			{op(17, 1), op(17, 61), test_name(10, "SPV_KHR_storage_buffer_storage_class"),
			 op(14, 0, 1), op(15, 5, 9, MAIN, 0), op(16, 9, 17, 64, 1, 1), op(83, 3, 12, 11), op(131, 3, 13, 12, 11)}, false},
		{"a lane by its place", {op(17, 5350), op(365, 3, 12, 6, 11, 7)}, nil, true},
		{"derivatives", {op(17, 5350), op(207, 3, 12, 11), op(215, 3, 13, 11)}, {op(131, 3, 12, 11, 11), op(131, 3, 13, 11, 11)}, false},
		{"groups in squares", {op(17, 5288), op(17, 5350)}, nil, true},
		{"cut short", {op(17, 5350), {9 << 16 | 366, 3}}, nil, true},
	}) {
		module := test_module(14, ..c.code)
		testing.expect(t, spirv_reads_quads(module), c.name)
		dropped, problem := spirv_drop_quads(module, context.temp_allocator)
		testing.expectf(t, (problem != "") == c.refused, "%s: %s", c.name, problem)
		if c.refused {continue}
		testing.expectf(t, slice.equal(dropped, test_module(14, ..c.expected)), "%s: %v", c.name, dropped)
		testing.expect(t, !spirv_reads_quads(dropped))
	}
	plain := test_module(4, op(17, 1), op(14, 0, 1))
	testing.expect(t, !spirv_reads_quads(plain))
	testing.expect(t, !spirv_reads_quads({}))
}
