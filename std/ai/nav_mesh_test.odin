package ai

import "core:math/linalg"
import "core:mem"
import "core:testing"
import math "mirai:std/math"

TEST_TILE :: f32(4)

// A tile of unit squares (two triangles each) over the walkable cells of a
// width x height grid starting at the corner of the tile, at height y (or the
// heights of the grid points).
cell_tile :: proc(t:^testing.T,coord:[2]i32,width,height:int,walkable:[]bool={},y:f32=0,heights:[]f32={},area:=NAV_AREA_WALKABLE,size:=TEST_TILE) -> Nav_Tile_Data {
    vertices:[dynamic]math.Vec3
    defer delete(vertices)
    origin:=math.Vec3{f32(coord.x)*size,0,f32(coord.y)*size}
    for z in 0..=height {
        for x in 0..=width {
            h:=y
            if len(heights)>0 {h=heights[z*(width+1)+x]}
            append(&vertices,origin+math.Vec3{f32(x),h,f32(z)})
        }
    }
    indices:[dynamic]u32
    defer delete(indices)
    at :: proc(width,x,z:int) -> u32 {return u32(z*(width+1)+x)}
    for z in 0..<height {
        for x in 0..<width {
            if len(walkable)>0 && !walkable[z*width+x] {continue}
            a,b,c,d:=at(width,x,z),at(width,x+1,z),at(width,x+1,z+1),at(width,x,z+1)
            append(&indices,a,b,c,a,c,d)
        }
    }
    rect:=math.Aabb{origin+{0,-1e6,0},origin+{size,1e6,size}}
    data,ok:=nav_tile_from_triangles(coord,rect,vertices[:],indices[:],area)
    testing.expect(t,ok)
    return data
}

test_mesh :: proc(t:^testing.T,mesh:^Nav_Mesh,tiles:=16,links:=16) {
    testing.expect(t,nav_mesh_init(mesh,{tile_width=TEST_TILE,climb=0.3,max_tiles=tiles,max_links=links}))
}

@(private,deferred_out=nav_query_destroy)
test_query :: proc(t:^testing.T,q:^Nav_Query,nodes:int,loc:=#caller_location) -> ^Nav_Query {
    if !nav_query_init(q,nodes) {testing.fail_now(t,"No navigation query",loc)}
    return q
}

test_filter :: proc() -> Nav_Filter {return {can=NAV_CAN_ALL}}

free_connections :: proc(mesh:^Nav_Mesh) -> int {
    count:=0
    for at:=mesh.free_connection;at!=0;at=mesh.connections[at-1].next {count+=1}
    return count
}

nearest :: proc(t:^testing.T,mesh:^Nav_Mesh,p:math.Vec3) -> Nav_Ref {
    ref,_,ok:=nav_find_nearest_any(mesh,p,{0.5,1,0.5})
    testing.expect(t,ok)
    return ref
}

@(test)
joined_tiles_invalidate_paths_and_references_on_removal_or_replacement :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    test_mesh(t,&mesh)
    defer nav_mesh_destroy(&mesh)
    free:=free_connections(&mesh)
    testing.expect(t,nav_mesh_add_tile(&mesh,cell_tile(t,{0,0},4,4)))
    testing.expect(t,nav_mesh_add_tile(&mesh,cell_tile(t,{1,0},4,4)))
    testing.expect(t,free_connections(&mesh)<free)
    q:Nav_Query
    test_query(t,&q,256)
    filter:=test_filter()
    a,b:=math.Vec3{0.5,0,2},math.Vec3{7.5,0,2}
    path:[64]Nav_Ref
    count,status,partial:=nav_find_path(&q,&mesh,nearest(t,&mesh,a),nearest(t,&mesh,b),a,b,&filter,path[:])
    testing.expect(t,status==.Found && !partial && count>=2)
    testing.expect(t,nav_ref_slot(path[0])!=nav_ref_slot(path[count-1]))
    testing.expect(t,abs(search_cost(&q.search)-7)<1e-3)
    corners:[16]Nav_Corner
    n,complete:=nav_straight_path(&mesh,a,b,path[:count],corners[:])
    testing.expect(t,complete && n==2 && .Start in corners[0].flags && .End in corners[1].flags)
    testing.expect(t,nav_mesh_remove_tile(&mesh,{1,0}))
    testing.expect_value(t,free_connections(&mesh),free)
    testing.expect(t,!nav_ref_valid(&mesh,path[count-1]))
    _,_,found:=nav_find_nearest_any(&mesh,b,{0.5,1,0.5})
    testing.expect(t,!found)
    // The straight path through the part that is gone ends on the last polygon left, without the end.
    n,complete=nav_straight_path(&mesh,a,b,path[:count],corners[:])
    testing.expect(t,!complete && n==2 && corners[1].flags=={} && abs(corners[1].position.x-4)<1e-3)
    // Replacing the remaining tile invalidates the start of the same path.
    old:=path[0]
    testing.expect(t,nav_ref_valid(&mesh,old))
    revision:=mesh.revision
    testing.expect(t,nav_mesh_add_tile(&mesh,cell_tile(t,{0,0},4,4)))
    testing.expect(t,!nav_ref_valid(&mesh,old))
    testing.expect(t,nav_ref_valid(&mesh,nearest(t,&mesh,{1,0,1})))
    testing.expect(t,mesh.revision>revision)
}

@(test)
a_path_goes_around_a_wall_and_turns_at_its_corners :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    testing.expect(t,nav_mesh_init(&mesh,{tile_width=8,climb=0.3,max_tiles=4}))
    defer nav_mesh_destroy(&mesh)
    walkable:[64]bool
    for &w,i in walkable {w=!(i%8==4 && i/8<6)}
    testing.expect(t,nav_mesh_add_tile(&mesh,cell_tile(t,{0,0},8,8,walkable[:],size=8)))
    q:Nav_Query
    test_query(t,&q,256)
    filter:=test_filter()
    a,b:=math.Vec3{1.5,0,1.5},math.Vec3{6.5,0,1.5}
    path:[128]Nav_Ref
    count,status,_:=nav_find_path(&q,&mesh,nearest(t,&mesh,a),nearest(t,&mesh,b),a,b,&filter,path[:])
    testing.expect_value(t,status,Search_Status.Found)
    corners:[16]Nav_Corner
    n,complete:=nav_straight_path(&mesh,a,b,path[:count],corners[:])
    // A* picks a channel by where it enters each polygon, which may not hold
    // the shortest line: the path is near the shortest, around the same corners.
    testing.expect(t,complete && n>=4)
    length:f32
    around:=0
    for i in 1..<n {
        length+=linalg.distance(corners[i].position,corners[i-1].position)
        if linalg.distance(corners[i].position,math.Vec3{4,0,6})<1e-4 || linalg.distance(corners[i].position,math.Vec3{5,0,6})<1e-4 {around+=1}
    }
    shortest:=linalg.distance(a,math.Vec3{4,0,6})+1+linalg.distance(math.Vec3{5,0,6},b)
    testing.expect(t,around==2 && length>=shortest-1e-3 && length<shortest*1.02)
}

// Two platforms of one tile with a gap between x=3 and x=5, the second 1.5 m higher.
gap_mesh :: proc(t:^testing.T,mesh:^Nav_Mesh) {
    testing.expect(t,nav_mesh_init(mesh,{tile_width=8,climb=0.3,max_tiles=4,max_links=8}))
    heights:[9*3]f32
    for &h,i in heights {h=1.5 if i%9>=5 else 0}
    walkable:[16]bool
    for &w,i in walkable {w=i%8<3 || i%8>=5}
    testing.expect(t,nav_mesh_add_tile(mesh,cell_tile(t,{0,0},8,2,walkable[:],heights=heights[:],size=8)))
}

@(test)
a_link_joins_two_platforms_only_for_agents_that_can_cross_it :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    gap_mesh(t,&mesh)
    defer nav_mesh_destroy(&mesh)
    link:=nav_mesh_add_link(&mesh,{start={2.9,0,1},end={5.1,1.5,1},radius=0.3,kind=1,area=NAV_AREA_WALKABLE,need={up=1.5,across=2.2}})
    testing.expect(t,link!=0)
    q:Nav_Query
    test_query(t,&q,256)
    a,b:=math.Vec3{0.5,0,1},math.Vec3{7.5,1.5,1}
    from,to:=nearest(t,&mesh,a),nearest(t,&mesh,b)
    path:[64]Nav_Ref
    weak:=Nav_Filter{can={up=1,across=3}}
    count,status,partial:=nav_find_path(&q,&mesh,from,to,a,b,&weak,path[:])
    testing.expect(t,status==.No_Path && partial && count>=1)
    able:=Nav_Filter{can={up=2,across=3}}
    count,status,partial=nav_find_path(&q,&mesh,from,to,a,b,&able,path[:])
    testing.expect(t,status==.Found && !partial)
    corners:[16]Nav_Corner
    n,complete:=nav_straight_path(&mesh,a,b,path[:count],corners[:])
    testing.expect(t,complete && n==3)
    testing.expect(t,.Link in corners[1].flags && corners[1].ref==link)
    testing.expect(t,linalg.distance(corners[1].position,math.Vec3{2.9,0,1})<1e-3)
    // One way: no path back.
    count,status,partial=nav_find_path(&q,&mesh,to,from,b,a,&able,path[:])
    testing.expect(t,status==.No_Path)
}

@(test)
a_path_result_reports_complete_partial_and_insufficient_output :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    gap_mesh(t,&mesh)
    defer nav_mesh_destroy(&mesh)
    q,small:Nav_Query
    test_query(t,&q,256)
    testing.expect(t,nav_query_init(&small,1))
    defer nav_query_destroy(&small)
    a,b:=math.Vec3{0.5,0,1},math.Vec3{7.5,1.5,1}
    from,to:=nearest(t,&mesh,a),nearest(t,&mesh,b)
    filter:=test_filter()
    path:[64]Nav_Ref
    count,status,partial:=nav_find_path(&small,&mesh,from,to,a,b,&filter,path[:])
    testing.expect(t,status==.Open_Full && partial && count==1 && path[0]==from)
    count,status,partial=nav_find_path(&q,&mesh,from,to,a,b,&filter,path[:])
    testing.expect(t,status==.No_Path && partial && count>0 && path[count-1]!=to)
    count,status,partial=nav_path_finish(&q,path[:0])
    testing.expect(t,status==.Output_Full && !partial && count==0)
    link:=nav_mesh_add_link(&mesh,{start={2.9,0,1},end={5.1,1.5,1},radius=0.3,
        area=NAV_AREA_WALKABLE},enabled=false)
    testing.expect(t,link!=0)
    count,status,partial=nav_find_path(&q,&mesh,from,to,a,b,&filter,path[:])
    testing.expect(t,status==.No_Path && partial && count>0)
    testing.expect(t,nav_mesh_link_set_enabled(&mesh,link,true))
    count,status,partial=nav_find_path(&q,&mesh,from,to,a,b,&filter,path[:])
    testing.expect(t,status==.Found && !partial && count>0 && path[count-1]==to)
    count,status,partial=nav_path_finish(&q,path[:1])
    testing.expect(t,status==.Output_Full && !partial && count==0)
}

@(test)
a_two_way_link_is_crossed_back :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    gap_mesh(t,&mesh)
    defer nav_mesh_destroy(&mesh)
    link:=nav_mesh_add_link(&mesh,{start={2.9,0,1},end={5.1,1.5,1},radius=0.3,two_way=true,area=NAV_AREA_WALKABLE})
    q:Nav_Query
    test_query(t,&q,256)
    a,b:=math.Vec3{0.5,0,1},math.Vec3{7.5,1.5,1}
    filter:=test_filter()
    path:[64]Nav_Ref
    count,status,_:=nav_find_path(&q,&mesh,nearest(t,&mesh,b),nearest(t,&mesh,a),b,a,&filter,path[:])
    testing.expect_value(t,status,Search_Status.Found)
    crossed:=false
    for ref in path[:count] {if nav_ref_is_link(ref) {crossed=nav_ref_reverse(ref) && nav_ref_flip(ref)==link}}
    testing.expect(t,crossed)
    testing.expect(t,nav_mesh_remove_link(&mesh,link))
    _,status,_=nav_find_path(&q,&mesh,nearest(t,&mesh,b),nearest(t,&mesh,a),b,a,&filter,path[:])
    testing.expect_value(t,status,Search_Status.No_Path)
}

@(test)
a_link_rests_when_its_tiles_arrive_and_lifts_when_they_leave :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    test_mesh(t,&mesh)
    defer nav_mesh_destroy(&mesh)
    testing.expect(t,nav_mesh_add_tile(&mesh,cell_tile(t,{0,0},4,4)))
    ref:=nav_mesh_add_link(&mesh,{start={3.5,0,2},end={10,0,2},radius=0.5,area=NAV_AREA_WALKABLE,owner=7})
    link:=nav_link_of(&mesh,ref)
    testing.expect(t,link!=nil && link.start_poly!=0 && link.end_poly==0)
    testing.expect(t,nav_mesh_add_tile(&mesh,cell_tile(t,{2,0},4,4)))
    testing.expect(t,link.start_poly!=0 && link.end_poly!=0)
    testing.expect(t,abs(link.end_point.x-10)<1e-4)
    testing.expect(t,nav_mesh_remove_tile(&mesh,{2,0}))
    testing.expect(t,link.start_poly==0 && link.end_poly==0)
    testing.expect_value(t,nav_mesh_remove_links_of(&mesh,7),1)
    testing.expect(t,nav_link_of(&mesh,ref)==nil)
}

@(test)
tiles_and_owners_find_their_links_in_a_full_mesh :: proc(t:^testing.T) {
    CAPACITY :: 4096
    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    mesh:Nav_Mesh
    ok:=nav_mesh_init(&mesh,{tile_width=4,climb=0.3,max_tiles=4,max_links=CAPACITY,
        allocator=mem.tracking_allocator(&tracking)})
    if !testing.expect(t,ok) {return}
    defer nav_mesh_destroy(&mesh)
    allocations:=tracking.total_allocation_count
    distant:Nav_Ref
    for i in 0..<CAPACITY-3 {
        p:=math.Vec3{f32(i*4+400),0,1}
        distant=nav_mesh_add_link(&mesh,{start=p,end=p,owner=u64(i+1),area=NAV_AREA_WALKABLE})
        if !testing.expect(t,distant!=0) {return}
    }
    desc:=Nav_Link_Desc{start={4.1,0,2},end={10,0,2},radius=0.5,area=NAV_AREA_WALKABLE}
    first:=nav_mesh_add_link(&mesh,desc)
    removed:=nav_mesh_add_link(&mesh,desc)
    last:=nav_mesh_add_link(&mesh,desc)
    if !testing.expect(t,first!=0 && removed!=0 && last!=0) {return}
    testing.expect(t,nav_mesh_add_link(&mesh,desc)==0)
    testing.expect(t,nav_mesh_remove_link(&mesh,removed))
    same_tile:=nav_mesh_add_link(&mesh,{start={1,0,1},end={2,0,1},owner=9,
        two_way=true,area=NAV_AREA_WALKABLE})
    if !testing.expect(t,same_tile!=0 && same_tile!=removed) {return}

    testing.expect(t,nav_mesh_add_tile(&mesh,cell_tile(t,{0,0},4,4)))
    link:=nav_link_of(&mesh,first)
    if !testing.expect(t,link!=nil && link.start_poly!=0 && link.end_poly==0) {return}
    testing.expect(t,nav_mesh_add_tile(&mesh,cell_tile(t,{2,0},4,4)))
    occupied:=free_connections(&mesh)
    testing.expect(t,link.start_poly!=0 && link.end_poly!=0)
    for _ in 0..<3 {
        testing.expect(t,nav_mesh_remove_tile(&mesh,{0,0}))
        testing.expect(t,link.start_poly==0 && link.end_poly==0)
        testing.expect(t,nav_mesh_add_tile(&mesh,cell_tile(t,{0,0},4,4)))
        testing.expect(t,link.start_poly!=0 && link.end_poly!=0)
        testing.expect_value(t,free_connections(&mesh),occupied)
    }
    testing.expect_value(t,nav_mesh_remove_links_of(&mesh,0),2)
    testing.expect(t,nav_link_of(&mesh,first)==nil && nav_link_of(&mesh,last)==nil)
    testing.expect(t,nav_link_of(&mesh,same_tile)!=nil && nav_link_of(&mesh,distant)!=nil)
    testing.expect_value(t,nav_mesh_remove_links_of(&mesh,9),2)
    testing.expect(t,nav_link_of(&mesh,same_tile)==nil)
    testing.expect_value(t,free_connections(&mesh),len(mesh.connections))
    testing.expect_value(t,tracking.total_allocation_count,allocations)
}

@(test)
a_search_in_slices_finds_the_path_of_a_whole_one :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    test_mesh(t,&mesh)
    defer nav_mesh_destroy(&mesh)
    for x in 0..<3 {testing.expect(t,nav_mesh_add_tile(&mesh,cell_tile(t,{i32(x),0},4,4)))}
    q:Nav_Query
    test_query(t,&q,512)
    filter:=test_filter()
    a,b:=math.Vec3{0.2,0,0.3},math.Vec3{11.6,0,3.5}
    whole:[128]Nav_Ref
    count,status,_:=nav_find_path(&q,&mesh,nearest(t,&mesh,a),nearest(t,&mesh,b),a,b,&filter,whole[:])
    testing.expect_value(t,status,Search_Status.Found)
    cost:=search_cost(&q.search)
    status=nav_path_begin(&q,&mesh,nearest(t,&mesh,a),nearest(t,&mesh,b),a,b,&filter)
    slices:=0
    for status==.Running {status=nav_path_step(&q,4);slices+=1}
    sliced:[128]Nav_Ref
    n,final,_:=nav_path_finish(&q,sliced[:])
    testing.expect(t,final==.Found && n==count && slices>2)
    testing.expect(t,abs(search_cost(&q.search)-cost)<1e-4)
    for i in 0..<n {testing.expect(t,sliced[i]==whole[i])}
}

@(test)
area_costs_and_exclusions_change_the_path :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    testing.expect(t,nav_mesh_init(&mesh,{tile_width=8,climb=0.3,max_tiles=4}))
    defer nav_mesh_destroy(&mesh)
    // A band of area 2 across the middle with a gap of plain ground at the top.
    mixed:=cell_tile(t,{0,0},8,8,size=8)
    for &p,i in mixed.polys {
        cell:=i/2
        if cell%8==4 && cell/8<6 {p.area=2}
    }
    testing.expect(t,nav_mesh_add_tile(&mesh,mixed))
    q:Nav_Query
    test_query(t,&q,512)
    a,b:=math.Vec3{1.5,0,1.5},math.Vec3{6.5,0,1.5}
    path:[128]Nav_Ref
    filter:=test_filter()
    _,status,_:=nav_find_path(&q,&mesh,nearest(t,&mesh,a),nearest(t,&mesh,b),a,b,&filter,path[:])
    testing.expect(t,status==.Found && abs(search_cost(&q.search)-5)<1e-3)
    filter.costs[2]=10
    _,status,_=nav_find_path(&q,&mesh,nearest(t,&mesh,a),nearest(t,&mesh,b),a,b,&filter,path[:])
    testing.expect(t,status==.Found && search_cost(&q.search)>9 && search_cost(&q.search)<20)
    filter.costs[2]=0
    filter.excluded=1<<2
    _,status,_=nav_find_path(&q,&mesh,nearest(t,&mesh,a),nearest(t,&mesh,b),a,b,&filter,path[:])
    testing.expect(t,status==.Found && search_cost(&q.search)>9)
}

@(test)
one_search_measures_the_ways_to_many_ends_as_path_searches_do :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    testing.expect(t,nav_mesh_init(&mesh,{tile_width=8,climb=0.3,max_tiles=4}))
    defer nav_mesh_destroy(&mesh)
    // A band of dear ground across the middle, open at the top, and a hole at its foot.
    walkable:[64]bool
    for &w,i in walkable {w=i!=2}
    mixed:=cell_tile(t,{0,0},8,8,walkable[:],size=8)
    for &p in mixed.polys {
        center:math.Vec3
        for k in 0..<int(p.count) {center+=mixed.vertices[p.vertices[k]]/f32(p.count)}
        if int(center.x)==4 && center.z<6 {p.area=2}
    }
    testing.expect(t,nav_mesh_add_tile(&mesh,mixed))
    q,each:Nav_Query
    test_query(t,&q,512)
    test_query(t,&each,512)
    filter:=test_filter()
    filter.costs[2]=10
    a:=math.Vec3{1.5,0,1.5}
    from:=nearest(t,&mesh,a)
    ends:=[?]math.Vec3{{6.5,0,1.5},{7.5,0,7.5},{0.5,0,6.5},{3.5,0,0.5},{1.8,0,1.2}}
    refs:[len(ends)]Nav_Ref
    for end,i in ends {refs[i]=nearest(t,&mesh,end)}
    testing.expect(t,nav_costs(&q,&mesh,from,a,&filter,refs[:]))
    path:[128]Nav_Ref
    for end,i in ends {
        cost,ok:=nav_cost_to(&q,&mesh,refs[i],end)
        if refs[i]==from {
            testing.expect(t,ok && abs(cost-linalg.distance(a,end))<1e-4)
            continue
        }
        // The polygons it went through may not be those a search toward that end picks: near its cost, never below the line.
        _,status,_:=nav_find_path(&each,&mesh,from,refs[i],a,end,&filter,path[:])
        own:=search_cost(&each.search)
        testing.expectf(t,ok && status==.Found && cost>=linalg.distance(a,end)-1e-4 && abs(cost-own)<=own*0.05,"to %v: %v by one search, %v by its own",end,cost,own)
    }
    // Excluded ground is not crossed, and what lies beyond the hole is reached around it.
    filter.excluded=1<<2
    testing.expect(t,nav_costs(&q,&mesh,from,a,&filter,refs[:]))
    cost,ok:=nav_cost_to(&q,&mesh,refs[0],ends[0])
    testing.expect(t,ok && cost>9)
    _,ok=nav_cost_to(&q,&mesh,0,ends[0])
    testing.expect(t,!ok)
    testing.expect(t,!nav_costs(&q,&mesh,0,a,&filter,refs[:]))
}

@(test)
moving_along_the_surface_stops_at_walls :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    test_mesh(t,&mesh)
    defer nav_mesh_destroy(&mesh)
    testing.expect(t,nav_mesh_add_tile(&mesh,cell_tile(t,{0,0},4,4)))
    filter:=test_filter()
    start:=math.Vec3{1,0,1}
    visited:[16]Nav_Ref
    result,count:=nav_move_along_surface(&mesh,nearest(t,&mesh,start),start,{1.5,0,1.2},&filter,visited[:])
    testing.expect(t,linalg.distance(result,math.Vec3{1.5,0,1.2})<1e-5 && count>=1 && visited[0]==nearest(t,&mesh,start))
    result,count=nav_move_along_surface(&mesh,nearest(t,&mesh,start),start,{-1,0,1},&filter,visited[:])
    testing.expect(t,abs(result.x)<1e-4 && abs(result.z-1)<1e-4)
}

@(test)
a_ray_over_the_surface_stops_at_a_wall_and_reaches_an_open_end :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    test_mesh(t,&mesh)
    defer nav_mesh_destroy(&mesh)
    testing.expect(t,nav_mesh_add_tile(&mesh,cell_tile(t,{0,0},4,4)))
    testing.expect(t,nav_mesh_add_tile(&mesh,cell_tile(t,{1,0},4,4)))
    filter:=test_filter()
    start:=math.Vec3{1,0,1}
    visited:[32]Nav_Ref
    tt,_,count:=nav_raycast(&mesh,nearest(t,&mesh,start),start,{7,0,3},&filter,visited[:])
    testing.expect(t,tt==max(f32) && count>2)
    tt2,normal,_:=nav_raycast(&mesh,nearest(t,&mesh,start),start,{1,0,9},&filter,visited[:])
    testing.expect(t,abs(tt2-3.0/8)<1e-4)
    testing.expect(t,linalg.distance(normal,math.Vec3{0,0,-1})<1e-4)
}

@(test)
random_points_and_wall_distances_stay_on_the_mesh :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    test_mesh(t,&mesh)
    defer nav_mesh_destroy(&mesh)
    testing.expect(t,nav_mesh_add_tile(&mesh,cell_tile(t,{0,0},4,4)))
    q:Nav_Query
    test_query(t,&q,128)
    filter:=test_filter()
    rng:=math.rng_make(5)
    for _ in 0..<50 {
        ref,p,ok:=nav_random_point(&mesh,&filter,&rng)
        testing.expect(t,ok && p.x>=0 && p.x<=4 && p.z>=0 && p.z<=4 && nav_ref_valid(&mesh,ref))
    }
    center:=math.Vec3{2,0,2}
    for _ in 0..<50 {
        _,p,ok:=nav_random_point_around(&q,&mesh,nearest(t,&mesh,center),center,1,&filter,&rng)
        testing.expect(t,ok && linalg.distance(p,center)<=1+1e-4)
    }
    d,point,normal,ok:=nav_distance_to_wall(&q,&mesh,nearest(t,&mesh,{1,0,2}),{1,0,2},3,&filter)
    testing.expect(t,ok && abs(d-1)<1e-4 && abs(point.x)<1e-4 && linalg.distance(normal,math.Vec3{1,0,0})<1e-4)
    _,_,_,ok=nav_distance_to_wall(&q,&mesh,nearest(t,&mesh,{2,0,2}),{2,0,2},0.5,&filter)
    testing.expect(t,!ok)
}

@(test)
the_nearest_polygon_is_the_floor_under_the_point :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    test_mesh(t,&mesh)
    defer nav_mesh_destroy(&mesh)
    // Two floors in one tile: ground, and a slab 3 m up over half of it.
    vertices:=[]math.Vec3{{0,0,0},{4,0,0},{4,0,4},{0,0,4},{0,3,0},{2,3,0},{2,3.5,4},{0,3.5,4}}
    indices:=[]u32{0,1,2,0,2,3,4,5,6,4,6,7}
    data,ok:=nav_tile_from_triangles({0,0},{{0,-10,0},{4,10,4}},vertices,indices)
    testing.expect(t,ok && nav_mesh_add_tile(&mesh,data))
    low,_,_:=nav_find_nearest_any(&mesh,{1,0.2,2},{1,4,1})
    high,_,_:=nav_find_nearest_any(&mesh,{1,3.4,2},{1,4,1})
    testing.expect(t,low!=0 && high!=0 && low!=high)
    y,over:=nav_poly_height(&mesh,high,{1,9,2})
    testing.expect(t,over && abs(y-3.25)<1e-4)
    _,over=nav_poly_height(&mesh,high,{3,0,2})
    testing.expect(t,!over)
}

@(test)
zero_and_invalid_inputs_are_safe :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    q:Nav_Query
    filter:=test_filter()
    path:[4]Nav_Ref
    corners:[4]Nav_Corner
    _,status,_:=nav_find_path(&q,&mesh,1,2,{},{},&filter,path[:])
    testing.expect_value(t,status,Search_Status.Invalid)
    _,_,ok:=nav_find_nearest_any(&mesh,{},{1,1,1})
    testing.expect(t,!ok)
    testing.expect(t,!nav_mesh_remove_tile(&mesh,{0,0}))
    testing.expect(t,nav_mesh_add_link(&mesh,{})==0)
    n,_:=nav_straight_path(&mesh,{},{},path[:],corners[:])
    testing.expect_value(t,n,0)
    testing.expect(t,!nav_mesh_init(&mesh,{tile_width=0,max_tiles=1}))
    testing.expect(t,!nav_mesh_init(&mesh,{tile_width=1,max_tiles=0}))
    test_mesh(t,&mesh)
    defer nav_mesh_destroy(&mesh)
    testing.expect(t,!nav_mesh_add_tile(&mesh,{}))
    nan:=f32(0)
    nan=nan/nan
    _,_,ok=nav_find_nearest_any(&mesh,{nan,0,0},{1,1,1})
    testing.expect(t,!ok)
    testing.expect(t,nav_mesh_add_link(&mesh,{start={nan,0,0}})==0)
    _,ok=nav_tile_from_triangles({0,0},{},{{0,0,0},{1,0,0},{0,0,1}},{0,1,5})
    testing.expect(t,!ok)
}

@(test)
a_copied_mesh_answers_with_the_same_references :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    gap_mesh(t,&mesh)
    defer nav_mesh_destroy(&mesh)
    link:=nav_mesh_add_link(&mesh,{start={2.9,0,1},end={5.1,1.5,1},radius=0.3,area=NAV_AREA_WALKABLE})
    other:Nav_Mesh
    testing.expect(t,nav_mesh_copy(&other,&mesh))
    defer nav_mesh_destroy(&other)
    q:Nav_Query
    test_query(t,&q,256)
    filter:=test_filter()
    a,b:=math.Vec3{0.5,0,1},math.Vec3{7.5,1.5,1}
    first,second:[64]Nav_Ref
    n,status,_:=nav_find_path(&q,&mesh,nearest(t,&mesh,a),nearest(t,&mesh,b),a,b,&filter,first[:])
    m,status2,_:=nav_find_path(&q,&other,nearest(t,&other,a),nearest(t,&other,b),a,b,&filter,second[:])
    testing.expect(t,status==.Found && status2==.Found && n==m)
    for i in 0..<n {testing.expect(t,first[i]==second[i])}
    // The copy owns its tiles: removing one from the source leaves it whole.
    nav_mesh_remove_tile(&mesh,{0,0})
    testing.expect(t,nav_link_of(&other,link)!=nil && nav_ref_valid(&other,second[0]))
    testing.expect_value(t,nav_mesh_remove_links_of(&other,0),1)
    testing.expect(t,nav_link_of(&other,link)==nil && nav_link_of(&mesh,link)!=nil)
}

// More room moves no tile, link or reference, and a copy of the mesh that grew is made as large.
@(test)
a_mesh_given_more_room_keeps_what_it_has :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    test_mesh(t,&mesh,2,1)
    defer nav_mesh_destroy(&mesh)
    for x in 0..<2 {testing.expect(t,nav_mesh_add_tile(&mesh,cell_tile(t,{i32(x),0},4,4)))}
    link:=nav_mesh_add_link(&mesh,{start={1,0,1},end={6,0,1},radius=0.3,area=NAV_AREA_WALKABLE,owner=7})
    from,to:=nearest(t,&mesh,{0.5,0,1}),nearest(t,&mesh,{7.5,0,1})
    third:=cell_tile(t,{2,0},4,4)
    testing.expect(t,!nav_mesh_add_tile(&mesh,third) && nav_mesh_add_link(&mesh,{})==0,"both are full")
    copied:Nav_Mesh
    defer nav_mesh_destroy(&copied)
    testing.expect(t,nav_mesh_copy(&copied,&mesh))
    free,revision:=free_connections(&mesh),mesh.revision
    testing.expect(t,nav_mesh_reserve(&mesh,5,4) && mesh.revision!=revision)
    testing.expect(t,len(mesh.tiles)==5 && len(mesh.links)==4 && free_connections(&mesh)==free+3*64+3*2)
    testing.expect(t,nav_ref_valid(&mesh,from) && nav_ref_valid(&mesh,to) && nav_link_of(&mesh,link)!=nil)
    testing.expect(t,nav_mesh_add_tile(&mesh,third) && nav_mesh_add_link(&mesh,{start={5,0,1},end={10,0,1},radius=0.3,area=NAV_AREA_WALKABLE,owner=8})!=0)
    testing.expect(t,nav_mesh_copy(&copied,&mesh))
    q:Nav_Query
    test_query(t,&q,256)
    filter:=test_filter()
    path:[64]Nav_Ref
    for m in ([2]^Nav_Mesh{&mesh,&copied}) {
        end:=math.Vec3{11.5,0,1}
        _,status,partial:=nav_find_path(&q,m,from,nearest(t,m,end),{0.5,0,1},end,&filter,path[:])
        testing.expect(t,status==.Found && !partial)
    }
    testing.expect(t,nav_mesh_remove_links_of(&mesh,7)==1 && nav_mesh_remove_tile(&mesh,{0,0}))
    testing.expect(t,!nav_mesh_reserve(&mesh,NAV_SLOT_MAX+1,4) && len(mesh.tiles)==5)
}

// What walking a path costs once it is straightened and pulled, as an agent follows it.
walked_cost :: proc(mesh:^Nav_Mesh,filter:^Nav_Filter,start,end:math.Vec3,path:[]Nav_Ref) -> (cost:f32,ok:bool) {
    refs:[NAV_STRAIGHTEN_POLYS]Nav_Ref
    if len(path)==0 || len(path)>len(refs) {return}
    copy(refs[:],path)
    count:=nav_path_straighten(mesh,filter,start,end,refs[:],len(path))
    corners:[NAV_STRAIGHTEN_POLYS+2]Nav_Corner
    at:[NAV_STRAIGHTEN_POLYS+2]int
    n,complete:=nav_straight_path(mesh,start,end,refs[:count],corners[:])
    if !complete || !nav_corner_indices(refs[:count],corners[:n],at[:n]) {return}
    return nav_pulled_cost(mesh,filter,refs[:count],corners[:n],at[:n])
}

// A yard of 16 m with two walls to go around, a strip that costs, a pocket
// nothing leads out of, and beyond a wall a strip joined to the yard by a
// drop into the yard, a ladder both ways and a door the filter cannot open.
toward_yard :: proc(t:^testing.T,mesh:^Nav_Mesh) -> (filter:Nav_Filter,drop,ladder,door:Nav_Ref) {
    testing.expect(t,nav_mesh_init(mesh,{tile_width=16,climb=0.3,max_tiles=4,max_links=8}))
    walkable:[256]bool
    for &w,i in walkable {
        x,z:=i%16,i/16
        w=!(x==5 && z<=11) && !(x==10 && z>=4) && x!=13 && !(x==0 && z==14) && !(x==1 && z>=14)
    }
    yard:=cell_tile(t,{0,0},16,16,walkable[:],size=16)
    for &p in yard.polys {
        center:math.Vec3
        for k in 0..<int(p.count) {center+=yard.vertices[p.vertices[k]]/f32(p.count)}
        if center.x>6 && center.x<9 && center.z<5 {p.area=2}
    }
    testing.expect(t,nav_mesh_add_tile(mesh,yard))
    drop=nav_mesh_add_link(mesh,{start={14.2,0,2.5},end={12.5,0,2.5},radius=0.3,area=NAV_AREA_WALKABLE})
    ladder=nav_mesh_add_link(mesh,{start={12.5,0,12.5},end={14.2,0,12.5},radius=0.3,two_way=true,area=NAV_AREA_WALKABLE,cost=2})
    door=nav_mesh_add_link(mesh,{start={12.5,0,8.5},end={14.2,0,8.5},radius=0.3,area=NAV_AREA_WALKABLE,need={abilities=2}})
    testing.expect(t,drop!=0 && ladder!=0 && door!=0)
    filter={can={up=max(f32),across=max(f32),down=max(f32),abilities=1}}
    filter.costs[2]=3
    return
}

@(test)
one_search_toward_an_end_gives_every_follower_the_way_its_own_search_does :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    filter,drop,ladder,door:=toward_yard(t,&mesh)
    defer nav_mesh_destroy(&mesh)
    shared,own:Nav_Query
    testing.expect(t,nav_query_init(&shared,1024) && nav_query_init(&own,1024))
    defer {nav_query_destroy(&shared);nav_query_destroy(&own)}
    rng:=math.rng_make(5)
    // In the yard, where those of the strip come by the drop; in the strip, where the yard comes only by the ladder.
    ends:=[?]math.Vec3{{1.5,0,1.5},{15.5,0,8.5}}
    for end,e in ends {
        end_ref:=nearest(t,&mesh,end)
        testing.expect(t,nav_toward_begin(&shared,&mesh,end_ref,end,&filter))
        followers,searched,crossed_drop,crossed_ladder:=0,0,0,0
        total_own,total_shared:f32
        for _ in 0..<160 {
            start:=math.Vec3{math.random_range(&rng,0,16),0,math.random_range(&rng,0,16)}
            from,_,on:=nav_find_nearest_any(&mesh,start,{0.01,1,0.01})
            if !on {continue}
            mine,theirs:[NAV_STRAIGHTEN_POLYS]Nav_Ref
            count,status,_:=nav_find_path(&own,&mesh,from,end_ref,start,end,&filter,mine[:])
            searched+=own.search.stats.expanded
            // In slices, as the agents of a tick share a budget.
            reached:=Search_Status.Running
            for reached==.Running {reached=nav_toward_reach(&shared,from,7)}
            if status!=.Found {
                testing.expectf(t,reached==.No_Path,"from %v no search of its own finds a way, the shared one says %v",start,reached)
                shared_count,ok:=nav_toward_path(&shared,from,theirs[:])
                testing.expect(t,!ok && shared_count==0)
                continue
            }
            followers+=1
            if !testing.expectf(t,reached==.Found,"from %v to %v: %v",start,end,reached) {continue}
            shared_count,ok:=nav_toward_path(&shared,from,theirs[:])
            if !testing.expect(t,ok && shared_count>0 && theirs[0]==from && theirs[shared_count-1]==end_ref) {continue}
            for ref in theirs[:shared_count] {
                testing.expect(t,ref!=door && nav_ref_flip(ref)!=door && nav_ref_flip(ref)!=drop,"The shared way crosses a link the wrong way or one the filter cannot")
                if ref==drop {crossed_drop+=1}
                if ref==ladder || nav_ref_flip(ref)==ladder {crossed_ladder+=1}
            }
            a,priced:=walked_cost(&mesh,&filter,start,end,mine[:count])
            b,priced_shared:=walked_cost(&mesh,&filter,start,end,theirs[:shared_count])
            // Each search picks its polygons by where it enters them, so neither way is the shortest: near each other, never below the line.
            testing.expectf(t,priced && priced_shared && b<=a*1.05+1e-3 && b>=linalg.distance(start,end)-1e-3,"from %v to %v: %v by its own search, %v by the shared one",start,end,a,b)
            total_own+=a
            total_shared+=b
        }
        testing.expect(t,followers>100)
        testing.expectf(t,abs(total_shared-total_own)<=total_own*0.02,"all the ways cost %v by their own searches and %v by the shared one",total_own,total_shared)
        if e==0 {testing.expect(t,crossed_drop>0)} else {testing.expect(t,crossed_drop==0 && crossed_ladder>0)}
        // One search for all of them: each polygon and link once, not once a follower.
        testing.expectf(t,shared.search.stats.expanded<=len(mesh.tiles[0].data.polys)+4 && shared.search.stats.expanded*10<searched,"%d expanded by the shared search, %d by their own",shared.search.stats.expanded,searched)
    }
    // A path through a tile that went is none; neither is one asked of a search that goes the other way.
    from:=nearest(t,&mesh,{8.5,0,8.5})
    testing.expect_value(t,nav_toward_reach(&shared,from,max(int)),Search_Status.Found)
    path:[64]Nav_Ref
    _,short:=nav_toward_path(&shared,from,path[:1])
    testing.expect(t,!short)
    testing.expect(t,nav_mesh_remove_tile(&mesh,{0,0}))
    _,ok:=nav_toward_path(&shared,from,path[:])
    testing.expect(t,!ok)
    testing.expect_value(t,nav_toward_reach(&own,from,8),Search_Status.Invalid)
    testing.expect(t,!nav_toward_begin(&shared,&mesh,from,{},&filter) && !nav_toward_begin(&shared,nil,from,{},&filter) && !nav_toward_begin(&shared,&mesh,0,{},nil))
    testing.expect_value(t,nav_toward_reach(&shared,from,8),Search_Status.Invalid)
    empty:Nav_Query
    testing.expect(t,!nav_toward_begin(&empty,&mesh,from,{},&filter))
    _,ok=nav_toward_path(&empty,from,path[:])
    testing.expect(t,!ok && nav_toward_reach(&empty,from,8)==.Invalid)
}

// The walls near a point come nearest first with the surface to their right;
// they are kept while the agent stays within what they cover, and gathered
// again when it goes on or a tile they come from is built again.
@(test)
the_walls_near_a_point_come_nearest_first_and_are_kept_while_they_cover_it :: proc(t:^testing.T) {
    mesh:Nav_Mesh
    filter,_,_,_:=toward_yard(t,&mesh)
    defer nav_mesh_destroy(&mesh)
    // Beside the wall of x=5 and near the border of z=0.
    center:=math.Vec3{4.6,0,0.7}
    ref:=nearest(t,&mesh,center)
    boundary:Nav_Boundary
    walls,gathered:=nav_boundary_update(&boundary,&mesh,ref,center,0.75,&filter)
    testing.expect(t,gathered && len(walls)>=3)
    previous:f32
    beside,border:=false,false
    for wall in walls {
        along:=wall.b-wall.a
        open:=math.Vec2{along.y,-along.x}
        here:=math.Vec2{center.x,center.z}
        testing.expectf(t,linalg.dot(here-wall.a,open)>0,"The surface is not to the right of the wall %v",wall)
        on,_:=math.closest_point_segment(center,{{wall.a.x,0,wall.a.y},{wall.b.x,0,wall.b.y}})
        d:=linalg.distance(on,center)
        testing.expect(t,d>=previous-1e-4 && d<=1.5+1e-4,"The walls are not nearest first within twice the reach")
        previous=d
        beside||=wall.a.x==5 && wall.b.x==5
        border||=wall.a.y==0 && wall.b.y==0
    }
    testing.expect(t,beside && border && walls[0].a.x==5)
    // An agent that walks them does not cross them, whatever it prefers.
    self:=Avoid_Agent(2){position={center.x,center.z},radius=0.4}
    for k in 0..<16 {
        s,c:=math.sincos_det(f32(k)*math.TAU/16)
        v:=avoid_velocity(self,{c*3,s*3},3,nil,1.5,1.0/60,walls,0.5)
        after:=self.position+v*0.5
        testing.expectf(t,after.x<=5+1e-3 && after.y>=-1e-3,"Preferring %v it moves at %v, through a wall",math.Vec2{c*3,s*3},v)
    }
    // A step of 0.1 m keeps them; past what they cover, or asked farther, they are gathered again.
    first:=boundary
    held,again:=nav_boundary_update(&boundary,&mesh,ref,center+{0,0,0.1},0.75,&filter)
    testing.expect(t,!again && len(held)==len(walls) && boundary==first)
    _,again=nav_boundary_update(&boundary,&mesh,ref,center+{-0.8,0,0},0.75,&filter)
    testing.expect(t,again)
    _,again=nav_boundary_update(&boundary,&mesh,ref,center,2,&filter)
    testing.expect(t,again)
    // A filter that keeps out of the strip that costs has walls where it begins.
    closed:=filter
    closed.excluded=1<<2
    strip:=math.Vec3{5.9,0,2.5}
    strip_walls:Nav_Boundary
    walls,_=nav_boundary_update(&strip_walls,&mesh,nearest(t,&mesh,strip),strip,0.25,&closed)
    testing.expect(t,len(walls)>=1 && walls[0].a.x==6 && walls[0].b.x==6)
    strip_walls={}
    walls,_=nav_boundary_update(&strip_walls,&mesh,nearest(t,&mesh,strip),strip,0.025,&filter)
    testing.expect_value(t,len(walls),0)
    // The tile under it built again, without the wall: they are gathered again.
    testing.expect(t,nav_mesh_add_tile(&mesh,cell_tile(t,{0,0},16,16,size=16)))
    walls,again=nav_boundary_update(&boundary,&mesh,nearest(t,&mesh,center),center,0.75,&filter)
    testing.expect(t,again)
    for wall in walls {testing.expectf(t,wall.a.x!=5 || wall.b.x!=5,"the wall of the old tile %v stays",wall)}
    // Nothing for what is not asked well, nor from a copy that holds nonsense.
    nan:=transmute(f32)u32(0x7fc00000)
    hostile:=[?]struct{mesh:^Nav_Mesh,ref:Nav_Ref,center:math.Vec3,reach:f32,filter:^Nav_Filter}{
        {nil,ref,center,1,&filter},{&mesh,0,center,1,&filter},{&mesh,ref,center,1,nil},
        {&mesh,ref,{nan,0,0},1,&filter},{&mesh,ref,center,nan,&filter},{&mesh,ref,center,-1,&filter},
    }
    for h,i in hostile {
        broken:=Nav_Boundary{count=-7,range=nan,center={nan,0,0}}
        walls,_=nav_boundary_update(&broken,h.mesh,h.ref,h.center,h.reach,h.filter)
        testing.expectf(t,len(walls)==0 && broken.count==0,"case %d gives %d walls",i,len(walls))
    }
    broken:=Nav_Boundary{count=99,range=1e30,center=center}
    walls,_=nav_boundary_update(&broken,&mesh,ref,center,1,&filter)
    testing.expect(t,len(walls)<=AVOID_MAX_WALLS)
    walls,gathered=nav_boundary_update(nil,&mesh,ref,center,1,&filter)
    testing.expect(t,walls==nil && !gathered)
    empty:Nav_Mesh
    empty_walls:Nav_Boundary
    walls,_=nav_boundary_update(&empty_walls,&empty,ref,center,3,&filter)
    testing.expect_value(t,len(walls),0)
}
