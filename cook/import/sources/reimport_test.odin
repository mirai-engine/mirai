package sources

import "core:c"
import "core:encoding/base64"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import stbi "vendor:stb/image"
import "mirai:asset"
import importer "mirai:cook/import"
import "mirai:cook/prefab"
import "mirai:cook/import/gltf"
import "mirai:cook/textures"
import "mirai:project"
import "mirai:std/base"
import "mirai:store"

// A box with two materials, the first with the image wood.png next to it.
box_source :: proc(folder,file:string,first,second:string,roughness:="0.5") -> string {
    vertices:=[15]f32{0,0,0,1,0,0,0,1,0,0,0,1,0,0,1}
    encoded,_:=base64.encode(slice.to_bytes(vertices[:]),allocator=context.temp_allocator)
    _=os.write_entire_file(fmt.tprintf("%s/wood.png",folder),png_bytes(4,4,{150,90,40}))
    text:=strings.concatenate({`{"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0]}],"nodes":[{"name":"Box","mesh":0}],
        "meshes":[{"name":"Box","primitives":[{"attributes":{"POSITION":0,"TEXCOORD_0":1},"material":0},{"attributes":{"POSITION":0,"TEXCOORD_0":1},"material":1}]}],
        "materials":[{"name":"`,first,`","pbrMetallicRoughness":{"baseColorTexture":{"index":0},"roughnessFactor":`,roughness,`}},{"name":"`,second,`"}],
        "textures":[{"source":0}],"images":[{"name":"wood","uri":"wood.png"}],
        "buffers":[{"byteLength":60,"uri":"data:application/octet-stream;base64,`,encoded,`"}],"bufferViews":[{"buffer":0,"byteLength":36},{"buffer":0,"byteOffset":36,"byteLength":24}],
        "accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]},{"bufferView":1,"componentType":5126,"count":3,"type":"VEC2"}]}`},context.temp_allocator)
    return write_text(folder,file,text)
}

@(private="file")
box_import :: proc(t:^testing.T,source,root:string) -> (report:importer.Import_Report,ok:bool) {
    error:importer.Error
    report,error=import_test(t,source,{world=prefab.import_world(t),root=root,textures=.Uncompressed})
    ok=testing.expectf(t,error.code==.None,"%s: %s",source,error.message)
    return
}

@(private="file")
header_of :: proc(path:string) -> asset.Header {
    data,_:=os.read_entire_file(path,context.temp_allocator)
    header,_:=asset.header_read(data)
    return header
}

// What the slots of the mesh of a report name.
@(private="file")
slot_materials :: proc(t:^testing.T,report:^importer.Import_Report,types:^asset.Types) -> (materials:[2]base.Asset_Id) {
    mesh,found:=written_of(report,asset.KIND_MESH,"Box")
    if !testing.expect(t,found) {return}
    a,loaded:=read_asset(t,mesh,types)
    if !loaded {return}
    defer asset.asset_close(&a)
    view,error:=asset.mesh_view(&a,types)
    if !testing.expect_value(t,error,asset.Error.None) || !testing.expect_value(t,len(view.slots),2) {return}
    return {view.slots[0].material,view.slots[1].material}
}

// Every asset of an import is a file of the project in the folder of the
// model; its parts name its prefab, and importing it again writes the same
// files with the same ids.
@(test)
the_parts_of_an_import_name_its_prefab_and_keep_their_ids :: proc(t:^testing.T) {
    root,assets:=test_project(t,"reimport-parts-ids")
    if root=="" {return}
    os.make_directory_all(fmt.tprintf("%s/models",assets))
    source:=box_source(fmt.tprintf("%s/models",assets),"box.gltf","Wood","Paint")
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    first,ok:=box_import(t,source,root);if !ok {return};defer importer.report_destroy(&first)
    prefab,has_prefab:=written_of(&first,asset.KIND_PREFAB,"box")
    wood,has_wood:=written_of(&first,asset.KIND_MATERIAL,"Wood")
    if !testing.expect(t,has_prefab && has_wood && prefab.id!={} && prefab.id==first.prefab) {return}
    // The mesh is a part; Wood, whose island reaches across its texture, and Paint, without one, are not.
    for written in first.assets {
        header:=header_of(written.path)
        testing.expect_value(t,header.id,written.id)
        testing.expectf(t,header.owner==(written.kind==asset.KIND_MESH?prefab.id:base.Asset_Id{}),"%s: owner %v",written.path,header.owner)
        testing.expectf(t,strings.contains(written.path,"/assets/models/box"),"%s: in the folder of the model",written.path)
    }
    testing.expect(t,strings.has_prefix(wood.detail,"of its own: an island"),wood.detail)
    a,loaded:=read_asset(t,prefab,&types)
    if loaded {
        info,error:=asset.import_info(&a,&types)
        testing.expect(t,error==.None && info!=nil && string_of(info.source[:])=="box.gltf" && .Cooked in a.blob.header.flags,"the prefab records its import")
        asset.asset_close(&a)
    }

    // Again: the same files with the same ids.
    again,again_ok:=box_import(t,source,root);if !again_ok {return};defer importer.report_destroy(&again)
    testing.expect_value(t,len(again.assets),len(first.assets))
    for written in first.assets {
        same,found:=written_of(&again,written.kind,written.name)
        testing.expectf(t,found && same.id==written.id && same.path==written.path,"%s keeps its id and its file",written.name)
    }
    testing.expect_value(t,again.prefab,first.prefab)
    testing.expect_value(t,slot_materials(t,&again,&types)[0],wood.id)
    testing.expect_value(t,len(again.warnings),0)
}

// A source changed in place keeps the ids of the files it wrote, and a copy
// of the source is another import with ids of its own.
@(test)
a_changed_source_keeps_its_ids_and_a_copy_is_another_import :: proc(t:^testing.T) {
    root,assets:=test_project(t,"reimport-changed-source")
    if root=="" {return}
    source:=box_source(assets,"box.gltf","Wood","Paint")
    first,ok:=box_import(t,source,root);if !ok {return};defer importer.report_destroy(&first)

    box_source(assets,"box.gltf","Wood","Paint","0.8")
    changed,changed_ok:=box_import(t,source,root);if !changed_ok {return};defer importer.report_destroy(&changed)
    testing.expect_value(t,changed.prefab,first.prefab)
    for written in first.assets {
        same,found:=written_of(&changed,written.kind,written.name)
        testing.expectf(t,found && same.id==written.id && same.path==written.path,"%s keeps its id and its file",written.name)
    }
    testing.expect_value(t,len(changed.warnings),0)

    // The same bytes under another name: files and ids of its own, which take nothing of the other.
    copy:=box_source(assets,"copy.gltf","Wood","Paint","0.8")
    second,second_error:=import_test(t,copy,{world=prefab.import_world(t),root=root,textures=.Uncompressed})
    if !testing.expectf(t,second_error.code==.None,"%s",second_error.message) {return};defer importer.report_destroy(&second)
    testing.expect(t,second.prefab!={} && second.prefab!=first.prefab,"the copy writes a prefab of its own")
    for written in second.assets {
        testing.expectf(t,strings.contains(written.path,"/assets/copy/"),"%s: in the folder of the copy",written.path)
        for other in first.assets {testing.expectf(t,other.id!=written.id,"%s has an id of its own",written.path)}
    }
}

// A part is found by its kind and name alone: one renamed in the source is
// a new asset, and the file of the one that left stays as it is. A mesh
// taken out of the prefab in its file stays out.
@(test)
a_material_renamed_in_the_source_is_a_new_one_and_a_part_taken_out_is_left_alone :: proc(t:^testing.T) {
    root,assets:=test_project(t,"reimport-parts")
    if root=="" {return}
    source:=box_source(assets,"box.gltf","Wood","Paint")
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    first,ok:=box_import(t,source,root);if !ok {return};defer importer.report_destroy(&first)
    wood,_:=written_of(&first,asset.KIND_MATERIAL,"Wood")
    paint,_:=written_of(&first,asset.KIND_MATERIAL,"Paint")

    // Renamed in the source, the material is another asset: what named Wood does not get Oak.
    box_source(assets,"box.gltf","Oak","Paint")
    renamed,renamed_ok:=box_import(t,source,root);if !renamed_ok {return};defer importer.report_destroy(&renamed)
    oak,has_oak:=written_of(&renamed,asset.KIND_MATERIAL,"Oak")
    testing.expect(t,has_oak && oak.id!=wood.id && oak.path!=wood.path && header_of(wood.path).id==wood.id)
    testing.expect_value(t,slot_materials(t,&renamed,&types),[2]base.Asset_Id{oak.id,paint.id})

    // Whether a mesh is a part is decided once and kept in its file: taken out there, it stays out.
    mesh,_:=written_of(&renamed,asset.KIND_MESH,"Box")
    testing.expect(t,header_of(mesh.path).owner==first.prefab)
    data,_:=os.read_entire_file(mesh.path,context.temp_allocator)
    testing.expect_value(t,asset.header_owner_set(data,{}),asset.Error.None)
    testing.expect(t,os.write_entire_file(mesh.path,data)==nil)
    after,after_ok:=box_import(t,source,root);if !after_ok {return};defer importer.report_destroy(&after)
    box,has_box:=written_of(&after,asset.KIND_MESH,"Box")
    testing.expect(t,has_box && box.id==mesh.id)
    header:=header_of(box.path)
    testing.expect(t,header.owner=={} && .Cooked in header.flags,"the part taken out keeps its id and its import, and stays out of its owner")

    // Forced, every material and texture is a part.
    forced,forced_ok:=import_test(t,source,{world=prefab.import_world(t),root=root,textures=.Uncompressed,parts=.All})
    if !testing.expectf(t,forced_ok.code==.None,"%s",forced_ok.message) {return};defer importer.report_destroy(&forced)
    for written in forced.assets {
        if written.kind==asset.KIND_MATERIAL || written.kind==asset.KIND_TEXTURE {testing.expectf(t,header_of(written.path).owner==first.prefab,"%s is forced into the prefab",written.name)}
    }
}

// A PNG whose pixels a procedure gives.
@(private="file")
png_pixels :: proc(width,height:int,pixel:proc(x,y,width,height:int) -> [3]u8) -> []u8 {
    pixels:=make([]u8,width*height*4,context.temp_allocator)
    for y in 0..<height {
        for x in 0..<width {
            at:=(y*width+x)*4
            rgb:=pixel(x,y,width,height)
            pixels[at],pixels[at+1],pixels[at+2],pixels[at+3]=rgb[0],rgb[1],rgb[2],255
        }
    }
    sink:=Png_Sink{allocator=context.temp_allocator}
    stbi.write_png_to_func(png_sink,&sink,c.int(width),c.int(height),4,raw_data(pixels),c.ptrdiff_t(width*4))
    return sink.bytes[:]
}

// What does not repeat: a gradient, with a tint that tells images apart.
@(private="file") gradient_red :: proc(x,y,w,h:int) -> [3]u8 {return {u8(x*255/(w-1)),u8(y*255/(h-1)),40}}
@(private="file") gradient_blue :: proc(x,y,w,h:int) -> [3]u8 {return {u8(x*255/(w-1)),u8(y*255/(h-1)),200}}
@(private="file") gradient_green :: proc(x,y,w,h:int) -> [3]u8 {return {u8(x*255/(w-1)),120,u8(y*255/(h-1))}}
// What repeats: whole periods across both sides.
@(private="file") waves :: proc(x,y,w,h:int) -> [3]u8 {
    v:=128+60*math.cos(2*math.PI*3*f32(x)/f32(w))+60*math.cos(2*math.PI*2*f32(y)/f32(h))
    return {u8(v),u8(255-v),128}
}

// A model of two meshes. Body has one triangle per material, Other one with
// Shared, which Body also uses. Each material takes its image and the UVs of
// its triangle: a corner of the texture, or across it for Spanning.
@(private="file")
atlas_source :: proc(folder,file:string,images:[]string) -> string {
    corner:=[6]f32{0.1,0.1,0.4,0.1,0.1,0.4}
    across:=[6]f32{0,0,1,0,0,1}
    positions:=[9]f32{0,0,0,1,0,0,0,1,0}
    data:=make([dynamic]u8,context.temp_allocator)
    append(&data,..slice.to_bytes(positions[:]))
    append(&data,..slice.to_bytes(corner[:]))
    append(&data,..slice.to_bytes(across[:]))
    encoded,_:=base64.encode(data[:],allocator=context.temp_allocator)
    primitive :: proc(uv,material:int) -> string {return fmt.tprintf(`{{"attributes":{{"POSITION":0,"TEXCOORD_0":%d}},"material":%d}}`,uv,material)}
    image_list:=make([dynamic]string,context.temp_allocator)
    for image in images {append(&image_list,fmt.tprintf(`{{"name":"%s","uri":"%s.png"}}`,image,image))}
    text:=strings.concatenate({`{"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0,1]}],"nodes":[{"name":"Body","mesh":0},{"name":"Other","mesh":1}],
        "meshes":[{"name":"Body","primitives":[`,primitive(1,0),",",primitive(1,1),",",primitive(2,2),",",primitive(1,3),",",primitive(1,4),`]},{"name":"Other","primitives":[`,primitive(1,4),`]}],
        "materials":[{"name":"Atlas","pbrMetallicRoughness":{"baseColorTexture":{"index":0}}},{"name":"Tiled","pbrMetallicRoughness":{"baseColorTexture":{"index":1}}},
            {"name":"Spanning","pbrMetallicRoughness":{"baseColorTexture":{"index":2}}},{"name":"Flat"},{"name":"Shared","pbrMetallicRoughness":{"baseColorTexture":{"index":3}}}],
        "textures":[{"source":0},{"source":1},{"source":2},{"source":3}],"images":[`,strings.join(image_list[:],",",context.temp_allocator),`],
        "buffers":[{"byteLength":84,"uri":"data:application/octet-stream;base64,`,encoded,`"}],
        "bufferViews":[{"buffer":0,"byteLength":36},{"buffer":0,"byteOffset":36,"byteLength":24},{"buffer":0,"byteOffset":60,"byteLength":24}],
        "accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]},{"bufferView":1,"componentType":5126,"count":3,"type":"VEC2"},{"bufferView":2,"componentType":5126,"count":3,"type":"VEC2"}]}`},context.temp_allocator)
    return write_text(folder,file,text)
}

@(private="file")
atlas_images :: proc(folder:string) {
    os.make_directory_all(folder)
    _=os.write_entire_file(fmt.tprintf("%s/atlas.png",folder),png_pixels(64,64,gradient_red))
    _=os.write_entire_file(fmt.tprintf("%s/waves.png",folder),png_pixels(64,64,waves))
    _=os.write_entire_file(fmt.tprintf("%s/across.png",folder),png_pixels(64,64,gradient_blue))
    _=os.write_entire_file(fmt.tprintf("%s/shared.png",folder),png_pixels(64,64,gradient_green))
}

@(test)
a_material_is_a_part_only_when_its_texture_is_an_atlas_of_one_model :: proc(t:^testing.T) {
    root,assets:=test_project(t,"parts-rule")
    if root=="" {return}
    atlas_images(assets)
    source:=atlas_source(assets,"props.gltf",{"atlas","waves","across","shared"})
    report,error:=import_test(t,source,{world=prefab.import_world(t),root=root,textures=.Uncompressed})
    if !testing.expectf(t,error.code==.None,"%s",error.message) {return};defer importer.report_destroy(&report)
    reason :: proc(material:string) -> string {
        switch material {
        case "Atlas":    return "part of props: UVs inside 0..1"
        case "Tiled":    return "of its own: its image tiles"
        case "Spanning": return "of its own: an island"
        case "Flat":     return "of its own: it has no textures"
        case "Shared":   return "of its own: 2 meshes"
        }
        return "?"
    }
    for written in report.assets {
        if written.kind==asset.KIND_PREFAB {continue}
        part:=written.kind==asset.KIND_MESH || written.name=="Atlas" || written.name=="atlas"
        owner:=header_of(written.path).owner
        testing.expectf(t,owner==(part?report.prefab:base.Asset_Id{}),"%s: owner %v",written.path,owner)
        if written.kind==asset.KIND_MATERIAL {testing.expectf(t,strings.has_prefix(written.detail,reason(written.name)),"%s: %s",written.name,written.detail)}
    }
}

// Two models that embed the same image each get a texture and a material of
// their own, encoded once in the content cache: neither import changes a
// file of the other, and each keeps its atlas as a part.
@(test)
two_models_with_the_same_image_get_a_texture_each_and_neither_touches_the_other :: proc(t:^testing.T) {
    root,assets:=test_project(t,"parts-two-models")
    if root=="" {return}
    atlas_images(fmt.tprintf("%s/first",assets))
    atlas_images(fmt.tprintf("%s/second",assets))
    cache:=test_store(t,fmt.tprintf("%s/store",root))
    if cache==nil {return}
    first_source:=atlas_source(fmt.tprintf("%s/first",assets),"crate.gltf",{"atlas","waves","across","shared"})
    first,error:=import_test(t,first_source,{world=prefab.import_world(t),root=root,store=cache})
    if !testing.expectf(t,error.code==.None,"%s",error.message) {return};defer importer.report_destroy(&first)
    atlas,_:=written_of(&first,asset.KIND_MATERIAL,"Atlas")
    texture,_:=written_of(&first,asset.KIND_TEXTURE,"atlas")
    testing.expect(t,header_of(atlas.path).owner==first.prefab && header_of(texture.path).owner==first.prefab)
    Kept :: struct {path:string,bytes:[]u8}
    kept:=make([dynamic]Kept,context.temp_allocator)
    for written in first.assets {
        bytes,_:=os.read_entire_file(written.path,context.temp_allocator)
        append(&kept,Kept{written.path,bytes})
    }
    cached:=cached_refs(cache,textures.CACHE)

    second_source:=atlas_source(fmt.tprintf("%s/second",assets),"barrel.gltf",{"atlas","waves","across","shared"})
    second,second_error:=import_test(t,second_source,{world=prefab.import_world(t),root=root,store=cache})
    if !testing.expectf(t,second_error.code==.None,"%s",second_error.message) {return};defer importer.report_destroy(&second)
    second_atlas,wrote_material:=written_of(&second,asset.KIND_MATERIAL,"Atlas")
    second_texture,wrote_texture:=written_of(&second,asset.KIND_TEXTURE,"atlas")
    testing.expect(t,wrote_material && wrote_texture && second_atlas.id!=atlas.id && second_texture.id!=texture.id,"each model names a texture and a material of its own")
    testing.expect(t,header_of(second_atlas.path).owner==second.prefab && header_of(second_texture.path).owner==second.prefab,"and each keeps them as its parts")
    for file in kept {
        bytes,_:=os.read_entire_file(file.path,context.temp_allocator)
        testing.expectf(t,slice.equal(bytes,file.bytes),"%s is as the first import left it",file.path)
    }
    again:=cached_refs(cache,textures.CACHE)
    testing.expectf(t,len(again)==len(cached),"the images are encoded once: %d entries of the cache, then %d",len(cached),len(again))
}

// A format of models a plugin adds, which no format of the engine reads: glTF after a magic of its own.
@(private="file") PROBE_MAGIC :: "PROBE:"
@(private="file")
probe_sniff :: proc(head:[]u8) -> importer.Sniff {return .Content if strings.has_prefix(string(head),PROBE_MAGIC) else .No}
@(private="file")
probe_read :: proc(r:^importer.Reader,bytes:[]u8) -> bool {return gltf.FORMAT.read(r,bytes[len(PROBE_MAGIC):])}
@(private="file")
probe_format :: proc() -> importer.Format {
    probe:=gltf.FORMAT
    probe.name,probe.extensions,probe.sniff,probe.read="Probe",{0=".probe"},probe_sniff,probe_read
    return probe
}

// A format a plugin adds reads a source as the formats of the engine do,
// with the plugins of the project, and none reads it without them.
@(test)
a_format_of_a_plugin_imports_with_the_plugins_of_the_project :: proc(t:^testing.T) {
    root,assets:=test_project(t,"plugin-format")
    if root=="" {return}
    crate:=box_source(assets,"crate.probe","Wood","Paint")
    text,_:=os.read_entire_file(crate,context.temp_allocator)
    _=os.write_entire_file(crate,transmute([]u8)strings.concatenate({PROBE_MAGIC,string(text)},context.temp_allocator))
    s:=test_store(t,fmt.tprintf("%s/store",root))
    if s==nil {return}
    _,without:=project_import(root,crate,nil,{store=s},allocator=context.temp_allocator)
    testing.expectf(t,without.code==.Unsupported && strings.contains(without.message,"Mirai imports"),"%v %s",without.code,without.message)
    formats:=[1]importer.Format{probe_format()}
    imports:=Library_Imports{formats=formats[:],world=prefab.import_world(t)}
    report,error:=project_import(root,crate,nil,{store=s},&imports,context.temp_allocator)
    if !testing.expectf(t,error.code==.None,"%s",error.message) {return}
    mesh,has_mesh:=written_of(&report,asset.KIND_MESH,"Box")
    testing.expect(t,has_mesh && strings.has_suffix(mesh.path,"/assets/crate/Box.mesh"),"a plugin format writes the files of the project")
}

// A source a plugin imports whole: "LEVEL <file>", a level of the glTF at
// that file beside it, which it reads and writes as a model of its import,
// and with kit a document of the kind KIT of that version; version: that of
// its format.
@(private) Level_Importer :: struct {runs:int,kit:u16,version:u16,given:mem.Allocator}
@(private="file") KIT :: asset.Fourcc(u32('K')|u32('I')<<8|u32('T')<<16|u32('S')<<24)
@(private)
level_claims :: proc(path:string,head:[]u8) -> bool {return strings.has_prefix(string(head),"LEVEL ")}
@(private)
level_run :: proc(state:rawptr,source,only:string,options:importer.Import_Options,allocator:mem.Allocator) -> (report:importer.Import_Report,error:importer.Error) {
    (^Level_Importer)(state).runs+=1
    (^Level_Importer)(state).given=allocator
    bytes,_:=os.read_entire_file(source,context.temp_allocator)
    o:importer.Outputs
    if error=importer.outputs_begin(&o,source,filepath.stem(source),u64(len(bytes)),base.hash64(bytes),importer.import_version((^Level_Importer)(state).version),options,allocator);error.code!=.None {return}
    entries:=string(bytes[len("LEVEL "):])
    matched:=false
    for entry in strings.split_lines_iterator(&entries) {
        if !only_matches(only,entry) {continue}
        matched=true
        model_path:=fmt.tprintf("%s/%s",filepath.dir(source),entry)
        model:importer.Imported_Model
        model,error=importer.import_model(model_path,FORMATS[:],options)
        defer importer.model_destroy(&model)
        if error.code==.None {_,error=importer.output_model(&o,&model,context.temp_allocator)}
        if error.code!=.None {break}
    }
    if !matched {
        error=importer.error_make(.Not_Found,"no entry in %s matches --only %s",source,only)
    }
    if version:=(^Level_Importer)(state).kit;version!=0 && error.code==.None {
        id,path:=importer.output_part(&o,KIT,"hall",0,".kit")
        kit:asset.Document
        asset.document_init(&kit,KIT,id,context.temp_allocator)
        kit.kind_version=version
        types:asset.Types
        asset.types_init(&types,context.temp_allocator)
        info:=importer.output_info(&o,"hall",0)
        if asset.import_put(&kit,&types,&info)!=.None || asset.document_save(&kit,path)!=.None {error=importer.error_make(.Write,"%s could not be written",path)}
        if error.code==.None {error=importer.output_written(&o,id,"hall")}
    }
    if error.code!=.None {
        _,_=importer.outputs_end(&o,true)
        return {},error
    }
    report,error=importer.outputs_end(&o,false,allocator)
    return report,error
}

// A source a plugin claims is imported whole by it into the files of the
// project, the model it reads among them; imported again, after a file it
// reads changed, every file keeps its id. The import runs in the memory of
// its caller, which takes back all it gave with the report.
@(test)
a_whole_source_imports_into_the_files_of_the_project_and_keeps_their_ids :: proc(t:^testing.T) {
    root,assets:=test_project(t,"whole-again")
    if root=="" {return}
    props:=fmt.tprintf("%s/props",assets)
    os.make_directory_all(props)
    box_source(props,"crate.gltf","Wood","Paint")
    level:=write_text(assets,"hall.level","LEVEL props/crate.gltf")
    state:=Level_Importer{kit=2}
    s:=test_store(t,fmt.tprintf("%s/store",root))
    if s==nil {return}
    wholes:=[1]Whole_Source{{claims=level_claims,run=level_run,state=&state}}
    imports:=Library_Imports{wholes=wholes[:]}
    Ids :: struct {mesh,kit:base.Asset_Id,mesh_path:string}
    imported :: proc(t:^testing.T,root,level:string,s:^store.Store,imports:^Library_Imports,state:^Level_Importer) -> (ids:Ids,ok:bool) {
        track:mem.Tracking_Allocator
        mem.tracking_allocator_init(&track,context.allocator)
        defer mem.tracking_allocator_destroy(&track)
        {
            context.allocator=mem.tracking_allocator(&track)
            report,error:=project_import(root,level,nil,{store=s},imports)
            defer importer.report_destroy(&report)
            if !testing.expectf(t,error.code==.None,"%s",error.message) {return}
            mesh,has_mesh:=written_of(&report,asset.KIND_MESH,"Box")
            kit,has_kit:=written_of(&report,KIT,"hall")
            if !testing.expect(t,has_mesh && has_kit,"the level wrote the mesh of its model and a document") {return}
            ids={mesh.id,kit.id,strings.clone(mesh.path,context.temp_allocator)}
        }
        testing.expectf(t,state.given.data==&track && len(track.allocation_map)==0,"the import runs in the memory of the caller and gives it all back (%d allocations held)",len(track.allocation_map))
        return ids,true
    }
    first,ok:=imported(t,root,level,s,&imports,&state)
    if !ok {return}
    testing.expectf(t,strings.has_suffix(first.mesh_path,"/assets/hall/Box.mesh"),"%s",first.mesh_path)
    _=os.write_entire_file(fmt.tprintf("%s/wood.png",props),png_bytes(4,4,{20,90,200}))
    again,again_ok:=imported(t,root,level,s,&imports,&state)
    testing.expect(t,again_ok && again==first && state.runs==2,"imported again, every file keeps its id")
}

// A source a plugin imports whole, from outside the project or from its
// assets, writes its files in the folder of its own name under the one it is
// imported into (--folder, else the folder of the source under the assets).
@(test)
the_documents_of_a_whole_source_go_to_its_own_folder :: proc(t:^testing.T) {
    root,assets:=test_project(t,"whole-documents")
    if root=="" {return}
    Fixture :: struct {level:Level_Importer,loads,releases:int}
    state:=Fixture{level={kit=2}}
    context.user_ptr=&state
    leveling :: proc(root:string,s:^store.Store,allocator:mem.Allocator) -> Library_Imports {
        fixture:=(^Fixture)(context.user_ptr)
        fixture.loads+=1
        wholes:=make([]Whole_Source,1,allocator)
        level:=&fixture.level
        wholes[0]={claims=level_claims,run=level_run,state=level}
        return {wholes=wholes,state=fixture,release=proc(raw:rawptr) {(^Fixture)(raw).releases+=1}}
    }
    kept:=fmt.tprintf("%s/store",root)
    errors:=strings.builder_make(context.temp_allocator)
    Case :: struct {sources,name,folder:string,explicit_folder:bool}
    for c in ([]Case{
        {fmt.tprintf("%s/outside",root),"yard","levels",true},
        {fmt.tprintf("%s/maps",assets),"hall","maps",false},
        {fmt.tprintf("%s/maps",assets),"roof","",true},
    }) {
        os.make_directory_all(c.sources)
        box_source(c.sources,"crate.gltf","Wood","Paint")
        source:=write_text(c.sources,fmt.tprintf("%s.level",c.name),"LEVEL crate.gltf")
        args:=make([dynamic]string,context.temp_allocator)
        append(&args,source,"--store",kept,"--project",root)
        if c.explicit_folder {append(&args,"--folder",c.folder)}
        state.loads,state.releases=0,0
        code:=command(args[:],{},strings.to_writer(&errors),leveling)
        if !testing.expectf(t,code==0,"%s: %s",source,strings.to_string(errors)) {return}
        testing.expect_value(t,state.loads,1)
        testing.expect_value(t,state.releases,1)
        r:asset.Registry
        asset.registry_init(&r,assets,"",context.temp_allocator)
        testing.expect_value(t,asset.registry_scan(&r),asset.Error.None)
        prefix:=fmt.tprintf("%s/",project.path(c.folder,c.name,allocator=context.temp_allocator))
        documents:=0
        for &file in r.files {documents+=int(strings.has_prefix(file.path,prefix))}
        testing.expectf(t,documents>=2,"%s wrote its kit and materials under %s",source,prefix)
    }
}

// An image with no use given holds what its name says, from mirai import as
// from the editor: a packed mask is linear data, a photo a color. A use given
// decides over the name.
@(test)
an_image_on_its_own_holds_what_its_name_says_unless_a_use_is_given :: proc(t:^testing.T) {
    root,assets:=test_project(t,"image-use")
    if assets=="" {return}
    kept:=fmt.tprintf("%s/store",root)
    srgb :: proc(t:^testing.T,source:string,args:..string) -> bool {
        output,errors:=strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator)
        all:=make([dynamic]string,context.temp_allocator)
        append(&all,source,"--uncompressed")
        append(&all,..args)
        code:=command(all[:],strings.to_writer(&output),strings.to_writer(&errors))
        if !testing.expectf(t,code==0,"%s",strings.to_string(errors)) {return false}
        types:asset.Types;asset.types_init(&types,context.temp_allocator)
        a:asset.Asset
        if !testing.expect_value(t,asset.asset_load(&a,fmt.tprintf("%s/%s.tex",filepath.dir(source),filepath.stem(source)),context.temp_allocator),asset.Error.None) {return false}
        view,error:=asset.texture_view(&a,&types)
        return error==.None && .Srgb in view.info.flags
    }
    masks:=fmt.tprintf("%s/T_Katana_SpecularMasks.png",assets)
    diffuse:=fmt.tprintf("%s/T_Katana_Diffuse.png",assets)
    for path in ([?]string{masks,diffuse}) {_=os.write_entire_file(path,png_bytes(4,4,{10,200,30}))}
    testing.expect(t,!srgb(t,masks,"--store",kept),"a mask is linear data")
    testing.expect(t,srgb(t,diffuse,"--store",kept),"a photo is a color")
    testing.expect(t,srgb(t,masks,"--srgb","--store",kept),"a use given decides")

    Named :: struct {name:string,use:importer.Image_Use}
    for named in ([?]Named{{"data",.Data},{"Color",.Color},{"normal",.Normal},{"NORMAL_GREEN_DOWN",.Normal_Green_Down},{"vectors",.Vectors}}) {
        got,known:=image_use_from_name(named.name)
        testing.expectf(t,known && got==named.use,"%s: %v",named.name,got)
    }
    _,known:=image_use_from_name("metallic")
    testing.expect(t,!known)
}

// A skeleton too old to read gives up what a person set on it, and the import says so, keeping its id.
@(test)
importing_over_a_skeleton_of_an_older_version_says_what_it_did_not_keep :: proc(t:^testing.T) {
    root,folder:=test_project(t,"old-skeleton")
    if folder=="" {return}
    source:=copy_in(root,FIXTURES,"skeletal-analytic.glb")
    first,error:=import_test(t,source,{world=prefab.import_world(t),textures=.Uncompressed})
    if !testing.expectf(t,error.code==.None,"%s",error.message) {return}
    defer importer.report_destroy(&first)
    skeleton:importer.Written
    for written in first.assets {if written.kind==asset.KIND_SKELETON {skeleton=written}}
    if !testing.expect(t,skeleton.path!="","the source has a skeleton") {return}
    data,_:=os.read_entire_file(skeleton.path,context.temp_allocator)
    old:=asset.SKELETON_VERSION-1
    data[10],data[11]=u8(old),u8(old>>8)
    testing.expect(t,os.write_entire_file(skeleton.path,data)==nil)
    again,failed:=import_test(t,source,{world=prefab.import_world(t),textures=.Uncompressed})
    if !testing.expectf(t,failed.code==.None,"%s",failed.message) {return}
    defer importer.report_destroy(&again)
    told:=false
    for warning in again.warnings {told||=strings.contains(warning,"were not kept")}
    testing.expectf(t,told,"the import says what it dropped: %v",again.warnings)
    testing.expect_value(t,header_of(skeleton.path).id,skeleton.id)
    testing.expect_value(t,header_of(skeleton.path).kind_version,u16(asset.SKELETON_VERSION))
}

@(test)
an_image_is_a_normal_map_only_when_n_is_a_word_of_its_name :: proc(t:^testing.T) {
    Named :: struct {name:string,use:importer.Image_Use}
    for named in ([?]Named{{"wall_n.png",.Normal},{"wall_n_2.png",.Normal},{"wall_normal.png",.Normal},{"wall_nm.png",.Normal},{"wall_nor_gl.png",.Normal},{"wall_norm.png",.Normal},{"hud_nmbr2.png",.Color},{"icon_new.png",.Color},{"north_wall.png",.Color},{"n_wall.png",.Color}}) {
        testing.expectf(t,importer.image_use(named.name)==named.use,"%s: %v",named.name,importer.image_use(named.name))
    }
}

@(test)
missing_prefab_decorator_rolls_back_the_parts_written_before_it :: proc(t:^testing.T) {
    root,assets:=test_project(t,"missing-prefab-decorator")
    if root=="" {return}
    imports:=Library_Imports{world=prefab.import_world(t,false)}
    report,err:=project_import(root,FIXTURES+"animation.gltf",nil,{},&imports)
    defer importer.report_destroy(&report)
    testing.expectf(t,err.code==.Write && strings.contains(err.message,"animation plugin"),
        "the missing decorator names its plugin: %v",err)
    testing.expect_value(t,len(files_of(assets)),0)
}
