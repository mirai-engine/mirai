package migrate

import "mirai:asset"
import "mirai:std/base"

PCG_KIND :: asset.Fourcc(u32('P')|u32('C')<<8|u32('G')<<16|u32('G')<<24)

// Rows of version 4, frozen here: the pcg plugin is not imported into the CLI.
@(private="file")
Info_4 :: struct {
    seed:u32,
    cell_size:f32 `mirai:"min=4,max=256,unit=m"`,
    next_layer,next_point:u32,
    ecotopes:u32 `mirai:"max=8"`,
    revision:u32,
    cell_auto:bool,
}
@(private="file")
Rule_4 :: struct {
    enabled:bool,
    slope:[2]f32 `mirai:"angle"`,
    height:[2]f32 `mirai:"unit=m"`,
    layers:[4]base.Asset_Id,
    weight:f32 `mirai:"min=0,max=1"`,
    whole:bool,
}
@(private="file")
Params_4 :: struct {
    id:u32,
    tier:enum u8 {Macro,Meso,Micro},
    kind:enum u8 {Scatter,Cascade,Grammar,Authored},
    auto:bit_set[enum u8 {Tier,Filler,Cull,Impostor};u8],
    parent_layer:u32,
    channel:u32 `mirai:"max=7"`,
    asset:base.Asset_Id,
    density:f32 `mirai:"min=0"`,
    radius:f32 `mirai:"min=0,unit=m"`,
    scale:[2]f32 `mirai:"min=0"`,
    height:[2]f32 `mirai:"min=0"`,
    yaw:f32 `mirai:"angle"`,
    tilt:f32 `mirai:"angle"`,
    align:f32 `mirai:"min=0,max=1"`,
    offset:[2]f32 `mirai:"unit=m"`,
    cull_distance:f32 `mirai:"min=0,unit=m"`,
    fade_distance:f32 `mirai:"min=0,unit=m"`,
    impostor_distance:f32 `mirai:"min=0,unit=m"`,
    filler:bool,
    collides:bool,
    dither_group:u16,
    ground_rule:Rule_4,
}
@(private="file")
Layer_4 :: struct {
    params:Params_4,
    field_first,field_count:u32,
    grammar_first,grammar_count:u32,
    symbol_first,symbol_count:u32,
}
@(private="file")
Symbol_4 :: struct {
    name:[32]u8 `mirai:"text"`,
    unit_size:f32 `mirai:"min=0,unit=m"`,
    scalable:bool,
    asset:base.Asset_Id,
    size:[2]f32 `mirai:"readonly,unit=m"`,
}

// Every value of a layer stays as it was given, 0 for a distance that never
// comes included: nothing is left to be chosen by what the layer places.
@(private)
pcg_4 :: proc(old:^asset.Blob) -> (bytes:[]u8,error:asset.Error) {
    file:asset.Asset
    asset.asset_open(&file,old.data) or_return
    defer asset.asset_close(&file)
    doc:asset.Document
    asset.document_from_asset(&doc,&file) or_return
    defer asset.document_destroy(&doc)
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    doc.kind_version=4
    _=character_convert(&doc,&types,"pcg",Info_4) or_return
    _=character_convert(&doc,&types,"layers",Layer_4) or_return
    _=character_convert(&doc,&types,"symbols",Symbol_4) or_return
    return asset.document_bytes(&doc)
}
