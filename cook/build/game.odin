package build

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "mirai:asset"
import "mirai:cook/cache"
import "mirai:cook/shaders"
import "mirai:cook/textures"
import "mirai:online"
import "mirai:project"
import "mirai:std/serial"
import "mirai:render/abi"
import "mirai:std/base"

// What a shipped game carries next to its executable besides its cooked
// assets (cook.odin), which hold those of its active plugins, and its
// settings (Job.settings): the manifest, the icon, the bindings, the shader generation
// and the dynamic libraries the runtime loads. A dedicated server, which
// nobody sees, carries neither the icon nor the shaders. Sources of art and
// of code stay behind.
@(private)
game_copies :: proc(p:^project.Project,folder,compiler:string,a:runtime.Allocator,server:=false,cross:=Cross_Game{}) -> []Copy {
    copies:=make([dynamic]Copy,a)
    names:=project.FOLDER_NAMES
    parts:=project.PART_NAMES
    append(&copies,Copy{
        from=project.path(p.root,project.PROJECT_FILE,allocator=a),
        to=project.path(folder,project.PROJECT_FILE,allocator=a),
    })
    if icon:=base.text_get(p.manifest.icon[:]);icon!="" && !server {
        if from:=project.path(p.root,icon,allocator=a);os.is_file(from) {
            append(&copies,Copy{from=from,to=project.path(folder,icon,allocator=a)})
        }
    }
    // What the lists of the renderer asked for in each scene the runs of the
    // project opened: the game starts its lists there and goes on filling it.
    if capacities:=project.cache_path(p.root,project.CAPACITY_CACHE,allocator=a);!server && os.is_file(capacities) {
        append(&copies,Copy{
            from=capacities,to=project.cache_path(folder,project.CAPACITY_CACHE,allocator=a),
        })
    }
    // The pipelines the runs of the project bound: the game makes them first,
    // behind its loading screen, wherever its player starts cold.
    if keys:=project.cache_path(p.root,project.PIPELINE_KEYS_CACHE,allocator=a);!server && os.is_file(keys) {
        append(&copies,Copy{
            from=keys,to=project.cache_path(folder,project.PIPELINE_KEYS_CACHE,allocator=a),
        })
    }
    if cross.folder!="" {
        shipped:=cross_files(cross.target)
        for name in shipped {
            append(&copies,Copy{from=project.path(cross.folder,name,allocator=a),
                               to=project.path(folder,name,allocator=a)})
        }
    } else if sdl:=sdl_copy(p.engine_root,folder,compiler,a);sdl.from!="" {append(&copies,sdl)}
    return copies[:]
}

// The launcher and the shipped game pick the same artwork. Never ship the source
// image or the editor's preview cache.
@(private)
game_cover :: proc(root:string,m:^project.Manifest) -> []u8 {
    file:textures.Thumbnail_File
    defer textures.thumbnail_file_destroy(&file)
    image,png:[dynamic]u8
    defer delete(image)
    png=make([dynamic]u8,context.temp_allocator)
    if !textures.project_thumbnail(root,m,online.COVER_SIDE,&file,&image) ||
       !textures.thumbnail_png(image[:],online.COVER_SIDE,&png) {return nil}
    if len(png)>online.COVER_LIMIT {
        // Very noisy transparency can exceed the catalog budget. Opaque alpha
        // keeps the color detail and compresses below the limit.
        for i:=3;i<len(image);i+=4 {image[i]=255}
        if !textures.thumbnail_png(image[:],online.COVER_SIDE,&png) || len(png)>online.COVER_LIMIT {
            return nil
        }
    }
    return png[:]
}

@(private)
game_catalog_write :: proc(folder,path:string,data:[]u8) -> bool {
    file:=project.path(folder,path,allocator=context.temp_allocator)
    if len(data)==0 {return !os.exists(file) || os.remove(file)==nil}
    if os.make_directory_all(os.dir(file))!=nil {return false}
    _,err:=serial.file_write_changed(file,data)
    return err==.None
}

// Puts next to the executable of a game what it ships: its files, its
// settings, and the assets of the project, cooked.
@(private)
job_ship :: proc(job:^Job) -> Failure {
    folder:=job.published[:strings.last_index_byte(job.published,'/')]
    features:string
    // The shaders and the cook share one source: the team's cache is opened and told of once.
    shared:=job.cache_source
    close:cache.Team_Cache_Close
    if shared.fetch==nil && job.team_cache!=nil && (!job.server || job.cook.assets!="") {
        if s:=job_store(job);s.state!=nil {shared,close=job.team_cache(s,job.root)}
    }
    checks :: proc(source:cache.Source) -> (checked,differ:int) {
        if source.verify==nil {return}
        return sync.atomic_load(&source.verify.checked),sync.atomic_load(&source.verify.mismatched)
    }
    checked,differ:=checks(shared)
    defer {
        cook:=&job.result.cook
        cook.team_checked,cook.team_differ=checks(shared)
        cook.team_checked-=checked
        cook.team_differ-=differ
        if close!=nil {
            cook.team_cache=true
            cook.team_taken,cook.team_given=close(shared)
        }
    }
    if !job.server {
        p,error:=project.open(job.root,job.engine_root,context.temp_allocator)
        if error.code!=.None {return .Shaders}
        defer project.close(&p)
        if !game_catalog_write(folder,online.RELEASE_COVER,game_cover(job.root,&p.manifest)) ||
           !game_catalog_write(folder,online.RELEASE_ABOUT,transmute([]u8)base.text_get(p.manifest.description[:])) {return .Copy_Failed}
        backend:=shaders.HOST_BACKEND
        if job.cross.folder!="" {backend=job.cross.target==.Darwin_Arm64?.Metal:.Vulkan}
        generation:=shaders_start(&p,backends=job.game_backends+{backend},wanted=abi.DEFERRED_ALL,store_root=job.store_root,source=shared)
        shaders_wait(generation)
        defer shaders_destroy(generation)
        // A game ships every shader of its project or none.
        if generation.result.status==.Failed || generation.result.failed!="" {
            job.result.text=strings.clone(generation.result.message if generation.result.status==.Failed else fmt.tprintf("the shaders of the project that failed:\n%s",generation.result.failed),virtual.arena_allocator(&job.arena))
            return .Shaders
        }
        copies:=make([dynamic]Copy,context.temp_allocator)
        manifest,pack,read:=shaders_copies(&copies,job.root,folder,context.temp_allocator,backend)
        if !read || !copies_run(copies[:]) {return .Copy_Failed}
        if manifest!=nil {
            if os.write_entire_file(project.path(folder,project.SHADERS_SHIPPED,abi.SHADER_PACK,allocator=context.temp_allocator),pack)!=nil {return .Copy_Failed}
            if os.write_entire_file(project.path(folder,project.SHADERS_SHIPPED,abi.SHADER_MANIFEST,allocator=context.temp_allocator),manifest)!=nil {return .Copy_Failed}
        }
        features=abi.render_features_text(generation.result.features,context.temp_allocator)
    }
    if job.server && (!game_catalog_write(folder,online.RELEASE_COVER,nil) ||
                      !game_catalog_write(folder,online.RELEASE_ABOUT,nil)) {return .Copy_Failed}
    if !copies_run(job.copies) {return .Copy_Failed}
    if os.write_entire_file(project.path(folder,project.SETTINGS_FILE,allocator=context.temp_allocator),job.settings)!=nil {return .Copy_Failed}
    if !job.server && os.write_entire_file(project.path(folder,project.RENDER_FEATURES_FILE,allocator=context.temp_allocator),features)!=nil {return .Copy_Failed}
    if job.cooked_assets!="" {
        dest:=project.folder_path(folder,.Assets,context.temp_allocator)
        if !game_cooked_copy(dest,job.cooked_assets) {return .Copy_Failed}
    }
    if job.cook.assets=="" {return .None}
    job.cook.cache_source=shared
    job.result.cook=cook_assets(job.cook)
    job.cook.cache_source={}
    return job.result.cook.error==.None?.None:.Cook_Failed
}

// Keep the same set of assets as the first target when a later cook drops a file.
@(private)
game_cooked_copy :: proc(dest,source:string) -> bool {
    if os.is_dir(dest) {
        old:asset.Registry
        if !asset.registry_init(&old,dest,"",context.temp_allocator) {return false}
        defer asset.registry_destroy(&old)
        if asset.registry_scan(&old)!=.None {return false}
        for file in old.files {
            if !os.is_file(project.path(source,file.path,allocator=context.temp_allocator)) &&
               os.remove(project.path(dest,file.path,allocator=context.temp_allocator))!=nil {
                return false
            }
        }
    }
    return base.copy_directory_all(dest,source,skip_identical=true)==nil
}

// Files are replaced and folders merged: nothing of the destination is removed.
@(private)
copies_run :: proc(copies:[]Copy) -> bool {
    for copy in copies {
        parent,name:=os.split_path(copy.to)
        if name=="" {return false}
        if parent=="" {parent="."}
        if os.make_directory_all(parent)!=nil {return false}
        if copy.folder {
            if base.copy_directory_all(copy.to,copy.from)!=nil {return false}
        } else if copy.binary {
            if !copy_binary(copy.to,copy.from) {return false}
        } else if os.copy_file(copy.to,copy.from)!=nil {
            return false
        }
    }
    return true
}

// The engine-time packages among the sources of a build, by folder: the
// editor/ and cook/ of the engine, the editor/ of the project, the editor/ of
// any plugin of either, what is generated for the editor and every package of
// the development plugins, whose folders are given. Sorted.
engine_time_packages :: proc(sources:[]string,root,engine_root:string,development:[]string={},allocator:=context.allocator) -> []string {
    inside :: proc(file,folder:string) -> (relative:string,ok:bool) {
        if folder=="" || len(file)<=len(folder) || file[len(folder)]!='/' || !project.path_same(file[:len(folder)],folder) {return "",false}
        return file[len(folder)+1:],true
    }
    plugin_editor :: proc(relative:string) -> bool {
        if !strings.has_prefix(relative,"plugins/") {return false}
        rest:=relative[len("plugins/"):]
        slash:=strings.index_byte(rest,'/')
        return slash>0 && (strings.has_prefix(rest[slash+1:],"editor/") || strings.has_prefix(rest[slash+1:],"cook/"))
    }
    found:=make([dynamic]string,allocator)
    for source in sources {
        engine_time:=false
        if relative,ok:=inside(source,engine_root);ok {
            for prefix in ([]string{"editor/","cook/"}) {
                if strings.has_prefix(relative,prefix) {engine_time=true}
            }
            if plugin_editor(relative) {engine_time=true}
        }
        if relative,ok:=inside(source,root);ok {
            if strings.has_prefix(relative,"editor/") || strings.has_prefix(relative,".mirai/gen/editor/") || strings.has_prefix(relative,".mirai/gen/editor_world/") || plugin_editor(relative) {engine_time=true}
        }
        for folder in development {
            if _,ok:=inside(source,folder);ok {engine_time=true}
        }
        if !engine_time {continue}
        folder:=source[:strings.last_index_byte(source,'/')]
        known:=false
        for other in found {
            if other==folder {known=true;break}
        }
        if !known {append(&found,strings.clone(folder,allocator))}
    }
    slice.sort(found[:])
    return found[:]
}

cross_files :: proc(target:online.Release_Target) -> (shipped:[]string) {
    switch target {
    case .Linux_X86_64: return slice.clone([]string{"libSDL3.so.0","libiconv.so.2","libiconv.txt"},context.temp_allocator)
    case .Windows_X86_64: return slice.clone([]string{"SDL3.dll","windows-runtime.txt"},context.temp_allocator)
    case .Darwin_Arm64: return slice.clone([]string{"libSDL3.0.dylib"},context.temp_allocator)
    }
    return
}
