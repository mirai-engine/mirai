package host

import "core:fmt"
import "core:strings"
import "mirai:asset"
import "mirai:platform"
import "mirai:project"
import "mirai:std/jobs"

@(private)
app_assets_create :: proc(app:^App,desc:App_Desc) -> (App_Error,string) {
    root:=desc.assets_root
    // The project mounts the assets of its plugins.
    mounts:=make([dynamic]asset.Registry_Mount,context.temp_allocator)
    if desc.root!="" {
        if p,open_error:=project.open(desc.root,desc.engine_root,context.temp_allocator);open_error.code==.None {
            found,ok:=project_assets(&p,context.temp_allocator)
            if !ok {return .Out_Of_Memory,"out of memory for the assets"}
            if _,no_room:=append(&mounts,..found);no_room!=nil {return .Out_Of_Memory,"out of memory for the assets"}
        }
    }
    if _,no_room:=append(&mounts,..desc.asset_mounts);no_room!=nil {return .Out_Of_Memory,"out of memory for the assets"}
    assets,error:=new(Assets,app.allocator)
    if error!=nil {return .Out_Of_Memory,"out of memory for the assets"}
    if !assets_init(assets,{root=root,cache=desc.assets_cache,renderer=app.renderer,allocator=app.allocator,mounts=mounts[:],storage=desc.assets_store,store_entries=desc.assets_store_entries}) {
        free(assets,app.allocator)
        return .Assets_Failed,fmt.tprintf("the assets in %s were not listed: their registry does not read",root)
    }
    app.assets=assets
    if app.info!=nil && app.info.schema!=nil {assets.types.defaults=&app.info.schema.schema}
    assets.load_profile=&app.load_profile
    // A frame never reads a texture for a material: it arrives in jobs (app_textures_stream).
    assets.arrive=app.renderer!=nil && jobs.worker_count(&app.jobs)>1
    // Without a watch nothing reloads; the application still runs. A virtual store root is not watched on disk.
    if desc.assets_store==nil {
        app.assets_watch.watch,_=platform.watch_create(app.platform,{path=root,recursive=true,file_capacity=assets_watch_capacity(assets)})
    }
    return .None,""
}

@(private)
app_assets_destroy :: proc(app:^App) {
    if app.assets==nil {return}
    app_textures_stream_stop(app)
    app_assets_releases_stop(app)
    if app.assets_watch.watch!=0 {platform.watch_destroy(app.platform,app.assets_watch.watch)}
    for written in app.assets_watch.written {delete(written.path,app.allocator)}
    delete(app.assets_watch.written)
    assets_destroy(app.assets)
    free(app.assets,app.allocator)
    app.assets=nil
}

// The files the watch of a folder of assets has room for: twice those the registry has now,
// for one that outgrows its watch is scanned whole after every pass.
@(private)
assets_watch_capacity :: proc(a:^Assets) -> int {return max(2*len(a.registry.files),ASSETS_WATCH_FILES)}
ASSETS_WATCH_FILES :: 4096

ASSETS_WATCH_SECONDS :: 1  // a pass over the asset folder takes about this long, at any frame rate
ASSETS_WATCH_SLICE :: 64   // units of platform.watch_poll in the frames that look
ASSETS_WATCH_RATE :: ASSETS_WATCH_SLICE*60 // units per second at most: the pass of a larger folder takes longer

@(private)
Assets_Watch :: struct {
    watch:platform.Watch,
    project_events:proc(user:rawptr,events:[]platform.Watch_Event,overflow:bool),
    user:rawptr,
    due:f32,   // units of the walk that time has earned
    spent:int, // units given since the last pass ended
    pass:int,  // units the last pass that walked the folder took; 0 before the first
    quiet:u64, // passes the system answered without a walk, as the watch counts them
    missed:u64, // cumulative capacity and depth misses already handled
    passes:u64, // of the watch, when they were
    written:[dynamic]Assets_Written,
}

// A file whoever holds the assets wrote with what is loaded of it, as the
// registry recorded it then: the event of that write reads nothing again.
@(private)
Assets_Written :: struct {path:string,stamp:[2]i64}

// Whoever holds the assets wrote the file at path of the folder, which the
// registry looked at since, with what is loaded of it.
app_asset_written :: proc(app:^App,path:string) {
    aw:=&app.assets_watch
    if app.assets==nil || aw.watch==0 {return}
    file,found:=asset.registry_find_path(&app.assets.registry,path)
    if !found {return}
    for &written in aw.written {
        if written.path==path {written.stamp={file.size,file.time};return}
    }
    if aw.written.allocator.procedure==nil {aw.written=make([dynamic]Assets_Written,app.allocator)}
    owned,failed:=strings.clone(path,app.allocator)
    if failed!=nil {return}
    if _,full:=append(&aw.written,Assets_Written{owned,{file.size,file.time}});full!=nil {delete(owned,app.allocator)}
}

// Whether the event of a file is that of the write app_asset_written told, which it forgets.
@(private)
assets_watch_written :: proc(app:^App,file:^asset.Registry_File) -> bool {
    aw:=&app.assets_watch
    for written,at in aw.written {
        if written.path!=file.path {continue}
        same:=written.stamp==([2]i64{file.size,file.time})
        delete(written.path,app.allocator)
        unordered_remove(&aw.written,at)
        return same
    }
    return false
}

// While a workspace is open its recursive watch owns the asset subtree too.
// Both frame polls and synchronous API drains deliver the same borrowed events.
app_watch_project :: proc(app:^App,root:string,user:rawptr,
                          receive:proc(user:rawptr,events:[]platform.Watch_Event,overflow:bool)) -> bool {
    if app.assets==nil || app.platform==nil || receive==nil {return false}
    aw:=&app.assets_watch
    if aw.project_events==nil {
        watch,error:=platform.watch_create(app.platform,{path=root,recursive=true})
        if error!=.None {return false}
        if aw.watch!=0 {
            app_assets_watch_now(app)
            platform.watch_destroy(app.platform,aw.watch)
        }
        aw.watch,aw.missed,aw.passes=watch,0,0
    }
    aw.user,aw.project_events=user,receive
    app_assets_watch_now(app)
    return true
}

app_watch_project_poll :: proc(app:^App,budget:int) {
    aw:=&app.assets_watch
    if aw.project_events==nil {return}
    events:[16]platform.Watch_Event
    count,_:=platform.watch_poll(app.platform,aw.watch,budget,events[:])
    app_assets_watch_apply(app,events[:count])
}

// Looks at a part of the asset folder, paced by time so that it costs the
// same at any frame rate. The files that changed are refreshed in the
// registry and reloaded in place: a transaction between frames. A folder
// with more files than the watch remembers is scanned whole, once a pass.
@(private)
app_assets_watch :: proc(app:^App,dt:f32) {
    aw:=&app.assets_watch
    if app.assets==nil || aw.watch==0 || aw.project_events!=nil {return}
    rate:=f32(ASSETS_WATCH_RATE)
    if aw.pass>0 {rate=min(rate,f32(aw.pass)/ASSETS_WATCH_SECONDS)}
    aw.due=min(aw.due+rate*max(dt,0),ASSETS_WATCH_SLICE)
    if aw.due<ASSETS_WATCH_SLICE {return}
    aw.due-=ASSETS_WATCH_SLICE
    aw.spent+=ASSETS_WATCH_SLICE
    app.stats.watch_slices+=1
    events:[16]platform.Watch_Event
    count,complete:=platform.watch_poll(app.platform,aw.watch,ASSETS_WATCH_SLICE,events[:])
    if complete {
        quiet:=platform.watch_stats(app.platform,aw.watch).quiet
        if quiet==aw.quiet {aw.pass=aw.spent}
        aw.quiet,aw.spent=quiet,0
    }
    app_assets_watch_apply(app,events[:count])
}

// Everything that changed in the asset folder until now, without pacing: for
// an editor whose frames do not run by themselves and for a call that has to
// see it. The system tells when nothing changed, so a quiet folder costs no
// walk. Two passes: the first may have begun before the last change.
app_assets_watch_now :: proc(app:^App) {
    aw:=&app.assets_watch
    if app.assets==nil || aw.watch==0 {return}
    for passes:=0;passes<2; {
        events:[16]platform.Watch_Event
        count,complete:=platform.watch_poll(app.platform,aw.watch,max(int),events[:])
        if count==0 && !complete {return}
        app_assets_watch_apply(app,events[:count])
        if complete {passes+=1}
    }
}

// The files that changed are refreshed in the registry and reloaded in place.
@(private)
app_assets_watch_apply :: proc(app:^App,received:[]platform.Watch_Event) {
    events:=received
    aw:=&app.assets_watch
    stats:=platform.watch_stats(app.platform,aw.watch)
    // The misses grow file by file as the walk goes: they count once it ends.
    missed:=stats.untracked+stats.too_deep
    overflow:=stats.passes!=aw.passes && missed!=aw.missed
    if stats.passes!=aw.passes {aw.passes,aw.missed=stats.passes,missed}
    if aw.project_events!=nil {
        aw.project_events(aw.user,events,overflow)
        n:=0
        for e in events {
            if !strings.has_prefix(e.path,"assets/") {continue}
            events[n]={e.kind,e.path[len("assets/"):]}
            n+=1
        }
        events=events[:n]
    }
    if len(events)==0 && !overflow {return}
    if overflow {
        assets_scan(app.assets)
    } else {
        paths:[16]string
        for event,at in events {paths[at]=event.path}
        assets_refresh(app.assets,paths[:len(events)])
    }
    for event in events {
        if event.kind==.Removed {continue}
        file,found:=asset.registry_find_path(&app.assets.registry,event.path)
        if found && !assets_watch_written(app,file) {assets_reload(app.assets,file.id)}
    }
    content_refresh(app)
}

// A file of the folder changed, on disk or in memory, by whoever holds the
// assets: what was loaded from it is read again, as when the watch sees it.
app_asset_changed :: proc(app:^App,path:string) {
    a:=app.assets
    if a==nil {return}
    if file,found:=asset.registry_find_path(&a.registry,path);found && file.id!={} {assets_reload(a,file.id)}
    content_refresh(app)
}
