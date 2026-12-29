package render

import "core:math/linalg"
import "mirai:core"
import "mirai:host"
import mm "mirai:std/math"
import abi "mirai:render/abi"

// Quads and ribbons a game draws in a frame, blended over the lit image of
// each view: sparks, flares, glows, beams, sprites, trails and the strokes
// of a sword. Lit by nothing: each shows its color by the texel of its
// texture as the view is exposed, brighter by its emission. A step of the
// frame gives them (billboard_add, ribbon_add) each frame they show, from
// what the game holds: what time stops, rewinds or plays again shows as the
// game has it, with no state of its own. Two instanced draws a view, a quad
// or a segment an instance, in the order given (additive ones need none);
// none, without any. A frame takes at most BILLBOARD_CAPACITY quads and
// RIBBON_POINT_CAPACITY points of ribbons, and allocates nothing after the
// first that gives them.
BILLBOARD_CAPACITY :: 16384
RIBBON_POINT_CAPACITY :: 16384

// How a quad turns to the view.
Billboard_Facing :: enum u8 {
    Eye,   // in the plane of the screen, turned by its roll
    Axis,  // standing along its axis, turned about it towards the eye: a beam, a flame, a card of grass
    Plane, // lying in the plane its axis is the normal of, turned by its roll: a ring, a mark on the ground
}

Billboard :: struct {
    center:[3]f32,   // in the world
    size:[2]f32,     // width and height, metres
    color:[4]f32,    // linear rgb and alpha (0-1): {1,1,1,1} shows its texture as it is
    facing:Billboard_Facing,
    axis:[3]f32,     // Axis: the line it stands along (0: the up of the view); Plane: its normal (0: up)
    roll:f32,        // radians it turns about the line from its center to the eye (Eye) or its normal (Plane)
    uv:[4]f32,       // the rect of its texture it shows: low u, low v, high u, high v; zero: all of it
    texture:Texture_Handle, // 0: none, its color alone
    emission:f32,    // 0 or more: how much brighter than its color it shows, 1 twice as bright
    soft:f32,        // 0 or more metres before what is behind it and the camera over which it fades out; 0: a hard edge
    additive:bool,   // it adds its light to what is behind instead of covering it by its alpha
}

// A point of a ribbon: the ribbon goes through its points in order, its
// width faces the eye, and width, color and u go linearly from a point to
// the next.
Ribbon_Point :: struct {
    position:[3]f32, // in the world
    width:f32,       // metres across
    color:[4]f32,    // linear rgb and alpha
    u:f32,           // where the texture is along the ribbon there: its v goes across, 0 to 1
}

// What a ribbon shows at all its points, as a Billboard does.
Ribbon_Look :: struct {
    texture:Texture_Handle,
    emission:f32,
    soft:f32,
    additive:bool,
}

// A quad as the GPU reads it (Billboard of billboards.slang), 80 bytes.
@(private)
Billboard_Gpu :: struct {
    center_width:[4]f32,
    axis_height:[4]f32,
    color:[4]f32,
    uv:[4]f32,
    look:[4]f32, // emission, soft, roll, bits (billboard_bits)
}
#assert(size_of(Billboard_Gpu)==80)

// A point of a ribbon as the GPU reads it (Ribbon_Point of billboards.slang), 48 bytes.
@(private)
Ribbon_Point_Gpu :: struct {
    position_width:[4]f32,
    color:[4]f32,
    look:[4]f32, // emission, soft, u, bits
}
#assert(size_of(Ribbon_Point_Gpu)==48)

// The quads and ribbons given for the frame. Shared: each library gives its
// own. Not copied with the world: given again each frame.
@(storage,shared,life="transient")
Billboards :: struct {
    quads:[dynamic]Billboard_Gpu,
    points:[dynamic]Ribbon_Point_Gpu,
    dropped:int, // quads and points refused this frame for want of room
}

// What the views of a world draw: the quads and points of its last frame,
// and the buffers of the renderer they go to.
@(storage,life="world_host")
Billboards_Drawn :: struct {
    renderer:^Renderer,
    world:core.World_Id,
    quads:[]Billboard_Gpu,
    points:[]Ribbon_Point_Gpu,
    quad_count,point_count:int,
    uploaded:u64, // the frame (Pass.frame) they went to the GPU in
}

@(private="file")
BILLBOARD_QUADS :: Buffer_Desc{name="engine billboards",size=BILLBOARD_CAPACITY*size_of(Billboard_Gpu)}
@(private="file")
BILLBOARD_POINTS :: Buffer_Desc{name="engine ribbons",size=RIBBON_POINT_CAPACITY*size_of(Ribbon_Point_Gpu)}
@(private="file")
BILLBOARD_PIPELINE :: Stage_Pipeline_Desc{stage=.Blend,shader="billboard",blend=.Premultiplied,name="billboards"}
@(private="file")
RIBBON_PIPELINE :: Stage_Pipeline_Desc{stage=.Blend,shader="ribbon",fragment="billboard",blend=.Premultiplied,name="ribbons"}

// The most columns or rows of cells atlas_uv takes.
ATLAS_CELLS_MAX :: 65536

// The rect of the cell at column col and row row (row 0 at v 0) of an atlas
// of cells columns and rows, for Billboard.uv; all of the texture for an
// atlas of no cells, past ATLAS_CELLS_MAX or a cell outside it.
atlas_uv :: proc "contextless" (cells:[2]int,col,row:int) -> [4]f32 {
    if cells.x<=0 || cells.y<=0 || cells.x>ATLAS_CELLS_MAX || cells.y>ATLAS_CELLS_MAX {return {0,0,1,1}}
    if col<0 || row<0 || col>=cells.x || row>=cells.y {return {0,0,1,1}}
    w,h:=f32(cells.x),f32(cells.y)
    return {f32(col)/w,f32(row)/h,f32(col+1)/w,f32(row+1)/h}
}

// The rect of the cell of an atlas at index, row by row from the first
// (a frame of a flipbook): an index past the last, or below 0, wraps around
// the cells. All of the texture for an atlas atlas_uv takes none of.
atlas_cell_uv :: proc "contextless" (cells:[2]int,index:int) -> [4]f32 {
    if cells.x<=0 || cells.y<=0 || cells.x>ATLAS_CELLS_MAX || cells.y>ATLAS_CELLS_MAX {return {0,0,1,1}}
    count:=cells.x*cells.y
    at:=index%%count
    return atlas_uv(cells,at%cells.x,at/cells.x)
}

// Gives a quad to the frame. False, drawing nothing, for a number that is not
// finite, a negative size, emission or soft, and past BILLBOARD_CAPACITY.
billboard_add :: proc(b:^Billboards,q:Billboard) -> bool {
    if b==nil {return false}
    numbers:=[?]f32{q.center.x,q.center.y,q.center.z,q.axis.x,q.axis.y,q.axis.z,q.color.r,q.color.g,q.color.b,q.color.a,q.roll,q.uv.x,q.uv.y,q.uv.z,q.uv.w}
    for v in numbers {if !finite(v) {return false}}
    if !billboard_length(q.size.x) || !billboard_length(q.size.y) || !billboard_length(q.emission) || !billboard_length(q.soft) {return false}
    if !billboard_room(&b.quads,1,BILLBOARD_CAPACITY) {
        b.dropped+=1
        return false
    }
    uv:=q.uv if q.uv!={} else {0,0,1,1}
    append(&b.quads,Billboard_Gpu{
        center_width={q.center.x,q.center.y,q.center.z,q.size.x},
        axis_height={q.axis.x,q.axis.y,q.axis.z,q.size.y},
        color=q.color,uv=uv,
        look={q.emission,q.soft,q.roll,transmute(f32)billboard_bits(q.texture,q.facing,q.additive)},
    })
    return true
}

// Gives a ribbon through two or more points to the frame, whole or not at
// all. False, drawing nothing, for fewer points, a number that is not finite,
// a negative width, emission or soft, and past RIBBON_POINT_CAPACITY.
ribbon_add :: proc(b:^Billboards,points:[]Ribbon_Point,look:Ribbon_Look={}) -> bool {
    if b==nil || len(points)<2 || !billboard_length(look.emission) || !billboard_length(look.soft) {return false}
    for p in points {
        numbers:=[?]f32{p.position.x,p.position.y,p.position.z,p.color.r,p.color.g,p.color.b,p.color.a,p.u}
        for v in numbers {if !finite(v) {return false}}
        if !billboard_length(p.width) {return false}
    }
    if !billboard_room(&b.points,len(points),RIBBON_POINT_CAPACITY) {
        b.dropped+=len(points)
        return false
    }
    bits:=billboard_bits(look.texture,.Eye,look.additive)
    for p,i in points {
        end:u32=abi.BILLBOARD_RIBBON_END if i==len(points)-1 else 0
        append(&b.points,Ribbon_Point_Gpu{
            position_width={p.position.x,p.position.y,p.position.z,p.width},
            color=p.color,
            look={look.emission,look.soft,p.u,transmute(f32)(bits|end)},
        })
    }
    return true
}

// The last word of a quad or point: its texture in the table, its facing and
// whether it adds its light (abi.BILLBOARD_*).
@(private)
billboard_bits :: proc "contextless" (texture:Texture_Handle,facing:Billboard_Facing,additive:bool) -> u32 {
    index:=texture_index(texture)
    slot:u32=index+1 if texture!=0 && index+1<1<<abi.BILLBOARD_TEXTURE_BITS else 0
    adds:u32=abi.BILLBOARD_ADDITIVE if additive else 0
    return slot | u32(facing)<<abi.BILLBOARD_FACING_SHIFT | adds
}

@(private="file")
billboard_length :: proc "contextless" (v:f32) -> bool {return finite(v) && v>=0}

@(private)
finite :: proc "contextless" (v:f32) -> bool {return v-v==0}

// Whether a list has room for n more within its capacity, which it takes the
// first time: no frame after allocates.
@(private="file")
billboard_room :: proc(list:^[dynamic]$T,n,capacity:int) -> bool {
    if cap(list)<capacity && reserve(list,capacity)!=nil {return false}
    return len(list)+n<=capacity
}

// What the frame gave becomes what its views draw, and the lists are empty
// for the next. False without memory for them.
@(private)
billboards_take :: proc(given:^Billboards,drawn:^Billboards_Drawn) -> bool {
    defer {
        clear(&given.quads)
        clear(&given.points)
        given.dropped=0
    }
    if drawn.quads==nil && len(given.quads)>0 {
        quads,error:=make([]Billboard_Gpu,BILLBOARD_CAPACITY)
        if error!=nil {return false}
        drawn.quads=quads
    }
    if drawn.points==nil && len(given.points)>0 {
        points,error:=make([]Ribbon_Point_Gpu,RIBBON_POINT_CAPACITY)
        if error!=nil {return false}
        drawn.points=points
    }
    drawn.quad_count=copy(drawn.quads,given.quads[:])
    drawn.point_count=copy(drawn.points,given.points[:])
    return true
}

billboards_drawn_free :: proc(drawn:^Billboards_Drawn) {
    if drawn.renderer!=nil {
        buffer_release(drawn.renderer,drawn.world,BILLBOARD_QUADS.name)
        buffer_release(drawn.renderer,drawn.world,BILLBOARD_POINTS.name)
    }
    delete(drawn.quads)
    delete(drawn.points)
    drawn^={}
}

// Takes what the frame gave and asks its views to draw it in their Blend stage.
@(step="render",loops="game editor",stage="end")
billboards_submit :: proc(given:^Billboards,drawn:^Billboards_Drawn,id:core.World_Id,app:^host.App,problems:^core.Problems) {
    if given==nil || drawn==nil {return}
    if given.dropped>0 {
        core.report(problems,core.NONE,"render.billboards_capacity","%d quads or points of ribbons did not fit in the %d quads and %d points a frame draws: give fewer",
            given.dropped,BILLBOARD_CAPACITY,RIBBON_POINT_CAPACITY)
    }
    if !billboards_take(given,drawn) {
        core.report(problems,core.NONE,"render.billboards_memory","out of memory for the quads and ribbons of the frame")
        drawn.quad_count,drawn.point_count=0,0
    }
    if app==nil || app.renderer==nil || drawn.quad_count+drawn.point_count==0 {return}
    drawn.renderer,drawn.world=app.renderer,id
    box:=mm.Aabb{max(f32),-max(f32)}
    for q in drawn.quads[:drawn.quad_count] {
        reach:=linalg.length([2]f32{q.center_width.w,q.axis_height.w})
        box={linalg.min(box.min,q.center_width.xyz-reach),linalg.max(box.max,q.center_width.xyz+reach)}
    }
    for p in drawn.points[:drawn.point_count] {
        box={linalg.min(box.min,p.position_width.xyz-p.position_width.w),linalg.max(box.max,p.position_width.xyz+p.position_width.w)}
    }
    frame_node(app.renderer,{stage=.Blend,name="billboards",uses={{resource=.Opaque_Depth},{resource=.Water_Depth},{resource=.Media}},record=billboards_record,user=drawn,box=box})
}

// The quads, then the ribbons, of the world of the pass, on its side of glass.
@(private="file")
billboards_record :: proc(pass:^Pass,user:rawptr) {
    drawn:=cast(^Billboards_Drawn)user
    if pass.world!=world_key(drawn.world) {return}
    quads,points:=drawn.quad_count>0,drawn.point_count>1
    // Once a frame, before the first view draws them.
    if drawn.uploaded!=pass.frame {
        if quads && !billboards_upload(pass,BILLBOARD_QUADS,raw_data(drawn.quads),drawn.quad_count*size_of(Billboard_Gpu)) {return}
        if points && !billboards_upload(pass,BILLBOARD_POINTS,raw_data(drawn.points),drawn.point_count*size_of(Ribbon_Point_Gpu)) {return}
        drawn.uploaded=pass.frame
    }
    quad_pipeline:=pass_stage_pipeline(pass,BILLBOARD_PIPELINE) if quads else 0
    ribbon_pipeline:=pass_stage_pipeline(pass,RIBBON_PIPELINE) if points else 0
    if quad_pipeline==0 && ribbon_pipeline==0 {return}
    Params :: struct {pass,count,pad0,pad1:u32,media:Media_Grid}
    pass_resource(pass,1,.Opaque_Depth)
    pass_resource(pass,2,.Water_Depth)
    media:=pass_media(pass,3)
    pass_blend_begin(pass,"billboards")
    if quad_pipeline!=0 {
        params:=Params{pass=u32(pass.glass),count=u32(drawn.quad_count),media=media}
        pass_buffer(pass,0,BILLBOARD_QUADS)
        pass_pipeline(pass,quad_pipeline)
        if pass_params(pass,&params,size_of(params)) {pass_draw(pass,6,u32(drawn.quad_count))}
    }
    if ribbon_pipeline!=0 {
        params:=Params{pass=u32(pass.glass),count=u32(drawn.point_count),media=media}
        pass_buffer(pass,0,BILLBOARD_POINTS)
        pass_pipeline(pass,ribbon_pipeline)
        if pass_params(pass,&params,size_of(params)) {pass_draw(pass,6,u32(drawn.point_count-1))}
    }
    pass_end(pass)
}

@(private="file")
billboards_upload :: proc(pass:^Pass,desc:Buffer_Desc,data:rawptr,size:int) -> bool {
    bound,_:=pass_buffer(pass,0,desc)
    return bound && pass_buffer_write(pass,desc,0,data,size)
}
