package migrate

import "mirai:asset"

PARTICLE_KIND :: asset.Fourcc(u32('P')|u32('A')<<8|u32('R')<<16|u32('T')<<24)

// Each layer says where its shape is from its entity: at it, as before. The other
// fields stay as the file has them.
@(private)
particle_17 :: proc(old:^asset.Blob) -> (bytes:[]u8,error:asset.Error) {
    return append_field(old,17,"particle","shape_offset",[3]f32{})
}
