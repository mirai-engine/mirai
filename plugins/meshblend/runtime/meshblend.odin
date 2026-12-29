package meshblend

import "core:math"
import "core:mem"
import "core:slice"
import "mirai:core"
import render "mirai:engine/render"
import sh "shaders"

@(component,description="Blends lit color at mesh contacts. Descendants inherit the nearest marker.")
Mesh_Blend :: struct {
    width:f32 `mirai:"min=0,unit=m"`, // how far from the seam the surfaces blend
    enabled:bool,
}

MESH_BLEND_DEFAULT :: Mesh_Blend{width=0.15,enabled=true}

@(storage,life="setting")
Mesh_Blend_Settings :: struct {
    noise:f32 `mirai:"min=0,max=1"`,          // how much the blend breaks up along the seam
    noise_scale:f32 `mirai:"min=0.1,max=16"`, // of the noise, as a part of the width
    min_pixels:f32 `mirai:"min=0,max=64,unit=px,advanced"`, // pixels at 1080p
    max_widen:f32 `mirai:"min=1,max=8,advanced"`,           // limit on widening at distance
}

MESH_BLEND_SETTINGS_DEFAULT :: Mesh_Blend_Settings{noise=0.25,noise_scale=1,min_pixels=4,max_widen=3}

@(private)
Gpu_Params :: sh.Mesh_Blend_Params
@(private)
Blend_Value :: sh.Blend_Value

@(private)
params_of :: proc(settings:Mesh_Blend_Settings) -> Gpu_Params {
    pick :: proc(value,fallback,low,high:f32) -> f32 {
        return clamp(fallback if math.is_nan(value) || math.is_inf(value) else value,low,high)
    }
    d:=MESH_BLEND_SETTINGS_DEFAULT
    return {
        noise=pick(settings.noise,d.noise,0,1),
        noise_scale=pick(settings.noise_scale,d.noise_scale,0.1,16),
        min_pixels=pick(settings.min_pixels,d.min_pixels,0,64),
        max_widen=pick(settings.max_widen,d.max_widen,1,8),
    }
}

VALUES_BUFFER :: "mesh blend values"
VALUES_UPLOAD :: 1<<20 // maximum bytes of values per view
TILES_BUFFER :: "mesh blend tiles"
SURFACES_BUFFER :: "mesh blend surfaces"
TILE :: 8          // pixels a side of a tile
SEARCH_ROW :: 256  // tiles in a row of groups of the search (mesh_blend.slang)
ARGS_WORDS :: 4    // x, y, z for both indirect dispatches, then active tile count

// Dispatch arguments followed by per-tile reach, horizontal dilation and active list.
@(private)
tiles_desc :: proc(capacity:u64) -> render.Buffer_Desc {
    return {name=TILES_BUFFER,size=(ARGS_WORDS+3*capacity)*4}
}

// The blended surfaces of the tiles of the list, two words a pixel.
@(private)
surfaces_desc :: proc(capacity:u64) -> render.Buffer_Desc {
    return {name=SURFACES_BUFFER,size=capacity*TILE*TILE*8}
}

@(storage,life="world_host")
Mesh_Blend_Runtime :: struct {
    values:[dynamic]Blend_Value, // by entity index, including generated instances
    seen:[8]u64,
    world:core.World_Id,
    widest:f32,
    written:int,
    tiles:u64, // capacity of the largest view
    pipelines:[3]render.Pipeline,
    params:Gpu_Params,
}

mesh_blend_runtime_free :: proc(state:^Mesh_Blend_Runtime) {
    delete(state.values)
    state^={}
}

@(step="release")
mesh_blend_release :: proc(state:^Mesh_Blend_Runtime,id:core.World_Id,renderer:^render.Renderer) {
    if state==nil || renderer==nil {return}
    for name in ([]string{VALUES_BUFFER,TILES_BUFFER,SURFACES_BUFFER}) {render.buffer_release(renderer,id,name)}
}

@(private)
owner_of :: proc(
    blends:^core.Table(Mesh_Blend,$A),parents:^core.Table(core.Parent,$B),
    ids:^core.Table(core.Id,$C),entity:core.Entity,
) -> (owner,group:core.Entity) {
    at:=entity
    author:=core.NONE
    for _ in 0..=core.count(parents) {
        if author==core.NONE && core.has(ids,at) {author=at}
        if core.has(blends,at) {return at,author if author!=core.NONE else at}
        parent,known:=core.get(parents,at)
        if !known || parent.entity==core.NONE {return}
        at=parent.entity
    }
    return
}

// The values of an entity under a Mesh_Blend: the group is the entity that
// authored it, so the pieces of one model, the chunks of one terrain or the
// instances of a batch do not blend with each other.
@(private)
value_of :: proc(marker:Mesh_Blend,group:core.Entity) -> (value:Blend_Value) {
    value.group=u32(core.entity_index(group))
    if marker.enabled && marker.width>0 && !math.is_inf(marker.width) {value.width=marker.width}
    return
}

// The values of an entity: those of the Mesh_Blend it is under, with the
// group of its author. False when no Mesh_Blend is over it.
@(private)
entity_value :: proc(
    blends:^core.Table(Mesh_Blend,$A),parents:^core.Table(core.Parent,$B),
    ids:^core.Table(core.Id,$C),entity:core.Entity,
) -> (value:Blend_Value,under:bool) {
    owner,group:=owner_of(blends,parents,ids,entity)
    if owner==core.NONE {return}
    return value_of(core.get(blends,owner) or_else {},group),true
}

@(step="render",loops="game editor",after="render_sync",requires="Mesh_Blend")
mesh_blend_render :: proc(
    state:^Mesh_Blend_Runtime,id:core.World_Id,renderer:^render.Renderer,allocator:mem.Allocator,
    blends:^core.Table(Mesh_Blend,.Read),parents:^core.Table(core.Parent,.Read),
    ids:^core.Table(core.Id,.Read),settings:Mesh_Blend_Settings,problems:^core.Problems,
) {
    if state==nil || renderer==nil {return}
    if core.count(blends)==0 {
        mesh_blend_release(state,id,renderer)
        mesh_blend_runtime_free(state)
        return
    }
    seen:=[8]u64{core.layout(blends),core.version(blends),core.layout(parents),core.version(parents),
        core.layout(ids),render.instance_revision(renderer),u64(render.instance_count(renderer)),
        render.batches_revision(renderer)}
    if seen!=state.seen || id!=state.world {
        state.world=id
        state.values.allocator=allocator
        if !values_give(state,renderer,blends,parents,ids) {
            state.seen={}
            core.report(problems,core.NONE,"meshblend.memory",
                        "Out of memory for mesh blend widths. Free memory to retry.")
            return
        }
        state.seen=seen
        state.written=0
    }
    if state.widest<=0 {return}
    shaders:=[3]string{"mesh_blend_tiles","mesh_blend","mesh_blend_apply"}
    for &pipeline,i in state.pipelines {
        pipeline=render.stage_pipeline(renderer,{stage=.Lit,shader=shaders[i],name=shaders[i]})
    }
    if slice.contains(state.pipelines[:],0) {return}
    state.params=params_of(settings)
    state.params.values=u32(len(state.values))
    state.params.widest=state.widest
    if !render.frame_node(renderer,{stage=.Lit,name="mesh blend",record=mesh_blend_record,user=state,
        uses={{resource=.Visibility},{resource=.Opaque_Depth},{resource=.Image,access=.Write}}}) {
        core.report(problems,core.NONE,"meshblend.node",
                    "Mesh blending has no frame node. Reduce the number of render extensions.")
    }
}

@(private)
values_give :: proc(
    state:^Mesh_Blend_Runtime,renderer:^render.Renderer,blends:^core.Table(Mesh_Blend,$A),
    parents:^core.Table(core.Parent,$B),ids:^core.Table(core.Id,$C),
) -> bool {
    clear(&state.values)
    state.widest=0
    key:=render.world_key(state.world)
    count:=render.instance_count(renderer)
    for i in 0..<count+render.batch_records(renderer) {
        object:u64
        if i<count {
            object=render.instance_object(renderer,i)
        } else {
            info,ok:=render.batch_info(renderer,i-count)
            if !ok || info.world!=key {continue}
            object=info.desc.object_id
        }
        entity:=core.Entity(object)
        value,under:=entity_value(blends,parents,ids,entity)
        if !under {continue}
        if i<count {render.instance_alone(renderer,i)} // the image names it by its own object
        at:=core.entity_index(entity)
        if at>=cap(state.values) && reserve(&state.values,max(at+1,2*cap(state.values),64))!=nil {return false}
        if at>=len(state.values) && resize(&state.values,at+1)!=nil {return false}
        state.values[at]=value
        state.widest=max(state.widest,value.width)
    }
    return true
}

@(private)
mesh_blend_record :: proc(pass:^render.Pass,user:rawptr) {
    state:=cast(^Mesh_Blend_Runtime)user
    // With glass, Lit runs twice. Only the first invocation sees the opaque image.
    if pass.glass==.Front || pass.world!=render.world_key(state.world) {return}
    if !render.pass_resource(pass,sh.SLOT_MESH_BLEND_VISIBLE,.Visibility) ||
       !render.pass_resource(pass,sh.SLOT_MESH_BLEND_OPAQUE_DEPTH,.Opaque_Depth) ||
       !render.pass_resource(pass,sh.SLOT_MESH_BLEND_IMAGE_IN,.Image) {return}

    values:=render.Buffer_Desc{name=VALUES_BUFFER,size=u64(cap(state.values)*size_of(Blend_Value))}
    ok,made:=render.pass_buffer(pass,sh.SLOT_MESH_BLEND_VALUES,values)
    if !ok {return}
    if made {state.written=0}
    if count:=len(state.values);state.written<count {
        n:=min(count-state.written,VALUES_UPLOAD/size_of(Blend_Value))
        if !render.pass_buffer_write(pass,values,u64(state.written*size_of(Blend_Value)),
                                     &state.values[state.written],n*size_of(Blend_Value)) {return}
        state.written+=n
        if state.written<count {return}
    }
    x,y:=(pass.width+TILE-1)/TILE,(pass.height+TILE-1)/TILE
    // Reserve at target size so a change in dynamic resolution needs no allocation.
    state.tiles=max(state.tiles,u64((pass.target_width+TILE-1)/TILE)*u64((pass.target_height+TILE-1)/TILE))
    tiles:=tiles_desc(state.tiles)
    if ok,_:=render.pass_buffer(pass,sh.SLOT_MESH_BLEND_TILES,tiles);!ok {return}
    if ok,_:=render.pass_buffer(pass,sh.SLOT_MESH_BLEND_SURFACES,surfaces_desc(state.tiles));!ok {return}
    args:=[ARGS_WORDS]u32{SEARCH_ROW,0,1,0}
    if !render.pass_buffer_write(pass,tiles,0,&args,size_of(args)) {return}
    params:=state.params
    params.tiles_x,params.tiles_y,params.capacity=x,y,u32(state.tiles)
    render.pass_timestamp(pass,"mesh blend tiles")
    render.pass_pipeline(pass,state.pipelines[0])
    for step in u32(0)..<3 {
        params.step=step
        if !sh.mesh_blend_tiles_params(pass,params) {return}
        if step==0 {
            render.pass_dispatch(pass,x,y)
        } else {
            render.pass_dispatch(pass,(x+TILE-1)/TILE,(y+TILE-1)/TILE)
        }
    }
    // All stages keep the same bindings. Only the final dispatch writes the image.
    for pipeline,i in state.pipelines[1:] {
        render.pass_timestamp(pass,"mesh blend" if i==0 else "mesh blend apply")
        render.pass_pipeline(pass,pipeline)
        render.pass_dispatch_indirect(pass,tiles,0)
    }
}
