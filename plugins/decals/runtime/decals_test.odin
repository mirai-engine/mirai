package decals

import "core:math/linalg"
import "core:testing"
import "mirai:asset"
import render "mirai:engine/render"
import "mirai:std/base"
import mm "mirai:std/math"

// A decal goes to the shaders relative to the origin the renderer draws from:
// its box from where its place is, and its place by the origin.
@(test)
decals_go_to_the_shaders_relative_to_the_origin :: proc(t:^testing.T) {
    pose:=mm.Transform{position={-20000.25,12,15000.5},rotation=mm.quat_axis_angle({0,1,0},0.6),scale={2,1,3}}
    to_world:=mm.transform_matrix(pose)
    d:=Gpu_Decal{to_box=mm.mat4_rows(linalg.inverse(to_world)),to_world=mm.mat4_rows(to_world),color=1}
    origin:=[3]f32{-19456,0,15360}
    relative:=decal_relative(d,origin)
    testing.expect_value(t,relative.to_box,render.origin_from_place(d.to_box,pose.position,origin))
    testing.expect_value(t,relative.to_world,render.origin_to_world(d.to_world,origin))
    testing.expect_value(t,relative.color,d.color)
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
