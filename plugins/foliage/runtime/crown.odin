package foliage

import "core:hash"
import "core:math"
import "core:math/linalg"
import "mirai:std/geom"

// The crown of a layer: what rays meet of its far instances in place of its
// mesh, which their impostors draw. It is the surface of the solid voxels of
// the box of the layer, coarse and opaque: the far forest keeps casting its
// shadow without leaves of alpha. A voxel is solid as often as its leaves
// stop a ray that crosses it, by a threshold of its own that stays the same
// each time the crown is built: the crown lets through, on the mean, the
// light its leaves let through, so its shadow is as dark as theirs, deep
// sparse canopies included, where it takes their place. Each face sits
// inside its voxel by CROWN_INSET of it, so that the surface an impostor
// draws, at the depth of its leaves, is lit from the side that faces the
// light; faces reach past the edges of their voxel as far, so that the
// surface has no cracks where they meet.

CROWN_CELLS :: 8        // voxels along the longest side of the box
// Of the area of leaves in a voxel, the share a ray across it meets, for
// leaves of every slope: a voxel holding leaves of a faces of it lets through
// e^(-CROWN_SEEN * a) of the light that crosses it.
CROWN_SEEN :: f32(0.5)
CROWN_INSET :: f32(0.3) // of a voxel: how far inside it each face is

// The threshold of a voxel, 0 to 1: it is solid where its leaves stop more of
// a ray than this. The same voxel takes the same every time.
crown_threshold :: proc "contextless" (at:[3]int) -> f32 {
    bytes:=transmute([12]u8)[3]i32{i32(at.x),i32(at.y),i32(at.z)}
    return (f32(hash.murmur32(bytes[:])>>8)+0.5)/(1<<24)
}

// The voxels of a crown while it is made: the box of its triangles, and the
// area of leaves each voxel of it holds. A crown of many instances is made
// over frames: their boxes first, then their areas (cell_crown_add).
Crown_Grid :: struct {
    low,high:[3]f32,
    cell:f32, // metres a side of a voxel; 0 until the box is whole (crown_voxels)
    dims:[3]int,
    area:[CROWN_CELLS*CROWN_CELLS*CROWN_CELLS]f32,
}

CROWN_GRID_EMPTY :: Crown_Grid{low={max(f32),max(f32),max(f32)},high={min(f32),min(f32),min(f32)}}

// Stretches the box of a grid over some triangles. False for an index past the positions.
crown_bounds :: proc "contextless" (g:^Crown_Grid,positions:[][3]f32,indices:[]u32) -> bool {
    for index in indices {
        if int(index)>=len(positions) {return false}
        p:=positions[index]
        g.low,g.high=linalg.min(g.low,p),linalg.max(g.high,p)
    }
    return true
}

// The voxels of the box of a grid, once it holds every triangle. False when it spans nothing.
crown_voxels :: proc "contextless" (g:^Crown_Grid) -> bool {
    size:=g.high-g.low
    longest:=max(size.x,size.y,size.z)
    if !(longest>1e-6) || math.is_inf(longest) {return false}
    g.cell=longest/CROWN_CELLS
    for axis in 0..<3 {g.dims[axis]=clamp(int(math.ceil(size[axis]/g.cell)),1,CROWN_CELLS)}
    return true
}

// Adds the area of some triangles of the box to the voxels of a grid: each
// spreads its area over points of it, a few to a voxel.
crown_area :: proc "contextless" (g:^Crown_Grid,positions:[][3]f32,indices:[]u32) {
    low,cell,dims:=g.low,g.cell,g.dims
    voxel :: proc "contextless" (p,low:[3]f32,cell:f32,dims:[3]int) -> int {
        at:[3]int
        for axis in 0..<3 {at[axis]=clamp(int((p[axis]-low[axis])/cell),0,dims[axis]-1)}
        return (at.z*dims.y+at.y)*dims.x+at.x
    }
    for i:=0;i+2<len(indices);i+=3 {
        if int(max(indices[i],indices[i+1],indices[i+2]))>=len(positions) {continue}
        a,b,c:=positions[indices[i]],positions[indices[i+1]],positions[indices[i+2]]
        triangle:=0.5*linalg.length(linalg.cross(b-a,c-a))
        if !(triangle>0) {continue}
        count:=clamp(int(math.ceil(4*triangle/(cell*cell))),1,64)
        for k in 0..<count {
            // The R2 sequence folded into the triangle: points spread evenly over it.
            u,v:=math.mod(0.3+f32(k)*0.7548777,1),math.mod(0.6+f32(k)*0.5698403,1)
            if u+v>1 {u,v=1-u,1-v}
            g.area[voxel(a+(b-a)*u+(c-a)*v,low,cell,dims)]+=triangle/f32(count)
        }
    }
}

// The crown of some triangles, written to out (positions, a normal a vertex
// and indices; flat faces). False when they span nothing, or no voxel holds
// enough of them.
crown_build :: proc(positions:[][3]f32,indices:[]u32,out:^geom.Mesh_Buffer) -> bool {
    geom.mesh_buffer_clear(out)
    g:=CROWN_GRID_EMPTY
    if len(indices)<3 || !crown_bounds(&g,positions,indices) || !crown_voxels(&g) {return false}
    crown_area(&g,positions,indices)
    return crown_surface(&g,out)
}

// Room in out for the surface of a grid, whichever of its voxels are solid.
// False without memory.
crown_surface_room :: proc(g:^Crown_Grid,out:^geom.Mesh_Buffer) -> bool {
    faces:=g.dims.x*g.dims.y*g.dims.z*6
    return reserve(&out.positions,faces*4)==nil && reserve(&out.normals,faces*4)==nil && reserve(&out.indices,faces*6)==nil
}

// The surface of the solid voxels of a grid, written to out, whole. False
// when no voxel holds enough leaves, or without memory for it.
crown_surface :: proc(g:^Crown_Grid,out:^geom.Mesh_Buffer) -> bool {
    geom.mesh_buffer_clear(out)
    if !crown_surface_room(g,out) {return false}
    low,cell,dims:=g.low,g.cell,g.dims
    area:=&g.area
    solid :: proc(area:^[CROWN_CELLS*CROWN_CELLS*CROWN_CELLS]f32,dims:[3]int,cell:f32,at:[3]int) -> bool {
        for axis in 0..<3 {if at[axis]<0 || at[axis]>=dims[axis] {return false}}
        stopped:=1-math.exp(-CROWN_SEEN*area[(at.z*dims.y+at.y)*dims.x+at.x]/(cell*cell))
        return stopped>crown_threshold(at)
    }
    inset,reach:=CROWN_INSET*cell,CROWN_INSET*cell
    for z in 0..<dims.z do for y in 0..<dims.y do for x in 0..<dims.x {
        at:=[3]int{x,y,z}
        if !solid(area,dims,cell,at) {continue}
        corner:=low+[3]f32{f32(x),f32(y),f32(z)}*cell
        for axis in 0..<3 do for side in 0..<2 {
            next:=at
            next[axis]+=side*2-1
            if solid(area,dims,cell,next) {continue}
            // The face across axis, on the side of the empty voxel, inside by inset.
            normal:[3]f32
            normal[axis]=f32(side*2-1)
            plane:=corner[axis]+(f32(side)*cell)-normal[axis]*inset
            u,v:=(axis+1)%3,(axis+2)%3
            first:=u32(len(out.positions))
            for k in 0..<4 {
                p:[3]f32
                p[axis]=plane
                p[u]=corner[u]+(k==1 || k==2?cell+reach:-reach)
                p[v]=corner[v]+(k>=2?cell+reach:-reach)
                append(&out.positions,p)
                append(&out.normals,normal)
            }
            // Counter-clockwise seen from outside.
            quad:=side==1?[6]u32{0,1,2,0,2,3}:[6]u32{0,2,1,0,3,2}
            for q in quad {append(&out.indices,first+q)}
        }
    }
    return len(out.indices)>0
}
