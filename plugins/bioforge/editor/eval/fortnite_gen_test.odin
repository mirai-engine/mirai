package eval

import "core:mem"
import "core:os"
import "core:testing"

catalog_fixture :: proc() -> []u8 {
    data:=make([dynamic]u8,0,1500,context.temp_allocator)
    put :: proc(dst:^[dynamic]u8, values:[]$T) {
        append(dst,..mem.slice_to_bytes(values))
    }
    append(&data,"BFCH")
    put(&data,[]u32{1,2,3,8,3})
    points:=[]V3{{0,0,0},{1,0,0},{0,1,0},{0,0,1},{1,0,1},{0,1,1}}
    put(&data,points)
    put(&data,[][6]f32{{1,0,0,0,0,0},{},{}})
    put(&data,[]f32{-0.70710678,0,0.70710678,0})
    for i in 0..<8 {
        put(&data,[]u32{1})
        append(&data,u8('0'+i))
        put(&data,[]i32{i32(i-1),0 if i==7 else -1})
        put(&data,[]f32{1,0,0,0,0,1,0,0,0,0,1,0})
    }
    for k in 0..<3 {
        put(&data,[]u32{u32(k),3,1})
        for c in ([]u8{'p','a','n','o'}) {
            put(&data,[]u32{1})
            append(&data,c)
        }
        for point in points[:3] {
            v:=Catalog_Vertex{position=point,joints={0,1,2,3,4,5,6,7},weights=0.125}
            put(&data,[]Catalog_Vertex{v})
        }
        put(&data,[]u32{0,1,2})
    }
    return data[:]
}

@(test)
catalog_rejects_invalid_data :: proc(t:^testing.T) {
    data:=catalog_fixture()
    for i in 0..<len(data) {
        _,err:=character_bank_read(data[:i])
        testing.expect(t,err!=.None)
    }
    for i in ([]int{0,4,8,12,16,20,24,96,168,len(data)-4}) {
        old:[4]u8
        copy(old[:],data[i:][:4])
        for &v in data[i:][:4] {v=255}
        _,err:=character_bank_read(data)
        testing.expect(t,err==(.Version_Mismatch if i==4 else .Invalid_Model))
        copy(data[i:],old[:])
    }
}

@(test)
catalog_blend_and_skin :: proc(t:^testing.T) {
    b,err:=character_bank_read(catalog_fixture())
    if !testing.expect_value(t,err,.None) {return}
    for part,i in b.parts {
        testing.expect(t,int(part.kind)==i && part.orm=="o")
        for v in part.vertices {
            for joint,k in v.joints {
                testing.expect(t,b.bones[joint].parent==i32(k-1) && v.weights[k]==0.125)
            }
        }
    }
    head:[3]Catalog_Vertex
    bones:[8]Catalog_Bone
    regions:[6]Catalog_Region
    regions[0]={1,0.5}
    err=character_blend(&b,[]f32{0.75,0.25},nil,regions,head[:],bones[:])
    testing.expect_value(t,err,.None)
    testing.expect(t,head[0].position.z==0.625 && head[1].position.z==0.25)
    testing.expect(t,bones[7].bind[11]==0.625 && b.bones[7].bind[11]==0)
    parts,pe:=character_parts(&b,head[:],1,2)
    testing.expect_value(t,pe,.None)
    testing.expect(t,parts[0].vertices[0].position.z==0.625 && parts[1].kind==1)
    _,bad:=character_parts(&b,head[:],2,1)
    testing.expect_value(t,bad,.Invalid_Model)
    for x in ([]f32{-1,1}) {
        err=character_blend(&b,nil,[]f32{x},{},head[:],bones[:])
        testing.expect_value(t,err,.None)
        testing.expect(t,head[0].position.z==(x+1)/2 && head[0].weights[7]==0.125)
    }
    err=character_blend(&b,[]f32{0,0},nil,{},head[:],bones[:])
    testing.expect_value(t,err,.Invalid_Model)
}

@(test)
catalog_disk_bank :: proc(t:^testing.T) {
    path:=os.get_env("BIOFORGE_TEST_BANK",context.temp_allocator)
    if path=="" {path="/home/tzbk/code/mirai/bin/fortnite-catalog/fortnite_bank.bin"}
    if !os.exists(path) {return}
    b,err:=character_bank_load(path)
    if !testing.expect_value(t,err,.None) {return}
    testing.expect(t,len(b.parts)>=18 && len(b.heads)==9*len(b.masks))
    r:=recipe_default(.Fortnite_Heroic,42)
    defer recipe_destroy(&r)
    actor,aerr:=evaluate_fortnite_actor(&b,&r,128)
    defer evaluated_actor_destroy(&actor)
    testing.expect_value(t,aerr,.None)
    testing.expect(t,actor.report.valid && len(actor.materials)>=5 && len(actor.body_joints8)==len(actor.body_mesh.positions))
}
