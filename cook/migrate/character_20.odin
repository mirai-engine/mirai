package migrate

import "mirai:asset"

// Aim is explicit. A space without a declared purpose belongs to Blend_Spaces.
@(private)
character_20 :: proc(old:^asset.Blob) -> (bytes:[]u8,error:asset.Error) {
    return append_field(old,20,"layers","aim",false)
}
