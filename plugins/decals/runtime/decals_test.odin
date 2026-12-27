package decals

import "core:testing"
import "mirai:asset"
import "mirai:std/base"
import mm "mirai:std/math"

// The renderer takes a decal where its entity is, with what it can write: no normal
// without its map, and nothing in a box without volume.
@(test)
a_decal_goes_to_the_renderer_with_its_box :: proc(t:^testing.T) {
    none:=max(u32)
    place:=mm.Transform{position={-20000.25,12,15000.5},rotation=mm.quat_axis_angle({0,1,0},0.6),scale={2,1,3}}
    d:=DECAL_DEFAULT
    d.writes,d.roughness,d.metallic,d.emission={.Color,.Normal,.Emission},2,-1,{1,2,3}
    p:=decal_projected(d,place,7,none)
    testing.expect(t,p.to_world==mm.transform_matrix(place) && p.color==d.color && p.fade==d.fade && p.emission==d.emission)
    testing.expect(t,p.texture==7 && p.normal_map==none && p.roughness==1 && p.metallic==0)
    testing.expect_value(t,p.writes,asset.Decal_Writes{.Color,.Emission})
    testing.expect_value(t,decal_projected(d,place,none,9).writes,d.writes)
    place.scale.y=0
    testing.expect_value(t,decal_projected(d,place,7,9).writes,asset.Decal_Writes{})
}

// Without writes a decal changes what its fields give a value to; with them, that alone.
@(test)
a_decal_writes_the_channels_its_fields_give :: proc(t:^testing.T) {
    image:=base.Asset_Id{1,2}
    Case :: struct {name:string,edit:proc(d:^Decal,image:base.Asset_Id),writes:asset.Decal_Writes}
    for c in ([]Case{
        {"as it starts",proc(d:^Decal,image:base.Asset_Id) {},{.Color}},
        {"half transparent",proc(d:^Decal,image:base.Asset_Id) {d.color.a=0.5},{.Color}},
        {"an image",proc(d:^Decal,image:base.Asset_Id) {d.texture=image},{.Color}},
        {"only bumps",proc(d:^Decal,image:base.Asset_Id) {d.normal_map=image},{.Normal}},
        {"tinted bumps",proc(d:^Decal,image:base.Asset_Id) {d.normal_map=image;d.color.g=0.5},{.Color,.Normal}},
        {"polish",proc(d:^Decal,image:base.Asset_Id) {d.metallic=1},{.Surface}},
        {"a lamp",proc(d:^Decal,image:base.Asset_Id) {d.texture=image;d.emission={0,3,0}},{.Color,.Emission}},
        {"what it says over its fields",proc(d:^Decal,image:base.Asset_Id) {d.texture=image;d.emission=1;d.roughness=0.5;d.writes={.Surface}},{.Surface}},
        {"a wet patch",proc(d:^Decal,image:base.Asset_Id) {d.writes={.Surface}},{.Surface}},
    }) {
        d:=DECAL_DEFAULT
        c.edit(&d,image)
        testing.expectf(t,decal_writes(d)==c.writes,"%s: %v",c.name,decal_writes(d))
    }
}
