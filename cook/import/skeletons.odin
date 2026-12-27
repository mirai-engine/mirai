package importer

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "mirai:asset"
import "mirai:project"
import "mirai:std/base"

// The clips of a file with nothing to draw play on a character the project
// already has. When exactly one of its skeletons has the bones of the file,
// each at the same rest pose, and is not much larger than it (a lone root bone
// fits any rig), it is the one meant.
@(private="file")
SKELETON_SHARE :: 2 // of the bones of a skeleton, the file has at least one of this many

// Settles Import_Settings.skeleton of a model left to be found: the skeleton
// its clips go on, or zero for a model imported whole, with a warning when
// several fit. A file imported before stays as it was. registry, empty, keeps
// the assets it scans, which the import reads again.
skeleton_resolve :: proc(model:^Imported_Model,options:^Import_Options,registry:^asset.Registry) {
    if options.skeleton!=nil || len(model.animations)==0 || len(model.skeletons)==0 || len(model.meshes)>0 {return}
    for node in model.nodes {if _,light:=node.light.?;light {return}}
    r:=options.registry
    if r==nil {
        if options.root=="" {return}
        folder:=project.folder_path(options.root,.Assets,context.temp_allocator)
        if !os.is_dir(folder) || !asset.registry_init(registry,folder) || asset.registry_scan(registry)!=.None {return}
        r=registry
        options.registry=r
    }
    types:asset.Types
    asset.types_init(&types,context.temp_allocator)
    defer asset.types_destroy(&types)

    name:=model.name if model.name!="" else filepath.stem(model.source)
    if kept,before:=clips_skeleton_before(r,&types,model,options^,name);before {
        options.skeleton=kept
        return
    }
    found:base.Asset_Id
    fits:=make([dynamic]string,context.temp_allocator)
    for &file in r.files {
        if file.kind!=asset.KIND_SKELETON || file.state!=.Asset || !asset.registry_listed(&file) || !clips_fit(r,&types,model,file.id) {continue}
        append(&fits,file.path)
        found=file.id
    }
    options.skeleton=found if len(fits)==1 else base.Asset_Id{}
    if len(fits)<=1 {return}
    // The report takes the warnings of the model.
    warnings:=make([]string,len(model.warnings)+1,context.temp_allocator)
    copy(warnings,model.warnings)
    warnings[len(model.warnings)]=fmt.tprintf("the clips of %s fit several skeletons (%s), so they keep one of their own; name one with --skeleton",name,strings.join(fits[:],", ",context.temp_allocator))
    model.warnings=warnings
}

// The skeleton the clips of an earlier import of the source play on: zero when it is of the source too.
@(private="file")
clips_skeleton_before :: proc(r:^asset.Registry,types:^asset.Types,model:^Imported_Model,options:Import_Options,name:string) -> (skeleton:base.Asset_Id,found:bool) {
    source:=source_path(model.source)
    folder:=options.documents if model.folder=="" else fmt.tprintf("%s/%s",options.documents,model.folder)
    for &file in r.files {
        if file.kind!=asset.KIND_ANIMATION || file.state!=.Asset {continue}
        path:=path_key(asset.registry_file_path(r,file.path,context.temp_allocator))
        if !strings.has_prefix(path,fmt.tprintf("%s/",path_key(folder))) {continue}
        _,info,imported,error:=asset.registry_import_peek(r,file.path,types)
        if error!=.None || !imported || !text_is(info.source[:],source) || !text_is(info.name[:],name) {continue}
        skeleton=asset.registry_skeleton(r,&file)
        record,known:=asset.registry_find(r,skeleton)
        if !known {continue}
        _,of,made,peeked:=asset.registry_import_peek(r,record.path,types)
        if peeked==.None && made && text_is(of.source[:],source) {return {},true}
        if clips_fit(r,types,model,skeleton) {return skeleton,true}
    }
    return {},false
}

@(private="file")
clips_fit :: proc(r:^asset.Registry,types:^asset.Types,model:^Imported_Model,skeleton:base.Asset_Id) -> bool {
    target,read:=skeleton_bones(types,skeleton,nil,r)
    if !read {return false}
    ids:=make([]base.Asset_Id,len(model.skeletons),context.temp_allocator)
    moves:=false
    for clip in model.animations {
        if !clip_moves(clip) {continue}
        _,index:=clip_skeleton(model,clip,ids)
        if index<0 {return false}
        moves=true
        bones:=model.skeletons[index].bones
        if len(bones)*SKELETON_SHARE<len(target) {return false}
        for i in 0..<len(bones) {if !bone_frames_same(bones,target,i) {return false}}
        if error:=clip_basis_validate(clip,bones,target);error.code!=.None {return false}
    }
    return moves
}
