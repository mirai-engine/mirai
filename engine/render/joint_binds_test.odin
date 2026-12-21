package render

import "core:fmt"
import "core:math/linalg"
import "core:testing"
import "mirai:asset"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"

// The binds of the joints of a mesh take a point given in the space of a bone to where the
// palette of its skin (joint * inverse_bind) moves it from: with them the point lands where the
// bone has it, whatever its bind. A joint without an inverse is bound at the identity, and a
// mesh without joints or that is not there has none.
@(test)
the_binds_of_a_mesh_put_a_point_of_a_bone_where_its_palette_moves_it :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"joint-binds")
    if directory=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    bind:=linalg.matrix4_translate_f32({0.4,1.3,-0.2})*linalg.matrix4_rotate_f32(0.9,linalg.normalize([3]f32{1,2,-1}))*linalg.matrix4_scale_f32({1.25,1.25,1.25})
    flat:mm.Mat4
    flat[3,3]=1
    rig,rigid:=base.Asset_Id{0x7269,1},base.Asset_Id{0x7269,2}
    vertices:=[3]asset.Vertex{{position={0,0,0}},{position={1,0,0}},{position={0,1,0}}}
    skin:[3]asset.Skin_Vertex
    for &influence in skin {influence.weights[0]=255}
    desc:=asset.Mesh_Desc{id=rig,skeleton={0x5ce1,1},joints={{node=0,inverse_bind=1},{node=1,inverse_bind=linalg.inverse(bind)},{node=2,inverse_bind=flat}}}
    if !testing.expect(t,asset.mesh_chains_make({vertices=vertices[:],skin=skin[:]},{0,1,2},false,&desc.geometry,context.temp_allocator)) {return}
    if !testing.expect_value(t,asset.mesh_save(fmt.tprintf("%s/rig.mesh",directory),&types,desc),asset.Error.None) {return}
    plain:=asset.Mesh_Desc{id=rigid}
    if !testing.expect(t,asset.mesh_chains_make({vertices=vertices[:]},{0,1,2},false,&plain.geometry,context.temp_allocator)) {return}
    if !testing.expect_value(t,asset.mesh_save(fmt.tprintf("%s/rigid.mesh",directory),&types,plain),asset.Error.None) {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return}
    defer host.assets_destroy(&assets)

    binds:=mesh_joint_binds(&assets,rig,context.temp_allocator)
    if !testing.expect_value(t,len(binds),3) {return}
    testing.expect(t,binds[0]==mm.MAT4_IDENTITY && binds[2]==mm.MAT4_IDENTITY)
    // The bone this frame, in the space of the mesh, and the row of the palette of its joint.
    joint:=linalg.matrix4_translate_f32({-2,0.5,3})*linalg.matrix4_rotate_f32(-1.7,linalg.normalize([3]f32{0.3,1,0.2}))
    palette:=joint*desc.joints[1].inverse_bind
    for point in ([3][3]f32{{0,0,0},{0.1,0.2,-0.3},{-0.4,0.5,0.6}}) {
        given:=[4]f32{point.x,point.y,point.z,1}
        testing.expectf(t,linalg.length((palette*(binds[1]*given)-joint*given).xyz)<1e-5,"the point %v of the bone is elsewhere",point)
    }
    testing.expect(t,mesh_joint_binds(&assets,rigid,context.temp_allocator)==nil && mesh_joint_binds(&assets,{0xdead,1},context.temp_allocator)==nil)
    testing.expect(t,mesh_joint_binds(nil,rig,context.temp_allocator)==nil && mesh_joint_binds(&assets,{},context.temp_allocator)==nil)
}
