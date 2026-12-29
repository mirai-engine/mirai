package mirai_render

import "core:mem"
import "core:testing"
import "mirai:asset"

// The order of a batch lists its blocks by mode, each mode in the order of the texture, and
// staging it allocates nothing: the scratch is of the renderer.
@(test)
a_bc_batch_orders_its_blocks_by_mode_without_allocating :: proc(t: ^testing.T) {
	COLUMNS :: 33
	ROWS :: 21
	r := new(Renderer)
	defer free(r)
	r.allocator = context.allocator
	blocks: [COLUMNS * ROWS * 16]u8
	for &b, i in blocks {b = u8(i / 16) if i % 16 == 0 else u8(i * 31 + i / 7)}
	order := make([]u32, BC_BATCH_BLOCKS)
	defer delete(order)
	for format in ([]asset.Texture_Format{.BC6H, .BC7}) {
		planes := make([]u8, asset.texture_fields_size(format, blocks[:]))
		defer delete(planes)
		if !testing.expect(t, asset.texture_fields_split(format, blocks[:], planes)) {return}
		mips, ok := texture_plane_mips(r, format, COLUMNS * 4, ROWS * 4, {planes})
		if !testing.expect(t, ok) {return}
		defer texture_plane_mips_free(r, mips)
		layout := asset.texture_field_layout(format)
		for span in ([][2]int{{0, ROWS}, {4, 1}, {7, 9}}) {
			row, rows := span[0], span[1]
			size := texture_bc_batch(&layout, &mips[0], planes, COLUMNS, row, rows, 16)
			staged := make([]u8, size)
			defer delete(staged)
			// What a batch before it left in the scratch does not reach the upload.
			mem.set(raw_data(order), 0xa5, len(order) * 4)
			{
				context.allocator = mem.panic_allocator()
				context.temp_allocator = mem.panic_allocator()
				testing.expect_value(t, texture_bc_batch(&layout, &mips[0], planes, COLUMNS, row, rows,
					16, staged, order), size)
			}
			at := size_of(Bc_Upload_Header) + layout.modes * size_of(Bc_Upload_Mode)
			words := mem.slice_data_cast([]u32, staged[at:][:COLUMNS * rows * 4])
			next, modes := 0, 0
			for m in 0..<layout.modes {
				from := next
				for i in 0..<COLUMNS * rows {
					if asset.texture_field_tag(&mips[0].index, row * COLUMNS + i) != m {continue}
					testing.expect_value(t, words[next], u32(i) << 4 | u32(m))
					next += 1
				}
				modes += int(next > from)
			}
			testing.expect(t, next == len(words) && modes > 4)
		}
	}
}
