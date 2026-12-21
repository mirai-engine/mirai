package asset

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:fmt"
import "core:testing"
import "mirai:std/base"
import mm "mirai:std/math"

// A welded bumpy sheet of side cells, one unit a cell, as a static mesh: its
// chain has levels to cut.
@(private="file")
far_sheet :: proc(side:int) -> (g:Mesh_Geometry) {
    vertices:=make([dynamic]Vertex,context.temp_allocator)
    indices:=make([dynamic]u32,context.temp_allocator)
    for z in 0..=side {
        for x in 0..=side {
            y:=0.3*math.sin(f32(x)*0.4)*math.cos(f32(z)*0.3)
            append(&vertices,Vertex{position={f32(x),y,f32(z)},normal=mm.normal_pack({0,1,0}),uv={f32(x),f32(z)}/f32(side),color=0xffffffff,tangent=mm.tangent_pack({1,0,0},1)})
        }
    }
    row:=u32(side+1)
    for z in 0..<u32(side) {
        for x in 0..<u32(side) {
            a:=z*row+x
            append(&indices,a,a+row,a+1,a+1,a+row,a+row+1)
        }
    }
    built:=mesh_chains_make({vertices=vertices[:]},indices[:],true,&g,context.temp_allocator)
    assert(built)
    return
}

@(private="file")
far_triangles :: proc(g:Mesh_Geometry,level:int) -> (count:u32) {
    for c in g.chains {count+=g.levels[int(c.first_level)+min(level,int(c.level_count)-1)].index_count/3}
    return
}

@(test)
a_far_mesh_joins_its_parts_in_one_slot_with_the_values_of_their_materials :: proc(t:^testing.T) {
    sheet:=far_sheet(48)
    red:=Far_Material{base_color={1,0,0,1},roughness=0.8}
    glowing:=Far_Material{base_color={0,0,1,1},roughness=0.2,metallic=1,emission={50,100,200}}
    parts:=[2]Far_Part{{geometry=sheet,placement=linalg.MATRIX4F32_IDENTITY},{geometry=sheet,placement=linalg.matrix4_translate_f32({100,0,0})}}
    parts[0].materials[0]=red
    parts[1].materials[0]=glowing
    far:Mesh_Geometry
    testing.expect(t,mesh_build_far(parts[:],0,&far,context.temp_allocator))
    testing.expect(t,far.flags>={.Has_Colors,.Has_Surface})
    testing.expect_value(t,far_triangles(far,0),2*far_triangles(sheet,0))
    testing.expect(t,far_triangles(far,1)>0 && far_triangles(far,1)<far_triangles(far,0))
    for run in far.runs {testing.expect_value(t,run.slot,u32(0))}
    // It round trips as any mesh.
    types:Types;types_init(&types);defer types_destroy(&types)
    path:=fmt.tprintf("%s/far.mesh",base.test_folder(t,"asset"))
    testing.expect_value(t,mesh_save(path,&types,{id={0xfa,0x12},geometry=far}),Error.None)
    a:Asset
    testing.expect_value(t,asset_load(&a,path),Error.None)
    defer asset_close(&a)
    view,error:=mesh_view(&a,&types)
    testing.expect_value(t,error,Error.None)
    testing.expect(t,.Has_Surface in view.info.flags && len(view.levels)==len(far.levels))
    decoder:Decoder
    if !testing.expect_value(t,decoder_init(&decoder),Error.None) {return}
    defer decoder_destroy(&decoder)
    for level,k in far.levels {
        if level.block_bytes==0 {continue}
        actual:=make([]u8,level.block_bytes,context.temp_allocator)
        if !testing.expect(t,mesh_level_block(view.geometry,k,actual,&decoder.stream)) {return}
        want:=far.level_data[level.data_offset:][:level.data_bytes]
        testing.expectf(t,string(actual)==string(want),"level %d round trips exactly",k)
        layout:=mesh_level_layout(far.flags,level.vertex_count,level.index_count)
        colors:=mem.slice_data_cast([]u32,actual[layout.colors:layout.surfaces])
        surfaces:=mem.slice_data_cast([]Surface_Vertex,actual[layout.surfaces:layout.indices])
        for surface,i in surfaces {
            color:=mm.rgba8_unpack(colors[i])
            roughness,metallic:=f32(surface.material&255)/255,f32(surface.material>>8&255)/255
            emission:=mm.rgb9e5_unpack(surface.emission)
            testing.expectf(t,abs(color.r+color.b-1)<0.01 && color.g==0,"%v",color)
            testing.expectf(t,abs(roughness-(0.8*color.r+0.2*color.b))<0.01 && abs(metallic-color.b)<0.01,"%v %v %v",color,roughness,metallic)
            testing.expectf(t,linalg.length(emission-[3]f32{50,100,200}*color.b)<2+color.b*2,"%v %v",color,emission)
        }
    }
}

@(test)
a_far_mesh_cuts_its_parts_at_its_error_in_the_space_of_the_section :: proc(t:^testing.T) {
    sheet:=far_sheet(48)
    // The cut at an error a little past that of level 1 of the sheet.
    error:=sheet.levels[1].error*1.01
    parts:=[1]Far_Part{{geometry=sheet,placement=linalg.MATRIX4F32_IDENTITY}}
    far:Mesh_Geometry
    testing.expect(t,mesh_build_far(parts[:],error,&far,context.temp_allocator))
    testing.expect(t,far_triangles(far,0)<far_triangles(sheet,0))
    // Scaled up four times, the same error is a finer cut of it.
    parts[0].placement=linalg.matrix4_scale_f32({4,4,4})
    near:Mesh_Geometry
    testing.expect(t,mesh_build_far(parts[:],error,&near,context.temp_allocator))
    testing.expect(t,far_triangles(near,0)>far_triangles(far,0))
}

@(test)
a_far_mesh_keeps_the_faces_of_a_mirrored_part_facing_out :: proc(t:^testing.T) {
    sheet:=far_sheet(8)
    parts:=[1]Far_Part{{geometry=sheet,placement=linalg.matrix4_scale_f32({-1,1,1})}}
    far:Mesh_Geometry
    testing.expect(t,mesh_build_far(parts[:],0,&far,context.temp_allocator))
    up:=0
    vertices:=make([dynamic]Vertex,context.temp_allocator)
    indices:=make([dynamic]u32,context.temp_allocator)
    if !testing.expect(t,mesh_decode(far,&vertices,&indices)) {return}
    for k:=0;k<len(indices);k+=3 {
        a,b,d:=vertices[indices[k]],vertices[indices[k+1]],vertices[indices[k+2]]
        face:=linalg.cross(b.position-a.position,d.position-a.position)
        if linalg.dot(face,mm.normal_unpack(a.normal))>0 {up+=1}
    }
    testing.expect_value(t,u32(up),far_triangles(sheet,0))
}

@(test)
a_far_material_reads_its_maps_where_the_vertex_points :: proc(t:^testing.T) {
    // A 2x1 texture, red left and green right, sRGB: the far mesh keeps it linear.
    pixels:=[8]u8{255,0,0,255,0,255,0,255}
    texels:=[][4]f32{{1,0,0,1},{0,1,0,1}}
    texture:=Far_Texture{2,1,texels}
    info:=Material_Info{base_color={1,1,1},opacity=1,roughness=1,metallic=0,ior=1.5}
    info.maps.base_color={scale={1,1}}
    m:=far_material(info,&texture,nil,nil)
    sheet:=far_sheet(48)
    parts:=[1]Far_Part{{geometry=sheet,placement=linalg.MATRIX4F32_IDENTITY}}
    parts[0].materials[0]=m
    far:Mesh_Geometry
    testing.expect(t,mesh_build_far(parts[:],0,&far,context.temp_allocator))
    vertices:=make([dynamic]Vertex,context.temp_allocator)
    indices:=make([dynamic]u32,context.temp_allocator)
    if !testing.expect(t,mesh_decode(sheet,&vertices,&indices)) {return}
    // The grid quantizes UVs per chain. Use the actual UV at the seam.
    by_xz:=make(map[[2]f32]u32,context.temp_allocator)
    for v in vertices {
        by_xz[v.position.xz]|=2 if v.uv.x>=0.5 && v.uv.x<1 else 1
    }
    clear(&vertices)
    clear(&indices)
    if !testing.expect(t,mesh_decode(far,&vertices,&indices)) {return}
    left,right:=0,0
    for v in vertices {
        color:=mm.rgba8_unpack(v.color)
        switch {
        case v.position.x<24: left+=1;testing.expect(t,color.r==1 && color.g==0,"left of u 0.5 is red")
        case v.position.x>24 && v.position.x<48: right+=1;testing.expect(t,color.g==1 && color.r==0,"right of it is green")
        case: testing.expect(t,by_xz[v.position.xz]&(2 if color.g==1 else 1)!=0)
        }
    }
    testing.expect(t,left>0 && right>0)
    // A texture level decodes as the far mesh reads it.
    view:=Texture_View{
        info=&Texture_Info{width=2,height=1,mip_count=1,format=.RGBA8,flags={.Srgb},layers=1},
        mips=[]Texture_Mip{{2,1,0,8}},texels=pixels[:],last=1,
    }
    decoded,ok:=far_texture(view,context.temp_allocator)
    testing.expect(t,ok && decoded.width==2 && decoded.height==1 && decoded.texels[0]==[4]f32{1,0,0,1} && decoded.texels[1]==[4]f32{0,1,0,1})
}

// A material program keeps its textures in parameters: the one that names a
// base color is the base color of a far mesh; a normal map is not.
@(test)
a_far_mesh_finds_the_base_color_of_a_program_by_its_parameters :: proc(t:^testing.T) {
    parameters:=make([]Material_Parameter,3,context.temp_allocator)
    text_set(parameters[0].name[:],"t2_Norm1");parameters[0].kind,parameters[0].texture=.Texture,{1,1}
    text_set(parameters[1].name[:],"t0_Dif");parameters[1].kind,parameters[1].texture=.Texture,{2,2}
    text_set(parameters[2].name[:],"Tint");parameters[2].kind=.Float
    testing.expect_value(t,far_base_parameter(parameters),base_id(2))
    text_set(parameters[0].name[:],"BaseColor")
    testing.expect_value(t,far_base_parameter(parameters),base_id(1))
    testing.expect_value(t,far_base_parameter(parameters[2:]),base_id(0))
}

@(private="file")
base_id :: proc(n:u64) -> base.Asset_Id {return {n,n}}

// The leaves of a card a masked material covers little are left out of a far mesh.
@(test)
a_far_mesh_leaves_out_what_a_masked_material_does_not_cover :: proc(t:^testing.T) {
    sheet:=far_sheet(16)
    clear_texture:=Far_Texture{1,1,[][4]f32{{1,1,1,0.1}}}
    info:=Material_Info{base_color={1,1,1},opacity=1,alpha_mode=.Mask,alpha_cutoff=0.5,ior=1.5}
    info.maps.base_color={scale={1,1}}
    parts:=[1]Far_Part{{geometry=sheet,placement=linalg.MATRIX4F32_IDENTITY}}
    parts[0].materials[0]=far_material(info,&clear_texture,nil,nil)
    far:Mesh_Geometry
    testing.expect(t,!mesh_build_far(parts[:],0,&far,context.temp_allocator),"nothing is covered: no far mesh")
    covered:=Far_Texture{1,1,[][4]f32{{1,1,1,0.9}}}
    parts[0].materials[0]=far_material(info,&covered,nil,nil)
    testing.expect(t,mesh_build_far(parts[:],0,&far,context.temp_allocator) && far_triangles(far,0)==far_triangles(sheet,0))
    // A decal changes the surface under it: the far mesh has none of it.
    decal:=info
    decal.alpha_mode=.Decal
    parts[0].materials[0]=far_material(decal,&covered,nil,nil)
    testing.expect(t,!mesh_build_far(parts[:],0,&far,context.temp_allocator),"a decal alone makes no far mesh")
}
