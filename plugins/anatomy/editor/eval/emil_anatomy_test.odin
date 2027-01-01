package eval

import "core:math/linalg"
import "core:os"
import "core:testing"
import mm "mirai:std/math"

@(test)
emil_eight_influences :: proc(t: ^testing.T) {
    joints:[8]Emil_Joint
    palette:[8]mm.Mat4
    for &m,i in palette {
        m=mm.MAT4_IDENTITY
        m[0,3]=f32(i)
    }
    v:=Emil_Vertex{
        normal={0,1,0},tangent={1,0,0,1},joints={0,1,2,3,4,5,6,7},
        weights={0.125,0.125,0.125,0.125,0.125,0.125,0.125,0.125},
        color={0,0,1,f32(Emil_Group.Biceps)},radial={0,1,0},
    }
    vertices:=[4]Emil_Vertex{v,v,v,v}
    vertices[1].position.x=1
    vertices[3].position.x=1
    for &other in vertices[2:] {
        other.color.w=f32(Emil_Group.Triceps)
        other.shell=1
    }
    pairs:=[2][2]u32{{0,1},{2,3}}
    mesh:=Emil_Mesh{joints=joints[:],vertices=vertices[:],endpoints=pairs[:]}
    out:[4]Emil_Posed
    widths:[2]f32
    drive:[Emil_Group]f32
    drive[.Biceps]=1
    testing.expect(t,emil_evaluate(mesh,palette[:],drive,widths[:],out[:])==.None)
    testing.expect(t,out[0].position.x==3.5 && abs(out[0].position.y-0.12)<1e-6)
    testing.expect(t,out[0].color.b==1 && out[2].color.b==0 && out[2].position.y==0)
    for &m in palette {m[0,0]=0.25}
    testing.expect(t,emil_evaluate(mesh,palette[:],{},widths[:],out[:])==.None)
    testing.expect(t,widths[0]==2 && out[0].position.y==1)
    testing.expect(t,emil_evaluate(mesh,palette[:7],{},widths[:],out[:])==.Invalid_Target)
    // Lower-body muscles encode longitudinal tendon/belly factor in color.a with r=0.28.
    vertices[0].color={0.75,0,0,f32(Emil_Group.Quadriceps)}
    vertices[1].color={0.10,0,0,f32(Emil_Group.Quadriceps)}
    drive[.Quadriceps]=0.5
    testing.expect(t,emil_evaluate(mesh,palette[:],drive,widths[:],out[:])==.None)
    testing.expect(t,abs(out[0].color.r-0.28)<1e-6 && abs(out[0].color.a-0.75)<1e-6)
    testing.expect(t,abs(out[1].color.a-0.10)<1e-6 && out[0].color.b>0.4 && out[0].color.b<0.6)
}

@(test)
emil_binary :: proc(t: ^testing.T) {
    for input in ([]string{"","EMIL\x02\x00\x00\x00","EMIL\x01\x00\x00\x00"}) {
        _,err:=emil_anatomy_load_bytes(transmute([]u8)input)
        expected:=Eval_Error.Invalid_Model
        if len(input)>4 && input[4]==2 {expected=.Version_Mismatch}
        testing.expect(t,err==expected)
    }
    // Optional extracted Chaos Flesh fixture. No Epic data lives in the repository.
    path:=os.get_env("BIOFORGE_EMIL_TEST",context.temp_allocator)
    if path=="" {return}
    bytes,io_err:=os.read_entire_file(path,context.allocator)
    testing.expect(t,io_err==nil && len(bytes)>24)
    if io_err!=nil || len(bytes)<=24 {return}
    defer delete(bytes)
    _,truncated:=emil_anatomy_load_bytes(bytes[:len(bytes)-1])
    testing.expect(t,truncated==.Invalid_Model)
    a,err:=emil_anatomy_load_bytes(bytes)
    testing.expect(t,err==.None)
    if err!=.None {return}
    defer emil_anatomy_destroy(&a)
    testing.expect(t,len(a.layers[.Muscles].endpoints)==97)
    // An invalid joint in the last influence must fail even when its weight is zero.
    last_joint:=24+len(a.layers[.Muscles].joints)*size_of(Emil_Joint)+
                int(offset_of(Emil_Vertex,joints))+7*size_of(u16)
    bytes[last_joint]=255
    _,invalid:=emil_anatomy_load_bytes(bytes)
    testing.expect(t,invalid==.Invalid_Model)
    counts:=[Emil_Layer]int{.Muscles=131872,.Skeleton=163826,.Skin=66521}
    for mesh,layer in a.layers {
        testing.expect(t,len(mesh.triangles)==counts[layer])
        palette:=make([]mm.Mat4,len(mesh.joints))
        defer delete(palette)
        for &m in palette {m=mm.MAT4_IDENTITY}
        out:=make([]Emil_Posed,len(mesh.vertices))
        defer delete(out)
        widths:[97]f32
        testing.expect(t,emil_evaluate(mesh,palette,{},widths[:],out)==.None)
        worst:f32
        for v,i in mesh.vertices {
            worst=max(worst,linalg.length(out[i].position-v.position))
        }
        testing.expect(t,worst<1e-5)
    }
}
