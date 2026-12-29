package vfx

import "base:intrinsics"
import "core:mem"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "mirai:asset"
import "mirai:core"
import scene "mirai:engine/scene"
import volume "mirai:engine/volume"
import gui "mirai:engine/gui"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import "plugins:vfx/runtime/effect"

// Particles, the plugin vfx. A Particle_Emitter at an entity shows a particle
// effect, an asset (.particle) as a material is: the entities that show it name it, and
// a Particle_Override (values of the effect and of its Vfx program) gives one
// of them values of its own. An effect of several emitters is one .particle
// of layers (effect.PARTICLE_LAYERS), each with a clock of its own.
//
// The clock of each emitter is part of the world (Particle_Clocks): where it
// is in the cycle of its effect and the births it started, numbered, in
// groups (how many, at once or one after another, when). particles_tick
// advances the clocks in fixed: with the ticks while the world plays, and
// with the frames, as a preview, in the editor. A game controls an emitter
// with Particle_Requests (start, stop, restart, pause, burst, values). A
// copy, a Play and a rollback take the clocks, and particles_sync starts on
// the GPU only the births it did not start yet: a rollback that runs a burst
// again does not draw it twice. The particles alive are not part of the
// world: they are in buffers the renderer keeps for the world (gpu.odin),
// which go with it.

GRAVITY :: [3]f32{0,-9.81,0} // of the particles of an effect view, which are of no place (fields.odin)

// What the latest trigger of an emitter was.
Particle_Trigger :: enum u8 {
    Start,   // a new cycle of the layers of burst_count, a bit each
    Restart, // another generation
    Burst,   // burst_count births now
}

// Seconds a replica still shows a trigger of another end after its tick: past the states that
// came late, and never what ended before it was seen.
TRIGGER_RECENT :: 1.0

// What every effect does at its entity, whatever the effect.
@(component,replicated)
Particle_Emitter :: struct {
    particle:base.Asset_Id, // a .particle; none: effect.PARTICLE_DEFAULTS
    active:bool,            // it emits while the world plays (start and stop set it); clearing it lets the particles alive finish
    loop:bool,              // the cycle of the effect starts again when it ends
    preview:bool `mirai:"local"`, // emits and repeats in the editor
    preset:effect.Particle_Preset,
    burst_seq:u16 `mirai:"hidden,readonly"`, // latest trigger, wrapping
    burst_kind:Particle_Trigger `mirai:"hidden,readonly"`,
    burst_count:u32 `mirai:"hidden,readonly"`,
    burst_layer:u8 `mirai:"hidden,readonly"`, // layer + 1, zero for all
    burst_tick:u64 `mirai:"hidden,readonly"`, // of the latest trigger
    cycle_tick:u64 `mirai:"hidden,readonly"`, // its cycle without loop began at; 0: not known
    destroy_when_done:bool `mirai:"local"`, // remove the subtree once all its emitters finish
    bindings:[RESOURCES]Binding `mirai:"local"`, // named program resources (entity or grid)
}

PARTICLE_EMITTER_DEFAULT :: Particle_Emitter{active=true,loop=true,preview=true}

// The clocks of the emitters, by entity. Those of a world that plays follow
// its ticks; those of the editor's world, the preview. A Play starts them over.
@(storage)
Particle_Clocks :: struct {
    clocks:core.Entity_Map(Emitter_Clock),
    work:Clock_Work `mirai:"transient"`,
    layers:core.Pool(Emitter_Clock),
    channels:[dynamic]Channel_Clock,
    seen_channels:core.Seen,
    seen_emitters,seen_worlds:core.Seen, // what the clocks of the emitters that went are pruned from
    playing:bool,                        // of a world that plays
}

// Particles alive at once in the emitters of a world.
@(storage,life="setting")
Particle_Settings :: struct {
    capacity:u32 `mirai:"min=0,max=16777216,advanced"`, // 0: from CAPACITY up as the emitters ask; the device may take less: then the renderer keeps the pool it has
    max_lights:u32 `mirai:"min=0,max=512,advanced"`,       // lights of particles at once (effect.Particle_Light), those of Light layers first; 0 disables
}

PARTICLE_SETTINGS_DEFAULT :: Particle_Settings{max_lights=PARTICLE_LIGHTS}

// What the renderer was told of an emitter.
Emitter_Shown :: struct {
    resolved:u64,                // what it was resolved from: the asset, the values of the entity, the shaders and effect_inputs; 0: it is resolved again
    particle:base.Asset_Id,      // the effect it was resolved from
    inputs:u64,
    desc,sub_desc:Emitter_Desc,   // what the GPU is told of it and of its sub effect (id 0: none), but for what each frame gives
    needs:Program_Needs,          // the resources and stages its program declares
    resource_previous:[RESOURCE_ROWS]mm.Mat4, // where each of its resources was drawn last
    resource_placed:[RESOURCE_ROWS]bool,
    problem:[192]u8,             // why its program does not run, as text; empty when it does or there is none
    started:u64,                 // births of its clock started on the GPU
    sampled:f64,                 // clock time used to pack the live windows
    layer_count:u8,
    generation:u32,
    moved_in_generation:bool,
    paused:bool,                 // as its clock was when it was told
    culled:bool,                 // its emitter waits (Emitter_Clock.culled): not drawn
    every:bool,                  // each frame gives it something: its program, its resources or stages
    transform:mm.Mat4,           // where it was drawn last
    placed:bool,
    queued:u64,                  // the frame of Particle_Sync it was last told in
}

// What the GPU has of the emitters of a world: one for each world. The pool
// is told only of the emitters that changed since the last frame, from what
// the tables say changed and from their clocks, and of those whose frames
// give something every time.
@(storage,life="world_host")
Particle_Sync :: struct {
    shown:core.Entity_Map(Emitter_Shown),
    clock_revision:u64, // last render plus each live tick since
    clock_dirty:[dynamic]u64, // bits by dense clock index, accumulated until render
    clocks_all:bool, // a reset or removal invalidated pending indices
    layers:[dynamic]core.Entity_Map(Emitter_Shown),
    emitter_infos:map[u64]^Emitter_Info,
    effects:map[base.Asset_Id]Effect_Stamp,
    effects_revision:u64,
    seen_emitters,seen_worlds:core.Seen, // what the emitters that went are pruned from
    seen_overrides,seen_hidden,seen_parents,seen_bindings,seen_listeners:core.Seen,
    frame:u64,                     // frames it told
    told:[dynamic]core.Entity,     // the emitters told in this frame
    again:[dynamic]core.Entity,    // and those the next one tells again
    pool_made:u64,                 // Pool.made_count when every emitter was put in it; 0: none was
    revision,shaders:u64,          // of the assets and the shaders the effects were read with
    time:f64,          // seconds of the world at its last frame: of its ticks while it plays
    timed:bool,
    curl:Curl_Table,
    curl_ready,curl_uploaded:bool,
    fields_seen:[7]core.Seen,
    fields_fluid_stamp:u64,
    fields_ready,fields_dirty:bool,
    fields_origin:[3]f32,
    fields:Gpu_Fields, // the gravity and the wind of the world, as the frame found them
    births:[dynamic]Gpu_Birth,   // of the channels, those the GPU starts in this frame
    regions:[dynamic]Channel_Region,
    births_lost:u64,   // of core.Births.lost, how many were reported
    world:u64,         // as the renderer names it (erender.world_key)
    world_id:core.World_Id,
    pool:Pool,
    grown:u32, // particles its emitters asked past CAPACITY, with a Particle_Settings.capacity of 0
    surfaces:Surfaces,
    surface_extras:map[u64]int,
    surface_frame:u64,
    grids:Grids,
    stage_rows:[dynamic]Gpu_Stage, // of the emitters whose programs have stages, PROGRAM_STAGES each
    resources:[dynamic]Resource_Desc, // of the emitters that read some in this frame, RESOURCE_ROWS each
    bone_sources:[dynamic]Bone_Source, // unique skinned poses referenced in this frame
    bone_jobs:[dynamic]Gpu_Bone_Job,   // per-frame GPU bone unpack jobs
    bones_used,bones_capacity:u32,
    rig_metas:map[base.Asset_Id]Rig_Meta,
    pipelines:Particle_Pipelines,
    outlines:map[u64]Outline, // of the images its sprites show, by what they hold
    world_textures:[WORLD_TEXTURES]u64, // the names of the grids whose textures the renderer keeps
    world_texture_handles:[WORLD_TEXTURES]erender.Texture_Handle, // of each, RGBA16F of its cells along x and z; 0: not made yet
    world_texture_count:int,
    world_textures_changed,world_texture_layout_dirty:bool,
    world_frame:World_Textures_Frame, // the textures of the world as the last steps left them
    world_shown:World_Textures_Frame, // and as the steps before, which the views of this frame show
}

particle_sync_free :: proc(sync:^Particle_Sync) {
    for &shown in sync.shown.values {shown_drop(&shown)}
    core.entity_map_destroy(&sync.shown)
    for &layer in sync.layers {
        for &shown in layer.values {shown_drop(&shown)}
        core.entity_map_destroy(&layer)
    }
    for _,held in sync.emitter_infos {emitter_info_drop(held)}
    delete(sync.emitter_infos);delete(sync.outlines)
    delete(sync.effects)
    delete(sync.layers)
    delete(sync.clock_dirty)
    delete(sync.told);delete(sync.again)
    delete(sync.births);delete(sync.regions)
    pool_free(&sync.pool)
    surfaces_free(&sync.surfaces)
    delete(sync.surface_extras)
    grids_free(&sync.grids)
    delete(sync.resources);delete(sync.stage_rows)
    delete(sync.bone_sources);delete(sync.bone_jobs)
    rig_metas_free(&sync.rig_metas)
    delete(sync.pipelines.groups);delete(sync.pipelines.by_program)
    sync^={}
}

// The clocks of the emitters one step further: the requests of the step,
// what each starts and the entities of the effects that are done.
@(step="fixed",loops="game editor",stage="end")
particles_tick :: proc(
    emitters:^core.Table(Particle_Emitter),overrides:^core.Table(Particle_Override),
    worlds:^core.Table(core.World_Transform,.Read),hierarchy:core.Ref(core.Hierarchy),entities:core.Commands,
    clocks:^Particle_Clocks,sync:^Particle_Sync,channels:^Particle_Channels,
    requests:^Particle_Requests,births:core.Ref(core.Births),listeners:^core.Table(Particle_Channel,.Read),
    remotes:^core.Table(core.Remote,.Read),targets:^core.Table(core.Pose_Target,.Read),parents:^core.Table(core.Parent,.Read),network:core.Ref(core.Network),
    time:core.Time,frame:core.Frame_Time,assets:^host.Assets,problems:^core.Problems,sources:core.Ref(scene.Simulation_Sources),
) {
    before_prune:=len(clocks.clocks.values)
    if clocks.playing!=time.playing {
        core.entity_map_clear(&clocks.clocks)
        core.pool_clear(&clocks.layers)
        clear(&clocks.channels)
        clocks.seen_channels={}
        if !time.resimulating {channels_clear(channels)}
        clocks.playing=time.playing
    }
    channels_step(clocks,channels,births.items[:],listeners,time,problems)
    effects:=Clock_Effects{assets=assets,shaders=sync.shaders}
    if !time.resimulating {
        effects_read(sync,assets)
        effects.cache=&sync.effects
        if lost:=births.lost;lost!=sync.births_lost {
            if lost>sync.births_lost {
                core.report(problems,core.NONE,"vfx.births","%d births were lost: core.Births holds %d of a frame and the one before, or memory ran out; push fewer births in a frame",lost-sync.births_lost,core.BIRTHS_CAPACITY)
            }
            sync.births_lost=lost
        }
    } else if assets!=nil && sync.effects_revision==assets.revision {
        effects.replay=sync.effects
    }
    // The clocks of the emitters that went, or whose entity is no longer placed.
    c_emitters:=core.changes(emitters,&clocks.seen_emitters)
    c_worlds:=core.changes(worlds,&clocks.seen_worlds)
    prune :: proc(clocks:^Particle_Clocks,table:^core.Table($T,$A),changes:core.Changes) {
        at,left:=0,Emitter_Clock{}
        for _ in core.entity_map_left(&clocks.clocks,table,changes,&at,&left) {
            core.pool_resize(&clocks.layers,&left.layer_group,0)
        }
    }
    prune(clocks,emitters,c_emitters)
    prune(clocks,worlds,c_worlds)
    dt:=time.playing?time.dt:max(frame.dt,0)
    count:=core.count(emitters)
    work:=&clocks.work
    room :: proc(list:^[dynamic]$T,n:int) -> bool {
        return n<=cap(list) || reserve(list,max(n,2*cap(list)))==nil
    }
    if !room(&work.active,count) || !room(&work.culls,count) || !room(&work.done,count) {
        core.report(problems,core.NONE,"vfx.memory","no memory to step %d emitters",count)
        return
    }
    defer {clear(&work.active);clear(&work.culls);clear(&work.done)}
    dirty:[]u64
    if !time.resimulating {
        sync.clock_revision+=1
        if before_prune!=len(clocks.clocks.values) && len(sync.clock_dirty)>0 {
            sync.clocks_all=true
        }
        if !sync.clocks_all {
            if resize(&sync.clock_dirty,(count+63)/64)!=nil {sync.clocks_all=true}
            else {dirty=sync.clock_dirty[:]}
        }
    }
    requests_apply(requests,emitters,overrides,clocks,effects,problems,time,hierarchy,remotes,dirty)
    client:=network.ptr!=nil && network.role==.Client
    // Table rows and dense indices survive growth of the clock and layer pools.
    for row in 0..<count {
        e:=core.entity_at(emitters,row)
        world_row:=core.row_of(worlds,e)
        if world_row<0 {continue}
        emitter:=&emitters.values[row]
        clock:=clocks_resolve(clocks,effects,overrides,e,emitter^)
        if clock==nil {continue}
        index:=mem.ptr_sub(clock,&clocks.clocks.values[0])
        if time.playing && (!clock.followed || clock.burst_seq!=emitter.burst_seq || clock.active!=emitter.active) {
            seq:=emitter.burst_seq
            remote:=!core.owned(remotes,e)
            if client || remote {
                trigger_follow(clocks,e,clock,emitter^,remote,
                    core.tick_shown(targets,parents,e,time),time.dt)
            } else if !clock.followed && emitter.active && !emitter.loop && emitter.cycle_tick==0 {
                core.edit(emitters,e).cycle_tick=time.tick
            } else if clock.followed && emitter.active && !clock.active {
                // Set by its field, without a request.
                if began:=start_layers(clocks,e,clock,emitter.loop);began!=0 {trigger_tell(core.edit(emitters,e),clock,.Start,began,0,time.tick)}
            }
            clock.burst_seq,clock.active,clock.followed=seq,emitter.active,true
        }
        place:=&worlds.values[world_row].transform
        // The births of a channel come wherever the game asks.
        reach:=cull_distance_of(&clock.emission,place.scale,emitter.loop && !core.has(listeners,e))
        most:=clock.emission.max_instances
        culled:=false
        if reach>0 || most>0 {
            near:=scene.sources_distance(sources.ptr,place.position,place.position)
            culled=reach>0 && near>reach
            if !culled && most>0 {
                append(&work.culls,Emitter_Cull{particle=emitter.particle,preset=emitter.preset,
                    distance=near,entity=e,most=most,candidate=len(work.active)})
            }
        }
        if culled && !emitter.destroy_when_done {
            if !clock.culled {clock_mark(dirty,index);clock.culled=true}
            continue
        }
        append(&work.active,Clock_Row{row,world_row,index,culled})
    }
    culls_rank(work)
    // Rank decides membership only. Channel previews and destroys follow table order.
    for item in work.active {
        clock:=&clocks.clocks.values[item.index]
        if clock.culled!=item.culled || !item.culled && (!clock.paused || clock.layers>0) {
            clock_mark(dirty,item.index)
        }
        clock.culled=item.culled
        emitter:=&emitters.values[item.row]
        if item.culled && !emitter.destroy_when_done {continue}
        e:=clocks.clocks.entities[item.index]
        more:=core.pool_items(&clocks.layers,clock.layer_group)
        if !item.culled {
            listener,_:=core.get(listeners,e)
            world:=core.at(worlds,item.world)
            emitter_tick(clock,emitter^,listener,world,dt,time,clocks,channels,true)
            for &layer in more {
                emitter_tick(&layer,emitter^,listener,world,dt,time,clocks,channels,false)
            }
        }
        if time.playing && emitter.destroy_when_done && clock.done && core.owned(remotes,e) {
            append(&work.done,e)
        }
    }
    for e in work.done {
        if subtree_done(emitters,clocks,hierarchy,e) {core.destroy(entities,e)}
    }
}

@(private)
Clock_Row :: struct {row,world,index:int,culled:bool}

@(private)
Clock_Work :: struct {
    active:[dynamic]Clock_Row,
    culls:[dynamic]Emitter_Cull,
    done:[dynamic]core.Entity,
}

@(private)
clock_mark :: #force_inline proc "contextless" (dirty:[]u64,index:int) {
    if len(dirty)>0 {dirty[index/64]|=u64(1)<<(uint(index)%64)}
}

// An emitter of an effect that runs at most `most` of its emitters at once,
// and how far it is from the nearest simulation source.
@(private)
Emitter_Cull :: struct {
    particle:base.Asset_Id,
    preset:effect.Particle_Preset,
    most:u16,
    distance:f32,
    entity:core.Entity,
    candidate:int,
}

// Of each effect, the most nearest go on; the others wait. The same ties
// fall the same way on every machine: nearest, then by entity.
@(private)
culls_rank :: proc(work:^Clock_Work) {
    culls:=work.culls[:]
    slice.sort_by(culls,proc(a,b:Emitter_Cull) -> bool {
        if a.particle!=b.particle {return a.particle[0]<b.particle[0] || a.particle[0]==b.particle[0] && a.particle[1]<b.particle[1]}
        if a.preset!=b.preset {return a.preset<b.preset}
        if a.distance!=b.distance {return a.distance<b.distance}
        return a.entity<b.entity
    })
    rank:=0
    for cull,i in culls {
        if i>0 && (cull.particle!=culls[i-1].particle || cull.preset!=culls[i-1].preset) {rank=0}
        if rank>=int(cull.most) {
            work.active[cull.candidate].culled=true
        }
        rank+=1
    }
}

@(private)
clocks_resolve :: proc(clocks:^Particle_Clocks,effects:Clock_Effects,
    overrides:^core.Table(Particle_Override,$A),e:core.Entity,emitter:Particle_Emitter,
) -> ^Emitter_Clock {
    clock:=clock_of(clocks,e)
    if clock==nil {return nil}
    assets:=effects.assets
    inputs:=effect_stamp(effects.cache,assets,emitter.particle,effects.replay)
    // The shaders too: the program of the effect says whether it gives the births.
    key:=emission_key(emitter.particle,row_stamp(overrides,e),inputs,emitter.preset,effects.shaders)
    if clock.resolved!=key {
        clock_load(clocks,clock,assets,emitter,overrides,e,key)
    }
    return clock
}

// Keep the effect and override scratch off the stack of a resolved clock.
@(private)
clock_load :: proc(clocks:^Particle_Clocks,clock:^Emitter_Clock,assets:^host.Assets,
    emitter:Particle_Emitter,overrides:^core.Table(Particle_Override,$A),e:core.Entity,key:u64,
) {
    override,_:=core.get(overrides,e)
    info:=particle_resolve(assets,emitter.particle,&override,emitter.preset)
    clock.emission=emission_of(assets,&info)
    count:=0
    if assets!=nil && emitter.particle!={} {
        if view,ok:=effect_view(assets,emitter.particle);ok {count=len(view.layers)}
    }
    if !core.pool_resize(&clocks.layers,&clock.layer_group,count) {return}
    for &more,layer in core.pool_items(&clocks.layers,clock.layer_group) {
        if layer>=int(clock.layers) {more.last= -max(f64)}
        values:=particle_resolve(assets,emitter.particle,&override,emitter.preset,u8(layer+1))
        more.emission=emission_of(assets,&values)
        clock.emission.span=max(clock.emission.span,more.emission.span)
    }
    clock.layers=u8(count)
    clock.resolved=key
}

@(private)
emitter_tick :: proc(clock:^Emitter_Clock,emitter:Particle_Emitter,listener:Particle_Channel,
    world:core.World_Transform,dt:f32,time:core.Time,clocks:^Particle_Clocks,channels:^Particle_Channels,emits_preview:bool,
) {
    emitting:=time.playing?emitter.active:emitter.preview
    before:=clock.time
    position:=world.transform.position
    // An entity that jumps (core.Jump) comes from elsewhere than where the clock saw it last:
    // its ribbons do not join across the jump.
    if time.playing && clock.placed && linalg.length(world.previous.position-clock.position)>JUMP_DISTANCE {clock.segment+=1}
    emission_step(clock,&clock.emission,emitting,emitter.loop,position,dt)
    if !listener.silent && !clock.paused && channel_key(listener)!=0 {
        if time.playing {
            if channel:=channel_clock(clocks,channel_key(listener));channel!=nil && channel.emitted>0 {
                now:=time.seconds+f64(time.dt)
                clock.last=max(clock.last,clock.time-max(now-channel.latest,0))
                emission_done(clock,&clock.emission,emitting,emitter.loop)
            }
        } else if !time.resimulating && emitting && emits_preview {
            channel_preview(clocks,channels,listener,position,before,clock.time,f64(clock.emission.duration))
        }
    }
    if !time.playing && clock.done && emitter.preview && emitter.loop {clock_restart(clock)}
}

// The emitters of the world that changed to the GPU: what they show, where
// they are and the births of their clocks it did not start yet.
@(step="render",loops="game editor",after="render_sync")
particles_sync :: proc(
    emitters:^core.Table(Particle_Emitter,.Read),overrides:^core.Table(Particle_Override,.Read),
    worlds:^core.Table(core.World_Transform,.Read),hidden:^core.Table(erender.Hidden,.Read),parents:^core.Table(core.Parent,.Read),hierarchy:core.Ref(core.Hierarchy),
    bindings:^core.Table(Particle_Bindings,.Read),meshes:^core.Table(erender.Mesh_Renderer,.Read),drawn:core.Ref(erender.Render_Sync),listeners:^core.Table(Particle_Channel,.Read),grids:^core.Table(Particle_Grid,.Read),volumes:^core.Table(Particle_Volume,.Read),textures:^core.Table(Particle_World_Texture,.Read),
    clocks:core.Ref(Particle_Clocks),stamp:core.Stamp(Particle_Clocks),
    settings:core.Ref(Particle_Settings),sync:^Particle_Sync,
    channels:^Particle_Channels,ui_effects:^UI_Particles,ui_requests:core.Ref(gui.UI_Effects),id:core.World_Id,time:core.Time,frame:core.Frame_Time,
    view:core.View,problems:^core.Problems,app:^host.App,
    winds:^core.Table(volume.Wind,.Read),places:^core.Table(volume.Volume,.Read),gravities:^core.Table(volume.Gravity,.Read),sections:^core.Table(scene.Scene_Reference,.Read),splines:^core.Table(volume.Spline,.Read),
    world_read:core.World_Read,queries:core.Ref(core.World_Queries),
) {
    if sync==nil {return}
    r,a:=app.renderer,app.assets
    pool_drain(&sync.pool,r,id)
    sync.world,sync.world_id=erender.world_key(id),id
    clear(&sync.resources)
    clear(&sync.stage_rows)
    clear(&sync.bone_sources);sync.bones_used=0
    grids_sync(&sync.grids,grids,volumes,textures,worlds,view,problems)
    fields_sync(sync,gravities,winds,{places,worlds,parents,sections,splines},world_read,queries,problems)
    // Stronger fields take particles farther: the boxes of the emitters grow.
    if gravity,wind:=fields_reach(&sync.fields);gravity!=sync.pool.gravity_reach || wind!=sync.pool.wind_reach {
        sync.pool.gravity_reach,sync.pool.wind_reach=gravity,wind
        for at in sync.pool.order[:sync.pool.order_count] {emitter_bounds(&sync.pool,&sync.pool.slots[at])}
    }
    world_textures_keep(sync,app.renderer,id)
    // The seconds the clocks went since the last frame: the ticks of a world that plays, the frame in the editor.
    now:=time.playing?time.seconds:sync.time+f64(max(frame.dt,0))
    dt:=sync.timed?f32(clamp(now-sync.time,0,1)):0
    sync.time,sync.timed=now,true
    channels_sync(sync,channels,clocks.ptr,now,problems)
    asked:[]gui.UI_Effect
    if ui_requests.ptr!=nil {asked=ui_requests.items[:]}
    // The world stands still while its UI plays: its emitters keep their
    // particles as they are and the pool goes with the frames.
    still:=ui_effects!=nil && dt<=0 && len(asked)>0
    if still {dt=clamp(frame.dt,0,1)}
    pooled:=r!=nil && a!=nil
    if pooled {
        capacity:=settings.capacity if settings.capacity>0 else max(sync.grown,CAPACITY)
        wanted:=world_work(sync) || core.count(emitters)>0 || len(asked)>0 || ui_effects!=nil && len(ui_effects.effects)>0
        if !pool_frame(&sync.pool,dt,capacity,erender.max_storage_range(app),still,wanted) {
            core.report(problems,core.NONE,"vfx.capacity","the device takes no pool of %d particles: ask a smaller Particle_Settings.capacity",capacity)
            pooled=false
        } else if sync.pool.refused==capacity && sync.pool.capacity!=capacity {
            core.report(problems,core.NONE,"vfx.capacity","the device takes no pool of %d particles: the world keeps %d; ask a smaller Particle_Settings.capacity",capacity,sync.pool.capacity)
        }
    }
    f:=Sync_Frame{
        ids=core.world_table_read(world_read,core.Id),
        sync=sync,emitters=emitters,overrides=overrides,worlds=worlds,hidden=hidden,parents=parents,bindings=bindings,meshes=meshes,listeners=listeners,
        drawn=drawn.ptr,clocks=clocks.ptr,frame=frame,problems=problems,app=app,id=id,shaders=app.shaders.reloads,pooled=pooled,
        grows=settings.capacity==0,hierarchy=hierarchy,names=core.world_table_read(world_read,core.Name),
    }
    effects_read(sync,a)
    // Restores, resimulation and writes outside particles_tick also advance the storage.
    if stamp.version==nil || stamp.version^!=sync.clock_revision {
        sync.clocks_all=true
        if stamp.version!=nil {sync.clock_revision=stamp.version^}
    }
    sync_gather(&f,hierarchy)
    for e in sync.told {
        if emitter_tell(&f,e) {append(&sync.again,e)}
    }
    grids_release(&sync.grids,&sync.pool)
    if ui_effects!=nil && (len(ui_effects.effects)>0 || len(asked)>0) {
        ui_effects_sync(ui_effects,asked,app.assets,app.renderer,clamp(frame.dt,0,1),f.shaders,sync)
    }
    emitter_infos_prune(&sync.emitter_infos)
    effects_prune(sync)
    if !pooled {return}
    host.assets_commit(a)
    particles_frame(sync,app,settings.max_lights)
    lights_report(problems,app.renderer,&sync.pool)
}

// Reports the lights the particles of a world gave past the most it shows,
// as the finish pass counted them two frames before (particle_finish).
lights_report :: proc(problems:^core.Problems,renderer:^erender.Renderer,pool:^Pool) {
    counted,ok:=erender.counters(renderer,"particles")
    if !ok || counted[2]==0 || !pool.lights {return}
    core.report(problems,core.NONE,"vfx.lights_over","particles gave %d lights and %d are shown (Particle_Settings.max_lights), those of Light layers first: raise max_lights, or give fewer particles a light (Particle_Light.fraction and max_lights)",counted[2]+counted[3],counted[3])
}

// What particles_sync reads to tell the pool of an emitter.
@(private)
Sync_Frame :: struct {
    sync:^Particle_Sync,
    ids:^core.Table(core.Id,.Read),
    emitters:^core.Table(Particle_Emitter,.Read),
    overrides:^core.Table(Particle_Override,.Read),
    worlds:^core.Table(core.World_Transform,.Read),
    hidden:^core.Table(erender.Hidden,.Read),
    parents:^core.Table(core.Parent,.Read),
    bindings:^core.Table(Particle_Bindings,.Read),
    meshes:^core.Table(erender.Mesh_Renderer,.Read),
    listeners:^core.Table(Particle_Channel,.Read),
    drawn:^erender.Render_Sync,
    clocks:^Particle_Clocks,
    frame:core.Frame_Time,
    problems:^core.Problems,
    app:^host.App,
    id:core.World_Id,
    shaders:u64,  // the shader generation of the application
    pooled:bool,  // the world has a pool to put its emitters in
    grows:bool,   // and its size is what they ask
    hierarchy:core.Ref(core.Hierarchy),
    names:^core.Table(core.Name,.Read),
}

// The emitters to tell in this frame (Particle_Sync.told): those whose
// emitter, values, place, hiding, bindings or channel changed, those whose
// clock started births, restarted or paused since, those whose effect reads
// otherwise in the assets, those the last frame left to tell again, and all
// of them when the pool was made again. The pool loses the particles of those
// whose emitter or place went.
@(private)
sync_gather :: proc(f:^Sync_Frame,hierarchy:core.Ref(core.Hierarchy)) {
    sync:=f.sync
    sync.frame+=1
    clear(&sync.told)
    gone :: proc(sync:^Particle_Sync,left:^Emitter_Shown,primary:=true) {
        pool_orphan(&sync.pool,left.desc.id)
        pool_orphan(&sync.pool,left.sub_desc.id)
        if primary {effect_drop(sync,left.particle)}
        shown_drop(left)
    }
    c_emitters:=core.changes(f.emitters,&sync.seen_emitters)
    c_worlds:=core.changes(f.worlds,&sync.seen_worlds)
    at,left:=0,Emitter_Shown{}
    for _ in core.entity_map_left(&sync.shown,f.emitters,c_emitters,&at,&left) {gone(sync,&left)}
    at=0
    for _ in core.entity_map_left(&sync.shown,f.worlds,c_worlds,&at,&left) {gone(sync,&left)}
    for &layer in sync.layers {
        at=0
        for _ in core.entity_map_left(&layer,f.emitters,c_emitters,&at,&left) {gone(sync,&left,false)}
        at=0
        for _ in core.entity_map_left(&layer,f.worlds,c_worlds,&at,&left) {gone(sync,&left,false)}
    }
    for row in core.each_changed(f.emitters,&c_emitters) {
        e:=core.entity_at(f.emitters,row)
        sync_queue(sync,e,shown_of(sync,e))
    }
    for row in core.each_changed(f.worlds,&c_worlds) {sync_queue_entity(sync,core.entity_at(f.worlds,row))}
    gather :: proc(sync:^Particle_Sync,table:^core.Table($T,$A),seen:^core.Seen) {
        c:=core.changes(table,seen)
        for e in c.gone {sync_queue_entity(sync,e)}
        for row in core.each_changed(table,&c) {sync_queue_entity(sync,core.entity_at(table,row))}
    }
    gather(sync,f.overrides,&sync.seen_overrides)
    gather(sync,f.bindings,&sync.seen_bindings)
    gather(sync,f.listeners,&sync.seen_listeners)
    // Hiding, showing or moving under another: what hangs from it.
    subtree :: proc(sync:^Particle_Sync,h:core.Ref(core.Hierarchy),table:^core.Table($T,$A),seen:^core.Seen) {
        c:=core.changes(table,seen)
        for e in c.gone {
            for at:=e;at!=core.NONE;at=core.subtree_next(h,e,at) {sync_queue_entity(sync,at)}
        }
        for row in core.each_changed(table,&c) {
            e:=core.entity_at(table,row)
            for at:=e;at!=core.NONE;at=core.subtree_next(h,e,at) {sync_queue_entity(sync,at)}
        }
    }
    subtree(sync,hierarchy,f.hidden,&sync.seen_hidden)
    subtree(sync,hierarchy,f.parents,&sync.seen_parents)
    // Only a change of clock time ages an analytical window. Several frames
    // can display the same tick, including a stationary editor preview.
    gather_clock :: proc(sync:^Particle_Sync,clocks:^Particle_Clocks,i:int) {
        changed :: proc(c:^Emitter_Clock,shown:^Emitter_Shown,culled:bool) -> bool {
            return shown==nil || c.emitted!=shown.started || c.generation!=shown.generation ||
                culled!=shown.culled || (c.paused || culled)!=shown.paused ||
                shown.desc.stateless && shown.desc.spawns[0].count!=0 && c.time!=shown.sampled
        }
        clock:=&clocks.clocks.values[i]
        e:=clocks.clocks.entities[i]
        shown:=shown_find(sync,e,0)
        if shown==nil || shown.queued==sync.frame {return}
        if changed(clock,shown,clock.culled) {sync_queue(sync,e,shown);return}
        for &secondary,k in core.pool_items(&clocks.layers,clock.layer_group) {
            if changed(&secondary,shown_find(sync,e,k+1),clock.culled) {
                sync_queue(sync,e,shown)
                return
            }
        }
    }
    if clocks:=f.clocks;clocks!=nil {
        if sync.clocks_all {
            for i in 0..<len(clocks.clocks.values) {gather_clock(sync,clocks,i)}
        } else {
            for word,k in sync.clock_dirty {
                for bits:=word;bits!=0;bits&=bits-1 {
                    gather_clock(sync,clocks,k*64+int(intrinsics.count_trailing_zeros(bits)))
                }
            }
        }
    }
    clear(&sync.clock_dirty)
    sync.clocks_all=false
    revision:=f.app.assets.revision if f.app.assets!=nil else 0
    reloaded:=f.shaders!=sync.shaders
    if revision!=sync.revision || reloaded {
        if revision!=sync.revision {rig_metas_clear(&sync.rig_metas)}
        sync.revision,sync.shaders=revision,f.shaders
        for &shown,i in sync.shown.values {
            if reloaded || shown.inputs!=sync.effects[shown.particle].inputs {
                sync_queue(sync,sync.shown.entities[i],&shown)
            }
        }
    }
    for e in sync.again {sync_queue_entity(sync,e)}
    clear(&sync.again)
    // A pool made again holds none of them.
    if !f.pooled {
        sync.pool_made=0
    } else if sync.pool_made!=sync.pool.made_count {
        sync.pool_made=sync.pool.made_count
        for &shown,i in sync.shown.values {sync_queue(sync,sync.shown.entities[i],&shown)}
    }
}

// An emitter is told in this frame, once.
@(private)
sync_queue :: proc(sync:^Particle_Sync,e:core.Entity,shown:^Emitter_Shown) {
    if shown==nil || shown.queued==sync.frame {return}
    if _,error:=append(&sync.told,e);error==nil {shown.queued=sync.frame}
}

// The emitter at e, if the GPU was told of it, is told in this frame.
@(private)
sync_queue_entity :: proc(sync:^Particle_Sync,e:core.Entity) {sync_queue(sync,e,core.entity_map_get(&sync.shown,e))}

// Tells the pool what an emitter is now: what it shows, resolved again when
// its effect, the values of its entity or the shaders changed, where it is,
// and the births its clock started since. True when the next frame tells it
// again: it is not resolved yet, it is drawn between two places, the pool had
// no room for it, or its frames give something every time (its program, its
// resources or stages, or the births of its channel).
@(private)
emitter_tell :: proc(f:^Sync_Frame,e:core.Entity) -> (again:bool) {
    sync:=f.sync
    shown:=core.entity_map_get(&sync.shown,e)
    if shown==nil {return}
    emitter,on:=core.get(f.emitters,e)
    world,placed:=core.get(f.worlds,e)
    if !on || !placed {return}
    inputs:=effect_stamp(&sync.effects,f.app.assets,emitter.particle)
    if shown.particle!=emitter.particle {
        effect_drop(sync,shown.particle)
        if stamp:=&sync.effects[emitter.particle];stamp!=nil {stamp.users+=1}
        shown.particle=emitter.particle
    }
    shown.inputs=inputs
    key:=emission_key(emitter.particle,row_stamp(f.overrides,e),inputs,emitter.preset,f.shaders)
    if !emitter.loop {key=base.hash_combine(key,1)|1} // it may hold fewer
    count:=int(shown.layer_count)
    load:=shown.resolved!=key
    for i in 0..<min(count,len(sync.layers)) {
        entry:=core.entity_map_get(&sync.layers[i],e)
        load||=entry==nil || entry.resolved!=key
    }
    if load {
        count=0
        if a:=f.app.assets;a!=nil && emitter.particle!={} {
            if view,ok:=effect_view(a,emitter.particle);ok {count=len(view.layers)}
        }
        if count>len(sync.layers) && resize(&sync.layers,count)!=nil {return true}
        for i in count..<len(sync.layers) {
            if gone:=core.entity_map_get(&sync.layers[i],e);gone!=nil {
                pool_orphan(&sync.pool,gone.desc.id)
                pool_orphan(&sync.pool,gone.sub_desc.id)
                shown_drop(gone)
                core.entity_map_remove(&sync.layers[i],e)
            }
        }
        shown.layer_count=u8(count)
    }
    primary:=clock_find(f.clocks,e)
    culled:=primary!=nil && primary.culled
    more:[]Emitter_Clock
    if primary!=nil {more=core.pool_items(&f.clocks.layers,primary.layer_group)}
    layer_tell(f,e,emitter,&world,shown,key,0,&again,primary,culled)
    for i in 0..<count {
        entry:=core.entity_map_get(&sync.layers[i],e)
        if entry==nil {
            if entry,_=core.entity_map_put(&sync.layers[i],e,Emitter_Shown{});entry==nil {again=true;continue}
        }
        clock:=&more[i] if i<len(more) else nil
        layer_tell(f,e,emitter,&world,entry,key,i+1,&again,clock,culled)
    }
    return
}

@(private)
layer_tell :: proc(f:^Sync_Frame,e:core.Entity,emitter:Particle_Emitter,world:^core.World_Transform,
    shown:^Emitter_Shown,key:u64,layer:int,again:^bool,clock:^Emitter_Clock,culled:bool,
) {
    sync,a,r:=f.sync,f.app.assets,f.app.renderer
    if shown.resolved!=key {
        sub:=shown.sub_desc.id
        override,_:=core.get(f.overrides,e)
        id:=layer_id(e,layer)
        ready:=shown_resolve(shown,sync,a,r,emitter.particle,&override,
            {id,sub_id(core.Entity(id))},&shown.needs,nil,emitter.preset,layer=u8(layer),loops=emitter.loop)
        shown.resolved=key if ready else 0
        shown.desc.owner,shown.sub_desc.owner=e,e
        // Reopening a scene changes the handles that own the pool slots.
        // The saved identity keeps births repeatable across those generations.
        if saved:=core.id_of(f.ids,e);saved!=0 {
            seed:=layer_id(core.Entity(saved),layer)
            shown.desc.seed_id=seed
            shown.sub_desc.seed_id=sub_id(core.Entity(seed))
        }
        shown.desc.look,shown.sub_desc.look=key,key
        if sub!=0 && shown.sub_desc.id!=sub {pool_remove(&sync.pool,sub)}
        if shown.desc.spec==nil {again^=true;return}
        shown.every=shown.desc.program.id!=0 || shown.desc.info.shape==.Surface ||
            shown.needs.resources[0].kind!=.None || shown.needs.stages[0].kind!=.None
    }
    pose:=erender.drawn_transform(world^,f.frame)
    if !shown.placed {pose=world.transform}
    transform:=mm.transform_matrix(pose)
    desc:=&shown.desc
    desc.birth_limit=0
    restarted:=clock!=nil && clock.generation!=shown.generation
    if clock!=nil {
        if restarted {
            shown.generation=clock.generation
            shown.started=max(shown.started,clock.first)
            shown.moved_in_generation=false
        }
        if clock.emitted<shown.started {shown.started=clock.emitted}
        shown.sampled=clock.time
        shown.paused,shown.culled=clock.paused || culled,culled
        if clock.emission.program_births {desc.birth_limit=f32(clock.program_until)}
    }
    previous:=shown.transform if shown.placed && !restarted else transform
    shown.moved_in_generation||=previous!=transform || world.previous!=world.transform
    shown.transform,shown.placed=transform,true
    listener,listens:=core.get(f.listeners,e)
    listens&&=!listener.silent
    desc.transform,desc.previous=transform,previous
    emitter_schedule(desc,clock,sync,listens,shown.moved_in_generation,&shown.started)
    again^||=shown.resolved==0 || world.previous!=world.transform || shown.every || listens
    if !f.pooled {return}
    if erender.is_hidden(f.hidden,f.parents,e) {
        pool_remove(&sync.pool,shown.desc.id)
        pool_remove(&sync.pool,shown.sub_desc.id)
        return
    }
    desc.resources,desc.stages,desc.births=0,0,{}
    if shown.desc.info.shape==.Surface || shown.needs.resources[0].kind!=.None || shown.needs.stages[0].kind!=.None {
        bound,_:=core.get(f.bindings,e)
        emitter_copy:=emitter
        rows:=emitter_resources(sync,shown,&emitter_copy,&bound,e,host.extras_instances(&f.app.extras),f.drawn,f.meshes,f.worlds,f.id,f.frame,a,r,f.problems,f.hierarchy,f.names)
        desc.resources=u32(len(sync.resources))+1
        append(&sync.resources,..rows[:])
    }
    desc.stages=emitter_stages(sync,&shown.needs,desc.resources,desc.id,e,f.problems)
    if listens {desc.births.x,desc.births.y=channel_region(sync,channel_key(listener))}
    desc.external_positions=listens
    desc.paused,desc.culled,desc.generation=shown.paused,shown.culled,shown.generation
    fits:=true
    if shown.sub_desc.id!=0 {
        sub:=&shown.sub_desc
        sub.transform,sub.previous=transform,previous
        sub.external_positions=true
        sub.paused,sub.culled,sub.generation=shown.paused,shown.culled,shown.generation
        fits=pool_put(&sync.pool,sub)
    }
    fits=pool_put(&sync.pool,desc) && fits
    if !fits && f.grows && pool_grow(sync,erender.max_storage_range(f.app),shown) {again^=true;return}
    if !fits {
        core.report(f.problems,e,"vfx.capacity","this emitter found no room among the %d particles and %d emitters of the world: ask a larger Particle_Settings.capacity, or fewer max_particles of its effect",sync.pool.capacity,EMITTER_CAPACITY)
        again^=true
    }
}

// Asks the next frame for a pool with room for what an emitter found none of,
// as a power of two. False when the room it lacks is not of particles, or the
// device takes no larger one. The pool made again starts without particles.
@(private)
pool_grow :: proc(sync:^Particle_Sync,max_bytes:u64,shown:^Emitter_Shown) -> bool {
    pool:=&sync.pool
    if pool.order_count>=EMITTER_CAPACITY {return false}
    need:=u64(sync.grown)>u64(pool.capacity)?u64(sync.grown):u64(pool.capacity)+1
    need=max(need,u64(shown.desc.capacity)+u64(shown.sub_desc.capacity))
    for at in pool.order[:pool.order_count] {need=max(need,u64(pool.slots[at].offset)+u64(pool.slots[at].capacity)+u64(shown.desc.capacity))}
    if need>1<<24 {return false}
    grown:=u32(1)<<uint(math.ceil(math.log2(f64(need))))
    if grown==pool.refused || pool_data_bytes(grown)>min(max_bytes,u64(max(u32))) {return false}
    sync.grown=max(sync.grown,grown)
    return true
}

// A world that goes takes its particles with it.
@(step="release")
particles_release :: proc(sync:^Particle_Sync,id:core.World_Id,renderer:^erender.Renderer) {
    if sync==nil {return}
    if renderer!=nil {
        pool_release(renderer,id,&sync.pool)
        erender.buffer_release(renderer,id,world_buffer(sync).name)
        for &texture in sync.world_texture_handles {erender.texture_remove(renderer,texture);texture=0}
    }
    pool_free(&sync.pool)
    surfaces_free(&sync.surfaces)
    grids_free(&sync.grids)
}

// The births of a clock from started on, for the GPU: how old each is at
// the time of the clock. started goes to what the clock emitted. Births the
// clock no longer keeps are not started.
@(private)
births_since :: proc(clock:^Emitter_Clock,started:^u64) -> (spawns:[SPAWNS]Particle_Spawn) {
    count:=0
    for b in clock.births[:clock.birth_count] {
        end:=b.first+u64(b.count)
        if end<=started^ {continue}
        // A group started in part: from its next whole instant.
        per:=u64(max(b.per,1))
        skip:=started^>b.first?(started^-b.first+per-1)/per*per:0
        if skip>=u64(b.count) {continue}
        instant:=f64(skip/per)*f64(b.spacing)
        spawns[count]={
            count=u32(u64(b.count)-skip),per=b.per,birth=u32(b.first+skip),
            age=f32(max(clock.time-(b.time+instant),0)),spacing=b.spacing,ribbon=b.segment,
        }
        count+=1
    }
    started^=clock.emitted
    return
}

// The values, the sub effect and the programs an emitter shows, and what the
// GPU is told of them; ids: of its emitter and of that of its sub effect.
// Retry while a named asset or the triangles of a mesh are missing.
@(private)
shown_resolve :: proc(shown:^Emitter_Shown,sync:^Particle_Sync,a:^host.Assets,
    renderer:^erender.Renderer,particle:base.Asset_Id,override:^Particle_Override,ids:[2]u64,
    needs:^Program_Needs,values:^effect.Particle_Info=nil,preset:=effect.Particle_Preset.Default,
    view:erender.Texture_Handle=0,layer:u8=0,loops:=true,
) -> bool {
    spec,sub_spec:Emitter_Info
    if values!=nil {spec.info=values^} else {spec.info=particle_resolve(a,particle,override,preset,layer)}
    resolved_needs:Program_Needs
    problem:=particle_program(a,particle,&spec.info,override,&spec.program,&resolved_needs,layer)
    emitter_look_for_view(&spec.info,view)
    desc,ready:=emitter_desc(&spec,a,renderer,ids[0],view,loops)
    if a!=nil {desc.outline=outline_of(sync,a,&spec.info)}
    if a==nil && particle!={} {ready=false}
    sub:Emitter_Desc
    if spec.info.trigger!=.None && spec.info.sub_particle!={} {
        sub_spec.info=particle_resolve(a,spec.info.sub_particle,nil)
        if sub_problem:=particle_program(a,spec.info.sub_particle,&sub_spec.info,nil,&sub_spec.program);
           problem=="" {problem=sub_problem}
        emitter_look_for_view(&sub_spec.info,view)
        sub_desc,sub_ready:=emitter_desc(&sub_spec,a,renderer,ids[1],view)
        if a!=nil {sub_desc.outline=outline_of(sync,a,&sub_spec.info)}
        sub=sub_desc
        events:=u64(desc.capacity)*u64(spec.info.sub_count)
        if spec.info.trigger==.Trail {
            life:=max(sub.info.lifetime[0],sub.info.lifetime[1],0)
            events*=u64(min(math.ceil(f32(TRAILS_PER_SECOND)*life),1<<16))
        }
        sub.capacity+=u32(min(events,1<<16))
        desc.event_target=sub.id
        sub.stateful_reason=.Sub_Emitter
        ready&&=sub_ready
        sub.spec=emitter_info_intern(&sync.emitter_infos,&sub_spec)
        if sub.spec==nil {return false}
    }
    // Values of its own change in place, frame after frame; those of an effect are shared.
    if override!=nil && override.count>0 && override_reaches(override,layer) {
        desc.spec=emitter_info_own(shown.desc.spec,&spec)
    } else {
        desc.spec=emitter_info_intern(&sync.emitter_infos,&spec)
    }
    if desc.spec==nil {emitter_info_drop(sub.spec);return false}
    desc.stateless=shown.desc.stateless
    shown_drop(shown)
    shown.desc=desc
    shown.sub_desc=sub
    if needs!=nil {needs^=resolved_needs}
    base.text_set(shown.problem[:],problem)
    return ready
}

@(private)
emitter_look_for_view :: proc(info:^effect.Particle_Info,view:erender.Texture_Handle) {
    if view!=0 {
        info.lit,info.emission_mode,info.collision,info.soft=false,.Relative,.None,0
    }
}

// Metres between where the clock of an emitter saw it last and where its entity says it
// was before this tick past which it jumped.
JUMP_DISTANCE :: f32(1e-3)

// The id the pool knows a layer of the emitter of an entity by (0 the primary).
layer_id :: proc "contextless" (e:core.Entity,layer:int) -> u64 {
    return u64(e) if layer==0 else base.hash_combine(u64(e),u64(layer)+0x706172746c617965)
}

// What the renderer was told of a layer of the emitter at e; nil for none.
shown_find :: proc(sync:^Particle_Sync,e:core.Entity,layer:int) -> ^Emitter_Shown {
    if layer==0 {return core.entity_map_get(&sync.shown,e)}
    if layer<0 || layer>len(sync.layers) {return nil}
    return core.entity_map_get(&sync.layers[layer-1],e)
}

// Whether a resource the emitter of shown reads in this frame has no source:
// the surface of its Surface shape, or one its program declares, bound to
// nothing there is.
resource_missing :: proc(sync:^Particle_Sync,shown:^Emitter_Shown) -> bool {
    if shown==nil || shown.desc.spec==nil {return false}
    first:=int(shown.desc.resources)-1
    surface:=shown.desc.info.shape==.Surface
    needed:=surface || shown.needs.resources[0].kind!=.None
    if !needed {return false}
    if first<0 || first+RESOURCE_ROWS>len(sync.resources) {return true}
    rows:=sync.resources[first:][:RESOURCE_ROWS]
    if surface && rows[0].kind==.None {return true}
    for need,at in shown.needs.resources {
        if need.kind!=.None && rows[1+at].kind==.None {return true}
    }
    return false
}

// The GPU names the emitter of the sub particle of an entity with this id.
@(private)
sub_id :: proc "contextless" (e:core.Entity) -> u64 {return base.hash_combine(u64(e),0x7375625f70617274)}

// What the GPU is told of an effect at an emitter, but for what each frame
// gives. A self-contained preset needs no asset catalog.
@(private)
emitter_desc :: proc(spec:^Emitter_Info,a:^host.Assets,renderer:^erender.Renderer,id:u64,view:erender.Texture_Handle,loops:=true) -> (d:Emitter_Desc,ready:bool) {
    d.spec,d.id,d.view,ready=spec,id,view,true
    m:=&d.info
    d.capacity=emitter_capacity(m,loops)
    if a==nil {
        return d,m.render!=.Mesh && m.material=={} && m.flipbook_motion=={} &&
            m.program[0]==0 && m.sub_particle=={}
    }
    d.material=erender.Material_Handle(m.material!={}?host.assets_material_row(a,m.material):0)
    // The flipbook moves along its motion only once that is on the GPU.
    if m.flipbook_motion!={} && m.render!=.Mesh && m.render!=.Light {
        motion:=host.assets_texture_image(a,m.flipbook_motion)
        if motion==nil {ready=false} else if !motion.failed {d.motion=motion.handle}
    }
    if m.render==.Mesh {
        // A material that blends or adds draws its meshes over the lit scene, as a sprite.
        covers:=false
        if found:=host.assets_material(a,m.material);found!=nil {
            d.blended=asset.alpha_blended(found.info.alpha_mode)
            covers=found.info.alpha_mode==.Blend
        }
        // Each mesh of the effect with its weight; none: the cube.
        handles:[effect.PARTICLE_MESHES]erender.Mesh_Handle
        weights:[effect.PARTICLE_MESHES]f32
        count:=0
        opaque,blended:=false,false
        for id,c in m.meshes {
            if id=={} {continue}
            entry:=host.assets_mesh(a,id)
            if entry==nil {ready=false;continue}
            handles[count],weights[count]=entry.handle,m.mesh_weights[c]
            count+=1
            if m.material!={} {continue}
            opaque||=entry.slot_count==0
            for material in entry.slot_materials[:entry.slot_count] {
                row:=host.assets_material(a,material)
                alpha:=row!=nil && asset.alpha_blended(row.info.alpha_mode)
                opaque||=!alpha
                blended||=alpha
                covers||=alpha && row.info.alpha_mode==.Blend
            }
        }
        if count==0 && ready {
            if cube:=host.assets_shape(a,.Cube);cube!=nil {handles[0],weights[0],count=cube.handle,1,1}
        }
        if m.material=={} {d.blended,d.mixed=blended && !opaque,blended && opaque}
        // What it covers says whether its order shows; several meshes are drawn each on its own.
        if m.sort==.Auto && d.blended && covers && count<=1 && effect.particle_overlaps(m) {m.sort=.On}
        ready=mesh_choices(&d,renderer,handles[:count],weights[:count]) && ready
        ready||=renderer==nil
    }
    return
}

// The meshes Mesh particles show, with their weights added up to 1 (all 0:
// each as often). False while one of the meshes is not on the GPU yet.
mesh_choices :: proc(d:^Emitter_Desc,renderer:^erender.Renderer,handles:[]erender.Mesh_Handle,weights:[]f32) -> bool {
    d.meshes,d.mesh_count={},0
    total:f32
    for w in weights {total+=max(w,0)}
    ready:=true
    for handle,c in handles[:min(len(handles),effect.PARTICLE_MESHES)] {
        choice:=&d.meshes[c]
        _,drawable:=erender.mesh_primitive_count(renderer,handle)
        ready&&=drawable
        share:=max(weights[c],0)/total if total>0 else 1/f32(len(handles))
        choice^={handle=handle,weight=share+(d.meshes[c-1].weight if c>0 else 0)}
        d.mesh_count+=1
        if lo,hi,ok:=erender.mesh_bounds(renderer,handle);ok {
            extent:[3]f32
            for axis in 0..<3 {extent[axis]=max(abs(lo[axis]),abs(hi[axis]))}
            d.mesh_extent=max(d.mesh_extent,linalg.length(extent))
        }
    }
    if d.mesh_count>0 {d.meshes[d.mesh_count-1].weight=1}
    return ready
}

Particle_State :: enum u8 {
    Idle,     // it does not emit and has nothing alive
    Playing,  // it emits
    Paused,
    Finishing,// it emits no more; particles are alive
    Done,
    Culled,   // it waits, its particles as they are and not drawn: farther than the cull_distance of its effect from every simulation source, or past the max_instances nearest of it
}

// Where an emitter of the world is: what particles_tick says of its clock.
Particle_Status :: struct {
    state:Particle_State,
    time:f64,       // seconds of its generation
    generation:u32,
    emitted:u64,    // births since it began
    layers:u8,      // of its effect, the primary one among them
    alive:bool,     // it started a particle within the life of its longest one, or its program starts them now: some show
}

// The status of the emitter at e, of the layer it names (0 the primary); of
// every layer at once without one: playing while one plays, finishing while
// one finishes, done once all are, with the births of all and the seconds
// and the generation of the primary. False when it has no clock yet, or its
// effect not that layer.
status :: proc(clocks:^Particle_Clocks,emitter:Particle_Emitter,e:core.Entity,layer:=-1) -> (s:Particle_Status,ok:bool) {
    primary:=clock_find(clocks,e)
    if primary==nil {return}
    if layer>=0 {
        clock:=clock_find(clocks,e,layer)
        if clock==nil || layer>int(primary.layers) {return}
        s=clock_status(clocks,emitter,clock,primary.culled)
        s.layers=primary.layers+1
        return s,true
    }
    s=clock_status(clocks,emitter,primary,primary.culled)
    s.layers=primary.layers+1
    if s.state==.Paused || s.state==.Culled {return s,true}
    RANK :: [Particle_State]int{.Done=0,.Idle=1,.Finishing=2,.Playing=3,.Paused=4,.Culled=4}
    rank:=RANK
    for at in 1..=int(primary.layers) {
        clock:=clock_find(clocks,e,at)
        if clock==nil {continue}
        each:=clock_status(clocks,emitter,clock,false)
        s.emitted+=each.emitted
        s.alive||=each.alive
        if rank[each.state]>rank[s.state] {s.state=each.state}
    }
    return s,true
}

@(private)
clock_status :: proc(clocks:^Particle_Clocks,emitter:Particle_Emitter,clock:^Emitter_Clock,culled:bool) -> (s:Particle_Status) {
    s={time=clock.time,generation=clock.generation,emitted=clock.emitted}
    s.alive=clock.emitted>clock.first && clock.time-clock.last<f64(clock.emission.longest) || clock.time<clock.program_until
    emitting:=clocks.playing?emitter.active:emitter.preview
    over:=!emitter.loop && clock.time>=f64(clock.emission.duration) || !emitting
    switch {
    case clock.paused: s.state=.Paused
    case culled: s.state=.Culled
    case clock.done: s.state=.Done
    case emitting && !over: s.state=.Playing
    case clock.time-clock.last<f64(clock.emission.tail): s.state=.Finishing
    case: s.state=.Idle
    }
    return
}

// Whether every emitter at e or under it is done.
@(private)
subtree_done :: proc(emitters:^core.Table(Particle_Emitter,$A),clocks:^Particle_Clocks,hierarchy:core.Ref(core.Hierarchy),root:core.Entity) -> bool {
    for e:=root;e!=core.NONE;e=core.subtree_next(hierarchy,root,e) {
        if !core.has(emitters,e) {continue}
        primary:=clock_find(clocks,e)
        if primary==nil || !primary.done {return false}
        for &layer in core.pool_items(&clocks.layers,primary.layer_group) {
            if !layer.done {return false}
        }
    }
    return true
}

// The clock of an emitter, if it has one.
clock_find :: proc(clocks:^Particle_Clocks,e:core.Entity,layer:=0) -> ^Emitter_Clock {
    if clocks==nil || layer<0 {return nil}
    primary:=core.entity_map_get(&clocks.clocks,e)
    if primary==nil || layer==0 {return primary}
    more:=core.pool_items(&clocks.layers,primary.layer_group)
    return &more[layer-1] if layer<=len(more) else nil
}

@(private)
clock_of :: proc(clocks:^Particle_Clocks,e:core.Entity) -> ^Emitter_Clock {
    if clock:=clock_find(clocks,e);clock!=nil {return clock}
    clock,_:=core.entity_map_put(&clocks.clocks,e,Emitter_Clock{last=-max(f64)})
    return clock
}

// What the renderer was told of an emitter; new for an entity it was told
// nothing of. nil without memory for it.
@(private)
shown_of :: proc(sync:^Particle_Sync,e:core.Entity) -> ^Emitter_Shown {
    if shown:=core.entity_map_get(&sync.shown,e);shown!=nil {return shown}
    shown,_:=core.entity_map_put(&sync.shown,e,Emitter_Shown{})
    return shown
}

