package foliage

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:testing"
import render "mirai:engine/render"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"
import pcg "plugins:pcg/runtime"

// A crown of two quads that cross in a box, dense enough to be solid, and a
// lone triangle elsewhere that is not: the crown is the closed surface of the
// solid voxels, inside them by CROWN_INSET.
@(test)
a_crown_is_the_closed_surface_of_the_voxels_dense_with_leaves :: proc(t:^testing.T) {
    positions:=make([dynamic][3]f32)
    indices:=make([dynamic]u32)
    defer delete(positions)
    defer delete(indices)
    leaf :: proc(positions:^[dynamic][3]f32,indices:^[dynamic]u32,a,b,c,d:[3]f32) {
        first:=u32(len(positions))
        append(positions,a,b,c,d)
        append(indices,first,first+1,first+2,first,first+2,first+3)
    }
    // Leaves stacked every 0.1 m fill the box from 0 to 1 along every axis.
    for k in 0..<10 {
        y:=f32(k)*0.1+0.05
        leaf(&positions,&indices,{0,y,0},{1,y,0},{1,y,1},{0,y,1})
    }
    // Far away, one small leaf: a voxel of it is not dense, and the box grows to hold it.
    leaf(&positions,&indices,{7.9,0,7.9},{8,0,7.9},{8,0,8},{7.9,0,8})
    shape:geom.Mesh_Buffer
    geom.mesh_buffer_init(&shape)
    defer geom.mesh_buffer_destroy(&shape)
    if !testing.expect(t,crown_build(positions[:],indices[:],&shape)) {return}
    // The box is 8 m: voxels of 1 m, and the dense one is a single cube of six faces.
    testing.expect_value(t,len(shape.indices),6*6)
    testing.expect_value(t,len(shape.normals),len(shape.positions))
    inset:=CROWN_INSET
    for p,i in shape.positions {
        n:=shape.normals[i]
        // Each face is inside its voxel by the inset, along its normal.
        along:=linalg.dot(p,n)
        want:=linalg.dot(n,[3]f32{1,1,1})>0?1-inset:-inset
        testing.expectf(t,abs(along-want)<1e-4,"vertex %v of the face along %v",p,n)
    }
    // Triangles face out.
    for i:=0;i<len(shape.indices);i+=3 {
        a,b,c:=shape.positions[shape.indices[i]],shape.positions[shape.indices[i+1]],shape.positions[shape.indices[i+2]]
        testing.expect(t,linalg.dot(linalg.cross(b-a,c-a),shape.normals[shape.indices[i]])>0)
    }
    // Sparse leaves alone make no crown.
    sparse:=[8][3]f32{{0,0,0},{0.1,0,0},{0.1,0,0.1},{0,0,0.1},{7.9,0,7.9},{8,0,7.9},{8,0,8},{7.9,0,8}}
    testing.expect(t,!crown_build(sparse[:],{0,1,2,0,2,3,4,5,6,4,6,7},&shape))
    // Rays meet it as they meet its type: its shadow, and in reflections and
    // indirect light in the mean linear color of the frames it covers.
    tree:=Look{casts_shadow=true}
    testing.expect_value(t,crown_flags(&tree),render.Batch_Flags{.Casts_Shadow,.Rays_Only})
    tree.casts_shadow,tree.ray_visible=false,true
    testing.expect_value(t,crown_flags(&tree),render.Batch_Flags{.Ray_Visible,.Rays_Only})
    // A crown's shadow is whole up to FADE_START of where it is gone, which
    // CROWN_SHADOW_DISTANCE caps even for unbounded or far-culled layers.
    for c in ([][3]f32{{0,1,CROWN_SHADOW_DISTANCE},{1000,1,CROWN_SHADOW_DISTANCE},{120,1,120},{120,0.5,60},{120,2,CROWN_SHADOW_DISTANCE}}) {
        tree.cull_distance=c[0]
        fade,cull:=crown_distances(&tree,c[1])
        testing.expectf(t,cull==c[2] && fade==FADE_START*c[2],"a layer gone at %v m, detail %v: its crown fades from %v to %v m",c[0],c[1],fade,cull)
    }
    frames:=[12]u8{255,0,188,255, 0,0,188,255, 9,9,9,0}
    albedo:=frames_albedo(frames[:])
    testing.expectf(t,abs(albedo.x-0.5)<1e-3 && albedo.y==0 && abs(albedo.z-0.5)<5e-3,"%v",albedo)
}

// A layer casts swaying shadows by its size, not by its wind: one standing
// lower than SHADOW_SWAY_HEIGHT casts at rest however much it sways, one
// over it follows the wind if it sways at all, as far as its farthest point
// moves in the strongest wind; one that casts no shadow, or does not sway, none.
@(test)
a_type_casts_swaying_shadows_by_its_size :: proc(t:^testing.T) {
    cases:=[?]struct{name:string,size,wind:f32,shadow,sways:bool}{
        {"grass",0.5,1,true,false},{"flowers",0.4,16,true,false},{"wheat",1.2,49,true,false},
        {"tall grass of wind 30",0.3,30,true,false},{"bush",1.5,1,true,true},{"hazel",3,1,true,true},
        {"tree",12,1,true,true},{"tree without shadow",12,1,false,false},{"tree without wind",12,0,true,false},
    }
    for c in cases {
        k:=Look{wind=c.wind,casts_shadow=c.shadow,scale={1,1},height={1,1}}
        sway:=shadow_sway(k,c.size,c.size)
        testing.expectf(t,(sway>0)==c.sways,"%s of %v m: its shadow sways %v m",c.name,c.size,sway)
        lean:=sway_amount(k)*WIND_SPEED_MAX
        if c.sways {testing.expectf(t,abs(sway-(c.size*lean+turbulence_reach(lean,c.size)))<1e-4,"%s sways %v m at its tip",c.name,sway)}
    }
}

// What stirs on its own in a plant moves no farther than its lean and its
// height allow, both held to their limits, and the box the views cull a
// layer by holds it on top of its sway.
@(test)
what_stirs_in_a_plant_stays_within_its_reach :: proc(t:^testing.T) {
    cases:=[?]struct{lean,height,reach:f32}{
        {0,1,0},{0.2,0,0},{-1,1,0},{0.2,-1,0},
        {0.2,0.3,SWAY_TURBULENCE*0.2*0.3},
        {0.2,10,SWAY_TURBULENCE*0.2*SWAY_TURBULENCE_HEIGHT},
        {3,0.3,SWAY_TURBULENCE*SWAY_TURBULENCE_LEAN*0.3},
        {3,10,SWAY_TURBULENCE*SWAY_TURBULENCE_LEAN*SWAY_TURBULENCE_HEIGHT},
    }
    for c in cases {testing.expectf(t,abs(turbulence_reach(c.lean,c.height)-c.reach)<1e-6,"a lean of %v rad %v m up stirs %v m",c.lean,c.height,turbulence_reach(c.lean,c.height))}
    grass:=Look{wind=5,flutter=2}
    lean:=WIND_SPEED_MAX*sway_amount(grass)+BEND_LEAN_MAX
    testing.expect(t,abs(hook_reach(grass,0.4)-(0.4*lean+turbulence_reach(lean,0.4)+WIND_SPEED_MAX*flutter_amount(grass)))<1e-5)
    testing.expect(t,hook_reach(grass,0.4)>0.4*lean+WIND_SPEED_MAX*flutter_amount(grass))
}

// Outside the trample field, the linear envelope carried by the batch must
// cover the strongest wind at every cluster height, including flutter alone.
@(test)
the_wind_bound_covers_bend_stir_and_flutter_at_every_height :: proc(t:^testing.T) {
    for wind in ([]f32{0,0.1,1,5,30}) {
        for flutter in ([]f32{0,1,10}) {
            look:=Look{wind=wind,flutter=flutter}
            v:=hook_vertex(look)
            for i in 0..=256 {
                top:=f32(i)/8
                lean:=WIND_SPEED_MAX*sway_amount(look)
                need:=top*lean+turbulence_reach(lean,top)+WIND_SPEED_MAX*flutter_amount(look)
                bound:=top*(WIND_SPEED_MAX*v.x)+v.w
                testing.expectf(t,bound+1e-5>=need,"at %v m, %v needs %v m",top,v,need)
            }
        }
    }
}

// Box counts only. A grid of 20 m trees with 22 m crowns, the wind reaching
// 60 m, and a separate trample field beyond it. A vertical sun reads a
// square of half width 128 m. No occlusion or receiver rejection.
@(test)
only_trees_in_the_trample_field_need_the_full_bend_box :: proc(t:^testing.T) {
    look:=Look{wind=1,flutter=1,casts_shadow=true}
    v:=hook_vertex(look)
    full:=hook_reach(look,20)
    wind:=(20*(WIND_SPEED_MAX*v.x)+v.w)*1.001
    sun:=shadow_sway(look,20,26)
    view:=mm.frustum_from_matrix(mm.perspective(math.PI/3,1.6,0.1,512))
    counts:[2][2]int
    for z in -14..=14 {
        for x in -18..=18 {
            p:=[3]f32{f32(x*14+(z*5)%7),-2,f32(z*14+(x*3)%7)}
            in_field:=max(abs(p.x-84),abs(p.z+84))<=0.501*TRAMPLE_SIDE*TRAMPLE_TEXEL
            reach:=full if in_field else wind if linalg.length(p)<=60*1.001 else 0
            if in_field && !testing.expect(t,reach==full && linalg.length(p)>60) {return}
            for r,k in ([2]f32{full,reach}) {
                box:=mm.Aabb{p-[3]f32{11,0,11}-r,p+[3]f32{11,20,11}+r}
                if mm.frustum_overlaps_aabb(view,box) {counts[k][0]+=1}
                if max(abs(p.x),abs(p.z))<=128+11+min(sun,r) {counts[k][1]+=1}
            }
        }
    }
    testing.expect_value(t,counts,[2][2]int{{392,417},{251,395}})
}

// A layer that is gone at a distance fades out across a band before it,
// never cut whole at once: its own, from its fade distance, when that is
// before its cull distance and kept as it is, else from FADE_START of its
// cull distance. One never gone keeps its fade distance. The mesh of a layer
// without a far form takes it.
@(test)
a_layer_with_no_band_to_fade_across_is_given_one :: proc(t:^testing.T) {
    cases:=[?]struct{fade,cull,start:f32}{
        {100,100,FADE_START*100},{0,100,FADE_START*100},{-5,100,FADE_START*100},{180,100,FADE_START*100},
        {0,0.5,FADE_START*0.5},
        {55,100,55},{99.5,100,99.5},{0.001,100,0.001},{180,200,180},
        {0,0,0},{50,0,50},
    }
    for c in cases {
        testing.expectf(t,fade_start(c.fade,c.cull)==c.start,"fade %v, cull %v: it starts to fade at %v, not %v",c.fade,c.cull,fade_start(c.fade,c.cull),c.start)
        fade,cull:=mesh_distances(Look{fade_distance=c.fade,cull_distance=c.cull},false)
        testing.expectf(t,fade==c.start && cull==c.cull,"fade %v, cull %v: its mesh fades from %v to %v",c.fade,c.cull,fade,cull)
        if c.cull>0 {testing.expectf(t,fade>0 && fade<cull,"fade %v, cull %v: a band from %v to %v",c.fade,c.cull,fade,cull)}
    }
}

// The mesh of a layer with an impostor gives way to it at its distance, and
// is gone a blend past it; one whose impostor would come after it is gone
// has none. A dense cell gives way sooner: its row of the band of the cell.
@(test)
a_layer_with_an_impostor_draws_its_mesh_up_to_its_distance :: proc(t:^testing.T) {
    tree:=Look{scale={0.8,1.2},height={1,1},fade_distance=1500,cull_distance=2000,impostor_distance=100}
    testing.expect(t,type_far(tree))
    fade,cull:=mesh_distances(tree,true)
    testing.expect(t,fade==100 && abs(cull-100*(1+IMPOSTOR_BLEND))<1e-3)
    fade,cull=mesh_distances(tree,false)
    testing.expect(t,fade==1500 && cull==2000)
    tree.impostor_distance=2500
    testing.expect(t,!type_far(tree))
    tree.impostor_distance,tree.cull_distance=100,0
    testing.expect(t,type_far(tree),"a layer never culled keeps its impostor to any distance")
    // Its frames are as sharp as the mesh it replaces, up to IMPOSTOR_FRAME_MAX: a
    // bush of 4 m at 100 m spans 50 pixels, and so does one of 8 m at 200 m; a
    // bush of 1 m, few; a tree of 10 m at 100 m, 125, which the cap cuts.
    tree.scale,tree.height={1,1},{1,1}
    testing.expect_value(t,impostor_frame(tree,4),u32(64))
    testing.expect_value(t,impostor_frame(tree,10),u32(IMPOSTOR_FRAME_MAX))
    tree.impostor_distance=200
    testing.expect_value(t,impostor_frame(tree,8),u32(64))
    testing.expect_value(t,impostor_frame(tree,1),u32(IMPOSTOR_FRAME_MIN))
    testing.expect_value(t,impostor_frame(tree,1000),u32(IMPOSTOR_FRAME_MAX))
    tree.impostor_distance,tree.cull_distance=100,2000
    resident:Foliage_Resident
    defer foliage_resident_free(&resident)
    resident.detail={1,1}
    key:=Kind_Key{{6,6},64}
    append(&resident.kinds,kind_for_test({key=key,holds=1,made=true,color=1,normal=2,surface=3}))
    sparse,full:=impostor_row(&resident,&tree,key,0),impostor_row(&resident,&tree,key,DENSITY_BANDS-1)
    testing.expect(t,sparse.low.w==100 && abs(full.low.w-100*DENSITY_LOD_MIN)<1e-3 && full.high.w<sparse.high.w,"the full cell gives way sooner")
    testing.expect(t,full.far==sparse.far,"and is gone where the sparse one is")
    // Every look of a Foliage has a row for each band, from the base of its slot.
    owner:Resident_Owner
    append(&owner.looks,tree,Look{})
    append(&owner.kinds,key,Kind_Key{})
    owner.slot=1
    append(&resident.owners,owner)
    impostor_rows_build(&resident)
    d:=&resident.impostors
    testing.expect(t,len(d.rows)==2*DENSITY_BANDS && len(d.bases)==2 && d.bases[1]==0)
    testing.expect_value(t,d.rows[DENSITY_BANDS-1].low.w,full.low.w)
    testing.expect_value(t,d.rows[DENSITY_BANDS].frames,[4]u32{})
}

// A cell that changes writes only its block of the impostors: in its room
// while they fit, else in a free block or at the end, and the room of the
// blocks freed at the end goes.
@(test)
a_cell_writes_only_its_block_of_impostors :: proc(t:^testing.T) {
    d:Impostor_Draw
    defer impostor_draw_destroy(&d)
    some :: proc(n:int,x:f32) -> []Impostor_Instance {
        out:=make([]Impostor_Instance,n,context.temp_allocator)
        for &i,k in out {i={position={3000+x,10,f32(k)},row=1<<16 | u32(k)}}
        return out
    }
    a,b,c:u32
    testing.expect(t,impostors_set(&d,&a,some(3,0)) && impostors_set(&d,&b,some(5,1)))
    testing.expect(t,d.count==8 && len(d.instances)==8)
    testing.expect_value(t,d.instances[3].position+d.anchor,[3]f32{3001,10,0})
    clear(&d.writes)
    // Fewer: in its room, the rest of which draws nothing.
    testing.expect(t,impostors_set(&d,&b,some(2,1)))
    testing.expect_value(t,len(d.writes),1)
    testing.expect_value(t,d.writes[0],[2]u32{3,5})
    testing.expect(t,d.instances[5].row==IMPOSTOR_NONE && d.instances[7].row==IMPOSTOR_NONE && d.count==5)
    clear(&d.writes)
    // More than its room: at the end, and the room it leaves draws nothing until another cell takes it.
    testing.expect(t,impostors_set(&d,&a,some(4,2)))
    testing.expect(t,d.blocks[a-1].first==8 && d.instances[0].row==IMPOSTOR_NONE && d.count==6)
    testing.expect(t,impostors_set(&d,&c,some(2,3)))
    testing.expect(t,d.blocks[c-1].first==0 && len(d.instances)==12 && d.count==8)
    // The blocks freed at the end give their room back.
    impostors_free(&d,&a)
    testing.expect(t,a==0 && len(d.instances)==8 && d.count==4)
}

// A deep canopy of sparse leaves, each voxel of it letting through 85% of the
// light that crosses it: its crown lets through as much as its leaves on the
// mean, about 0.85^8 of a column 8 voxels deep, where a crown of the voxels
// whose leaves stop a set share would let all or none through. The same
// leaves build the same crown each time.
@(test)
a_crown_lets_through_what_its_leaves_let_through :: proc(t:^testing.T) {
    positions:=make([dynamic][3]f32)
    indices:=make([dynamic]u32)
    defer delete(positions)
    defer delete(indices)
    // A flat triangle to each corner of the box: it adds no leaf, and the voxels are of 1 m.
    append(&positions,[3]f32{0,0,0},[3]f32{8,8,8})
    append(&indices,0,1,0)
    STOPPED :: f32(0.15)
    side:=math.sqrt(-math.ln(1-STOPPED)/CROWN_SEEN)
    for z in 0..<8 do for y in 0..<8 do for x in 0..<8 {
        c:=[3]f32{f32(x),f32(y),f32(z)}+0.5
        first:=u32(len(positions))
        append(&positions,c+{-side/2,0,-side/2},c+{side/2,0,-side/2},c+{side/2,0,side/2},c+{-side/2,0,side/2})
        append(&indices,first,first+1,first+2,first,first+2,first+3)
    }
    shape,again:geom.Mesh_Buffer
    geom.mesh_buffer_init(&shape)
    geom.mesh_buffer_init(&again)
    defer geom.mesh_buffer_destroy(&shape)
    defer geom.mesh_buffer_destroy(&again)
    if !testing.expect(t,crown_build(positions[:],indices[:],&shape)) {return}
    // The columns seen from above that the crown covers: those with a face up.
    covered:[8][8]bool
    for i:=0;i<len(shape.positions);i+=4 {
        if shape.normals[i].y<0.5 {continue}
        middle:=(shape.positions[i]+shape.positions[i+2])/2
        covered[clamp(int(middle.z),0,7)][clamp(int(middle.x),0,7)]=true
    }
    share:=f32(0)
    for row in covered {for c in row {if c {share+=1.0/64}}}
    want:=1-math.pow(1-STOPPED,8)
    testing.expectf(t,abs(share-want)<0.2,"the crown covers %.2f of the columns, its leaves %.2f",share,want)
    testing.expect(t,crown_build(positions[:],indices[:],&again))
    testing.expect(t,slice.equal(shape.positions[:],again.positions[:]) && slice.equal(shape.indices[:],again.indices[:]),"the same leaves build the same crown")
}

// The crown of a cell of a wood: the crowns of its trees, each a box of 4 m,
// placed and scaled as each instance is, give one crown of the cell that
// covers every tree and has fewer triangles than their crowns together.
@(test)
the_crown_of_a_cell_covers_its_trees_with_fewer_triangles_than_theirs :: proc(t:^testing.T) {
    tree:geom.Mesh_Buffer
    geom.mesh_buffer_init(&tree)
    defer geom.mesh_buffer_destroy(&tree)
    geom.cube_build(&tree,{4,4,4})
    crowns:=[2]Crown_Triangles{{},{tree.positions[:],tree.indices[:]}}
    placed:=make([dynamic]pcg.Placed,context.temp_allocator)
    for z in 0..<10 {
        for x in 0..<10 {
            append(&placed,pcg.Placed{layer=1,position={f32(x)*3+2,4,f32(z)*3+2},rotation=1,scale={1,1,1}})
        }
    }
    // A look without crown triangles adds nothing.
    append(&placed,pcg.Placed{layer=0,position={100,0,100},rotation=1,scale={1,1,1}})
    cell:geom.Mesh_Buffer
    geom.mesh_buffer_init(&cell)
    defer geom.mesh_buffer_destroy(&cell)
    if !testing.expect(t,cell_crown_build(placed[:],crowns[:],&cell)) {return}
    testing.expect(t,len(cell.indices)<100*len(tree.indices),"one crown, coarser than every tree's")
    low,high:=geom.mesh_bounds(cell.positions[:])
    testing.expectf(t,low.x<2 && low.z<2 && high.x>27 && high.z>27 && high.x<40,"it covers the wood and not the type without a crown: %v %v",low,high)
    // A scaled tree is a taller crown.
    tall:=[1]pcg.Placed{{layer=1,position={0,0,0},rotation=1,scale={1,3,1}}}
    if !testing.expect(t,cell_crown_build(tall[:],crowns[:],&cell)) {return}
    low,high=geom.mesh_bounds(cell.positions[:])
    testing.expectf(t,high.y-low.y>2*(high.x-low.x),"%v %v",low,high)
    // Cells share a crown when they are made of the same: the same trees on
    // another ground, or with a layer near enough to draw its mesh, are not.
    wood:=placed[:100]
    key:=crown_key(wood,crowns[:])
    same:=slice.clone(wood,context.temp_allocator)
    testing.expect_value(t,crown_key(same,crowns[:]),key)
    same[7].position.y+=0.5
    testing.expect(t,crown_key(same,crowns[:])!=key,"a ground sculpted under one tree")
    none:=[2]Crown_Triangles{}
    testing.expect(t,crown_key(nil,none[:])!=key,"the layer near: its trees give no crown")
}

// When the renderer forgets its batches and meshes, the cells let go of the
// crowns they share, and those and the far forms are made again: none is
// kept for a cell that no longer traces it.
@(test)
what_the_renderer_forgets_takes_the_crowns_and_far_forms_with_it :: proc(t:^testing.T) {
    resident:Foliage_Resident
    defer foliage_resident_free(&resident)
    crown:=base.Asset_Id{5,5}
    owner:Resident_Owner
    for coord in ([2][2]i32{{0,0},{1,0}}) {append(&owner.cells,Resident_Cell{coord=coord,crown=crown,built=true})}
    append(&owner.kinds,Kind_Key{{6,6},64})
    append(&resident.owners,owner)
    append(&resident.crowns,Shared_Crown{coord={0,0},mesh=crown,users=2})
    append(&resident.kinds,kind_for_test({key={{6,6},64},holds=1,made=true}))
    resident_forget(&resident)
    testing.expect_value(t,len(resident.crowns),0)
    testing.expect_value(t,len(resident.kinds),0)
    testing.expect(t,len(resident.owners[0].cells)==0 && !resident.owners[0].built && len(resident.owners[0].kinds)==0)
}

@(private="file")
kind_for_test :: proc(kind:Resident_Kind) -> ^Resident_Kind {
    made:=new(Resident_Kind,runtime.heap_allocator())
    made^=kind
    return made
}

// The atlas of a far form is at most 512 pixels a side, whatever the plant and
// its distance; its height does not swell the frames of a small plant; and
// once the atlases of all worlds hold IMPOSTOR_BYTES_MAX no new far form is
// made, without the layer waiting for one, while those made stay theirs.
@(test)
impostor_atlases_are_capped_in_size_and_in_total :: proc(t:^testing.T) {
    testing.expect(t,IMPOSTOR_GRID*IMPOSTOR_FRAME_MAX<=512)
    huge:=Look{scale={1,40},height={1,40},impostor_distance=1}
    testing.expect_value(t,impostor_frame(huge,1000),u32(IMPOSTOR_FRAME_MAX))
    // A plant of 0.1 m at 2.5 times across and 2.5 times as tall, its mesh
    // giving way at 5 m: 62 pixels by the scale across, 156 counting the height.
    small:=Look{scale={1,2.5},height={1,2.5},impostor_distance=5}
    testing.expect_value(t,impostor_frame(small,0.1),u32(64))
    small.impostor_distance=10
    testing.expect_value(t,impostor_frame(small,0.1),u32(IMPOSTOR_FRAME_MIN))
    testing.expect_value(t,impostor_atlas_bytes(IMPOSTOR_FRAME_MAX),u64(512*512*4*4))

    store:Foliage_Kinds
    defer foliage_kinds_free(&store)
    a,b:=Foliage_Resident{store=&store},Foliage_Resident{store=&store}
    defer foliage_resident_free(&a)
    defer foliage_resident_free(&b)
    a.kinds_left,b.kinds_left=1000,1000
    fits:=int(IMPOSTOR_BYTES_MAX/impostor_atlas_bytes(IMPOSTOR_FRAME_MAX))
    for i in 0..<fits {
        key:=Kind_Key{{u64(i+1),1},IMPOSTOR_FRAME_MAX}
        testing.expect_value(t,kind_ensure(&a,nil,nil,nil,context.allocator,key,nil,true,nil,{}),i)
    }
    testing.expect_value(t,impostor_resident_bytes(&a),IMPOSTOR_BYTES_MAX)
    over:=Kind_Key{{9999,1},IMPOSTOR_FRAME_MIN}
    testing.expect_value(t,kind_ensure(&a,nil,nil,nil,context.allocator,over,nil,true,nil,{}),KIND_REFUSED)
    testing.expect_value(t,kind_ensure(&b,nil,nil,nil,context.allocator,over,nil,true,nil,{}),KIND_REFUSED)
    testing.expect(t,len(store.kinds)==fits && len(a.kinds)==fits && len(b.kinds)==0 && a.kinds_left==1000-fits,"nothing is made past the cap, nor the budget spent")
    // A far form made is still taken, by this world and by another, which costs no memory more.
    first:=Kind_Key{{1,1},IMPOSTOR_FRAME_MAX}
    testing.expect_value(t,kind_ensure(&a,nil,nil,nil,context.allocator,first,nil,true,nil,{}),0)
    testing.expect_value(t,kind_ensure(&b,nil,nil,nil,context.allocator,first,nil,true,nil,{}),0)
    // One let go makes room again.
    kind_release(&a,len(a.kinds)-1)
    testing.expect(t,kind_ensure(&a,nil,nil,nil,context.allocator,over,nil,true,nil,{})>=0)
}

// A far form is made once for the worlds that show it: the second takes that
// of the first without spending its budget, one that changed is not taken,
// and the last to let go frees it.
@(test)
worlds_share_the_far_forms_of_an_asset :: proc(t:^testing.T) {
    store:Foliage_Kinds
    defer foliage_kinds_free(&store)
    a,b:=Foliage_Resident{store=&store},Foliage_Resident{store=&store}
    key:=Kind_Key{{6,6},64}
    a.kinds_left,b.kinds_left=1,1
    testing.expect_value(t,kind_ensure(&a,nil,nil,nil,context.allocator,key,nil,true,nil,{}),0)
    testing.expect_value(t,kind_ensure(&b,nil,nil,nil,context.allocator,key,nil,true,nil,{}),0)
    testing.expect(t,len(store.kinds)==1 && a.kinds[0]==b.kinds[0] && a.kinds[0].holds==2 && b.kinds_left==1)
    a.kinds[0].stale=true
    testing.expect_value(t,kind_ensure(&b,nil,nil,nil,context.allocator,key,nil,true,nil,{}),1)
    testing.expect_value(t,len(store.kinds),2)
    foliage_resident_free(&a)
    testing.expect_value(t,len(store.kinds),2)
    foliage_resident_free(&b)
    testing.expect_value(t,len(store.kinds),0)
}

// The far form of a layer is not made, nor the budget of the frame spent on
// it, while what its parts show is not settled: its frames are drawn once,
// as they will stay.
@(test)
a_far_form_waits_until_what_its_parts_show_is_settled :: proc(t:^testing.T) {
    resident:Foliage_Resident
    defer foliage_resident_free(&resident)
    key:=Kind_Key{{6,6},64}
    resident.kinds_left=1
    testing.expect_value(t,kind_ensure(&resident,nil,nil,nil,context.allocator,key,nil,false,nil,{}),-1)
    testing.expect(t,len(resident.kinds)==0 && resident.kinds_left==1,"nothing is made and the budget stays")
    testing.expect_value(t,kind_ensure(&resident,nil,nil,nil,context.allocator,key,nil,true,nil,{}),0)
    testing.expect(t,len(resident.kinds)==1 && resident.kinds[0].made)
}
