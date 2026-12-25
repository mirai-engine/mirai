package anim

import "core:mem"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import lib "mirai:std/anim"
import "mirai:std/base"
import "base:runtime"

// An Animation whose .character names clips of several .anim (in its locomotion, its actions,
// its layers or its spaces) plays one library that joins them, prepared once per set of sources
// and shared by every entity and world. Its primary source is the animation of the set: its
// clips keep their names, those of another source are named by source_clip_name.
//
// A rig plays a source with clips made on another skeleton as its retarget onto the skeleton of
// the rig (host.content_animation_retarget), which its plan finds when it is made or its sources
// change, never in a tick that only plays: until the retarget is made the source is pending, and
// one that cannot be made fails the plan with Retarget (Source_Plan.fault).

ANIMATION_SOURCES :: 64
SOURCE_CACHE_CAPACITY :: 256
SOURCE_DEPENDENCIES :: ANIMATION_SOURCES+1
// The .anim an entity plays besides its Animation (playing_extras): that of its base clip, one by
// slot of its stack and the one its base fades from, last.
SOURCE_EXTRAS :: STACK_SLOTS+2
Source_Extras :: [SOURCE_EXTRAS]base.Asset_Id
// first: the extra a set without animation plays first (source_extras_primary); extras: sorted,
// each once, the empty ones last, so the slots they play in do not part plans.
// skeleton: of the rig that plays it (Playing.rig), the one its sources are retargeted onto.
Source_Key :: struct {asset,library,first,skeleton:base.Asset_Id,extras:Source_Extras}
// Joined libraries count their generations from here, apart from those of host content.
SOURCE_GENERATION :: u32(1)<<31
SOURCE_GENERATION_COUNT :: SOURCE_GENERATION-1

Source_Error :: enum u8 {None,Invalid,Alias_Collision,Out_Of_Memory}
Source_Dependency :: struct {id:base.Asset_Id,size,time:i64,present:bool}
// The sources of one Animation asset and library, found again when one of the files they were read
// from changes.
Source_Plan :: struct {
    key:Source_Key,
    primary:base.Asset_Id,
    dependencies:[]Source_Dependency,
    set:u32,                // in sets + 1; 0 plays the primary source alone
    checked:u64,            // Assets.revision + 1
    content_generation:u32, // Content.generations it was checked against
    valid:bool,
    retarget:bool,          // the primary source alone plays retargeted onto key.skeleton
    fault:host.Content_Retarget_Fault, // why a source cannot be retargeted: the plan plays nothing
    faulted:base.Asset_Id,  // that source
}
Source_Set :: struct {
    primary:base.Asset_Id,
    ids:[]base.Asset_Id,
    generations:[]u32, // of each source when joined
    content:host.Content_Animation,
    clip_sources:[]base.Asset_Id, // of each clip of content
    skeleton:base.Asset_Id,       // the one sources are retargeted onto; {}: none is
    retargets:u64,                // by source: whether it is the retarget, which the set keeps used
    used:u64,                     // host Content.frame it last marked them used
}
@(storage,life="host",shared,replay_driver="cache")
Source_Assets :: struct {
    allocator:mem.Allocator,
    plans:[dynamic]Source_Plan,
    sets:[dynamic]Source_Set,
    generations:u32,
}

source_assets_free :: proc(cache:^Source_Assets) {
    if cache==nil {return}
    allocator:=cache.allocator if cache.allocator.procedure!=nil else context.allocator
    for plan in cache.plans {delete(plan.dependencies,allocator)}
    for &set in cache.sets {source_set_free(&set,allocator)}
    delete(cache.plans);delete(cache.sets);cache^={}
}

// The source of a clip reference: its own, else the override of the Animation (library), else
// the one its definition inherits.
source_effective :: proc "contextless" (explicit,inherited,override:base.Asset_Id) -> base.Asset_Id {
    if explicit!={} {return explicit}
    return override if override!={} else inherited
}

// A set consisting only of explicit chooser sources has no inherited library.
@(private)
character_primary :: proc(set:Character_Set,override:base.Asset_Id) -> base.Asset_Id {
    primary:=source_effective({},set.info.animation,override)
    if primary=={} && len(set.chooser)>0 {primary=set.chooser[0].library}
    return primary
}

// The name of clip `name` of `source` in a library whose primary source is `primary`.
source_clip_name :: proc "contextless" (primary,source:base.Asset_Id,name:u64) -> u64 {
    if source=={} || source==primary {return name}
    return base.hash_combine(name,base.hash_combine(source[0],source[1])~u64(0x414e494d534f5552))
}

// The name a clip has in its own source.
source_clip_label :: proc "contextless" (content:^host.Content_Animation,clip:lib.Clip) -> [asset.ANIMATION_NAME_CAPACITY]u8 {
    if content==nil || content.clip_count<=0 || !lib.clip_valid(&content.lib,clip) {return {}}
    index:=(int(clip)-1)%content.clip_count
    return content.names[index] if index<len(content.names) else {}
}

// The .anim of a clip of what `state` plays.
source_clip_source :: proc "contextless" (cache:core.Ref(Source_Assets),state:^Playing,clip:lib.Clip) -> base.Asset_Id {
    set:=source_playing_set(cache.ptr,state)
    if set==nil {return state.asset if state!=nil else {}}
    if set.content.clip_count<=0 || !lib.clip_valid(&set.content.lib,clip) {return {}}
    return set.clip_sources[(int(clip)-1)%set.content.clip_count]
}

// The sources joined in what `state` plays; empty when it plays one.
source_ids :: proc "contextless" (cache:core.Ref(Source_Assets),state:^Playing) -> []base.Asset_Id {
    set:=source_playing_set(cache.ptr,state)
    return set.ids if set!=nil else nil
}

// The library `state` plays: the joined one of its plan, else the retarget of its asset onto its
// rig, of the generation it bound (nil when that was made again since), else its asset.
animation_playing_content :: proc(cache:core.Ref(Source_Assets),app:^host.App,state:^Playing) -> ^host.Content_Animation {
    if state==nil || app==nil {return nil}
    if set:=source_playing_set(cache.ptr,state);set!=nil {return &set.content}
    if retarget,_:=host.content_animation_retargeted(app,state.asset,state.rig);retarget!=nil {
        return retarget if retarget.generation==state.generation else nil
    }
    return host.content_animation(app,state.asset)
}

// Reports why the plan of `state` plays nothing: a source it cannot retarget onto its rig.
source_fault_report :: proc(cache:^Source_Assets,app:^host.App,state:^Playing,problems:^core.Problems) {
    if cache==nil || state==nil || state.source_plan==0 || int(state.source_plan)>len(cache.plans) {return}
    plan:=&cache.plans[state.source_plan-1]
    fault:=plan.fault
    if fault.failure==.None {return}
    texts:[3][base.ASSET_ID_TEXT]u8
    library:=host.assets_name(app.assets,plan.faulted,&texts[0])
    target:=host.assets_name(app.assets,plan.key.skeleton,&texts[1])
    other:=host.assets_name(app.assets,fault.skeleton,&texts[2])
    switch fault.failure {
    case .None:
    case .Unread: core.report(problems,state.entity,"animation.retarget_skeleton","clips of %s are made on another skeleton than %s, that of this rig, and skeleton %s cannot be read, so the rig holds its rest pose; import that .skeleton again, or import the clips onto %s",library,target,other,target)
    case .Unpaired: core.report(problems,state.entity,"animation.retarget_skeleton","clips of %s are made on skeleton %s, which shares no bone name and no part of the body with %s, that of this rig, so the rig holds its rest pose; mark the body of both .skeletons (skeleton.body.detect) or name their bones alike",library,other,target)
    case .Budget: core.report(problems,state.entity,"animation.retarget_budget","the retarget of %s onto %s, the skeleton of this rig, does not fit in the memory the application keeps for retargets (App_Desc.retarget_budget, %d MB by default) with those in use, so the rig holds its rest pose; play fewer libraries on skeletons they were not made on, cook the game (its cook retargets them ahead) or bake them with animation.retarget.bake",library,target,host.CONTENT_RETARGET_BUDGET>>20)
    case .Invalid,.Out_Of_Memory: core.report(problems,state.entity,"animation.retarget_skeleton","clips of %s cannot be retargeted onto %s, the skeleton of this rig (%v), so the rig holds its rest pose; import the .anim again, or free memory",library,target,fault.failure)
    }
}

// The library an Animation plays, joining the sources of its .character when there are several. A
// tick whose assets did not change reuses the plan without reading them.
animation_content :: proc(cache:^Source_Assets,app:^host.App,state:^Playing,description:Animation,characters:^Character_Assets=nil,extras:Source_Extras={}) -> (content:^host.Content_Animation,error:Program_Error) {
    if app.assets==nil || state==nil {return nil,.Invalid_Asset}
    description:=description
    extras:=extras
    if description.asset=={} {description.asset=source_extras_primary(extras)}
    if description.asset=={} {state.source_plan=0;return nil,.None}
    // A set without clips plays none: it only adapts the pose.
    if character:=animation_character(app.assets,description);character!={} {
        set:=character_content(characters,app.assets,app.allocator,character)
        if set==nil {
            error:=content_error(characters.contents[:],character) if characters!=nil else asset.Error.Not_Found
            return nil,.Pending if error==.Not_Here else .Invalid_Asset
        }
        if description.library=={} && set.set.info.animation=={} && len(set.set.chooser)==0 && extras=={} {
            state.source_plan=0
            return nil,.None
        }
    }
    if cache==nil {
        primary:=description.asset
        if character:=animation_character(app.assets,description);character!={} {
            set:=character_content(characters,app.assets,app.allocator,character);if set==nil {return nil,.Invalid_Asset}
            primary=character_primary(set.set,description.library)
        }
        state.source_plan=0
        return source_single(app,primary)
    }
    if cache.allocator.procedure==nil {cache.allocator=app.allocator}
    context.allocator=cache.allocator
    key:=Source_Key{description.asset,description.library,source_extras_primary(extras),state.rig,source_extras_key(extras)}
    at:=int(state.source_plan)-1
    if at<0 || at>=len(cache.plans) || cache.plans[at].key!=key {at=-1;for plan,i in cache.plans {if plan.key==key {at=i;break}}}
    if at<0 {
        if len(cache.plans)>=SOURCE_CACHE_CAPACITY || !program_array_reserve(&cache.plans,len(cache.plans)+1) {return nil,.Out_Of_Memory}
        at=len(cache.plans)
        if append(&cache.plans,Source_Plan{key=key})!=1 {return nil,.Out_Of_Memory}
    }
    plan:=&cache.plans[at]
    content_generation:=host.content_generation(app)
    if plan.valid && plan.checked==assets_stamp(app.assets) && plan.content_generation==content_generation {
        state.source_plan=u32(at+1)
        return source_plan_content(cache,app,plan)
    }
    plan.fault,plan.faulted={},{}
    changed:=!plan.valid
    if !changed && plan.checked!=assets_stamp(app.assets) {for dependency in plan.dependencies {if source_dependency(app.assets,dependency.id)!=dependency {changed=true;break}}}
    ids:[ANIMATION_SOURCES]base.Asset_Id;count:=0
    dependencies:[SOURCE_DEPENDENCIES]Source_Dependency;dependency_count:=0
    primary:=plan.primary
    if changed {
        ok:bool
        primary,ok=source_collect(app.assets,app.allocator,description,characters,extras,&ids,&count,&dependencies,&dependency_count)
        if !ok {return nil,.Invalid_Asset}
    } else if plan.set>0 {set:=cache.sets[plan.set-1];count=len(set.ids);copy(ids[:],set.ids)} else {ids[0]=primary;count=1}
    copied:[]Source_Dependency
    if changed {
        allocation:mem.Allocator_Error
        copied,allocation=make([]Source_Dependency,dependency_count,cache.allocator)
        if allocation!=nil {return nil,.Out_Of_Memory}
        copy(copied,dependencies[:dependency_count])
    }
    set,retarget,prepared:=source_set_prepare(cache,app,primary,ids[:count],key.skeleton,plan)
    if prepared==.Retarget {
        // Asked again in the next tick: the retarget may be made by then, or find room.
        if changed {delete(plan.dependencies,cache.allocator);plan.dependencies=copied}
        plan.primary,plan.set,plan.checked,plan.valid,plan.content_generation=primary,0,0,true,content_generation
        state.source_plan=u32(at+1)
        return nil,.Retarget
    }
    if prepared!=.None {delete(copied,cache.allocator);return nil,prepared}
    if changed {delete(plan.dependencies,cache.allocator);plan.dependencies=copied}
    plan.primary,plan.set,plan.checked,plan.valid,plan.content_generation=primary,set,assets_stamp(app.assets),true,content_generation
    plan.retarget=retarget
    state.source_plan=u32(at+1)
    return source_plan_content(cache,app,plan)
}

// While a source of what an Animation now names still has its first load under way, the library
// of the plan it played before, with the asset and library that plan was made for. None when it
// played nothing, or its asset changed: a new .character names clips of the new sources.
source_previous :: proc(cache:^Source_Assets,app:^host.App,state:^Playing,description:Animation) -> (content:^host.Content_Animation,played,library:base.Asset_Id,kept:bool) {
    if cache==nil || app==nil || state==nil || state.source_plan==0 || int(state.source_plan)>len(cache.plans) {return}
    plan:=&cache.plans[state.source_plan-1]
    if !plan.valid || plan.fault.failure!=.None || plan.key.asset!=description.asset || plan.key.library==description.library {return}
    found,error:=source_plan_content(cache,app,plan)
    if error!=.None || found==nil {return}
    return found,plan.key.asset,plan.key.library,true
}

// An unqualified clip first resolves in the primary source, then in a unique joined source.
@(private)
source_find_clip :: proc "contextless" (cache:^Source_Assets,plan:u32,
    content:^host.Content_Animation,name:u64) -> (source:base.Asset_Id) {
    if cache==nil || plan==0 || int(plan)>len(cache.plans) || content==nil {return}
    index:=cache.plans[plan-1].set
    if index==0 || int(index)>len(cache.sets) {return}
    for id in cache.sets[index-1].ids {
        if id==content.id || lib.clip_find(&content.lib,source_clip_name(content.id,id,name))==0 {
            continue
        }
        if source!={} {return {}}
        source=id
    }
    return
}

// Gives the markers of a joined library the clip names and .anim of their sources.
source_markers_resolve :: proc "contextless" (cache:^Source_Assets,state:^Playing,markers:[]Animation_Event) {
    set:=source_playing_set(cache,state)
    if set==nil {return}
    content:=&set.content
    for &marker in markers {
        if marker.animation!=content.id {continue}
        i:=int(lib.clip_find(&content.lib,marker.clip))-1
        if i>=0 && i<content.clip_count {
            marker.clip=base.name_hash(base.text_get(content.names[i][:]))
            marker.animation=set.clip_sources[i]
        }
    }
}

// Joins the resident libraries of `sources` into `set`, which keeps what it had when this fails.
source_join :: proc(cache:^Source_Assets,set:^Source_Set,primary:base.Asset_Id,sources:[]host.Content_Animation) -> Source_Error {
    if cache==nil || set==nil || primary=={} || len(sources)<2 {return .Invalid}
    allocator:=cache.allocator if cache.allocator.procedure!=nil else context.allocator
    desc:=lib.Library_Desc{allocator=allocator}
    count,marker_names,streams,morphs,fields:=0,0,0,0,0
    found:=false
    for source,i in sources {
        if source.lib.database!=nil {return .Invalid} // Split the joined library once, after relocation.
        if source.id=={} || source.clip_count<0 || source.clip_count>len(source.names) || source.clip_count>len(source.roots) || len(source.skeletons)>0 && source.clip_count>len(source.skeletons) || source.lib.key_count<0 || source.lib.key_count>len(source.lib.keys) || source.lib.track_count<0 || source.lib.track_count>len(source.lib.tracks) || source.lib.marker_count<0 || source.lib.marker_count>len(source.lib.markers) || source.lib.stream_bytes<0 || source.lib.stream_bytes>0 && source.lib.stream_bytes+lib.STREAM_PADDING>len(source.lib.streams) || source.clip_count>source.lib.clip_count || source.clip_count>len(source.lib.clips) {return .Invalid}
        for previous in sources[:i] {if previous.id==source.id {return .Invalid}}
        found ||= source.id==primary
        count+=source.clip_count;marker_names+=len(source.markers);streams+=source.lib.stream_bytes;morphs+=len(source.morphs);fields+=len(source.fields)
        desc.max_keys+=source.lib.key_count;desc.max_tracks+=source.lib.track_count;desc.max_markers+=source.lib.marker_count
    }
    if !found || count==0 {return .Invalid}
    desc.max_clips=count*2;desc.max_keys=max(desc.max_keys,1);desc.max_tracks=max(desc.max_tracks,1)
    desc.max_stream_bytes=streams
    next:Source_Set
    published:=false
    defer {if !published {source_set_free(&next,allocator)}}
    if !lib.library_init(&next.content.lib,desc) {return .Out_Of_Memory}
    e1,e2,e3,e4,e5,e6,e7:mem.Allocator_Error
    next.content.markers,e1=make([]host.Content_Marker,marker_names,allocator)
    next.content.names,e2=make([][asset.ANIMATION_NAME_CAPACITY]u8,count,allocator)
    next.content.roots,e3=make([]asset.Animation_Root,count,allocator)
    next.clip_sources,e4=make([]base.Asset_Id,count,allocator)
    next.content.morphs,e5=make([]host.Content_Morph,morphs,allocator)
    next.content.fields,e6=make([]host.Content_Field,fields,allocator)
    next.content.skeletons,e7=make([]base.Asset_Id,count,allocator)
    if e1!=nil || e2!=nil || e3!=nil || e4!=nil || e5!=nil || e6!=nil || e7!=nil {return .Out_Of_Memory}
    joined:=&next.content
    key_at,track_at,marker_at,name_at,clip_at,stream_at,morph_at,field_at:=0,0,0,0,0,0,0,0
    for source in sources {
        copy(joined.morphs[morph_at:],source.morphs);morph_at+=len(source.morphs)
        copy(joined.fields[field_at:],source.fields);field_at+=len(source.fields)
        copy(joined.lib.keys[key_at:],source.lib.keys[:source.lib.key_count])
        copy(joined.lib.streams[stream_at:],source.lib.streams[:source.lib.stream_bytes])
        copy(joined.markers[name_at:],source.markers)
        for track,j in source.lib.tracks[:source.lib.track_count] {
            track:=track
            track.first+=u32(stream_at if track.encoding==.Sampled else key_at)
            if track.base_clip!=0 {
                if int(track.base_clip)>source.clip_count {return .Invalid}
                track.base_clip+=lib.Clip(clip_at)
            }
            joined.lib.tracks[track_at+j]=track
        }
        for marker,j in source.lib.markers[:source.lib.marker_count] {
            marker:=marker
            if int(marker.id)>=len(source.markers) {return .Invalid}
            marker.id+=u32(name_at);joined.lib.markers[marker_at+j]=marker
        }
        for clip,j in source.lib.clips[:source.clip_count] {
            clip:=clip
            clip.name=source_clip_name(primary,source.id,base.name_hash(base.text_get(source.names[j][:])))
            for previous in joined.lib.clips[:clip_at] {if previous.name==clip.name {return .Alias_Collision}}
            clip.first_track+=u32(track_at);clip.first_marker+=u32(marker_at);clip.loop=.Once
            if clip.stream_bytes>0 {clip.stream+=u32(stream_at)}
            joined.lib.clips[clip_at]=clip;joined.names[clip_at]=source.names[j];joined.roots[clip_at]=source.roots[j]
            if j<len(source.skeletons) {joined.skeletons[clip_at]=source.skeletons[j]}
            next.clip_sources[clip_at]=source.id;clip_at+=1
        }
        key_at+=source.lib.key_count;track_at+=source.lib.track_count;marker_at+=source.lib.marker_count
        name_at+=len(source.markers);stream_at+=source.lib.stream_bytes
    }
    joined.lib.key_count,joined.lib.track_count,joined.lib.marker_count=key_at,track_at,marker_at
    joined.lib.stream_bytes=stream_at
    joined.lib.clip_count=count
    lib.library_index_clips(&joined.lib)
    host.content_animation_loops(&joined.lib,count);joined.lib.prepared=true;joined.clip_count=count
    cache.generations=(cache.generations+1)&SOURCE_GENERATION_COUNT
    joined.id,joined.generation=primary,SOURCE_GENERATION|cache.generations
    next.primary,next.ids,next.generations,next.skeleton,next.retargets=set.primary,set.ids,set.generations,set.skeleton,set.retargets
    set.ids,set.generations=nil,nil
    source_set_free(set,allocator);set^=next;published=true
    return .None
}

@(private)
source_content_free :: proc(content:^host.Content_Animation,allocator:mem.Allocator) {
    lib.library_destroy(&content.lib)
    delete(content.markers,allocator);delete(content.names,allocator);delete(content.roots,allocator)
    delete(content.morphs,allocator);delete(content.fields,allocator);delete(content.skeletons,allocator)
    content^={}
}

@(private)
source_set_free :: proc(set:^Source_Set,allocator:mem.Allocator) {
    source_content_free(&set.content,allocator)
    delete(set.clip_sources,allocator);delete(set.ids,allocator);delete(set.generations,allocator)
    set^={}
}

@(private)
source_playing_set :: proc "contextless" (cache:^Source_Assets,state:^Playing) -> ^Source_Set {
    if cache==nil || state==nil || state.source_plan==0 || int(state.source_plan)>len(cache.plans) {return nil}
    plan:=&cache.plans[state.source_plan-1]
    if !plan.valid || plan.primary!=state.asset || plan.set==0 || int(plan.set)>len(cache.sets) {return nil}
    return &cache.sets[plan.set-1]
}

// What a valid plan plays. A set marks the retargets it joined used once a frame, so the content
// does not evict them while the set plays (host.CONTENT_RETARGET_IDLE).
@(private)
source_plan_content :: proc(cache:^Source_Assets,app:^host.App,plan:^Source_Plan) -> (^host.Content_Animation,Program_Error) {
    if plan.fault.failure!=.None {return nil,.Retarget}
    if plan.set==0 {return source_single(app,plan.primary,plan.key.skeleton if plan.retarget else {})}
    set:=&cache.sets[plan.set-1]
    if set.retargets!=0 && app.content!=nil && app.content.replay==nil && set.used!=app.content.frame {
        set.used=app.content.frame
        for id,i in set.ids {if set.retargets&(1<<u64(i))!=0 {_,_,_=host.content_animation_retarget(app,id,set.skeleton)}}
    }
    return &set.content,.None
}

// The library of one .anim, retargeted onto skeleton when that is not {}; Pending while its
// first load compresses or its retarget is made.
@(private)
source_single :: proc(app:^host.App,id:base.Asset_Id,skeleton:=base.Asset_Id{}) -> (^host.Content_Animation,Program_Error) {
    if skeleton!={} {
        content,pending,fault:=host.content_animation_retarget(app,id,skeleton)
        if fault.failure!=.None {return nil,.Retarget}
        return content,.Pending if pending else .None
    }
    content:=host.content_animation(app,id)
    if content==nil && host.content_animation_pending(app,id) {return nil,.Pending}
    return content,.None
}

@(private)
source_dependency :: proc(assets:^host.Assets,id:base.Asset_Id) -> Source_Dependency {
    record,present:=asset.registry_find(&assets.registry,id)
    return {id=id,size=record.size if present else 0,time=record.time if present else 0,present=present}
}
@(private)
source_dependency_add :: proc(assets:^host.Assets,rows:^[SOURCE_DEPENDENCIES]Source_Dependency,count:^int,id:base.Asset_Id) -> bool {
    if id=={} {return false}
    for row in rows[:count^] {if row.id==id {return true}}
    if count^>=len(rows) {return false}
    rows[count^]=source_dependency(assets,id);count^+=1;return true
}
@(private)
source_id_add :: proc(ids:^[ANIMATION_SOURCES]base.Asset_Id,count:^int,id:base.Asset_Id) -> bool {
    if id=={} {return false}
    for previous in ids[:count^] {if previous==id {return true}}
    if count^>=len(ids) {return false}
    ids[count^]=id;count^+=1;return true
}
// The source an Animation without asset plays first: that of its base clip, else that of the
// first clip of its stack.
@(private)
source_extras_primary :: proc "contextless" (extras:Source_Extras) -> base.Asset_Id {
    for i in 0..<SOURCE_EXTRAS-1 {if extras[i]!={} {return extras[i]}}
    return {}
}
// The extras as a plan is found by: sorted, each once, the empty ones last.
@(private)
source_extras_key :: proc "contextless" (extras:Source_Extras) -> (key:Source_Extras) {
    count:=0
    next: for id in extras {
        if id=={} {continue}
        for known in key[:count] {if known==id {continue next}}
        j:=count
        for j>0 && (id[0]<key[j-1][0] || id[0]==key[j-1][0] && id[1]<key[j-1][1]) {key[j]=key[j-1];j-=1}
        key[j]=id;count+=1
    }
    return
}

@(private)
character_sources_add :: proc(set:Character_Set,library:base.Asset_Id,
    ids:^[ANIMATION_SOURCES]base.Asset_Id,count:^int) -> bool {
    animation:=set.info.animation
    for &row in set.chooser {
        if row.library!={} && !source_id_add(ids,count,row.library) {return false}
    }
    for clip in set.match.clips {
        if !source_id_add(ids,count,source_effective(clip.animation,animation,library)) {return false}
    }
    for action in set.actions.actions {
        if !source_id_add(ids,count,source_effective(action.animation,animation,library)) {return false}
    }
    for layer in set.actions.layers {
        if (layer.clip[0]!=0 || layer.reference_clip[0]!=0) &&
            !source_id_add(ids,count,source_effective(layer.animation,animation,library)) {return false}
    }
    for sample in set.space_samples {
        if !source_id_add(ids,count,source_effective(sample.animation,animation,library)) {return false}
    }
    return true
}

@(private)
source_collect :: proc(assets:^host.Assets,allocator:runtime.Allocator,description:Animation,characters:^Character_Assets,extras:Source_Extras,ids:^[ANIMATION_SOURCES]base.Asset_Id,count:^int,dependencies:^[SOURCE_DEPENDENCIES]Source_Dependency,dependency_count:^int) -> (primary:base.Asset_Id,ok:bool) {
    if !source_dependency_add(assets,dependencies,dependency_count,description.asset) {return}
    record,present:=asset.registry_find(&assets.registry,description.asset)
    kind:=record.kind if present else asset.KIND_ANIMATION
    primary=description.asset
    switch kind {
    case CHARACTER_KIND:
        content:=character_content(characters,assets,allocator,description.asset);if content==nil {return}
        set:=content.set;library:=description.library
        primary=character_primary(set,library)
        if primary=={} {primary=source_extras_primary(extras)}
        if !source_id_add(ids,count,primary) {return}
        if !character_sources_add(set,library,ids,count) {return}
    case asset.KIND_ANIMATION:
        if description.library!={} || !source_id_add(ids,count,primary) {return}
    case: return
    }
    for id in extras {if id!={} && !source_id_add(ids,count,id) {return}}
    for id in ids[:count^] {if !source_dependency_add(assets,dependencies,dependency_count,id) {return}}
    // The primary source stays first and the rest are sorted, so equal sets share one library.
    for i in 2..<count^ {
        j:=i
        for j>1 && (ids[j][0]<ids[j-1][0] || ids[j][0]==ids[j-1][0] && ids[j][1]<ids[j-1][1]) {ids[j],ids[j-1]=ids[j-1],ids[j];j-=1}
    }
    return primary,true
}

@(private)
source_set_find :: proc(cache:^Source_Assets,primary:base.Asset_Id,ids:[]base.Asset_Id,skeleton:base.Asset_Id) -> int {
    for set,i in cache.sets {
        if set.primary!=primary || set.skeleton!=skeleton || len(set.ids)!=len(ids) {continue}
        same:=true;for id,j in ids {if set.ids[j]!=id {same=false;break}}
        if same {return i}
    }
    return -1
}

// The set that joins the libraries of ids (0: one plays alone), each retargeted onto skeleton when
// it has clips of another skeleton; retarget: the one alone is. Retarget, with the fault on plan,
// when a source cannot be retargeted.
@(private)
source_set_prepare :: proc(cache:^Source_Assets,app:^host.App,primary:base.Asset_Id,ids:[]base.Asset_Id,skeleton:base.Asset_Id,plan:^Source_Plan) -> (set:u32,retarget:bool,error:Program_Error) {
    sources:[ANIMATION_SOURCES]host.Content_Animation
    pending:=false
    retargets:u64
    for id,i in ids {
        content:=host.content_animation(app,id)
        if content==nil {
            if !host.content_animation_pending(app,id) {return 0,false,.Invalid_Asset}
            pending=true
            continue
        }
        if skeleton!={} && asset.animation_retarget_needed(content.skeletons[:min(content.clip_count,len(content.skeletons))],skeleton) {
            waiting:bool
            fault:host.Content_Retarget_Fault
            content,waiting,fault=host.content_animation_retarget(app,id,skeleton)
            if fault.failure!=.None {plan.fault,plan.faulted=fault,id;return 0,false,.Retarget}
            if waiting {pending=true;continue}
            if content.retarget.skeleton!={} {retargets|=1<<u64(i)}
        }
        sources[i]=content^
    }
    if pending {return 0,false,.Pending}
    if len(ids)==1 {return 0,retargets!=0,.None}
    joined :: proc(error:Source_Error) -> Program_Error {return .None if error==.None else .Out_Of_Memory if error==.Out_Of_Memory else .Invalid_Asset}
    // Sets of the same sources share one library on every skeleton that retargets none of them.
    skeleton:=skeleton if retargets!=0 else {}
    at:=source_set_find(cache,primary,ids,skeleton)
    if at>=0 {
        set:=&cache.sets[at];same:=true
        for source,i in sources[:len(ids)] {if source.generation!=set.generations[i] {same=false;break}}
        if same {return u32(at+1),false,.None}
        if error:=joined(source_join(cache,set,primary,sources[:len(ids)]));error!=.None {return 0,false,error}
        for source,i in sources[:len(ids)] {set.generations[i]=source.generation}
        set.retargets=retargets
        return u32(at+1),false,.None
    }
    if len(cache.sets)>=SOURCE_CACHE_CAPACITY || !program_array_reserve(&cache.sets,len(cache.sets)+1) {return 0,false,.Out_Of_Memory}
    next:=Source_Set{primary=primary,skeleton=skeleton,retargets=retargets};published:=false
    defer {if !published {source_set_free(&next,cache.allocator)}}
    e1,e2:mem.Allocator_Error
    next.ids,e1=make([]base.Asset_Id,len(ids),cache.allocator)
    next.generations,e2=make([]u32,len(ids),cache.allocator)
    if e1!=nil || e2!=nil {return 0,false,.Out_Of_Memory}
    copy(next.ids,ids)
    for source,i in sources[:len(ids)] {next.generations[i]=source.generation}
    if error:=joined(source_join(cache,&next,primary,sources[:len(ids)]));error!=.None {return 0,false,error}
    append(&cache.sets,next);published=true
    return u32(len(cache.sets)),false,.None
}
