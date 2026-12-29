package ui

import "mirai:std/base"

// One UI library for the editor and for games. A Context is one surface:
// widgets are procedures over explicit state, the layout of the frame places
// their elements and every frame ends in a draw list the renderer consumes as
// bytes.
//
// Units: layout happens in layout units; Input.scale converts them to window
// points and Font.density converts points to device pixels. The editor uses
// scale 1, so its layout units are points.

Rect :: struct {x,y,w,h:f32}
Color :: [4]u8 // display (sRGB) values, straight alpha

// Identity of an element inside one context: stable across frames, never zero.
Id :: distinct u32

// Layout of the renderer's UI vertex. position is in the units of its surface.
// The shape the pointer asks for over what it is on, for the host to show;
// the same members as platform.Cursor, which host maps it to.
Cursor :: enum u8 {
    Default,Text,Pointer,Crosshair,Move,
    Resize_Horizontal,Resize_Vertical,Resize_Diagonal_Down,Resize_Diagonal_Up, // down: from the top left to the bottom right
    Not_Allowed,Wait,Progress,
    Hidden,
}

// An image a game gives a shape of the cursor in place of the system's.
Cursor_Image :: struct {
    texture:base.Asset_Id, // a .tex of sRGB color with a level size points wide; the larger levels are for denser displays
    hotspot:[2]f32,        // points from its top left that the pointer is at
    size:f32,              // points; 0: CURSOR_SIZE
}
CURSOR_SIZE :: 32

Vertex :: struct {
    position:[3]f32,
    color:[4]f32,
    quad:u32, // quad_pack: how the fragment gets its color
    uv:[2]f32,
}
#assert(size_of(Vertex)==40)
#assert(offset_of(Vertex,color)==12 && offset_of(Vertex,quad)==28 && offset_of(Vertex,uv)==32)

// What a quad samples. Kinds from User on belong to the host: the editor
// uses them for material preview spheres and asset thumbnails.
Quad_Kind :: enum u8 {
    Solid, // color alone
    Glyph, // coverage of the font atlas (data: Context_Desc.font_texture) times color
    Image, // RGBA texture (data: texture index), straight alpha, times color
    Shape, // analytic primitive (data: index in Frame.shapes), local coordinates in uv
    Program, // a ui program over a rounded rectangle (data: index in Frame.shapes; see draw_program)
    User=16,
}
QUAD_DATA_BITS :: 24
QUAD_DATA_MASK :: u32(1)<<QUAD_DATA_BITS-1
quad_pack :: #force_inline proc "contextless" (kind:Quad_Kind,data:u32=0) -> u32 {return u32(kind)<<QUAD_DATA_BITS|data&QUAD_DATA_MASK}
quad_kind :: #force_inline proc "contextless" (quad:u32) -> Quad_Kind {return Quad_Kind(quad>>QUAD_DATA_BITS)}
quad_data :: #force_inline proc "contextless" (quad:u32) -> u32 {return quad&QUAD_DATA_MASK}
quad_user :: #force_inline proc "contextless" (index:u8) -> Quad_Kind {return Quad_Kind(u8(Quad_Kind.User)+index)}

// A textured rectangle to show inside a widget: an image, a thumbnail, a
// material preview. kind Solid means none.
Quad :: struct {kind:Quad_Kind,data:u32,uv:Rect}
quad_whole :: proc "contextless" (kind:Quad_Kind,data:u32) -> Quad {return {kind,data,{0,0,1,1}}}

// Per-primitive data; the shader evaluates coverage in local coordinates.
// The vertex color applies the scope tint without duplicating this data.
// params: stroke width, kind (SHAPE_*), shadow sigma or the turn an arc covers
// or the angle of a gradient, gradient (SHAPE_GRADIENT_*); radii of an ellipse:
// the turn its arc starts at and whether its ends are round. A gradient of
// stops keeps their places in fill and their colors in fill2, each four bytes
// of display color in the bits of a float (shape_pack_color). A mask keeps the
// part of its image in stroke, the texture in the bits of params.x (plus
// SHAPE_MASK_LUMINANCE) and, filled by one color, its blur in params.z.
Shape :: struct {
    bounds,radii,fill,fill2,stroke,params:[4]f32,
}
#assert(size_of(Shape)==96)
SHAPE_BOX :: 0     // a rounded rectangle with a border
SHAPE_ELLIPSE :: 1 // and the arcs of one
SHAPE_SHADOW :: 2  // a gaussian shadow of a rounded rectangle
SHAPE_MASK :: 3    // an image of the texture table whose alpha or luminance cuts the fill of a rounded rectangle
SHAPE_MASK_LUMINANCE :: u32(1)<<30
SHAPE_BACKDROP :: 4 // what is behind a rounded rectangle, blurred, as opaque as the alpha of fill
SHAPE_GRADIENT_NONE :: 0   // fill alone
SHAPE_GRADIENT_TWO :: 1    // from fill to fill2 along a line
SHAPE_GRADIENT_LINEAR :: 2 // through the stops along a line
SHAPE_GRADIENT_RADIAL :: 3 // through the stops from the middle out
GRADIENT_STOPS :: 4

// How a fill goes through its colors. Linear: along a line turned angle from
// down, as long as the box is across it, so its corners take the first and the
// last color (CSS). Radial: out from the middle to an ellipse through the
// corners (CSS farthest-corner).
Fill_Gradient :: enum u8 {Linear,Radial}
// What a fill goes through after fill and fill2, whose colors are elsewhere: a
// gradient is on while fill2 is set or it has stops.
Gradient :: struct {
    kind:Fill_Gradient,
    angle:f32,         // of Linear: radians from down toward right (pi/2: right)
    fill3,fill4:Color, // the third and the fourth color, when their stops are above 0
    stops:[GRADIENT_STOPS]f32, // where fill, fill2, fill3 and fill4 are along it, 0 to 1; all 0: fill at 0 and fill2 at 1
}
Shape_Style :: struct {
    fill,fill2,stroke:Color,
    radii:[4]f32, // clockwise from top left, negative cuts at 45 degrees
    stroke_width:f32,
    gradient:Gradient,
}
// How an image takes the fill of its node. Color: the image tinted by it.
// Alpha: the alpha of the image cuts the fill, its gradient included.
// Luminance: its luminance times its alpha does.
Image_Mode :: enum u8 {Color,Alpha,Luminance}

// A layer isolates its content before compositing it over its parent.
Layer_Style :: struct {enabled:bool,opacity,radius:f32}
Layer :: struct {bounds:Rect,radius,opacity:f32,pad:[2]f32}
#assert(size_of(Layer)==32)
Command_Kind :: enum u8 {
    Triangles,
    Begin_Layer,End_Layer,
    Backdrop, // triangles of a SHAPE_BACKDROP, which show what was drawn before them blurred
}

Draw_Command :: struct {
    first,count:u32, // vertices of a triangle list
    scissor:Rect,    // in the units of its surface; the whole surface when nothing clips
    surface:u32,     // 0: the screen; n: Frame.placements[n-1]
    kind:Command_Kind,
    layer:u16,       // Begin/End_Layer: index in Frame.layers
    blur:f32,        // Backdrop: the sigma of its blur, in the units of its surface
}

Stats :: struct {
    frame:u64,
    // Used by the last frame.
    elements,widgets,paints,vertices,commands,text_bytes,scopes,panels:u32,
    text_measured,text_reused:u32, // runs of text measured anew, and found measured by an earlier one
    // Requests refused since the context was created because a capacity was exhausted.
    dropped_elements,dropped_widgets,dropped_paints,dropped_vertices,dropped_commands:u32,
    dropped_text,dropped_text_words,dropped_scopes,dropped_panels,dropped_clips:u32,
    shapes,layers:u32,
    dropped_shapes,dropped_layers:u32,
    layout_errors:u32, // ids declared twice in a frame, and frames begun or ended with something left open
    dropped_tree:u32,  // what the nodes of a tree could not hold: spans of a rich text, buttons and letters of an Action_Bar
    dropped_tracks:u32, // rows of grid tracks the frame had no room for
    dropped_nesting:u32, // id scopes, floats and layers nested deeper than their stacks hold, which were not applied
    dropped_transitions:u32, // elements that asked to transition when Context_Desc.max_transitions of them already had this frame or the last
}

rect_intersect :: proc "contextless" (a,b:Rect) -> Rect {
    x,y:=max(a.x,b.x),max(a.y,b.y)
    return {x,y,max(min(a.x+a.w,b.x+b.w)-x,0),max(min(a.y+a.h,b.y+b.h)-y,0)}
}
rect_contains :: proc "contextless" (r:Rect,p:[2]f32) -> bool {
    return p.x>=r.x && p.x<r.x+r.w && p.y>=r.y && p.y<r.y+r.h
}
rect_center :: proc "contextless" (r:Rect) -> [2]f32 {return {r.x+r.w*0.5,r.y+r.h*0.5}}
rect_inset :: proc "contextless" (r:Rect,amount:f32) -> Rect {
    return {r.x+amount,r.y+amount,max(r.w-2*amount,0),max(r.h-2*amount,0)}
}

color_alpha :: proc "contextless" (c:Color,alpha:u8) -> Color {return {c[0],c[1],c[2],alpha}}
color_shade :: proc "contextless" (c:Color,f:f32) -> Color {return {u8(f32(c[0])*f),u8(f32(c[1])*f),u8(f32(c[2])*f),c[3]}}
