package terrain

import "base:runtime"
import "core:math"
import "core:math/linalg"
import phys "plugins:physics/runtime"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/geom"

Chunk_Mesh :: struct {
    geometry:geom.Mesh_Buffer,
    welded:geom.Mesh_Buffer,
    halo:geom.Mesh_Buffer,
    disabled_edges:[dynamic]u8,
    // Of a chunk of a Volume, as its disabled_edges are found (chunk_volume_edges).
    sides:[dynamic]Side_Set, // by vertex: the faces it lies on that something goes on from
    face_edges:[dynamic]Face_Edge,
    face_heads:[dynamic]i32, // a table of them by their points
    disabled_borders:[dynamic]u8,
    uv1s:[dynamic][2]f32,
    heights:[dynamic]f32,
    columns,rows:int,
    origin:[3]f32, // the place of the chunk in its terrain, which its vertices and what collides are relative to (chunk_place)
    cell:[3]f32,
    remap:[dynamic]i32,
    holes:[dynamic]u8, // of the cells of a Heightfield collider
    materials:[dynamic]base.Asset_Id, // what the cells of a Heightfield collider show
    surfaces:[dynamic]u8, // of each of those cells, its index in materials; none with one material
    samples:[dynamic]f32, // of a Volume: the window of samples a build reads
    locked:[dynamic]bool, // by vertex: on a side of its region, which another piece may share, where its levels keep it
    render:host.Mesh_Render_Geometry, // what the renderer takes of geometry, made by the job that built it
    render_ready:bool,                // render is that of geometry as it is
    grid:bool,                        // of the samples of a Heightfield: its collider is a heightfield
    // A piece of a Heightfield: the border of a chunk, and the lines it joins.
    border:Piece_Border,
    lines:Piece_Lines,
    side,inner,other:[dynamic][2]int,
    positions_a,positions_b:[dynamic]int,
    maps:Surface_Maps, // of a piece of a Heightfield, or the palette of one of a Volume
}

chunk_mesh_init :: proc(mesh:^Chunk_Mesh,allocator:=context.allocator) {
    geom.mesh_buffer_init(&mesh.geometry,allocator)
    geom.mesh_buffer_init(&mesh.welded,allocator)
    geom.mesh_buffer_init(&mesh.halo,allocator)
    mesh.disabled_edges=make([dynamic]u8,allocator)
    mesh.sides=make([dynamic]Side_Set,allocator)
    mesh.face_edges=make([dynamic]Face_Edge,allocator)
    mesh.face_heads=make([dynamic]i32,allocator)
    mesh.disabled_borders=make([dynamic]u8,allocator)
    mesh.uv1s=make([dynamic][2]f32,allocator)
    mesh.heights=make([dynamic]f32,allocator)
    mesh.remap=make([dynamic]i32,allocator)
    mesh.holes=make([dynamic]u8,allocator)
    mesh.materials=make([dynamic]base.Asset_Id,allocator)
    mesh.surfaces=make([dynamic]u8,allocator)
    mesh.samples=make([dynamic]f32,allocator)
    mesh.locked=make([dynamic]bool,allocator)
    host.assets_render_geometry_init(&mesh.render,allocator,CHUNK_RENDER_ROOM)
    for i in 0..<4 {mesh.border.sides[i]=make([dynamic]u8,allocator);mesh.border.corners[i]=make([dynamic]u8,allocator)}
    mesh.lines.xs,mesh.lines.zs=make([dynamic]int,allocator),make([dynamic]int,allocator)
    mesh.lines.column,mesh.lines.row=make([dynamic]i32,allocator),make([dynamic]i32,allocator)
    mesh.side,mesh.inner,mesh.other=make([dynamic][2]int,allocator),make([dynamic][2]int,allocator),make([dynamic][2]int,allocator)
    mesh.positions_a,mesh.positions_b=make([dynamic]int,allocator),make([dynamic]int,allocator)
    surface_maps_init(&mesh.maps,allocator)
}

chunk_mesh_destroy :: proc(mesh:^Chunk_Mesh) {
    geom.mesh_buffer_destroy(&mesh.geometry)
    geom.mesh_buffer_destroy(&mesh.welded)
    geom.mesh_buffer_destroy(&mesh.halo)
    delete(mesh.sides);delete(mesh.face_edges);delete(mesh.face_heads);delete(mesh.disabled_edges);delete(mesh.disabled_borders)
    delete(mesh.uv1s);delete(mesh.heights)
    delete(mesh.remap)
    delete(mesh.holes);delete(mesh.samples)
    delete(mesh.materials);delete(mesh.surfaces)
    delete(mesh.locked)
    host.assets_render_geometry_destroy(&mesh.render)
    piece_border_destroy(&mesh.border)
    delete(mesh.lines.xs);delete(mesh.lines.zs);delete(mesh.lines.column);delete(mesh.lines.row)
    delete(mesh.side);delete(mesh.inner);delete(mesh.other);delete(mesh.positions_a);delete(mesh.positions_b)
    surface_maps_destroy(&mesh.maps)
    mesh^={}
}

// Lets go of the geometry made for the renderer; its buffers stay.
chunk_mesh_let_go :: proc(mesh:^Chunk_Mesh) {
    mesh.render_ready=false
    host.assets_render_geometry_clear(&mesh.render)
}
// The bytes the render geometry of a chunk mesh keeps for its next build, at most.
CHUNK_RENDER_ROOM :: 4<<20

// What the buffers of a chunk mesh hold, with the room its render geometry keeps once let go.
@(private)
chunk_mesh_bytes :: proc(mesh:^Chunk_Mesh) -> (bytes:int) {
    room :: #force_inline proc "contextless" (list:[dynamic]$T) -> int {return cap(list)*size_of(T)}
    for b in ([]^geom.Mesh_Buffer{&mesh.geometry,&mesh.welded,&mesh.halo}) {bytes+=geom.mesh_buffer_bytes(b)}
    bytes+=room(mesh.sides)+room(mesh.face_edges)+room(mesh.face_heads)
    bytes+=room(mesh.disabled_edges)+room(mesh.disabled_borders)+room(mesh.uv1s)+room(mesh.heights)+room(mesh.remap)
    bytes+=room(mesh.holes)+room(mesh.materials)+room(mesh.surfaces)+room(mesh.samples)+room(mesh.locked)
    for i in 0..<4 {bytes+=room(mesh.border.sides[i])+room(mesh.border.corners[i])}
    bytes+=room(mesh.lines.xs)+room(mesh.lines.zs)+room(mesh.lines.column)+room(mesh.lines.row)
    bytes+=room(mesh.side)+room(mesh.inner)+room(mesh.other)+room(mesh.positions_a)+room(mesh.positions_b)
    return bytes+host.assets_render_geometry_room(&mesh.render)+room(mesh.maps.control)+room(mesh.maps.normal)+room(mesh.maps.paint)
}

chunk_counts :: proc "contextless" (s:^Source) -> (counts:[3]int) {
    for axis in 0..<3 {counts[axis]=max((int(s.samples[axis])-2+int(s.chunk_cells))/int(s.chunk_cells),1)}
    return
}

chunk_coord :: proc "contextless" (s:^Source,index:int) -> [3]i32 {
    n:=chunk_counts(s)
    return {i32(index%n.x),i32(index/n.x%n.y),i32(index/(n.x*n.y))}
}

chunk_index :: proc "contextless" (s:^Source,coord:[3]i32) -> int {
    n:=chunk_counts(s)
    if coord.x<0 || coord.y<0 || coord.z<0 || int(coord.x)>=n.x || int(coord.y)>=n.y || int(coord.z)>=n.z {return -1}
    return int(coord.x)+n.x*(int(coord.y)+n.y*int(coord.z))
}

chunk_range :: proc "contextless" (s:^Source,change:Change) -> (low,high:[3]int) {
    if !change.changed {return {},{-1,-1,-1}}
    for axis in 0..<3 {
        maximum:=max(int(s.samples[axis])-2,0)
        low[axis]=clamp(change.low[axis]-2,0,maximum)/int(s.chunk_cells)
        high[axis]=clamp(change.high[axis]+1,0,maximum)/int(s.chunk_cells)
    }
    return
}

chunk_touched :: proc "contextless" (s:^Source,coord:[3]i32,change:Change) -> bool {
    low,high:=chunk_range(s,change)
    return change.changed && int(coord.x)>=low.x && int(coord.y)>=low.y && int(coord.z)>=low.z && int(coord.x)<=high.x && int(coord.y)<=high.y && int(coord.z)<=high.z
}

chunk_region :: proc "contextless" (s:^Source,coord:[3]i32) -> (low,high:[3]int,ok:bool) {
    if !source_valid(s.info) || chunk_index(s,coord)<0 {return}
    low={int(coord.x)*int(s.chunk_cells),int(coord.y)*int(s.chunk_cells),int(coord.z)*int(s.chunk_cells)}
    for axis in 0..<3 {high[axis]=min(low[axis]+int(s.chunk_cells),int(s.samples[axis])-1)}
    return low,high,true
}

// lod: the level of the chunk and of what it shares. What a terrain collides
// with is built apart (chunk_ground_build, volume_ground_build). The chunk
// is in its own space (chunk_place): its entity stands at mesh.origin of its
// terrain.
chunk_build :: proc(s:^Source,coord:[3]i32,mesh:^Chunk_Mesh,lod:=Chunk_Lod{},join:=Chunk_Join{}) -> bool {
    chunk_build_terrain(s,coord,mesh,lod,join) or_return
    chunk_place(s,coord,mesh)
    return true
}

// The visible mesh of node index of the tree (above the chunks), in its own
// space. A Heightfield node shows its region at lod.level
// from the coarse grid, joined by its border; the vertices on the sides of
// its region that another piece shares are locked, so the levels the
// renderer makes of it meet whatever is beside it. A Volume node is the
// surface of its region extracted once at its level (node_volume_level),
// about the cells of a chunk, but on the sides it shares with other pieces,
// of its source or of the Volume beside it, which every piece extracts at
// level 0: it meets a chunk or a node of any depth beside it without a crack,
// and needs no levels of the renderer.
node_build :: proc(s:^Source,q:^Quad,index:int,lod:Chunk_Lod,border:^Piece_Border,mesh:^Chunk_Mesh,join:=Chunk_Join{},tiles:u64=0,preview:=false) -> bool {
    chunk_mesh_clear(mesh)
    if index<q.first[1] || index>=quad_total(q) {return false}
    m:=&mesh.geometry
    switch s.kind {
    case .Heightfield:
        low,high:=quad_region(s,q,index)
        depth,_:=quad_coord(q,index)
        holes:=!grid_none(&s.holes) || len(join.cuts)>0
        edges:=join.edges
        if tiles!=0 && depth!=1 {return false}
        spacing:=1<<uint(depth)
        if preview && tiles==0 {spacing=max(spacing,min(1<<uint(q.depth),COARSE))}
        if !piece_build(s,{low=low,high=high,level=lod.level,coarse=true,tiles=tiles,
                           border=border,holes=holes,cuts=join.cuts,spacing=spacing,edges=&edges},mesh) {return false}
    case .Volume:
        edges:=join.edges
        low,high:=quad_region3(s,q,index)
        if !source_region_held(s,low,high) || !node_volume_surface(s,q,index,mesh,join) || !volume_palette(s,mesh,&edges) {return false}
    }
    chunk_place(s,quad_place(s,q,index),mesh)
    return true
}

// The surface of node index of a Volume into mesh.geometry, welded: what it
// shows and what it collides with. Its region is extracted in tiles of at
// most VOLUME_NODE_CELLS cells a side, each from a window of its own
// samples: the sides between two tiles at the level of the node, those of
// the region at level 0.
@(private)
node_volume_surface :: proc(s:^Source,q:^Quad,index:int,mesh:^Chunk_Mesh,join:Chunk_Join) -> bool {
    m:=&mesh.geometry
    level:=node_volume_level(q,index)
    halo:=node_volume_halo(q,index)
    region_low,region_high:=quad_region3(s,q,index)
    from,to:=quad_chunks3(q,index)
    cells:=int(s.chunk_cells)
    span:=max(VOLUME_NODE_CELLS/cells,1) // chunks a side of a tile
    joined:=&mesh.halo
    geom.mesh_buffer_clear(joined)
    for tz:=from.z;tz<to.z;tz+=span {for ty:=from.y;ty<to.y;ty+=span {for tx:=from.x;tx<to.x;tx+=span {
        tile:=[3]int{tx,ty,tz}
        low,high:[3]int
        lod:=geom.Iso_Lod{level=level}
        for axis in 0..<3 {
            low[axis]=tile[axis]*cells
            high[axis]=min(min(tile[axis]+span,to[axis])*cells,int(s.samples[axis])-1)
            // What another piece shares is extracted as every piece extracts it; the end of the source is no one's without a Volume beside it.
            shared_low:=low[axis]==region_low[axis] && (low[axis]>0 || join.edges[axis_side(axis,false)].s!=nil)
            shared_high:=high[axis]==region_high[axis] && (high[axis]<int(s.samples[axis])-1 || join.edges[axis_side(axis,true)].s!=nil)
            lod.faces[axis*2]=shared_low?0:level
            lod.faces[axis*2+1]=shared_high?0:level
        }
        for &edge in lod.edges {edge=level}
        grid:geom.Scalar_Grid
        shift,surface,ok:=chunk_volume_window(s,low,high,&mesh.samples,&grid,join,halo)
        if !ok {return false}
        if !surface {continue}
        if geom.isosurface(grid,low+shift,high+shift,joined,0,lod,joined=true)!=.None {return false}
    }}}
    if len(joined.indices)>0 && !geom.mesh_weld(geom.mesh_buffer_view(joined),0,m) {return false}
    return volume_place(s,region_low,region_high,mesh)
}

// The surface of the chunk low..high of a Volume into mesh.geometry, welded:
// every sample, what it shows and what it collides with. edges: with the
// edges of its triangles that cannot be hit across its faces
// (mesh.disabled_edges), which only what collides reads.
@(private)
chunk_volume_surface :: proc(s:^Source,low,high:[3]int,mesh:^Chunk_Mesh,edges:bool,join:Chunk_Join) -> bool {
    m:=&mesh.geometry
    grid:geom.Scalar_Grid
    shift,surface,ok:=chunk_volume_window(s,low,high,&mesh.samples,&grid,join)
    if !ok {return false}
    if !surface {return true}
    if geom.isosurface(grid,low+shift,high+shift,m)!=.None {return false}
    if !geom.mesh_weld(geom.mesh_buffer_view(m),0,&mesh.welded) {return false}
    previous:=mesh.geometry
    mesh.geometry=mesh.welded
    mesh.welded=previous
    if edges && !chunk_volume_edges(s,grid,shift,low,high,mesh,m,join) {return false}
    return volume_place(s,low,high,mesh)
}

// A surface of samples low to high of a Volume, extracted with its points in
// samples, into the space of its terrain. The vertices on a side of its
// region, which another piece or the Volume beside it may share, are locked.
@(private)
volume_place :: proc(s:^Source,low,high:[3]int,mesh:^Chunk_Mesh) -> bool {
    positions:=mesh.geometry.positions[:]
    if resize(&mesh.locked,len(positions))!=nil {return false}
    origin:=source_origin(s)
    for &p,i in positions {
        side:=false
        for axis in 0..<3 {side||=p[axis]==f32(low[axis]) || p[axis]==f32(high[axis])}
        mesh.locked[i]=side
        p=origin+p*s.cell
    }
    return true
}

// What node index of a Volume collides with, alone and in its own space
// (chunk_place): the triangles of its surface as the piece that shows there
// extracts them (a chunk every sample, a node above them at its level),
// without what only shows (palette, maps, levels), and of a chunk the edges
// that cannot be hit. No triangle where its region holds no surface. The
// call that needs the ground asks for it, whatever shows there.
volume_ground_build :: proc(s:^Source,q:^Quad,index:int,mesh:^Chunk_Mesh,join:=Chunk_Join{}) -> bool {
    chunk_mesh_clear(mesh)
    if s.kind!=.Volume || index<0 || index>=quad_total(q) {return false}
    if index<q.first[1] {
        low,high,valid:=chunk_region(s,chunk_coord(s,index))
        if !valid || !chunk_volume_surface(s,low,high,mesh,true,join) {return false}
    } else if !node_volume_surface(s,q,index,mesh,join) {return false}
    chunk_place(s,quad_place(s,q,index),mesh)
    return true
}

// The place of a chunk in its terrain: the lowest corner of its cells.
chunk_origin :: proc "contextless" (s:^Source,coord:[3]i32) -> (origin:[3]f32) {
    start:=source_origin(s)
    for axis in 0..<3 {origin[axis]=f32(f64(start[axis])+f64(coord[axis])*f64(s.chunk_cells)*f64(s.cell))}
    return
}

// A chunk built in the space of its terrain into its own, from its place
// there (chunk_origin, mesh.origin). A
// terrain of kilometres keeps them within a chunk, which f32 holds to the
// millimetre and less.
@(private)
chunk_place :: proc(s:^Source,coord:[3]i32,mesh:^Chunk_Mesh) {
    origin:=chunk_origin(s,coord)
    mesh.origin=origin
    for &p in mesh.geometry.positions {p-=origin}
}

@(private)
chunk_mesh_clear :: proc(mesh:^Chunk_Mesh) {
    mesh.render_ready,mesh.grid=false,false
    geom.mesh_buffer_clear(&mesh.geometry)
    clear(&mesh.uv1s);clear(&mesh.heights);clear(&mesh.disabled_edges);clear(&mesh.disabled_borders);clear(&mesh.holes);clear(&mesh.locked)
    surface_maps_clear(&mesh.maps)
    clear(&mesh.materials);clear(&mesh.surfaces)
    mesh.columns,mesh.rows=0,0
    mesh.origin,mesh.cell={},{}
}

// A displaced chunk (displacement.odin), without collider: at level 0 with
// each cell split in 2^detail per side, its sides at the levels of lod but
// those that join another displaced chunk (fine), at the steps of that detail.
@(private)
chunk_detail_build :: proc(s:^Source,coord:[3]i32,lod:Chunk_Lod,detail:u8,fine:[4]u8,mesh:^Chunk_Mesh) -> bool {
    chunk_mesh_clear(mesh)
    low,high,valid:=chunk_region(s,coord)
    if !valid || lod.level!=0 {return false}
    piece_border_of_lod(lod,&mesh.border)
    piece_build(s,{low=low.xz,high=high.xz,border=&mesh.border,holes=!grid_none(&s.holes),detail=detail,fine=fine},mesh) or_return
    chunk_place(s,coord,mesh)
    return true
}

@(private)
chunk_build_terrain :: proc(s:^Source,coord:[3]i32,mesh:^Chunk_Mesh,lod:=Chunk_Lod{},join:=Chunk_Join{}) -> bool {
    chunk_mesh_clear(mesh)
    low,high,valid:=chunk_region(s,coord)
    if !valid {return false}
    // Every sample: what is far shows through the nodes above, at the levels the renderer makes of them.
    if s.kind==.Volume {
        edges:=join.edges
        return source_region_held(s,low,high) && chunk_volume_surface(s,low,high,mesh,false,join) && volume_palette(s,mesh,&edges)
    }
    m:=&mesh.geometry
    columns,rows:=high.x-low.x+1,high.z-low.z+1
    mesh.grid=true
    if lod!={} {
        piece_border_of_lod(lod,&mesh.border)
        edges:=join.edges
        if !piece_build(s,{low=low.xz,high=high.xz,level=lod.level,border=&mesh.border,holes=!grid_none(&s.holes) || len(join.cuts)>0,cuts=join.cuts,edges=&edges},mesh) {return false}
    } else {
        count:=columns*rows
        edges:=join.edges
        if !surface_maps_build(s,low.xz,high.xz,1,false,join.cuts,&mesh.maps,&edges) {return false}
        if resize(&m.positions,count)!=nil || resize(&m.normals,count)!=nil || resize(&m.uvs,count)!=nil || resize(&mesh.uv1s,count)!=nil || resize(&mesh.locked,count)!=nil || resize(&m.indices,(columns-1)*(rows-1)*6)!=nil {return false}
        for row in 0..<rows {for column in 0..<columns {
            at:=row*columns+column
            m.positions[at],m.normals[at]=heightfield_vertex(s,low.x+column,low.z+row,1,&edges)
            m.uvs[at],mesh.uv1s[at]={f32(column)/f32(columns),f32(row)/f32(rows)},{}
            mesh.locked[at]=row==0 || column==0 || row==rows-1 || column==columns-1
        }}
        next:=0
        for row in 0..<rows-1 {for column in 0..<columns-1 {
            if cell_hole(s,join.cuts,low.x+column,low.z+row) {continue}
            a:=u32(row*columns+column);b:=a+u32(columns)
            indices:=[6]u32{a,b,a+1,a+1,b,b+1}
            copy(m.indices[next:],indices[:]);next+=6
        }}
        base.truncate(&m.indices,next)
    }
    return true
}

// What the chunk of a Heightfield collides with, alone and in its own space
// (chunk_place): every sample of its region, the holes of its cells, the
// material each shows and the borders its neighbors continue. No triangle:
// what it costs is reading its samples, so the call that needs the ground
// makes it, whatever the piece that shows there.
chunk_ground_build :: proc(s:^Source,coord:[3]i32,mesh:^Chunk_Mesh,join:=Chunk_Join{}) -> bool {
    chunk_mesh_clear(mesh)
    low,high,valid:=chunk_region(s,coord)
    if !valid || s.kind!=.Heightfield {return false}
    columns,rows:=high.x-low.x+1,high.z-low.z+1
    mesh.grid=true
    if resize(&mesh.heights,columns*rows)!=nil {return false}
    edges:=join.edges
    for row in 0..<rows {for column in 0..<columns {mesh.heights[row*columns+column]=edge_height(s,&edges,low.x+column,low.z+row)}}
    if !grid_none(&s.holes) || len(join.cuts)>0 {
        if resize(&mesh.holes,(columns-1)*(rows-1))!=nil {return false}
        for row in 0..<rows-1 {for column in 0..<columns-1 {mesh.holes[row*(columns-1)+column]=u8(cell_hole(s,join.cuts,low.x+column,low.z+row))}}
    }
    mesh.columns,mesh.rows=columns,rows
    mesh.cell={s.cell,1,s.cell}
    if !chunk_cell_materials(s,low.xz,columns,rows,mesh) || !chunk_heightfield_borders(s,low,high,mesh,join.cuts,&edges) {return false}
    mesh.origin=chunk_origin(s,coord)
    return true
}

// The heights chunk_ground_build read, as the assets take them: in the space
// of the chunk, whose first sample is its origin.
chunk_ground_field :: proc "contextless" (mesh:^Chunk_Mesh) -> host.Assets_Heightfield {
    return {heights=mesh.heights[:],columns=mesh.columns,rows=mesh.rows,cell=mesh.cell,disabled_borders=mesh.disabled_borders[:],holes=mesh.holes[:],materials=mesh.materials[:],surfaces=mesh.surfaces[:]}
}

// The material each cell of a Heightfield collider shows: the one whose
// layers cover most of the cell, by the weights its four corners show added
// up by material, the first material on a tie. With one material the cells
// name none.
@(private)
chunk_cell_materials :: proc(s:^Source,low:[2]int,columns,rows:int,mesh:^Chunk_Mesh) -> bool {
    of_layer:[LAYERS_MAX]int
    for layer,i in s.layers[:s.layer_count] {
        of_layer[i]=-1
        for material,at in mesh.materials {if material==layer.material {of_layer[i]=at}}
        if of_layer[i]<0 {
            of_layer[i]=len(mesh.materials)
            if append(&mesh.materials,layer.material)!=1 {return false}
        }
    }
    if len(mesh.materials)<2 {return true}
    shown,error:=make([]Layer_Mix,columns*rows,context.temp_allocator)
    if error!=nil || resize(&mesh.surfaces,(columns-1)*(rows-1))!=nil {return false}
    for row in 0..<rows {for column in 0..<columns {
        x,z:=low.x+column,low.y+row
        shown[row*columns+column]=heightfield_weights(s,x,z,source_point(s,{x,0,z}).y)
    }}
    for row in 0..<rows-1 {for column in 0..<columns-1 {
        at:=row*columns+column
        corners:=shown[at]+shown[at+1]+shown[at+columns]+shown[at+columns+1]
        cover:[LAYERS_MAX]f32
        for layer in 0..<int(s.layer_count) {cover[of_layer[layer]]+=corners[layer]}
        best:=0
        for material in 1..<len(mesh.materials) {if cover[material]>cover[best] {best=material}}
        mesh.surfaces[row*(columns-1)+column]=u8(best)
    }}
    return true
}

// The vertex of a Heightfield sample, in the space of the terrain: its normal
// from the samples step away in the whole source, the slope the triangles of
// that step span.
@(private)
heightfield_vertex :: proc "contextless" (s:^Source,x,z,step:int,edges:^[SIDES]Edge_Read=nil) -> (position,normal:[3]f32) {
    position=source_point(s,{x,0,z})
    position.y=edge_height(s,edges,x,z)
    return position,heightfield_normal(s,x,z,step,edges)
}

// The weights of the layers a Heightfield sample shows: those painted, under
// the automatic layers.
@(private)
heightfield_weights :: proc "contextless" (s:^Source,x,z:int,height:f32,edges:^[SIDES]Edge_Read=nil) -> Layer_Mix {
    painted:=grid_get(&s.weights,x,z)
    // On an edge another terrain owns, what it painted there.
    if other,p,owned:=edge_owner(s,edges,{x,0,z});owned {painted=grid_get(&other.weights,p.x,p.z)}
    return layers_vertex(s,weights_float(painted),heightfield_normal(s,x,z,LAYER_RULE_SAMPLES,edges),height)
}

// A vertex inside the cell whose lowest sample is at, a step of 2^detail per
// sample in from it: on the triangle of the collider it falls in, with the
// normals of its corners blended as its place is.
@(private)
detail_vertex :: proc "contextless" (s:^Source,at,step:[2]int,detail:u8,edges:^[SIDES]Edge_Read=nil) -> (position,normal:[3]f32) {
    nx,nz:=int(s.samples.x),int(s.samples.z)
    f:=[2]f32{f32(step.x),f32(step.y)}/f32(int(1)<<detail)
    corners:=[4][2]int{at,{min(at.x+1,nx-1),at.y},{at.x,min(at.y+1,nz-1)},{min(at.x+1,nx-1),min(at.y+1,nz-1)}}
    // The diagonal of a cell runs from its +X corner to its +Z one.
    w:=f.x+f.y<=1?[4]f32{1-f.x-f.y,f.x,f.y,0}:[4]f32{0,1-f.y,1-f.x,f.x+f.y-1}
    for corner,i in corners {
        if w[i]==0 {continue}
        p,n:=heightfield_vertex(s,corner.x,corner.y,1,edges)
        position+=p*w[i];normal+=n*w[i]
    }
    normal=linalg.normalize0(normal)
    return
}

// Makes the geometry the renderer takes of a piece built, where it was
// built: chunk_publish then only gives it the rows of its materials. levels:
// in the clusters the renderer draws at the detail each view and map of the
// shadows asks for, its locked vertices kept where they are. Any thread.
chunk_render_prepare :: proc(mesh:^Chunk_Mesh,limits:host.Assets_Limits,levels:=false) -> bool {
    if len(mesh.geometry.indices)==0 {return false}
    tangents:=make([][4]f32,len(mesh.geometry.normals),context.temp_allocator)
    piece_tangents(mesh.geometry.normals[:],tangents)
    mesh.render_ready=host.assets_render_geometry_make(geom.mesh_buffer_view(&mesh.geometry),mesh.uv1s[:],1,&mesh.render,limits,tangents,levels,levels?mesh.locked[:]:nil)
    return mesh.render_ready
}

// The tangents of the vertices of a piece: +x across the normal, and the
// bitangent towards -z. Of a Heightfield, whose uvs are their place over its
// maps, what MikkTSpace gives such a grid, without its cost. The uvs of a
// Volume are the weights of its layers and give no direction: its layers lie
// over the world by their own axes (terrain_projection.slang).
piece_tangents :: proc "contextless" (normals:[][3]f32,out:[][4]f32) {
    for n,i in normals {
        // The side of a Volume can face +x itself.
        along:=abs(n.x)<0.9999?[3]f32{1,0,0}:[3]f32{0,0,-1}
        t:=linalg.normalize0(along-n*linalg.dot(n,along))
        out[i]={t.x,t.y,t.z,1}
    }
}

// The normal of a Heightfield at a sample, from the samples step away on each
// side (fewer at the borders of the source).
heightfield_normal :: proc "contextless" (s:^Source,x,z,step:int,edges:^[SIDES]Edge_Read=nil) -> [3]f32 {
    nx,nz:=int(s.samples.x),int(s.samples.z)
    x0,x1,z0,z1:=max(x-step,0),min(x+step,nx-1),max(z-step,0),min(z+step,nz-1)
    // Across a side with a terrain beside it, its samples.
    if edge_has(s,edges,x-step,z) {x0=x-step}
    if edge_has(s,edges,x+step,z) {x1=x+step}
    if edge_has(s,edges,x,z-step) {z0=z-step}
    if edge_has(s,edges,x,z+step) {z1=z+step}
    west,east:=edge_height(s,edges,x0,z),edge_height(s,edges,x1,z)
    north,south:=edge_height(s,edges,x,z0),edge_height(s,edges,x,z1)
    return linalg.normalize0([3]f32{(west-east)/(f32(x1-x0)*s.cell),1,(north-south)/(f32(z1-z0)*s.cell)})
}

// The samples a build of the Volume region low..high reads, into samples:
// grid, the window its surface and its collider are extracted from. Its points
// are in samples, so a piece extracts the same ones whatever is beside it
// (volume_place takes them to the terrain); sample p is p+shift of it, as it
// begins VOLUME_HALO samples before a side with a Volume beside it, whose
// samples it holds from there on, and on that side where it owns them. The
// rest of the outermost samples of a Volume that joins no ground are air,
// whatever they hold: it is closed there. surface is false when every block
// there is all air or all solid alike: there is none to extract.
@(private)
chunk_volume_window :: proc(s:^Source,low,high:[3]int,samples:^[dynamic]f32,grid:^geom.Scalar_Grid,join:=Chunk_Join{},halo:=VOLUME_HALO) -> (shift:[3]int,surface,ok:bool) {
    count:=grid_size(s,.Field)
    first,last:[3]int
    grid^={cell=1}
    for axis in 0..<3 {
        before:=join.edges[axis_side(axis,false)].s!=nil?VOLUME_HALO:0
        after:=join.edges[axis_side(axis,true)].s!=nil?VOLUME_HALO:0
        first[axis],last[axis]=max(low[axis]-halo,-before),min(high[axis]+halo,count[axis]-1+after)
        shift[axis]=before
        grid.samples[axis],grid.origin[axis]=before+count[axis]+after,-f32(before)
    }
    from,to:=linalg.max(first,0),linalg.min(last,count-1)
    if grid_region_absent(&s.field,from,to) {return}
    closed:=join.ground==nil
    edges:=join.edges
    sign:=volume_region_sign(s,from,to,closed)
    surface=sign==0
    for &e,side in edges {
        a,b:=edge_region(s,&e,side,from,to) or_continue
        surface||=volume_region_sign(e.s,a,b,true)!=sign
    }
    // The ground the band of a joined Volume reads may cross it anywhere.
    banded:=!closed && (first.x<JOIN_BAND || first.z<JOIN_BAND || last.x>count.x-1-JOIN_BAND || last.z>count.z-1-JOIN_BAND)
    if !surface && !banded {return shift,false,true}
    grid.first,grid.extent=first+shift,last-first+1
    extent:=grid.extent
    if resize(samples,extent.x*extent.y*extent.z)!=nil {return}
    grid.values=samples[:]
    volume_read(&s.field,from,to,grid.values,extent,from-first)
    at :: #force_inline proc "contextless" (p,first,extent:[3]int) -> int {
        q:=p-first
        return q.x+extent.x*(q.y+extent.y*q.z)
    }
    // Past a side, its own nearest until those of the Volume there take their place.
    if from!=first || to!=last {
        for z in first.z..=last.z {for y in first.y..=last.y {for x in first.x..=last.x {
            p:=[3]int{x,y,z}
            if q:=linalg.clamp(p,from,to);q!=p {grid.values[at(p,first,extent)]=grid.values[at(q,first,extent)]}
        }}}
    }
    for &e,side in edges {
        a,b:=edge_region(s,&e,side,from,to) or_continue
        a,b=linalg.max(a,first-e.offset),linalg.min(b,last-e.offset)
        if a.x>b.x || a.y>b.y || a.z>b.z || grid_region_absent(&e.s.field,a,b) {continue}
        volume_read(&e.s.field,a,b,grid.values,extent,a+e.offset-first)
    }
    if closed {for side in 0..<SIDES {
        axis:=side_axis(side)
        face:=side&1==0?0:count[axis]-1
        if from[axis]>face || to[axis]<face {continue}
        open_low,open_high:=edge_cover(s,&edges[side],side)
        open_low[axis],open_high[axis]=face,face
        a,b:=from,to
        a[axis],b[axis]=face,face
        for z in a.z..=b.z {for y in a.y..=b.y {for x in a.x..=b.x {
            p:=[3]int{x,y,z}
            if edges[side].s!=nil && linalg.clamp(p,open_low,open_high)==p {continue}
            value:=&grid.values[at(p,first,extent)]
            value^=max(value^,s.cell)
        }}}
    }}
    if banded {join_blend(s,join,grid.values,first,extent)}
    return shift,true,true
}

// The samples low to high of the field of a Volume into a window of extent
// samples, from its sample at on: row by row, a run of each block at a time.
@(private="file")
volume_read :: proc "contextless" (g:^Grid(f32),low,high:[3]int,values:[]f32,extent,at:[3]int) {
    for z in low.z..=high.z {for y in low.y..=high.y {
        row:=at.x+extent.x*(at.y+y-low.y+extent.y*(at.z+z-low.z))
        for x:=low.x;x<=high.x; {
            q:=[3]int{x,y,z}/BLOCK
            slot,fill:=grid_find(g,q)
            run:=values[row:][:min(q.x*BLOCK+BLOCK-1,high.x)-x+1]
            if slot<0 || grid_at(g,slot).values==nil {
                if slot>=0 {fill=g.pages[slot].fill}
                for &value in run {value=fill}
            } else {
                first:=q*BLOCK
                width,height:=min(BLOCK,g.size.x-first.x),min(BLOCK,g.size.y-first.y)
                copy(run,grid_at(g,slot).values[x-first.x+width*(y-first.y+height*(z-first.z)):])
            }
            row+=len(run)
            x+=len(run)
        }
    }}
}

// An edge of a triangle of a chunk on one of its faces, and what goes on from
// it across that face.
@(private)
Face_Edge :: struct {
    a,b,opposite:geom.Vec3, // in samples; opposite: the other point of the triangle across
    triangle:u32,
    next:i32, // in the table of Chunk_Mesh.face_heads; -1: none
    side,edge:u8,
    found:bool,
}

@(private="file")
face_edge_slot :: #force_inline proc "contextless" (side:int,a,b:geom.Vec3,slots:int) -> int {
    words:=transmute([3]u64)[2]geom.Vec3{a,b}
    return int(base.hash_mix(base.hash_mix(base.hash_mix(u64(side)+1,words[0]),words[1]),words[2])&u64(slots-1))
}

// The edges of the triangles of a chunk that cannot be hit across its faces.
// One pass over the triangles finds those on a face, of any of them; then the
// cells across each face with some, as far as those reach, are extracted
// without normals to find what goes on from each; and last each is told apart
// once, with one normal by triangle.
@(private)
chunk_volume_edges :: proc(s:^Source,grid:geom.Scalar_Grid,shift,low,high:[3]int,mesh:^Chunk_Mesh,m:^geom.Mesh_Buffer,join:Chunk_Join) -> bool {
    if resize(&mesh.disabled_edges,len(m.indices)/3)!=nil || resize(&mesh.sides,len(m.positions))!=nil {return false}
    for &mask in mesh.disabled_edges {mask=0}
    faces:[SIDES]f32
    asked:Side_Set
    for side in 0..<SIDES {
        axis:=side_axis(side)
        cut:=side&1==0?low[axis]:high[axis]
        faces[side]=f32(cut)
        // The end of the source stays an edge, but where a Volume is beside it.
        if cut!=0 && cut!=int(s.samples[axis])-1 || join.edges[side].s!=nil {asked+={side}}
    }
    for p,i in m.positions {
        on:Side_Set
        if p.x==faces[0] {on+={0}} else if p.x==faces[1] {on+={1}}
        if p.z==faces[2] {on+={2}} else if p.z==faces[3] {on+={3}}
        if p.y==faces[4] {on+={4}} else if p.y==faces[5] {on+={5}}
        mesh.sides[i]=on&asked
    }
    edges:=&mesh.face_edges
    clear(edges)
    from,to:[SIDES]geom.Vec3
    for &corner in from {corner=max(f32)}
    for &corner in to {corner=min(f32)}
    for triangle:=0;triangle<len(m.indices);triangle+=3 {
        corners:=[3]u32{m.indices[triangle],m.indices[triangle+1],m.indices[triangle+2]}
        on:=[3]Side_Set{mesh.sides[corners[0]],mesh.sides[corners[1]],mesh.sides[corners[2]]}
        if on[0]&on[1]|on[1]&on[2]|on[2]&on[0]=={} {continue}
        for edge in 0..<3 {
            shared:=on[edge]&on[(edge+1)%3]
            if shared=={} {continue}
            a,b:=m.positions[corners[edge]],m.positions[corners[(edge+1)%3]]
            for side in shared {
                from[side],to[side]=linalg.min(from[side],a,b),linalg.max(to[side],a,b)
                if append(edges,Face_Edge{a=a,b=b,triangle=u32(triangle/3),side=u8(side),edge=u8(edge)})!=1 {return false}
            }
        }
    }
    if len(edges)==0 {return true}
    slots:=math.next_power_of_two(2*len(edges))
    if resize(&mesh.face_heads,slots)!=nil {return false}
    for &head in mesh.face_heads {head=-1}
    for &e,i in edges {
        head:=&mesh.face_heads[face_edge_slot(int(e.side),e.a,e.b,slots)]
        e.next,head^=head^,i32(i)
    }
    for side in 0..<SIDES {
        if from[side].x>to[side].x {continue}
        axis:=side_axis(side)
        first,last:[3]int
        for a in 0..<3 {first[a],last[a]=max(int(from[side][a])-1,low[a]),min(int(math.ceil(to[side][a]))+1,high[a])}
        first[axis]=int(faces[side])-(side&1==0?1:0);last[axis]=first[axis]+1
        if geom.isosurface(grid,first+shift,last+shift,&mesh.halo,bare=true)!=.None {return false}
        beyond:=mesh.halo.positions[:]
        for triangle:=0;triangle<len(beyond);triangle+=3 {
            p:=beyond[triangle:][:3]
            for edge in 0..<3 {
                a,b:=p[edge],p[(edge+1)%3]
                if a[axis]!=faces[side] || b[axis]!=faces[side] {continue}
                for at:=mesh.face_heads[face_edge_slot(side,b,a,slots)];at>=0; {
                    e:=&edges[at]
                    if int(e.side)==side && e.a==b && e.b==a {e.opposite,e.found=p[(edge+2)%3],true}
                    at=e.next
                }
            }
        }
    }
    normal:geom.Vec3
    of:=-1
    for e in edges {
        if !e.found {continue}
        if int(e.triangle)!=of {
            of=int(e.triangle)
            p:=[3]geom.Vec3{m.positions[m.indices[3*of]],m.positions[m.indices[3*of+1]],m.positions[m.indices[3*of+2]]}
            normal=linalg.normalize0(linalg.cross(p[1]-p[0],p[2]-p[0]))
        }
        if !phys.collision_edge_active(normal,e.a,e.b,e.opposite) {mesh.disabled_edges[of]|=u8(1<<e.edge)}
    }
    return true
}

@(private)
chunk_heightfield_borders :: proc(s:^Source,low,high:[3]int,mesh:^Chunk_Mesh,cuts:[]Join_Cut=nil,edges:^[SIDES]Edge_Read=nil) -> bool {
    rows,columns:=mesh.rows-1,mesh.columns-1
    if resize(&mesh.disabled_borders,2*(rows+columns))!=nil {return false}
    for &mask in mesh.disabled_borders {mask=0}
    origin:=source_origin(s)
    source_point :: proc "contextless" (s:^Source,edges:^[SIDES]Edge_Read,origin:[3]f32,p:[3]int) -> [3]f32 {
        return origin+[3]f32{f32(p.x)*s.cell,edge_height(s,edges,p.x,p.z),f32(p.z)*s.cell}
    }
    for side in 0..<4 {
        axis:=side<2?0:2
        maximum:=side&1!=0
        cut:=maximum?high[axis]:low[axis]
        // The edge of the source stays a border, but where a terrain is beside it.
        if (cut==0 || cut==int(s.samples[axis])-1) && (edges==nil || edges[side].s==nil) {continue}
        count:=axis==0?rows:columns
        offset:=side<2?side*rows:2*rows+(side-2)*columns
        for i in 0..<count {
            x,z:=low.x,low.z
            if axis==0 {x=cut-(maximum?1:0);z+=i} else {x+=i;z=cut-(maximum?1:0)}
            a,b,c,d:=source_point(s,edges,origin,{x,0,z}),source_point(s,edges,origin,{x+1,0,z}),source_point(s,edges,origin,{x,0,z+1}),source_point(s,edges,origin,{x+1,0,z+1})
            normal:=maximum?linalg.normalize0(linalg.cross(c-b,d-b)):linalg.normalize0(linalg.cross(c-a,b-a))
            p,q,opposite:geom.Vec3
            across:[2]int
            switch side {
            case 0: p,q,opposite,across=a,c,source_point(s,edges,origin,{x-1,0,z+1}),{x-1,z}
            case 1: p,q,opposite,across=d,b,source_point(s,edges,origin,{x+2,0,z}),{x+1,z}
            case 2: p,q,opposite,across=b,a,source_point(s,edges,origin,{x+1,0,z-1}),{x,z-1}
            case 3: p,q,opposite,across=c,d,source_point(s,edges,origin,{x,0,z+2}),{x,z+1}
            }
            // Next to a hole the edge is a border; across a side, the hole or the end of the terrain there.
            if beyond:=edge_beyond(s,across.x,across.y);beyond>=0 {
                e:=edges[beyond]
                at:=across-e.offset.xz
                if at.x<0 || at.y<0 || at.x>=int(e.s.samples.x)-1 || at.y>=int(e.s.samples.z)-1 || source_hole(e.s,at.x,at.y) {continue}
            } else if cell_hole(s,cuts,across.x,across.y) {continue}
            if !phys.collision_edge_active(normal,p,q,opposite) {mesh.disabled_borders[offset+i]=1}
        }
    }
    return true
}

// picking keeps the triangles on the CPU: the editor picks a chunk by them.
// levels: as chunk_render_prepare made it.
chunk_publish :: proc(a:^host.Assets,mesh:^Chunk_Mesh,picking:=false,levels:=false) -> (id:base.Asset_Id,ok:bool) {
    if len(mesh.geometry.indices)==0 {return {},true}
    options:=host.Mesh_Generate_Options{no_lods=!levels || !mesh.render_ready,collision=picking,label="terrain chunk",kind=.Terrain}
    if mesh.render_ready {
        options.render_geometry=&mesh.render
    } else {
        tangents:=make([][4]f32,len(mesh.geometry.normals),context.temp_allocator)
        piece_tangents(mesh.geometry.normals[:],tangents)
        options.tangents=tangents
    }
    slots:=[1]base.Asset_Id{}
    return host.assets_mesh_generate(a,geom.mesh_buffer_view(&mesh.geometry),slots[:],mesh.uv1s[:],options)
}

