package sources

import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:asset"
import importer "mirai:cook/import"
import "mirai:cook/textures"
import "mirai:std/base"

@(private="file")
SIDE :: 64

@(private="file")
disc :: proc(x,y:int) -> f32 {
    dx,dy:=f32(x)-31.5,f32(y)-31.5
    return clamp((20*20-dx*dx-dy*dy)/40+0.5,0,1) // an edge about a texel wide
}

// The images the materials of these tests name, in folder.
@(private="file")
images_write :: proc(folder:string) {
    put :: proc(folder,name:string,paint:proc(x,y:int) -> [4]u8) {
        _=os.write_entire_file(fmt.tprintf("%s/%s.png",folder,name),png_painted(SIDE,SIDE,paint))
    }
    put(folder,"cutout",proc(x,y:int) -> [4]u8 {return {200,100,50,u8(disc(x,y)*255)}})
    put(folder,"soft",proc(x,y:int) -> [4]u8 {return {200,100,50,u8(x*4)}})
    put(folder,"solid",proc(x,y:int) -> [4]u8 {return {200,100,50,255}})
    put(folder,"solid_white",proc(x,y:int) -> [4]u8 {return {255,255,255,255}})
    put(folder,"glassy",proc(x,y:int) -> [4]u8 {return {200,100,50,240}})
    put(folder,"holes",proc(x,y:int) -> [4]u8 {v:=u8(disc(x,y)*255);return {v,v,v,255}})
    put(folder,"ramp",proc(x,y:int) -> [4]u8 {v:=u8(x*4);return {v,v,v,255}})
    put(folder,"rough",proc(x,y:int) -> [4]u8 {return {64,64,64,255}})
    put(folder,"metal",proc(x,y:int) -> [4]u8 {return {192,192,192,255}})
    put(folder,"packed",proc(x,y:int) -> [4]u8 {return {40,80,120,160}})
    put(folder,"bent",proc(x,y:int) -> [4]u8 {return {128,160,240,255}})
}

// Texel x, y of the texture of an image of a model, as its build makes it; {} for none.
@(private="file")
texel_of :: proc(t:^testing.T,model:^importer.Imported_Model,row,x,y:int,loc:=#caller_location) -> [4]u8 {
    if !testing.expect(t,row>=0 && row<len(model.images),"the map has an image",loc=loc) {return {}}
    image:=model.images[row]
    source:=image.made
    ok:=true
    if image.make!=nil {
        source,ok=image.make(image.data,context.temp_allocator,{})
    } else if source.width==0 {
        bytes:=image.data
        if image.path!="" {bytes,_=os.read_entire_file(image.path,context.temp_allocator)}
        error:textures.Error
        source,error=textures.source_decode(bytes,context.temp_allocator)
        ok=error==.None
    }
    if !testing.expect(t,ok,"its image decodes",loc=loc) {return {}}
    raw:=textures.transfer_make(false)
    value:=textures.channels_apply(image.channels,textures.texel_read(source.texels,source.format,y*source.width+x,&raw))
    out:[4]u8
    textures.texel_write(out[:],.RGBA8,0,value,&raw)
    return out
}

// A glTF of a triangle of each material, its texture repeated so that no card is cut of it.
@(private="file")
gltf_of :: proc(materials,extensions:string,count:int,images:..string) -> string {
    values:=[15]f32{0,0,0,1,0,0,0,1,0, 0,0,5,0,0,5}
    encoded,_:=base64.encode(slice.to_bytes(values[:]),allocator=context.temp_allocator)
    b:=strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&b,`{{"asset":{{"version":"2.0"}},%s"scene":0,"scenes":[{{"nodes":[0]}}],"nodes":[{{"mesh":0}}],"materials":[%s],"textures":[`,extensions,materials)
    for _,i in images {fmt.sbprintf(&b,`%s{{"source":%d}}`,"," if i>0 else "",i)}
    fmt.sbprint(&b,`],"images":[`)
    for image,i in images {fmt.sbprintf(&b,`%s{{"uri":"%s.png"}}`,"," if i>0 else "",image)}
    fmt.sbprint(&b,`],"meshes":[{"primitives":[`)
    for i in 0..<count {fmt.sbprintf(&b,`%s{{"attributes":{{"POSITION":0,"TEXCOORD_0":1}},"material":%d}}`,"," if i>0 else "",i)}
    fmt.sbprintf(&b,`]}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]}},{{"bufferView":1,"componentType":5126,"count":3,"type":"VEC2"}}],"bufferViews":[{{"buffer":0,"byteLength":36}},{{"buffer":0,"byteOffset":36,"byteLength":24}}],"buffers":[{{"byteLength":60,"uri":"data:application/octet-stream;base64,%s"}}]}}`,encoded)
    return strings.to_string(b)
}

// A material its source blends is masked when its alpha only cuts holes, and
// opaque when it is solid everywhere, if nothing else of it is translucent and
// the import is not told to keep it.
@(test)
a_blended_cutout_is_masked_unless_it_is_kept :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"maps-blend")
    if folder=="" {return}
    images_write(folder)
    Case :: struct {image:string,opacity:f32,more:string,blend:importer.Blend_Use,mode:asset.Alpha_Mode}
    for c,i in ([]Case{
        {"cutout",1,"",.Auto,.Mask},
        {"cutout",1,"",.Keep,.Blend},
        {"cutout",0.5,"",.Auto,.Blend},
        {"cutout",1,`,"extensions":{"KHR_materials_transmission":{"transmissionFactor":0.5}}`,.Auto,.Blend},
        {"soft",1,"",.Auto,.Blend},
        {"solid",1,"",.Auto,.Opaque},
        {"solid",1,"",.Keep,.Blend},
        {"solid",0.5,"",.Auto,.Blend},
        {"glassy",1,"",.Auto,.Blend},
    }) {
        material:=fmt.tprintf(`{{"name":"M","alphaMode":"BLEND","pbrMetallicRoughness":{{"baseColorFactor":[1,1,1,%v],"baseColorTexture":{{"index":0}}}}%s}}`,c.opacity,c.more)
        model,ok:=import_ok(t,write_text(folder,fmt.tprintf("case%d.gltf",i),gltf_of(material,"",1,c.image)),{blend=c.blend})
        if !ok {continue}
        defer importer.model_destroy(&model)
        info:=model.materials[0].info
        testing.expectf(t,info.alpha_mode==c.mode && (c.mode!=.Mask || info.alpha_cutoff==0.5),"case %d: %v",i,info.alpha_mode)
        told:=false
        for warning in model.warnings {told||=contains(warning,"--blend keep")}
        testing.expectf(t,told==(c.mode==.Mask),"case %d says what it changed: %v",i,model.warnings)
        testing.expect_value(t,model.images[0].alpha_cutoff,f32(0.5) if c.mode==.Mask else 0)
    }
}

// Each cutoff the alpha of an image is held against, the opacity of the
// material taken out of it, is an image that keeps the coverage of that one.
@(test)
a_mask_shown_at_several_cutoffs_is_a_texture_for_each :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"maps-coverage")
    if folder=="" {return}
    images_write(folder)
    Case :: struct {cutoff,opacity,kept:f32,image:int}
    cases:=[]Case{{0.5,1,0.5,0},{0.25,1,0.25,1},{0.25,0.5,0.5,0},{0.125,0.5,0.25,1},{0.9,0.5,0.5,0}} // the last keeps nothing at any level
    b:=strings.builder_make(context.temp_allocator)
    for c,i in cases {fmt.sbprintf(&b,`%s{{"name":"M%d","alphaMode":"MASK","alphaCutoff":%v,"pbrMetallicRoughness":{{"baseColorFactor":[1,1,1,%v],"baseColorTexture":{{"index":0}}}}}}`,"," if i>0 else "",i,c.cutoff,c.opacity)}
    model,ok:=import_ok(t,write_text(folder,"masks.gltf",gltf_of(strings.to_string(b),"",len(cases),"cutout")))
    if !ok {return}
    defer importer.model_destroy(&model)
    if !testing.expect_value(t,len(model.images),2) {return}
    for c,i in cases {
        row:=model.materials[i].images[.Base_Color]
        testing.expectf(t,row==c.image && abs(model.images[row].alpha_cutoff-c.kept)<1e-5,"material %d: image %d at %v",i,row,model.images[row].alpha_cutoff)
    }
}

@(test)
the_maps_of_an_mtl_go_where_the_engine_reads_them :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"maps-obj")
    if folder=="" {return}
    images_write(folder)
    Map :: struct {kind:asset.Material_Map_Kind,texel:[4]u8}
    Case :: struct {mtl:string,mode:asset.Alpha_Mode,maps:[]Map,roughness,metallic:f32}
    ROUGH :: f32(0.5)
    for c,i in ([]Case{
        // At the center of the image, texel 32, 32.
        {"map_Kd solid.png\nmap_d holes.png\n",.Mask,{{.Base_Color,{200,100,50,255}},{.Mask,{255,255,255,255}}},ROUGH,0},
        {"map_Kd solid.png\nmap_d ramp.png\n",.Blend,{{.Base_Color,{200,100,50,128}}},ROUGH,0},
        // An opacity that is solid everywhere is no map.
        {"map_Kd soft.png\nmap_d -imfchan r solid_white.png\n",.Opaque,{{.Base_Color,{200,100,50,128}}},ROUGH,0},
        {"map_Kd soft.png\nmap_d soft.png\n",.Blend,{{.Base_Color,{200,100,50,128}}},ROUGH,0},
        {"map_Kd solid.png\nmap_d -imfchan g packed.png\n",.Blend,{{.Base_Color,{200,100,50,80}}},ROUGH,0},
        {"map_d ramp.png\n",.Blend,{{.Base_Color,{255,255,255,128}}},ROUGH,0},
        {"map_Pr rough.png\nmap_Pm metal.png\n",.Opaque,{{.Metallic_Roughness,{255,64,192,255}}},1,1},
        {"Pm 0.5\nmap_Pr rough.png\n",.Opaque,{{.Metallic_Roughness,{255,64,255,255}}},1,0.5},
        {"map_Pr packed.png\nmap_Pm packed.png\n",.Opaque,{{.Metallic_Roughness,{40,80,120,160}}},1,1},
        {"map_Pr -imfchan r packed.png\nmap_Pm -imfchan m packed.png\n",.Opaque,{{.Metallic_Roughness,{255,40,160,255}}},1,1},
        // Heights that rise 4/255 a texel, 1 deep: the normal leans back to -X.
        {"map_Bump ramp.png\n",.Opaque,{{.Normal,{126,128,255,255}}},ROUGH,0},
        {"map_Bump bent.png\n",.Opaque,{{.Normal,{128,160,240,255}}},ROUGH,0},
        {"norm rough.png\n",.Opaque,{{.Normal,{64,64,64,255}}},ROUGH,0},
    }) {
        write_text(folder,"m.mtl",fmt.tprintf("newmtl m\nPr %v\n%s",ROUGH,c.mtl))
        path:=write_text(folder,"m.obj","mtllib m.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nvt 0 0\nvt 5 0\nvt 0 5\nusemtl m\nf 1/1 2/2 3/3\n")
        model,ok:=import_ok(t,path)
        if !ok {continue}
        defer importer.model_destroy(&model)
        material:=&model.materials[0]
        testing.expectf(t,material.info.alpha_mode==c.mode,"case %d: %v",i,material.info.alpha_mode)
        testing.expectf(t,abs(material.info.roughness-c.roughness)<1e-5 && abs(material.info.metallic-c.metallic)<1e-5,"case %d: roughness %v, metallic %v",i,material.info.roughness,material.info.metallic)
        for wanted in c.maps {
            got:=texel_of(t,&model,material.images[wanted.kind],32,32)
            testing.expectf(t,got==wanted.texel,"case %d: %v is %v, not %v",i,wanted.kind,got,wanted.texel)
        }
        shown:=0
        for image in material.images {shown+=int(image>=0)}
        testing.expectf(t,shown==len(c.maps) && len(model.images)==len(c.maps),"case %d: %d maps of %d images",i,shown,len(model.images))
    }
}

@(test)
the_channels_a_usd_material_connects_go_where_the_engine_reads_them :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"maps-usd")
    if folder=="" {return}
    images_write(folder)
    b:=strings.builder_make(context.temp_allocator)
    fmt.sbprint(&b,"#usda 1.0\n(\n metersPerUnit = 1\n upAxis = \"Y\"\n)\ndef Material \"M\"\n{\n token outputs:surface.connect = </M/S.outputs:surface>\n def Shader \"S\"\n {\n  uniform token info:id = \"UsdPreviewSurface\"\n")
    fmt.sbprint(&b,"  color3f inputs:diffuseColor.connect = </M/Solid.outputs:rgb>\n  color3f inputs:emissiveColor.connect = </M/Packed.outputs:b>\n  float inputs:occlusion.connect = </M/Packed.outputs:g>\n  float inputs:roughness.connect = </M/Packed.outputs:a>\n  float inputs:metallic.connect = </M/Metal.outputs:r>\n  float inputs:opacity.connect = </M/Holes.outputs:r>\n  float inputs:clearcoat.connect = </M/Packed.outputs:b>\n  token outputs:surface\n }\n")
    for shader in ([][2]string{{"Solid","solid"},{"Packed","packed"},{"Metal","metal"},{"Holes","holes"}}) {
        fmt.sbprintf(&b," def Shader \"%s\"\n {{\n  uniform token info:id = \"UsdUVTexture\"\n  asset inputs:file = @%s.png@\n }}\n",shader[0],shader[1])
    }
    fmt.sbprint(&b,"}\ndef Mesh \"T\"\n{\n rel material:binding = </M>\n point3f[] points = [(0,0,0),(1,0,0),(0,1,0)]\n int[] faceVertexCounts = [3]\n int[] faceVertexIndices = [0,1,2]\n uniform token subdivisionScheme = \"none\"\n texCoord2f[] primvars:st = [(0,0),(5,0),(0,5)] (\n  interpolation = \"vertex\"\n )\n}\n")
    formats:=text_formats()
    model,ok:=import_ok(t,write_text(folder,"m.usda",strings.to_string(b)),formats=formats[:])
    if !ok {return}
    defer importer.model_destroy(&model)
    material:=&model.materials[0]
    testing.expect(t,material.info.alpha_mode==.Mask && material.info.roughness==1 && material.info.metallic==1 && material.info.coat.weight==1)
    for wanted in ([]struct{kind:asset.Material_Map_Kind,texel:[4]u8}{
        {.Base_Color,{200,100,50,255}},{.Emission,{120,120,120,160}},{.Occlusion,{80,255,255,255}},
        {.Metallic_Roughness,{255,160,192,255}},{.Mask,{255,255,255,255}},{.Coat,{120,255,255,255}},
    }) {
        got:=texel_of(t,&model,material.images[wanted.kind],32,32)
        testing.expectf(t,got==wanted.texel,"%v is %v, not %v",wanted.kind,got,wanted.texel)
    }
    testing.expect_value(t,texel_of(t,&model,material.images[.Mask],0,0),[4]u8{255,255,255,0})
}

@(test)
the_maps_of_an_fbx_keep_their_place_and_what_they_mean :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"maps-fbx")
    if folder=="" {return}
    images_write(folder)
    fixture,error:=os.read_entire_file(FIXTURES+"hierarchy-ascii.fbx",context.temp_allocator)
    if !testing.expect_value(t,error,nil) {return}
    PHYSICAL :: "P: \"3dsMax|ClassIDa\", \"int\", \"Integer\", \"\",1030429932\n P: \"3dsMax|ClassIDb\", \"int\", \"Integer\", \"\",-559038463\n P: \"3dsMax|Parameters|roughness\", \"Float\", \"\", \"A\",0.75\n P: \"3dsMax|Parameters|roughness_inv\", \"Bool\", \"\", \"A\",1\n"
    Map :: struct {kind:asset.Material_Map_Kind,texel:[4]u8}
    Case :: struct {properties,property,image:string,mode:asset.Alpha_Mode,roughness:f32,scale:[2]f32,maps:[]Map}
    for c,i in ([]Case{
        // A gray image of the transparency of a Lambert: black where it is solid. Its scale stays with it.
        {"","TransparentColor","holes",.Mask,-1,{2,3},{{.Base_Color,{200,100,50,255}},{.Mask,{255,255,255,0}}}},
        // The alpha of an image is its opacity.
        {"","TransparentColor","cutout",.Mask,-1,{2,3},{{.Base_Color,{200,100,50,255}},{.Mask,{255,255,255,255}}}},
        {"","TransparentColor","ramp",.Blend,-1,{1,1},{{.Base_Color,{200,100,50,127}}}},
        // Blending reads one alpha, placed as the base color is.
        {"","TransparentColor","ramp",.Opaque,-1,{2,3},{{.Base_Color,{200,100,50,255}}}},
        {"","Bump","ramp",.Opaque,-1,{1,1},{{.Base_Color,{200,100,50,255}},{.Normal,{126,128,255,255}}}},
        {PHYSICAL,"","",.Opaque,0.25,{1,1},{{.Base_Color,{200,100,50,255}}}},
        {PHYSICAL,"3dsMax|Parameters|roughness_map","rough",.Opaque,1,{1,1},{{.Base_Color,{200,100,50,255}},{.Metallic_Roughness,{255,191,255,255}}}},
    }) {
        text:=string(fixture)
        text,_=strings.replace_all(text,"red.png","solid.png",context.temp_allocator)
        if c.properties!="" {
            text,_=strings.replace(text,"ShadingModel: \"lambert\"\n\t\tProperties70:  {\n",fmt.tprintf("ShadingModel: \"unknown\"\n\t\tProperties70:  {{\n %s",c.properties),1,context.temp_allocator)
            text,_=strings.replace(text,"\"DiffuseColor\"\n}","\"3dsMax|Parameters|base_color_map\"\n}",1,context.temp_allocator)
        }
        if c.property!="" {
            texture:=fmt.tprintf("\tTexture: 401, \"Texture::other\", \"\" {{\n\t\tType: \"TextureVideoClip\"\n\t\tVersion: 202\n\t\tTextureName: \"Texture::other\"\n\t\tFileName: \"%s.png\"\n\t\tRelativeFilename: \"%s.png\"\n\t\tProperties70:  {{\n\t\t\tP: \"Scaling\", \"Vector\", \"\", \"A\",%v,%v,1\n\t\t}}\n\t}}\n}}\nConnections:  {{\n\tC: \"OP\", 401, 300, \"%s\"\n",c.image,c.image,1/c.scale.x,1/c.scale.y,c.property)
            text,_=strings.replace(text,"}\nConnections:  {\n",texture,1,context.temp_allocator)
        }
        model,ok:=import_ok(t,write_text(folder,fmt.tprintf("case%d.fbx",i),text))
        if !ok {continue}
        defer importer.model_destroy(&model)
        material:^importer.Imported_Material
        for &m in model.materials {if m.name=="Red" {material=&m}}
        if !testing.expect(t,material!=nil) {continue}
        testing.expectf(t,material.info.alpha_mode==c.mode,"case %d: %v %v",i,material.info.alpha_mode,model.warnings)
        if c.roughness>=0 {testing.expectf(t,abs(material.info.roughness-c.roughness)<1e-5,"case %d: roughness %v",i,material.info.roughness)}
        for wanted in c.maps {
            got:=texel_of(t,&model,material.images[wanted.kind],32,32)
            testing.expectf(t,got==wanted.texel,"case %d: %v is %v, not %v",i,wanted.kind,got,wanted.texel)
        }
        if material.images[.Mask]>=0 {testing.expectf(t,abs(material.info.maps.mask.scale.x-c.scale.x)<1e-4 && abs(material.info.maps.mask.scale.y-c.scale.y)<1e-4 && material.info.maps.base_color.scale=={1,1},"case %d: the mask is placed by its own transform: %v",i,material.info.maps.mask)}
        shown:=0
        for image in material.images {shown+=int(image>=0)}
        testing.expectf(t,shown==len(c.maps),"case %d: %d maps",i,shown)
    }
}
