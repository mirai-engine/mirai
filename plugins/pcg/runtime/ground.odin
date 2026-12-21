package pcg

import "core:math"
import "core:math/linalg"
import "core:slice"
import "mirai:core"
import "mirai:std/base"
import mm "mirai:std/math"

// The ground the points of each Pcg_Graph stand on, in the frame of its
// cells: a tile of heights over each cell it wants (Pcg_Ground_Owner.cells),
// with the weights of the layers of the ground there, read from
// core.Ground_Queries without any physics (ground_read.odin), and where an
// excluding Pcg_Zone keeps points out of it. Each tile it changes raises its
// revision, and the generator builds again the cells whose tile changed.
// Every tile is on the fine grid of its owner near the sources; far from them
// a tile keeps only the samples around the points that may show there
// (sparse), which stand and pass their rules as on a whole tile. A cell
// waiting for its first read has a coarse tile, SAMPLES_MIN a side, until it
// is read. Without a ground in the world the plane y = 0 of the frame is the
// ground. It is the one ground cache of the procedural libraries: foliage
// reads it too.
@(storage)
Pcg_Ground :: struct {
    owners:[dynamic]Ground_Row,
    layers:core.Pool(Ground_Layers),
    tiles:core.Pool(Pcg_Ground_Tile),
    wants:core.Pool(Ground_Want),
    heights:core.Pool(f32),
    weights:core.Pool(Layer_Weights),
    kept:core.Pool(u64),
    keys:core.Pool(u16),
    data:[2]u64,       // Pcg_Data: entries made and loads
    seen:[3]core.Seen, // the tables of Pcg_Graph, World_Transform and Volume
    streamed:u64,      // the revision of the streaming sources
    queue:[dynamic]Pcg_Ground_Task, // tiles to read, the next one last (queue_order)
    unordered:bool,                 // some were asked since the queue was ordered
    spent:int,                      // samples read in the frame so far (GROUND_SAMPLES)
    zones:[dynamic]Zone_Seen,       // where the excluding zones were when the tiles under them were last asked for
    zone_seen:[3]core.Seen,         // the tables of Pcg_Zone, Volume and Spline
}
Pcg_Ground_Owner :: struct {
    using row:^Ground_Row,
    ground:^Pcg_Ground,
}

Ground_Row :: struct {
    entity:core.Entity,
    cell_size:f32,               // m across its cells
    samples:u32,                 // per side of a whole tile; a cell is samples-1 steps across
    revision:u32,                // raised with the revision of any of its tiles
    layer_group,tile_group,cell_group:int,
    cells_revision:u32,          // raised when the set of coordinates changes
    priorities:u32,              // also raised when just the distances change
    frame:mm.Transform,          // of its cells when they were last asked for
    epoch:u64,                   // and of its entry of Pcg_Data
    loads:u32,
    domain:u64,                  // the hash of where its Volume was
}
// A cell an owner wants, and how near the sources came to it, in reaches of its source.
Ground_Want :: struct {
    coord:[2]i32,
    near:f32,
}
Pcg_Ground_Tile :: struct {
    coord:[2]i32,
    revision:u32,
    samples:u32, // per side, zero for the sparse samples named by keys
    keys,heights,weights,kept:int,
    height_range:[2]f32, // local bounds shared by all layers of this tile
}

ground_height_range :: proc "contextless" (heights:[]f32) -> [2]f32 {
    bottom,top:=max(f32),-max(f32)
    for h in heights {
        if h==h {bottom,top=min(bottom,h),max(top,h)}
    }
    if bottom>top {return {}}
    return {bottom,top}
}

// The materials of the four weights of a ground (core.Ground_Hit.layers).
Ground_Layers :: [4]base.Asset_Id
GROUND_LAYERS_MAX :: 256 // Ground_Layers of an owner, which a sample names by a byte

// The weights of the layers of the ground at a sample, adding up to 255, and
// which of the Ground_Layers of its owner they are of: all 0 where it has no
// layers or there is no ground.
Layer_Weights :: struct {
    weights:[4]u8,
    layers:u8,
}

// Of each Ground_Layers of an owner, the bits of the weights whose material a rule names.
Layer_Mask :: [GROUND_LAYERS_MAX]u8

KEPT_SIDE :: 64 // squares per side of a cell where points are kept out or not, as its centre is
KEPT_WORDS :: KEPT_SIDE*KEPT_SIDE/64
NO_GROUND :: f32(0h7fc00000)

// The ground under a cell, in the frame of its owner: heights on a grid of
// samples by samples points over the cell, x first, NaN where there is none,
// and the weights of the layers of the ground at each; where excluding zones
// keep points out (KEPT_SIDE squares per side, a bit each). absent: none is
// known (not read yet, or no ground there), and nothing stands there. With
// keys it holds only the samples keys names (in order), and where one of the
// four around a point is not held the point has no ground.
Pcg_Ground_Cell :: struct {
    cell_size:f32,
    samples:int,
    heights:[]f32,
    weights:[]Layer_Weights,
    layers:[]Ground_Layers,
    kept:[]u64,
    keys:[]u16,
    absent:bool,
}

// The cells whose ground someone needs fine before it shows points there:
// the editor asks for those under its brush. pcg_ground takes them.
@(storage,queue)
Pcg_Ground_Requests :: struct {cells:core.Queue(Ground_Request)}
Ground_Request :: struct {entity:core.Entity,coord:[2]i32}

ground_request :: proc(requests:^Pcg_Ground_Requests,entity:core.Entity,coord:[2]i32) {
    for held in requests.cells.items {if held.entity==entity && held.coord==coord {return}}
    core.offer(&requests.cells,Ground_Request{entity,coord})
}

ground_tiles :: #force_inline proc "contextless" (owner:Pcg_Ground_Owner) -> []Pcg_Ground_Tile {
    return core.pool_items(&owner.ground.tiles,owner.tile_group)
}

ground_wanted :: #force_inline proc "contextless" (owner:Pcg_Ground_Owner) -> []Ground_Want {
    return core.pool_items(&owner.ground.wants,owner.cell_group)
}

// Logical bytes of the owner's tiles, including sparse samples.
ground_owner_bytes :: proc "contextless" (owner:Pcg_Ground_Owner) -> (bytes:int) {
    g:=owner.ground
    bytes=size_of(Ground_Row)+len(ground_wanted(owner))*size_of(Ground_Want)+
        len(core.pool_items(&g.layers,owner.layer_group))*size_of(Ground_Layers)
    for tile in ground_tiles(owner) {
        bytes+=size_of(Pcg_Ground_Tile)+len(core.pool_items(&g.keys,tile.keys))*size_of(u16)+
            len(core.pool_items(&g.heights,tile.heights))*(size_of(f32)+size_of(Layer_Weights))+KEPT_WORDS*size_of(u64)
    }
    return
}

ground_bytes :: proc "contextless" (g:^Pcg_Ground) -> int {
    if g==nil {return 0}
    room :: proc "contextless" (p:^core.Pool($T)) -> int {
        return cap(p.values)*size_of(T)+cap(p.groups)*size_of(core.Pool_Group)
    }
    return size_of(Pcg_Ground)+cap(g.owners)*size_of(Ground_Row)+cap(g.queue)*size_of(Pcg_Ground_Task)+
        cap(g.zones)*size_of(Zone_Seen)+room(&g.layers)+room(&g.tiles)+room(&g.wants)+
        room(&g.heights)+room(&g.weights)+room(&g.kept)+room(&g.keys)
}

ground_owner :: proc "contextless" (g:^Pcg_Ground,entity:core.Entity) -> Pcg_Ground_Owner {
    if g!=nil {for &row in g.owners {if row.entity==entity {return {&row,g}}}}
    return {}
}

ground_tile_find :: proc "contextless" (owner:Pcg_Ground_Owner,coord:[2]i32) -> int {
    if owner.row==nil {return -1}
    tiles:=ground_tiles(owner)
    at:=coord_lower(tiles,coord)
    return at<len(tiles) && tiles[at].coord==coord?at:-1
}

ground_wants :: proc "contextless" (owner:Pcg_Ground_Owner,coord:[2]i32) -> (near:f32,wanted:bool) {
    cells:=ground_wanted(owner)
    at:=coord_lower(cells,coord)
    if at<len(cells) && cells[at].coord==coord {return cells[at].near,true}
    return
}

ground_cell :: proc "contextless" (owner:Pcg_Ground_Owner,coord:[2]i32) -> (ground:Pcg_Ground_Cell,revision:u32) {
    at:=ground_tile_find(owner,coord)
    if at<0 {return {absent=true},0}
    tile:=ground_tiles(owner)[at]
    g:=owner.ground
    n:=tile.samples if tile.samples!=0 else owner.samples
    if n<2 {return {absent=true},0}
    return Pcg_Ground_Cell{cell_size=owner.cell_size,samples=int(n),
        heights=core.pool_items(&g.heights,tile.heights),weights=core.pool_items(&g.weights,tile.weights),
        layers=core.pool_items(&g.layers,owner.layer_group),kept=core.pool_items(&g.kept,tile.kept),
        keys=core.pool_items(&g.keys,tile.keys)},tile.revision
}

ground_tile_samples :: proc "contextless" (owner:Pcg_Ground_Owner,coord:[2]i32) -> u32 {
    at:=ground_tile_find(owner,coord)
    if at<0 {return 0}
    n:=ground_tiles(owner)[at].samples
    return n if n!=0 else owner.samples
}

ground_tile_sparse :: proc "contextless" (owner:Pcg_Ground_Owner,coord:[2]i32) -> bool {
    at:=ground_tile_find(owner,coord)
    return at>=0 && ground_tiles(owner)[at].samples==0
}

// The four samples of a grid of samples a side around x and z from the
// corner of its cell, x first, and how far the point is between them; past
// the border, as at the nearest point of it.
ground_around :: proc "contextless" (cell_size:f32,samples:int,x,z:f32) -> (corners:[4]int,fu,fv:f32) {
    step:=cell_size/f32(samples-1)
    u,v:=clamp(x/step,0,f32(samples-1)),clamp(z/step,0,f32(samples-1))
    if u!=u {u=0}
    if v!=v {v=0}
    c,r:=min(int(u),samples-2),min(int(v),samples-2)
    return {r*samples+c,r*samples+c+1,(r+1)*samples+c,(r+1)*samples+c+1},u-f32(c),v-f32(r)
}

// Where the ground keeps the four samples around x and z; false when it does not keep one.
@(private)
ground_held :: proc "contextless" (g:Pcg_Ground_Cell,x,z:f32) -> (at:[4]int,fu,fv:f32,ok:bool) {
    at,fu,fv=ground_around(g.cell_size,g.samples,x,z)
    if len(g.keys)==0 {return at,fu,fv,len(g.heights)>=g.samples*g.samples}
    for &k in at {
        low,high:=0,len(g.keys)
        for low<high {mid:=(low+high)/2;if int(g.keys[mid])<k {low=mid+1} else {high=mid}}
        if low==len(g.keys) || int(g.keys[low])!=k || low>=len(g.heights) {return}
        k=low
    }
    return at,fu,fv,true
}

// The height and normal of the ground at x and z from the corner of its
// cell, between the four samples around it; false where one has no ground.
ground_at :: proc "contextless" (g:Pcg_Ground_Cell,x,z:f32) -> (height:f32,normal:[3]f32,ok:bool) {
    if g.samples<2 || g.absent {return}
    step:=g.cell_size/f32(g.samples-1)
    at,fu,fv,held:=ground_held(g,x,z)
    if !held {return}
    a,b,d,e:=g.heights[at[0]],g.heights[at[1]],g.heights[at[2]],g.heights[at[3]]
    if a-a!=0 || b-b!=0 || d-d!=0 || e-e!=0 {return}
    height=a+(b-a)*fu+(d-a)*fv+(a-b-d+e)*fu*fv
    dx:=((b-a)+(a-b-d+e)*fv)/step
    dz:=((d-a)+(a-b-d+e)*fu)/step
    normal=linalg.normalize([3]f32{-dx,1,-dz})
    return height,normal,true
}

// Of each Ground_Layers of an owner, the bits of the weights of the materials a rule names.
layer_mask :: proc "contextless" (r:Pcg_Ground_Rule,layers:[]Ground_Layers) -> (mask:Layer_Mask) {
    for set,k in layers[:min(len(layers),GROUND_LAYERS_MAX)] {
        for material,i in set {
            if material=={} {continue}
            for named in r.layers {if named==material {mask[k]|=1<<u8(i)}}
        }
    }
    return
}

// The weight of the layers of a mask at x and z from the corner of its cell,
// from 0 to 1, between the four samples around it; false where they are not
// known or one has no layers.
ground_layer_weight :: proc "contextless" (g:Pcg_Ground_Cell,mask:^Layer_Mask,x,z:f32) -> (weight:f32,ok:bool) {
    if g.samples<2 || len(g.weights)<(len(g.keys)>0?len(g.keys):g.samples*g.samples) {return}
    at,fu,fv,held:=ground_held(g,x,z)
    if !held {return}
    corners:=[4]Layer_Weights{g.weights[at[0]],g.weights[at[1]],g.weights[at[2]],g.weights[at[3]]}
    share:=[4]f32{(1-fu)*(1-fv),fu*(1-fv),(1-fu)*fv,fu*fv}
    for corner,k in corners {
        w:=corner.weights
        if int(w[0])+int(w[1])+int(w[2])+int(w[3])==0 {return}
        bits:=mask[corner.layers]
        named:=0
        for i in 0..<4 {if bits&(1<<u8(i))!=0 {named+=int(w[i])}}
        weight+=share[k]*f32(named)/255
    }
    return weight,true
}

// Whether points are kept out at x and z from the corner of its cell; past
// its border, as the nearest square inside it is.
ground_kept_out :: proc "contextless" (g:Pcg_Ground_Cell,x,z:f32) -> bool {
    if len(g.kept)<KEPT_WORDS || !(g.cell_size>0) {return false}
    step:=g.cell_size/KEPT_SIDE
    u,v:=x/step,z/step
    if u!=u {u=0}
    if v!=v {v=0}
    k:=int(clamp(v,0,KEPT_SIDE-1))*KEPT_SIDE+int(clamp(u,0,KEPT_SIDE-1))
    return g.kept[k>>6]>>(uint(k)&63)&1!=0
}

// The cell a point of the frame is in, and where it is from its corner.
cell_of :: proc "contextless" (cell_size:f32,position:[2]f32) -> (coord:[2]i32,local:[2]f32) {
    for axis in 0..<2 {
        v:=position[axis]/cell_size
        if !(abs(v)<f32(COORD_MAX+1)) {continue}
        c:=i32(math.floor(v))
        local[axis]=position[axis]-f32(c)*cell_size
        // What rounds to the far side belongs to the cell after.
        if local[axis]>=cell_size {c+=1;local[axis]-=cell_size}
        if local[axis]<0 {local[axis]=0}
        coord[axis]=c
    }
    return
}

cell_corner :: proc "contextless" (cell_size:f32,coord:[2]i32) -> [3]f32 {return {f32(coord.x)*cell_size,0,f32(coord.y)*cell_size}}

// The index of a Ground_Layers in those of an owner, added when it is not
// there; false when the owner has GROUND_LAYERS_MAX or no memory for more.
@(private)
ground_layers_index :: proc(owner:Pcg_Ground_Owner,layers:Ground_Layers) -> (index:u8,ok:bool) {
    group:=&owner.ground.layers
    sets:=core.pool_items(group,owner.layer_group)
    for held,i in sets {if held==layers {return u8(i),true}}
    if len(sets)>=GROUND_LAYERS_MAX || !core.pool_append(group,&owner.layer_group,layers) {return}
    return u8(len(sets)),true
}

@(private)
tile_samples_free :: proc(g:^Pcg_Ground,tile:^Pcg_Ground_Tile) {
    core.pool_resize(&g.keys,&tile.keys,0)
    core.pool_resize(&g.heights,&tile.heights,0)
    core.pool_resize(&g.weights,&tile.weights,0)
    core.pool_resize(&g.kept,&tile.kept,0)
}

// Stage a change of resolution before releasing the samples of the old tile.
@(private)
ground_tile :: proc(owner:Pcg_Ground_Owner,coord:[2]i32,samples:u32,count:int) -> ^Pcg_Ground_Tile {
    g:=owner.ground
    tiles:=ground_tiles(owner)
    at:=coord_lower(tiles,coord)
    found:=at<len(tiles) && tiles[at].coord==coord
    if found && tiles[at].samples==samples && len(core.pool_items(&g.heights,tiles[at].heights))==count {
        return &tiles[at]
    }
    made:=Pcg_Ground_Tile{coord=coord,samples=samples}
    if !core.pool_resize(&g.heights,&made.heights,count) ||
        !core.pool_resize(&g.weights,&made.weights,count) ||
        !core.pool_resize(&g.kept,&made.kept,KEPT_WORDS) ||
        samples==0 && !core.pool_resize(&g.keys,&made.keys,count) ||
        !found && !core.pool_resize(&g.tiles,&owner.tile_group,len(tiles)+1) {
        tile_samples_free(g,&made)
        return nil
    }
    if found {tile_samples_free(g,&tiles[at])}
    else {
        tiles=ground_tiles(owner)
        copy(tiles[at+1:],tiles[at:])
    }
    tiles[at]=made
    return &tiles[at]
}

@(private)
ground_tile_remove :: proc(owner:Pcg_Ground_Owner,at:int) {
    tiles:=ground_tiles(owner)
    tile_samples_free(owner.ground,&tiles[at])
    copy(tiles[at:],tiles[at+1:])
    core.pool_resize(&owner.ground.tiles,&owner.tile_group,len(tiles)-1)
    owner.revision+=1
}

@(private)
ground_owner_reset :: proc(owner:Pcg_Ground_Owner,samples:u32,cell_size:f32) {
    tiles:=ground_tiles(owner)
    if len(tiles)>0 {owner.revision+=1}
    for i:=len(tiles)-1;i>=0;i-=1 {tile_samples_free(owner.ground,&tiles[i])}
    core.pool_resize(&owner.ground.tiles,&owner.tile_group,0)
    core.pool_resize(&owner.ground.layers,&owner.layer_group,0)
    owner.samples,owner.cell_size=samples,cell_size
}

pcg_ground_destroy :: proc(g:^Pcg_Ground) {
    core.value_free(g,type_info_of(Pcg_Ground))
    g^={}
}

@(private)
same_heights :: proc "contextless" (a,b:[]f32) -> bool {
    if len(a)!=len(b) {return false}
    for value,i in a {
        other:=b[i]
        if value!=other && !(value-value!=0 && other-other!=0) {return false}
    }
    return true
}
