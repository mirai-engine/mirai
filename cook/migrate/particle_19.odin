package migrate

import "mirai:asset"

@(private)
particle_19 :: proc(old:^asset.Blob) -> (bytes:[]u8,error:asset.Error) {
    return append_field(old,19,"particle","pivot",[2]f32{.5,.5})
}
