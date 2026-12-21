package mirai_render

import "core:math"
import "mirai:rhi"

// The media of a view: a volume along its frustum that holds, in each cell,
// the light its media turn towards the eye from the eye to the far side of
// the cell (rgb) and the share of what is behind they let through (a). The
// plugin that has media (fog) makes it in the Lit stage as Render_Resource.Media
// (pass_texture_shape); what is blended later (forward blends, particles)
// reads it and goes behind the same haze as the opaque scene.
// shaders/include/media_grid.slang reads it.

// The size of the cells of the media of a view (Settings.media): the cost
// of the passes that light them follows their count.
Media_Quality :: struct {
    pixels:u32,     // a column every this many pixels of what the view draws the scene at (its render resolution); its rows follow its proportion
    slices:u32,     // to MEDIA_DISTANCE, thinner near the eye
    far_slices:u32, // past it, each further than the one before by the same ratio; the last goes on without end
    megabytes:u32,  // the most GPU memory the media of a view take (media_grid_bytes), MEDIA_MEGABYTES_MIN to MEDIA_MEGABYTES_MAX: past it, its cells are larger
}
MEDIA_QUALITY_DEFAULT :: Media_Quality{pixels=12,slices=64,far_slices=32,megabytes=64}
// Bounds of a grid. A view wider or taller than MEDIA_SIDE_MAX cells of its
// size has larger cells, whatever its budget.
MEDIA_MEGABYTES_MIN :: 4
MEDIA_MEGABYTES_MAX :: 256
MEDIA_PIXELS_MIN :: 4
MEDIA_PIXELS_MAX :: 64
MEDIA_SIDE_MAX :: 512
MEDIA_SLICES_MIN :: 16
MEDIA_SLICES_MAX :: 128
MEDIA_FAR_SLICES_MIN :: 2 // the first past MEDIA_DISTANCE and the one without end
MEDIA_FAR_SLICES_MAX :: 64
MEDIA_DISTANCE :: f32(128) // metres along the view the slices reach
MEDIA_FAR_REACH :: f32(32768) // metres along the view where the last of the far slices begins
MEDIA_SLICE_SCALE :: f32(2)   // metres: about where slices stop growing in step with the distance and start growing with it
// Bytes of GPU memory a cell of the media takes: its light and that of the
// frame before, and what the view sees through it, in RGBA16F; the cells
// to MEDIA_DISTANCE keep their medium too (media_grid_bytes).
MEDIA_CELL_BYTES :: 3*8
MEDIA_NEAR_CELL_BYTES :: 8

// media_grid.slang Media_Grid: the cells of the media of a view.
Media_Grid :: struct {
    cells:[4]u32,  // columns, rows, slices to MEDIA_DISTANCE, slices past it
    distance:f32,
    scale:f32,
    reach:f32,
    valid:u32,     // 1: the view has media
}

// A field of a world that a view can light and integrate with its media.
// The first two channels of layer zero give density and emission. Two copies
// of the cells, x fastest, each with layers of float4, start at offset in
// the buffer. The low bit at parity selects one. phase wraps the first cell.
Media_Field :: struct {
    id:u32,             // of the field in its buffer
    cells,phase:[3]u32,
    layers,offset,parity:u32,
    corner:Vec3,        // the lowest corner, relative to the origin of the view
    cell_size:f32,      // metres
    density,anisotropy:f32,
    albedo,emission:Vec3,
}

@(private)
Media_Fields :: struct {
    buffer:Extension_Buffer_Desc,
    rows:[16]Media_Field,
    count:int,
    applied:[Glass_Side]int,
}

// A producer that has no consumer this frame can light all its fields
// together in Simulate. When there is one, the choice is per view.
pass_media_requested :: proc(s:^Stage_Pass) -> bool {
    if s==nil || s.pass==nil || s.pass.r==nil {return false}
    return .Media in s.pass.r.lit_writes
}

// Offer a field in Gbuffer, after simulation. The view reads at most one
// buffer. Every field it does not take stays with its owner in Blend.
pass_media_field :: proc(s:^Stage_Pass,buffer:Extension_Buffer_Desc,field:Media_Field) -> bool {
    if s==nil || s.pass==nil || s.stage!=.Gbuffer {return false}
    fields:=&s.pass.media_fields
    if fields.count==len(fields.rows) || fields.count>0 && fields.buffer!=buffer {return false}
    if buffer.name=="" || buffer.size>u64(max(u32)) || buffer.size%4!=0 || field.layers==0 ||
       field.offset%4!=0 || field.parity%4!=0 || u64(field.parity)+4>buffer.size || u64(field.offset)>=buffer.size ||
       !(field.cell_size>0) || math.is_inf(field.cell_size) || !(field.density>=0) || math.is_inf(field.density) ||
       !(abs(field.anisotropy)<1) {return false}
    available:=(buffer.size-u64(field.offset))/(2*16)/u64(field.layers)
    for n,axis in field.cells {
        if n<2 || field.phase[axis]>=n || u64(n)>available ||
           !(abs(field.corner[axis])+field.cell_size*f32(n)<=max(f32)) || !(field.albedo[axis]>=0 && field.albedo[axis]<=1) ||
           !(field.emission[axis]>=0) || math.is_inf(field.emission[axis]) {return false}
        available/=u64(n)
    }
    for row in fields.rows[:fields.count] {if row.id==field.id {return false}}
    fields.buffer=buffer
    fields.rows[fields.count]=field
    fields.count+=1
    return true
}

// Lit sees the offered fields; in front of glass, only those it integrated
// behind it. Blend sees only the prefix actually applied on its side.
pass_media_fields :: proc(s:^Stage_Pass) -> (Extension_Buffer_Desc,[]Media_Field) {
    if s==nil || s.pass==nil || s.glass>max(Glass_Side) || s.stage!=.Lit && s.stage!=.Blend {return {},nil}
    fields:=&s.pass.media_fields
    count:=fields.count
    if s.stage==.Blend {count=fields.applied[s.glass]} else if s.glass==.Front {count=fields.applied[.Behind]}
    return fields.buffer,fields.rows[:count]
}

// Only after the media have been applied to the image on this side.
pass_media_fields_applied :: proc(s:^Stage_Pass,count:int) -> bool {
    _,offered:=pass_media_fields(s)
    if s==nil || s.stage!=.Lit || count<1 || count>len(offered) {return false}
    if _,used:=pass_use(s,.Media,false,write=true);!used {return false}
    s.pass.media_fields.applied[s.glass]=count
    return true
}

// The grid of a view of width x height pixels: a column every quality.pixels
// of them, as many rows as keep its cells about square on the screen, at most
// MEDIA_SIDE_MAX of either, and the slices of quality, each within its
// bounds; larger cells where those would take more than quality.megabytes.
// Not valid: valid is for whoever finds the media.
media_grid :: proc "contextless" (width,height:u32,quality:Media_Quality) -> Media_Grid {
    if width==0 || height==0 {return {}}
    slices:=clamp(quality.slices,MEDIA_SLICES_MIN,MEDIA_SLICES_MAX)
    far:=clamp(quality.far_slices,MEDIA_FAR_SLICES_MIN,MEDIA_FAR_SLICES_MAX)
    budget:=u64(clamp(quality.megabytes,MEDIA_MEGABYTES_MIN,MEDIA_MEGABYTES_MAX))<<20
    side:=max(clamp(quality.pixels,MEDIA_PIXELS_MIN,MEDIA_PIXELS_MAX),(max(width,height)+MEDIA_SIDE_MAX-1)/MEDIA_SIDE_MAX)
    grid:=media_grid_at(width,height,side,slices,far)
    if bytes:=media_grid_bytes(grid);bytes>budget {
        // The bytes follow the square of the cells across: the side that fits, about, then the first that does.
        side=max(side+1,u32(f32(side)*math.sqrt(f32(bytes)/f32(budget))))
        for grid=media_grid_at(width,height,side,slices,far);media_grid_bytes(grid)>budget;grid=media_grid_at(width,height,side,slices,far) {side+=1}
    }
    return grid
}

// media_seen interpolates transmittance between far faces. A pixel can still
// see the previous face until it reaches the first fully opaque one.
@(private)
media_opaque_depth :: proc "contextless" (depth:f32,quality:Media_Quality) -> f32 {
    if !(depth>0 && depth<=MEDIA_FAR_REACH) {return 0}
    if depth<=MEDIA_DISTANCE {
        slices:=f32(clamp(quality.slices,MEDIA_SLICES_MIN,MEDIA_SLICES_MAX))
        step:=math.log2(1+MEDIA_DISTANCE/MEDIA_SLICE_SCALE)/slices
        face:=math.ceil(math.log2(1+depth/MEDIA_SLICE_SCALE)/step)
        return min(MEDIA_DISTANCE,MEDIA_SLICE_SCALE*(math.pow(f32(2),step*max(face,1))-1))
    }
    slices:=f32(clamp(quality.far_slices,MEDIA_FAR_SLICES_MIN,MEDIA_FAR_SLICES_MAX)-1)
    step:=math.log2(MEDIA_FAR_REACH/MEDIA_DISTANCE)/slices
    face:=math.ceil(math.log2(depth/MEDIA_DISTANCE)/step)
    return min(MEDIA_FAR_REACH,MEDIA_DISTANCE*math.pow(f32(2),step*face))
}

@(private)
media_grid_at :: proc "contextless" (width,height,side,slices,far:u32) -> Media_Grid {
    columns:=min((width+side-1)/side,MEDIA_SIDE_MAX)
    rows:=clamp(u32(math.round(f32(columns)*f32(height)/f32(width))),1,MEDIA_SIDE_MAX)
    return {cells={columns,rows,slices,far},distance=MEDIA_DISTANCE,scale=MEDIA_SLICE_SCALE,reach=MEDIA_FAR_REACH}
}

// The bytes of GPU memory the media of a grid take.
media_grid_bytes :: proc "contextless" (grid:Media_Grid) -> u64 {
    plane:=u64(grid.cells.x)*u64(grid.cells.y)
    return plane*(u64(grid.cells.z)+u64(grid.cells.w))*MEDIA_CELL_BYTES+plane*u64(grid.cells.z)*MEDIA_NEAR_CELL_BYTES
}

// The grid of the view of a pass, by the settings of its renderer.
stage_media_grid :: proc(s:^Stage_Pass) -> Media_Grid {
    if s.pass==nil {return {}}
    if s.pass.view==nil {return {}}
    return media_grid(s.pass.t.full_width,s.pass.t.full_height,s.pass.r.settings.media)
}

// The media of the view of a pass this frame and its grid; in a view without
// media, no texture and a grid that is not valid.
view_media :: proc(p:^Pass) -> (rhi.Texture,Media_Grid) {
    if p.view==nil {return 0,{}}
    texture,_:=extension_texture_held(p,.Media)
    grid:=media_grid(p.t.full_width,p.t.full_height,p.r.settings.media)
    if texture==0 || grid.cells.x==0 {return 0,{}}
    grid.valid=1
    return texture,grid
}

// Binds the media of the view of a pass at SLOT_PASS0 + slot, before a pass
// of the Blend stage begins, and gives its grid; in a view without media, an
// empty volume there and a grid that is not valid. The node declares it reads
// Media, as for pass_resource.
pass_media :: proc(s:^Stage_Pass,slot:u32) -> Media_Grid {
    if slot>SLOT_PASS9-SLOT_PASS0 {return {}}
    if _,used:=pass_use(s,.Media,false);!used {return {}}
    texture,grid:=view_media(s.pass)
    rhi.cmd_bind_texture(s.pass.cmd,SLOT_PASS0+slot,texture if texture!=0 else s.pass.r.dummy_volume)
    return grid
}
