// The human cage stays independent. A plan describes a rig in rest space and
// the tissue envelopes, shells and small details attached to its joints.
package creatures

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"

V :: [3]f32
SCHEMA :: "biomodeling.creature.v1"

Node :: struct {
    name, parent: string,
    brace: string, // optional second tissue attachment, independent of bone hierarchy
    at, radius: V,
    pair, bridge, contact: bool,
    stagger: f32, // equal and opposite longitudinal stance offsets
    shell: f32, // radius of the articulated plate at the parent
}
Detail :: struct {
    kind, parent: string,
    at, radius, tip: V,
    pair: bool,
    tone: int,
    sections: []Section,
    rim: []V, // front midline to rear midline along the right side of a shield
}
Section :: [7]f32 // center, vector from center to leading edge, half thickness
Module :: struct {
    nodes: []Node,
    details: []Detail,
    profile: []Profile,
}
Plan :: struct {
    id, label, family, coat: string,
    unit: f32, // metres per design unit
    palette: [4]V,
    body, head, limbs, tail: Module,
}
Library :: map[string]Plan
Spec :: struct {id, label: string, min, max, initial: f32}

SLOTS :: [?]string{"head","limbs","tail"}
SPECS :: [?]Spec{
    {"scale","Overall size",0.45,1.8,1},
    {"breadth","Body width",0.82,1.22,1},
    {"length","Body length",0.88,1.14,1},
    {"head_size","Head size",0.82,1.2,1},
    {"tail_length","Tail length",0.70,1.35,1},
    {"stance","Limb span",0.90,1.17,1},
    {"pattern","Marking contrast",0,1,0.72},
    {"cover","Surface detail",0,1,0.8},
}

library :: proc() -> (Library,bool) {
    files := [?][]byte{#load("plans/dog.json"), #load("plans/raptor.json"), #load("plans/alien.json"),
                       #load("plans/fish.json"), #load("plans/whale.json"),
                       #load("plans/beetle.json"), #load("plans/crab.json"),
                       #load("plans/snake.json"), #load("plans/trex.json"), #load("plans/mantis.json")}
    lib := make(Library)
    for file in files {
        p,ok:=parse_plan(file,context.allocator)
        if !ok || p.id in lib {return nil,false}
        lib[p.id]=p
    }
    return lib,true
}

Recipe :: struct {
    schema, species:string,
    seed:int,
    parts:map[string]string,
    traits:map[string]f32,
    activation:f32,
}

defaults :: proc(id:string, seed:int) -> Recipe {
    r:=Recipe{SCHEMA,id,seed,make(map[string]string),make(map[string]f32),0}
    for part in SLOTS {r.parts[part]=id}
    state:=u32(seed)
    for s in SPECS {
        state=state*1664525+1013904223
        variation:=(f32(state>>8)/16777216-0.5)*0.48
        r.traits[s.id]=s.initial+variation*(s.max-s.min)
    }
    return r
}

check :: proc(r:Recipe,lib:Library) -> string {
    if r.schema!=SCHEMA || r.species not_in lib {return "unknown creature species or schema"}
    if r.seed<1 || r.seed>2147483647 {return "invalid seed"}
    if len(r.parts)!=len(SLOTS) || len(r.traits)!=len(SPECS) {return "expected complete creature parts and traits"}
    for slot in SLOTS {
        donor:=r.parts[slot]
        if donor not_in lib || lib[donor].family!=lib[r.species].family {
            return fmt.tprintf("incompatible or missing %s module for %s",slot,r.species)
        }
    }
    for s in SPECS {
        x,ok:=r.traits[s.id]
        if !ok || !(x>=s.min && x<=s.max) {return fmt.tprintf("expected %s in [%g, %g]",s.id,s.min,s.max)}
    }
    return ""
}

dot :: proc(a,b:V)->f32 {return a.x*b.x+a.y*b.y+a.z*b.z}
norm :: proc(a:V)->f32 {return math.sqrt(dot(a,a))}
unit :: proc(a:V)->V {return a/max(1e-10,norm(a))}
cross :: proc(a,b:V)->V {return {a.y*b.z-a.z*b.y,a.z*b.x-a.x*b.z,a.x*b.y-a.y*b.x}}
vmin :: proc(a,b:V)->V {return {min(a.x,b.x),min(a.y,b.y),min(a.z,b.z)}}
vmax :: proc(a,b:V)->V {return {max(a.x,b.x),max(a.y,b.y),max(a.z,b.z)}}

Envelope :: struct {a,b,ra,rb:V, parent,joint:int}
Feature :: struct {kind:string, p,r,q:V, joint,tone:int, sections:[]Section, rim:[]V}
Builder :: struct {
    plan:Plan,
    dna:Recipe,
    joints:[dynamic]Joint,
    fields:[dynamic]Envelope,
    features:[dynamic]Feature,
    feet:[dynamic]int,
    points, colors:[dynamic]V,
    uv:[dynamic][2]f32,
    ids:[dynamic][4]u16,
    weights:[dynamic][4]f32,
    skin,trim,coat,glass,vanes,membrane,armour:[dynamic]u32,
    detail:int,
    moving_fraction:f32,
    neck:V,
    base_normals:[dynamic]V,
    fibers:[dynamic]Fiber,
    profiled,clay,limbless:bool,
    profile:[dynamic]Profile,
    ventral_seam:[dynamic][2]u32,
    face_start:int,
    face_cells:[48][dynamic]u32, // surface triangle offsets in longitudinal bins
}

// The neck and rump are sockets. Donor heads and tails follow them when
// the trunk stretches. Limb roots use the same rest frame within a family.
assemble :: proc(m:^Builder,lib:Library) -> string {
    t:=m.dna.traits
    trunk:=V{t["breadth"],1,t["length"]}
    by_name:=make(map[string]int)
    radii:=make([dynamic]V)
    offsets:=make([dynamic]f32)
    for slot in ([]string{"body","head","limbs","tail"}) {
        mod:=m.plan.body
        scale,origin:=trunk,V{}
        donor:=lib[m.dna.parts[slot]]
        if slot=="head" || slot=="tail" {
            key:="neck" if slot=="head" else "rump"
            if slot=="head" {mod=donor.head; scale=V{1,1,1}*t["head_size"]}
            else {mod=donor.tail; scale={1,1,t["tail_length"]}}
            if len(mod.nodes)+len(mod.details)>0 {
                if key not_in by_name {return "missing head or tail socket"}
                origin=m.joints[by_name[key]].position
            }
        } else if slot=="limbs" {
            mod=donor.limbs
            m.limbless=len(mod.nodes)==0
            scale.x=t["stance"]
            // Match the donor's limb girdle to the receiver's transverse
            // diameter. Keep the feet apart on narrow trunks.
            if m.plan.family=="shell" {
                scale.x*=m.plan.body.nodes[0].radius.x/donor.body.nodes[0].radius.x
            }
        }
        for n in mod.nodes {
            for side in 0..<(2 if n.pair else 1) {
                suffix:="" if !n.pair else (".L" if side==0 else ".R")
                name:=fmt.aprintf("%s%s",n.name,suffix)
                if len(m.joints)>=255 {return "too many joints"}
                if name in by_name {return "duplicate joint"}
                parent:=-1
                if n.parent!="" {
                    k:=fmt.tprintf("%s%s",n.parent,suffix)
                    if k not_in by_name {k=n.parent}
                    if k not_in by_name {return fmt.tprintf("missing parent: %s",n.parent)}
                    parent=by_name[k]
                } else if len(m.joints)>0 {return "more than one root"}
                if parent<0 && (n.bridge || n.shell>0 || n.contact) {return "invalid root"}
                if n.bridge && n.radius.x>0 && radii[parent].x<=0 {return "missing parent radius"}
                p,r:=origin+n.at*scale,n.radius*scale
                if slot=="limbs" && !n.bridge && n.shell==0 {
                    // A proximal joint must enter the body, even at maximum span.
                    root:=m.joints[parent].position
                    p.x=min(p.x,0.96*radii[parent].x)
                    if abs(p.z-root.z)>radii[parent].z {p.z=(p.z+root.z)*0.5}
                }
                if side==1 {p.x= -p.x}
                dz:=n.stagger*scale.z*(f32(1) if side==0 else f32(-1))
                p.z+=dz
                append(&offsets,dz)
                id:=len(m.joints)
                by_name[name]=id
                if name=="neck" {m.neck=p}
                append(&m.joints,Joint{name,parent,p})
                append(&radii,r)
                if n.contact {append(&m.feet,id)}
                if n.shell>0 {
                    append(&m.features,Feature{"plate",m.joints[parent].position,{n.shell,r.y,r.z},p,parent,0,nil,nil})
                } else if r.x>0 {
                    f:=Envelope{p,p,r,r,id,id}
                    if n.bridge {
                        f.a=m.joints[parent].position
                        f.ra=radii[parent]
                        f.parent=parent
                    }
                    if m.dna.activation>0 && slot=="limbs" && n.bridge && muscle_link(n.name) {
                        rest:=norm((f.b-f.a)/scale)
                        if rest<0.001 {return "zero-length muscle"}
                        width:=muscle_width(norm(f.b-f.a)/max(rest,0.001),m.dna.activation)
                        f.ra*=width
                        f.rb*=width
                    }
                    append(&m.fields,f)
                    if n.brace!="" {
                        anchor,found:=by_name[n.brace]
                        if !found || anchor==id || radii[anchor].x==0 {return "invalid tissue anchor"}
                        append(&m.fields,Envelope{m.joints[anchor].position,p,radii[anchor],r,anchor,id})
                    }
                }
            }
        }
        for d in mod.details {
            for side in 0..<(2 if d.pair else 1) {
                k:=fmt.tprintf("%s%s",d.parent,".L" if side==0 else ".R")
                if !d.pair || k not_in by_name {k=d.parent}
                if k not_in by_name {return fmt.tprintf("missing detail attachment: %s",k)}
                if d.kind=="pant" && m.joints[by_name[k]].parent<0 {return "invalid jaw"}
                p,q:=origin+d.at*scale,origin+d.tip*scale
                if side==1 {p.x= -p.x; q.x= -q.x}
                dz:=offsets[by_name[k]]
                p.z+=dz; q.z+=dz
                radius:=d.radius*scale
                if d.kind!="spot" && d.kind!="nose" && d.kind!="digit" {radius.z=d.radius.z}
                sections:=make([]Section,len(d.sections))
                for s,i in d.sections {
                    center:=origin+V{s[0],s[1],s[2]}*scale
                    center.z+=dz
                    edge:=V{s[3],s[4],s[5]}*scale
                    if side==1 {center.x= -center.x;edge.x= -edge.x}
                    sections[i]={center.x,center.y,center.z,edge.x,edge.y,edge.z,s[6]}
                }
                rim:=make([]V,len(d.rim))
                for e,i in d.rim {rim[i]=origin+e*scale}
                append(&m.features,Feature{d.kind,p,radius,q,by_name[k],d.tone,sections,rim})
            }
        }
    }
    return ""
}

MAX_PLAN_BYTES :: 256*1024

plan_token :: proc(s:string) -> bool {
    if len(s)==0 || len(s)>48 {return false}
    for c in s {
        if !(c>='a' && c<='z' || c>='A' && c<='Z' || c>='0' && c<='9' ||
             c=='_' || c=='-') {return false}
    }
    return true
}

bounded :: proc(v:V,lo,hi:f32) -> bool {
    for x in v {if !(x>=lo && x<=hi) {return false}}
    return true
}

valid_detail :: proc(d:Detail,marine:bool) -> bool {
    if !plan_token(d.parent) || d.tone< -2 || d.tone>3 || !bounded(d.at,-512,512) ||
       !bounded(d.tip,-512,512) || !bounded(d.radius,0,64) {return false}
    switch d.kind {
    case "elytra","pronotum","head_plate","carapace":
        if len(d.rim)<3 || len(d.rim)>64 || len(d.sections)>0 {return false}
        for p in d.rim {if !bounded(p,-512,512) {return false}}
        return bounded(d.radius,0.001,64)
    case "ray_fin","crest","crown_fan","fork","flipper","fluke","dorsal":
        if len(d.sections)<2 || len(d.sections)>64 || len(d.rim)>0 {return false}
        for s in d.sections {
            for v in s {if !(abs(v)<=512) {return false}}
            if s[6]<0 || s[6]>64 {return false}
        }
        return true
    case "mouth","operculum","pleat":
        if !marine {return false}
    case "eye","naris","tympanum":
        if d.at.x==d.tip.x && d.at.z==d.tip.z {return false}
    case "digit","nose":
        if d.radius.z<=0 {return false}
    case "horn","tooth","tongue","claw","spike","plate","manual_digit","ear",
         "primary","secondary","covert","rectrix":
        if d.at==d.tip {return false}
    case "sickle","webbed_foot","stag_jaw","club","feelers","palp","hook","maxilliped",
         "scutellum","chela","movable","pant","lip":
    case: return false
    }
    return len(d.rim)==0 && len(d.sections)==0 && min(d.radius.x,d.radius.y)>=0.001
}

// The plan and decoded strings share the caller's arena. Resolve paired names,
// braces and attachment order with the same assembler used for grafts.
parse_plan :: proc(bytes:[]u8,allocator:mem.Allocator) -> (Plan,bool) {
    if len(bytes)==0 || len(bytes)>MAX_PLAN_BYTES || allocator.procedure==nil {return {},false}
    context.allocator=allocator
    p:Plan
    if json.unmarshal(bytes,&p,spec=.JSON,flags={.Disallow_Unknown_Fields,.Disallow_Short_Arrays,
                                      .Disallow_Integer_Wrap})!=nil ||
       !plan_token(p.id) || len(p.label)>128 || !(p.unit>=0.000001 && p.unit<=10) ||
       len(p.body.nodes)==0 || !bounded(p.body.nodes[0].radius,0.1,64) {return {},false}
    marine:=p.family=="marine"
    // The two marine pigment routines sample the joined axial profile.
    if !marine && (p.id=="whale" || p.id=="fish") {return {},false}
    switch p.family {
    case "land":
        if p.coat!="scale" && p.coat!="scales" && p.coat!="fur" && p.coat!="feathers" &&
           p.coat!="smooth" {return {},false}
    case "shell":
        if p.coat!="shell" && p.coat!="chitin" {return {},false}
    case "marine":
        if p.coat!="scales" && p.coat!="smooth" {return {},false}
    case: return {},false
    }
    for color in p.palette {if !bounded(color,0,1) {return {},false}}
    details,samples:=0,0
    for mod,i in ([4]Module{p.body,p.head,p.tail,p.limbs}) {
        if len(mod.nodes)>255 || len(mod.profile)>128 {return {},false}
        if marine && i<3 {
            if len(mod.profile)<2 {return {},false}
            for row,j in mod.profile {
                for v in row {if !(abs(v)<=512) {return {},false}}
                if row[1]>row[2] || row[3]<0 || abs(row[4])>1 ||
                   j>0 && row[0]-mod.profile[j-1][0]<0.001 {return {},false}
            }
            if i==1 && mod.profile[0][0]!=0 ||
               i==2 && mod.profile[len(mod.profile)-1][0]!=0 {return {},false}
        } else if len(mod.profile)>0 {return {},false}
        for n in mod.nodes {
            if !plan_token(n.name) || n.parent!="" && !plan_token(n.parent) ||
               n.brace!="" && !plan_token(n.brace) || !bounded(n.at,-512,512) ||
               !(abs(n.stagger)<=128 && n.shell>=0 && n.shell<=64) ||
               n.shell>0 && n.bridge {return {},false}
            if n.radius=={} {
                if n.brace!="" || n.contact || n.shell>0 {return {},false}
            } else if !bounded(n.radius,0.01,64) {return {},false}
        }
        for d in mod.details {
            copies:=2 if d.pair else 1
            details+=copies
            samples+=copies*(len(d.sections)+len(d.rim))
            if details>256 || samples>512 || !valid_detail(d,marine) {return {},false}
        }
    }
    lib:=make(Library)
    lib[p.id]=p
    m:=Builder{plan=p,dna=defaults(p.id,1)}
    if assemble(&m,lib)!="" {return {},false}
    return p,true
}
