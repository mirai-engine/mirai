package render

import "core:math"
import "core:math/linalg"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:std/base"

// What a plugin extends the renderer with. Its runtime imports neither the
// renderer nor the RHI: all it does to a frame is here.
//
// In its render step of each frame it asks for the pipelines of its stages
// (stage_pipeline) and for its nodes (frame_node), each with all it reads and
// writes. The procedure of a node records its passes with the pass_
// procedures, through the Pass it is given, and binds what it declared alone
// (pass_resource). The renderer keeps the pipelines, the textures of each view
// a node makes (resource_declare, pass_texture_shape) and the buffers of each
// world (pass_buffer), and the rows of
// a pass go in the memory of the frame (pass_upload, pass_rows_upload): a
// plugin owns nothing of the GPU. It lets go of the buffers of a world when
// the world goes (buffer_release).

Renderer :: gpu.Renderer // what a step or a function that reaches the renderer receives: nil without a GPU
Stage :: gpu.Frame_Stage
Stage_Proc :: gpu.Stage_Proc
Post_After_Proc :: gpu.Post_After_Proc
Pass :: gpu.Stage_Pass
Pipeline :: rhi.Pipeline
Stage_Pipeline_Desc :: gpu.Stage_Pipeline_Desc
Pass_Texture_Desc :: gpu.Pass_Texture_Desc
EXTENSION_TEXTURE_CAPACITY :: gpu.EXTENSION_TEXTURE_CAPACITY
Buffer_Desc :: gpu.Extension_Buffer_Desc
EXTENSION_BUFFER_CAPACITY :: gpu.EXTENSION_BUFFER_CAPACITY
Pass_Rows :: gpu.Pass_Rows
Glass_Side :: gpu.Glass_Side
Node_Desc :: gpu.Node_Desc
Media_Visibility :: gpu.Media_Visibility
Decal_Targets :: gpu.Decal_Targets
Projected_Decal :: gpu.Projected_Decal
Blend_Mode :: rhi.Blend_Mode
Cull_Mode :: rhi.Cull_Mode
Program :: gpu.Program
Program_Domain :: gpu.Program_Domain
Program_Resource :: gpu.Program_Resource
Program_Resource_Kind :: gpu.Program_Resource_Kind
PROGRAM_RESOURCES :: gpu.PROGRAM_RESOURCES
Program_Stage :: gpu.Program_Stage
PROGRAM_STAGES :: gpu.PROGRAM_STAGES
PROGRAM_STAGE_PARTICLES :: gpu.PROGRAM_STAGE_PARTICLES
PROGRAM_PARAMETER_BYTES :: gpu.PROGRAM_PARAMETER_BYTES
PARTICLE_ATTRIBUTE_BYTES :: gpu.PARTICLE_ATTRIBUTE_BYTES
Nested_View :: gpu.Nested_View
NESTED_VIEW_CAPACITY :: gpu.NESTED_VIEW_CAPACITY
Mesh_Handle :: gpu.Mesh_Handle
Pose_Handle :: gpu.Pose_Handle
Colors_Handle :: gpu.Colors_Handle
Texture_Handle :: gpu.Texture_Handle
Material_Handle :: gpu.Material_Handle
Instance_Desc :: gpu.Instance_Desc
Gpu_Timing :: rhi.Gpu_Timing
Pass_Commands :: rhi.Pass_Commands
Draw_Kind :: gpu.Draw_Kind
Gpu_Backend :: rhi.Backend
Light_Desc :: gpu.Light_Desc
LIGHT_POINT :: gpu.GPU_LIGHT_POINT
LIGHT_RECT :: gpu.GPU_LIGHT_RECT
light_shares :: gpu.light_shares // the w of the axis of a light: what of its light the probes gather and media scatter
light_image :: gpu.light_image   // the w of the size of a light: the texture it projects, or the material whose emission a rectangle shows
light_spot_bits :: gpu.light_spot_bits // the z of the size of a spot: the right of the texture it projects and the share of its angle it shines whole within

Render_Pipeline :: gpu.Render_Pipeline_Handle
Resolve_Desc :: gpu.Resolve_Desc
Render_Pass_Desc :: gpu.Render_Pass_Desc
Render_Stage :: gpu.Render_Stage
Render_Resource :: gpu.Render_Resource
Render_Resource_Desc :: gpu.Render_Resource_Desc
Render_Use :: gpu.Render_Use
VIEW_CAPACITY :: gpu.VIEW_CAPACITY
MAX_FRAMES_IN_FLIGHT :: rhi.MAX_FRAMES_IN_FLIGHT
RENDER_USE_CAPACITY :: gpu.RENDER_USE_CAPACITY
Render_Access :: gpu.Render_Access
Render_Size :: gpu.Render_Size
RENDER_MIPS_ALL :: gpu.RENDER_MIPS_ALL
CUSTOM_PASS_SLOTS :: gpu.CUSTOM_PASS_SLOTS
Pass_Camera :: gpu.Camera // what Pass.camera holds: the camera of the view a pass is for
Standard_Pipeline :: gpu.Standard_Pipeline
Format :: rhi.Format

// Install a temporal resolve for the window views. Confirm its output only
// after the pass has recorded the write to Taa or Generated.
resolve :: proc(renderer:^Renderer,desc:Resolve_Desc) -> (Render_Pipeline,string) {
    if renderer==nil {return 0,"resolve: there is no renderer"}
    return gpu.renderer_resolve(renderer,desc)
}
pass_resolved :: gpu.pass_resolved

// The number of the next frame recorded by this renderer, as in Pass.frame.
renderer_frame_number :: proc(renderer:^Renderer) -> u64 {return renderer.frame if renderer!=nil else 0}

// One of the pipelines the renderer always has.
pipeline_standard :: proc(renderer:^Renderer,kind:Standard_Pipeline) -> Render_Pipeline {
    return renderer!=nil?gpu.renderer_standard_pipeline(renderer,kind):0
}

// Places of the world for the GPU of a pass, relative to its origin
// (Pass.origin), in f64: a point, a plane or a row of a transform out of the
// world, the rows of one out of it or into it, a matrix into it, a rigid
// transform of the world into itself, and the lowest corner of a cell of a
// grid of the world. What a shader makes of a place of the world itself (a
// wave, a pattern) takes what the origin adds from origin.slang.
ORIGIN_STEP :: gpu.ORIGIN_STEP
origin_point :: gpu.origin_point
origin_plane :: gpu.origin_plane
origin_from_world :: gpu.origin_from_world
origin_to_world :: gpu.origin_to_world
origin_matrix :: gpu.origin_matrix
origin_transform :: gpu.origin_transform
origin_cell :: gpu.origin_cell

// A plane through a place of the world, or a row of a transform out of the
// world whose zero is that place (a box, a face): what the origin adds is
// found again from where the place is from the origin, so far from the centre
// of the world it keeps what the f32 of the row lost.
origin_plane_through :: proc "contextless" (plane:[4]f32,place,origin:[3]f32) -> [4]f32 {
    at:=origin_point(place,origin)
    return {plane.x,plane.y,plane.z,-(plane.x*at.x+plane.y*at.y+plane.z*at.z)}
}

// The rows of a transform out of the world whose zero is place, as origin_plane_through.
origin_from_place :: proc "contextless" (rows:[3][4]f32,place,origin:[3]f32) -> (moved:[3][4]f32) {
    for row,i in rows {moved[i]=origin_plane_through(row,place,origin)}
    return
}

// In Lit, a read of Visibility binds the main view's Visible_Cluster buffer at slot
// and its R32_Uint texture at slot+1. Skip zero ids and nonpositive opaque_depth_at
// before indexing the buffer with visibility_entry(id) from visibility.slang.
pass_resource :: gpu.pass_resource
pass_constants :: gpu.pass_constants
pass_clear :: gpu.pass_clear
pass_resource_write :: gpu.pass_resource_write
// A platform service of a plugin that records a pass itself, as MetalFX: the
// native command buffer and textures of the pass, and the native device.
pass_native :: gpu.pass_native
pass_native_texture :: gpu.pass_native_texture
renderer_native_device :: proc(renderer:^Renderer) -> rawptr {return gpu.renderer_native_device(renderer) if renderer!=nil else nil}

Antialiasing_Desc :: gpu.Antialiasing_Desc
ANTIALIASING_NAME_BYTES :: gpu.ANTIALIASING_NAME_BYTES
ANTIALIASING_OFF :: gpu.ANTIALIASING_OFF
ANTIALIASING_TAA :: gpu.ANTIALIASING_TAA

// Offers a technique of antialiasing for the next frame, a choice of
// Graphics_Settings.antialiasing: a plugin offers it in every frame it can
// resolve it, then calls resolve if selected. False without room or for a
// name the renderer has or another plugin offered.
antialiasing_offer :: proc(renderer:^Renderer,name,label:string) -> bool {
    return renderer!=nil && gpu.antialiasing_offer(renderer,name,label)
}

// The techniques plugins offered for the last frame, besides Off and TAA.
antialiasing_offered :: proc(renderer:^Renderer) -> []Antialiasing_Desc {
    return renderer!=nil?gpu.renderer_antialiasing(renderer):nil
}

// Asks the next frame to call `record` at a stage with what it reads and
// writes (Node_Desc.uses): every view for Instances, Decal, Mask,
// Lit, Blend and Post, once for Geometry and Simulate. False without room for
// another node, for uses it may not declare, and for Inspect: the pass of a
// mode of inspection goes in the view that shows it, which the editor names
// (editor.view_mode_declare).
frame_node :: proc(renderer:^Renderer,desc:Node_Desc) -> bool {
    return renderer!=nil && gpu.frame_node(renderer,desc)
}

// The resource of the textures plugins keep in each view under a name, the
// same for each plugin that declares it: one writes it, another reads it.
// None without a renderer or room for another name.
resource_declare :: proc(renderer:^Renderer,name:string) -> Render_Resource {
    return renderer!=nil?gpu.resource_declare(renderer,name):.None
}

// Tells the next frame that the eye of one of its views (the position of the
// View of the world, or of a local one) is this many metres under the surface
// of a body of frame_media: the views drawn from it meter the light that water
// lets down to it. Without asking, in the air. Ask for each eye in each frame
// it lasts. clear: metres from that eye the bodies take and scatter nothing of
// what it sees; the light that comes down through them stays. In a dry room
// under the surface, a depth of 0.
frame_eye_medium :: proc(renderer:^Renderer,eye:[3]f32,depth:f32,clear:f32=0) {
    if renderer!=nil {gpu.frame_eye_medium(renderer,eye,depth,clear)}
}

// Relight cached hits when the bodies of media (frame_media) change. The
// optional world-space bounds enclose both the old and new positions.
frame_medium_changed :: gpu.frame_medium_changed

// The bodies of media of the next frame, highest priority first (water under its surface, the dry rooms that
// take it out of where they are), the pattern the sun takes under the surface of one (its caustics) and the
// band where the waves of a plane displace its surface around the camera: what every surface, medium and
// particle the sun lights takes of it, and the rays of lamps and probes on their way (render.frame_media).
// Ask in each frame they last.
MEDIA_BODIES :: gpu.MEDIA_BODIES
MEDIA_CUTS :: gpu.MEDIA_CUTS
MEDIA_ZONES :: gpu.MEDIA_ZONES
MEDIA_PATTERN_PLANES :: gpu.MEDIA_PATTERN_PLANES
Media_Body :: gpu.Media_Body
Media_Map :: gpu.Media_Map
Media_Shape :: gpu.Media_Shape
media_fill :: gpu.media_fill
Media_Zone :: gpu.Media_Zone
Media_Pattern :: gpu.Media_Pattern
Media_Band :: gpu.Media_Band
frame_media :: proc(renderer:^Renderer,bodies:[]Media_Body,pattern:Media_Pattern={},band:Media_Band={},zones:[]Media_Zone=nil) {
    if renderer!=nil {gpu.frame_media(renderer,bodies,pattern,band,zones)}
}

// The height of the surface of a solid of glass over an eye of the next frame, as the plugin that shapes it
// knows it (water on its waves): a pass whose camera is at that eye takes it to be in it while under that
// height, not under the top of its box; passes of other cameras keep the box. eye and top: in the world.
// object and owner: of its instance (Instance_Desc.object_id, copy_owner). Ask in each frame, for each eye.
// Each dry opening maps the world to a unit box centred at zero. A ray can cross several.
frame_solid_top :: proc(renderer:^Renderer,object,owner:u64,eye:[3]f32,top:f32,openings:[]Media_Body=nil) {
    if renderer!=nil {gpu.frame_solid_top(renderer,object,owner,eye,top,openings)}
}

// The decals the next frame projects into their boxes, the lower ones first,
// over the mesh decals: each view evaluates those it sees on the surfaces it
// shades, before their light. Ask in each frame they last.
frame_projected_decals :: proc(renderer:^Renderer,decals:[]Projected_Decal) {
    if renderer!=nil {gpu.frame_projected_decals(renderer,decals)}
}

// Tells the next frame that its Decal stage draws decals that emit: every
// view has the emission target. Ask in each frame that draws them.
frame_decal_emission :: proc(renderer:^Renderer) {
    if renderer!=nil {gpu.frame_decal_emission(renderer)}
}

// Query once per shader reload or program change when declaring simulation resources.
stage_compute_reads_normal :: gpu.stage_compute_reads_normal

// The pipeline of a stage, from the shaders in use; the renderer keeps it. 0
// while those shaders do not have its stages: ask again in each frame.
stage_pipeline :: proc(renderer:^Renderer,desc:Stage_Pipeline_Desc) -> Pipeline {
    return renderer!=nil?gpu.stage_pipeline(renderer,desc):0
}

pass_extension_data :: gpu.pass_extension_data
pass_post_finish :: gpu.pass_post_finish
pass_nested_add :: gpu.pass_nested_add
pass_mask_begin :: gpu.pass_mask_begin
pass_decal_begin :: gpu.pass_decal_begin
pass_decal_targets :: gpu.pass_decal_targets
pass_texture_shape :: gpu.pass_texture_shape
pass_vertices_begin :: gpu.pass_vertices_begin
pass_deformable :: gpu.pass_deformable
pass_pose_dirty :: gpu.pass_pose_dirty
pass_pose_active :: gpu.pass_pose_active
pass_skin_bones_bind :: gpu.pass_skin_bones_bind
pass_end :: gpu.pass_end
pass_pipeline :: gpu.pass_pipeline
pass_params :: gpu.pass_params
pass_upload :: gpu.pass_upload
pass_scissor :: gpu.pass_scissor
pass_draw :: gpu.pass_draw
pass_dispatch :: gpu.pass_dispatch
pass_timestamp :: gpu.pass_timestamp
pass_buffer :: gpu.pass_buffer
Batch_Target :: gpu.Batch_Target
pass_batch_target :: gpu.pass_batch_target
pass_texture_copy :: gpu.pass_texture_copy
pass_texture_bind :: gpu.pass_texture_bind
pass_texture_settle :: gpu.pass_texture_settle
pass_buffer_held :: gpu.pass_buffer_held
pass_buffer_write :: gpu.pass_buffer_write
pass_mesh_primitive_revision :: gpu.pass_mesh_primitive_revision
pass_mesh_primitive_areas :: gpu.pass_mesh_primitive_areas
pass_buffer_fill :: gpu.pass_buffer_fill
pass_dispatch_indirect :: gpu.pass_dispatch_indirect
pass_draw_indexed_indirect :: gpu.pass_draw_indexed_indirect
pass_draw_indirect :: gpu.pass_draw_indirect
pass_quad_indices :: gpu.pass_quad_indices
pass_rows_upload :: gpu.pass_rows_upload
pass_rows :: gpu.pass_rows
pass_counters :: gpu.pass_counters
pass_readback :: gpu.pass_readback
pass_opaque_begin :: gpu.pass_opaque_begin
pass_depth_pyramid :: gpu.pass_depth_pyramid
pass_depth_pyramid_build :: gpu.pass_depth_pyramid_build
// The next frame has up to `capacity` lights the plugin writes on the GPU
// (gpu.DYNAMIC_LIGHTS_MAX at most): lights without shadows, which a pass of
// its Simulate stage copies into the renderer (pass_dynamic_lights_copy) from
// a buffer of its own. Ask in each frame that has them; 0 asks for none.
frame_dynamic_lights :: proc(renderer:^Renderer,capacity:u32) {
    if renderer!=nil {gpu.frame_dynamic_lights(renderer,capacity)}
}
DYNAMIC_LIGHTS_MAX :: gpu.DYNAMIC_LIGHTS_MAX
pass_dynamic_lights_copy :: gpu.pass_dynamic_lights_copy
pass_opaque_pipeline :: gpu.pass_opaque_pipeline
pass_material_program :: gpu.pass_material_program
material_program :: gpu.material_program
pass_stage_pipeline :: gpu.pass_stage_pipeline
pass_mesh_programs :: gpu.pass_mesh_programs
pass_blend_begin :: gpu.pass_blend_begin
pass_distortion_begin :: gpu.pass_distortion_begin

// Lets go of a buffer of the plugin in a world (pass_buffer): the world goes,
// or will not be drawn again. False when the renderer had none of that name.
buffer_release :: proc(renderer:^Renderer,world:core.World_Id,name:string) -> bool {
    return renderer!=nil && gpu.buffer_release(renderer,world_key(world),name)
}

// Reads a buffer of the last frame synchronously, between frames.
buffer_read :: proc(renderer:^Renderer,world:core.World_Id,desc:Buffer_Desc,offset:u64,out:[]u8) -> bool {
    return gpu.extension_buffer_read(renderer,world_key(world),desc,offset,out)
}

// What a readback of the plugin in a world (pass_readback) brought back
// last, and the frame it is of; none until a frame that copied it is done.
// Valid until the next frame.
readback :: proc(renderer:^Renderer,world:core.World_Id,name:string) -> (data:[]u8,frame:u64,ok:bool) {
    if renderer==nil {return}
    return gpu.readback(renderer,world_key(world),name)
}

readback_release :: proc(renderer:^Renderer,world:core.World_Id,name:string) -> bool {
    return renderer!=nil && gpu.readback_release(renderer,world_key(world),name)
}

// The counters a pass bound under a name (pass_counters), as the frame two
// frames ago left them. False while no pass bound them.
counters :: proc(renderer:^Renderer,name:string) -> (values:[4]u32,ok:bool) {
    if renderer==nil {return}
    return gpu.renderer_counters(renderer,name)
}

// Bytes a buffer of a pass may span at most on this device.
max_storage_range :: proc(app:^host.App) -> u64 {return app.device!=nil?rhi.device_info(app.device).max_storage_range:0}

// The primitives of level 0 of a mesh (geometry.slang): CLUSTER_TRIANGLES a
// cluster, those past its own of no area. False for a mesh the renderer does not have.
mesh_primitive_count :: proc(renderer:^Renderer,mesh:Mesh_Handle) -> (count:u32,ok:bool) {
    if renderer==nil {return}
    return gpu.mesh_primitive_count(renderer,mesh)
}

// A program of a domain in the shaders in use, by name; nil without it.
program_find :: proc(a:^host.Assets,name:string,domain:Program_Domain) -> ^Program {
    if a==nil || a.renderer==nil {return nil}
    return gpu.program_find(a.renderer,name,domain)
}

// The program a material names, of whatever domain (a Surface, PostProcess or Sky program).
program_named :: proc(a:^host.Assets,name:string) -> ^Program {
    if a==nil || a.renderer==nil || name=="" {return nil}
    return gpu.program_named(a.renderer,name)
}

program_defaults :: gpu.program_defaults
program_parameter :: gpu.program_parameter
program_parameter_set :: gpu.program_parameter_set

// Where a quad of the world is in the view of a pass: the pixels its corners
// enclose, as x, y, width, height, or none (zero) when some corner is behind
// the eye and some is not: it may be anywhere. False when none of it is inside.
pass_quad_rect :: proc(pass:^Pass,corners:[4][3]f32) -> (rect:[4]i32,visible:bool) {
    low,high:=[2]f32{max(f32),max(f32)},[2]f32{min(f32),min(f32)}
    // Near the eye, reject only against a shared clip plane. Even an opening
    // exactly on the eye can cover the whole screen.
    left,right,bottom,top:=true,true,true,true
    near,front:=false,false
    for corner in corners {
        at:=origin_point(corner,pass.origin)-pass.camera.position
        clip:=pass.view_projection*[4]f32{at.x,at.y,at.z,1}
        front ||= clip.w>=0
        left &&= clip.x < -clip.w
        right &&= clip.x > clip.w
        bottom &&= clip.y < -clip.w
        top &&= clip.y > clip.w
        if clip.w<=1e-3 {near=true;continue}
        ndc:=clip.xy/clip.w
        low,high=linalg.min(low,ndc),linalg.max(high,ndc)
    }
    if !front || left || right || bottom || top {return {},false}
    if near {return {},true}
    width,height:=f32(pass.width),f32(pass.height)
    // The jitter of the view moves it by up to a pixel.
    x0,x1:=clamp((low.x*0.5+0.5)*width-2,0,width),clamp((high.x*0.5+0.5)*width+2,0,width)
    y0,y1:=clamp((0.5-high.y*0.5)*height-2,0,height),clamp((0.5-low.y*0.5)*height+2,0,height)
    rect={i32(x0),i32(y0),i32(math.ceil(x1))-i32(x0),i32(math.ceil(y1))-i32(y0)}
    return rect,rect.z>0 && rect.w>0
}

// A face a view looks into through a nested view (a mirror, the opening of a
// portal): the item it is of, its nested view and the pixels it covers.
Nested_Face :: struct {item:int,index:u32,rect:[4]i32}

// The faces of items the view of a pass looks into from their front, the
// nearest first, each with its nested view, as many as the view has room
// for. face gives the plane of an item relative to the origin of the pass,
// its corners in the world and the view it opens. The masks that give them
// their pixels are of the plugin.
pass_nested_faces :: proc(pass:^Pass,items:[]$T,face:proc(item:^T,origin:[3]f32) -> (plane:[4]f32,corners:[4][3]f32,view:Nested_View),faces:^[NESTED_VIEW_CAPACITY]Nested_Face) -> []Nested_Face {
    count:=nested_faces_nearest(pass,items,face,faces)
    for &f,i in faces[:count] {
        _,_,view:=face(&items[f.item],pass.origin)
        view.rect=f.rect
        if f.index=pass_nested_add(pass,view);f.index==0 {return faces[:i]}
    }
    return faces[:count]
}

// The faces of items in front of the eye of a pass, inside its view and not
// wholly behind its clip plane, the nearest first: from the eye to their middle, or along it for an orthographic one.
@(private)
nested_faces_nearest :: proc(pass:^Pass,items:[]$T,face:proc(item:^T,origin:[3]f32) -> (plane:[4]f32,corners:[4][3]f32,view:Nested_View),faces:^[NESTED_VIEW_CAPACITY]Nested_Face) -> (count:int) {
    distances:[NESTED_VIEW_CAPACITY]f32
    eye:=pass.eye
    for &item,at in items {
        plane,corners,_:=face(&item,pass.origin)
        height:=linalg.dot(plane.xyz,eye.xyz)+plane.w*eye.w
        if height<0 {continue}
        rect,visible:=pass_quad_rect(pass,corners)
        if !visible {continue}
        clip:=pass.camera.clip_plane
        shown:=clip=={}
        for corner in corners {shown||=linalg.dot(clip.xyz,origin_point(corner,pass.origin))+clip.w>0}
        if !shown {continue}
        center:=origin_point(0.25*(corners[0]+corners[1]+corners[2]+corners[3]),pass.origin)
        distance:=eye.w>0.5?linalg.length(center-eye.xyz):height
        place:=count
        for place>0 && distances[place-1]>distance {place-=1}
        if place>=len(faces) {continue}
        count=min(count+1,len(faces))
        for i:=count-1;i>place;i-=1 {faces[i],distances[i]=faces[i-1],distances[i-1]}
        faces[place],distances[place]=Nested_Face{item=at,rect=rect},distance
    }
    return
}

// The angular radius of the sun, radians, which gives its shadows their penumbra: that of the frame, never under
// the sun's own (gpu.SUN_RADIUS).
sun_radius :: proc(renderer:^Renderer) -> f32 {
    if renderer==nil {return gpu.SUN_RADIUS}
    return max(renderer.settings.sun_radius,gpu.SUN_RADIUS)
}

// The sun of the frame after selection, previews, height fade and game lighting.
sunlight :: proc(renderer:^Renderer) -> gpu.Sun_Desc {
    if renderer==nil {return {}}
    return renderer.scene.sun
}

// The mesh an instance of the renderer shows and where it draws it, a
// transform into the world, by its index (instance_object). False for an
// index the renderer does not have.
instance_placed :: proc(renderer:^Renderer,index:int) -> (mesh:Mesh_Handle,transform:matrix[4,4]f32,ok:bool) {
    if renderer==nil || index<0 {return}
    return gpu.scene_instance_placed(renderer,u32(index))
}

instance_pose :: proc(renderer:^Renderer,index:int) -> Pose_Handle {
    if renderer==nil || index<0 {return 0}
    return gpu.scene_instance_pose(renderer,u32(index))
}
// How wet an instance of the renderer is, by its index (instance_object): 0 dry to 1
// soaked. Every material darkens and smooths by it what is not metal, glass
// or unlit, and a program reads it in Mirai_Surface_Context.wet. It stays
// while the instance keeps its identity and changes neither its light nor
// its rays; one plugin gives it (water). False for an index the renderer does
// not have or a value that is not finite.
instance_wet_set :: proc(renderer:^Renderer,index:int,wet:f32) -> bool {
    return renderer!=nil && index>=0 && gpu.scene_set_instance_wet(renderer,u32(index),wet)
}
// Colors of every vertex of a mesh, by index in the mesh (the order of the
// vertices of its clusters, every level), that instances of it show in place
// of its own (instance_colors_set). False for none or without room.
colors_load :: proc(renderer:^Renderer,colors:[]u32) -> (Colors_Handle,bool) {
    if renderer==nil {return 0,false}
    return gpu.colors_load(renderer,colors)
}
// The instances that show them go back to the colors of their mesh.
colors_remove :: proc(renderer:^Renderer,colors:Colors_Handle) -> bool {
    return renderer!=nil && gpu.colors_remove(renderer,colors)
}
// Keeps an instance of the renderer out of the batches render_sync draws those
// that stay as they are with, from the next frame on: for an extension whose
// passes tell its pixels by its row or its object.
instance_alone :: proc(renderer:^Renderer,index:int) {
    if renderer!=nil && index>=0 {gpu.scene_instance_alone(renderer,u32(index))}
}
// The colors an instance of the renderer shows, by its index (instance_of),
// while it keeps its identity and its mesh; 0 gives it back those of its
// mesh. False for an index or colors the renderer does not have, or colors
// of another number of vertices than its mesh has.
instance_colors_set :: proc(renderer:^Renderer,index:int,colors:Colors_Handle) -> bool {
    return renderer!=nil && index>=0 && gpu.scene_set_instance_colors(renderer,u32(index),colors)
}
// Visual instances for this frame, without an entity of their own in the renderer.
instance_add :: proc(extras:^host.Frame_Extras,instances:..Instance_Desc) -> bool {return host.extras_instance_add(extras,..instances)}

Highlight_Levels :: gpu.Highlight_Levels

// The outline levels an instance shows something at, with the styles the
// renderer has now.
highlight_levels_shown :: proc(renderer:^Renderer) -> Highlight_Levels {return renderer!=nil?gpu.highlight_levels_shown(renderer):{}}

// The box of a mesh, in its own space.
mesh_bounds :: proc(renderer:^Renderer,mesh:Mesh_Handle) -> (bounds_min,bounds_max:[3]f32,ok:bool) {
    if renderer==nil {return}
    return gpu.mesh_bounds(renderer,mesh)
}

mesh_remove :: proc(renderer:^Renderer,mesh:Mesh_Handle) -> bool {
    return renderer!=nil && gpu.mesh_remove(renderer,mesh)
}

// Whether a mesh is not drawn yet because its geometry still goes to the GPU
// over frames: a large pose of skin_create, or a mesh a load took.
mesh_uploading :: proc(renderer:^Renderer,mesh:Mesh_Handle) -> bool {
    return renderer!=nil && gpu.mesh_uploading(renderer,mesh)
}

// Creates an external-deformer Pose_Slot sharing source's topology/clusters/DAG.
deformable_create :: proc(renderer:^Renderer,source:Mesh_Handle,first_level:u32=0,level0_only:=false) -> (Pose_Handle,bool) {
    if renderer==nil {return 0,false}
    return gpu.deformable_create(renderer,source,first_level,level0_only)
}

// Updates a deformable Pose_Slot's object-space bounds and marks it dirty.
deformable_update :: proc(renderer:^Renderer,pose:Pose_Handle,bounds_min,bounds_max:[3]f32,reach:f32=0) -> bool {
    return renderer!=nil && gpu.deformable_update(renderer,pose,bounds_min,bounds_max,reach)
}

pose_remove :: proc(renderer:^Renderer,pose:Pose_Handle) -> bool {
    return renderer!=nil && gpu.pose_remove(renderer,pose)
}

pose_valid :: proc(renderer:^Renderer,pose:Pose_Handle) -> bool {
    return renderer!=nil && gpu.pose_valid(renderer,pose)
}

pose_dirty :: proc(renderer:^Renderer,pose:Pose_Handle) -> bool {
    return renderer!=nil && gpu.pose_dirty(renderer,pose)
}

pose_mark_external_read :: proc(renderer:^Renderer,pose:Pose_Handle) {
    if renderer!=nil {gpu.pose_mark_external_read(renderer,pose)}
}

pose_source :: proc(renderer:^Renderer,pose:Pose_Handle) -> Mesh_Handle {
    return renderer!=nil?gpu.pose_source(renderer,pose):0
}

pose_header_word :: proc(renderer:^Renderer,pose:Pose_Handle) -> u32 {
    return renderer!=nil?gpu.pose_header_word(renderer,pose):gpu.GPU_NONE
}

pose_ray_cut_set :: proc(renderer:^Renderer,pose:Pose_Handle,cut:u32,pinned:=true) -> bool {
    return renderer!=nil && gpu.pose_ray_cut_set(renderer,pose,cut,pinned)
}

pose_skin_attach :: proc(renderer:^Renderer,pose:Pose_Handle,influences:[]Skin_Influence,joint_count:u32,morph:Morph_Data={},part:=false) -> bool {
    return renderer!=nil && gpu.pose_skin_attach(renderer,pose,influences,joint_count,morph,part)
}

pose_skin_detach :: proc(renderer:^Renderer,pose:Pose_Handle) -> bool {
    return renderer!=nil && gpu.pose_skin_detach(renderer,pose)
}

pose_deform_attach :: proc(renderer:^Renderer,pose:Pose_Handle) -> bool {
    return renderer!=nil && gpu.pose_deform_attach(renderer,pose)
}

pose_deform_detach :: proc(renderer:^Renderer,pose:Pose_Handle) -> bool {
    return renderer!=nil && gpu.pose_deform_detach(renderer,pose)
}

pose_recompute_tangents_set :: proc(renderer:^Renderer,pose:Pose_Handle,enabled:bool) -> bool {
    return renderer!=nil && gpu.pose_recompute_tangents_set(renderer,pose,enabled)
}

pose_recompute_tangents :: proc(renderer:^Renderer,pose:Pose_Handle) -> bool {
    return renderer!=nil && gpu.pose_recompute_tangents(renderer,pose)
}

pose_topology :: proc(renderer:^Renderer,pose:Pose_Handle,positions:^[dynamic][3]f32,colors:^[dynamic]u32,indices:^[dynamic]u32) -> bool {
    return renderer!=nil && gpu.pose_topology(renderer,pose,positions,colors,indices)
}

mesh_level0_primitives :: proc(renderer:^Renderer,mesh:Mesh_Handle,positions:^[dynamic][3]f32,normals:^[dynamic][3]f32,indices:^[dynamic]u32,primitives:^[dynamic]u32,colors:^[dynamic]u32=nil) -> bool {
    return renderer!=nil && gpu.mesh_level0_primitives(renderer,mesh,positions,normals,indices,primitives,colors)
}

// Persistent GPU bone transform buffer range for a skinned Pose_Slot (Skin_Joint
// elements: current+previous 3x4 rows). VFX and extensions can read directly
// from skin_bones_buffer / pass_skin_bones_bind without depending on animation.
skin_bones_range :: proc(renderer:^Renderer,pose:Pose_Handle) -> (first,count:u32,ok:bool) {
    if renderer==nil {return 0,0,false}
    return gpu.skin_bones_range(renderer,pose)
}

Skin_Influence :: gpu.Skin_Influence
Morph_Data :: gpu.Morph_Data
Morph_Range :: gpu.Morph_Range
Morph_Delta :: gpu.Morph_Delta
Skin_Part_Pose :: gpu.Skin_Part_Pose

// Creates a skinned Pose_Slot over source without cloning its mesh data.
skin_create :: proc(renderer:^Renderer,source:Mesh_Handle,influences:[]Skin_Influence,joint_count:u32,morph:Morph_Data={},part:=false,first_level:u32=0) -> (Pose_Handle,bool) {
    if renderer==nil {return 0,false}
    return gpu.skin_create(renderer,source,influences,joint_count,morph,part,first_level)
}

// Updates a skinned Pose_Slot's bone palette, morph weights, and optional part palette.
skin_update :: proc(renderer:^Renderer,pose:Pose_Handle,palette:[]matrix[4,4]f32,reset_motion:=false,morph_weights:[]f32=nil,part:Skin_Part_Pose={}) -> bool {
    return renderer!=nil && gpu.skin_update(renderer,pose,palette,reset_motion,morph_weights,part)
}

Batch_Handle :: gpu.Batch_Handle
Batch_Status :: gpu.Batch_Status
Batch_Desc :: gpu.Batch_Desc
Batch_Instance :: gpu.Batch_Instance
Batch_Flag :: gpu.Batch_Flag
Batch_Flags :: gpu.Batch_Flags
BATCH_INDICES_MAX :: gpu.BATCH_INDICES_MAX
batch_instance :: gpu.batch_instance
batch_instance_unpack :: gpu.batch_instance_unpack
batch_color :: gpu.batch_color
BATCH_COLOR_PLAIN :: gpu.BATCH_COLOR_PLAIN

// The key the renderer knows a world by (gpu.scene_world): the frames draw
// the batches of the world shown.
world_key :: proc "contextless" (id:core.World_Id) -> u64 {return u64(id.generation)<<32|u64(id.index)}

// Gives a batch of the world `world` its mesh, materials, how it is drawn and
// traced, its instances (Batch_Instance, 24 bytes each) and, or none, what
// each of them shows of its own (batch_color, a word each) and four numbers
// of each its Surface programs read (Mirai_Surface_Context.custom): a new one
// for handle 0, or the one handle names, which keeps it. A load transaction;
// the error says what is wrong and how to fix it, and changes nothing. A
// batch stays until batch_remove, or until the renderer forgets every batch
// (batches_epoch).
batch_set :: proc(renderer:^Renderer,world:core.World_Id,handle:Batch_Handle,desc:Batch_Desc,instances:[]Batch_Instance,colors:[]u32=nil,custom:[][4]f32=nil) -> (Batch_Handle,string) {
    if renderer==nil {return handle,"batch_set: there is no renderer"}
    return gpu.batch_set(renderer,handle,world_key(world),desc,instances,colors,custom)
}

// Prepares a new batch without drawing it or changing light, rays or picking.
// Give one bounded block per call. batch_remove cancels it.
batch_stage :: proc(renderer:^Renderer,world:core.World_Id,desc:Batch_Desc,instances:[]Batch_Instance,colors:[]u32=nil,custom:[][4]f32=nil) -> (Batch_Handle,string) {
    if renderer==nil {return 0,"batch_stage: there is no renderer"}
    return gpu.batch_stage(renderer,world_key(world),desc,instances,colors,custom)
}

// A block can be ready in the update that staged it. Check every block
// before publishing any, in one update between frames. Give both calls
// initial only when there is no previous version to keep if a native build
// fails. Cancel the replacement with batch_remove if any block failed.
batch_status :: proc(renderer:^Renderer,handle:Batch_Handle,initial:=false) -> Batch_Status {
    if renderer==nil {return .Failed}
    return gpu.batch_status(renderer,handle,initial)
}

batch_publish :: proc(renderer:^Renderer,handle:Batch_Handle,initial:=false) {
    if renderer!=nil {gpu.batch_publish(renderer,handle,initial)}
}

// Gives a batch of the world `world` whose instances the GPU writes in each
// view (the Instances stage, pass_batch_target) its mesh, materials, how it is
// drawn, room for capacity instances and the box of the world they stay in, as
// drawn: a new one for handle 0, or the one handle names, which keeps it. No
// ray meets it; of the Batch_Flags it takes Casts_Shadow, for the sun alone,
// and Moving, for instances that move: its stage also writes where each was in
// the frame before (Batch_Target.previous), so TAA and upscalers follow it.
// max_scale: the largest scale its stage writes along an axis of an instance,
// of one without a basis: one written larger loses its shadow in the far
// levels of the sun. A load transaction when its room changes; one of the same
// room takes no memory. The error says what is wrong and how to fix it, and
// changes nothing.
batch_reserve :: proc(renderer:^Renderer,world:core.World_Id,handle:Batch_Handle,desc:Batch_Desc,capacity:u32,low,high:[3]f32,max_scale:f32=1) -> (Batch_Handle,string) {
    if renderer==nil {return handle,"batch_reserve: there is no renderer"}
    return gpu.batch_reserve(renderer,handle,world_key(world),desc,capacity,low,high,max_scale)
}

Ground_Chunk :: gpu.Ground_Chunk
Ground_Place :: gpu.Ground_Place
GROUND_CHUNKS_MAX :: gpu.GROUND_CHUNKS_MAX

// Registers a chunk of the ground of the world shown, so that what stands on
// it reads its color (mirai_ground_color of the material programs): the
// instance that draws it (instance_of, or how many the world draws plus the
// index of a visual instance of the frame), the square of the world it covers,
// GROUND_TEXELS samples a side, at every height or in a slab of them, and a
// revision that changes when what it shows does. The renderer bakes it, and again with another revision. The
// chunks are those of one regular grid; every one is given again when the
// indices of the instances change (instance_revision). False for a chunk off
// that grid, with the error of the renderer, and for one past the chunks the
// renderer keeps at once, which reads as ground without a color.
ground_chunk_set :: proc(renderer:^Renderer,world:core.World_Id,chunk:Ground_Chunk) -> bool {
    if renderer==nil {return false}
    chunk:=chunk
    chunk.instance=gpu.scene_instance_at(renderer,chunk.instance)
    return gpu.ground_chunk_set(renderer,world_key(world),chunk)
}

// Lets go of the chunk at a place; false without one.
ground_chunk_remove :: proc(renderer:^Renderer,world:core.World_Id,place:Ground_Place) -> bool {
    return renderer!=nil && gpu.ground_chunk_remove(renderer,world_key(world),place)
}

// False for a handle that names no batch.
batch_remove :: proc(renderer:^Renderer,handle:Batch_Handle) -> bool {
    return renderer!=nil && gpu.batch_remove(renderer,handle)
}

// How much of their sway (Batch_Desc.sway) the batches that sway in `wind`
// take now, 0 (still) to 1. False for a share out of that range.
batches_wind :: proc(renderer:^Renderer,wind:u32,share:f32) -> bool {
    return renderer!=nil && gpu.batches_wind(renderer,wind,share)
}

// Metres from the eye the wind moves what sways within (gpu.Settings.deformation_distance,
// Graphics_Settings.wind); 0: the wind moves nothing, nor without a renderer.
wind_distance :: proc(renderer:^Renderer) -> f32 {return renderer!=nil?gpu.wind_distance(&renderer.settings):0}

// Changes when the renderer forgets every batch, along with every mesh (a
// scene loaded again): those who keep batches set them again.
batches_epoch :: proc(renderer:^Renderer) -> u64 {return renderer!=nil?gpu.batches_epoch(renderer):0}

Batch_Info :: gpu.Batch_Info
Batch_Hit :: gpu.Batch_Hit

// Changes when a batch comes, goes or is set again: what an extension that
// goes through the batches compares to know when to go through them again.
batches_revision :: proc(renderer:^Renderer) -> u64 {return renderer!=nil?gpu.batches_revision(renderer):0}

// The records of the batches, to go through them with batch_info.
batch_records :: proc(renderer:^Renderer) -> int {return renderer!=nil?gpu.batch_records(renderer):0}

// The batch of a record: its handle, world, description and count of
// instances. False for a record that holds none.
batch_info :: proc(renderer:^Renderer,index:int) -> (info:Batch_Info,ok:bool) {
    if renderer==nil {return}
    return gpu.batch_info(renderer,index)
}

// The instance of a batch of a world a ray of the world meets first within
// max_distance, on the triangles of its mesh at rest.
batch_ray :: proc(renderer:^Renderer,world:core.World_Id,origin,direction:[3]f32,max_distance:f32) -> (hit:Batch_Hit,found:bool) {
    if renderer==nil {return}
    return gpu.batch_ray(renderer,world_key(world),origin,direction,max_distance)
}

// The mesh, materials and tint of a batch from what a Mesh_Renderer shows with
// its Material_Values and Material_Slots, as an entity with them would be drawn:
// a mesh made at run time (host.assets_mesh_generate) with values by name over
// the default material (alpha_mode, maps.mask, base_color...) is a batch of
// its own look. Its instances hold no values of their own, as those of an
// entity do: the rows of the batch take them, derived once and kept while the
// batch draws with them. The color of the values is the tint of the batch.
// False while its mesh is not loaded.
batch_desc :: proc(a:^host.Assets,static:Mesh_Renderer,values:=MATERIAL_VALUES_DEFAULT,slots:=Material_Slots{}) -> (desc:Batch_Desc,ok:bool) {
    values:=values
    instance:=mesh_instance(a,static,1,values,nil,slots) or_return
    desc={mesh=instance.mesh,material=instance.material,slot_materials=instance.slot_materials,tint=instance.tint}
    mesh:=static.mesh!={}?host.assets_mesh(a,static.mesh):host.assets_shape(a,static.shape)
    if mesh.slot_count==0 {
        if material_values_slot(&values,0) {desc.material=Material_Handle(batch_row(a,u32(desc.material),&values,0))}
        return desc,true
    }
    for slot in 0..<int(mesh.slot_count) {
        if material_values_slot(&values,slot) {desc.slot_materials[slot]=batch_row(a,mesh_slot_row(a,static,slots,&instance,u32(slot)),&values,slot)+1}
    }
    return desc,true
}

// The row a slot of a batch draws with: that of the material it shows with
// the values an entity gives the slot over it, which an instance of a batch
// does not hold.
@(private)
batch_row :: proc(a:^host.Assets,row:u32,values:^Material_Values,slot:int) -> u32 {
    given:=host.assets_material_values(a,row)
    material_values_apply(a,&given,values,slot)
    derived,made:=host.assets_material_derive(a,given)
    return derived if made else row
}

// Whether the renderer draws what a Mesh_Renderer shows as its assets say:
// its mesh loaded and each material it shows settled
// (host.assets_material_settled), as mesh_instance takes them. What captures
// an image of it once (an impostor) waits for that.
mesh_renderer_settled :: proc(a:^host.Assets,static:Mesh_Renderer,slots:=Material_Slots{}) -> bool {
    if a==nil || a.renderer==nil {return true}
    mesh:=static.mesh!={}?host.assets_mesh(a,static.mesh):host.assets_shape(a,static.shape)
    if mesh==nil || mesh.handle==host.ASSETS_MESH_NONE {return false}
    for slot in 0..<max(int(mesh.slot_count),1) {
        if !host.assets_material_settled(a,slot_material(static,slots,mesh,slot)) {return false}
    }
    return true
}

Impostor_Part :: gpu.Impostor_Part
Impostor_Images :: gpu.Impostor_Images
IMPOSTOR_GRID_MAX :: gpu.IMPOSTOR_GRID_MAX
IMPOSTOR_SIDE_MAX :: gpu.IMPOSTOR_SIDE_MAX
impostor_direction :: gpu.impostor_direction
impostor_fold :: gpu.impostor_fold
impostor_unfold :: gpu.impostor_unfold
impostor_axes :: gpu.impostor_axes
impostor_images_destroy :: gpu.impostor_images_destroy
impostor_dilate :: gpu.impostor_dilate
impostor_transmission :: gpu.impostor_transmission

// The frames of an octahedral impostor of some meshes (gpu.impostor_capture),
// read back: a blocking transaction between frames. impostor_dilate fills
// what they do not cover, anywhere, as a job does.
impostor_capture :: proc(renderer:^Renderer,parts:[]Impostor_Part,grid,frame:u32,allocator:=context.allocator) -> (images:Impostor_Images,ok:bool) {
    if renderer==nil {return}
    return gpu.impostor_capture(renderer,parts,grid,frame,allocator)
}

// The triangles of the first level of a mesh, in its space, appended:
// positions, and three indices into them a triangle. False for a mesh the
// renderer does not have.
mesh_triangles :: proc(renderer:^Renderer,mesh:Mesh_Handle,positions:^[dynamic][3]f32,indices:^[dynamic]u32) -> bool {
    return renderer!=nil && gpu.mesh_triangles(renderer,mesh,positions,indices)
}

Texture_Desc :: gpu.Texture_Desc
Texture_Data :: gpu.Texture_Data
texture_data_destroy :: gpu.texture_data_destroy

// The levels texture_add would give an image, built apart from the renderer,
// as a job does: max_size is texture_max_size, read before on the main thread.
texture_build :: gpu.texture_build

// The side of the first level of the textures the renderer takes now.
texture_max_size :: proc(renderer:^Renderer) -> int {return renderer!=nil?gpu.texture_limits(renderer).max_size:0}

// Gives the renderer the levels texture_build built: the second half of
// texture_add. A load transaction; texture_remove frees it.
texture_add_built :: proc(renderer:^Renderer,data:Texture_Data,name:string) -> (Texture_Handle,bool) {
    if renderer==nil {return 0,false}
    return gpu.texture_add_data(renderer,data,name)
}

// An image of the texture table from RGBA8 pixels, with its levels: what
// shaders read at texture_index. A load transaction; texture_remove frees it.
texture_add :: proc(renderer:^Renderer,desc:Texture_Desc) -> (Texture_Handle,bool) {
    if renderer==nil {return 0,false}
    return gpu.texture_add(renderer,desc)
}

texture_remove :: proc(renderer:^Renderer,texture:Texture_Handle) -> bool {
    return renderer!=nil && gpu.texture_remove(renderer,texture)
}

// A texture whose rows the passes of a plugin copy from its
// buffers (pass_texture_copy) or the CPU writes in any frame (texture_write
// of a generated one, host.extras_texture_write), and materials read at
// texture_index: RGBA8 (srgb: color), R8, RGBA16 or RGBA16F, of the pixels
// or of zeros without them. Additional mip levels start clear and are
// supplied by pass_texture_copy. With storage (R8, RGBA8 without srgb or
// RGBA16F), the dispatches of a plugin write its levels in place instead
// (pass_texture_bind, then pass_texture_settle). A load transaction.
// texture_remove frees it.
texture_add_dynamic :: proc(renderer:^Renderer,width,height:u32,format:asset.Texture_Format,srgb:bool,name:string,pixels:[]u8=nil,levels:u32=1,storage:=false) -> (Texture_Handle,bool) {
    if renderer==nil {return 0,false}
    return gpu.texture_add_dynamic(renderer,width,height,format,srgb,name,pixels,levels,storage)
}

// Rows of a dynamic texture generated by the assets (host.assets_texture_generate
// with writable) written in this frame, before its passes: rows is the first and
// how many, zero all of them, texels tightly packed from the top and kept until
// the frame is drawn. False, with the error of the renderer saying why, for an
// id that is not a dynamic texture, rows past its bottom, texels that are not
// width * rows * texel size bytes or an RGBA16F half float that is not finite;
// false without it, counted in host.Frame_Extras.dropped, without room for
// another write in the frame (host.FRAME_TEXTURE_WRITES).
texture_write :: proc(extras:^host.Frame_Extras,a:^host.Assets,id:base.Asset_Id,texels:[]u8,rows:=[2]u32{}) -> bool {
    if extras==nil || a==nil || a.renderer==nil {return false}
    write:=gpu.Texture_Write{host.assets_texture_generated(a,id),texels,rows}
    return gpu.texture_write_valid(a.renderer,write) && host.extras_texture_write(extras,write.texture,texels,rows)
}

// The size of the first level of a texture; zero for one that is gone.
texture_size :: proc(renderer:^Renderer,texture:Texture_Handle) -> [2]u32 {return renderer!=nil?gpu.texture_size(renderer,texture):{}}

// Keeps the levels of a texture from mip on while a frame binds it for a shader
// that reports no level it samples (texture_feedback of scene.slang): asked
// every frame, before it or in a pass.
texture_demand :: proc(renderer:^Renderer,texture:Texture_Handle,mip:=u8(0)) {if renderer!=nil {gpu.texture_demand(renderer,texture,mip)}}

// Where shaders read a texture of the table (material_textures of scene.slang).
texture_index :: proc "contextless" (texture:Texture_Handle) -> u32 {return u32(gpu.TEXTURE_RESERVED)+u32(texture)-1 if texture!=0 else max(u32)}

// How many times the vertices of the scene were made again: what was written
// in a deformable before is gone, and it is to be written again.
vertices_made :: proc(renderer:^Renderer) -> u64 {return renderer!=nil?gpu.vertices_made(renderer):0}

// An entry of the texture table for what a camera sees, which a material
// shows as any other color texture. Black until view_texture_draw draws it.
// A load transaction between frames.
view_texture_add :: proc(renderer:^Renderer,width,height:u32,name:string) -> (Texture_Handle,bool) {
    if renderer==nil {return 0,false}
    return gpu.view_texture_add(renderer,width,height,name)
}

view_texture_remove :: proc(renderer:^Renderer,texture:Texture_Handle) -> bool {
    return renderer!=nil && gpu.view_texture_remove(renderer,texture)
}

// An entry of the texture table that frames draw UI into
// (host.extras_ui_texture_draw), or with effects what extensions draw at the
// Effect stage (host.extras_effect_view_add); a material or the UI shows it as
// any color texture. A load transaction between frames.
ui_texture_add :: proc(renderer:^Renderer,width,height:u32,name:string,effects:=false) -> (Texture_Handle,bool) {
    if renderer==nil {return 0,false}
    return gpu.ui_texture_add(renderer,width,height,name,effects)
}

ui_texture_remove :: proc(renderer:^Renderer,texture:Texture_Handle) -> bool {
    return renderer!=nil && gpu.ui_texture_remove(renderer,texture)
}

// Where a ray meets a mesh placed by transform, its first texture
// coordinates there and the normal it meets, against the ray (gpu.mesh_ray).
// ok false for a miss or without a renderer.
mesh_ray :: proc(renderer:^Renderer,mesh:Mesh_Handle,transform:matrix[4,4]f32,origin,direction:[3]f32,limit:=max(f32)) -> (distance:f32,uv:[2]f32,normal:[3]f32,ok:bool) {
    if renderer==nil {return}
    return gpu.mesh_ray(renderer,mesh,transform,origin,direction,limit)
}

// Makes what mesh_ray meets a mesh with when the renderer keeps no software
// tree of it, for a mesh a ray meets in many frames (gpu.mesh_ray_prepare).
mesh_ray_prepare :: proc(renderer:^Renderer,mesh:Mesh_Handle) -> bool {
    return renderer!=nil && gpu.mesh_ray_prepare(renderer,mesh)
}

mesh_ray_release :: proc(renderer:^Renderer,mesh:Mesh_Handle) {
    if renderer!=nil {gpu.mesh_ray_release(renderer,mesh)}
}

// What the depth probes of the last frame the GPU finished read (host.extras_depth_probe_add).
depth_probes :: proc(renderer:^Renderer) -> []gpu.Depth_Probe_Result {
    return renderer!=nil?gpu.renderer_depth_probes(renderer):nil
}

// Reads back the image a frame last drew into a texture of view_texture_add
// (RGBA8, its size; the caller frees it). Blocks until the GPU is idle;
// between frames. False while no frame has drawn it.
view_texture_capture :: proc(renderer:^Renderer,texture:Texture_Handle,allocator:=context.allocator) -> (pixels:[]u8,width,height:int,ok:bool) {
    if renderer==nil {return}
    return gpu.view_texture_capture(renderer,texture,allocator)
}

// Draws a view into a texture of view_texture_add in this frame, before the
// views of the window, with a pipeline (0: Full). cut: what it kept from its
// last image does not belong to this one. readback: the image comes back to
// the CPU (view_texture_pixels). False without room for another view.
view_texture_draw :: proc(extras:^host.Frame_Extras,texture:Texture_Handle,view:core.View,width,height:u32,cut:=false,pipeline:=Render_Pipeline(0),readback:=false) -> bool {
    return host.extras_texture_view_add(extras,{
        camera=host.camera_from_view(view),camera_cut=cut,rect={0,0,i32(width),i32(height)},texture=texture,pipeline=pipeline,readback=readback,
    })
}

// The image the last frame done drew into a texture with view_texture_draw
// and readback (RGBA8, the size of the texture), and that frame + 1 of the
// renderer; none until such a frame is done, which takes a few frames. It
// does not wait for the GPU. Valid until the next frame.
view_texture_pixels :: proc(renderer:^Renderer,texture:Texture_Handle) -> (pixels:[]u8,frame:u64,ok:bool) {
    if renderer==nil {return}
    return gpu.view_texture_pixels(renderer,texture)
}

// The GPU time of the last frame the GPU finished, on the clock of
// time.tick_now: one interval per pass while host.profile_request (or a
// recording) asks for them, else one "frame" interval. Valid until the next frame.
gpu_timings :: proc(renderer:^Renderer) -> []Gpu_Timing {return renderer!=nil?gpu.renderer_stats(renderer).timings:nil}

gpu_backend :: proc(app:^host.App) -> (backend:Gpu_Backend,ok:bool) {
    if app.device==nil {return}
    return rhi.device_info(app.device).backend,true
}
