package importer

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "mirai:asset"
import "mirai:cook/movie"
import "mirai:cook/textures"
import "mirai:std/base"

// An image imported on its own says little of itself, but what shows it in the
// project does: the map of a material says whether it is a color, the cutoff
// of a masked one which coverage to keep, and the flipbook of an effect where
// its frames are. An import asks them for what its settings leave out.

// What a map of a material reads of its texture. Auto: its alpha alone, the
// same in a color and in data.
@(private="file",rodata)
MAP_USES:=[asset.Material_Map_Kind]Image_Use{
    .Base_Color=.Color,.Emission=.Color,.Specular_Color=.Color,.Fuzz_Color=.Color,.Diffuse_Transmission_Color=.Color,
    .Normal=.Normal,.Coat_Normal=.Normal,
    .Metallic_Roughness=.Data,.Occlusion=.Data,.Coat=.Data,.Coat_Roughness=.Data,.Anisotropy=.Data,.Subsurface_Radius=.Data,
    .Specular=.Auto,.Fuzz_Roughness=.Auto,.Diffuse_Transmission=.Auto,.Subsurface=.Auto,.Mask=.Auto,
}

// What a layer of an effect says of the textures it shows, by the names its
// table gives the fields: the other fields of the row are not read.
@(private="file")
Effect_Layer :: struct {
    material:base.Asset_Id,
    flipbook:[2]u32,
    flipbook_motion:base.Asset_Id,
}

// What the assets of the project that show a texture read of it, each with the
// file that says it.
@(private)
Texture_Consumers :: struct {
    uses:[Image_Use]string, // "": none reads it so; Auto: its alpha alone
    coverage:f32,           // the highest cutoff of the masked materials, which thins none of them; 0: none
    coverage_by:string,
    coverages:bool,         // they have several
    cells:[2]int,           // of the flipbooks; {}: none
    cells_by:string,
    grids:bool,             // they have several
}

@(private)
texture_consumers :: proc(w:^Writer,id:base.Asset_Id) -> (c:Texture_Consumers) {
    r:=w.registry
    if r==nil {return}
    for at in asset.registry_dependents(r,id) {
        file:=&r.files[at]
        if file.state!=.Asset {continue}
        if file.kind!=asset.KIND_MATERIAL {
            consumers_effect(w,&c,file,id,true)
            continue
        }
        a:asset.Asset
        if asset.registry_open(r,file.path,&a,context.temp_allocator)!=.None {continue}
        view,error:=asset.material_view(&a,&w.types)
        if error!=.None {continue}
        info:=view.info^
        shown:=false
        for shown_map,kind in asset.material_maps(&info.maps) {
            if shown_map.texture!=id {continue}
            shown=true
            if by:=&c.uses[MAP_USES[kind]];by^=="" {by^=file.path}
        }
        mask:=info.maps.mask.texture if info.maps.mask.texture!={} else info.maps.base_color.texture
        if threshold:=material_threshold(&info);mask==id && threshold>0 {
            c.coverages||=c.coverage>0 && !threshold_same(c.coverage,threshold)
            if threshold>c.coverage {c.coverage,c.coverage_by=threshold,file.path}
        }
        if !shown {continue}
        for effect in asset.registry_dependents(r,file.id) {consumers_effect(w,&c,&r.files[effect],file.id,false)}
    }
    return
}

// The layers of an effect that show asset id: a material, or a texture (motion).
@(private="file")
consumers_effect :: proc(w:^Writer,c:^Texture_Consumers,file:^asset.Registry_File,id:base.Asset_Id,motion:bool) {
    if file.state!=.Asset {return}
    if _,engine:=asset.kind_info(file.kind);engine {return}
    a:asset.Asset
    if asset.registry_open(w.registry,file.path,&a,context.temp_allocator)!=.None {return}
    if _,found:=asset.asset_table(&a,"particle");!found {return}
    layers,error:=asset.asset_rows(&a,&w.types,"particle","",Effect_Layer)
    if error!=.None {return}
    for layer in layers {
        if (layer.flipbook_motion if motion else layer.material)!=id {continue}
        if motion && c.uses[.Vectors]=="" {c.uses[.Vectors]=file.path}
        grid:=[2]int{int(max(layer.flipbook.x,1)),int(max(layer.flipbook.y,1))}
        if grid=={1,1} {continue}
        c.grids||=c.cells!={} && c.cells!=grid
        if c.cells=={} {c.cells,c.cells_by=grid,file.path}
    }
}

// How the image at path, whose bytes are data, is built as texture id: as the
// settings of the import say, and where they do not, as its consumers and its
// name do. note: what was not said by the settings, for the report. False with
// the writer failed when the settings do not fit the image.
@(private)
texture_resolve :: proc(w:^Writer,id:base.Asset_Id,path:string,data:[]u8) -> (image:Imported_Image,note:string,ok:bool) {
    settings:=&w.options.settings
    c:=texture_consumers(w,id)
    notes:=strings.builder_make(context.temp_allocator)
    use:=settings.image
    if use==.Auto {
        by:string
        several:=false
        for reader,read in c.uses {
            if reader=="" || read==.Auto {continue}
            several||=use!=.Auto
            use,by=read,reader
        }
        named:=image_use(path)
        switch {
        case several:
            writer_warn(w,"%s is read as several things by what shows it (%s): it is imported as %v, as its name says; pass its use to choose",path,consumers_text(&c),named)
            use=named
        case use==.Auto:
            use=named
            // A normal map keeps no alpha.
            if c.uses[.Auto]!="" && use==.Normal {use=.Data}
        case use!=named:
            // As DirectX writes it or not is of the file: only a person says it.
            fmt.sbprintf(&notes,", %v by %s",use,by)
        }
    }
    image={name=filepath.stem(path),srgb=use==.Color,normal_map=use==.Normal || use==.Normal_Green_Down,green_down=use==.Normal_Green_Down,vectors=use==.Vectors}
    if use==.Data && settings.textures==nil {
        image.keep_precision=image_heights(path) && textures.source_wide(data)
        w.options.textures=.Auto_Data
    }

    if coverage,given:=settings.alpha_coverage.?;given {
        image.alpha_cutoff=coverage
    } else if c.coverage>0 && !image.normal_map && !image.vectors {
        image.alpha_cutoff=c.coverage
        fmt.sbprintf(&notes,", coverage %.2f by %s",c.coverage,c.coverage_by)
        if c.coverages {writer_warn(w,"%s is the mask of materials with several cutoffs: its levels keep the coverage of the highest, %.2f of %s; pass --alpha-coverage to choose",path,c.coverage,c.coverage_by)}
    }

    if cells,given:=settings.cells.?;given {
        image.cells=cells
        if width,height,read:=image_side(data);read && cells!={} && !textures.atlas_valid(width,height,cells) {
            return image,"",writer_fail(w,.Malformed,"%s: an atlas of %dx%d cells needs an image whose cells are multiples of %d texels on a side, and it is %dx%d",path,cells.x,cells.y,textures.ATLAS_CELL_MIN,width,height)
        }
    } else if c.grids {
        writer_warn(w,"%s is the flipbook of effects with several grids: its far levels mix its frames; pass --cells to choose one",path)
    } else if c.cells!={} {
        if width,height,read:=image_side(data);read && textures.atlas_valid(width,height,c.cells) {
            image.cells=c.cells
            fmt.sbprintf(&notes,", flipbook %dx%d by %s",c.cells.x,c.cells.y,c.cells_by)
        } else if read {
            writer_warn(w,"%s is the flipbook of %dx%d frames of %s, but it is %dx%d: its far levels mix its frames, unless each is a multiple of %d texels on a side",path,c.cells.x,c.cells.y,c.cells_by,width,height,textures.ATLAS_CELL_MIN)
        }
    }
    return image,strings.to_string(notes),true
}

@(private="file")
consumers_text :: proc(c:^Texture_Consumers) -> string {
    b:=strings.builder_make(context.temp_allocator)
    for by,use in c.uses {
        if by=="" || use==.Auto {continue}
        fmt.sbprintf(&b,"%s%v by %s",", " if strings.builder_len(b)>0 else "",use,by)
    }
    return strings.to_string(b)
}

@(private="file")
image_side :: proc(data:[]u8) -> (width,height:int,ok:bool) {
    if movie.exr_is(data) {
        source,error:=textures.source_decode(data,context.temp_allocator)
        return source.width,source.height,error==.None
    }
    x,y,error:=textures.image_size(data)
    return int(x),int(y),error==.None
}
