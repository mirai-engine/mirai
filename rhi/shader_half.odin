package rhi

import "mirai:std/base"

// A stage that computes colors, normals and the terms of a BRDF in half floats
// (mhalf, shaders/include/base.slang) runs as it is on a device with
// Features.fp16 (Metal, and Vulkan with shaderFloat16), and with its SPIR-V
// widened to float (spirv_widen_half) on a Vulkan device without them.
// cook/shaders refuses a stage whose SPIR-V does not widen, so such a device
// runs every stage.

SPIRV_MAGIC :: 0x07230203

// The opcodes of SPIR-V the widening reads.
@(private = "file")
Op :: enum u32 {
	Source_Continued = 2, Source = 3, Source_Extension = 4, Name = 5, Member_Name = 6, Extension = 10,
	Memory_Model = 14, Entry_Point = 15, Execution_Mode = 16, Capability = 17, Type_Float = 22,
	Type_Vector = 23, Type_Matrix = 24, Type_Image = 25, Type_Sampled_Image = 27, Type_Array = 28,
	Type_Runtime_Array = 29, Type_Struct = 30, Type_Pointer = 32, Type_Function = 33, Constant = 43,
	Spec_Constant = 50, Function = 54, Decorate = 71, Member_Decorate = 72, Group_Decorate = 74,
	Group_Member_Decorate = 75, Copy_Object = 83, FConvert = 115, Bitcast = 124,
	Module_Processed = 330, Execution_Mode_Id = 331, Decorate_Id = 332, Decorate_String = 5632,
	Member_Decorate_String = 5633,
}

@(private = "file")
CAPABILITY_FLOAT16 :: 9

// The SPIR-V of every type declaration: the values whose first operand names
// one have it as their type.
@(private = "file")
spirv_declares_type :: proc "contextless" (op: Op) -> bool {
	switch u32(op) {
	case 19 ..= 38, 322, 327, 4456, 4472, 5341: return true
	}
	return false
}

// Instructions whose first operand is a literal, or that name a target
// rather than have a type.
@(private = "file")
spirv_first_untyped :: proc "contextless" (op: Op) -> bool {
	#partial switch op {
	case .Source_Continued, .Source, .Source_Extension, .Name, .Member_Name, .Extension, .Memory_Model, .Entry_Point,
	     .Execution_Mode, .Capability, .Decorate, .Member_Decorate, .Group_Decorate, .Group_Member_Decorate,
	     .Module_Processed, .Execution_Mode_Id, .Decorate_Id, .Decorate_String, .Member_Decorate_String:
		return true
	}
	return false
}

spirv_declares_half :: proc "contextless" (words: []u32) -> bool {return spirv_declares(words, CAPABILITY_FLOAT16)}

// Whether SPIR-V declares a capability: they come first.
@(private)
spirv_declares :: proc "contextless" (words: []u32, capability: u32) -> bool {
	if len(words) < 5 || words[0] != SPIRV_MAGIC {return false}
	for at := 5; at < len(words); {
		op, n := Op(words[at] & 0xFFFF), int(words[at] >> 16)
		if n == 0 || at + n > len(words) || op != .Capability {return false}
		if n >= 2 && words[at + 1] == capability {return true}
		at += n
	}
	return false
}

// The bits of the float of the bits of a half: the same value, subnormals,
// infinities and NaN included.
half_bits_float :: proc "contextless" (half: u32) -> u32 {
	sign := (half & 0x8000) << 16
	exponent := (half >> 10) & 0x1F
	mantissa := half & 0x3FF
	switch {
	case exponent == 0x1F: return sign | 0x7F800000 | mantissa << 13
	case exponent != 0:    return sign | (exponent + 112) << 23 | mantissa << 13
	case mantissa == 0:    return sign
	}
	// A subnormal: shifted until its first bit is the implicit one of a float.
	exponent = 113
	for mantissa & 0x400 == 0 {mantissa <<= 1; exponent -= 1}
	return sign | exponent << 23 | (mantissa & 0x3FF) << 13
}

// The SPIR-V of a module that declares 16-bit floats with every one of them a
// 32-bit float: what a device without Features.fp16 compiles instead. Each
// half type becomes the float type of its shape, its constants the same
// values, and its conversions to and from float copies. problem, with nil:
// a module that is not SPIR-V, or whose halves are more than computed: kept
// in buffers or textures, passed between stages, under float controls of
// their own or taken as bits. Its words, and what it takes meanwhile (four
// times the module at most), are allocator's.
spirv_widen_half :: proc(words: []u32, allocator := context.allocator) -> (widened: []u32, problem: string) {
	if len(words) < 5 || words[0] != SPIRV_MAGIC {return nil, "it is not SPIR-V"}
	bound := int(words[3])
	if bound <= 0 || bound > len(words) {return nil, "its bound of ids is past its size"}
	Id :: struct {
		remap:     u32,  // the type it is the same as once widened; 0: itself
		type:      u32,  // of a value
		bits:      u32,  // of a float type or of the components of a vector of them
		declared:  bool, // a type
		half:      bool, // a type made of 16-bit floats
		half_word: bool, // the 16-bit float type: its constants hold a half
	}
	ids, ids_error := make([]Id, bound, allocator)
	if ids_error != nil {return nil, "out of memory"}
	defer delete(ids, allocator)
	// The types that may be declared once alone, with their operands in keys.
	Unique :: struct {op: Op, first, count, id: u32}
	uniques := make([dynamic]Unique, allocator)
	defer delete(uniques)
	keys := make([dynamic]u32, allocator)
	defer delete(keys)

	inside :: proc "contextless" (ids: []Id, id: u32) -> bool {return id > 0 && int(id) < len(ids)}
	equal :: proc "contextless" (a, b: []u32) -> bool {
		for x, i in a {if x != b[i] {return false}}
		return true
	}
	same :: proc "contextless" (ids: []Id, id: u32) -> u32 {return ids[id].remap if inside(ids, id) && ids[id].remap != 0 else id}
	// The type of id with these operands, or the one before it declared alike.
	declare :: proc(ids: []Id, uniques: ^[dynamic]Unique, keys: ^[dynamic]u32, op: Op, id: u32, operands: []u32) -> bool {
		first := u32(len(keys))
		for operand in operands {if _, error := append(keys, same(ids, operand)); error != nil {return false}}
		key := keys[first:]
		for u in uniques {
			if u.op != op || int(u.count) != len(key) {continue}
			if !equal(keys[u.first:][:u.count], key) {continue}
			ids[id].remap = u.id
			base.truncate(keys, first)
			return true
		}
		_, error := append(uniques, Unique{op, first, u32(len(key)), id})
		return error == nil
	}

	for at := 5; at < len(words); {
		op, n := Op(words[at] & 0xFFFF), int(words[at] >> 16)
		if n == 0 || at + n > len(words) {return nil, "an instruction runs past its words"}
		w := words[at:][:n]
		at += n
		if spirv_declares_type(op) {
			if n < 2 || !inside(ids, w[1]) {return nil, "a type has no id"}
			ids[w[1]].declared = true
		}
		memory: bool
		#partial switch op {
		case .Capability:
			if n < 2 {break}
			switch w[1] {
			case 8, 4433 ..= 4436:
				return nil, "it keeps 16-bit floats in buffers or passes them between stages"
			case 5008:
				return nil, "it reads textures of 16-bit floats"
			}
		case .Execution_Mode, .Execution_Mode_Id:
			// FPFastMathDefault names a type; the others of float controls a width.
			if n >= 3 && w[2] == 6028 {return nil, "it sets the float controls of a type"}
			if n >= 4 && w[2] >= 4459 && w[2] <= 4463 && w[3] == 16 {return nil, "it sets the float controls of 16-bit floats"}
		case .Type_Float:
			if n < 3 {return nil, "a float type has no width"}
			id := &ids[w[1]]
			id.bits = w[2]
			if w[2] == 16 {
				if n > 3 {return nil, "it declares 16-bit floats of another encoding"}
				id.bits, id.half, id.half_word = 32, true, true
			}
			if !declare(ids, &uniques, &keys, op, w[1], {id.bits}) {return nil, "out of memory"}
		case .Type_Vector, .Type_Matrix:
			if n < 4 || !inside(ids, w[2]) {return nil, "a vector or a matrix has no component"}
			ids[w[1]].half = ids[w[2]].half
			if op == .Type_Vector {ids[w[1]].bits = ids[same(ids, w[2])].bits}
			if !declare(ids, &uniques, &keys, op, w[1], w[2:]) {return nil, "out of memory"}
		case .Type_Function:
			if !declare(ids, &uniques, &keys, op, w[1], w[2:]) {return nil, "out of memory"}
		case .Type_Image:
			if n >= 3 && inside(ids, w[2]) && ids[w[2]].half {return nil, "it reads textures of 16-bit floats"}
		case .Type_Array, .Type_Runtime_Array:
			if n >= 3 && inside(ids, w[2]) {ids[w[1]].half = ids[w[2]].half}
		case .Type_Struct:
			for member in w[2:] {if inside(ids, member) && ids[member].half {ids[w[1]].half = true}}
		case .Type_Pointer:
			// Function, Private and Workgroup memory have no layout a width changes.
			if n >= 4 && inside(ids, w[3]) && ids[w[3]].half && w[2] != 4 && w[2] != 6 && w[2] != 7 {memory = true}
		case .Bitcast:
			if n >= 4 && inside(ids, w[1]) && inside(ids, w[3]) && (ids[w[1]].half || ids[ids[w[3]].type].half) {
				return nil, "it takes the bits of a 16-bit float (asuint16, f32tof16, f16tof32)"
			}
		}
		if memory {return nil, "it keeps 16-bit floats in memory other than of a function, the stage or a group"}
		if n >= 3 && !spirv_declares_type(op) && !spirv_first_untyped(op) && inside(ids, w[1]) && ids[w[1]].declared && inside(ids, w[2]) {
			ids[w[2]].type = w[1]
		}
	}

	out, out_error := make([dynamic]u32, 0, len(words), allocator)
	if out_error != nil {return nil, "out of memory"}
	append(&out, ..words[:5])
	for at := 5; at < len(words); {
		op, n := Op(words[at] & 0xFFFF), int(words[at] >> 16)
		w := words[at:][:n]
		at += n
		#partial switch op {
		case .Capability:
			if n >= 2 && w[1] == CAPABILITY_FLOAT16 {continue}
		case .Type_Float, .Type_Vector, .Type_Matrix, .Type_Function:
			if ids[w[1]].remap != 0 {continue}
		}
		first := len(out)
		append(&out, ..w)
		e := out[first:]
		#partial switch op {
		case .Type_Float:
			if ids[w[1]].half_word {e[2] = 32}
		case .Type_Vector, .Type_Matrix, .Type_Image, .Type_Sampled_Image, .Type_Array, .Type_Runtime_Array:
			if n >= 3 {e[2] = same(ids, e[2])}
		case .Type_Struct, .Type_Function:
			for &operand in e[2:] {operand = same(ids, operand)}
		case .Type_Pointer:
			if n >= 4 {e[3] = same(ids, e[3])}
		case .Function:
			if n >= 5 {e[1], e[4] = same(ids, e[1]), same(ids, e[4])}
		case .Constant, .Spec_Constant:
			if n == 4 && inside(ids, w[1]) && ids[w[1]].half_word {e[3] = half_bits_float(e[3] & 0xFFFF)}
			e[1] = same(ids, e[1])
		case .FConvert:
			if n < 4 {break}
			e[1] = same(ids, e[1])
			from := same(ids, ids[w[3]].type) if inside(ids, w[3]) else 0
			to := ids[e[1]].bits if inside(ids, e[1]) else 0
			if inside(ids, from) && to != 0 && ids[from].bits == to {e[0] = u32(n) << 16 | u32(Op.Copy_Object)}
		case:
			if n >= 2 && !spirv_first_untyped(op) {e[1] = same(ids, e[1])}
		}
	}
	return out[:], ""
}
