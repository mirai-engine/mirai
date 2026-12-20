package sources

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:cook/import/fbx"
import "mirai:cook/import/gltf"
import "mirai:cook/import/usd"
import "mirai:std/base"
import "mirai:std/geom"
import importer "mirai:cook/import"

// An OBJ of a sphere, smooth, with texture coordinates.
@(private="file")
sphere_obj :: proc(folder:string) -> string {
    sphere:geom.Mesh_Buffer
    geom.mesh_buffer_init(&sphere,context.temp_allocator)
    geom.sphere_build(&sphere,1,48,24)
    b:=strings.builder_make(context.temp_allocator)
    strings.write_string(&b,"o Ball\n")
    for position in sphere.positions {fmt.sbprintf(&b,"v %f %f %f\n",position.x,position.y,position.z)}
    for uv in sphere.uvs {fmt.sbprintf(&b,"vt %f %f\n",uv.x,uv.y)}
    for normal in sphere.normals {fmt.sbprintf(&b,"vn %f %f %f\n",normal.x,normal.y,normal.z)}
    for triangle in 0..<len(sphere.indices)/3 {
        a,b_,c:=sphere.indices[triangle*3]+1,sphere.indices[triangle*3+1]+1,sphere.indices[triangle*3+2]+1
        fmt.sbprintf(&b,"f %d/%d/%d %d/%d/%d %d/%d/%d\n",a,a,a,b_,b_,b_,c,c,c)
    }
    return write_text(folder,"ball.obj",strings.to_string(b))
}

@(test)
a_source_without_colliders_gives_a_mesh_of_levels_without_any :: proc(t:^testing.T) {
    _,folder:=test_project(t,"levels")
    if folder=="" {return}
    source:=sphere_obj(folder)
    model,ok:=import_ok(t,source,{front=.X})
    if !ok {return}
    defer importer.model_destroy(&model)
    testing.expect(t,model.settings.front==.X)
    report,error:=write_into(t,&model,fmt.tprintf("%s/out",folder),{front=.X})
    defer importer.report_destroy(&report)
    testing.expect_value(t,error.code,importer.Error_Code.None)
    if error.code!=.None || len(report.assets)==0 {return}
    written:=report.assets[len(report.assets)-1]
    testing.expect_value(t,written.kind,asset.KIND_MESH)
    testing.expect(t,strings.has_suffix(written.detail," triangles"),written.detail)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    a:asset.Asset
    if !testing.expect_value(t,asset.asset_load(&a,written.path),asset.Error.None) {return}
    defer asset.asset_close(&a)
    view,view_error:=asset.mesh_view(&a,&types)
    testing.expect_value(t,view_error,asset.Error.None)
    testing.expect(t,asset.mesh_check_indices(view))
    // The detail sums chains at the same level, omitting the empty end.
    levels:=0
    first,second:=u32(0),u32(0)
    for chain in view.chains {
        span:=view.levels[chain.first_level:][:chain.level_count]
        if !testing.expect(t,len(span)>=2 && span[len(span)-1].index_count==0) {return}
        levels=max(levels,len(span)-1)
        first+=span[0].index_count/3
        second+=span[1].index_count/3
    }
    testing.expect(t,levels>1 && strings.count(written.detail,"/")==levels-1,written.detail)
    testing.expect(t,len(view.colliders)==0 && len(view.collision_points)==0,"the import makes no collider the source does not give")
    testing.expect(t,view.source!=nil && view.source.settings_hash==importer.mesh_build_hash(model.settings) && view.source.settings_hash!=importer.mesh_build_hash({}),"the asset names the settings it was made with")
    testing.expect(t,first==view.info.triangle_count && second<first)
}

@(test)
glb_fbx_and_usd_share_the_scale_override :: proc(t:^testing.T) {
    Case :: struct {file:string,format:importer.Format,units:f32}
    for c in ([]Case{
        {"hierarchy.glb",gltf.FORMAT,1},
        {"hierarchy.fbx",fbx.FORMAT,.01},
        {"hierarchy.usda",usd.format(&USD_TEXT),1},
    }) {
        formats:=[1]importer.Format{c.format}
        path:=fmt.tprintf("%s%s",FIXTURES,c.file)
        original,ok:=import_ok(t,path,formats=formats[:])
        defer importer.model_destroy(&original)
        if !ok {continue}
        scaled,scaled_ok:=import_ok(t,path,{scale=.02},formats[:])
        defer importer.model_destroy(&scaled)
        if !scaled_ok {continue}
        testing.expect_value(t,scaled.space,importer.ENGINE_SPACE)
        testing.expect_value(t,len(scaled.meshes),len(original.meshes))
        for mesh,i in scaled.meshes {
            factor:=f32(.02)/c.units
            testing.expectf(t,close_to(mesh.bounds_min,original.meshes[i].bounds_min*factor) &&
                close_to(mesh.bounds_max,original.meshes[i].bounds_max*factor),
                "%s: scaled %v..%v, original %v..%v",c.file,mesh.bounds_min,mesh.bounds_max,
                original.meshes[i].bounds_min,original.meshes[i].bounds_max)
        }
    }
}

@(test)
a_mesh_records_only_the_settings_it_is_built_from :: proc(t:^testing.T) {
    hash:=importer.mesh_settings_hash
    testing.expect(t,hash({textures=.Uncompressed,image=.Normal,alpha_coverage=0.5})==hash({}),"the settings of textures and images do not build a mesh")
    testing.expect(t,hash({lods=.None})!=hash({}) && hash({front=.X})!=hash({}),"levels and the front do")
    testing.expect(t,hash({rig=.Humanoid})!=hash({}) && hash({rig=.Humanoid,rig_crotch=0.9})!=hash({rig=.Humanoid}),"and a rig that weights it, with what it is told of the body")
    testing.expect(t,hash({rig=.Fox})!=hash({rig=.Humanoid}) && hash({rig=.Fox})!=hash({rig=.Horse}),"each template its own")
    testing.expect(t,hash({rig=.Source,rig_crotch=0.9})==hash({}),"which means nothing to the rig of the source")
}

// An image imported again with another use is another texture of the same
// asset, made with the settings of that import.
@(test)
a_standalone_image_takes_its_use_from_its_settings :: proc(t:^testing.T) {
    root,folder:=test_project(t,"image-settings")
    if folder=="" {return}
    path:=fmt.tprintf("%s/normal.png",folder)
    _=os.write_entire_file(path,png_bytes(8,8,{128,128,255}))
    first,first_error:=importer.import_texture(path,test_options(t,path,{root=root,image=.Normal,textures=.Uncompressed}))
    if !testing.expectf(t,first_error.code==.None,"%s",first_error.message) {return}
    defer importer.report_destroy(&first)
    report,error:=importer.import_texture(path,test_options(t,path,{root=root,image=.Color,textures=.Uncompressed}))
    defer importer.report_destroy(&report)
    if !testing.expectf(t,error.code==.None,"%s",error.message) {return}
    testing.expect(t,report.assets[0].id==first.assets[0].id && !report.assets[0].kept,"the same asset, made again")
    testing.expect(t,strings.contains(report.assets[0].detail,"8x8"),report.assets[0].detail)
    testing.expect_value(t,report.settings,importer.Import_Settings{image=.Color,textures=.Uncompressed})
}

// The coverage of a standalone image is a setting of its import: the same
// settings keep the texture, others make it again with the same id.
@(test)
the_coverage_of_a_standalone_image_is_a_setting_of_its_import :: proc(t:^testing.T) {
    _,folder:=test_project(t,"image-coverage")
    if folder=="" {return}
    path:=fmt.tprintf("%s/leaves.png",folder)
    _=os.write_entire_file(path,png_bytes(16,16,{40,120,30},masked=true))
    import_image :: proc(t:^testing.T,path:string,options:importer.Import_Options,loc:=#caller_location) -> (written:importer.Written,coverage:f32,ok:bool) {
        report,error:=import_test(t,path,options)
        defer importer.report_destroy(&report)
        if !testing.expectf(t,error.code==.None && len(report.assets)==1,"%v %s",error.code,error.message,loc=loc) {return}
        written=report.assets[0]
        types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
        a:asset.Asset
        if !testing.expect_value(t,asset.asset_load(&a,written.path),asset.Error.None,loc=loc) {return}
        defer asset.asset_close(&a)
        view,view_error:=asset.texture_view(&a,&types)
        if !testing.expect_value(t,view_error,asset.Error.None,loc=loc) {return}
        return written,view.info.alpha_coverage,true
    }
    first,coverage,ok:=import_image(t,path,{image=.Color,alpha_coverage=0.5})
    if !ok {return}
    testing.expect_value(t,coverage,f32(0.5))
    again,kept_coverage,kept_ok:=import_image(t,path,{image=.Color,alpha_coverage=0.5})
    testing.expect(t,kept_ok && again.kept && again.id==first.id && kept_coverage==0.5,"the same settings keep the texture")
    other,other_coverage,other_ok:=import_image(t,path,{image=.Color})
    testing.expect(t,other_ok && !other.kept && other.id==first.id && other_coverage==0,"other settings make it again")
}

@(test)
a_vertex_that_is_not_a_number_fails_its_model_with_a_message :: proc(t:^testing.T) {
    _,folder:=test_project(t,"not_a_number")
    if folder=="" {return}
    model,ok:=import_ok(t,sphere_obj(folder),{})
    if !ok {return}
    defer importer.model_destroy(&model)
    model.meshes[0].vertices[5].position.y=transmute(f32)u32(0x7fc00000)
    out:=fmt.tprintf("%s/out",folder)
    report,error:=write_into(t,&model,out)
    defer importer.report_destroy(&report)
    testing.expect_value(t,error.code,importer.Error_Code.Malformed)
    testing.expectf(t,strings.contains(error.message,"not a number") && strings.contains(error.message,model.meshes[0].name),"%q",error.message)
    for file in files_of(fmt.tprintf("%s/assets",out)) {testing.expectf(t,strings.has_suffix(file,".obj"),"a failed import leaves no file: %s",file)}
}

@(test)
a_model_without_the_game_schema_leaves_no_parts :: proc(t:^testing.T) {
    root,assets:=test_project(t,"no-project-schema")
    if assets=="" {return}
    path:=write_text(root,"triangle.obj","o Triangle\nv 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n")
    report,problem:=project_import(root,path,nil,{})
    defer importer.report_destroy(&report)
    testing.expect_value(t,problem.code,importer.Error_Code.Write)
    testing.expectf(t,strings.contains(problem.message,"triangle.obj"),"%q",problem.message)
    testing.expect_value(t,len(files_of(assets)),0)
}
