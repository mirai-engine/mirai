package creatures

import "core:fmt"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import eval "plugins:bioforge/editor/eval"

Creature_Recipe :: struct {
    species:string,
    custom_plan_json:string,
    grafts:map[string]string,
    traits:map[string]f32,
    seed:int, // zero selects seed 1
    detail:int, // 0..2
    activation:f32, // 0..1
    archetype:eval.Archetype_Kind,
}

Creature_Error :: enum {None, Invalid_Recipe, Invalid_Surface, Invalid_Map, Out_Of_Memory}

// Each tapered cylinder joins two plan landmarks. Stretch scales cross-sectional
// area inversely, keeping the segment volume constant at rest activation.
muscle_width :: proc(stretch,activation:f32) -> f32 {
    return (1+0.25*activation)/math.sqrt(stretch)
}

muscle_link :: proc(insertion:string) -> bool {
    switch insertion {
    case "thigh","knee","shin","calf","elbow","radius",
         "front_upper","front_joint","mid_upper","mid_joint","hind_upper","hind_joint":
        return true
    }
    return false
}

// A half turn around Y preserves the source's CCW winding and anatomical sides.
mirai_space :: proc(p:V) -> V {return {-p.x,p.y,-p.z}}

role :: proc(name:string,arms:bool) -> string {
    if arms {
        switch name {
        case "shoulder": return "upperarm"
        case "elbow": return "lowerarm"
        case "wrist","hand": return name
        }
    }
    switch name {
    case "loin": return "spine_01"
    case "chest": return "spine_02"
    case "neck": return "neck_01"
    case "skull": return "head"
    case "scapula","front_root": return "front_leg_shoulder"
    case "shoulder","front_upper": return "front_leg_upper"
    case "elbow","front_joint": return "front_leg_lower"
    case "radius": return "front_leg_radius"
    case "wrist","front_ankle": return "front_leg_ankle"
    case "front_paw","front_foot": return "front_leg_foot"
    case "hip","hind_root": return "back_leg_pelvis"
    case "thigh","hind_upper": return "back_leg_upper"
    case "knee","hind_joint": return "back_leg_lower"
    // The body detector treats any sided "leg" token as a knee before
    // looking for an ankle. Keep the hock and shank out of that match.
    case "calf","shin": return "back_shank"
    case "hock","heel": return "back_hock"
    case "ankle","metatarsus","hind_ankle": return "back_ankle"
    case "hind_paw","foot","hind_foot": return "back_leg_foot"
    case "mid_root": return "mid_leg_shoulder"
    case "mid_upper": return "mid_leg_upper"
    case "mid_joint": return "mid_leg_lower"
    case "mid_ankle": return "mid_leg_ankle"
    case "mid_foot": return "mid_leg_foot"
    }
    return name
}

rig :: proc(a:^eval.Evaluated_Actor,m:Model,allocator:mem.Allocator) -> bool {
    if reserve(&a.joints,len(m.joints)+1)!=nil || reserve(&a.sockets,4)!=nil {return false}
    name,e:=strings.clone(m.name,allocator)
    if e!=nil {return false}
    a.name=name
    root,err:=strings.clone("root",allocator)
    if err!=nil {return false}
    append(&a.joints,eval.Evaluated_Joint{name=root,parent= -1,tail=mirai_space(m.joints[0].position)})
    arms:=false
    for j in m.joints {if j.name=="hand.L" {arms=true;break}}
    tail_count:=0
    tail,jaw,back:="pelvis","head","spine_02"
    for j,i in m.joints {
        base:=j.name
        suffix:=""
        if strings.has_suffix(base,".L") || strings.has_suffix(base,".R") {
            suffix="_l" if base[len(base)-1]=='L' else "_r"
            base=base[:len(base)-2]
        }
        label:=fmt.tprintf("%s%s",role(base,arms),suffix)
        if strings.has_prefix(base,"tail_") || base=="peduncle" || base=="caudal" ||
           base=="abdomen" {
            tail_count+=1
            label=fmt.tprintf("tail_%02d",tail_count)
            tail=label
        }
        if base=="jaw" {jaw="jaw"}
        joint_name,je:=strings.clone(label,allocator)
        if je!=nil {return false}
        head:=mirai_space(j.position)
        end:=head+(head-a.joints[j.parent+1].head)*0.25
        for child in m.joints[i+1:] {
            if child.parent==i {end=mirai_space(child.position);break}
        }
        append(&a.joints,eval.Evaluated_Joint{joint_name,i32(j.parent+1),head,end})
    }
    for s in ([]eval.Socket_Def{{"head_mount","head",{}},{"back_saddle",back,{}},
                               {"tail_tip",tail,{}},{"jaw_grip",jaw,{}}}) {
        found:=false
        for j in a.joints {if j.name==s.bone {found=true;break}}
        if !found {continue}
        socket,ok:=eval.clone_socket(s,allocator)
        if !ok {return false}
        append(&a.sockets,socket)
    }
    return true
}

skin :: proc(ids:[4]u16,w:[4]f32) -> (bones,weights:[4]u8) {
    // Round cumulative weights so no lane can underflow and the total is exact.
    total:=w.x+w.y+w.z+w.w
    sum:f32
    previous:=0
    for value,i in w {
        sum+=value
        next:=int(255*sum/total+0.5)
        weights[i]=u8(next-previous)
        if weights[i]>0 {bones[i]=u8(ids[i]+1)}
        previous=next
    }
    return
}

// All intermediate plan, tessellation and map data dies with the scratch arena.
// The returned actor belongs to allocator and uses eval.evaluated_actor_destroy.
evaluate_creature :: proc(recipe:^Creature_Recipe,allocator:mem.Allocator) ->
    (actor:eval.Evaluated_Actor,error:Creature_Error) {
    if recipe==nil || allocator.procedure==nil || recipe.detail<0 || recipe.detail>2 ||
       !(recipe.activation>=0 && recipe.activation<=1) || recipe.seed<0 ||
       recipe.seed>2147483647 || recipe.archetype>.Fortnite_Heroic {return {},.Invalid_Recipe}
    arena:virtual.Arena
    if virtual.arena_init_growing(&arena)!=nil {return {},.Out_Of_Memory}
    defer virtual.arena_destroy(&arena)
    context.allocator=virtual.arena_allocator(&arena)
    context.temp_allocator=context.allocator
    lib,loaded:=library()
    if !loaded {return {},.Invalid_Recipe}
    species:=recipe.species
    if recipe.custom_plan_json!="" {
        plan,ok:=parse_plan(transmute([]u8)recipe.custom_plan_json,context.allocator)
        if !ok || species!="" && species!=plan.id {return {},.Invalid_Recipe}
        species=plan.id
        lib[species]=plan
    }
    r:=defaults(species,max(1,recipe.seed))
    for k,v in recipe.grafts {r.parts[k]=v}
    for k,v in recipe.traits {r.traits[k]=v}
    r.activation=recipe.activation
    if check(r,lib)!="" {return {},.Invalid_Recipe}
    m,report,problem:=build(lib,r,recipe.detail,false)
    if problem!="" || !report.valid || len(m.joints)>255 {return {},.Invalid_Surface}
    context.allocator=allocator
    a:eval.Evaluated_Actor
    defer if error!=.None {eval.evaluated_actor_destroy(&a)}
    a.species=.Quadruped
    if species=="alien" || species=="mantis" || len(recipe.grafts)>0 {a.species=.Humanoid_Hybrid}
    a.archetype=recipe.archetype
    if !rig(&a,m,allocator) {return {},.Out_Of_Memory}
    for j,i in a.joints {
        for previous in a.joints[:i] {
            if previous.name==j.name {return {},.Invalid_Recipe}
        }
    }
    if e:=copy_surface(&a,m); e!=.None {return {},e}
    if r.parts["head"]=="raptor" {
        for &mat in a.materials {
            if mat.name!="Eyes" {continue}
            if e:=copy_map(&mat.albedo,#load("maps/brownlight_eye.png")); e!=.None {return {},e}
            mat.iris_uv=RAPTOR_IRIS
            // Average linear RGB of the annulus between radii 35 and 112 pixels.
            mat.iris_gain=RAPTOR_IRIS_COLOR/V{0.15947,0.08763,0.02845}
        }
    }
    a.report={valid=true,bone_count=len(a.joints),vertex_count=len(a.body_mesh.positions),
              triangle_count=len(a.body_mesh.indices)/3}
    a.report.measurements.stature_mm=report.measurements.height_mm
    for warning in report.warnings {
        if _,e:=append(&a.report.warnings,warning); e!=nil {return {},.Out_Of_Memory}
    }
    return a,.None
}
