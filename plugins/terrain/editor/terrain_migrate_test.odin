package terrain_editor

import "core:fmt"
import "core:math"
import "core:os"
import "core:testing"
import "mirai:asset"
import "mirai:cook/migrate"
import "mirai:project"
import "mirai:std/base"
import terrain "plugins:terrain/runtime"

// `mirai migrate` brings a .terrain of version 14, which nothing reads until
// then, to the one this build writes: the coarse grid it gives a Volume is the
// one its samples give, bit for bit, whatever its size and layers, and its
// chunks take a multiple of the cells of that grid. A Heightfield stays as it
// was, and what is of this version is left alone.
@(test)
a_terrain_of_the_version_before_is_refused_until_it_migrates :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain_migrate")
    folder:=project.folder_path(root,.Assets,context.temp_allocator)
    if root=="" || !testing.expect(t,os.make_directory_all(folder)==nil) {return}
    p:=project.Project{root=root,active=[]int{0},plugins=make([]project.Plugin,1,context.temp_allocator)}
    kind:=&p.plugins[0].manifest.asset_kinds[0]
    base.text_set(kind.kind[:],"TERR")
    base.text_set(kind.extension[:],terrain.TERRAIN_EXTENSION)
    kind.version=terrain.TERRAIN_VERSION
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    Case :: struct {kind:terrain.Source_Kind,samples:[3]int,cell:f32,old,cells:u32}
    cases:=[]Case{
        {.Volume,{49,33,41},1,8,8},{.Volume,{150,97,83},0.5,12,16},{.Volume,{1100,41,33},2,32,32},{.Volume,{5,5,5},1,4,8},
        {.Heightfield,{65,1,65},1,12,12},
    }
    sources:=make([]terrain.Source,len(cases),context.temp_allocator)
    defer for &s in sources {terrain.source_destroy(&s)}
    for c,i in cases {
        s:=&sources[i]
        if !testing.expect(t,terrain.source_make(s,c.kind,c.samples,c.cell,int(c.cells)) && terrain.source_layer_set(s,1,terrain.LAYER_DEFAULT)) {return}
        for z in 0..<c.samples.z {for y in 0..<c.samples.y {for x in 0..<c.samples.x {
            d:=f32(y)-f32(c.samples.y)*0.5-5*math.sin(f32(x)*0.11)*math.cos(f32(z)*0.08)
            q:=[3]int{x,y,z}
            if c.kind==.Volume && !testing.expect(t,terrain.source_set(s,q,clamp(d,-4,4)*c.cell)) {return}
            if c.kind==.Heightfield {terrain.source_set(s,q,-d)}
        }}}
        change:=terrain.source_edit(s,{kind=.Paint,center={0,0,0},radius=10*c.cell,amount=1,layer=1})
        testing.expect(t,change.error==.None)
        if c.kind==.Volume {testing.expect(t,terrain.source_edit(s,{kind=.Carve,center={0,0,0},radius=c.cell,amount=1}).error==.None)}
        id:=base.Asset_Id{91,u64(i+1)}
        bytes,saved:=terrain.source_bytes(s,id,&types,context.temp_allocator)
        if !testing.expect_value(t,saved,asset.Error.None) {return}
        // As version 14 had it.
        doc:asset.Document
        testing.expect_value(t,asset.document_read(&doc,bytes),asset.Error.None)
        defer asset.document_destroy(&doc)
        doc.kind_version=14
        if c.kind==.Volume {
            coarse,held:=asset.document_table(&doc,"coarse")
            testing.expect(t,held)
            asset.document_table_remove(&doc,coarse)
            _,set:=asset.document_set(&doc,"terrain.chunk_cells",u64(c.old))
            testing.expect_value(t,set,asset.Locate_Error.None)
        }
        path:=fmt.tprintf("%s/%d.terrain",folder,i)
        testing.expect_value(t,asset.document_save(&doc,path),asset.Error.None)
        old:asset.Asset
        testing.expect_value(t,asset.asset_load(&old,path),asset.Error.None)
        refused:terrain.Source
        _,read:=terrain.source_read(&refused,&old,&types)
        testing.expect(t,!read && asset.kind_check(&old,terrain.TERRAIN_KIND,terrain.TERRAIN_VERSION)==.Version)
        asset.asset_close(&old)
    }
    count,problem:=migrate.run(&p)
    testing.expectf(t,problem=="" && count==len(cases),"%d migrated: %s",count,problem)
    for c,i in cases {
        file:asset.Asset
        if !testing.expect_value(t,asset.asset_load(&file,fmt.tprintf("%s/%d.terrain",folder,i)),asset.Error.None) {return}
        defer asset.asset_close(&file)
        moved:terrain.Source;defer terrain.source_destroy(&moved)
        id,read:=terrain.source_read(&moved,&file,&types,coarse=true)
        if !testing.expectf(t,read && id=={91,u64(i+1)} && terrain.coarse_ready(&moved),"%v %v is not read",c.kind,c.samples) {return}
        testing.expect_value(t,moved.info,sources[i].info)
        testing.expect_value(t,moved.chunk_cells,c.cells)
        if c.kind==.Heightfield {continue}
        testing.expect(t,terrain.grid_equal(&moved.field,&sources[i].field) && terrain.grid_equal(&moved.weights,&sources[i].weights))
        testing.expect(t,terrain.source_coarse_build(&sources[i]))
        testing.expectf(t,terrain.grid_equal(&moved.coarse.heights,&sources[i].coarse.heights) && terrain.grid_equal(&moved.coarse.weights,&sources[i].coarse.weights),"%v by %v: its samples give another grid",c.samples,c.cell)
    }
    count,problem=migrate.run(&p)
    testing.expect(t,count==0 && problem=="",problem)
}
