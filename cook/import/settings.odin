package importer

import "core:fmt"
import "core:mem"
import "core:path/filepath"
import "core:strings"
import "mirai:cook/textures"
import "mirai:std/base"

// How a source becomes assets. Unset fields use the defaults for the import.

Lods :: enum u8 {
    Auto, // simplified levels are stored after level 0 (mesh_levels)
    None, // level 0 alone
}

// What an image imported on its own holds.
Image_Use :: enum u8 {
    Auto,              // what the materials and effects of the project that show it read (texture_consumers), else what its name says (image_use)
    Data,              // linear values
    Color,             // sRGB
    Normal,            // a tangent-space normal map, +Y up the image
    Normal_Green_Down, // a normal map whose green points down the image, as DirectX writes them
    Vectors,           // a linear vector of two channels per texel, 128 of 255 zero (the flipbook_motion of a particle effect): its levels are averaged as they are
}

// Of a model: what its blended materials become.
Blend_Use :: enum u8 {
    Auto, // where the format leaves the alpha open, masked if it only cuts holes and opaque if it is solid (alpha.odin)
    Keep, // blended, as the source says
}

// Of a model: the skeleton its meshes are skinned to. Other than Source, a
// template of Mesh2Motion fitted to the meshes and weighted to them, in place
// of what the source has: Humanoid by the sections of a person (rig.humanoid),
// an animal by deforming the template onto them (rig.animal).
Rig :: enum u8 {
    Source, // the skeletons and skins the source has
    Humanoid,
    Fox,    // a quadruped with a tail: fox, dog, cat, wolf
    Horse,  // a hoofed quadruped with a long neck
    Bird,   // spread wings
    Dragon, // four legs and wings
    Kaiju,  // a biped with a tail: dinosaur, kaiju
    Shark,  // a fish
    Snake,
    Spider, // eight legs
}

// Of a model: where it stands facing once its space is the engine's, which
// has every model face -Z. The import turns it about +Y from there to -Z,
// with all the file holds.
Front :: enum u8 {
    Auto,       // a file that is a rig (all it draws is skinned) is turned from where the body of its skeleton is found facing; any other stays as read
    Negative_Z, // as read: nothing is turned, whatever a body is found facing
    Z,
    X,
    Negative_X,
}

// What an image imported on its own holds by what its name says: a normal map,
// linear data (roughness, metal, occlusion, masks, heights) or else a color.
image_use :: proc(path:string) -> Image_Use {
    name:=strings.to_lower(filepath.stem(path),context.temp_allocator)
    for part in ([?]string{"normal","nrm"}) {
        if strings.contains(name,part) {return .Normal}
    }
    if image_heights(path) {return .Data}
    // The short forms only as a word after the first: "wall_n_2" and "wall_nor_gl", not "panel_nmbr".
    words:=name
    _,_=strings.split_iterator(&words,"_")
    for word in strings.split_iterator(&words,"_") {
        switch word {
        case "n","nm","nor","norm": return .Normal
        }
    }
    for part in ([?]string{"rough","metal","orm","occlusion","_ao","mask","specular","data"}) {
        if strings.contains(name,part) {return .Data}
    }
    return .Color
}

// Whether the name of an image says it holds heights, whose steps show where
// their precision is lost.
image_heights :: proc(path:string) -> bool {
    name:=strings.to_lower(filepath.stem(path),context.temp_allocator)
    return strings.contains(name,"height") || strings.contains(name,"displace") || strings.has_suffix(name,"_disp") || strings.contains(name,"_disp_")
}

// The skeleton of the project the clips of a model go on; false for a model
// imported whole.
settings_skeleton :: proc(settings:Import_Settings) -> (skeleton:base.Asset_Id,given:bool) {
    skeleton=settings.skeleton.? or_else {}
    return skeleton,skeleton!={}
}

// The front an import option names: its name in lowercase.
front_from_name :: proc(name:string) -> (front:Front,ok:bool) {
    for f in Front {
        if strings.equal_fold(fmt.tprint(f),name) {return f,true}
    }
    return
}

// The rig an import option names: its name in lowercase.
rig_from_name :: proc(name:string) -> (rig:Rig,ok:bool) {
    for r in Rig {
        if strings.equal_fold(fmt.tprint(r),name) {return r,true}
    }
    return
}

// Of a sound: what its .sound keeps.
Sound_Coding :: enum u8 {
    Smallest, // as Lossless, but the file of an Ogg Vorbis smaller than its samples coded: most are, besides those mostly silent
    Lossless, // its 16 bit samples coded without loss at audio.MIXER_RATE
    File,     // its file as it is, at its own rate
}

Import_Settings :: struct {
    textures:Maybe(textures.Encoding), // default to blocks except for tiny standalone data images
    rdo_lambda:int,             // of textures in blocks, up to textures.RDO_LAMBDA_MAX: how much error their rate-distortion optimization trades for files that compress smaller. 0: textures.RDO_LAMBDA_DEFAULT; below 0: none
    image:Image_Use,            // of an image imported on its own
    alpha_coverage:Maybe(f32),  // of an image imported on its own: the cutoff of the masked material that shows it, whose coverage every level keeps; 0: none; nil: that of the masked materials of the project that show it
    cells:Maybe([2]int),        // of an image imported on its own: the columns and rows of an atlas, which no level mixes; {}: not one; nil: the flipbook of the effects of the project that show it
    lods:Lods,
    blend:Blend_Use,
    parts:Parts,                // of a model: which of its materials and textures are parts of its prefab (parts.odin)
    front:Front,
    scale:Maybe(f32),           // meters per source unit, replacing the format or file's unit
    rig:Rig,
    rig_crotch,rig_neck:f32,    // of a Humanoid rig, above 0: the heights in meters in the model of the crotch and the neck, in place of where the fit finds them
    // Of a model, a skeleton the project has with the same bones: its clips play
    // on it, and the import writes only its .anim, bound to it: no textures,
    // materials, skeletons, meshes or prefab. Zero: the model whole. nil: for a
    // model of clips alone, the one skeleton of the project they fit (skeleton_resolve).
    skeleton:Maybe(base.Asset_Id),
    sound:Sound_Coding,         // of a sound
}

// What an asset records in Import_Info.settings_hash is the identity of the
// settings it is built from, and nothing else: a change of the others keeps
// it. A mesh is built with its levels, front and unit override
// (mesh_settings_hash); a texture with its build options
// (textures.settings_hash); materials, skeletons and clips from none of them,
// and record 0. A rig other than the source's changes the skin of a mesh, so
// it is part of the mesh's.
mesh_settings_hash :: proc(settings:Import_Settings) -> u64 {
    built:=[6]u64{u64(settings.lods),u64(settings.front),u64(settings.rig),u64(transmute(u32)settings.rig_crotch),u64(transmute(u32)settings.rig_neck),0}
    end:=2 if settings.rig==.Source else 5
    if scale,overridden:=settings.scale.?;overridden {
        built[end]=u64(transmute(u32)scale)
        end+=1
    }
    return base.hash64(mem.slice_to_bytes(built[:end]))
}
