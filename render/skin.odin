package mirai_render

import "core:math"
import "core:math/linalg"
import "core:mem"
import "mirai:asset"
import "mirai:rhi"

// Poses. A pose is a mesh whose vertices change on the GPU: it draws the
// chains of its source at one level a frame, the finest the views ask for,
// with its vertices where they are posed now, then where they were, by their
// numbers among those of the finest levels (Gpu_Posed_Vertex). Skinning writes
// those of a skinned one from its joints, on their way to the next level; an
// extension writes those of an external one in the Geometry stage of the frame,
// from its rest vertices, at the finest level; the vertex functions of the
// programs of its instance write those of a displaced one from the rest of its
// level, and move those of a skinned one after its skin (displace.odin).

// The influences of a vertex as a mesh stores them: eight joints and their
// weights in 255ths that add up to 255.
Skin_Influence :: asset.Skin_Vertex

// The morph targets of a pose, by vertex: the deltas of a vertex are a range
// of deltas, by target, each what its target at weight 1 adds before skinning.
// A delta is quantized as a mesh stores it (asset.Morph_Cluster_Delta), its
// position in steps of step, and skin.comp reads it as it is.
Morph_Range :: struct {first,count:u32}
Morph_Delta :: struct {
    target:u32,
    position,normal:[3]i16,
    tangent:u32,
}
#assert(size_of(Morph_Delta)==size_of(asset.Morph_Cluster_Delta) && offset_of(Morph_Delta,tangent)==offset_of(asset.Morph_Cluster_Delta,tangent))
Morph_Data :: struct {ranges:[]Morph_Range,deltas:[]Morph_Delta,count:u32,step:f32}
MORPH_MAX_TARGETS :: 256

// The part of a pose that a view which does not draw its layers draws
// collapsed: the palette that collapses it, as a scale of zero on its bones
// does, and the layers it is in.
Skin_Part_Pose :: struct {palette:[]Mat4,layers:u32}

@(private) Skin_Joint :: struct {current,previous:[3]Vec4}
// skin.comp: level is a row of the levels, output and previous words of the
// geometry; next: the vertices of each level say which of it is at their next place.
@(private) Skin_Params :: struct {chain,level,output,previous,morph_count:u32,morph_step,morph:f32,next:u32}
// How far the deltas of a target move the vertices of a joint, at weight 1.
@(private) Morph_Joint_Bounds :: struct {joint,target:u32,lo,hi:Vec3}
@(private) Skin_Bounds :: struct {lo,hi:Vec3}
// What poses of one mesh share: the influences of its vertices by number, the
// vertex of its level at the next place of each, and its targets.
@(private) Skin_Binding :: struct {
    source,next:rhi.Buffer,
    morph_ranges,morph_deltas:rhi.Buffer,
    morph:Morph_Data,
    morph_bounds:[]Morph_Joint_Bounds,
    influences:[]Skin_Influence,
    nexts:[]u16, // of the source, while its buffer waits for it
    bounds:[]Skin_Bounds,
    references:u32,
    uploading:bool, // its buffers wait for the copies of the CPU (poses_record)
    allocator:mem.Allocator,
}
@(private) Skin_State :: struct {
    binding:^Skin_Binding,
    joints:[]Skin_Joint,
    part_joints:[]Skin_Joint, // those that collapse its part; nil without one
    part_layers:u32,
    morph_weights:[]Vec2, // current and previous, by target
    bounds:[]Skin_Bounds, // of each joint with its morph targets at their weights
    dirty,bounds_dirty,settle:bool,
    external:bool,
    displaced:bool, // of an instance whose material programs move the vertices of source
    moves:bool,     // a skinned one whose instance has programs that move its vertices after its skin
    fresh:bool,     // not written yet: its previous vertices take the first ones too
    finest:bool,    // it is posed at the finest level alone
    resident:bool,  // the levels its mesh always has are there
    source:Mesh_Handle, // of a displaced one
    reach:f32,      // how far those programs move a vertex, in its own space: the boxes of its instances grow by it
    inputs:u64,     // what its vertices were last moved from (displaced_prepare)
    allocator:mem.Allocator,
}

@(private)
skin_influences_valid :: proc(influences:[]Skin_Influence,joint_count:u32)->bool {
    if joint_count==0 || joint_count>65536 {return false}
    for influence in influences {
        total:u32
        for weight,i in influence.weights {
            if weight>0 && u32(influence.joints[i])>=joint_count {return false}
            total+=u32(weight)
        }
        if total!=255 {return false}
    }
    return true
}

@(private)
skin_palette_valid :: proc(palette:[]Mat4)->bool {
    for transform in palette {
        for column in 0..<4 {for row in 0..<4 {if math.is_nan(transform[row,column]) || math.is_inf(transform[row,column]) {return false}}}
        if abs(transform[3,0])+abs(transform[3,1])+abs(transform[3,2])+abs(transform[3,3]-1)>1e-5 {return false}
    }
    return true
}

// The deltas of a pose without targets are not read: the source stands in for their buffers.
@(private)
Skin_Morph_Buffers :: struct {ranges,deltas,weights:rhi.Buffer,weights_offset:u64,count:u32,step:f32}

@(private)
skin_dispatch :: proc(r:^Renderer,cmd:^rhi.Command_List,binding:^Skin_Binding,palette:rhi.Transient,params:Skin_Params,vertices:u32,morph:Skin_Morph_Buffers) {
    params:=params
    params.morph_count,params.morph_step=morph.count,morph.step
    rhi.cmd_bind_pipeline(cmd,r.pipelines[.Skin])
    rhi.cmd_bind_buffer(cmd,SLOT_PASS0,binding.source)
    rhi.cmd_bind_transient(cmd,SLOT_PASS1,palette)
    rhi.cmd_bind_buffer(cmd,SLOT_PASS2,morph.ranges if morph.count>0 else binding.source)
    rhi.cmd_bind_buffer(cmd,SLOT_PASS3,morph.deltas if morph.count>0 else binding.source)
    rhi.cmd_bind_buffer(cmd,SLOT_PASS4,morph.weights if morph.count>0 else binding.source,morph.weights_offset)
    rhi.cmd_bind_buffer(cmd,SLOT_PASS5,binding.next if binding.next!=0 else binding.source)
    set_params(cmd,&params)
    rhi.cmd_dispatch(cmd,groups(vertices,64))
}

@(private)
skin_free :: proc(r:^Renderer,skin:^Skin_State) {
    if skin==nil {return}
    skin_binding_release(r,skin.binding)
    delete(skin.joints,skin.allocator);delete(skin.part_joints,skin.allocator)
    delete(skin.morph_weights,skin.allocator);delete(skin.bounds,skin.allocator)
    free(skin,skin.allocator)
}

@(private)
skin_binding_release :: proc(r:^Renderer,binding:^Skin_Binding) {
    if binding==nil {return}
    binding.references-=1
    if binding.references!=0 {return}
    if binding.source!=0 {rhi.buffer_destroy(r.device,binding.source)}
    if binding.next!=0 {rhi.buffer_destroy(r.device,binding.next)}
    if binding.morph_ranges!=0 {rhi.buffer_destroy(r.device,binding.morph_ranges)}
    if binding.morph_deltas!=0 {rhi.buffer_destroy(r.device,binding.morph_deltas)}
    delete(binding.morph.ranges,binding.allocator);delete(binding.morph.deltas,binding.allocator);delete(binding.morph_bounds,binding.allocator)
    delete(binding.influences,binding.allocator);delete(binding.nexts,binding.allocator);delete(binding.bounds,binding.allocator)
    free(binding,binding.allocator)
}

// Ranges that cover the deltas one after another, each delta of a target of
// the pose, after the target of the delta before it in its range, on a step
// that is a positive finite number.
@(private)
skin_morph_valid :: proc(morph:Morph_Data,vertices:int) -> bool {
    if morph.count==0 {return len(morph.ranges)==0 && len(morph.deltas)==0}
    if morph.count>MORPH_MAX_TARGETS || len(morph.ranges)!=vertices {return false}
    if !(morph.step>0) || math.is_inf(morph.step) {return false}
    used:u64
    for range in morph.ranges {
        if u64(range.first)!=used || u64(range.first)+u64(range.count)>u64(len(morph.deltas)) {return false}
        for delta,i in morph.deltas[range.first:][:range.count] {
            if delta.target>=morph.count || i>0 && delta.target<=morph.deltas[int(range.first)+i-1].target {return false}
        }
        used+=u64(range.count)
    }
    return used==u64(len(morph.deltas))
}

@(private)
skin_morph_equal :: proc(a,b:Morph_Data) -> bool {
    return a.count==b.count && a.step==b.step && len(a.ranges)==len(b.ranges) && len(a.deltas)==len(b.deltas) &&
        mem.compare(slice_bytes(a.ranges),slice_bytes(b.ranges))==0 && mem.compare(slice_bytes(a.deltas),slice_bytes(b.deltas))==0
}

// The targets of a binding: its copy of the deltas, their buffers, and how
// far each target moves the vertices of each joint.
@(private)
skin_morph_binding :: proc(r:^Renderer,binding:^Skin_Binding,morph:Morph_Data) -> bool {
    if morph.count==0 {return true}
    error:mem.Allocator_Error
    binding.morph.count,binding.morph.step=morph.count,morph.step
    binding.morph.ranges,error=make([]Morph_Range,len(morph.ranges),r.allocator);if error!=nil {return false}
    binding.morph.deltas,error=make([]Morph_Delta,len(morph.deltas),r.allocator);if error!=nil {return false}
    copy(binding.morph.ranges,morph.ranges);copy(binding.morph.deltas,morph.deltas)
    bounds:=make([dynamic]Morph_Joint_Bounds,r.allocator);defer delete(bounds)
    rows:=make(map[u64]int,r.allocator);defer delete(rows)
    for range,v in morph.ranges {
        influence:=binding.influences[v]
        for delta in morph.deltas[range.first:][:range.count] {
            if delta.position=={} {continue}
            for weight,k in influence.weights {
                if weight==0 {continue}
                joint:=u32(influence.joints[k])
                key:=u64(delta.target)<<32|u64(joint)
                row,found:=rows[key]
                if !found {
                    row=len(bounds)
                    if _,appended:=append(&bounds,Morph_Joint_Bounds{joint=joint,target=delta.target});appended!=nil {return false}
                    if map_insert(&rows,key,row)==nil {return false}
                }
                position:=asset.morph_position(delta.position,morph.step)
                bounds[row].lo=linalg.min(bounds[row].lo,position);bounds[row].hi=linalg.max(bounds[row].hi,position)
            }
        }
    }
    binding.morph_bounds,error=make([]Morph_Joint_Bounds,len(bounds),r.allocator);if error!=nil {return false}
    copy(binding.morph_bounds,bounds[:])
    binding.morph_ranges=rhi.buffer_create(r.device,{size=u64(len(morph.ranges))*size_of(Morph_Range),usage={.Storage,.Transfer_Dst},name="morph vertex ranges"})
    binding.morph_deltas=rhi.buffer_create(r.device,{size=u64(max(1,len(morph.deltas)))*size_of(Morph_Delta),usage={.Storage,.Transfer_Dst},name="morph deltas"})
    return binding.morph_ranges!=0 && binding.morph_deltas!=0
}

// The influences of a pose and how far the vertices of each joint reach at
// rest. nexts: of every vertex of the mesh, or none of a pose of its finest
// levels alone. Its buffers wait for the copies of the CPU (Skin_Binding.uploading).
@(private)
skin_binding_create :: proc(r:^Renderer,original:^Mesh_Record,influences:[]Skin_Influence,nexts:[]u16,joint_count:u32,morph:Morph_Data)->^Skin_Binding {
    binding,error:=new(Skin_Binding,r.allocator)
    if error!=nil {return nil}
    binding.allocator=r.allocator;binding.references=1
    success:=false
    defer if !success {skin_binding_release(r,binding)}
    binding.bounds,error=make([]Skin_Bounds,int(joint_count),r.allocator)
    if error!=nil {return nil}
    binding.influences,error=make([]Skin_Influence,len(influences),r.allocator)
    if error!=nil {return nil}
    copy(binding.influences,influences)
    binding.nexts,error=make([]u16,(len(nexts)+1)&~1,r.allocator)
    if error!=nil {return nil}
    copy(binding.nexts,nexts)
    for &bounds in binding.bounds {bounds.lo,bounds.hi=Vec3{1e30,1e30,1e30},Vec3{-1e30,-1e30,-1e30}}
    vertices,indices,decoded:=mesh_decoded(&r.scene,original,r.allocator)
    defer {delete(vertices);delete(indices)}
    if !decoded {return nil}
    for vertex,index in vertices {
        if index>=len(influences) {break}
        for weight,j in influences[index].weights {
            if weight==0 {continue}
            bounds:=&binding.bounds[influences[index].joints[j]]
            bounds.lo=linalg.min(bounds.lo,vertex.position);bounds.hi=linalg.max(bounds.hi,vertex.position)
        }
    }
    binding.source=rhi.buffer_create(r.device,{size=u64(len(influences)*size_of(Skin_Influence)),usage={.Storage,.Transfer_Dst},name="skin influences"})
    if len(binding.nexts)>0 {
        binding.next=rhi.buffer_create(r.device,{size=u64(len(binding.nexts)*size_of(u16)),usage={.Storage,.Transfer_Dst},name="skin next vertices"})
        if binding.next==0 {return nil}
    }
    if binding.source==0 || !skin_morph_binding(r,binding,morph) {return nil}
    binding.uploading=true
    success=true
    return binding
}

// The copies of the CPU of a binding into its buffers.
@(private)
skin_binding_upload :: proc(r:^Renderer,cmd:^rhi.Command_List,binding:^Skin_Binding) -> bool {
    if !binding.uploading {return true}
    if !upload_transient(r,cmd,binding.influences,binding.source) {return false}
    if binding.next!=0 && !upload_transient(r,cmd,binding.nexts,binding.next) {return false}
    if binding.morph_ranges!=0 && !upload_transient(r,cmd,binding.morph.ranges,binding.morph_ranges) {return false}
    if binding.morph_deltas!=0 && !upload_transient(r,cmd,binding.morph.deltas,binding.morph_deltas) {return false}
    binding.uploading=false
    return true
}

// A pose of a mesh, with room in the words of the geometry for its vertices
// now and before, those of its collapsed part, and its rest.
@(private)
pose_store :: proc(r:^Renderer,source:Mesh_Handle,skin:^Skin_State,part,rest:bool) -> (Mesh_Handle,bool) {
    s:=&r.scene
    handle,placed:=mesh_place(s)
    if !placed {return 0,false}
    original:=&s.meshes[source]
    record:=original^
    record.source=source
    record.posed,record.part,record.rest={},{},{}
    record.first_instance=-1
    record.skin,record.skin_binding,record.whole=skin,nil,0
    record.draws={}
    record.posed_level,record.posed_morph,record.posed_turn=0,0,false
    words:=record.number_count*POSED_WORDS
    ok:bool
    taken:bool=true
    record.posed.first,ok=pool_take(r,&s.geometry.words,words*2);taken&&=ok
    if ok {record.posed.count=words*2}
    if part && taken {
        record.part.first,ok=pool_take(r,&s.geometry.words,words*2);taken&&=ok
        if ok {record.part.count=words*2}
    }
    if rest && taken {
        record.rest.first,ok=pool_take(r,&s.geometry.words,words);taken&&=ok
        if ok {record.rest.count=words}
    }
    slots,slots_ok:=table_take(&s.values,record.word_count)
    if !taken || !slots_ok {
        pool_release(&s.geometry.words,record.posed);pool_release(&s.geometry.words,record.part);pool_release(&s.geometry.words,record.rest)
        if slots_ok {table_release(&s.values,slots,record.word_count)}
        mesh_unplace(s,handle)
        set_error(r,"the GPU has no memory for a pose of %d vertices",record.number_count)
        return 0,false
    }
    copy(s.values.rows[slots:][:record.word_count],s.values.rows[original.slot_word:][:record.word_count])
    table_touch(&s.values,slots,record.word_count)
    record.slot_word=slots
    if _,e:=append(&s.skinned,handle);e!=nil {
        pool_release(&s.geometry.words,record.posed);pool_release(&s.geometry.words,record.part);pool_release(&s.geometry.words,record.rest)
        table_release(&s.values,slots,record.word_count)
        mesh_unplace(s,handle)
        return 0,false
    }
    skin.dirty,skin.bounds_dirty,skin.fresh=true,true,true
    s.meshes[handle]=record
    s.triangle_total+=u64(record.triangle_count)
    mesh_touch(s,u32(handle))
    return handle,true
}

// A mesh whose vertices an extension writes in the Geometry stage of the
// frame (deformable_vertices), from those at rest, at its finest level.
deformable_create :: proc(r:^Renderer,source:Mesh_Handle)->(Mesh_Handle,bool) {
    s:=&r.scene
    if int(source)>=len(s.meshes) {return 0,false}
    original:=&s.meshes[source]
    if original.skin!=nil || !original.live {return 0,false}
    skin,error:=new(Skin_State,r.allocator)
    if error!=nil {return 0,false}
    skin.allocator,skin.external,skin.finest=r.allocator,true,true
    vertices,indices,decoded:=mesh_decoded(s,original,r.allocator)
    defer {delete(vertices);delete(indices)}
    if !decoded {free(skin,r.allocator);return 0,false}
    // Where they are now, where they were, and their rest.
    words,no_words:=make([]Gpu_Posed_Vertex,len(vertices),r.allocator)
    if no_words!=nil {free(skin,r.allocator);return 0,false}
    for v,at in vertices {words[at]={v.position,v.normal,v.tangent}}
    defer delete(words,r.allocator)
    handle,ok:=pose_store(r,source,skin,false,true)
    if !ok {skin_free(r,skin);return 0,false}
    m:=&s.meshes[handle]
    written:=words_write(r,m.posed.first,slice_bytes(words))
    written&&=words_write(r,m.posed.first+m.posed.count/2,slice_bytes(words))
    written&&=words_write(r,m.rest.first,slice_bytes(words))
    if !written {mesh_remove(r,handle);return 0,false}
    skin.fresh=false
    return handle,true
}

// The box of a mesh, in its own space; that of a deformable is the one its
// last deformable_update gave.
mesh_bounds :: proc(r:^Renderer,handle:Mesh_Handle)->(bounds_min,bounds_max:Vec3,ok:bool) {
    s:=&r.scene
    if int(handle)>=len(s.meshes) || !s.meshes[handle].live {return}
    return s.meshes[handle].bounds_min,s.meshes[handle].bounds_max,true
}

// Says that the extension writes the vertices of a deformable in the Geometry
// stage of the next frame, and the box they stay in, in the space of the mesh.
deformable_update :: proc(r:^Renderer,handle:Mesh_Handle,bounds_min,bounds_max:Vec3)->bool {
    s:=&r.scene
    if int(handle)>=len(s.meshes) {return false}
    m:=&s.meshes[handle]
    if m.skin==nil || !m.skin.external {return false}
    for i in 0..<3 {if !(bounds_min[i]<=bounds_max[i]) || math.is_inf(bounds_min[i]) || math.is_inf(bounds_max[i]) {return false}}
    if m.bounds_min!=bounds_min || m.bounds_max!=bounds_max {
        m.bounds_min,m.bounds_max=bounds_min,bounds_max
        m.skin.bounds_dirty=true
    }
    m.skin.dirty=true
    return true
}

// Where the vertices of a deformable are in the words of the geometry,
// Gpu_Posed_Vertex each: those the extension writes, and those of its rest
// shape, which it reads; and its row of the mesh table, through which the rest
// of each vertex is read (geometry.slang). False until its finest levels are
// there.
deformable_vertices :: proc(r:^Renderer,handle:Mesh_Handle)->(written,rest,count,mesh:u32,ok:bool) {
    s:=&r.scene
    if int(handle)>=len(s.meshes) {return}
    m:=s.meshes[handle]
    if m.skin==nil || !m.skin.external || !mesh_whole(s,&m) {return}
    return m.posed.first,m.rest.first,m.number_count,u32(handle),true
}

// How many times the buffer of the words was made again: what an extension
// wrote in a deformable is kept, at the same words of another buffer.
vertices_made :: proc(r:^Renderer)->u64 {return r.scene.geometry.words.made}

// One independently posed mesh. With influences for the vertices of its
// finest levels it is posed at them alone; with influences for every vertex of
// the mesh, at the level the views ask for. morph: the targets of those
// vertices, whose weights skin_update gives. part: it has a part some views
// draw collapsed (Skin_Part_Pose), with its own vertices.
skin_create :: proc(r:^Renderer,source:Mesh_Handle,influences:[]Skin_Influence,joint_count:u32,morph:Morph_Data={},part:=false)->(Mesh_Handle,bool) {
    s:=&r.scene
    if int(source)>=len(s.meshes) || joint_count==0 || joint_count>65536 {return 0,false}
    original:=&s.meshes[source]
    if original.skin!=nil || !original.live {return 0,false}
    finest:=len(influences)!=int(original.vertex_count)
    if finest && len(influences)!=int(original.number_count) {return 0,false}
    if original.skin_binding!=nil && (len(original.skin_binding.bounds)!=int(joint_count) ||
       mem.compare(slice_bytes(influences),slice_bytes(original.skin_binding.influences))!=0 || !skin_morph_equal(original.skin_binding.morph,morph)) {return 0,false}
    if !skin_influences_valid(influences,joint_count) || !skin_morph_valid(morph,len(influences)) {return 0,false}
    skin,error:=new(Skin_State,r.allocator)
    if error!=nil {return 0,false}
    skin.allocator,skin.finest=r.allocator,finest
    success:=false
    defer if !success {skin_free(r,skin)}
    skin.joints,error=make([]Skin_Joint,int(joint_count),r.allocator)
    if error!=nil {return 0,false}
    for &joint in skin.joints {joint.current=rows_3x4(Mat4(1));joint.previous=joint.current}
    if part {
        skin.part_joints,error=make([]Skin_Joint,int(joint_count),r.allocator)
        if error!=nil {return 0,false}
        copy(skin.part_joints,skin.joints)
    }
    if morph.count>0 {
        skin.morph_weights,error=make([]Vec2,int(morph.count),r.allocator)
        if error!=nil {return 0,false}
        skin.bounds,error=make([]Skin_Bounds,int(joint_count),r.allocator)
        if error!=nil {return 0,false}
    }
    skin.binding=original.skin_binding
    if skin.binding!=nil {skin.binding.references+=1} else {skin.binding=skin_binding_create(r,original,influences,nil if finest else original.geometry.next,joint_count,morph)}
    if skin.binding==nil {return 0,false}
    handle,ok:=pose_store(r,source,skin,part,false)
    if !ok {return 0,false}
    success=true
    if m:=&s.meshes[source];m.skin_binding==nil {m.skin_binding=skin.binding;skin.binding.references+=1}
    return handle,true
}

// Palette maps bind vertices to current mesh space; inverse bind is already
// composed. morph_weights: one per target of the pose, or none to keep them.
// part: of a pose made with one; a palette of no joints keeps the one it has.
skin_update :: proc(r:^Renderer,handle:Mesh_Handle,palette:[]Mat4,reset_motion:bool=false,morph_weights:[]f32=nil,part:Skin_Part_Pose={})->bool {
    s:=&r.scene
    if int(handle)>=len(s.meshes) {return false}
    m:=&s.meshes[handle];skin:=m.skin
    if skin==nil || len(palette)!=len(skin.joints) {return false}
    if !skin_palette_valid(palette) {return false}
    if len(morph_weights)!=0 && len(morph_weights)!=len(skin.morph_weights) {return false}
    if len(part.palette)!=0 && (len(part.palette)!=len(skin.part_joints) || !skin_palette_valid(part.palette)) {return false}
    for weight in morph_weights {if math.is_nan(weight) || math.is_inf(weight) {return false}}
    changed:=false
    for transform,i in palette {
        rows:=rows_3x4(transform)
        changed ||= rows!=skin.joints[i].current
        skin.joints[i].current=rows
        if reset_motion {skin.joints[i].previous=rows}
    }
    for transform,i in part.palette {
        rows:=rows_3x4(transform)
        changed ||= rows!=skin.part_joints[i].current
        skin.part_joints[i].current=rows
        if reset_motion {skin.part_joints[i].previous=rows}
    }
    if skin.part_joints!=nil && part.layers!=skin.part_layers {skin.part_layers=part.layers;changed=true}
    for weight,i in morph_weights {
        changed ||= weight!=skin.morph_weights[i].x
        skin.morph_weights[i].x=weight
    }
    if reset_motion {for &weight in skin.morph_weights {weight.y=weight.x}}
    if !changed && !reset_motion {return true}
    joints:=skin.binding.bounds
    if len(skin.morph_weights)>0 {
        copy(skin.bounds,joints);joints=skin.bounds
        for moved in skin.binding.morph_bounds {
            weight:=skin.morph_weights[moved.target].x
            if weight==0 {continue}
            a,b:=moved.lo*weight,moved.hi*weight
            joints[moved.joint].lo+=linalg.min(a,b);joints[moved.joint].hi+=linalg.max(a,b)
        }
    }
    lo,hi:=Vec3{1e30,1e30,1e30},Vec3{-1e30,-1e30,-1e30}
    for transform,i in palette {
        bounds:=joints[i]
        if bounds.lo.x>bounds.hi.x {continue}
        a,b:=transform_bounds(transform,bounds.lo,bounds.hi)
        lo=linalg.min(lo,a);hi=linalg.max(hi,b)
    }
    m.bounds_min,m.bounds_max=lo,hi
    skin.dirty,skin.bounds_dirty=true,true
    return true
}

// The boxes of the instances of the poses that changed their own.
@(private)
skins_bounds :: proc(r:^Renderer) {
    s:=&r.scene
    for handle in s.skinned {
        mesh:=&s.meshes[handle]
        if mesh.skin==nil || !mesh.skin.bounds_dirty {continue}
        mesh.skin.bounds_dirty=false
        mesh_touch(s,u32(handle))
        for index:=mesh.first_instance;index>=0;index=s.instance_next[index] {pose_instance_box(s,u32(index))}
        s.bounds_stale=true
    }
}

// How far the programs of the instance of a pose move its vertices out of its box.
@(private)
pose_reach :: proc "contextless" (m:Mesh_Record) -> f32 {return m.skin.reach if m.skin!=nil else 0}

// The box of an instance of a pose, from the box of the pose and its reach;
// false for one hidden until it can be drawn.
@(private)
pose_instance_box :: proc(s:^Scene_State,index:u32) -> bool {
    inst:=&s.instances[index]
    if inst.meta.w&INSTANCE_FLAG_COLLAPSED!=0 {return false}
    mesh:=s.meshes[inst.meta.x&INSTANCE_MESH_MASK]
    reach:=pose_reach(mesh)
    transform:=Mat4(1)
    for row in 0..<3 {for column in 0..<4 {transform[row,column]=inst.world[row][column]}}
    lo,hi:=transform_bounds(transform,mesh.bounds_min-reach,mesh.bounds_max+reach)
    inst.bounds_min.xyz=lo;inst.bounds_max.xyz=hi
    instance_touch(s, index)
    return true
}

// Where a view chooses the detail of what it draws from: its eye and how wide
// a pixel is at it and per metre from it (Gpu_Frame.detail_eye).
@(private) Detail_View :: struct {eye:Vec3,near:f32,footprint:Vec2}

// The level of each pose in this frame, with its way to the next: the finest
// the views ask for of its nearest instance, of those that are there. Its
// vertices are written again where it changed.
@(private)
poses_levels :: proc(r:^Renderer,views:[]Detail_View) {
    s:=&r.scene
    for handle in s.skinned {
        m:=&s.meshes[handle]
        skin:=m.skin
        if skin==nil || m.chain_count==0 {continue}
        if resident:=mesh_resident(s,m);resident!=skin.resident {skin.resident,skin.dirty,skin.fresh=resident,true,true}
        detail:f32=0
        if !skin.finest && m.whole<r.frame && len(views)>0 && r.settings.geometry_detail>0 {
            detail=f32(asset.MESH_MAX_LEVELS)
            for index:=m.first_instance;index>=0;index=s.instance_next[index] {
                inst:=&s.instances[index]
                if inst.meta.w&INSTANCE_FLAG_HIDDEN!=0 {continue}
                center:=(inst.bounds_min+inst.bounds_max.xyz)*0.5
                radius:=linalg.length(inst.bounds_max.xyz-inst.bounds_min)*0.5
                scale:=instance_scale(inst)
                for view in views {
                    distance:=max(linalg.length(center-view.eye)-radius,view.near)
                    width:=max(view.footprint.x+view.footprint.y*distance,1e-9)
                    detail=min(detail,geometry_detail(m,scale/width,r.settings.geometry_detail))
                }
            }
        }
        // The levels that are there, and what it asks for.
        level:=u32(detail)
        least:u32=0
        for row in m.chain_first..<m.chain_first+m.chain_count {
            state:=s.geometry.chain_states[row]
            chain_ask(&s.geometry,row,level)
            least=max(least,min(state.finest,s.geometry.chains.rows[row].level_count-2))
        }
        morph:=detail-f32(level)
        if level<least {level,morph=least,0}
        most:u32=0
        for row in m.chain_first..<m.chain_first+m.chain_count {most=max(most,s.geometry.chains.rows[row].level_count-2)}
        if level>=most {level,morph=most,0}
        if level!=m.posed_level || morph!=m.posed_morph {
            // What was posed at another level says nothing of where the vertices of this one were.
            if level!=m.posed_level {m.posed_level,skin.fresh=level,true;mesh_touch(s,u32(handle))}
            m.posed_morph=morph
            skin.dirty=true
        }
        if skin.external {m.whole=r.frame+1}
    }
}

// The detail of the chains of a mesh whose errors span `pixels` each: a level and its way to the next.
@(private)
geometry_detail :: proc "contextless" (m:^Mesh_Record,pixels,allowed:f32) -> f32 {
    g:=m.geometry
    detail:=f32(asset.MESH_MAX_LEVELS)
    for c in g.chains {
        own:=f32(c.level_count-2)
        here:f32=0
        for k in 1..<c.level_count-1 {
            next:=g.levels[c.first_level+k].error*pixels
            if next>allowed {
                own=f32(k-1)+clamp((allowed-here)/max(next-here,1e-6),0,1)
                break
            }
            here=next
        }
        detail=min(detail,own)
    }
    return detail
}

// The vertices of a chain of a pose as its level has them, without a joint.
@(private)
pose_rest_dispatch :: proc(r:^Renderer,cmd:^rhi.Command_List,params:Skin_Params,vertices:u32) {
    params:=params
    params.next=SKIN_REST
    rhi.cmd_bind_pipeline(cmd,r.pipelines[.Skin])
    for slot in SLOT_PASS0..=u32(SLOT_PASS5) {rhi.cmd_bind_buffer(cmd,slot,r.dummy_buffer)}
    set_params(cmd,&params)
    rhi.cmd_dispatch(cmd,groups(vertices,64))
}
@(private) SKIN_REST :: u32(2) // Skin_Params.next

// The vertices of the poses that changed or settle, before the Geometry stage
// of the frame: those of the skinned ones from their joints, and for the ones
// an extension deforms, the vertices they had as their previous ones.
@(private)
poses_record :: proc(r:^Renderer,cmd:^rhi.Command_List)->bool {
    s:=&r.scene
    posed:=0
    for handle in s.skinned {
        m:=&s.meshes[handle]
        if m.skin!=nil && m.chain_count>0 && (m.skin.dirty || m.skin.settle) {posed+=1}
    }
    if posed==0 {return true}
    rhi.cmd_timestamp(cmd,"skinning")
    words:=s.geometry.words.buffer
    // What an extension deforms, or the programs of its instance move, keeps the vertices it had as its previous ones.
    for handle in s.skinned {
        m:=&s.meshes[handle]
        if m.skin==nil || !(m.skin.external || m.skin.displaced) || !(m.skin.dirty || m.skin.settle) {continue}
        half:=u64(m.posed.count/2)*4
        rhi.cmd_copy_buffer(cmd,words,u64(m.posed.first)*4,words,u64(m.posed.first)*4+half,half)
    }
    for handle in s.skinned {
        m:=&s.meshes[handle]
        skin:=m.skin
        if skin==nil || m.chain_count==0 || skin.external || skin.displaced || !(skin.dirty || skin.settle) {continue}
        if !skin_binding_upload(r,cmd,skin.binding) {return false}
        size:=len(skin.joints)*size_of(Skin_Joint)
        palette:=rhi.frame_alloc(r.device,u64(size),16)
        if palette.ptr==nil {set_error(r,"transient ring exhausted uploading skin palette");return false}
        mem.copy(palette.ptr,raw_data(skin.joints),size)
        // Targets at rest now and before add nothing: they are not read.
        morph:Skin_Morph_Buffers
        for weight in skin.morph_weights {if weight!={} {morph.count=u32(len(skin.morph_weights));break}}
        if morph.count>0 && len(skin.binding.morph.deltas)>0 {
            bytes:=len(skin.morph_weights)*size_of(Vec2)
            weights:=rhi.frame_alloc(r.device,u64(bytes),16)
            if weights.ptr==nil {set_error(r,"transient ring exhausted uploading morph weights");return false}
            mem.copy(weights.ptr,raw_data(skin.morph_weights),bytes)
            morph.ranges,morph.deltas,morph.weights,morph.weights_offset,morph.step=skin.binding.morph_ranges,skin.binding.morph_deltas,weights.buffer,weights.offset,skin.binding.morph.step
        } else {morph.count=0}
        part:rhi.Transient
        if skin.part_joints!=nil {
            part=rhi.frame_alloc(r.device,u64(size),16)
            if part.ptr==nil {set_error(r,"transient ring exhausted uploading skin palette");return false}
            mem.copy(part.ptr,raw_data(skin.part_joints),size)
        }
        rhi.cmd_bind_buffer(cmd,SLOT_VERTICES,words)
        rhi.cmd_bind_buffer(cmd,SLOT_CHAINS,s.geometry.chains.buffer)
        rhi.cmd_bind_buffer(cmd,SLOT_LEVELS,s.geometry.levels.buffer)
        half:=m.posed.count/2
        for row in m.chain_first..<m.chain_first+m.chain_count {
            chain:=s.geometry.chains.rows[row]
            level:=min(m.posed_level,chain.level_count-2)
            level_row:=chain.first_level+level
            at:=chain.first_number*POSED_WORDS
            params:=Skin_Params{chain=row,level=level_row,output=m.posed.first+at,previous=m.posed.first+half+at,
                morph=m.posed_morph if m.posed_level<=chain.level_count-2 else 0,next=1 if skin.binding.next!=0 else 0}
            vertices:=s.geometry.levels.rows[level_row].vertex_count
            skin_dispatch(r,cmd,skin.binding,palette,params,vertices,morph)
            if skin.part_joints!=nil {
                params.output,params.previous=m.part.first+at,m.part.first+half+at
                skin_dispatch(r,cmd,skin.binding,part,params,vertices,morph)
            }
        }
    }
    return true
}

// After the frame took the poses: what it wrote settles, its previous
// vertices those it has, in the next one.
@(private)
poses_settle :: proc(r:^Renderer) {
    s:=&r.scene
    for handle in s.skinned {
        skin:=s.meshes[handle].skin
        if skin==nil {continue}
        if skin.dirty {
            skin.dirty,skin.settle=false,true
            for &joint in skin.joints {joint.previous=joint.current}
            for &joint in skin.part_joints {joint.previous=joint.current}
            for &weight in skin.morph_weights {weight.y=weight.x}
        } else if skin.settle {skin.settle=false}
    }
}
