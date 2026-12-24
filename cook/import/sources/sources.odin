package sources

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "mirai:cook/cache"
import "mirai:core"
import importer "mirai:cook/import"
import "mirai:cook/import/fbx"
import "mirai:cook/import/gltf"
import "mirai:cook/import/obj"
import "mirai:cook/import/usd"
import "mirai:cook/movie"
import "mirai:cook/prefab"
import "mirai:project"
import "mirai:std/serial"
import "mirai:store"

// The source files a project imports and the one way they are imported, the
// same from the editor, from mirai import and from the tools that generate
// content, always into native assets of the project (project_import): a model in one of the formats given (FORMATS, and those
// the plugins of the project add) becomes its meshes, materials, textures, skeletons and
// clips with a prefab of its hierarchy; an image becomes a texture; a sound
// file, a sound; a font, a font; a manifest
// of prompts, a pack of prompts and its atlases. A format of the engine is a
// package of its own with its Format; it is added here and nowhere else.

@(rodata)
FORMATS:=[?]importer.Format{gltf.FORMAT,usd.FORMAT,fbx.FORMAT,obj.FORMAT}

IMAGE_EXTENSIONS :: [?]string{".png",".jpg",".jpeg",".tga",".bmp",".gif",".psd",".hdr",".exr"}
SOUND_EXTENSIONS :: [?]string{".wav",".ogg"}
FONT_EXTENSIONS :: [?]string{".ttf",".otf",".ttc"}

Source_Kind :: enum u8 {None,Model,Image,Sound,Font,Prompts}

// What an image imported on its own holds by what its name says, for a source
// with no use in its settings: a normal map, linear data (roughness, metal,
// occlusion, masks, heights) or else a color.
image_use :: proc(path:string) -> importer.Image_Use {
    name:=strings.to_lower(filepath.stem(path),context.temp_allocator)
    for part in ([?]string{"normal","nrm"}) {
        if strings.contains(name,part) {return .Normal}
    }
    // The short forms only as a word after the first: "wall_n_2" and "wall_nor_gl", not "panel_nmbr".
    words:=name
    _,_=strings.split_iterator(&words,"_")
    for word in strings.split_iterator(&words,"_") {
        switch word {
        case "n","nm","nor","norm": return .Normal
        }
    }
    for part in ([?]string{"rough","metal","orm","occlusion","_ao","height","displace","mask","specular","data"}) {
        if strings.contains(name,part) {return .Data}
    }
    return .Color
}

// The use of an image by its name in asset.import and the settings: color,
// data, normal, normal_green_down or vectors, in any case.
image_use_from_name :: proc(name:string) -> (use:importer.Image_Use,ok:bool) {
    switch strings.to_lower(name,context.temp_allocator) {
    case "color","srgb": return .Color,true
    case "data","linear": return .Data,true
    case "normal": return .Normal,true
    case "normal_green_down": return .Normal_Green_Down,true
    case "vectors": return .Vectors,true
    }
    return .Color,false
}

// What a file is, by its first bytes: a model of one of formats (nil:
// FORMATS), an image textures.source_decode takes, a WAV or Ogg sound or a font (a collection
// too, which the import refuses saying why). A format whose bytes say
// nothing (OBJ, TGA, a manifest of prompts) is known by its extension.
// None for anything else and for a file that cannot be read.
source_kind :: proc(path:string,formats:[]importer.Format=nil) -> Source_Kind {
    formats:=formats if formats!=nil else FORMATS[:]
    if importer.unsafe_path(path) {return .None}
    // A folder is a pack of prompts when the names of its images say inputs.
    if os.is_dir(path) {
        entries,_:=importer.prompts_folder(path,context.temp_allocator)
        return .Prompts if len(entries)>0 else .None
    }
    buffer:[importer.SNIFF_BYTES]u8
    head,_,error:=serial.file_read_head(path,buffer[:])
    if error!=.None {return .None}
    extension:=strings.to_lower(filepath.ext(path),context.temp_allocator)
    if _,found:=importer.format_find(formats,head,extension);found {return .Model}
    text:=string(head)
    switch {
    case strings.has_suffix(strings.to_lower(path,context.temp_allocator),importer.PROMPTS_MANIFEST):
        return .Prompts
    case strings.has_prefix(text,"\x89PNG"),strings.has_prefix(text,"\xff\xd8\xff"),strings.has_prefix(text,"BM"),strings.has_prefix(text,"GIF8"),strings.has_prefix(text,"8BPS"),
         strings.has_prefix(text,"#?RADIANCE"),strings.has_prefix(text,"#?RGBE"),strings.has_prefix(text,movie.EXR_MAGIC):
        return .Image
    case strings.has_prefix(text,"RIFF") && len(text)>=12 && text[8:12]=="WAVE",strings.has_prefix(text,"OggS"):
        return .Sound
    case strings.has_prefix(text,"\x00\x01\x00\x00"),strings.has_prefix(text,"true"),strings.has_prefix(text,"OTTO"),strings.has_prefix(text,"ttcf"):
        return .Font
    case extension==".tga":
        return .Image
    }
    return .None
}

// A source a plugin imports whole (editor.Source_Importer), prepared for the
// assets of a root: claims says whether it is one, by its path and up to
// importer.SNIFF_BYTES of its head, and run imports it as import_source does,
// with the state its plugin prepared.
Whole_Source :: struct {
    claims:proc(path:string,head:[]u8) -> bool,
    run:Whole_Run,
    state:rawptr,
}

// only is a validated source-relative path or empty for the entire source.
// Match entries before reading their payload. Report .Not_Found for an empty selection.
Whole_Run :: proc(state:rawptr,source,only:string,options:importer.Import_Options,
                  allocator:mem.Allocator) -> (report:importer.Import_Report,error:importer.Error)

only_valid :: proc(path:string) -> bool {
    for byte in transmute([]u8)path {
        if byte<32 || byte=='\\' || byte==':' {return false}
    }
    rest:=path
    for {
        slash:=strings.index_byte(rest,'/')
        segment:=rest[:slash] if slash>=0 else rest
        if segment=="" || segment=="." || segment==".." {return false}
        if slash<0 {return true}
        rest=rest[slash+1:]
    }
}

// A selector matches an entry exactly or at a slash boundary, case-sensitively.
only_matches :: proc(only,path:string) -> bool {
    return only=="" || path==only ||
        len(path)>len(only) && path[len(only)]=='/' && strings.has_prefix(path,only)
}

// What the plugins of the project at root give its imports: the formats of
// models and the importers of whole sources they add, with what they read
// prepared for its assets, and the types of its game, which the prefab of a
// model is written in; release(state) lets them go. problem: why there are
// none. Only a program that links the editor reads it (editor.import_library).
Library :: #type proc(root:string,s:^store.Store,allocator:mem.Allocator) -> Library_Imports
Library_Imports :: struct {
    formats:[]importer.Format,
    wholes:[]Whole_Source,
    world:^core.World_Info,
    release:proc(state:rawptr),
    state:rawptr,
    problem:string,
}

// Imports the source at path, a file or a folder anywhere on disk, into the
// assets of the project at root, as native files under folder of them (nil:
// the folder of path when it is under them, else their top), with what the
// plugins of the project give (imports; nil: the formats of the engine
// alone). options give the settings and the caches; root, documents and
// world are set here. Importing the source again writes over the files it
// wrote, with their ids (identity.odin). In allocator.
project_import :: proc(root,path:string,folder:Maybe(string),options:importer.Import_Options,imports:^Library_Imports=nil,allocator:=context.allocator,only:="") -> (report:importer.Import_Report,error:importer.Error) {
    caller:=context.temp_allocator
    top:=project.path_absolute(root,caller)
    assets:=project.folder_path(top,.Assets,caller)
    origin:=importer.path_key(path)
    parent,explicit:=folder.?
    if !explicit {
        prefix:=fmt.tprintf("%s/",assets)
        if len(origin)>len(prefix) && strings.equal_fold(origin[:len(prefix)],prefix) {
            parent=origin[len(prefix):max(strings.last_index_byte(origin,'/'),len(prefix))]
        }
    }
    if strings.has_prefix(parent,"/") || strings.contains(parent,"\\") || strings.contains(parent,":") || slice.contains(strings.split(parent,"/",caller),"..") {
        return {},importer.error_make(.Write,"%s is no folder of the assets of %s: a folder is relative to them, with forward slashes, and never leaves them",parent,top,allocator=caller)
    }
    o:=options
    o.root=top
    o.documents=assets if parent=="" else fmt.tprintf("%s/%s",assets,parent)
    formats:=FORMATS[:]
    wholes:[]Whole_Source
    problem:string
    if imports!=nil {
        o.world,wholes,problem=imports.world,imports.wholes,imports.problem
        if len(imports.formats)>0 {
            all:=make([dynamic]importer.Format,0,len(FORMATS)+len(imports.formats),caller)
            append(&all,..FORMATS[:])
            append(&all,..imports.formats)
            formats=all[:]
        }
    }
    if problem!="" && os.exists(origin) {
        if _,claimed:=whole_find(wholes,origin);!claimed && source_kind(origin,formats)==.None {
            return {},importer.error_make(.Unsupported,"%s is not a source Mirai imports: a model (%s), an image, a sound (WAV, Ogg Vorbis), a font (TrueType, OpenType) or a manifest of prompts (%s); a format a plugin adds imports with the plugin in the project (%s)",origin,importer.format_names(formats),importer.PROMPTS_MANIFEST,problem,allocator=caller)
        }
    }
    return import_source(origin,o,formats,wholes,allocator,only)
}

// The first of wholes that claims the file at path.
whole_find :: proc(wholes:[]Whole_Source,path:string) -> (whole:Whole_Source,claimed:bool) {
    if len(wholes)==0 || importer.unsafe_path(path) || os.is_dir(path) {return}
    buffer:[importer.SNIFF_BYTES]u8
    head,_,error:=serial.file_read_head(path,buffer[:])
    if error!=.None {return}
    for candidate in wholes {
        if candidate.claims!=nil && candidate.run!=nil && candidate.claims(path,head) {return candidate,true}
    }
    return
}

// Imports a source file into options.documents, a folder of the assets of a
// project or a plugin (options.root; "": importer.source_root): one of
// wholes claims is imported whole by it, before the formats; a model writes
// its assets and, when it has nodes, the prefab of its hierarchy, which the
// report lists last; an image or a sound writes one asset.
import_source :: proc(path:string,options:importer.Import_Options={},formats:[]importer.Format=nil,wholes:[]Whole_Source=nil,allocator:=context.allocator,only:="") -> (report:importer.Import_Report,error:importer.Error) {
    formats:=formats if formats!=nil else FORMATS[:]
    options:=options
    if only!="" && !only_valid(only) {
        return {},importer.error_make(.Malformed,"--only needs a relative path inside the source, with forward slashes and no . or .. components")
    }
    if options.root=="" {options.root,_=importer.source_root(path,context.temp_allocator)}
    // The meshes and textures of the source are kept together, unless the caller gathers those of more.
    batch:cache.Batch
    if options.store!=nil && options.cache_batch==nil {
        cache.batch_begin(&batch,{store=options.store,source=options.cache_source},runtime.heap_allocator())
        options.cache_batch=&batch
    }
    defer if options.cache_batch==&batch {_=cache.batch_end(&batch)}
    if whole,claimed:=whole_find(wholes,path);claimed {
        caller:=context.temp_allocator
        scratch:mem.Dynamic_Arena
        mem.dynamic_arena_init(&scratch)
        defer mem.dynamic_arena_destroy(&scratch)
        context.temp_allocator=mem.dynamic_arena_allocator(&scratch)
        report,error=whole.run(whole.state,path,only,options,allocator)
        if error.code!=.None {error.message=strings.clone(error.message,caller)}
        return
    }
    if only!="" {
        return {},importer.error_make(.Unsupported,"%s: --only requires a source claimed by an import provider",path)
    }
    kind:=source_kind(path,formats)
    switch kind {
    case .None:
        if importer.unsafe_path(path) || !os.exists(path) {return {},importer.error_make(.Not_Found,"%s does not exist",path)}
        return {},importer.error_make(.Unsupported,"%s is not a file Mirai imports: a model (%s), an image, a sound (WAV, Ogg Vorbis), a font (TrueType, OpenType) or a manifest of prompts (%s); a format a plugin adds imports with the plugin in the project",path,importer.format_names(formats),importer.PROMPTS_MANIFEST)
    case .Model:
        return prefab.model_import(path,formats,options,allocator)
    case .Image:
        return importer.import_texture(path,options,allocator)
    case .Sound:
        return importer.import_sound(path,options,allocator)
    case .Font:
        return importer.import_font(path,options,allocator)
    case .Prompts:
        return importer.import_prompts(path,options,allocator)
    }
    return
}
