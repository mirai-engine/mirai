package eval

import "core:fmt"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:testing"

@(test)
metahuman_bad_bank :: proc(t:^testing.T) {
    header := [7]u32{0x4642484d,1,1,9,52,1,1}
    b := MetaHuman_Bank{data=mem.slice_to_bytes(header[:])}
    for i in 0..=len(b.data) {
        short := MetaHuman_Bank{data=b.data[:i]}
        testing.expect(t,mh_parse(&short)==.Invalid_Model)
    }
    header[1] = 0
    testing.expect(t,mh_parse(&b)==.Version_Mismatch)
}

@(test)
metahuman_grounded :: proc(t:^testing.T) {
    dir := os.get_env("METAHUMAN_BANK",context.temp_allocator)
    if dir=="" {
        dir = #directory+"/../../../../bin/metahuman-bank"
        if !os.exists(dir) {return}
    }
    bank,e := metahuman_load_file(fmt.tprintf("%s/metahuman_bank.bin",dir))
    if !testing.expectf(t,e==.None,"MetaHuman load %v",e) {return}
    defer metahuman_destroy(&bank)
    testing.expect(t,len(bank.identities)>=2 && bank.cut_count>=2)
    truncated := MetaHuman_Bank{
        data=bank.data[:len(bank.data)-1],allocator=context.allocator,
    }
    testing.expect(t,mh_parse(&truncated)==.Invalid_Model)
    delete(truncated.identities)
    for &id,i in bank.identities {
        pos := make([]V3,id.vertices)
        defer delete(pos)
        normal := make([]V3,id.vertices)
        defer delete(normal)
        tangent := make([][4]f32,id.vertices)
        defer delete(tangent)
        testing.expect(t,id.face[0].name=="head_lod0_mesh" && len(id.face[0].positions)==24408)
        testing.expect(t,id.face[1].name=="teeth_lod0_mesh" &&
                         id.face[6].name=="eyelashes_lod0_mesh")
        testing.expect(t,id.face[3].name=="eyeLeft_lod0_mesh" &&
                         id.face[4].name=="eyeRight_lod0_mesh")
        eight := false
        for w in id.face[0].weights {if w[7]>0 {eight=true; break}}
        testing.expect(t,eight)
        if i>0 {
            extent:f32
            for p,k in id.face[0].positions {
                extent=max(extent,linalg.length(p-bank.identities[0].face[0].positions[k]))
            }
            testing.expect(t,extent>0.001)
        }
        levels:[72]f32
        weights := levels[:bank.channel_count]
        for m,j in id.channels[:bank.channel_count] {
            weights[j] = 1
            actor,err := evaluate_metahuman(&bank,i,0,weights,pos,normal,tangent)
            weights[j] = 0
            if !testing.expectf(t,err==.None,"%s %s %v",id.name,m.name,err) {return}
            distance:f32
            for p,k in actor.face[0].positions {
                distance = max(distance,linalg.length(p-id.face[0].positions[k]))
            }
            moved := false
            for d in m.deltas {if linalg.length(d.position)>1e-5 {moved=true; break}}
            testing.expectf(t,moved,"Empty expression %s",m.name)
            if m.name=="jawOpen" {testing.expect(t,distance>0.01)}
            testing.expect(t,actor.archetype==.Grounded && len(actor.morphs)>=52)
        }
        for cut in 0..<bank.cut_count {
            actor,err := evaluate_metahuman(&bank,i,cut,nil,pos,normal,tangent)
            if !testing.expect(t,err==.None) {return}
            testing.expect(t,len(actor.hair[0].triangles)>len(actor.hair[1].triangles))
            for lod in actor.hair {
                lo,hi := f32(1),f32(0)
                for ao in lod.visibility {lo=min(lo,ao); hi=max(hi,ao)}
                testing.expect(t,lo<hi && len(lod.triangles)>10000)
            }
            maps := metahuman_textures(&actor)
            for path in ([]string{maps.albedo,maps.normal,maps.roughness,maps.eye,maps.eye_normal,
                maps.lashes,maps.teeth,maps.teeth_normal,maps.brow,maps.mask,maps.depth,
                maps.tangent,maps.scalp,maps.iris,maps.sclera,maps.lash_coverage,
                maps.teeth_masks}) {
                testing.expectf(t,os.exists(fmt.tprintf("%s/%s",dir,path)),"Missing %s",path)
            }
        }
        _,short := evaluate_metahuman(&bank,i,0,nil,pos[1:],normal,tangent)
        testing.expect(t,short==.Invalid_Target)
        weights[0] = 1.1
        _,err := evaluate_metahuman(&bank,i,0,weights,pos,normal,tangent)
        testing.expect(t,err==.Invalid_Recipe)
    }
}
