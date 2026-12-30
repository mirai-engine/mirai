package render

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "mirai:asset"
import "mirai:core"
import scene "mirai:engine/scene"
import volume "mirai:engine/volume"
import "mirai:host"
import gpu "mirai:render"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"

// What is drawn: meshes, lights, the camera, the sky and the effects of the
// image. render_sync brings the renderer of the application up to the world
// it runs on by what changed in it: nothing when no table it reads changed,
// and otherwise the instances and the lights of the rows written, added or
// gone.

POST_PROCESS_CAPACITY :: 8
MATERIAL_VALUES_CAPACITY :: gpu.INSTANCE_VALUES_MAX // values among all the slots
MATERIAL_VALUES_TEXTURES :: 8
HIGHLIGHT_LEVELS :: gpu.HIGHLIGHT_LEVELS
OUTLINE_STYLES :: gpu.OUTLINE_STYLES

Shape :: host.Shape

// mesh, when set, wins over the primitive shape. The mesh comes with its
// materials, one a slot. material, when set, shows in place of all of them,
// and is the one a shape shows; what an entity shows slot by slot is its
// Material_Slots. Shared: the game and the libraries that make what they draw
// (terrain chunks, broken pieces) write it, each on its own entities.
@(component,shared,description="Draws a mesh or primitive. Its material, when set, replaces those the mesh came with; a Material_Slots replaces them slot by slot. A skinned mesh references its skeleton through the mesh asset.")
Mesh_Renderer :: struct {
    mesh:base.Asset_Id,
    material:base.Asset_Id,
    shape:Shape,
    shadows:bool, // it casts shadows; off, light goes through it and it is still seen, by the eye and by rays
}

MESH_RENDERER_DEFAULT :: Mesh_Renderer{shape=.Cube,shadows=true}

// The material an entity shows in a slot of its mesh in place of the one the
// mesh came with, and of the material of its Mesh_Renderer; zero keeps it. A
// mesh without slots shows that of slot 0. An entity that shows its mesh as
// it came has none: it is the range of its overrides, and costs nothing
// without them.
@(component,shared,description="The materials this entity shows slot by slot in place of those its mesh came with. A slot left empty keeps its own.")
Material_Slots :: struct {
    materials:[asset.MESH_MAX_SLOTS]base.Asset_Id,
}

// The material a Mesh_Renderer shows in a slot of its mesh: the one slots
// gives it, else its material, else the one the mesh came with (none for a
// slot the mesh lacks, a shape or a mesh not loaded). mesh_instance draws it
// so.
slot_material :: proc "contextless" (static:Mesh_Renderer,slots:Material_Slots,mesh:^host.Assets_Mesh,slot:int) -> base.Asset_Id {
    if slot>=0 && slot<len(slots.materials) && slots.materials[slot]!={} {return slots.materials[slot]}
    if static.material!={} {return static.material}
    if mesh!=nil && slot>=0 && slot<int(mesh.slot_count) {return mesh.slot_materials[slot]}
    return {}
}

// Not drawn, nor what hangs from it.
@(component,description="Hides this entity and its descendants from rendering.")
Hidden :: struct {}

// Hides the entity and what hangs from it, or shows them again, at the end of
// the function. A UI_Screen is shown and hidden this way.
set_hidden :: proc(table:^core.Table(Hidden),e:core.Entity,hidden:bool) {
    if e==core.NONE || core.has(table,e)==hidden {return}
    if hidden {core.add(table,e,Hidden{})} else {core.remove(table,e)}
}

// Its mesh is drawn by something else: the pieces of a broken destructible.
// The library that draws it instead adds and removes it.
@(component,life="runtime",description="The mesh is rendered by another system, such as destructible fragments.")
Drawn_Elsewhere :: struct {}

// Every light shines toward -Z of its entity, as a camera looks, and its
// shape follows the scale of its entity, as a mesh does. Units are those of
// KHR_lights_punctual: an intensity in candela is what it gives a point far
// along its axis whatever its size. Its indirect and scattering leave what it
// lights directly as it is.

// The renderer takes the first one on that is not hidden.
@(component,single,replicated,description="Lights the whole scene from one direction, as the sun. Only one shines: turning one on turns off the one that shone, which shines again when it goes off.")
Sun :: struct {
    color:[3]f32 `mirai:"color"`,
    illuminance:f32 `mirai:"min=0,unit=lx"`,
    disc:bool, // the sun is seen in the sky
    shadows:bool, // it casts shadows; off, its light goes through everything and costs no shadow work
    indirect:f32 `mirai:"min=0"`,   // multiplies the part of its light that bounces (the GI): 1 as it gives it
    scattering:f32 `mirai:"min=0"`, // multiplies the part of its light a fog scatters
    height_fade:Sun_Height_Fade `mirai:"section=Height"`,
}

SUN_DEFAULT :: Sun{color={1,0.96,0.9},illuminance=100000,disc=true,shadows=true,indirect=1,scattering=1} // a clear noon

// A choice of art for a vertical world: the sun dims with the height of the
// view, from its illuminance at start to minimum times it at end and past it.
// The light of each layer comes from its own lights and volumes.
Sun_Height_Fade :: struct {
    enabled:bool,
    start:f32 `mirai:"unit=m"`, // the height of the view where it starts to dim
    end:f32 `mirai:"unit=m"`,   // where it reaches minimum, above or below start
    minimum:f32 `mirai:"min=0,max=1"`, // of its illuminance
}

// What multiplies the illuminance of a sun seen from a height: a step of
// SUN_FADE_STEPS of the way from start to end, so a view that moves a little
// lights the scene again only when the step changes.
sun_height_factor :: proc "contextless" (fade:Sun_Height_Fade,height:f32) -> f32 {
    if !fade.enabled || fade.start==fade.end {return 1}
    t:=math.round(clamp((height-fade.start)/(fade.end-fade.start),0,1)*SUN_FADE_STEPS)/SUN_FADE_STEPS
    return 1+(clamp(fade.minimum,0,1)-1)*t
}
SUN_FADE_STEPS :: 256

// A sphere of radius, drawn out into a tube of length along +X of its entity.
// The scale of the entity sizes neither.
@(component,shared,description="Lights all around from a sphere, or from a tube along its +X when it has a length.")
Point_Light :: struct {
    color:[3]f32 `mirai:"color"`,
    intensity:f32 `mirai:"min=0,unit=cd"`,
    range:f32 `mirai:"min=0,unit=m"`,
    radius:f32 `mirai:"min=0,unit=m"`, // of the sphere, or of the tube, that glows; it softens shadows and widens highlights
    length:f32 `mirai:"min=0,unit=m"`, // of the tube along +X, between the centers of its ends; 0: a sphere
    shadows:bool, // it casts shadows; off, its light goes through everything and costs no shadow work
    indirect:f32 `mirai:"min=0"`,   // multiplies the part of its light that bounces (the GI): 1 as it gives it
    scattering:f32 `mirai:"min=0"`, // multiplies the part of its light a fog scatters
}

POINT_LIGHT_DEFAULT :: Point_Light{color={1,0.92,0.8},intensity=1000,range=20,radius=0.05,shadows=true,indirect=1,scattering=1} // a 1000 W bulb

// A point light that lights a cone around -Z of its entity.
@(component,shared,description="Lights a cone in front of it, from a sphere, or from a tube along its +X when it has a length.")
Spot_Light :: struct {
    color:[3]f32 `mirai:"color"`,
    intensity:f32 `mirai:"min=0,unit=cd"`,
    range:f32 `mirai:"min=0,unit=m"`,
    radius:f32 `mirai:"min=0,unit=m"`, // of the sphere, or of the tube, that glows; it softens shadows and widens highlights
    length:f32 `mirai:"min=0,unit=m"`, // of the tube along +X, between the centers of its ends; 0: a sphere
    angle:f32 `mirai:"angle,min=0.0174532,max=1.5533431"`, // from its axis to the edge, 1° to 89°
    inner:f32 `mirai:"min=0,max=1"`, // the share of angle it shines whole within, fading out from there to the edge: 1 a hard edge, 0 a fade from its axis
    texture:base.Asset_Id `mirai:"kind=.tex"`, // an image across its cone, as a slide in a projector seen from behind it: it multiplies its color where it falls; none: its color alone
    shadows:bool, // it casts shadows; off, its light goes through everything and costs no shadow work
    indirect:f32 `mirai:"min=0"`,   // multiplies the part of its light that bounces (the GI): 1 as it gives it
    scattering:f32 `mirai:"min=0"`, // multiplies the part of its light a fog scatters
}

SPOT_LIGHT_DEFAULT :: Spot_Light{color={1,0.92,0.8},intensity=5000,range=20,radius=0.05,angle=mm.PI/6,inner=0.8,shadows=true,indirect=1,scattering=1}

// The unit square of its entity, x by y; it lights the side its -z faces, so
// a larger one gives more light.
@(component,shared,description="Lights from the unit square of its entity, on the side -Z faces. Its scale sizes it.")
Rect_Light :: struct {
    color:[3]f32 `mirai:"color"`,
    luminance:f32 `mirai:"min=0,unit=nit"`,
    range:f32 `mirai:"min=0,unit=m"`,
    texture:base.Asset_Id `mirai:"kind=.tex"`, // an image across its face, seen from the side it lights: it multiplies its color where each part of it shines, in place of a Light_Emission; none: its color alone
    shadows:bool, // it casts shadows; off, its light goes through everything and costs no shadow work
    indirect:f32 `mirai:"min=0"`,   // multiplies the part of its light that bounces (the GI): 1 as it gives it
    scattering:f32 `mirai:"min=0"`, // multiplies the part of its light a fog scatters
}

RECT_LIGHT_DEFAULT :: Rect_Light{color={1,0.92,0.8},luminance=5000,range=20,shadows=true,indirect=1,scattering=1} // a bright LED panel

// A rectangle that shows an image: the Rect_Light of its entity takes its
// color, across it, from the emission of the material its mesh is drawn with
// in `slot`, its texture laid on the square as on the face of a Cube that
// faces -Z. A Rect_Light with a texture of its own shows that one instead.
@(component,description="Lights with the image a rectangular light's mesh shows: the emission of the material in a slot, as a screen lights a room.")
Light_Emission :: struct {
    slot:u8, // of the mesh; EMISSION_SLOT_AUTO (255): the one slot whose material emits
}

EMISSION_SLOT_AUTO :: max(u8)
LIGHT_EMISSION_DEFAULT :: Light_Emission{slot=EMISSION_SLOT_AUTO}

// The same for every place and camera: the light of a world does not change
// as the camera moves.
@(component,single,replicated,description="Multiplies all the indirect light (GI) of the world, the light that bounces from every light, the sky and what glows: 1 leaves it as the lights give it. Without one, 1. The world uses one at a time: turning one on turns off the one that was on.")
Bounce_Light :: struct {
    scale:f32 `mirai:"min=0"`,
}

BOUNCE_LIGHT_DEFAULT :: Bounce_Light{scale=1}

// What multiplies the indirect light of the world: that of the first
// Bounce_Light not hidden, or 1.
@(private)
bounce_scale :: proc(bounces:^core.Table(Bounce_Light,$A),hidden:^core.Table(Hidden,$B),parents:^core.Table(core.Parent,$C)) -> f32 {
    if bounces==nil || core.count(bounces)==0 || is_hidden(hidden,parents,core.entity_at(bounces,0)) {return 1}
    return core.at(bounces,0).scale
}

Camera_Projection :: enum u8 {Perspective,Orthographic}

// A view of the game. Which camera it is drawn from is chosen by the library
// that chooses cameras (View_Camera); without a choice, it is the last
// active one.
@(component,description="Defines a game view. The camera the player sees through is chosen by its seat and body; without one, the last active camera.")
Camera :: struct {
    fov:f32 `mirai:"angle,min=0,max=3.0543262"`, // vertical, up to 175° (CAMERA_FOV_MAX); 0: 60°
    near:f32 `mirai:"min=0,unit=m"`,
    active:bool,                    // the view of the game when no library chooses one
    projection:Camera_Projection,
    height:f32 `mirai:"min=0,unit=m"`, // Orthographic: metres it covers from bottom to top
    shift:[2]f32,                      // where the center of the projection is, in halves of the view
    clip_plane:[4]f32,                 // world plane (normal, distance) nothing is drawn behind; zero: none
    layers:u32,                        // the layers of meshes it draws; 0: every one
    own_hidden:u32,                    // the layers of the body of its own player it does not draw, as its head seen from its eyes
}

// The weapon and arms its player sees in first person: put on their root,
// under the camera of the body of a player of this machine. The view of that
// player draws them nearer its eye, as wide as this field of view shows them,
// so walls in front of the eye do not reach them; they cast no shadow and
// rays, mirrors and the views of other players do not see them, while the
// body keeps its own shadow. Without such a body (in the editor, of the
// players of other machines) they are drawn as other meshes.
@(component,description="Draws the weapon and arms under the camera of a local player near the eye, with their own field of view, so they never go into walls.")
Viewmodel :: struct {
    fov:f32 `mirai:"angle,min=0,max=3.0543262"`, // vertical, up to 175°
}

VIEWMODEL_DEFAULT :: Viewmodel{fov=55*mm.RAD_PER_DEG}

// The place of the world where the view shows what its viewmodel draws at
// place, the World_Transform of a part of it, as the muzzle of a weapon: what
// is drawn there in the world (a flash, a trace) is seen on the viewmodel.
viewmodel_world_place :: proc(view:core.View,viewmodel:Viewmodel,place:[3]f32) -> [3]f32 {
    fov:=viewmodel_fov(viewmodel)
    if view.projection!=.Perspective || fov<=0 || view.fov<=0 {return place}
    across:=math.tan(view.fov*0.5)/math.tan(fov*0.5)
    eye:=mm.quat_rotate(mm.quat_inverse(view.rotation),place-view.position)
    return view.position+mm.quat_rotate(view.rotation,[3]f32{eye.x*across,eye.y*across,eye.z})
}

// The layers the mesh of an entity is in, as bits: a camera draws it when it
// draws one of them. Without the component, the first layer.
@(component,description="Sets which layers this mesh is in. Cameras choose which layers they draw.")
Layers :: struct {
    mask:u32,
}

LAYERS_DEFAULT :: Layers{mask=1}

CAMERA_DEFAULT :: Camera{fov=60*mm.RAD_PER_DEG,near=0.1,active=true}

// The widest vertical field of view of a perspective lens, radians: 175°, at
// or under the max of Camera.fov once rounded to f32.
CAMERA_FOV_MAX :: 3.054326

// Whether fov is the vertical field of view of a perspective Camera: from 0
// (its default) to CAMERA_FOV_MAX radians.
camera_fov_valid :: proc "contextless" (fov:f32) -> bool {return fov>=0 && fov<=CAMERA_FOV_MAX}

// The vertical field of view a Viewmodel is drawn with, radians: its fov from
// 0 (drawn as the world is) to CAMERA_FOV_MAX; one the schema refuses
// (degrees given as radians, below 0, NaN) is drawn at that of
// VIEWMODEL_DEFAULT, as a Camera draws one at its default.
viewmodel_fov :: proc "contextless" (v:Viewmodel) -> f32 {return camera_fov_valid(v.fov)?v.fov:VIEWMODEL_DEFAULT.fov}

Exposure_Mode :: enum u8 {Auto,Manual}

// How the views of a View_Volume expose their image. Auto meters the light on
// what the view sees: a middle gray card there becomes middle gray. Manual
// takes aperture, shutter and ISO as a physical camera.
Exposure :: struct {
    mode:Exposure_Mode,
    compensation:f32 `mirai:"unit=EV"`,    // added to what the camera gives: +1 doubles the light of the image
    aperture:f32 `mirai:"min=0"`,          // Manual: f-number
    shutter:f32 `mirai:"min=0,unit=s"`,    // Manual: time the shutter is open
    iso:f32 `mirai:"min=0"`,               // Manual
    min_ev100:f32 `mirai:"unit=EV"`,       // Auto: the darkest scene it exposes for
    max_ev100:f32 `mirai:"unit=EV"`,       // Auto: the brightest
    adaptation:f32 `mirai:"min=0,unit=s"`, // Auto: to adapt 95 % of the way to less light, half that to more
}

// Sunny 16 for Manual; for Auto, dim interiors to snow under the sun.
EXPOSURE_DEFAULT :: Exposure{mode=.Auto,aperture=16,shutter=1.0/125,iso=100,min_ev100=gpu.AUTO_EXPOSURE_RANGE[0],max_ev100=gpu.AUTO_EXPOSURE_RANGE[1],adaptation=1}

// The EV100 at which a luminance, in nits, becomes one scene-linear unit
// before the exposure bias of the display: the exposure that shows it white.
ev100_white :: proc "contextless" (luminance:f32) -> f32 {
    return math.log2(max(luminance,1e-6)*gpu.MIDDLE_GRAY*100/gpu.LIGHT_METER_K)
}

// The manual EV100 that gives this scene-linear value to one nit.
ev100_for_gain :: proc "contextless" (gain:f32) -> f32 {
    return math.log2(gpu.exposure_of_ev100(0)/max(gain,1e-6))
}

// The linear light an SDR display shows for the card a meter takes as average.
DISPLAY_GRAY :: gpu.DISPLAY_GRAY
Display_Transform :: gpu.Display_Transform

Post_Process_Layer :: struct {
    material:base.Asset_Id, // a material whose program is a PostProcess one
    after_tonemap:bool,
    enabled:bool,
    fade:f32 `mirai:"min=0,max=1"`, // the share of the image it leaves as it read it: 0 the whole effect, 1 none
}


// What this entity alone shows of its materials. color multiplies their base
// color and its alpha fades the entity; emission is added to their light.
// Each value and texture is of the slot beside it, by the base.name_hash of
// its name: of the program of the material of that slot, or one of
// asset.MATERIAL_VALUE_FIELDS or MATERIAL_MAP_NAMES. With own_overlays its overlays
// replace those of the material of the first slot. Several functions write
// it, in loop order: each sets and drops only the names it gives. Its
// instance holds its color, its light and its values (slot_row), given in
// place when they change; a texture makes the entity show a row of its own,
// shared by what gives the same. What a step gives the entity at run time
// is its Material_Live, over this.
@(component,shared,description="What this entity alone shows of its materials: a color that multiplies theirs, light added to theirs, and values and textures by name.")
Material_Values :: struct {
    color:[4]f32 `mirai:"color"`,
    emission:[3]f32 `mirai:"color"`, // added to the emission of its materials: a luminance, nits
    count:u32 `mirai:"hidden"`,
    slots:[MATERIAL_VALUES_CAPACITY]u8 `mirai:"hidden"`,
    names:[MATERIAL_VALUES_CAPACITY]u64 `mirai:"hidden"`,
    values:[MATERIAL_VALUES_CAPACITY][4]f32 `mirai:"hidden"`,
    texture_count:u32 `mirai:"hidden"`,
    texture_slots:[MATERIAL_VALUES_TEXTURES]u8 `mirai:"hidden"`,
    texture_names:[MATERIAL_VALUES_TEXTURES]u64 `mirai:"hidden"`,
    textures:[MATERIAL_VALUES_TEXTURES]base.Asset_Id `mirai:"hidden"`, // 0 takes the texture away
    own_overlays:bool `mirai:"hidden"`,
    overlay_count:u32 `mirai:"hidden"`,
    overlays:[asset.MATERIAL_MAX_OVERLAYS]asset.Material_Overlay `mirai:"hidden"`,
    values_lost:bool `mirai:"transient"`,   // full, it refused a value (material_value)
    textures_lost:bool `mirai:"transient"`, // full, it refused a texture (material_texture)
}

// A mesh and its look published together by a runtime producer instead of
// Mesh_Renderer and Material_Values. The assets belong to that producer.
@(component,life="runtime",shared,description="A generated mesh and its material values, held for drawing while its producer shows it.")
Generated_Mesh :: struct {
    renderer:Mesh_Renderer `mirai:"transient"`,
    values:Material_Values `mirai:"transient"`,
    origin:[3]f32 `mirai:"transient"`, // mesh origin in local space, in metres
}

// Inspection can see a drawing under an inactive parent. A row turned off
// on its own never supplies the mesh or its appearance.
@(private)
drawing_row :: #force_inline proc "contextless" (table:^core.Table($T,$A),e:core.Entity,include_inactive:bool) -> int {
    if table==nil {return -1}
    if !include_inactive {return core.row_of(table,e)}
    row:=core.raw_row(core.raw(table),e)
    return row>=0 && !core.row_off(table,row)?row:-1
}

mesh_of :: #force_inline proc "contextless" (
    meshes:^core.Table(Mesh_Renderer,$A),generated:^core.Table(Generated_Mesh,$B),
    e:core.Entity,include_inactive:=false,origin:^mm.Vec3=nil,
) -> (Mesh_Renderer,bool) {
    if origin!=nil {origin^={}}
    if row:=drawing_row(meshes,e,include_inactive);row>=0 {return meshes.values[row],true}
    if row:=drawing_row(generated,e,include_inactive);row>=0 {
        if origin!=nil {origin^=generated.values[row].origin}
        return generated.values[row].renderer,true
    }
    return {},false
}

appearance_of :: proc "contextless" (values:^core.Table(Material_Values,$A),generated:^core.Table(Generated_Mesh,$B),e:core.Entity,include_inactive:=false) -> Material_Values {
    if row:=drawing_row(values,e,include_inactive);row>=0 {return values.values[row]}
    if row:=drawing_row(generated,e,include_inactive);row>=0 {return generated.values[row].values}
    return MATERIAL_VALUES_DEFAULT
}

// What the steps of its world give the look of an entity at run time, over
// what it authors in Material_Values: values by name as those, which win
// over the authored ones of the same name, and a screen. A step gives it and
// takes it away in any world (material_live, material_screen).
@(component,life="runtime",shared,description="What the steps of the world give the look of this entity at run time: values by name over those of its Material_Values, and a screen.")
Material_Live :: struct {
    count:u32 `mirai:"transient"`,
    slots:[MATERIAL_VALUES_CAPACITY]u8 `mirai:"transient"`,
    names:[MATERIAL_VALUES_CAPACITY]u64 `mirai:"transient"`,
    values:[MATERIAL_VALUES_CAPACITY][4]f32 `mirai:"transient"`,
    values_lost:bool `mirai:"transient"`, // full, it refused a value (material_value)
    screen:Material_Screen `mirai:"transient"`,
}

// A texture the renderer made at run time (the panel of a widget, the image
// of a camera) that a slot shows: as the base color of a white surface or,
// lit, as the light of a black one.
Material_Screen :: struct {
    texture:gpu.Texture_Handle, // 0: none
    slot:u8,
    lit:bool,
    emission:f32, // of one lit: the luminance of its white, nits
}

// The Material_Live of an entity for a step to write, as Material_Values is
// written (material_value, material_value_drop): the entity takes one when
// it has none. The step that takes the last thing of it away removes it.
material_live :: proc(lives:^core.Table(Material_Live),e:core.Entity) -> ^Material_Live {
    if live:=core.staged(lives,e);live!=nil {return live}
    core.add(lives,e,Material_Live{})
    return core.staged(lives,e)
}

// Shows a screen on an entity at run time; without a texture, takes away the
// one it showed.
material_screen :: proc(lives:^core.Table(Material_Live),e:core.Entity,screen:Material_Screen) {
    live:=screen.texture!=0?material_live(lives,e):core.staged(lives,e)
    if live==nil {return}
    live.screen=screen.texture!=0?screen:{}
    if live^=={} {core.remove(lives,e)}
}

MATERIAL_VALUES_DEFAULT :: Material_Values{color={1,1,1,1}}

// The outline of the editor's selection: 1 to HIGHLIGHT_LEVELS. It is drawn
// in place of the Outline of the entity.
@(component,life="runtime")
Highlight :: struct {
    level:u8 `mirai:"transient"`,
}

// The outline the game draws around an entity, seen through what is in front
// of it as its style says.
@(component)
Outline :: struct {
    style:u8 `mirai:"min=1,max=15"`, // of Outline_Styles
}

OUTLINE_DEFAULT :: Outline{style=1}

Outline_Style :: struct {
    color:[4]f32 `mirai:"color"`,     // display color; its alpha is the opacity
    fill:f32 `mirai:"min=0,max=1"`,   // above 0: a flat coat of the color over the whole surface, at that opacity, in place of the outline
    behind:f32 `mirai:"min=0,max=1"`, // what of it shows where another surface is in front of the entity
}

// The styles of the outlines of the game, the same in each of its scenes.
// width is the radius of their glow, in points of the window; 0 draws none.
@(storage,life="setting")
Outline_Styles :: struct {
    styles:[OUTLINE_STYLES]Outline_Style,
    width:f32 `mirai:"min=0,max=16"`,
}

OUTLINE_STYLES_DEFAULT :: Outline_Styles{styles={0..<OUTLINE_STYLES=Outline_Style{color={1,1,1,1},behind=0.35}},width=3}

// The outline level an instance of e is drawn with: the editor's Highlight in
// place of the game's Outline (which resolves down Parent via ancestor lookup).
instance_outline :: proc(highlights:^core.Table(Highlight,$A),outlines:^core.Table(Outline,$B),parents:^core.Table(core.Parent,$C),e:core.Entity) -> u8 {
    if level,has_level:=core.get(highlights,e);has_level && level.level>0 {return min(level.level,HIGHLIGHT_LEVELS)}
    if owner:=core.ancestor_with(parents,outlines,e);owner!=core.NONE {
        if outline,has_outline:=core.get(outlines,owner);has_outline {return gpu.outline_level(outline.style)}
    }
    return 0
}

// Where an entity and what hangs from it are drawn relative to their
// simulated place: what the network fades a correction with.
@(component,life="runtime")
Draw_Offset :: struct {
    offset:[3]f32 `mirai:"transient"`,
    rotation:mm.Quat `mirai:"transient"`,
}

// The maps of the standard model as Material_Values names them, the paths
// of asset.material_revert.
MATERIAL_MAP_NAMES :: [asset.Material_Map_Kind]string{
    .Base_Color="maps.base_color",.Metallic_Roughness="maps.metallic_roughness",.Normal="maps.normal",.Emission="maps.emission",
    .Occlusion="maps.occlusion",.Specular="maps.specular",.Specular_Color="maps.specular_color",.Coat="maps.coat",
    .Coat_Roughness="maps.coat_roughness",.Coat_Normal="maps.coat_normal",.Fuzz_Color="maps.fuzz_color",
    .Fuzz_Roughness="maps.fuzz_roughness",.Anisotropy="maps.anisotropy",
    .Diffuse_Transmission="maps.diffuse_transmission",.Diffuse_Transmission_Color="maps.diffuse_transmission_color",
    .Subsurface="maps.subsurface",.Subsurface_Radius="maps.subsurface_radius",.Mask="maps.mask",
}

// Toward the sun of the editor's presets, a morning one behind who looks along -Z.
SUN_DIRECTION :: [3]f32{0.45,0.85,0.30}
SPOT_MIN :: 1*mm.RAD_PER_DEG
SPOT_MAX :: 89*mm.RAD_PER_DEG

// What the renderer has of the world it was last given, which it cannot
// answer itself: the entity of each instance and of each light, and those
// that need something of every frame. The instances of the scene of the renderer are
// those of drawn, at the same index, then the visual instances of the frame
// from the next multiple of DRAWN_BLOCK, with no instance between.
// One per application: a world shown in place of another gives the renderer
// everything again, as changes of every row.
@(storage,life="host")
Render_Sync :: struct {
    draw_roots:[dynamic]core.Entity, // presentation placements used by the last sync
    world:core.World_Id, // the one the scene of the renderer holds
    drawn:core.Entity_Map(Drawn), // by entity whose mesh the renderer draws
    mesh_users:map[base.Asset_Id][dynamic]core.Entity, // the entities drawn with each mesh asset
    changed_materials:map[base.Asset_Id]bool, // scratch for a batch of asset changes
    arriving:map[base.Asset_Id][dynamic]core.Entity,   // the entities that wait for their mesh to arrive (host.assets_mesh_shown)
    seen:Sync_Seen,
    changed:[dynamic]core.Entity, // scratch: what may come, go or be made again in the frame
    under:[dynamic]core.Entity,   // scratch: the entities a table changed, and what hangs from them
    made:[dynamic]u32,            // scratch: the instances made again in the frame
    shown:[dynamic]gpu.Instance_Desc, // scratch: a run of them, as the renderer takes it
    extras:[dynamic]gpu.Instance_Desc, // the visual instances as the renderer was last given them, from its instance extras_first
    extras_first:int, // -1: it has none of them
    extras_epoch:u64, // gpu.materials_epoch then
    lerping:[dynamic]core.Entity,  // drawn between their previous place and their transform (Drawn.lerp)
    deriving:[dynamic]core.Entity, // their rows derive from the values of their materials (Drawn.derives)
    replaced:[dynamic]core.Entity, // hidden while a visual instance is drawn in their place (Drawn.replaced)
    moved,moved_rows:[dynamic]u32, // instance and world row in publication order
    moved_transforms:[dynamic]mm.Mat4,
    moved_anchors:[dynamic][3]f32, // what each is relative to (instance_place)
    tinted:[dynamic]u32, // instances whose Material_Values changed and that show the same rows: what they hold is given in place
    tinted_colors,tinted_emissions:[dynamic][3]f32,
    tinted_values:[dynamic]gpu.Instance_Material_Values,
    light_owners:[dynamic]Light_Owner,  // by light of the renderer
    lit:[Light_Kind]core.Entity_Map(u32), // by entity with a light of the kind that shines: its light of the renderer
    sun:gpu.Sun_Desc,
    owned:[VIEW_SLOTS]core.Entity, // the bodies of View_Bodies the instances are marked with
    stand_ins:[dynamic]Stand_In, // the batches that draw entities that stay as they are; one that went leaves its place free
    fresh:[dynamic]core.Entity, // made since those were last looked for: they may join one
    fresh_at,fresh_since:u32, // the round to look, once none came for STAND_IN_ROUNDS, and the first of them came
    standing:[dynamic]Standing, // scratch: those of fresh a batch could draw
    standing_instances:[dynamic]gpu.Batch_Instance, // scratch: those of one batch
    round:u32, // stamps the instances replaced, placed or given material values in a frame
    assets_structure,assets_appearance:u64,
    material_epoch:u64, // gpu.materials_epoch when the values of the deriving instances were last given
    derived:int, // the derived rows there were after the last round of them
    extra_rows:u64, // and what the rows the visual instances showed in it add up to
    environment:gpu.Environment,
    postprocess:View_Postprocess, // what the main view gave the renderer of its effects
    outline_styles:Outline_Styles, // the last ones applied
    graphics:Graphics_Settings, // the last ones applied
    graphics_budget_ms:f32, // the cap's GPU budget before any measurement override
    graphics_applied:bool,
    paced:bool, // app.paced when they were applied: a window given later takes their pacing
    synced:bool,
    starved:bool, // a list had no memory in the frame (push)
}

// The instances of the world take room by this many, so what comes and goes
// among them leaves the index of the visual instances, and the rows of the batches after them.
DRAWN_BLOCK :: 256

// What the sync keeps of the instance of an entity.
Drawn :: struct {
    mesh:base.Asset_Id, // of its Mesh_Renderer when it was made: where it is in mesh_users
    replaced:u32, // the round a visual instance last replaced it in; 0: none does
    placed,valued:u32, // last sync rounds that placed it and settled its material values
    derives:bool, // its rows or the values it holds come from those of its materials (named values, an alpha, layers): in deriving
    lerp:bool,    // in lerping
    shifted:bool, // a generated origin follows the drawing when its owner moves
    changed:bool, // in changed
    alone:bool,   // an extension needs its own row (instance_alone)
    looked:u8,    // times it was found moving while fresh, up to STAND_IN_LOOKS
    stand_in,member:u32, // 1 + the batch of stand_ins that draws it, 0 none, and its instance there
}

// A batch that draws entities in place of their instances, whose rows stay
// hidden (render/stand_in.odin).
Stand_In :: struct {
    batch:gpu.Batch_Handle,
    left:u32, // the instances still in it; 0: the place is free
    checked:u32, // the round its materials were last asked for a change
    shows:bool,  // what that said
}

@(private)
Standing :: struct {
    key:u64, // of desc and cell
    at:u32,  // of drawn
    cell:[3]i32,
    desc:gpu.Batch_Desc,
    instance:gpu.Batch_Instance,
}

// Entities of one look a batch takes together, at least, within a cell of
// this many metres a side: its box stays tight enough for the views and the
// maps of the sun to leave it out whole.
STAND_IN_LEAST :: 8
STAND_IN_CELL :: f32(48)
// The frames an entity stays as it is before a batch draws it, and how many
// times it is looked at again while it does not.
STAND_IN_ROUNDS :: 60
STAND_IN_LOOKS :: 4

// What poses the mesh of an entity on the GPU without cloning its source mesh:
// one shared Pose_Handle supporting ordered writers (skin + morphs -> external
// GPU deformers -> //! vertex surface hooks).
Posed_Mesh :: struct {
    pose:   Pose_Handle,
    source: Mesh_Handle,
    replace_source:bool, // a deformer supplies its own topology with the same material slots
    skin:   bool,
    deform: u32,
}

// The posed meshes of a world, by entity. render_sync attaches each Pose_Handle
// to the entity's instance while keeping its source Mesh_Handle shared.
@(storage,life="world_host",shared)
Posed_Meshes :: struct {
    poses:core.Entity_Map(Posed_Mesh),
    changed:[dynamic]core.Entity, // given, changed or taken since render_sync looked
}

// Returns the active Pose_Handle of an entity (0 if unposed).
posed_pose :: proc(p:^Posed_Meshes,e:core.Entity) -> Pose_Handle {
    if p==nil {return 0}
    if held:=core.entity_map_get(&p.poses,e);held!=nil {return held.pose}
    return 0
}

// Gives an entity its posed slot directly; false without memory for it.
posed_set :: proc(p:^Posed_Meshes,e:core.Entity,pose:Posed_Mesh) -> bool {
    if p==nil {return true}
    held:=core.entity_map_get(&p.poses,e)
    if held!=nil && held^==pose {return true}
    if held!=nil {held^=pose} else if _,kept:=core.entity_map_put(&p.poses,e,pose);!kept {return false}
    append(&p.changed,e)
    return true
}

// Its own mesh draws the entity again.
posed_drop :: proc(p:^Posed_Meshes,e:core.Entity) {
    if p!=nil && core.entity_map_remove(&p.poses,e) {append(&p.changed,e)}
}

// Acquires or attaches skinning onto an entity's shared Pose_Handle (composes
// cleanly if an external deformer is already attached to the same source mesh).
posed_acquire_skin :: proc(p:^Posed_Meshes,renderer:^Renderer,e:core.Entity,source:Mesh_Handle,influences:[]Skin_Influence,joint_count:u32,morph:Morph_Data={},part:=false,first_level:u32=0) -> (Pose_Handle,bool) {
    if renderer==nil {return 0,false}
    if p!=nil {
        if held:=core.entity_map_get(&p.poses,e);held!=nil && gpu.pose_valid(renderer,held.pose) && held.source==source && !held.skin {
            if !gpu.pose_skin_attach(renderer,held.pose,influences,joint_count,morph,part) {return 0,false}
            held.skin=true
            append(&p.changed,e)
            return held.pose,true
        }
    }
    handle,ok:=gpu.skin_create(renderer,source,influences,joint_count,morph,part,first_level)
    if !ok {return 0,false}
    deform_count:u32
    if p!=nil {
        if held:=core.entity_map_get(&p.poses,e);held!=nil {
            if held.deform>0 {
                if gpu.pose_deform_attach(renderer,handle) {deform_count=held.deform}
            }
            if held.pose!=0 && held.pose!=handle {gpu.pose_remove(renderer,held.pose)}
        }
        if !posed_set(p,e,{pose=handle,source=source,skin=true,deform=deform_count}) {
            gpu.pose_remove(renderer,handle)
            return 0,false
        }
    }
    return handle,true
}

// Releases skinning from an entity's Pose_Handle; keeps the Pose_Handle alive
// if external deformers are still attached.
posed_release_skin :: proc(p:^Posed_Meshes,renderer:^Renderer,e:core.Entity,fallback_pose:Pose_Handle=0) {
    if p==nil {
        if renderer!=nil && fallback_pose!=0 {gpu.pose_remove(renderer,fallback_pose)}
        return
    }
    held:=core.entity_map_get(&p.poses,e)
    if held==nil || !held.skin {
        if renderer!=nil && fallback_pose!=0 && (held==nil || held.pose!=fallback_pose) {gpu.pose_remove(renderer,fallback_pose)}
        return
    }
    held.skin=false
    if held.deform>0 {
        if renderer!=nil {gpu.pose_skin_detach(renderer,held.pose)}
        append(&p.changed,e)
        return
    }
    pose:=held.pose
    core.entity_map_remove(&p.poses,e)
    append(&p.changed,e)
    if renderer!=nil && pose!=0 {gpu.pose_remove(renderer,pose)}
}

// Acquires or attaches an external GPU deformer onto an entity's shared
// Pose_Handle (composes cleanly after skinning if already skinned!).
// level0_only: the deformer moves the vertices of level 0 alone (cloth, driven
// by its topology), so the pose holds that level and its cut stays there for
// as long as it lives.
posed_acquire_deform :: proc(p:^Posed_Meshes,renderer:^Renderer,e:core.Entity,source:Mesh_Handle,first_level:u32=0,recompute_tangents:=false,level0_only:=false) -> (Pose_Handle,bool) {
    if renderer==nil {return 0,false}
    if p!=nil {
        if held:=core.entity_map_get(&p.poses,e);held!=nil && gpu.pose_valid(renderer,held.pose) && held.source==source {
            if level0_only && !gpu.pose_level0_lock(renderer,held.pose) {return 0,false}
            if !gpu.pose_deform_attach(renderer,held.pose) {return 0,false}
            if recompute_tangents {gpu.pose_recompute_tangents_set(renderer,held.pose,true)}
            held.deform+=1
            append(&p.changed,e)
            return held.pose,true
        }
    }
    handle,ok:=gpu.deformable_create(renderer,source,first_level,level0_only)
    if !ok {return 0,false}
    if recompute_tangents {gpu.pose_recompute_tangents_set(renderer,handle,true)}
    if p!=nil {
        // A pose it held of another mesh, or one that is gone, gives way to this one.
        if held:=core.entity_map_get(&p.poses,e);held!=nil && held.pose!=0 && held.pose!=handle {gpu.pose_remove(renderer,held.pose)}
        if !posed_set(p,e,{pose=handle,source=source,deform=1}) {
            gpu.pose_remove(renderer,handle)
            return 0,false
        }
    }
    return handle,true
}

// Opts an entity's active Pose_Handle in or out of batched GPU tangent recomputation.
posed_set_recompute_tangents :: proc(p:^Posed_Meshes,renderer:^Renderer,e:core.Entity,enabled:bool) -> bool {
    if p==nil || renderer==nil {return false}
    held:=core.entity_map_get(&p.poses,e)
    if held==nil || held.pose==0 {return false}
    return gpu.pose_recompute_tangents_set(renderer,held.pose,enabled)
}

// Releases one external GPU deformer from an entity's Pose_Handle; keeps the
// Pose_Handle alive if skinning or another deformer is still attached.
posed_release_deform :: proc(p:^Posed_Meshes,renderer:^Renderer,e:core.Entity,fallback_pose:Pose_Handle=0) {
    if p==nil {
        if renderer!=nil && fallback_pose!=0 {gpu.pose_remove(renderer,fallback_pose)}
        return
    }
    held:=core.entity_map_get(&p.poses,e)
    if held==nil || held.deform==0 {
        if renderer!=nil && fallback_pose!=0 && (held==nil || held.pose!=fallback_pose) {gpu.pose_remove(renderer,fallback_pose)}
        return
    }
    held.deform-=1
    if held.deform>0 {return}
    if held.skin {
        if renderer!=nil {
            // The normals and tangents a deformer asked for go with the last of them.
            gpu.pose_recompute_tangents_set(renderer,held.pose,false)
            gpu.pose_deform_detach(renderer,held.pose)
        }
        append(&p.changed,e)
        return
    }
    pose:=held.pose
    core.entity_map_remove(&p.poses,e)
    append(&p.changed,e)
    if renderer!=nil && pose!=0 {gpu.pose_remove(renderer,pose)}
}

posed_meshes_free :: proc(p:^Posed_Meshes) {core.value_free(p,type_info_of(Posed_Meshes))}

// Where a view is drawn from and its lens, when a library composes it.
View_Pose :: struct {
    position:[3]f32,
    rotation:mm.Quat,
    projection:Camera_Projection,
    fov,near,far,height:f32, // far 0: none (render.Camera.far)
    shift:[2]f32,
    layers:u32, // of the meshes it draws; 0: every one
    own_hidden:u32, // of the body of its own player, those it does not draw
    focus:f32, // m ahead of position to what it looks at (core.View.focus); 0: none
}

// The camera the view of the game is drawn from: the library that chooses
// cameras (engine/camera) is its only writer. none: the last active camera.
// While it blends into entity from another view, the view is drawn from pose
// (posed) and does not cut; cut says that the view of the same camera jumped.
// own: 1 + the local slot whose body (View_Bodies) is its own, which it fades
// out by fade; 0: none.
@(storage)
View_Camera :: struct {
    entity:core.Entity,
    posed:bool,
    cut:bool,
    live:bool, // true when Camera_Follow already wrote an interpolated pose into World_Transform.transform
    cinematic:bool,
    own:u8,
    fade:f32,
    focus:f32, // of entity, posed or not (core.View.focus)
    pose:View_Pose,
}

VIEW_SLOTS :: 4 // local players, as input.LOCAL_CAPACITY

// The body of each local player: the meshes of it and of what hangs from it
// are marked as that player's, and a view of the player (core.View.own) fades
// them out and leaves out those in the layers it does not draw of its own
// body; its shadow and other views, mirrors and portals keep them. The library that chooses cameras
// is its only writer.
@(storage)
View_Bodies :: struct {
    bodies:[VIEW_SLOTS]core.Entity,
}

// The last placed, active camera is the scene's initial view when no player
// or camera director has selected another one.
active_camera :: proc(cameras:^core.Table(Camera,$A),
                      worlds:^core.Table(core.World_Transform,$B)) -> core.Entity {
    if cameras==nil || worlds==nil {return core.NONE}
    for row:=core.count(cameras)-1;row>=0;row-=1 {
        e:=core.entity_at(cameras,row)
        if core.at(cameras,row).active && core.has(worlds,e) {return e}
    }
    return core.NONE
}

// The camera of the game becomes its view.
@(step="late",loops="game",stage="end")
camera_view :: proc(
    cameras:^core.Table(Camera,.Read),worlds:^core.Table(core.World_Transform,.Read),chosen:core.Ref(View_Camera),view:^core.View,app:^host.App,problems:^core.Problems,
    parents:^core.Table(core.Parent,.Read),draws:core.Ref(Draw_Transforms),frame:core.Frame_Time,
    locals:^core.Table(core.Transform,.Read),
) {
    // .ptr spelled out: a field reached through using in a ternary is loaded before its nil check (see ODIN_WORKAROUNDS).
    best:=chosen.ptr!=nil?chosen.ptr.entity:core.NONE
    if !core.has(cameras,best) || !core.has(worlds,best) {
        best=active_camera(cameras,worlds)
    }
    if c,found:=core.get(cameras,best);found && !camera_fov_valid(c.fov) {
        core.report(problems,best,"render.camera_fov","Camera.fov is %v, outside 0 to %v radians (175°), and is drawn at 60°: give the vertical field of view in radians (degrees times pi/180), or 0 for 60°",c.fov,CAMERA_FOV_MAX)
    }
    selected:=chosen.ptr!=nil && best==chosen.entity
    posed:=selected && chosen.posed
    view_of_camera(view,cameras,worlds,best,host.app_scene_size(app),
        posed?&chosen.pose:nil,chosen.ptr!=nil && chosen.cut,parents,draws,frame,locals,
        selected && chosen.live,selected && chosen.cinematic)
    if selected {view.own,view.fade,view.focus=chosen.own,chosen.fade,chosen.focus}
}

// The pose a camera is drawn from: where it is and its lens.
camera_pose :: proc "contextless" (c:Camera,world:mm.Transform) -> View_Pose {
    return {
        position=world.position,rotation=world.rotation,
        projection=c.projection==.Orthographic && c.height>0?.Orthographic:.Perspective,
        fov=c.fov>0 && camera_fov_valid(c.fov)?c.fov:CAMERA_DEFAULT.fov,near=c.near>0?c.near:0.1,far=0,height=c.height,shift=c.shift,layers=c.layers,own_hidden=c.own_hidden,
    }
}

// The view through the camera e, of size pixels; the default view when e is
// no placed camera. cut says that it jumped from the camera it had. With a
// pose, the view is drawn from it with the look and clip plane of e.
view_of_camera :: proc(view:^core.View,cameras:^core.Table(Camera,$A),
                      worlds:^core.Table(core.World_Transform,$C),e:core.Entity,size:[2]f32,
                      pose:^View_Pose=nil,cut:=false,parents:^core.Table(core.Parent,.Read)=nil,
                      draws:core.Ref(Draw_Transforms)={},frame:=core.FRAME_TIME_DEFAULT,
                      locals:^core.Table(core.Transform,.Read)=nil,live:=false,cinematic:=false) {
    previous:=view.camera
    c,has_camera:=core.get(cameras,e)
    world,placed:=core.get(worlds,e)
    if has_camera && placed {
        p:=pose!=nil?pose^:camera_pose(c,drawn_entity(world,frame,parents,worlds,e,draws,locals,live=live))
        view.camera,view.look,view.cinematic=e,e,cinematic
        view.position,view.rotation=p.position,p.rotation
        view.fov,view.near,view.far=p.fov,p.near,p.far
        view.projection=p.projection==.Orthographic && p.height>0?.Orthographic:.Perspective
        view.height,view.shift,view.clip_plane,view.layers=p.height,p.shift,c.clip_plane,p.layers
        view.custom={}
        view.exposure={}
        view.own,view.fade,view.own_hidden,view.focus=0,0,p.own_hidden,p.focus
    } else {view^=core.VIEW_DEFAULT}
    view.size=size
    view.cut=pose==nil && (previous!=view.camera || cut)
    view.carried={}
}
// The world id took another scene: the light the renderer kept for it, if it
// is not the one shown, is of the scene before.
world_light_forget :: proc(renderer:^Renderer,id:core.World_Id) {
    if renderer!=nil {gpu.world_light_forget(renderer,world_key(id))}
}

// The world into the renderer, by what changed in it since the last frame:
// the rows written, added or gone of each table it reads give the instances
// and the lights to make again, and nothing else is looked at. Another world,
// tables that are others whole or assets loaded again are the same changes,
// of every row. The camera and the time of the frame are those of the View,
// the Time and the Frame_Time of this world: host reads them. Another world,
// or this one replaced by another scene (in a frame whose view is cut), is a
// discontinuity for the renderer: the light it gathered for the world before
// stays with that one (gpu.scene_world). A frame that draws only the UI
// (host.App.ui_only) leaves the scene as it is: a world drawn between frames
// meanwhile keeps it, and this one takes it back when it is drawn again.
@(step="render",loops="game editor")
render_sync :: proc(
    sync:^Render_Sync,app:^host.App,id:core.World_Id,frame:core.Frame_Time,view:core.View,
    worlds:^core.Table(core.World_Transform,.Read),meshes:^core.Table(Mesh_Renderer,.Read),generated:^core.Table(Generated_Mesh,.Read),slots:^core.Table(Material_Slots,.Read),values:^core.Table(Material_Values,.Read),lives:^core.Table(Material_Live,.Read),
    hidden:^core.Table(Hidden,.Read),carried:^core.Table(core.Carried,.Read),elsewhere:^core.Table(Drawn_Elsewhere,.Read),parents:^core.Table(core.Parent,.Read),hierarchy:core.Ref(core.Hierarchy),
    suns:^core.Table(Sun,.Read),points:^core.Table(Point_Light,.Read),spots:^core.Table(Spot_Light,.Read),rects:^core.Table(Rect_Light,.Read),emissions:^core.Table(Light_Emission,.Read),skies:^core.Table(Sky,.Read),bounces:^core.Table(Bounce_Light,.Read),view_volumes:^core.Table(View_Volume,.Read),volumes:^core.Table(volume.Volume,.Read),sections:^core.Table(scene.Scene_Reference,.Read),splines:^core.Table(volume.Spline,.Read),
    highlights:^core.Table(Highlight,.Read),outlines:^core.Table(Outline,.Read),outline_styles:core.Ref(Outline_Styles),
    offsets:^core.Table(Draw_Offset,.Read),layers:^core.Table(Layers,.Read),bodies:core.Ref(View_Bodies),preview:core.Ref(Environment_Preview),light_scale:core.Ref(Environment_Scale),
    locals:^core.Table(core.Transform,.Read),cameras:^core.Table(Camera,.Read),posed:^Posed_Meshes,problems:^core.Problems,viewmodels:^core.Table(Viewmodel,.Read),draws:core.Ref(Draw_Transforms),chosen:core.Ref(View_Camera),
) {
    a:=app.assets
    r:=app.renderer
    if a==nil || r==nil || app.ui_only {return}
    t:=Sync_Tables{worlds,meshes,generated,slots,values,lives,hidden,carried,elsewhere,parents,highlights,outlines,offsets,layers,locals,cameras,points,spots,rects,emissions,posed,{},viewmodels,draws,chosen,problems}
    if bodies.ptr!=nil {t.owned=bodies.bodies}
    releases,local_assets:=host.assets_structure_changes(a,sync.assets_structure)
    for change in releases {if change.id=={} {local_assets=false}}
    reloaded:=!local_assets || a.appearance!=sync.assets_appearance
    sync.assets_structure,sync.assets_appearance=a.structure,a.appearance
    shown:=!sync.synced || sync.world!=id
    c,whole:=sync_changes(sync,t)
    whole||=shown
    if whole {
        // Nothing the sync kept is of these rows: it forgets it, and every row is a change.
        sync_forget(sync,r)
        c,_=sync_changes(sync,t)
    } else if reloaded {
        // Every instance is made again with the assets there are now, and every mesh is asked whether it is drawn.
        for e in sync.drawn.entities {instance_changed(sync,e)}
        sync.seen.meshes={}
        c.meshes=core.changes(meshes,&sync.seen.meshes)
        sync.seen.generated={}
        c.generated=core.changes(generated,&sync.seen.generated)
    }
    if shown || (whole || reloaded) && view.cut {gpu.scene_world(r,world_key(id),!shown)}
    for index in r.scene.alone {
        if int(index)>=len(sync.drawn.values) {continue}
        sync.drawn.values[index].alone=true
        stand_in_leave(sync,r,int(index))
    }
    clear(&r.scene.alone)
    sync.world,sync.synced=id,true
    // A visual instance of a mesh the renderer does not have is not drawn.
    #reverse for extra,i in app.extras.instances {
        if _,_,known:=gpu.mesh_bounds(r,extra.mesh);!known {unordered_remove(&app.extras.instances,i)}
    }
    extras:=host.extras_instances(&app.extras)
    extras_inherit(t,extras)

    // A mesh or a place written, added or gone: its entity may start or stop being drawn, or is made again.
    for e in c.meshes.gone {entity_changed(sync,e)}
    for row in core.each_changed(meshes,&c.meshes) {entity_changed(sync,core.entity_at(meshes,row))}
    for e in c.generated.gone {entity_changed(sync,e)}
    for row in core.each_changed(generated,&c.generated) {entity_changed(sync,core.entity_at(generated,row))}
    for e in c.worlds.gone {instance_changed(sync,e)}
    for row in core.each_changed(worlds,&c.worlds) {
        // One that is drawn only moves (instances_moved).
        if e:=core.entity_at(worlds,row);instance_of(sync,e)<0 && (core.has(meshes,e) || core.has(generated,e)) && !core.has(elsewhere,e) {push(sync,&sync.changed,e)}
    }
    for e in c.elsewhere.gone {entity_changed(sync,e)}
    for row in core.each_changed(elsewhere,&c.elsewhere) {instance_changed(sync,core.entity_at(elsewhere,row))}
    // The material of a slot given, changed or taken away: its instance shows other rows.
    for e in c.slots.gone {instance_changed(sync,e)}
    for row in core.each_changed(slots,&c.slots) {instance_changed(sync,core.entity_at(slots,row))}
    // Hiding, showing, moving under another or offsetting redraws what hangs from it.
    clear(&sync.under)
    changes_gather(sync,hierarchy,hidden,c.hidden,true)
    changes_gather(sync,hierarchy,carried,c.carried,true)
    changes_gather(sync,hierarchy,parents,c.parents,true)
    shaded:=len(sync.under) // those whose lights are hidden or shown with them
    changes_gather(sync,hierarchy,offsets,c.offsets,true)
    changes_gather(sync,hierarchy,layers,c.layers,false)
    changes_gather(sync,hierarchy,highlights,c.highlights,false)
    changes_gather(sync,hierarchy,outlines,c.outlines,true)
    changes_gather(sync,hierarchy,viewmodels,c.viewmodels,true)
    // A body of a local player taken or given back: its meshes are marked again.
    bodies_changed:=false
    for body,i in t.owned {
        if body==sync.owned[i] {continue}
        subtree_gather(sync,hierarchy,sync.owned[i])
        subtree_gather(sync,hierarchy,body)
        bodies_changed=true
    }
    sync.owned=t.owned
    // What names the field of view of a body's viewmodel: the Viewmodels and, while there is one, where it hangs.
    if whole || bodies_changed || c.viewmodels.written || len(c.viewmodels.gone)>0 || viewmodels!=nil && core.count(viewmodels)>0 && (c.parents.written || len(c.parents.gone)>0) {viewmodels_settle(r,t,viewmodels)}
    for e in c.lives.gone {subtree_gather(sync,hierarchy,e)}
    for e in sync.under {instance_changed(sync,e)}
    for e in c.values.gone {instance_changed(sync,e)}
    if posed!=nil {
        for e in posed.changed {instance_changed(sync,e)}
        clear(&posed.changed)
    }
    for change in releases {
        // A mesh that arrived: what waited for it is drawn.
        if waiting,known:=sync.arriving[change.id];known {
            for e in waiting {entity_changed(sync,e)}
            delete(waiting)
            delete_key(&sync.arriving,change.id)
        }
        if users,known:=sync.mesh_users[change.id];known {
            for e in users {instance_changed(sync,e)}
            continue
        }
        if change.kind==.Material && !whole && !reloaded && len(sync.deriving)+len(sync.stand_ins)>0 {
            if _,err:=map_insert(&sync.changed_materials,change.id,true);err!=nil {sync_fail(sync,r);return}
        }
    }
    if len(sync.changed_materials)>0 {
        for e in sync.deriving {
            if instance_shows(a,t,e,sync.changed_materials) {instance_changed(sync,e)}
        }
        // A material may blend or move its mesh now: those of a batch show the same ones.
        for drawn,at in sync.drawn.values {
            if drawn.stand_in==0 {continue}
            stand_in:=&sync.stand_ins[drawn.stand_in-1]
            if stand_in.checked!=sync.round+1 {
                stand_in.checked=sync.round+1
                stand_in.shows=instance_shows(a,t,sync.drawn.entities[at],sync.changed_materials)
            }
            if stand_in.shows {instance_changed(sync,sync.drawn.entities[at])}
        }
        clear(&sync.changed_materials)
    }

    sync.round=max(sync.round+1,1)
    // What is no longer drawn goes first, so that what follows finds every instance where it stays.
    for e in sync.changed {
        if at:=instance_of(sync,e);at>=0 && !instance_wanted(sync,a,t,e) && !instance_remove(sync,a,r,t,at,frame) {sync_fail(sync,r);return}
    }
    // What starts being drawn comes after those of the world, and is made with what changed.
    for e in sync.changed {
        if instance_of(sync,e)>=0 || !instance_wanted(sync,a,t,e) {continue}
        if _,kept:=core.entity_map_put(&sync.drawn,e,Drawn{changed=true});!kept {sync_fail(sync,r);return}
    }
    // The mesh a visual instance starts or stops replacing is made again, hidden or shown.
    for extra in extras {
        e:=core.Entity(extra.object_id)
        drawn:=core.entity_map_get(&sync.drawn,e)
        if !extra.replace_source || drawn==nil {continue}
        if drawn.replaced==0 {
            push(sync,&sync.replaced,e)
            instance_changed(sync,e)
        }
        drawn.replaced=sync.round
    }
    #reverse for e,i in sync.replaced {
        drawn:=core.entity_map_get(&sync.drawn,e)
        if drawn!=nil && drawn.replaced==sync.round {continue}
        if drawn!=nil {
            drawn.replaced=0
            instance_changed(sync,e)
        }
        unordered_remove(&sync.replaced,i)
    }
    clear(&sync.tinted);clear(&sync.tinted_colors);clear(&sync.tinted_emissions);clear(&sync.tinted_values)
    values_settle(sync,a,r,t,t.values,&c.values)
    lives_settle(sync,a,r,t,hierarchy,t.lives,&c.lives)
    // What an instance gives over the rows it shows holds them as they were then: a row that
    // took other values since (a texture that arrived, an edit) has them given again.
    if epoch:=gpu.materials_epoch(r);epoch!=sync.material_epoch {
        sync.material_epoch=epoch
        for e in sync.deriving {values_settle_entity(sync,a,r,t,e)}
    }
    // The instances to make again, in runs the renderer takes at once: those that came are the last one.
    clear(&sync.made)
    for e in sync.changed {
        if drawn:=core.entity_map_get(&sync.drawn,e);drawn!=nil && drawn.changed {
            drawn.changed=false
            at:=instance_of(sync,e)
            stand_in_leave(sync,r,at)
            push(sync,&sync.made,u32(at))
            if !drawn.alone {
                if len(sync.fresh)==0 {sync.fresh_since=sync.round}
                drawn.looked,sync.fresh_at=0,sync.round+STAND_IN_ROUNDS
                push(sync,&sync.fresh,e)
            }
        }
    }
    clear(&sync.changed)
    slice.sort(sync.made[:])
    for i:=0;i<len(sync.made); {
        first:=sync.made[i]
        clear(&sync.shown)
        // Bound staging even when a whole world arrives. Reuse it across runs and frames.
        for ;i<len(sync.made) && len(sync.shown)<128 && sync.made[i]==first+u32(len(sync.shown));i+=1 {
            instance,made:=instance_given(sync,a,t,int(sync.made[i]),frame)
            push(sync,&sync.shown,instance)
            if !made || sync.starved {sync_fail(sync,r);return}
        }
        host.assets_commit(a)
        if !gpu.scene_update(r,first,sync.shown[:]) {sync_fail(sync,r);return}
    }
    instances_moved(sync,t,c.worlds,frame,hierarchy,&app.jobs)
    if sync.starved {sync_fail(sync,r);return}
    for at,i in sync.moved {
        if sync.drawn.values[at].stand_in!=0 && gpu.scene_moves(r,at,sync.moved_transforms[i],sync.moved_anchors[i]) {stand_in_leave(sync,r,int(at))}
    }
    // The renderer leaves where it is what did not move, and as it is what has the same tint.
    if len(sync.moved)>0 {gpu.scene_move(r,sync.moved[:],sync.moved_transforms[:],sync.moved_anchors[:])}
    if len(sync.tinted)>0 {gpu.scene_tint(r,sync.tinted[:],sync.tinted_colors[:],sync.tinted_emissions[:],sync.tinted_values[:])}
    // The visual instances of the frame, after those of the world.
    host.assets_commit(a)
    extras_given,kept:=extras_give(sync,r,extras)
    if !kept {sync_fail(sync,r);return}
    // The derived rows in use, when a round of them was opened, some were derived or the visual instances show other rows than in the last one: those of the batches, of the instances that derive theirs and of the visual instances.
    rows:=extras_given?u64(len(extras)):sync.extra_rows
    if extras_given {for &instance in extras {
        rows=rows*31+u64(instance.material)
        for row in instance.slot_materials {rows=rows*31+u64(row)}
        for layer in instance.overlays.entries {rows=rows*31+u64(layer.material)}
    }}
    if a.appearance!=sync.assets_appearance || a.stats.derived!=sync.derived || rows!=sync.extra_rows {
        if a.appearance==sync.assets_appearance {host.assets_appearance_begin(a)}
        batches_retain(a,r)
        #reverse for e,i in sync.deriving {
            at:=instance_of(sync,e)
            if at<0 || !sync.drawn.values[at].derives {
                unordered_remove(&sync.deriving,i)
                continue
            }
            if material,slots,overlays,held:=gpu.scene_instance_materials(r,u32(at));held {instance_materials_retain(a,material,slots,overlays)}
        }
        for instance in extras {instance_materials_retain(a,instance.material,instance.slot_materials,instance.overlays)}
        for light in r.scene.lights {if row,rect:=gpu.light_emission_row(light);rect {host.assets_material_retain(a,row)}}
        host.assets_appearance_end(a);host.assets_commit(a)
        sync.assets_appearance,sync.derived,sync.extra_rows=a.appearance,a.stats.derived,rows
    }

    // Those that come over many frames, as a section streams in, are looked at together, but not put off for ever.
    if len(sync.fresh)>0 && (sync.round>=sync.fresh_at || sync.round-sync.fresh_since>=STAND_IN_LOOKS*STAND_IN_ROUNDS) {stand_ins_find(sync,r,world_key(id))}

    lights_settle(sync,a,r,t,&c,sync.under[:shaded],extras)
    // The sun that lights the world: the one previewed, or else the first not hidden.
    // .ptr spelled out: a field reached through using in a ternary is loaded before its nil check (see ODIN_WORKAROUNDS).
    own:gpu.Sun_Desc
    fade:Sun_Height_Fade
    if sun,direction,found:=sun_on(worlds,suns,preview.ptr!=nil?preview.ptr.sun:core.NONE,hidden,parents);found {
        own={direction=direction,color=sun.color,illuminance=sun.illuminance,enabled=true,disc=sun.disc,indirect=sun.indirect,scattering=sun.scattering,shadowless=!sun.shadows}
        fade=sun.height_fade
    }
    sky_entity,sky,sky_found:=sky_previewed(skies,preview)
    if !sky_found {sky_entity,sky,sky_found=sky_active(skies,hidden,parents)}
    environment:=sky_environment(sky_entity,sky,sky_found,own.enabled,worlds,a,problems)
    // It dims with the height of the view.
    given:=own
    given.illuminance*=sun_height_factor(fade,view.position.y)
    environment_scale(&given,&environment,light_scale,preview)
    if given.enabled && given.illuminance==0 {given.shadowless=true}
    looked:=view.position
    if preview.ptr!=nil && preview.section!=core.NONE {
        if at,placed:=core.get(worlds,preview.section);placed {looked=at.position}
    }
    look:=view_volume_at(view_volumes,{volumes,worlds,parents,sections,splines},cameras,view.look,looked)
    environment.sky_dimmed=1-clamp(look.sky_scale,0,1)
    if given!=sync.sun || environment!=sync.environment {gpu.scene_set_environment(r,given,environment)}
    sync.sun=given
    sync.environment=environment
    gpu.scene_set_indirect(r,bounce_scale(bounces,hidden,parents))

    exposure:=host.render_exposure(view_exposure_of(look))
    exposure.own=false
    gpu.scene_set_exposure(r,exposure)
    gpu.scene_set_display(r,look.display)
    if whole || outline_styles.ptr^!=sync.outline_styles {
        gpu.renderer_set_outline_style(r,outline_style_of(outline_styles.ptr^))
        sync.outline_styles=outline_styles.ptr^
    }
    view_postprocess_sync(a,r,0,look.layers,&sync.postprocess,view_volumes,problems)
    values_refused_report(problems,gpu.scene_values_refused(r))
    material_parameters_report(problems,a)
    if sync.starved {sync_fail(sync,r)}
}

// The instances the renderer draws without what their entities give them,
// said as a problem of the world: an audit and whoever waits for a world
// without problems see it, as engine.status does in renderer_problem.
@(private)
values_refused_report :: proc(problems:^core.Problems,refused:int) {
    if refused<=0 {return}
    core.report(problems,core.NONE,"render.instance_values","%d instances are drawn without the tint, the materials of slots or the values their entities give them: the index pool of the renderer has no room for them. Fewer sections loaded at once (Streaming_Settings) or fewer instances that override their mesh free it; renderer_problem of engine.status says what the pools hold",refused)
}

// The values of the parameters of materials their programs do not take, which draw as if not given.
@(private)
material_parameters_report :: proc(problems:^core.Problems,a:^host.Assets) {
    for e in host.assets_errors(a) {
        if e.problem==.Parameter {core.report(problems,core.NONE,"render.material_parameter","%s",host.assets_error_text(a,e))}
    }
}

// The tables render_sync makes instances and lights from.
@(private)
Sync_Tables :: struct {
    worlds:^core.Table(core.World_Transform,.Read),
    meshes:^core.Table(Mesh_Renderer,.Read),generated:^core.Table(Generated_Mesh,.Read),
    slots:^core.Table(Material_Slots,.Read),
    values:^core.Table(Material_Values,.Read),
    lives:^core.Table(Material_Live,.Read),
    hidden:^core.Table(Hidden,.Read),
    carried:^core.Table(core.Carried,.Read), // a rider of a mount that hides it is not drawn
    elsewhere:^core.Table(Drawn_Elsewhere,.Read),
    parents:^core.Table(core.Parent,.Read),
    highlights:^core.Table(Highlight,.Read),
    outlines:^core.Table(Outline,.Read),
    offsets:^core.Table(Draw_Offset,.Read),
    layers:^core.Table(Layers,.Read),
    locals:^core.Table(core.Transform,.Read), // what instance_place chains what a camera carries from
    cameras:^core.Table(Camera,.Read),
    points:^core.Table(Point_Light,.Read),
    spots:^core.Table(Spot_Light,.Read),
    rects:^core.Table(Rect_Light,.Read),
    emissions:^core.Table(Light_Emission,.Read),
    posed:^Posed_Meshes,
    owned:[VIEW_SLOTS]core.Entity, // View_Bodies
    viewmodels:^core.Table(Viewmodel,.Read),
    draws:core.Ref(Draw_Transforms),
    chosen:core.Ref(View_Camera),
    problems:^core.Problems,
}

// What each table was when the sync last looked, and what it changed since.
@(private)
Sync_Seen :: struct {meshes,generated,slots,worlds,values,lives,hidden,carried,elsewhere,parents,offsets,layers,highlights,outlines,points,spots,rects,emissions,viewmodels:core.Seen}
@(private)
Sync_Changes :: struct {meshes,generated,slots,worlds,values,lives,hidden,carried,elsewhere,parents,offsets,layers,highlights,outlines,points,spots,rects,emissions,viewmodels:core.Changes}

// What the tables changed since the last frame. whole: one of them is other
// rows than the sync saw, and what it lost is not known.
@(private)
sync_changes :: proc(sync:^Render_Sync,t:Sync_Tables) -> (c:Sync_Changes,whole:bool) {
    s:=&sync.seen
    c={
        meshes=core.changes(t.meshes,&s.meshes),generated=core.changes(t.generated,&s.generated),slots=core.changes(t.slots,&s.slots),worlds=core.changes(t.worlds,&s.worlds),values=core.changes(t.values,&s.values),lives=core.changes(t.lives,&s.lives),
        hidden=core.changes(t.hidden,&s.hidden),carried=core.changes(t.carried,&s.carried),elsewhere=core.changes(t.elsewhere,&s.elsewhere),parents=core.changes(t.parents,&s.parents),
        offsets=core.changes(t.offsets,&s.offsets),layers=core.changes(t.layers,&s.layers),
        highlights=core.changes(t.highlights,&s.highlights),outlines=core.changes(t.outlines,&s.outlines),points=core.changes(t.points,&s.points),
        spots=core.changes(t.spots,&s.spots),rects=core.changes(t.rects,&s.rects),emissions=core.changes(t.emissions,&s.emissions),
        viewmodels=core.changes(t.viewmodels,&s.viewmodels),
    }
    whole=c.meshes.all || c.generated.all || c.slots.all || c.worlds.all || c.values.all || c.lives.all || c.hidden.all || c.carried.all || c.elsewhere.all || c.parents.all || c.offsets.all
    whole||=c.layers.all || c.highlights.all || c.outlines.all || c.points.all || c.spots.all || c.rects.all || c.emissions.all
    return
}

// Forgets what the renderer was given: every row of every table is a change
// again, the instances that come take the places of those the renderer has,
// and its lights go.
@(private)
sync_forget :: proc(sync:^Render_Sync,r:^gpu.Renderer) {
    core.entity_map_clear(&sync.drawn)
    stand_ins_clear(sync,r)
    clear(&sync.fresh)
    sync.extras_first=-1
    for _,users in sync.mesh_users {delete(users)}
    clear(&sync.mesh_users)
    clear(&sync.changed_materials)
    for _,waiting in sync.arriving {delete(waiting)}
    clear(&sync.arriving)
    clear(&sync.changed);clear(&sync.lerping);clear(&sync.deriving);clear(&sync.replaced)
    clear(&sync.light_owners)
    for &lit in sync.lit {core.entity_map_clear(&lit)}
    lights_clear(r)
    sync.seen={}
    sync.owned={}
    sync.starved=false
}

// Gives the renderer the visual instances of the frame from the block after
// the instances of the world, those alone that are other than it has, and
// takes what is past them. given: some were, or went.
@(private)
extras_give :: proc(sync:^Render_Sync,r:^gpu.Renderer,extras:[]gpu.Instance_Desc) -> (given,ok:bool) {
    world:=len(sync.drawn.entities)
    first:=mem.align_forward_int(world,DRAWN_BLOCK)
    if !gpu.scene_absent(r,u32(world),u32(first)) {return}
    // What an instance holds over the rows it shows is of their values then, and one refused asks for room again.
    epoch:=gpu.materials_epoch(r)
    stale:=epoch!=sync.extras_epoch
    same:=first==sync.extras_first && gpu.scene_values_refused(r)==0
    given=!same || len(extras)!=len(sync.extras)
    had:=same?min(len(sync.extras),len(extras)):0
    // A few that arrive over several frames do not copy the rest each time.
    if count:=len(extras);(count>cap(sync.extras) || sync.extras==nil) && reserve(&sync.extras,count+max(16,count/4))!=nil {return}
    if resize(&sync.extras,len(extras))!=nil {return}
    sync.extras_first,sync.extras_epoch=first,epoch
    for i:=0;i<len(extras); {
        from:=i
        for ;i<len(extras) && (i>=had || stale && extras[i].material_values.count>0 || extras[i]!=sync.extras[i] || !gpu.scene_instance_held(r,u32(first+i),extras[i]));i+=1 {}
        if i==from {i+=1;continue}
        if !gpu.scene_update(r,u32(first+from),extras[from:i]) {return}
        copy(sync.extras[from:i],extras[from:i])
        given=true
    }
    return given,gpu.scene_update(r,u32(first+len(extras)),nil,true)
}

// The renderer without lights, the last going first.
@(private)
lights_clear :: proc(r:^gpu.Renderer) {
    for i:=len(r.scene.lights)-1;i>=0;i-=1 {gpu.scene_light_remove(r,u32(i))}
}

// Without memory, or refused by the renderer: its scene is empty until a
// frame gives it everything again.
@(private)
sync_fail :: proc(sync:^Render_Sync,r:^gpu.Renderer) {
    stand_ins_clear(sync,r)
    gpu.scene_update(r,0,nil,true)
    sync.extras_first=-1
    sync.synced,sync.starved=false,false
}

// Appends to a list of the sync. Without memory the frame goes on without it
// and ends with an empty scene (sync_fail).
@(private)
push :: proc(sync:^Render_Sync,list:^[dynamic]$T,value:T) {
    if _,error:=append(list,value);error!=nil {sync.starved=true}
}

// The renderer's outline of the game's styles. Values out of range are
// brought into it.
@(private)
outline_style_of :: proc(styles:Outline_Styles) -> (style:gpu.Highlight_Style) {
    style.width=clamp(styles.width,0,16)
    for s,i in styles.styles {
        for v,axis in s.color {style.colors[i][axis]=clamp(v,0,1)}
        style.fill[i]=clamp(s.fill,0,1)
        style.behind[i]=clamp(s.behind,0,1)
    }
    return
}

// The instance of an entity, if it is drawn, is made again in this frame.
@(private)
instance_changed :: proc(sync:^Render_Sync,e:core.Entity) {
    if drawn:=core.entity_map_get(&sync.drawn,e);drawn!=nil && !drawn.changed {
        drawn.changed=true
        push(sync,&sync.changed,e)
    }
}

// An entity whose mesh may start or stop being drawn, or be made again.
@(private)
entity_changed :: proc(sync:^Render_Sync,e:core.Entity) {
    if instance_of(sync,e)>=0 {instance_changed(sync,e)} else {push(sync,&sync.changed,e)}
}

// The entities a table changed go to under; below, also what hangs from them.
@(private)
changes_gather :: proc(sync:^Render_Sync,h:core.Ref(core.Hierarchy),table:^core.Table($T,$A),c:core.Changes,below:bool) {
    c:=c
    for e in c.gone {
        if below {subtree_gather(sync,h,e)} else {push(sync,&sync.under,e)}
    }
    for row in core.each_changed(table,&c) {
        if e:=core.entity_at(table,row);below {subtree_gather(sync,h,e)} else {push(sync,&sync.under,e)}
    }
}

// e and what hangs from it go to under.
@(private)
subtree_gather :: proc(sync:^Render_Sync,h:core.Ref(core.Hierarchy),e:core.Entity) {
    for at:=e;at!=core.NONE;at=core.subtree_next(h,e,at) {push(sync,&sync.under,at)}
}

// What replaces the mesh of an entity, as a skinned copy of it, is drawn in
// its layers and as the body it is of, unless it says otherwise.
@(private)
extras_inherit :: proc(t:Sync_Tables,extras:[]gpu.Instance_Desc) {
    for &extra in extras {
        if !extra.replace_source || extra.object_id==0 {continue}
        e:=core.Entity(extra.object_id)
        if in_layers,has_layers:=core.get(t.layers,e);has_layers && extra.layers==0 {extra.layers=in_layers.mask}
        if extra.owner==0 {extra.owner=body_owner(t,e)}
        extra.viewmodel||=in_viewmodel(t,extra.owner,e)
    }
}

// Whether e, of the body of owner (body_owner), is or hangs from a Viewmodel.
@(private)
in_viewmodel :: proc(t:Sync_Tables,owner:u8,e:core.Entity) -> bool {
    return owner!=0 && t.viewmodels!=nil && core.count(t.viewmodels)>0 && core.ancestor_with(t.parents,t.viewmodels,e)!=core.NONE
}

// The field of view the renderer draws the viewmodel of each local body
// with: that of a Viewmodel in it.
@(private)
viewmodels_settle :: proc(r:^gpu.Renderer,t:Sync_Tables,viewmodels:^core.Table(Viewmodel,.Read)) {
    fovs:[gpu.OWNER_SLOTS]f32
    for row in 0..<(core.count(viewmodels) if viewmodels!=nil else 0) {
        slot:=body_owner(t,core.entity_at(viewmodels,row))
        if slot!=0 && int(slot)<=len(fovs) {fovs[slot-1]=viewmodel_fov(core.at(viewmodels,row))}
    }
    gpu.scene_set_viewmodels(r,fovs)
}

// 1 + the local slot whose body e is or hangs from; 0: none.
@(private)
body_owner :: proc(t:Sync_Tables,e:core.Entity) -> u8 {
    if t.owned=={} {return 0}
    for at:=e;at!=core.NONE; {
        for body,i in t.owned {
            if body==at {return u8(i+1)}
        }
        parent,has_parent:=core.get(t.parents,at)
        if !has_parent {break}
        at=parent.entity
    }
    return 0
}

// Whether the mesh of an entity is drawn: on, placed, not drawn by another
// library, and with a mesh the renderer has. One whose mesh arrives waits
// for it in sync.arriving.
@(private)
instance_wanted :: proc(sync:^Render_Sync,a:^host.Assets,t:Sync_Tables,e:core.Entity) -> bool {
    static,has_mesh:=mesh_of(t.meshes,t.generated,e)
    if !has_mesh || !core.has(t.worlds,e) || core.has(t.elsewhere,e) {return false}
    if static.mesh!={} && host.assets_mesh_shown(a,static.mesh)==nil && host.assets_arriving(a,static.mesh) {
        waiting:=sync.arriving[static.mesh]
        // Without memory for the note it is drawn once anything makes it change.
        if append(&waiting,e)==1 {sync.arriving[static.mesh]=waiting}
        return false
    }
    _,known:=mesh_handle(a,static)
    return known
}

// The mesh of the renderer a Mesh_Renderer draws; false while it has none.
mesh_handle :: proc(a:^host.Assets,static:Mesh_Renderer) -> (handle:Mesh_Handle,ok:bool) {
    mesh:=static.mesh!={}?host.assets_mesh(a,static.mesh):host.assets_shape(a,static.shape)
    if mesh==nil || mesh.handle==host.ASSETS_MESH_NONE {return}
    return mesh.handle,true
}

// The bind of each joint of a mesh, the inverse of its inverse_bind, in
// allocator. The palette of a skin (skin_bones_range) moves points of the
// mesh at bind, since it is joint * inverse_bind: a point given in the space
// of a bone goes through the bind of its joint first. A joint whose
// inverse_bind has no inverse is bound at the identity. None for a mesh
// without joints, one that is not there, or without memory.
mesh_joint_binds :: proc(a:^host.Assets,mesh:base.Asset_Id,allocator:=context.allocator) -> []mm.Mat4 {
    if a==nil || mesh=={} {return nil}
    file:asset.Asset
    if host.assets_file(a,mesh,asset.KIND_MESH,&file)!=.None {return nil}
    defer asset.asset_close(&file)
    view,failed:=asset.mesh_view(&file,&a.types)
    if failed!=.None || len(view.joints)==0 {return nil}
    binds,no_memory:=make([]mm.Mat4,len(view.joints),allocator)
    if no_memory!=nil {return nil}
    for joint,at in view.joints {
        binds[at]=linalg.inverse(joint.inverse_bind) if abs(linalg.determinant(joint.inverse_bind))>=1e-12 else mm.MAT4_IDENTITY
    }
    return binds
}

// The instance of the mesh of an entity, with its values, visibility,
// outline and layers, and with the mesh a library poses for it in place of
// its own (Posed_Meshes).
@(private)
instance_make :: proc(
    a:^host.Assets,t:Sync_Tables,e:core.Entity,static:Mesh_Renderer,
    world:core.World_Transform,frame:core.Frame_Time,origin:mm.Vec3,
) -> (instance:gpu.Instance_Desc,derives,ok:bool) {
    values,live:=entity_values(t,e)
    anchor,transform:=instance_place(world,frame,t.offsets,t.parents,t.worlds,t.locals,
        t.cameras,e,t.draws,origin,t.chosen)
    instance,ok=mesh_instance(a,static,transform,values,&live,entity_slots(t,e))
    instance.anchor=anchor
    if !ok {return}
    if pose:=t.posed!=nil?core.entity_map_get(&t.posed.poses,e):nil;pose!=nil {
        if (pose.replace_source || pose.source==instance.mesh) && gpu.pose_valid(a.renderer,pose.pose) &&
           gpu.pose_source(a.renderer,pose.pose)==pose.source {
            instance.mesh,instance.pose=pose.source,pose.pose
        }
    }
    instance.object_id=u64(e)
    instance.hidden=is_hidden(t.hidden,t.parents,e) || rider_hidden(t.carried,t.parents,e)
    if !instance.hidden {instance.highlight=instance_outline(t.highlights,t.outlines,t.parents,e)}
    if in_layers,has_layers:=core.get(t.layers,e);has_layers {instance.layers=in_layers.mask}
    instance.owner=body_owner(t,e)
    instance.viewmodel=in_viewmodel(t,instance.owner,e)
    return instance,!material_values_plain(&values) || live!={} || instance.overlays.count>0,true
}

// Wildcard slot marker for Material_Live named values inherited from ancestors
// (matched by parameter hash across every slot, overridden by child's own).
@(private)
MATERIAL_SLOT_ANY :: u8(0xff)

// What an entity gives its materials: what it authors, or the default, and
// what is live (inheriting named Material_Live values by parameter hash down Parent).
@(private)
entity_values :: proc(t:Sync_Tables,e:core.Entity) -> (values:Material_Values,live:Material_Live) {
    values=appearance_of(t.values,t.generated,e)
    live,_=core.get(t.lives,e)
    defer values_lost_report(t.problems,e,&values,&live)
    if t.lives==nil || core.count(t.lives)==0 || t.parents==nil {return}
    at:=e
    for _ in 0..=core.HIERARCHY_DEPTH {
        parent,has_parent:=core.get(t.parents,at)
        if !has_parent || parent.entity==core.NONE {break}
        at=parent.entity
        if anc,has_live:=core.get(t.lives,at);has_live {
            live.values_lost|=anc.values_lost
            for name,i in anc.names[:min(int(anc.count),len(anc.names))] {
                if material_value_find(&live,int(MATERIAL_SLOT_ANY),name)>=0 {continue}
                if int(live.count)>=len(live.names) {live.values_lost=true;break}
                live.slots[live.count]=MATERIAL_SLOT_ANY
                live.names[live.count]=name
                live.values[live.count]=anc.values[i]
                live.count+=1
            }
        }
    }
    return
}

// What an entity was given beyond what it holds, which no material of it
// shows: said where it is drawn, for the callers that let the false of
// material_value and material_texture go.
@(private)
values_lost_report :: proc(problems:^core.Problems,e:core.Entity,values:^Material_Values,live:^Material_Live=nil) {
    if values.values_lost || live!=nil && live.values_lost {
        core.report(problems,e,"render.material_values","this entity was given more than the %d values by name its %s holds among all its material slots, so some are not drawn; give it fewer names or slots, take away with material_value_drop those it no longer needs, or put them in its material",MATERIAL_VALUES_CAPACITY,values.values_lost?"Material_Values":"Material_Live, with those of its parents,")
    }
    if values.textures_lost {
        core.report(problems,e,"render.material_textures","this entity was given more than the %d textures its Material_Values holds among all its material slots, so some are not drawn; take away with material_texture_drop those it no longer needs, or put them in its material",MATERIAL_VALUES_TEXTURES)
    }
}

// The materials an entity shows slot by slot; none without a Material_Slots.
@(private)
entity_slots :: proc(t:Sync_Tables,e:core.Entity) -> Material_Slots {
    slots,_:=core.get(t.slots,e)
    return slots
}

// The instance of the world at `at` as its rows are now, for the renderer,
// and what the sync keeps of it. False for one that cannot be drawn: it is
// to go in this frame.
@(private)
instance_given :: proc(sync:^Render_Sync,a:^host.Assets,t:Sync_Tables,at:int,frame:core.Frame_Time) -> (instance:gpu.Instance_Desc,ok:bool) {
    e:=sync.drawn.entities[at]
    origin:mm.Vec3
    static,has_mesh:=mesh_of(t.meshes,t.generated,e,origin=&origin)
    world,placed:=core.get(t.worlds,e)
    if !has_mesh || !placed {return}
    // The rows it derives are of a round of them, which the frame closes with those in use.
    if a.appearance==sync.assets_appearance {host.assets_appearance_begin(a)}
    derives:bool
    instance,derives=instance_make(a,t,e,static,world,frame,origin) or_return
    drawn:=&sync.drawn.values[at]
    drawn.placed=sync.round
    // A slot at another origin is another surface, even when it reuses the same mesh.
    drawn.shifted=origin!={}
    if drawn.shifted {instance.copy_variant=base.hash64(mem.ptr_to_bytes(&origin))|1}
    if drawn.mesh!=static.mesh {
        mesh_user_remove(sync,drawn.mesh,e)
        mesh_user_add(sync,static.mesh,e)
    }
    lerp:=world.previous!=world.transform
    if derives && !drawn.derives {push(sync,&sync.deriving,e)}
    if lerp && !drawn.lerp {push(sync,&sync.lerping,e)}
    drawn.mesh,drawn.derives,drawn.lerp=static.mesh,derives,lerp
    instance.hidden||=drawn.replaced!=0
    return instance,true
}

// The Material_Values or Material_Live written or added. Those of an entity
// that shows the same rows with them are given in place: a color, an
// emission and the values its instance holds, which the renderer leaves as
// they are when they are the same. A texture and layers of its own make the
// instance again.
@(private)
values_settle_entity :: proc(sync:^Render_Sync,a:^host.Assets,r:^gpu.Renderer,t:Sync_Tables,e:core.Entity) {
    at:=instance_of(sync,e)
    if at<0 || sync.drawn.values[at].changed || sync.drawn.values[at].valued==sync.round {return}
    sync.drawn.values[at].valued=sync.round
    static,has_mesh:=mesh_of(t.meshes,t.generated,e)
    values,live:=entity_values(t,e)
    made,usable:=mesh_instance(a,static,1,values,&live,entity_slots(t,e))
    material,slots,overlays,held:=gpu.scene_instance_materials(r,u32(at))
    if !has_mesh || !usable || !held || made.material!=material || made.slot_materials!=slots || made.overlays!=overlays {
        instance_changed(sync,e)
        return
    }
    // Values given in place are as derived as those it was made with: a row they hold that changes gives them again.
    drawn:=&sync.drawn.values[at]
    derives:=!material_values_plain(&values) || live!={} || made.overlays.count>0
    if derives && !drawn.derives {push(sync,&sync.deriving,e)}
    drawn.derives=derives
    stand_in_leave(sync,r,at)
    push(sync,&sync.tinted,u32(at));push(sync,&sync.tinted_colors,made.tint);push(sync,&sync.tinted_emissions,made.emission);push(sync,&sync.tinted_values,made.material_values)
}

@(private)
values_settle :: proc(sync:^Render_Sync,a:^host.Assets,r:^gpu.Renderer,t:Sync_Tables,table:^core.Table($T,.Read),c:^core.Changes) {
    for row in core.each_changed(table,c) {
        values_settle_entity(sync,a,r,t,core.entity_at(table,row))
    }
}

// Material_Live named values inherit down Parent, so a live change settles the
// entity and every descendant in its subtree.
@(private)
lives_settle :: proc(sync:^Render_Sync,a:^host.Assets,r:^gpu.Renderer,t:Sync_Tables,h:core.Ref(core.Hierarchy),table:^core.Table(Material_Live,.Read),c:^core.Changes) {
    for row in core.each_changed(table,c) {
        root:=core.entity_at(table,row)
        for at:=root;at!=core.NONE;at=core.subtree_next(h,root,at) {
            values_settle_entity(sync,a,r,t,at)
        }
    }
}

// Keeps through a round of derived rows those an instance shows: its
// material, those of its slots and its layers.
@(private)
instance_materials_retain :: proc(a:^host.Assets,material:gpu.Material_Handle,slots:[32]u32,overlays:gpu.Instance_Overlays) {
    host.assets_material_retain(a,u32(material))
    for row in slots {if row>0 {host.assets_material_retain(a,row-1)}}
    for i in 0..<min(int(overlays.count),len(overlays.entries)) {host.assets_material_retain(a,u32(overlays.entries[i].material))}
}

// Takes out the instance at `at`, which is no longer drawn: the last one of
// the world takes its place, and the renderer is given it there, with the
// motion from where it had it. One that is to go too is not given: its place
// is given again when it goes. False when the renderer refused it.
@(private)
instance_remove :: proc(sync:^Render_Sync,a:^host.Assets,r:^gpu.Renderer,t:Sync_Tables,at:int,frame:core.Frame_Time) -> bool {
    last:=len(sync.drawn.values)-1
    stand_in_leave(sync,r,at);stand_in_leave(sync,r,last)
    mesh_user_remove(sync,sync.drawn.values[at].mesh,sync.drawn.entities[at])
    core.entity_map_remove_at(&sync.drawn,at)
    if at==last {return true}
    instance,made:=instance_given(sync,a,t,at,frame)
    if !made {return true}
    host.assets_commit(a)
    return gpu.scene_update(r,u32(at),{instance}) && gpu.scene_instance_was(r,u32(at),u32(last))
}

// The instance at `at` is drawn by its own row again, as it was: what changes
// it comes after.
@(private)
stand_in_leave :: proc(sync:^Render_Sync,r:^gpu.Renderer,at:int) {
    if at<0 || sync.drawn.values[at].stand_in==0 {return}
    drawn:=&sync.drawn.values[at]
    stand_in:=&sync.stand_ins[drawn.stand_in-1]
    drawn.stand_in=0
    stand_in.left-=1
    if stand_in.left==0 {
        gpu.batch_remove(r,stand_in.batch)
    } else {gpu.batch_stand_in_drop(r,stand_in.batch,drawn.member)}
    gpu.scene_stood_in(r,u32(at),false)
}

// The batches go; the rows they drew for are given again or go with them.
@(private)
stand_ins_clear :: proc(sync:^Render_Sync,r:^gpu.Renderer) {
    for stand_in in sync.stand_ins {if stand_in.left>0 {gpu.batch_remove(r,stand_in.batch)}}
    clear(&sync.stand_ins)
    for &drawn in sync.drawn.values {drawn.stand_in=0}
}

// Batches for the entities of fresh that stay as they are for STAND_IN_ROUNDS: STAND_IN_LEAST or more of one mesh, materials, tint,
// layers and shadows within a cell. Those alone are looked at, once, so a
// scene at rest costs nothing here. One without room for its batch keeps its row.
@(private)
stand_ins_find :: proc(sync:^Render_Sync,r:^gpu.Renderer,world:u64) {
    clear(&sync.standing)
    kept:=0
    for e in sync.fresh {
        at:=instance_of(sync,e)
        if at<0 {continue}
        drawn:=&sync.drawn.values[at]
        if drawn.stand_in!=0 || drawn.alone || drawn.derives || drawn.shifted || drawn.replaced!=0 {continue}
        if drawn.lerp || sync.round-drawn.placed<STAND_IN_ROUNDS {
            if drawn.looked<STAND_IN_LOOKS {drawn.looked+=1;sync.fresh[kept]=e;kept+=1}
            continue
        }
        desc,instance,fits:=gpu.scene_stand_in(r,u32(at))
        if !fits {continue}
        found:=Standing{at=u32(at),desc=desc,instance=instance}
        for &c,axis in found.cell {c=i32(math.floor(clamp(instance.position[axis]/STAND_IN_CELL,-1e9,1e9)))}
        look:=[11]u32{u32(desc.mesh),u32(desc.material),transmute(u32)desc.tint.x,transmute(u32)desc.tint.y,transmute(u32)desc.tint.z,desc.layers,u32(transmute(u8)desc.flags),u32(desc.moved),u32(found.cell.x),u32(found.cell.y),u32(found.cell.z)}
        found.key=base.hash64(mem.ptr_to_bytes(&look))~base.hash64(mem.slice_to_bytes(found.desc.slot_materials[:]))
        push(sync,&sync.standing,found)
    }
    base.truncate(&sync.fresh,kept)
    sync.fresh_since,sync.fresh_at=sync.round,sync.round+STAND_IN_ROUNDS
    slice.sort_by(sync.standing[:],proc(a,b:Standing) -> bool {return a.key<b.key || a.key==b.key && a.at<b.at})
    for first:=0;first<len(sync.standing); {
        head:=&sync.standing[first]
        clear(&sync.standing_instances)
        end:=first
        for ;end<len(sync.standing) && sync.standing[end].key==head.key && sync.standing[end].cell==head.cell && sync.standing[end].desc==head.desc;end+=1 {
            push(sync,&sync.standing_instances,sync.standing[end].instance)
        }
        members:=sync.standing[first:end]
        first=end
        if len(members)<STAND_IN_LEAST {continue}
        place:=0
        for place<len(sync.stand_ins) && sync.stand_ins[place].left>0 {place+=1}
        if place==len(sync.stand_ins) {push(sync,&sync.stand_ins,Stand_In{})}
        if sync.starved {return}
        batch,problem:=gpu.batch_set(r,0,world,head.desc,sync.standing_instances[:])
        if problem!="" {return}
        sync.stand_ins[place]={batch=batch,left=u32(len(members))}
        for member,k in members {
            drawn:=&sync.drawn.values[member.at]
            drawn.stand_in,drawn.member=u32(place+1),u32(k)
            gpu.scene_stood_in(r,member.at,true)
        }
    }
}

// The instances the renderer has: those of the meshes of the world, then the
// visual instances of the frame.
instance_count :: proc(renderer:^Renderer) -> int {return len(renderer.scene.instance_keys)}

// Changes when an index of the instances the renderer has names another, or
// they are another number: what was given to each by its index holds while it
// stays.
instance_revision :: proc(renderer:^Renderer) -> u64 {return renderer.scene.instance_revision}

// The object an instance of the renderer is drawn for (gpu.Instance_Desc.object_id):
// the entity of a mesh of the world, or what a visual instance names. 0 for none.
instance_object :: proc(renderer:^Renderer,instance:int) -> u64 {
    keys:=renderer.scene.instance_keys[:]
    return instance>=0 && instance<len(keys)?keys[instance].object:0
}

// Whether e or something above it is Hidden.
is_hidden :: proc(hidden:^core.Table(Hidden,$A),parents:^core.Table(core.Parent,$B),e:core.Entity) -> bool {
    return core.count(hidden)>0 && core.ancestor_with(parents,hidden,e)!=core.NONE
}

// Whether e, or something it hangs from, rides a mount that hides its rider.
rider_hidden :: proc(carried:^core.Table(core.Carried,$A),parents:^core.Table(core.Parent,$B),e:core.Entity) -> bool {
    if carried==nil || core.count(carried)==0 {return false}
    at:=e
    for _ in 0..=core.HIERARCHY_DEPTH {
        if at==core.NONE {return false}
        if rider,ok:=core.get(carried,at);ok && rider.hidden {return true}
        parent,hung:=core.get(parents,at)
        if !hung {return false}
        at=parent.entity
    }
    return false
}

// Where an entity is drawn: between its last two simulated places, at the alpha of the frame.
drawn_transform :: proc(world:core.World_Transform,frame:core.Frame_Time) -> mm.Transform {
    if frame.alpha>=1 {return world.transform}
    t:=world.transform
    t.position=linalg.lerp(world.previous.position,world.transform.position,frame.alpha)
    t.rotation=mm.quat_nlerp(world.previous.rotation,world.transform.rotation,frame.alpha)
    t.scale=linalg.lerp(world.previous.scale,world.transform.scale,frame.alpha)
    return t
}

@(private)
offset_of_entity :: proc(offsets:^core.Table(Draw_Offset,$A),parents:^core.Table(core.Parent,$B),worlds:^core.Table(core.World_Transform,$C),e:core.Entity) -> (offset:Draw_Offset,pivot:[3]f32,ok:bool) {
    if offsets==nil || core.count(offsets)==0 {return}
    at:=core.ancestor_with(parents,offsets,e)
    if at==core.NONE {return}
    found,_:=core.get(offsets,at)
    if found.offset=={} && (found.rotation==0 || found.rotation==1) {return}
    w,_:=core.get(worlds,at)
    return found,w.position,true
}

// Apply the current mesh origin to the sampled owner. Keeping a distant owner
// as the anchor preserves small local translations until the renderer rebases.
mesh_transform :: #force_inline proc "contextless" (
    owner:mm.Transform,origin:mm.Vec3,anchor:^mm.Vec3=nil,
) -> mm.Transform {
    if origin=={} {return owner}
    placed:=owner
    if anchor!=nil && anchor^=={} {
        anchor^=owner.position
        placed.position={}
    }
    placed.position=mm.transform_point(placed,origin)
    return placed
}

// The drawing relative to anchor (gpu.Instance_Desc.anchor).
instance_place :: proc(
    world:core.World_Transform,frame:core.Frame_Time,offsets:^core.Table(Draw_Offset,$A),
    parents:^core.Table(core.Parent,$B),worlds:^core.Table(core.World_Transform,$C),
    locals:^core.Table(core.Transform,.Read),cameras:^core.Table(Camera,.Read),
    e:core.Entity,draws:core.Ref(Draw_Transforms)={},origin:=mm.Vec3{},chosen:core.Ref(View_Camera)={},
) -> (anchor:[3]f32,transform:mm.Mat4) {
    eye,shown:=mesh_draw_transform(world,frame,offsets,parents,worlds,locals,cameras,e,draws,chosen)
    shown=draw_offset_apply(shown,offsets,parents,worlds,e)
    shown=mesh_transform(shown,origin,&eye)
    return eye,mm.transform_matrix(shown)
}

// The placement on which meshes and their deformations agree, before visual offsets.
// Camera-carried meshes keep their transform relative to their anchor.
mesh_draw_transform :: proc(
    world:core.World_Transform,frame:core.Frame_Time,offsets:^core.Table(Draw_Offset,$A),
    parents:^core.Table(core.Parent,$B),worlds:^core.Table(core.World_Transform,$C),
    locals:^core.Table(core.Transform,.Read),cameras:^core.Table(Camera,.Read),
    e:core.Entity,draws:core.Ref(Draw_Transforms),chosen:core.Ref(View_Camera)={},
) -> (anchor:[3]f32,shown:mm.Transform) {
    if eye,carried,ok:=camera_carried(frame,offsets,parents,worlds,locals,cameras,e,draws,chosen);ok {
        return eye,carried
    }
    return {},drawn_entity(world,frame,parents,worlds,e,draws,locals)
}

// Entities between a camera and what it carries, at most.
CARRIED_DEPTH :: 16

// What a camera carries (an entity under one, as a weapon in view) composed
// from the camera: the place of the camera, and its transform relative to
// that place, the transforms between them chained from its turn as
// World_Transform chains them from its place. Far from the centre of the
// world the step of f32 there lands on a World_Transform, a millimetre at 16
// km, and what is near the eye shakes by pixels as the camera moves; from the
// camera it keeps the step of its own size. World_Transform, the physics and
// what else reads them do not change. False for one no camera carries, one
// with a Draw_Offset, or one without the transforms it would be chained from.
camera_carried :: proc(frame:core.Frame_Time,offsets:^core.Table(Draw_Offset,$A),parents:^core.Table(core.Parent,$B),worlds:^core.Table(core.World_Transform,$C),locals:^core.Table(core.Transform,$D),cameras:^core.Table(Camera,$E),e:core.Entity,draws:core.Ref(Draw_Transforms)={},chosen:core.Ref(View_Camera)={}) -> (eye:[3]f32,carried:mm.Transform,ok:bool) {
    if cameras==nil || locals==nil || parents==nil || core.count(cameras)==0 {return}
    chain:[CARRIED_DEPTH]core.Entity
    n:=0
    at:=e
    for at==e || !core.has(cameras,at) {
        if n==len(chain) || !core.has(locals,at) {return}
        chain[n]=at
        n+=1
        parent,has_parent:=core.get(parents,at)
        if !has_parent {return}
        at=parent.entity
    }
    if _,_,offset:=offset_of_entity(offsets,parents,worlds,e);offset {return}
    camera,placed:=core.get(worlds,at)
    if !placed {return}
    // Use camera.transform directly only when Camera_Follow already interpolated it in late;
    // fixed-tick cameras without Camera_Follow interpolate previous -> transform like every other entity.
    is_live:=chosen.ptr!=nil && chosen.entity==at && chosen.live
    shown:=drawn_entity(camera,frame,parents,worlds,at,draws,core.read(locals),live=is_live)
    if draws.ptr!=nil && len(draws.roots.values)>0 {
        for member in chain[:n] {
            if core.entity_map_get(&draws.roots,member)==nil {continue}
            world,found:=core.get(worlds,e)
            if !found {return}
            carried=drawn_entity(world,frame,parents,worlds,e,draws,core.read(locals),
                origin=shown.position)
            return shown.position,carried,true
        }
    }
    carried=shown
    carried.position={}
    for i:=n-1;i>=0;i-=1 {
        local,_:=core.get(locals,chain[i])
        carried=mm.transform_compose(carried,core.to_math(local))
    }
    return shown.position,carried,true
}

@(private)
draw_offset_apply :: proc(shown:mm.Transform,offsets:^core.Table(Draw_Offset,$A),
    parents:^core.Table(core.Parent,$B),worlds:^core.Table(core.World_Transform,$C),e:core.Entity,
) -> mm.Transform {
    shown:=shown
    if offset,pivot,ok:=offset_of_entity(offsets,parents,worlds,e);ok {
        rotation:=offset.rotation!=0?offset.rotation:1
        shown.position=pivot+offset.offset+mm.quat_rotate(rotation,shown.position-pivot)
        shown.rotation=rotation*shown.rotation
    }
    return shown
}

// The same slots and layer source as mesh_instance, before any rows are derived.
@(private)
instance_shows :: proc(a:^host.Assets,t:Sync_Tables,e:core.Entity,changed:map[base.Asset_Id]bool) -> bool {
    static,has_mesh:=mesh_of(t.meshes,t.generated,e)
    if !has_mesh {return false}
    slots:=entity_slots(t,e)
    mesh:=static.mesh!={}?host.assets_mesh(a,static.mesh):nil
    for slot in 0..<(mesh!=nil?max(int(mesh.slot_count),1):1) {
        if changed[slot_material(static,slots,mesh,slot)] {return true}
    }
    values:=appearance_of(t.values,t.generated,e)
    layers:=values.overlays[:min(int(values.overlay_count),len(values.overlays))]
    if !values.own_overlays {
        owner:=host.assets_material(a,slot_material(static,slots,mesh,0))
        if owner==nil {return false}
        layers=owner.overlays[:owner.overlay_count]
    }
    for overlay in layers {
        if overlay.enabled && changed[overlay.material] {return true}
    }
    return false
}

@(private)
mesh_user_add :: proc(sync:^Render_Sync,id:base.Asset_Id,e:core.Entity) {
    if id=={} {return}
    users:=sync.mesh_users[id]
    push(sync,&users,e)
    sync.mesh_users[id]=users
}

@(private)
mesh_user_remove :: proc(sync:^Render_Sync,id:base.Asset_Id,e:core.Entity) {
    if id=={} {return}
    users,found:=sync.mesh_users[id]
    if !found {return}
    for value,i in users {if value==e {unordered_remove(&users,i);break}}
    if len(users)==0 {delete(users);delete_key(&sync.mesh_users,id)} else {sync.mesh_users[id]=users}
}

// The sun that lights the world: the one previewed (Environment_Preview), or
// else the first not hidden.
@(private)
sun_on :: proc(worlds:^core.Table(core.World_Transform,$A),suns:^core.Table(Sun,$B),preview:core.Entity,hidden:^core.Table(Hidden,$C),parents:^core.Table(core.Parent,$D)) -> (sun:Sun,direction:[3]f32,found:bool) {
    if preview!=core.NONE && suns!=nil {
        if row:=core.raw_row(core.raw(suns),preview);row>=0 {
            if world,placed:=core.get(worlds,preview);placed {
                return suns.values[row],mm.quat_rotate(world.rotation,[3]f32{0,0,1}),true
            }
        }
    }
    placed:=core.join(suns,worlds)
    for e,sun,world in core.each_joined(&placed) {
        if !is_hidden(hidden,parents,e) {return sun,mm.quat_rotate(world.rotation,[3]f32{0,0,1}),true}
    }
    return
}

// An entity gives the renderer a light for each of these it has on, placed
// and not hidden.
@(private)
Light_Kind :: enum u8 {Point,Spot,Rect}

@(private)
Light_Owner :: struct {entity:core.Entity,kind:Light_Kind}

// The light of a kind of an entity as its rows are now: given, given again,
// or taken out, when the last light of the renderer takes its place.
@(private)
light_settle :: proc(sync:^Render_Sync,a:^host.Assets,r:^gpu.Renderer,t:Sync_Tables,extras:[]gpu.Instance_Desc,e:core.Entity,kind:Light_Kind) {
    desc:gpu.Light_Desc
    on:=false
    world,placed:=core.get(t.worlds,e)
    switch kind {
    case .Point:
        if point,has:=core.get(t.points,e);has && placed {
            desc=point_desc(world,point)
            on=true
        }
    case .Spot:
        if spot,has:=core.get(t.spots,e);has && placed {
            desc=spot_desc(world,spot,a)
            on=true
        }
    case .Rect:
        if rect,has:=core.get(t.rects,e);has && placed {
            desc=rect_desc(world,rect,a)
            on=true
            if emission,shows:=core.get(t.emissions,e);shows && desc.texture==0 {desc.material=emission_material(sync,a,r,t,extras,e,u32(emission.slot))}
        }
    }
    on&&=gpu.light_gives(desc) && !is_hidden(t.hidden,t.parents,e)
    at:=core.entity_map_get(&sync.lit[kind],e)
    switch {
    case at==nil && !on:
    case at==nil:
        // Without memory in the renderer or here for the light, a later frame gives it everything again.
        if !gpu.scene_light_update(r,u32(len(sync.light_owners)),desc) {sync.starved=true;return}
        if _,kept:=core.entity_map_put(&sync.lit[kind],e,u32(len(sync.light_owners)));!kept {sync.starved=true;return}
        push(sync,&sync.light_owners,Light_Owner{e,kind})
    case on:
        if !gpu.scene_light_update(r,at^,desc) {sync.starved=true}
    case:
        // The last is the light of an entity: the extra lights come first.
        gpu.scene_light_remove(r,at^)
        last:=pop(&sync.light_owners)
        if place:=at^;int(place)<len(sync.light_owners) {
            sync.light_owners[place]=last
            core.entity_map_get(&sync.lit[last.kind],last.entity)^=place
        }
        core.entity_map_remove(&sync.lit[kind],e)
    }
}

// The lights whose rows, place or visibility changed since the last frame
// are given again; the others stay as the renderer has them.
@(private)
lights_settle :: proc(sync:^Render_Sync,a:^host.Assets,r:^gpu.Renderer,t:Sync_Tables,c:^Sync_Changes,shaded:[]core.Entity,extras:[]gpu.Instance_Desc) {
    rows :: proc(sync:^Render_Sync,a:^host.Assets,r:^gpu.Renderer,t:Sync_Tables,extras:[]gpu.Instance_Desc,table:^core.Table($T,$A),c:^core.Changes,kind:Light_Kind) {
        for e in c.gone {light_settle(sync,a,r,t,extras,e,kind)}
        for row in core.each_changed(table,c) {light_settle(sync,a,r,t,extras,core.entity_at(table,row),kind)}
    }
    rows(sync,a,r,t,extras,t.points,&c.points,.Point)
    rows(sync,a,r,t,extras,t.spots,&c.spots,.Spot)
    rows(sync,a,r,t,extras,t.rects,&c.rects,.Rect)
    rows(sync,a,r,t,extras,t.emissions,&c.emissions,.Rect)
    if core.count(t.points)+core.count(t.spots)+core.count(t.rects)+len(sync.light_owners)==0 {return}
    // Removed light components settled above. Most moving entities have no light.
    placed :: proc(sync:^Render_Sync,a:^host.Assets,r:^gpu.Renderer,t:Sync_Tables,extras:[]gpu.Instance_Desc,e:core.Entity) {
        if core.has(t.points,e) {light_settle(sync,a,r,t,extras,e,.Point)}
        if core.has(t.spots,e) {light_settle(sync,a,r,t,extras,e,.Spot)}
        if core.has(t.rects,e) {light_settle(sync,a,r,t,extras,e,.Rect)}
    }
    c.worlds.row=0
    for e in c.worlds.gone {placed(sync,a,r,t,extras,e)}
    for row in core.each_changed(t.worlds,&c.worlds) {placed(sync,a,r,t,extras,core.entity_at(t.worlds,row))}
    for e in shaded {placed(sync,a,r,t,extras,e)}
    // The material a screen shows changes with what its mesh is drawn with: made again, or replaced in this frame.
    if core.count(t.emissions)==0 {return}
    for at in sync.made {light_settle(sync,a,r,t,extras,sync.drawn.entities[at],.Rect)}
    for e in sync.replaced {light_settle(sync,a,r,t,extras,e,.Rect)}
    for at in sync.tinted {light_settle(sync,a,r,t,extras,sync.drawn.entities[at],.Rect)}
}

// A point light in the world: its sphere, or its tube along +X of its entity.
point_desc :: proc(world:core.World_Transform,point:Point_Light) -> gpu.Light_Desc {
    desc:=sphere_desc(world,point.color,point.intensity,point.range,point.radius,point.length,point.indirect,point.scattering)
    desc.shadowless=!point.shadows
    return desc
}

// A spot in the world: the sphere of a point light, where it points and its
// cone, and its texture, the width of it along +X of its entity.
spot_desc :: proc(world:core.World_Transform,spot:Spot_Light,a:^host.Assets) -> (desc:gpu.Light_Desc) {
    desc=sphere_desc(world,spot.color,spot.intensity,spot.range,spot.radius,spot.length,spot.indirect,spot.scattering)
    desc.direction,desc.cone,desc.inner,desc.shadowless=mm.quat_forward(world.rotation),spot.angle,spot.inner,!spot.shadows
    desc.texture,desc.texture_axis=image_texture(a,spot.texture),mm.quat_rotate(world.rotation,[3]f32{1,0,0})
    return
}

@(private)
sphere_desc :: proc(world:core.World_Transform,color:[3]f32,intensity,range,radius,length,indirect,scattering:f32) -> (desc:gpu.Light_Desc) {
    desc={position=world.position,color=color,intensity=intensity,range=range,radius=radius,indirect=indirect,scattering=scattering}
    if length>0 {desc.axis,desc.length=mm.quat_rotate(world.rotation,[3]f32{1,0,0}),length}
    return
}

// A rectangle in the world: the unit square of its entity, lighting the side
// -Z faces, and its texture. Its width runs along -X: seen from that side, its
// right.
rect_desc :: proc(world:core.World_Transform,rect:Rect_Light,a:^host.Assets) -> gpu.Light_Desc {
    return {
        position=world.position,color=rect.color,intensity=rect.luminance,range=rect.range,indirect=rect.indirect,scattering=rect.scattering,shadowless=!rect.shadows,
        direction=mm.quat_forward(world.rotation),axis=mm.quat_rotate(world.rotation,[3]f32{-1,0,0}),
        size={abs(world.scale.x),abs(world.scale.y)},texture=image_texture(a,rect.texture),
    }
}

// The material a rectangle of Light_Emission shows: the one the mesh of its
// entity is drawn with in that slot, by what replaces it in this frame if
// something does, or else as the renderer has it with what the entity gives
// the slot. EMISSION_SLOT_AUTO takes the one slot that emits; with none or
// several, slot 0, and several are a problem that asks for one. 0: none.
@(private)
emission_material :: proc(sync:^Render_Sync,a:^host.Assets,r:^gpu.Renderer,t:Sync_Tables,extras:[]gpu.Instance_Desc,e:core.Entity,slot:u32) -> gpu.Material_Handle {
    static,has_mesh:=mesh_of(t.meshes,t.generated,e)
    at:=instance_of(sync,e)
    if !has_mesh || at<0 {return 0}
    shown:gpu.Instance_Desc
    values,live:=MATERIAL_VALUES_DEFAULT,Material_Live{}
    if sync.drawn.values[at].replaced!=0 {
        for extra in extras {if extra.replace_source && extra.object_id==u64(e) {shown=extra;break}}
    } else if material,slots,_,held:=gpu.scene_instance_materials(r,u32(at));held {
        shown.material,shown.slot_materials=material,slots
        values,live=entity_values(t,e)
    }
    slots:=entity_slots(t,e)
    slot:=slot
    if slot==u32(EMISSION_SLOT_AUTO) {
        slot=0
        emitting:=0
        for at in 0..<mesh_slot_count(a,static) {
            row:=mesh_slot_row(a,static,slots,&shown,u32(at))
            given:=host.assets_material_values(a,row)
            material_values_apply(a,&given,&values,at,true,&live)
            if given.emission=={} {continue}
            if emitting==0 {slot=u32(at)}
            emitting+=1
        }
        if emitting>1 {
            slot=0
            core.report(t.problems,e,"render.light_emission","its Light_Emission shows slot 0: %d slots of its mesh emit; set slot to the one that lights",emitting)
        }
    }
    // A light is given a row: the one those values derive.
    row:=mesh_slot_row(a,static,slots,&shown,slot)
    desc:=host.assets_material_values(a,row)
    given:=desc
    material_values_apply(a,&given,&values,int(slot),true,&live)
    if given!=desc {
        if derived,derives:=host.assets_material_derive(a,given);derives {row=derived}
    }
    return gpu.Material_Handle(row)
}

// The slots of the mesh or shape a renderer draws that an entity can tell apart.
@(private)
mesh_slot_count :: proc(a:^host.Assets,static:Mesh_Renderer) -> int {
    mesh:=static.mesh!={}?host.assets_mesh(a,static.mesh):host.assets_shape(a,static.shape)
    return mesh!=nil?min(int(mesh.slot_count),asset.MESH_MAX_SLOTS):0
}

// The row of the material a mesh is drawn with in a slot of an instance.
mesh_slot_row :: proc(a:^host.Assets,static:Mesh_Renderer,slots:Material_Slots,instance:^gpu.Instance_Desc,slot:u32) -> u32 {
    mesh:=static.mesh!={}?host.assets_mesh(a,static.mesh):host.assets_shape(a,static.shape)
    if mesh==nil || mesh.slot_count==0 {return u32(instance.material)}
    index:=min(int(slot),int(mesh.slot_count)-1,len(instance.slot_materials)-1)
    if row:=instance.slot_materials[index];row>0 {return row-1}
    return host.assets_material_row(a,slot_material(static,slots,mesh,index))
}

// The instance of an entity; -1 when it is not drawn.
instance_of :: proc(sync:^Render_Sync,e:core.Entity) -> int {return core.entity_map_index(&sync.drawn,e)}

// Keeps through a round of derived rows those the batches of the plugins
// draw with: they stay as they were set, without being set again.
@(private)
batches_retain :: proc(a:^host.Assets,r:^gpu.Renderer) {
    cursor:=0
    for material,slots in gpu.batches_materials(r,&cursor) {
        instance_materials_retain(a,material,slots,{})
    }
}

// Where the instances whose world rows were written since the last sync
// are, and those between two places, which move with the time of the frame:
// gpu.scene_move leaves where it is what did not move.
@(private)
instances_moved :: proc(sync:^Render_Sync,t:Sync_Tables,c:core.Changes,frame:core.Frame_Time,
    hierarchy:core.Ref(core.Hierarchy)={},pool:^jobs.Job_System=nil,
) {
    c:=c
    c.row=0
    clear(&sync.moved);clear(&sync.moved_rows)
    select_row :: proc(sync:^Render_Sync,row,at:int) {
        drawn:=&sync.drawn.values[at]
        if sync.round!=0 && drawn.placed==sync.round {return}
        drawn.placed=sync.round
        push(sync,&sync.moved,u32(at))
        push(sync,&sync.moved_rows,u32(row))
    }
    for row in core.each_changed(t.worlds,&c) {
        e:=core.entity_at(t.worlds,row)
        at:=instance_of(sync,e)
        if at<0 || sync.round!=0 && sync.drawn.values[at].placed==sync.round {continue}
        world:=core.at(t.worlds,row)
        lerp:=world.previous!=world.transform
        drawn:=&sync.drawn.values[at]
        if lerp && !drawn.lerp {push(sync,&sync.lerping,e)}
        drawn.lerp=lerp
        select_row(sync,row,at)
    }
    first:=len(sync.under)
    for e in sync.draw_roots {
        if t.draws.ptr==nil || core.entity_map_get(&t.draws.roots,e)==nil {subtree_gather(sync,hierarchy,e)}
    }
    clear(&sync.draw_roots)
    if t.draws.ptr!=nil {
        for e in t.draws.roots.entities {
            subtree_gather(sync,hierarchy,e)
            push(sync,&sync.draw_roots,e)
        }
    }
    // Presentation roots also cover descendants whose own world row did not change.
    // Changed rows already used this frame's pose. Interpolated rows follow below.
    for e in sync.under[first:] {
        at:=instance_of(sync,e)
        if at<0 || sync.drawn.values[at].lerp {continue}
        row:=core.row_of(t.worlds,e)
        if row>=0 && !core.changed(t.worlds,c,row) {select_row(sync,row,at)}
    }
    #reverse for e,i in sync.lerping {
        at:=instance_of(sync,e)
        if at<0 || !sync.drawn.values[at].lerp {
            unordered_remove(&sync.lerping,i)
            continue
        }
        row:=core.row_of(t.worlds,e)
        if row>=0 && !core.changed(t.worlds,c,row) {select_row(sync,row,at)}
    }
    count:=len(sync.moved)
    if sync.starved || resize(&sync.moved_transforms,count)!=nil ||
        resize(&sync.moved_anchors,count)!=nil {
        sync.starved=true
        return
    }
    if count==0 {return}
    // No worker changes the selection, the tables or the lengths of the output arrays.
    batch:=Move_Batch{sync,t,frame}
    GRAIN :: 256
    if count>=2*GRAIN && pool!=nil && jobs.worker_count(pool)>1 {
        jobs.parallel_for(pool,jobs.OWNER,count,GRAIN,place_range,&batch)
    } else {place_range(&batch,0,count,jobs.OWNER)}
}

@(private)
Move_Batch :: struct {sync:^Render_Sync,tables:Sync_Tables,frame:core.Frame_Time}

@(private)
place_range :: proc(batch:^Move_Batch,first,last,worker:int) {
    sync,t:=batch.sync,&batch.tables
    for i in first..<last {
        at:=sync.moved[i]
        e:=sync.drawn.entities[at]
        origin:mm.Vec3
        if sync.drawn.values[at].shifted {
            origin=t.generated.values[core.row_of(t.generated,e)].origin
        }
        world:=core.at(t.worlds,int(sync.moved_rows[i]))
        sync.moved_anchors[i],sync.moved_transforms[i]=instance_place(world,batch.frame,
            t.offsets,t.parents,t.worlds,t.locals,t.cameras,e,t.draws,origin,t.chosen)
    }
}

// Puts one named value over the values of a material: a parameter of its
// program when the program declares one with that name, and otherwise the
// value of the standard model with it. False for a name that is neither.
material_value_apply :: proc(values:^gpu.Material_Desc,program:^gpu.Program,name:u64,value:[4]f32) -> bool {
    if program!=nil {
        for &parameter in program.parameters {
            if parameter.kind==.Texture || base.name_hash(parameter.name)!=name {continue}
            gpu.program_parameter_set(&values.custom_params,&parameter,{f64(value.x),f64(value.y),f64(value.z),f64(value.w)})
            return true
        }
    }
    value:=value
    return asset.material_standard_value(&values.info,name,&value,true)
}

// The Surface program a material of the table names; nil for the standard model.
surface_program :: proc(a:^host.Assets,id:u32) -> ^gpu.Program {
    if id==0 || a==nil || a.renderer==nil {return nil}
    for &candidate in gpu.renderer_programs(a.renderer) {
        if candidate.id==id && candidate.domain==.Surface {return &candidate}
    }
    return nil
}

// Whether an entity authors nothing of its materials: an opaque white color, no light and nothing by name.
material_values_plain :: proc "contextless" (o:^Material_Values) -> bool {
    return o.color=={1,1,1,1} && o.emission=={} && o.count==0 && o.texture_count==0 && !o.own_overlays
}

// Whether an entity gives a value or a texture to the material of a slot,
// authored or live.
material_values_slot :: proc "contextless" (o:^Material_Values,slot:int,live:^Material_Live=nil) -> bool {
    for stored in o.texture_slots[:min(int(o.texture_count),len(o.texture_slots))] {
        if int(stored)==slot {return true}
    }
    for stored in o.slots[:min(int(o.count),len(o.slots))] {
        if int(stored)==slot {return true}
    }
    if live==nil {return false}
    for stored in live.slots[:min(int(live.count),len(live.slots))] {
        if stored==MATERIAL_SLOT_ANY || int(stored)==slot {return true}
    }
    return live.screen.texture!=0 && int(live.screen.slot)==slot
}

// What an entity shows with `over` given over its values: its color times
// that of over, its light plus that of over, and each name of over in place
// of the same of its own; what does not fit is left out, as lost.
material_values_over :: proc(o:^Material_Values,over:^Material_Values) {
    o.color*=over.color
    o.emission+=over.emission
    o.values_lost|=over.values_lost
    o.textures_lost|=over.textures_lost
    for name,i in over.names[:min(int(over.count),len(over.names))] {material_value(o,name,over.values[i],int(over.slots[i]))}
    for name,i in over.texture_names[:min(int(over.texture_count),len(over.texture_names))] {material_texture(o,name,int(over.texture_slots[i]),over.textures[i])}
    if over.own_overlays {
        o.overlays=over.overlays
        o.own_overlays,o.overlay_count=true,over.overlay_count
    }
}

// Puts the values and the textures an entity gives a slot over those of its
// material, loading the textures: what it authors, then what is live.
// Without `held`, only what a row holds: the textures.
material_values_apply :: proc(a:^host.Assets,values:^gpu.Material_Desc,o:^Material_Values,slot:int,held:=true,live:^Material_Live=nil) {
    program:=surface_program(a,values.program_id)
    if o!=nil {
        for name,i in o.names[:min(int(o.count),len(o.names))] {
            if held && int(o.slots[i])==slot {material_value_apply(values,program,name,o.values[i])}
        }
    }
    if live!=nil {
        // Ancestor-inherited live values apply across all slots by parameter hash,
        // then the entity's own slot-specific live values override them.
        for name,i in live.names[:min(int(live.count),len(live.names))] {
            if held && live.slots[i]==MATERIAL_SLOT_ANY {material_value_apply(values,program,name,live.values[i])}
        }
        for name,i in live.names[:min(int(live.count),len(live.names))] {
            if held && int(live.slots[i])==slot {material_value_apply(values,program,name,live.values[i])}
        }
        // A program reads the maps of the standard model only when it builds on it.
        if screen:=live.screen;screen.texture!=0 && int(screen.slot)==slot && (program==nil || program.standard) {
            values.textures[.Base_Color]=screen.lit?0:screen.texture
            if screen.lit {values.textures[.Emission]=screen.texture}
            if held {
                values.base_color=screen.lit?0:1
                if screen.lit {values.emission=screen.emission}
            }
        }
    }
    if o==nil {return}
    maps:=MATERIAL_MAP_NAMES
    each: for name,i in o.texture_names[:min(int(o.texture_count),len(o.texture_names))] {
        if int(o.texture_slots[i])!=slot {continue}
        handle:gpu.Texture_Handle
        if loaded:=host.assets_texture_image(a,o.textures[i]);loaded!=nil && !loaded.failed {handle=loaded.handle}
        if program!=nil {
            for &parameter in program.parameters {
                if parameter.kind!=.Texture || base.name_hash(parameter.name)!=name {continue}
                gpu.program_parameter_set_texture(a.renderer,&values.custom_params,&parameter,handle)
                continue each
            }
        }
        for map_name,kind in maps {
            if base.name_hash(map_name)!=name {continue}
            asset.material_maps(&values.maps)[kind].texture=o.textures[i]
            // A program reads the normal map and the mask alone of the maps, unless it builds on the standard model.
            if program==nil || kind==.Normal || kind==.Mask || program.standard {values.textures[kind]=handle}
            continue each
        }
    }
}

// The texture an entity gives a map or a texture of the program of a slot, by its name.
material_texture_of :: proc "contextless" (o:^Material_Values,slot:int,name:u64) -> (texture:base.Asset_Id,found:bool) {
    for stored,i in o.texture_names[:min(int(o.texture_count),len(o.texture_names))] {
        if stored==name && int(o.texture_slots[i])==slot {return o.textures[i],true}
    }
    return
}

// Where an entity keeps the texture it gives a name of a slot; -1 without one.
@(private)
material_texture_find :: proc "contextless" (o:^Material_Values,slot:int,name:u64) -> int {
    for stored,i in o.texture_names[:min(int(o.texture_count),len(o.texture_names))] {
        if stored==name && int(o.texture_slots[i])==slot {return i}
    }
    return -1
}

// Gives a map of the standard model or a texture of the program of the
// material of a slot a texture, an asset (0 shows none). False when the
// entity gives MATERIAL_VALUES_TEXTURES others, which is a problem of the
// entity where it is drawn, or for a slot that does not exist.
material_texture :: proc "contextless" (o:^Material_Values,name:u64,slot:int,texture:base.Asset_Id) -> bool {
    at:=material_texture_find(o,slot,name)
    if at<0 {
        if slot<0 || slot>=asset.MESH_MAX_SLOTS {return false}
        if int(o.texture_count)>=len(o.texture_names) {o.textures_lost=true;return false}
        at=int(o.texture_count)
        o.texture_count+=1
    }
    o.texture_slots[at],o.texture_names[at],o.textures[at]=u8(slot),name,texture
    return true
}

// Takes the texture of one name of a slot away: that of the material shows again.
material_texture_drop :: proc "contextless" (o:^Material_Values,name:u64,slot:int) {
    last:=min(int(o.texture_count),len(o.texture_names))-1
    if i:=material_texture_find(o,slot,name);i>=0 {
        o.texture_slots[i],o.texture_names[i],o.textures[i]=o.texture_slots[last],o.texture_names[last],o.textures[last]
        o.texture_slots[last],o.texture_names[last],o.textures[last]=0,0,{}
        o.texture_count,o.textures_lost=u32(last),false
    }
}

// Where an entity keeps the value it gives a name of a slot; -1 without one.
// o: its Material_Values or its Material_Live, as for the next two.
material_value_find :: proc "contextless" (o:^$T,slot:int,name:u64) -> int {
    for stored,i in o.names[:min(int(o.count),len(o.names))] {
        if stored==name && int(o.slots[i])==slot {return i}
    }
    return -1
}

// Gives a value to a name of the material of a slot of the entity, leaving
// the other names as they are: a parameter of the program of that material,
// or one of asset.MATERIAL_VALUE_FIELDS, by its name or the base.name_hash of it.
// False when the entity holds MATERIAL_VALUES_CAPACITY values of other names,
// which is a problem of the entity where it is drawn, for a slot that does not
// exist or for a value that is not finite.
material_value :: proc{material_value_named,material_value_hashed,material_value_live_named,material_value_live_hashed}

material_value_named :: proc(o:^$T,name:string,value:[4]f32,slot:=0) -> bool {
    return material_value_hashed(o,base.name_hash(name),value,slot)
}

material_value_hashed :: proc "contextless" (o:^$T,name:u64,value:[4]f32,slot:=0) -> bool {
    for component in value {if component-component!=0 {return false}}
    if at:=material_value_find(o,slot,name);at>=0 {
        if o.values[at]==value {return true}
        o.values[at]=value
        return true
    }
    if slot<0 || slot>=asset.MESH_MAX_SLOTS {return false}
    if int(o.count)>=len(o.names) {o.values_lost=true;return false}
    o.slots[o.count],o.names[o.count],o.values[o.count]=u8(slot),name,value
    o.count+=1
    return true
}

// Writes a live value on an entity without dirtying Material_Live when the
// stored value is already identical (true no-op).
material_value_live_named :: proc(lives:^core.Table(Material_Live),e:core.Entity,name:string,value:[4]f32,slot:=0) -> bool {
    return material_value_live_hashed(lives,e,base.name_hash(name),value,slot)
}

material_value_live_hashed :: proc(lives:^core.Table(Material_Live),e:core.Entity,name:u64,value:[4]f32,slot:=0) -> bool {
    for component in value {if component-component!=0 {return false}}
    if lives==nil {return false}
    if cur,has:=core.get(lives,e);has {
        if at:=material_value_find(&cur,slot,name);at>=0 && cur.values[at]==value {return true}
    }
    live:=material_live(lives,e)
    return live!=nil && material_value_hashed(live,name,value,slot)
}

// Takes the value of one name of a slot away: that of the material shows again.
material_value_drop :: proc "contextless" (o:^$T,name:u64,slot:=0) {
    count:=min(int(o.count),len(o.names))
    if i:=material_value_find(o,slot,name);i>=0 {
        o.slots[i],o.names[i],o.values[i]=o.slots[count-1],o.names[count-1],o.values[count-1]
        o.slots[count-1],o.names[count-1],o.values[count-1]=0,0,{}
        o.count,o.values_lost=u32(count-1),false
    }
}

// A World that is freed while the renderer shows it takes its instances and
// its lights with it; the World shown next is given whole.
@(step="release")
render_release :: proc(sync:^Render_Sync,id:core.World_Id,renderer:^Renderer) {
    if sync.world!=id {return}
    sync.world,sync.synced={},false
    if renderer!=nil {
        stand_ins_clear(sync,renderer)
        gpu.scene_update(renderer,0,nil,true)
        lights_clear(renderer)
    }
}

render_sync_free :: proc(sync:^Render_Sync) {
    for _,users in sync.mesh_users {delete(users)}
    delete(sync.mesh_users)
    delete(sync.changed_materials)
    sync.changed_materials=nil
    for _,waiting in sync.arriving {delete(waiting)}
    delete(sync.arriving)
    sync.mesh_users=nil
    core.value_free(sync,type_info_of(Render_Sync))
}

// The same geometry and appearance for world entities and temporary visual
// instances. The instance holds the color, the fade, the light and the values
// of `values`, and those of `live` over them, for the rows its slots show:
// the slots that show one material share them. slots: the materials it
// shows slot by slot (slot_material), those of the Material_Slots of an entity.
mesh_instance :: proc(a:^host.Assets,static:Mesh_Renderer,transform:mm.Mat4,values:=MATERIAL_VALUES_DEFAULT,live:^Material_Live=nil,slots:=Material_Slots{}) -> (instance:gpu.Instance_Desc,ok:bool) {
    values:=values
    mesh:=static.mesh!={}?host.assets_mesh(a,static.mesh):host.assets_shape(a,static.shape)
    if mesh==nil || mesh.handle==host.ASSETS_MESH_NONE {return {},false}
    instance=gpu.Instance_Desc{mesh=mesh.handle,transform=transform,tint=values.color.rgb,emission=values.emission,shadowless=!static.shadows,kind=mesh.kind}
    instance.material_values.fade=1-clamp(values.color.a,0,1)
    shown:=slot_material(static,slots,mesh,0)
    if mesh.slot_count==0 {
        row:=host.assets_material_row(a,shown)
        instance.material=gpu.Material_Handle(material_values_slot(&values,0,live)?slot_row(a,&instance,row,&values,live,0):row)
    } else {
        // The material of the renderer stands for every slot; a slot is given a row where the entity shows another there.
        if static.material!={} {instance.material=gpu.Material_Handle(host.assets_material_row(a,static.material))}
        for slot in 0..<int(mesh.slot_count) {
            if material_values_slot(&values,slot,live) {
                shown_row:=host.assets_material_row(a,slot_material(static,slots,mesh,slot))
                instance.slot_materials[slot]=slot_row(a,&instance,shown_row,&values,live,slot)+1
            } else if slots.materials[slot]!={} {
                instance.slot_materials[slot]=host.assets_material_row(a,slots.materials[slot])+1
            }
        }
    }
    if values.own_overlays {
        instance.overlays=host.assets_overlays(a,shown,values.overlays[:min(int(values.overlay_count),len(values.overlays))])
    } else {
        instance.overlays=host.assets_material_overlays(a,shown)
    }
    return instance,true
}

// The row a slot of an instance shows of a material with that row, with what
// an entity gives the slot: one of its own with its textures; `instance`
// holds what its values change of that row.
@(private)
slot_row :: proc(a:^host.Assets,instance:^gpu.Instance_Desc,row:u32,values:^Material_Values,live:^Material_Live,slot:int) -> u32 {
    shown,desc:=row,host.assets_material_values(a,row)
    textured:=desc
    material_values_apply(a,&textured,values,slot,false,live)
    if textured!=desc {
        if derived,ok:=host.assets_material_derive(a,textured);ok {shown,desc=derived,textured}
    }
    given:=desc
    material_values_apply(a,&given,values,slot,true,live)
    gpu.instance_material_values_hold(a.renderer,&instance.material_values,shown,desc,given)
    return shown
}
