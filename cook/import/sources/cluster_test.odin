package sources

import "core:path/filepath"
import "core:testing"
import "mirai:asset"
import importer "mirai:cook/import"
import "mirai:cook/prefab"

@(test)
demo_meshes_decode_all_levels_of_every_chain :: proc(t:^testing.T) {
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    folder,_:=test_project(t,"chain-levels")
    if folder=="" {return}
    for relative in ([]string{"gallery/vase.obj/Vase","gallery/plant.gltf/Plant","characters/mirai/mirai.glb/output_unwrapped"}) {
        file:asset.Asset
        source,name:=filepath.dir(relative),filepath.base(relative)
        copied:=copy_in(folder,DEMO,source)
        if filepath.ext(source)==".obj" {copy_in(folder,DEMO,"gallery/vase.mtl","gallery/vase_color.png")}
        report,import_error:=import_test(t,copied,{world=prefab.import_world(t),textures=.Uncompressed})
        if !testing.expectf(t,import_error.code==.None,"%s: %s",source,import_error.message) {return}
        defer importer.report_destroy(&report)
        written,found:=written_of(&report,asset.KIND_MESH,name)
        if !testing.expectf(t,found,"%s has no mesh %s",source,name) {return}
        if !testing.expect_value(t,asset.asset_load(&file,written.path),asset.Error.None) {return}
        defer asset.asset_close(&file)
        view,error:=asset.mesh_view(&file,&types)
        if !testing.expect_value(t,error,asset.Error.None) {return}
        if !testing.expect(t,asset.mesh_check_indices(view)) {return}
        vertices:=make([dynamic]asset.Vertex,context.temp_allocator)
        indices:=make([dynamic]u32,context.temp_allocator)
        if !testing.expect(t,asset.mesh_decode(view.geometry,&vertices,&indices)) {return}
        testing.expect_value(t,len(indices),3*int(view.info.triangle_count))
        for chain,c in view.chains {
            levels:=view.levels[chain.first_level:][:chain.level_count]
            testing.expect_value(t,levels[len(levels)-1].index_count,u32(0))
            for l,i in levels[:len(levels)-1] {
                clear(&vertices);clear(&indices)
                if !testing.expect(t,asset.mesh_level_decode(view.geometry,c,i,&vertices,&indices)) {return}
                testing.expect_value(t,len(indices),int(l.index_count))
                testing.expect_value(t,len(vertices),int(l.vertex_count))
                testing.expect(t,levels[i+1].error>l.error)
                for v in vertices {if !testing.expect(t,int(v.material)<len(view.slots)) {return}}
            }
        }
    }
}
