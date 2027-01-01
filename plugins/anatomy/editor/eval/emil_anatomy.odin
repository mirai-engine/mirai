package eval

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import mm "mirai:std/math"

Eval_Error :: enum {
    None, Invalid_Model, Version_Mismatch, Invalid_Recipe, Invalid_Target, Out_Of_Memory, IO,
}
V3 :: [3]f32
V2 :: [2]f32
Tri :: [3]u32

Evaluated_Texture :: struct {
    width, height: u32,
    rgba8: [dynamic]u8,
}

unit :: proc(v: V3) -> V3 {
    d := linalg.dot(v, v)
    if d < 1e-20 {return {0, 1, 0}}
    return v / math.sqrt(d)
}

@(private)
gym_read :: proc(bytes: ^[]u8, n: int, dst: ^[]$T) -> Eval_Error {
    size := n * size_of(T)
    if len(bytes^) < size {return .Invalid_Model}
    rows, err := make([]T, n)
    if err != nil {return .Out_Of_Memory}
    copy(mem.slice_to_bytes(rows), bytes^[:size])
    dst^ = rows
    bytes^ = bytes^[size:]
    return .None
}

Gym_Exercise :: enum {Squat, Bench_Press, Bicep_Curl, Pullover, Dorsalera}
Gym_Frame :: struct {
    time: f32,
    position: [67]V3,
    bar: V3,
    grip: [2]V3,
}

Emil_Group :: enum {
    Pectoralis, Deltoid_Anterior, Deltoid_Lateral, Deltoid_Posterior, Biceps, Triceps,
    Forearm_Flexors, Forearm_Extensors, Latissimus_Dorsi, Trapezius, Upper_Back_Rotators,
    Rectus_Abdominis, Obliques, Erector_Spinae, Neck, Gluteus, Quadriceps, Hamstrings,
    Adductors, Calves, Tibialis,
}
Emil_Layer :: enum {Muscles, Skeleton, Skin}

Emil_Material :: struct {
    surface, tendon_mask, normal_map: string,
}
EMIL_MATERIALS :: [Emil_Layer]Emil_Material {
    .Muscles = {surface="Muscle_Fiber", tendon_mask="emil_muscle_mask.png"},
    .Skeleton = {normal_map="emil_skel_normal.png"},
    .Skin = {surface="Translucent_Skin"},
}

Emil_Joint :: struct {
    name: [64]u8,
    inverse_bind: mm.Mat4,
}
Emil_Vertex :: struct {
    position, normal: V3,
    tangent: mm.Vec4,
    uv: V2,
    joints: [8]u16,
    weights: [8]f32,
    color: mm.Vec4, // Rest fibre along UV +V, group index in w.
    radial: V3,
    shell: u32,
}
#assert(size_of(Emil_Vertex)==128 && size_of(Emil_Joint)==128)

Emil_Mesh :: struct {
    joints: []Emil_Joint,
    vertices: []Emil_Vertex,
    triangles: []Tri,
    endpoints: [][2]u32,
}
Emil_Anatomy :: struct {
    layers: [Emil_Layer]Emil_Mesh,
    allocator: mem.Allocator,
}

emil_anatomy_destroy :: proc(a: ^Emil_Anatomy) {
    if a==nil || a.allocator.procedure==nil {return}
    for layer in a.layers {
        delete(layer.joints,a.allocator)
        delete(layer.vertices,a.allocator)
        delete(layer.triangles,a.allocator)
        delete(layer.endpoints,a.allocator)
    }
    a^={}
}

@(private)
emil_valid :: proc(m: Emil_Mesh) -> bool {
    for j in m.joints {
        if j.name[0]==0 || j.name[63]!=0 {return false}
        for x in transmute([16]f32)j.inverse_bind {
            if math.is_nan(x) || math.is_inf(x) {return false}
        }
    }
    for v in m.vertices {
        for vec in ([5]V3{v.position,v.normal,v.tangent.xyz,v.color.xyz,v.radial}) {
            for x in vec {
                if math.is_nan(x) || math.is_inf(x) {return false}
            }
        }
        for x in v.uv {
            if math.is_nan(x) || math.is_inf(x) {return false}
        }
        if abs(v.tangent.w)!=1 || !(v.color.w>=0 && v.color.w<=f32(Emil_Group.Tibialis)) ||
           math.floor(v.color.w)!=v.color.w {return false}
        sum:f32
        for w,i in v.weights {
            if !(w>=0 && w<=1) || int(v.joints[i])>=len(m.joints) {return false}
            sum+=w
        }
        if abs(sum-1)>1e-5 {return false}
        if len(m.endpoints)>0 {
            if int(v.shell)>=len(m.endpoints) {return false}
            first:=m.endpoints[v.shell][0]
            if int(first)>=len(m.vertices) || m.vertices[first].color.w!=v.color.w {return false}
        }
    }
    for ends,i in m.endpoints {
        for k in ends {
            if int(k)>=len(m.vertices) || int(m.vertices[k].shell)!=i {return false}
        }
        if linalg.length(m.vertices[ends[0]].position-m.vertices[ends[1]].position)<1e-6 {
            return false
        }
    }
    for tri in m.triangles {
        for k in tri {
            if int(k)>=len(m.vertices) || m.vertices[k].shell!=m.vertices[tri[0]].shell {
                return false
            }
        }
    }
    return true
}

emil_anatomy_load_bytes :: proc(data: []u8, allocator:=context.allocator) ->
    (result: Emil_Anatomy, error: Eval_Error) {
    if len(data)<8 || string(data[:4])!="EMIL" {return {},.Invalid_Model}
    if string(data[4:8])!="\x01\x00\x00\x00" {return {},.Version_Mismatch}
    a:=Emil_Anatomy{allocator=allocator}
    defer if error!=.None {emil_anatomy_destroy(&a)}
    context.allocator=allocator
    rest:=data[8:]
    for &m,layer in a.layers {
        if len(rest)<16 {return {},.Invalid_Model}
        h:[4]u32
        copy(mem.slice_to_bytes(h[:]),rest[:16])
        rest=rest[16:]
        if h[0]==0 || h[0]>65536 || h[1]==0 || h[2]==0 ||
           (layer==.Muscles)!=(h[3]>0) || h[3]>h[1] {return {},.Invalid_Model}
        gym_read(&rest,int(h[0]),&m.joints) or_return
        gym_read(&rest,int(h[1]),&m.vertices) or_return
        gym_read(&rest,int(h[2]),&m.triangles) or_return
        gym_read(&rest,int(h[3]),&m.endpoints) or_return
        if !emil_valid(m) {return {},.Invalid_Model}
    }
    if len(rest)!=0 {return {},.Invalid_Model}
    return a,.None
}

emil_anatomy_load_file :: proc(path: string, allocator:=context.allocator) ->
    (Emil_Anatomy,Eval_Error) {
    bytes,err:=os.read_entire_file(path,allocator)
    if err!=nil {return {},.IO}
    defer delete(bytes,allocator)
    return emil_anatomy_load_bytes(bytes,allocator)
}

Emil_Posed :: struct {
    position,normal: V3,
    tangent,color: mm.Vec4,
    uv: V2,
}

@(private)
emil_blend :: proc(v: Emil_Vertex, palette: []mm.Mat4) -> mm.Mat4 {
    m:[16]f32
    for w,i in v.weights {
        if w>0 {m+=transmute([16]f32)palette[v.joints[i]]*w}
    }
    return transmute(mm.Mat4)m
}

// Palette entries are joint model transforms multiplied by this layer's inverse binds.
// Evaluate Skin only when visible. Both output and shell scratch belong to the caller.
emil_evaluate :: proc(mesh: Emil_Mesh, palette: []mm.Mat4, drive: [Emil_Group]f32,
                      widths: []f32, out: []Emil_Posed, bulge:f32=0.12) -> Eval_Error {
    if len(palette)!=len(mesh.joints) || len(out)!=len(mesh.vertices) ||
       len(widths)<len(mesh.endpoints) {return .Invalid_Target}
    if !(bulge>=0 && bulge<=1) {return .Invalid_Recipe}
    active:[Emil_Group]f32
    for x,g in drive {
        if !(x>=0 && x<=1) {return .Invalid_Recipe}
        active[g]=x*x*(3-2*x)
    }
    for mat in palette {
        for x in transmute([16]f32)mat {
            if math.is_nan(x) || math.is_inf(x) {return .Invalid_Target}
        }
    }
    for pair,i in mesh.endpoints {
        a,b:=mesh.vertices[pair[0]],mesh.vertices[pair[1]]
        start:=mm.mat4_point(emil_blend(a,palette),a.position)
        end:=mm.mat4_point(emil_blend(b,palette),b.position)
        stretch:=linalg.length(end-start)/linalg.length(b.position-a.position)
        widths[i]=(1+bulge*active[Emil_Group(int(a.color.w))])/math.sqrt(max(stretch,0.01))
    }
    for v,i in mesh.vertices {
        mat:=emil_blend(v,palette)
        p:=v.position
        color:=mm.Vec4{1,1,1,1}
        if len(mesh.endpoints)>0 {
            group:=Emil_Group(int(v.color.w))
            heat:=active[group]
            if group>=.Gluteus {
                color={0.28,v.color.w/255,heat,clamp(v.color.x,0,1)}
            } else {
                color={0.5,v.color.w/255,heat,1}
            }
            p+=v.radial*(widths[v.shell]-1)
        }
        n:=linalg.normalize0(mm.mat4_vector(mat,v.normal))
        tangent:=mm.mat4_vector(mat,v.tangent.xyz)
        tangent=linalg.normalize0(tangent-n*linalg.dot(n,tangent))
        out[i]={mm.mat4_point(mat,p),n,{tangent.x,tangent.y,tangent.z,v.tangent.w},color,v.uv}
    }
    return .None
}
