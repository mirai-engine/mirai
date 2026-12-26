package rhi

import "core:mem"

// A compute stage whose lanes read those beside them in a square of 2x2
// (vis_shade) runs as it is on a device with Features.compute_quads. On a
// Vulkan device without them each lane reads itself instead: its SPIR-V asks
// for no quads (spirv_drop_quads), and a difference between neighbors is zero.
// cook/shaders refuses a stage that reads them any other way, so such a
// device runs every stage.

@(private = "file") CAPABILITY_QUADS :: 68               // GroupNonUniformQuad
@(private = "file") CAPABILITY_LINEAR_QUADS :: 5350      // ComputeDerivativeGroupLinearKHR
@(private = "file") CAPABILITY_SQUARE_QUADS :: 5288      // ComputeDerivativeGroupQuadsKHR
@(private = "file") MODE_LINEAR_QUADS :: 5290            // DerivativeGroupLinearKHR
@(private = "file") EXTENSION_NAME :: "SPV_KHR_compute_shader_derivatives"

@(private = "file")
Op :: enum u32 {
	Extension = 10, Execution_Mode = 16, Capability = 17, Copy_Object = 83, FSub = 131,
	DPdx = 207, Fwidth_Coarse = 215, Quad_Broadcast = 365, Quad_Swap = 366,
}

// Whether SPIR-V reads the lanes of a quad in a compute stage.
spirv_reads_quads :: proc "contextless" (words: []u32) -> bool {return spirv_declares(words, CAPABILITY_LINEAR_QUADS)}

// The SPIR-V of a module that reads quads with every lane its own neighbor:
// what a device without Features.compute_quads compiles instead. problem,
// with nil: a module that is not SPIR-V, or that needs more of its quads than
// a swap or a derivative, which is zero. Its words are allocator's.
spirv_drop_quads :: proc(words: []u32, allocator := context.allocator) -> (dropped: []u32, problem: string) {
	if len(words) < 5 || words[0] != SPIRV_MAGIC {return nil, "it is not SPIR-V"}
	// Room for a derivative in every four words: it alone grows, by one.
	out, error := make([dynamic]u32, 0, len(words) + len(words) / 4, allocator)
	if error != nil {return nil, "out of memory"}
	defer if problem != "" {delete(out)}
	append(&out, ..words[:5])
	for at := 5; at < len(words); {
		op, n := Op(words[at] & 0xFFFF), int(words[at] >> 16)
		if n == 0 || at + n > len(words) {return nil, "an instruction runs past its words"}
		w := words[at:][:n]
		at += n
		#partial switch op {
		case .Capability:
			if n >= 2 && w[1] == CAPABILITY_SQUARE_QUADS {return nil, "its groups are squares of quads"}
			if n >= 2 && (w[1] == CAPABILITY_QUADS || w[1] == CAPABILITY_LINEAR_QUADS) {continue}
		case .Extension:
			name := mem.slice_to_bytes(w[1:])
			if len(name) > len(EXTENSION_NAME) && string(name[:len(EXTENSION_NAME)]) == EXTENSION_NAME && name[len(EXTENSION_NAME)] == 0 {continue}
		case .Execution_Mode:
			if n >= 3 && w[2] == MODE_LINEAR_QUADS {continue}
		case .DPdx ..= .Fwidth_Coarse:
			if n != 4 {return nil, "a derivative has no value"}
			append(&out, 5 << 16 | u32(Op.FSub), w[1], w[2], w[3], w[3])
			continue
		case .Quad_Broadcast:
			return nil, "it reads a lane by its place in the quad"
		case .Quad_Swap:
			// Type, result, scope, value, direction.
			if n != 6 {return nil, "a swap has no value"}
			append(&out, 4 << 16 | u32(Op.Copy_Object), w[1], w[2], w[4])
			continue
		}
		append(&out, ..w)
	}
	return out[:], ""
}
