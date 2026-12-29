package anim

import "core:mem"
import "core:slice"
import "mirai:asset"
import "mirai:core"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"

// The weight of a target of a mesh is, in order: the mesh's own, the
// entity's Default, the animation's curve "<path>/@morph/<target>" over them
// by its weight, then the entity's Override or Additive. Without a path (none in Morph_Weights and
// no Animation_Target) a target takes the first curve of the animation that
// ends in "/@morph/<target>", whatever its path. Without either curve it
// takes the curve named as the target. A rig that follows another (a
// modular head) reads its own curves, a clip of its face, and where none of
// them plays, those of the rig it follows, a face capture of the body.
Morph_Weight_Mode :: enum u8 {Default,Override,Additive}

@(component,description="Morph target weights this entity sets by name over those of its mesh. Default is the weight at rest, which animation replaces; Override replaces the animated weight; Additive adds to it.")
Morph_Weights :: struct {
    source:core.Entity,                 // whose animation drives the weights; NONE: the rig of its Pose_Source, or its nearest animated ancestor
    path:[asset.NODE_PATH_CAPACITY]u8 `mirai:"text,hidden"`, // of its curves; empty: that of its Animation_Target, or without one any path
    names:[asset.MORPH_WEIGHTS]u64 `mirai:"hidden"`, // base.name_hash of a target; 0: a free entry
    values:[asset.MORPH_WEIGHTS]f32 `mirai:"hidden"`,
    modes:[asset.MORPH_WEIGHTS]Morph_Weight_Mode `mirai:"hidden"`,
}

// Sets the weight of a target by name. False for an empty name, a value that
// is not finite, or with every entry taken by other targets.
morph_weight_set :: proc(weights:^Morph_Weights,name:string,value:f32,mode:Morph_Weight_Mode=.Override) -> bool {
    if weights==nil || name=="" || !finite(value) || mode>max(Morph_Weight_Mode) {return false}
    key:=base.name_hash(name)
    free:=-1
    for entry,i in weights.names {
        if entry==key {weights.values[i],weights.modes[i]=value,mode;return true}
        if entry==0 && free<0 {free=i}
    }
    if free<0 {return false}
    weights.names[free],weights.values[free],weights.modes[free]=key,value,mode
    return true
}

// Gives the weight of a target back to its mesh and its animation.
morph_weight_clear :: proc(weights:^Morph_Weights,name:string) {
    if weights==nil {return}
    key:=base.name_hash(name)
    for &entry,i in weights.names {if entry==key {entry,weights.values[i],weights.modes[i]=0,0,.Default}}
}

Morph_Error :: enum u8 {
    None,
    Invalid_Weights, // a name repeated, a value that is not finite or a mode out of range
    Unknown_Target,  // an entry names no target of the mesh; the others apply
    Out_Of_Memory,
    Invalid_Value,   // a composed weight is not finite: the last ones stay
}

Morph_Playing :: struct {
    entity,source:core.Entity,
    mesh:base.Asset_Id,
    rig:u32 `mirai:"transient"`, // row of Skin_Runtime.rigs
    revision:u64,  // of that rig when it was bound
    stamp:u64 `mirai:"transient"`, // of the Morph_Weights row last looked at plus one; 0: none; max: of another World
    asked:u64 `mirai:"transient"`, // weights_hash of that row
    named:u64 `mirai:"transient"`, // base.name_hash of its path
    weights:u64,   // weights_hash of the Morph_Weights bound; 0: none
    path:u64,      // base.name_hash of the path of its curves
    by_name:bool,  // without a path: each target takes the curve of its name
    seen:u64 `mirai:"transient"`, // last mesh discovery pass
    changed:u64,   // Morph_Playback.frame of the last tick it was bound in or its weights moved
    settled:bool,  // composed without curves to read and unmoved: it holds until it binds again
    error:Morph_Error,
    unknown:u16,   // entries of Morph_Weights that name no target
    curves:[2]Morph_Curves, // of its source and of the rig that one follows, when curve_rows were found
    tracks:[]u64,   // the curve of each target
    names:[]u64,    // base.name_hash of the name of each target, which curves of its name move
    entries:[]i8,   // the entry of Morph_Weights of each target; -1: none
    curve_rows:[][2]i32, // of each target: its curve among those of each of curves; -1: none
    current,previous:[]f32, // of each target, at the end of this tick and of the one before
}

// The curves of a rig that curve_rows were found among.
Morph_Curves :: struct {asset:base.Asset_Id,generation:u32,count:int,found:bool}

@(storage)
Morph_Playback :: struct {
    states:[dynamic]Morph_Playing,
    rows:[dynamic]i32, // 1 + the state of each entity index; 0: none
    inputs:[3]u64 `mirai:"transient"`, // table and asset stamps used for discovery
    frame:u64,
    restore:u64 `mirai:"transient"`,
}

morph_playback_copy :: proc(dst,src:^Morph_Playback) -> bool {
    if dst==src {return true}
    dst.restore+=1
    copied:=value_copy_except(dst,src,type_info_of(Morph_Playback),offset_of(Morph_Playback,restore),offset_of(Morph_Playback,inputs))
    // The tables of dst stamp their rows apart from those of src: a stamp of these says nothing there.
    dst.inputs={}
    for &state in dst.states {state.stamp=max(u64)}
    return copied
}

morph_playback_swap :: proc(a,b:^Morph_Playback) {
    if a==b {return}
    a_restore,b_restore:=a.restore,b.restore
    previous:=a^
    a^=b^
    b^=previous
    a.restore,b.restore=a_restore+1,b_restore+1
}

// Reports why the morph weights of an entity are not all its own in this tick.
@(private)
morph_problem :: proc(problems:^core.Problems,e:core.Entity,error:Morph_Error,unknown:u16) {
    switch error {
    case .None:
    case .Invalid_Weights:
        core.report(problems,e,"animation.morph_weights","Morph_Weights of this entity repeats a name, has a value that is not finite or a mode out of range, so none of its entries applies; fix them")
    case .Unknown_Target:
        core.report(problems,e,"animation.morph_target","%d entries of Morph_Weights of this entity name no morph target of its mesh and do nothing; name targets of the mesh (animation.inspect lists them)",unknown)
    case .Out_Of_Memory:
        memory_problem(problems,e,"its morph weights")
    case .Invalid_Value:
        core.report(problems,e,"animation.morph_value","a morph weight of this entity came out not finite, so the last ones stay: a curve of its animation, a corrective or Morph_Weights gives a value that is not finite; find which with animation.inspect")
    }
}

morph_playback_free :: proc(playback:^Morph_Playback) {
    for &state in playback.states {morph_playing_free(&state)}
    delete(playback.states);delete(playback.rows);playback^={}
}

@(private)
morph_playing_free :: proc(state:^Morph_Playing) {
    delete(state.tracks);delete(state.names);delete(state.entries);delete(state.curve_rows);delete(state.current);delete(state.previous)
    state^={}
}

@(private)
morph_playing :: proc(playback:^Morph_Playback,entity:core.Entity) -> ^Morph_Playing {
    if playback==nil {return nil}
    index:=core.entity_index(entity)
    if index>=len(playback.rows) {return nil}
    row:=int(playback.rows[index])-1
    if row<0 || row>=len(playback.states) || playback.states[row].entity!=entity {return nil}
    return &playback.states[row]
}

// What the last tick composed for an entity: the weights of its targets in the order of
// its mesh, which borrow the playback until its next tick, and what they were bound to.
Morph_State :: struct {
    weights:[]f32,
    mesh:base.Asset_Id,
    source:core.Entity,
    stamp:u64, // of its row of Morph_Weights + 1; 0: none
    error:Morph_Error,
    unknown:u16,
}
animation_morph_state :: proc(playback:core.Ref(Morph_Playback),entity:core.Entity) -> (state:Morph_State,ok:bool) {
    playing:=morph_playing(playback.ptr,entity)
    if playing==nil {return}
    return {playing.current[:],playing.mesh,playing.source,playing.stamp,playing.error,playing.unknown},true
}

// Invalid_Weights for a name repeated, a value that is not finite or a mode out of range;
// else Unknown_Target with the entries that name none of `targets`.
morph_weights_check :: proc(weights:Morph_Weights,targets:[]asset.Morph_Target) -> (error:Morph_Error,unknown:u16) {
    weights:=weights
    for entry,i in weights.names {
        if entry==0 {continue}
        if !finite(weights.values[i]) || weights.modes[i]>max(Morph_Weight_Mode) {error=.Invalid_Weights}
        for other in weights.names[:i] {if other==entry {error=.Invalid_Weights}}
        known:=false
        for &target in targets {known ||= base.name_hash(base.text_get(target.name[:]))==entry}
        if !known {unknown+=1}
    }
    if error==.None && unknown>0 {error=.Unknown_Target}
    return
}

// The targets of a mesh as the renderer deforms them: a range of deltas of
// each vertex of the mesh, of every level, by target.
@(private)
morph_rig_read :: proc(rig:^Skin_Rig,view:asset.Mesh_View,allocator:mem.Allocator) -> bool {
    if len(view.morphs)==0 {return true}
    vertices:=len(view.vertices)
    error:mem.Allocator_Error
    rig.morphs,error=make([]asset.Morph_Target,len(view.morphs),allocator);if error!=nil {return false}
    copy(rig.morphs,view.morphs)
    rig.morph.count,rig.morph.step=u32(len(view.morphs)),view.morph_step
    rig.morph.ranges,error=make([]erender.Morph_Range,vertices,allocator);if error!=nil {return false}
    total:=0
    for delta in view.morph_deltas {
        if int(delta.vertex)>=vertices {continue}
        rig.morph.ranges[delta.vertex].count+=1;total+=1
    }
    rig.morph.deltas,error=make([]erender.Morph_Delta,total,allocator);if error!=nil {return false}
    first:u32
    for &range in rig.morph.ranges {range.first=first;first+=range.count;range.count=0}
    for target,t in view.morphs {
        for delta in view.morph_deltas[target.first:][:target.count] {
            if int(delta.vertex)>=vertices {continue}
            range:=&rig.morph.ranges[delta.vertex]
            rig.morph.deltas[range.first+range.count]={position=delta.position,normal=delta.normal,tangent=delta.tangent,target=u32(t)}
            range.count+=1
        }
    }
    return true
}

// Whose animation drives the weights of an entity: the one named, itself
// when it is a rig that follows another, the rig of its Pose_Source, or its
// nearest animated ancestor.
morph_source :: proc(entity:core.Entity,config:Morph_Weights,animations:^core.Table(Animation,$A),sources:^core.Table(Pose_Source,$B),parents:^core.Table(core.Parent,$C),playback:core.Ref(Playback)={}) -> core.Entity {
    if config.source!=core.NONE {return config.source}
    // A modular head reads its own curves, and those of the body it follows (morph_compose).
    if own:=constraint_playing(playback,entity);own!=nil && own.leader!=core.NONE {return entity}
    if source,has:=core.get(sources,entity);has {return source.rig}
    return core.ancestor_with(parents,animations,entity)
}

// What of a Morph_Weights binds the targets of a mesh, never 0. A row restored takes another stamp and
// holds the same, so this and not its stamp says whether to bind again.
@(private)
weights_hash :: proc(config:^Morph_Weights) -> u64 {
    hash:=base.hash64(slice.to_bytes(config.names[:]))
    hash=base.hash64(slice.to_bytes(config.values[:]),hash)
    return base.hash64(slice.to_bytes(config.modes[:]),hash)|1
}

// Binds the targets of a rig to the entries of Morph_Weights and to the
// names of their curves; weights start at the mesh's when its rig changed.
@(private)
morph_bind :: proc(state:^Morph_Playing,rig:Skin_Rig,config:Morph_Weights,path_hash,weights:u64) -> bool {
    config:=config
    count:=len(rig.morphs)
    fresh:=len(state.current)!=count || state.mesh!=rig.id || state.revision!=rig.revision
    if len(state.current)!=count {
        // Mesh discovery and path lookup can both skip the next tick.
        next:=Morph_Playing{
            entity=state.entity,source=state.source,rig=state.rig,seen=state.seen,
            stamp=state.stamp,asked=state.asked,named=state.named,
        }
        if !binding_size(&next.current,count) || !binding_size(&next.previous,count) ||
            !binding_size(&next.tracks,count) || !binding_size(&next.names,count) ||
            !binding_size(&next.entries,count) || !binding_size(&next.curve_rows,count) {
            morph_playing_free(&next)
            state.error=.Out_Of_Memory
            return false
        }
        morph_playing_free(state)
        state^=next
    }
    renamed:=fresh || state.path!=path_hash
    state.error,state.unknown=morph_weights_check(config,rig.morphs)
    for &target,t in rig.morphs {
        name:=base.text_get(target.name[:])
        key:=base.name_hash(name)
        state.names[t]=key
        state.entries[t]=-1
        if state.error!=.Invalid_Weights {for entry,i in config.names {if entry==key {state.entries[t]=i8(i);break}}}
        if renamed {
            state.tracks[t]=base.name_hash(name,base.name_hash("/@morph/",path_hash))
        }
        if fresh {state.current[t],state.previous[t]=target.weight,target.weight}
    }
    if renamed {state.curves={}}
    state.mesh,state.revision,state.weights,state.path,state.by_name=rig.id,rig.revision,weights,path_hash,path_hash==base.HASH_SEED
    return true
}

// Composes the weights of the targets of every mesh that has them, from its
// mesh, its Morph_Weights and the curves of the animation that drives it.
@(step="fixed",loops="game editor",stage="react")
animation_morph :: proc(
    meshes:^core.Table(erender.Mesh_Renderer,.Read),configs:^core.Table(Morph_Weights,.Read),animations:^core.Table(Animation,.Read),
    targets:^core.Table(Animation_Target,.Read),sources:^core.Table(Pose_Source,.Read),parents:^core.Table(core.Parent,.Read),
    playback:core.Ref(Playback),cache:^Skin_Runtime,state:^Morph_Playback,libraries:core.Ref(Source_Assets),app:^host.App,time:core.Time,
    problems:^core.Problems,
) {
    if app.assets==nil {return}
    context.allocator=app.allocator
    if !time.resimulating {cache.allocator=app.allocator}
    state.frame+=1
    inputs:=[3]u64{core.layout(meshes),core.version(meshes),assets_stamp(app.assets)}
    if state.inputs!=inputs {
        found:=true
        for row in 0..<core.count(meshes) {
            entity:=core.entity_at(meshes,row)
            mesh:=core.at(meshes,row).mesh
            if mesh=={} {continue}
            index:u32
            if !time.resimulating {
                index=skin_rig_load(cache,app.assets,app.allocator,mesh,problems,entity)
            } else {
                index=skin_rig_find(core.ref(cache),mesh)
            }
            if index==max(u32) {found=false;continue}
            if len(cache.rigs[index].morphs)==0 {continue}
            playing:=morph_playing(state,entity)
            if playing==nil {
                entity_index:=int(core.entity_index(entity))
                if entity_index>=len(state.rows) && resize(&state.rows,entity_index+1)!=nil {memory_problem(problems,entity,"its morph weights");found=false;continue}
                if _,error:=append(&state.states,Morph_Playing{entity=entity,named=base.HASH_SEED});error!=nil {memory_problem(problems,entity,"its morph weights");found=false;continue}
                state.rows[entity_index]=i32(len(state.states))
                playing=&state.states[len(state.states)-1]
            }
            playing.rig,playing.seen=index,state.frame
        }
        kept:=0
        for &playing,i in state.states {
            index:=core.entity_index(playing.entity)
            if playing.seen!=state.frame && (found || !core.has(meshes,playing.entity)) {
                state.rows[index]=0
                morph_playing_free(&playing)
                continue
            }
            if kept!=i {state.states[kept]=playing}
            state.rows[index]=i32(kept+1)
            kept+=1
        }
        base.truncate(&state.states,kept)
        if found {state.inputs=inputs}
    }
    for &playing in state.states {
        if int(playing.rig)>=len(cache.rigs) {continue}
        rig:=cache.rigs[playing.rig]
        config:Morph_Weights
        stamp:u64
        if row:=core.row_of(configs,playing.entity);row>=0 {config=core.at(configs,row);stamp=core.stamp(configs,row)+1}
        if playing.stamp!=stamp {
            playing.stamp,playing.asked=stamp,stamp!=0?weights_hash(&config):0
            playing.named=base.name_hash(base.text_get(config.path[:]))
        }
        path:=playing.named
        if path==base.HASH_SEED {if target,has:=core.get(targets,playing.entity);has {path=animation_target_hash(target)}}
        bound:=playing.weights!=playing.asked || playing.mesh!=rig.id || playing.revision!=rig.revision || playing.path!=path
        if bound {
            if !morph_bind(&playing,rig,config,path,playing.asked) {playing.settled=false;morph_problem(problems,playing.entity,playing.error,playing.unknown);continue}
            if playing.error!=.None {morph_problem(problems,playing.entity,playing.error,playing.unknown)}
        }
        playing.source=morph_source(playing.entity,config,animations,sources,parents,playback)
        own:=constraint_playing(playback,playing.source)
        leader:=rig_leader(playback,own)
        source:=own
        if source!=nil && (source.seen!=playback.frame || !source.curves_ready) {source=nil}
        // Without curves to read, the weights are those of the mesh and of Morph_Weights alone, which
        // only a new binding changes.
        curves:=source!=nil && len(source.curves)>0 || leader!=nil && len(leader.curves)>0
        if playing.settled && !bound && !curves {continue}
        copy(playing.previous[:],playing.current[:])
        content:=animation_playing_content(libraries,app,source) if source!=nil && playing.by_name else nil
        followed:=animation_playing_content(libraries,app,leader) if leader!=nil && playing.by_name else nil
        composed:=morph_compose(&playing,rig,config,source,content,leader,followed)
        if !composed {playing.error=.Invalid_Value;morph_problem(problems,playing.entity,.Invalid_Value,0)}
        moved:=bound || !slice.equal(playing.current[:],playing.previous[:])
        if moved {playing.changed=state.frame}
        playing.settled=composed && !moved && !curves
        if !time.playing {copy(playing.previous[:],playing.current[:])}
    }
}

// The curve of target t among curves: that of its track, or by its name.
@(private)
morph_curve_row :: proc(playing:^Morph_Playing,t:int,curves:[]Curve_Output,content:^host.Content_Animation) -> (row:i32) {
    find :: proc(curves:[]Curve_Output,target:u64) -> i32 {
        for curve,c in curves {if curve.property==.Float && curve.slot==0 && curve.target==target {return i32(c)}}
        return -1
    }
    row=-1
    if !playing.by_name {row=find(curves,playing.tracks[t])} else if content!=nil {
        for morph in content.morphs {if morph.target==playing.names[t] {if row=find(curves,morph.curve);row>=0 {break}}}
    }
    // Else a curve named as the target, as faces and their captures name them.
    if row<0 {row=find(curves,playing.names[t])}
    return
}

// leader: the rig source follows, whose curves weigh a target its own do not play.
@(private)
morph_compose :: proc(playing:^Morph_Playing,rig:Skin_Rig,config:Morph_Weights,source:^Playing,content:^host.Content_Animation=nil,leader:^Playing=nil,followed:^host.Content_Animation=nil) -> bool {
    players:=[2]^Playing{source,leader}
    contents:=[2]^host.Content_Animation{content,followed}
    for player,side in players {
        if player==nil {continue}
        known:=&playing.curves[side]
        if known.found && known.asset==player.asset && known.generation==player.generation && known.count==len(player.curves) {continue}
        for &rows,t in playing.curve_rows {rows[side]=morph_curve_row(playing,t,player.curves[:],contents[side])}
        known^={asset=player.asset,generation=player.generation,count=len(player.curves),found=true}
    }
    ok:=true
    for &target,t in rig.morphs {
        value:=target.weight
        entry:=int(playing.entries[t])
        if entry>=0 && config.modes[entry]==.Default {value=config.values[entry]}
        for player,side in players {
            if player==nil {continue}
            row:=int(playing.curve_rows[t][side])
            if row<0 || row>=len(player.curves) {continue}
            curve:=player.curves[row]
            if side==0 && leader!=nil && !(curve.weight>0) {continue}
            value=curve.value.x+value*(1-curve.weight)
            break
        }
        if entry>=0 {
            #partial switch config.modes[entry] {
            case .Override: value=config.values[entry]
            case .Additive: value+=config.values[entry]
            }
        }
        if finite(value) {playing.current[t]=value} else {ok=false}
    }
    return ok
}
