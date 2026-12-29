package shapes

import "core:math"
import "core:math/linalg"
import "core:math/rand"
import "core:testing"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"

// A brush of the given full size at a point of the frame of its solid.
@(private="file")
brush_at :: proc(kind:Brush_Kind,position,size:[3]f32,op:=geom.Boolean_Op.Union) -> Brush {
    return {kind=kind,op=op,place={position,mm.QUAT_IDENTITY,size}}
}

// Six times the volume the triangles enclose: positive when they face out.
@(private="file")
volume6 :: proc(m:geom.Mesh) -> f64 {
    v:f64
    for i:=0;i<len(m.indices);i+=3 {
        a,b,c:=m.positions[m.indices[i]],m.positions[m.indices[i+1]],m.positions[m.indices[i+2]]
        v+=f64(linalg.dot(a,linalg.cross(b,c)))
    }
    return v
}

// Every triangle faces the way its vertex normals point.
@(private="file")
normals_agree :: proc(m:geom.Mesh) -> bool {
    for i:=0;i<len(m.indices);i+=3 {
        a,b,c:=m.positions[m.indices[i]],m.positions[m.indices[i+1]],m.positions[m.indices[i+2]]
        n:=linalg.cross(b-a,c-a)
        if linalg.length(n)<1e-9 {continue}
        for k in 0..<3 {
            if linalg.dot(n,m.normals[m.indices[i+k]])<=0 {return false}
        }
    }
    return true
}

@(test)
built_shapes_are_closed_and_face_out :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    set:geom.Polygon_Set
    geom.polygon_set_init(&set)
    defer geom.polygon_set_destroy(&set)
    holed:=SHAPE_DEFAULT
    circle:=make([dynamic]geom.Vec2,context.temp_allocator)
    stamp_points(.Circle,{0,0},0.25,0,&circle)
    testing.expect(t,shape_stamp(&holed,circle[:],.Difference,&set)==.None && holed.loop_count==2)
    reversed:=SHAPE_DEFAULT
    reversed.points[1],reversed.points[3]=reversed.points[3],reversed.points[1]
    solid:=Shape{uv_scale={2,2}}
    brushes:=[]Brush{
        brush_at(.Box,{0,0,0},{2,2,2}),
        brush_at(.Sphere,{1,1,1},{1.6,1.6,1.6},.Subtract),
        brush_at(.Cylinder,{0,1.5,0},{0.6,1,0.6}),
    }
    Case :: struct {name:string,shape:Shape,brushes:[]Brush,volume_min,volume_max:f64}
    cases:=[]Case{
        {"square",SHAPE_DEFAULT,nil,1-1e-4,1+1e-4},
        {"clockwise square",reversed,nil,1-1e-4,1+1e-4},
        {"square with a hole",holed,nil,0.75,0.81},
        {"solid with a subtracted sphere and an added cylinder",solid,brushes,7.95,8.05},
        // The polygon is the first brush of its solid.
        {"square and an added box",SHAPE_DEFAULT,{brush_at(.Box,{1,0,0},{1,1,1})},2-1e-3,2+1e-3},
        {"square intersected with a box",SHAPE_DEFAULT,{brush_at(.Box,{0.5,0,0},{1,2,2},.Intersect)},0.5-1e-3,0.5+1e-3},
    }
    g:Shape_Geometry
    shape_geometry_init(&g)
    defer shape_geometry_destroy(&g)
    for &c in cases {
        if !testing.expectf(t,shape_geometry_build(&c.shape,c.brushes,false,&g)==.None,"%s",c.name) {continue}
        m:=geom.mesh_buffer_view(&g.mesh)
        testing.expectf(t,geom.mesh_is_valid(m) && len(m.uvs)==len(m.positions) && len(m.normals)==len(m.positions),"%s: streams",c.name)
        testing.expectf(t,geom.mesh_is_closed(m.positions,m.indices),"%s: closed",c.name)
        testing.expectf(t,normals_agree(m),"%s: normals",c.name)
        volume:=volume6(m)/6
        testing.expectf(t,volume>=c.volume_min && volume<=c.volume_max,"%s: volume %v",c.name,volume)
        // What collides is the same solid, its coplanar seams disabled and its outline edges not.
        collision:=geom.mesh_buffer_view(&g.collision)
        testing.expectf(t,geom.mesh_is_closed(collision.positions,collision.indices),"%s: collision closed",c.name)
        testing.expectf(t,abs(volume6(collision)/6-volume)<1e-3,"%s: collision volume",c.name)
        testing.expect_value(t,len(g.disabled_edges),len(collision.indices)/3)
        disabled,enabled:=0,0
        for mask in g.disabled_edges {
            for k in 0..<3 {if mask&(1<<uint(k))!=0 {disabled+=1} else {enabled+=1}}
        }
        testing.expectf(t,disabled>0 && enabled>0,"%s: %d disabled, %d enabled",c.name,disabled,enabled)
    }
}

@(test)
a_shape_that_cannot_be_built_says_why :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    crossed:=SHAPE_DEFAULT
    crossed.points[1],crossed.points[2]=crossed.points[2],crossed.points[1]
    flat:=SHAPE_DEFAULT
    flat.depth=0
    counts:=SHAPE_DEFAULT
    counts.loops[0]=5
    nan:=SHAPE_DEFAULT
    nan.points[0].x=0/flat.depth
    cuts:=[]Brush{brush_at(.Box,{},{2,2,2},.Subtract),brush_at(.Box,{},{2,2,2},.Intersect)}
    flat_brush:=[]Brush{brush_at(.Box,{},{2,0,2})}
    bevels:[14]Shape
    for &b in bevels {b=SHAPE_DEFAULT;b.bevel=0.1}
    bevels[0].bevel=-0.1
    bevels[1].bevel=0/flat.depth
    bevels[2].bevel_segments=BEVEL_SEGMENTS+1
    bevels[3].bevel_profile,bevels[3].bevel_point_count=.Points,2
    bevels[3].bevel_points[0],bevels[3].bevel_points[1]={0.5,0.5},{0.4,0.3}
    bevels[4].bevel_profile,bevels[4].bevel_point_count=.Points,1
    bevels[4].bevel_points[0]={0.5,1.5}
    bevels[5].bevel_profile,bevels[5].bevel_point_count=.Points,BEVEL_POINTS+1
    bevels[6].bevel_profile=Bevel_Profile(7)
    for i in 7..=10 {bevels[i].bevel_profile,bevels[i].bevel_point_count=.Points,2}
    bevels[7].bevel_points[0],bevels[7].bevel_points[1]={0.5,0.5},{-1.5,0.7}
    bevels[8].bevel_points[0],bevels[8].bevel_points[1]={0.5,0.5},{0/flat.depth,0.7}
    bevels[9].bevel_points[0],bevels[9].bevel_points[1]={0.5,0.5},{0.5,0.5}
    bevels[10].bevel_points[0],bevels[10].bevel_points[1]={-0.5,0},{0.5,0}
    bevels[11].corner_radius=-0.1
    bevels[12].corner_radius=1/flat.depth
    bevels[13].smooth_angle=4
    // A gear with a corner at every point it may have leaves no room to round them.
    gear:=SHAPE_DEFAULT
    gear.point_count,gear.loops[0],gear.corner_radius=SHAPE_POINTS,SHAPE_POINTS,0.01
    for &p,i in gear.points {
        a,r:=2*math.PI*f32(i)/SHAPE_POINTS,f32(9.5) if i%2==0 else 10
        p={r*math.cos(a),r*math.sin(a)}
    }
    Case :: struct {name:string,shape:Shape,brushes:[]Brush,error:Shape_Error}
    cases:=[]Case{
        {"crossed",crossed,nil,.Self_Intersecting},
        {"flat",flat,nil,.Invalid},
        {"counts",counts,nil,.Invalid},
        {"not finite",nan,nil,.Invalid},
        {"empty",{},nil,.Empty},
        {"only cuts and intersections",{},cuts,.Empty},
        {"no brushes",{},nil,.Empty},
        {"a brush without volume",{},flat_brush,.Invalid},
        {"negative bevel",bevels[0],nil,.Invalid},
        {"bevel not finite",bevels[1],nil,.Invalid},
        {"too many segments",bevels[2],nil,.Invalid},
        {"bevel points that turn back",bevels[3],nil,.Invalid},
        {"bevel points out of range",bevels[4],nil,.Invalid},
        {"too many bevel points",bevels[5],nil,.Invalid},
        {"no such profile",bevels[6],nil,.Invalid},
        {"bevel points too far out",bevels[7],nil,.Invalid},
        {"bevel points not finite",bevels[8],nil,.Invalid},
        {"bevel points at one place",bevels[9],nil,.Invalid},
        {"bevel points back over a level part",bevels[10],nil,.Invalid},
        {"negative corner radius",bevels[11],nil,.Invalid},
        {"corner radius not finite",bevels[12],nil,.Invalid},
        {"smooth angle over half a turn",bevels[13],nil,.Invalid},
        {"no room to round its corners",gear,nil,.Too_Many_Points},
    }
    g:Shape_Geometry
    shape_geometry_init(&g)
    defer shape_geometry_destroy(&g)
    for &c in cases {
        error:=shape_geometry_build(&c.shape,c.brushes,true,&g)
        testing.expectf(t,error==c.error,"%s: %v",c.name,error)
        testing.expectf(t,len(g.mesh.indices)==0 && len(g.pieces.sizes)==0,"%s: nothing kept",c.name)
    }
}

@(test)
bodies_are_convex_pieces_that_cover_the_shape :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    l:=SHAPE_DEFAULT
    l.point_count,l.loops[0]=6,6
    l.points[0],l.points[1],l.points[2],l.points[3],l.points[4],l.points[5]={0,0},{2,0},{2,1},{1,1},{1,2},{0,2}
    solid:=Shape{}
    added:=[]Brush{brush_at(.Box,{},{2,2,2}),brush_at(.Sphere,{1,1,0},{1,1,1})}
    cut:=[]Brush{added[0],added[1],brush_at(.Box,{0,0,1},{1,1,1},.Subtract)}
    Case :: struct {name:string,shape:Shape,brushes:[]Brush,pieces:int}
    cases:=[]Case{{"L polygon",l,nil,2},{"brushes",solid,added,2},{"subtracted",solid,cut,2},{"L polygon and a box",l,{brush_at(.Box,{3,0,0},{1,1,1})},3}}
    g:Shape_Geometry
    shape_geometry_init(&g)
    defer shape_geometry_destroy(&g)
    for &c in cases {
        if !testing.expectf(t,shape_geometry_build(&c.shape,c.brushes,true,&g)==.None,"%s",c.name) {continue}
        testing.expectf(t,len(g.pieces.sizes)>=c.pieces,"%s: %d pieces",c.name,len(g.pieces.sizes))
        total:=0
        for size in g.pieces.sizes {
            testing.expectf(t,size>=4,"%s: a piece of %d points",c.name,size)
            total+=int(size)
        }
        testing.expect_value(t,total,len(g.pieces.points))
        // Every vertex of the mesh is in some piece.
        lo,hi:=geom.mesh_bounds(g.mesh.positions[:])
        plo,phi:=geom.mesh_bounds(g.pieces.points[:])
        testing.expectf(t,linalg.length(plo-lo)<0.05 && linalg.length(phi-hi)<0.05,"%s: bounds",c.name)
    }
}

@(test)
sides_share_normals_where_the_outline_turns_little :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    set:geom.Polygon_Set
    geom.polygon_set_init(&set)
    defer geom.polygon_set_destroy(&set)
    circle:=make([dynamic]geom.Vec2,context.temp_allocator)
    stamp_points(.Circle,{0,0},1,0,&circle)
    round:=SHAPE_DEFAULT
    testing.expect(t,shape_stamp(&round,circle[:],.Union,&set)==.None)
    g:Shape_Geometry
    shape_geometry_init(&g)
    defer shape_geometry_destroy(&g)
    for c in ([2]struct {shape:Shape,smooth:bool}{{SHAPE_DEFAULT,false},{round,true}}) {
        shape:=c.shape
        if !testing.expect(t,shape_geometry_build(&shape,nil,false,&g)==.None) {continue}
        // Side vertices at one place: the same normal when smooth, two when sharp.
        shared,split:=0,0
        m:=&g.mesh
        for i in 0..<len(m.positions) {
            if m.normals[i].z!=0 {continue}
            for j in i+1..<len(m.positions) {
                if m.normals[j].z!=0 || m.positions[j]!=m.positions[i] {continue}
                if linalg.length(m.normals[j]-m.normals[i])<1e-5 {shared+=1} else {split+=1}
            }
        }
        testing.expectf(t,c.smooth?(shared>0 && split==0):(split>0 && shared==0),"smooth %v: %d shared, %d split",c.smooth,shared,split)
    }
}

@(test)
a_side_keeps_its_texture_when_the_outline_grows_elsewhere :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    square:=[4]geom.Vec2{{-1,-1},{1,-1},{1,1},{-1,1}}
    grown:=[4]geom.Vec2{{-3,-1},{1,-1},{1,1},{-3,1}}
    g:Shape_Geometry
    shape_geometry_init(&g)
    defer shape_geometry_destroy(&g)
    Vertex :: struct {position,normal:geom.Vec3,uv:geom.Vec2}
    for bevel in ([2]f32{0,0.2}) {
        before:=make([dynamic]Vertex,context.temp_allocator)
        for points,pass in ([2][4]geom.Vec2{square,grown}) {
            points:=points
            s:=outline_of(points[:])
            s.bevel,s.bevel_profile=bevel,.Round
            if !testing.expect(t,shape_geometry_build(&s,nil,false,&g)==.None) {break}
            m:=&g.mesh
            if pass==0 {
                for p,i in m.positions {if p.x>0.5 {append(&before,Vertex{p,m.normals[i],m.uvs[i]})}}
                continue
            }
            // Every vertex of the right side the edit did not move keeps where its texture is.
            for v in before {
                kept:=false
                for p,i in m.positions {
                    if linalg.length(p-v.position)<1e-5 && linalg.length(m.normals[i]-v.normal)<1e-5 && linalg.length(m.uvs[i]-v.uv)<1e-5 {kept=true;break}
                }
                testing.expectf(t,kept,"bevel %.1f: the vertex at %v with normal %v lost its texture place %v",bevel,v.position,v.normal,v.uv)
                if !kept {break}
            }
        }
    }
}

// An Outline of one loop, one meter deep.
@(private="file")
outline_of :: proc(points:[]geom.Vec2) -> Shape {
    s:=SHAPE_DEFAULT
    s.point_count,s.loops[0]=u16(len(points)),u16(len(points))
    copy(s.points[:],points)
    return s
}

// Twice the signed area of the projection on XY of a triangle.
@(private="file")
area_xy :: proc(m:geom.Mesh,t:int) -> f64 {
    a,b,c:=m.positions[m.indices[t]],m.positions[m.indices[t+1]],m.positions[m.indices[t+2]]
    return f64(b.x-a.x)*f64(c.y-a.y)-f64(b.y-a.y)*f64(c.x-a.x)
}

@(test)
bevels_round_the_rims_without_folding_whatever_the_corners :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    set:geom.Polygon_Set
    geom.polygon_set_init(&set)
    defer geom.polygon_set_destroy(&set)
    stamp:=make([dynamic]geom.Vec2,context.temp_allocator)
    holed:=SHAPE_DEFAULT
    stamp_points(.Square,{-0.22,0},0.12,0,&stamp)
    testing.expect(t,shape_stamp(&holed,stamp[:],.Difference,&set)==.None)
    stamp_points(.Circle,{0.22,0.1},0.1,0,&stamp)
    testing.expect(t,shape_stamp(&holed,stamp[:],.Difference,&set)==.None && holed.loop_count==3)
    stamp_points(.Triangle,{},0.5,0,&stamp)
    triangle:=outline_of(stamp[:])
    stamp_points(.Circle,{},0.5,0,&stamp)
    circle:=outline_of(stamp[:])
    l:=outline_of({{0,0},{2,0},{2,1},{1,1},{1,2},{0,2}})
    thin:=outline_of({{-1,-0.02},{1,-0.02},{1,0.02},{-1,0.02}})
    // A band 3 cm wide along half a circle: no edge is short, the gap across is.
    arc:=make([dynamic]geom.Vec2,context.temp_allocator)
    for i in 0..=16 {
        a:=f32(i)/16*3.14159
        append(&arc,geom.Vec2{0.5*linalg.cos(a),0.5*linalg.sin(a)})
    }
    for i:=16;i>=0;i-=1 {
        a:=f32(i)/16*3.14159
        append(&arc,geom.Vec2{0.47*linalg.cos(a),0.47*linalg.sin(a)})
    }
    band:=outline_of(arc[:])
    shallow:=SHAPE_DEFAULT
    shallow.depth=0.04
    Case :: struct {name:string,shape:Shape}
    shapes:=[]Case{
        {"square with holes",holed},{"triangle",triangle},{"circle",circle},{"L",l},
        {"thin",thin},{"thin band",band},{"shallow",shallow},
    }
    Profile :: struct {profile:Bevel_Profile,segments:u8,points:[]geom.Vec2,corner_radius:f32}
    profiles:=[]Profile{{.Round,0,nil,0},{.Round,1,nil,0.03},{.Chamfer,0,nil,5},{.Points,0,{{0.4,0.1},{0.1,0.6}},0},{.Round,0,nil,0.2}}
    g:Shape_Geometry
    shape_geometry_init(&g)
    defer shape_geometry_destroy(&g)
    for c in shapes {
        for p in profiles {
            s:=c.shape
            s.corner_radius=p.corner_radius
            s.bevel,s.bevel_profile,s.bevel_segments=0.1,p.profile,p.segments
            s.bevel_point_count=u8(len(p.points))
            copy(s.bevel_points[:],p.points)
            if !testing.expectf(t,shape_geometry_build(&s,nil,false,&g)==.None,"%s %v",c.name,p.profile) {continue}
            bevel_holds(t,&s,&g,c.name)
        }
    }
    // Stars of random points, sizes and depths: every corner, gap and depth against the bevel.
    state:=rand.create(7)
    context.random_generator=rand.default_random_generator(&state)
    for round in 0..<300 {
        n:=3+rand.int_max(45)
        star:=make([]geom.Vec2,n,context.temp_allocator)
        for &p,i in star {
            a:=2*math.PI*(f32(i)+rand.float32_range(0,0.9))/f32(n)
            r:=rand.float32_range(0.02,1)
            p={r*math.cos(a),r*math.sin(a)}
        }
        s:=outline_of(star)
        s.depth=rand.float32_range(0.01,2)
        s.bevel=rand.float32_range(0.001,0.6)
        s.bevel_profile=Bevel_Profile(rand.int_max(len(Bevel_Profile)))
        s.bevel_segments=u8(rand.int_max(BEVEL_SEGMENTS+1))
        if s.bevel_profile==.Points {s.bevel_point_count,s.bevel_points[0]=1,{0.3,0.3}}
        if round%2==0 {s.corner_radius,s.smooth_angle=rand.float32_range(0.001,2),rand.float32_range(0,math.PI)}
        if error:=shape_geometry_build(&s,nil,false,&g);error!=.None {
            testing.expectf(t,error==.Self_Intersecting,"star %d: %v",round,error)
            continue
        }
        bevel_holds(t,&s,&g,"star")
    }
}

// A Round bevel takes the segments its size needs: a small one few, a large one enough that its chords stay
// within a millimetre of its arc, up to the most. A count of its own stays whatever its size.
@(test)
a_round_bevel_takes_the_segments_its_size_needs :: proc(t:^testing.T) {
    for c in ([]struct{bevel:f32,given:u8,segments:int}{{0.002,0,2},{0.02,0,3},{0.1,0,6},{0.5,0,13},{4,0,BEVEL_SEGMENTS},{4,3,3},{0.002,9,9}}) {
        s:=SHAPE_DEFAULT
        s.bevel,s.bevel_segments=c.bevel,c.given
        rings,error:=bevel_rings(&s,SMOOTH_COS)
        if !testing.expectf(t,error==.None && len(rings)==c.segments+1,"%v: %d rings",c,len(rings)) {continue}
        if c.given>0 || c.segments==BEVEL_SEGMENTS {continue}
        // The middle of each chord, from the center of the arc.
        for k in 0..<c.segments {
            a,b:=rings[k],rings[k+1]
            middle:=0.5*[2]f32{2-a.across-b.across,2-a.along-b.along}
            testing.expectf(t,s.bevel*(1-linalg.length(middle))<=1.01*BEVEL_TOLERANCE,"%v: chord %d",c,k)
        }
    }
}

// What a bevel keeps of the mesh it changes: closed, facing its normals, within the prism that collides, and a cap and a band that cover the outline once from the front.
@(private="file")
bevel_holds :: proc(t:^testing.T,s:^Shape,g:^Shape_Geometry,name:string) {
    m:=geom.mesh_buffer_view(&g.mesh)
    testing.expectf(t,geom.mesh_is_valid(m) && len(m.uvs)==len(m.positions) && len(m.normals)==len(m.positions),"%s %v: streams",name,s.bevel_profile)
    testing.expectf(t,geom.mesh_is_closed(m.positions,m.indices),"%s %v: closed",name,s.bevel_profile)
    testing.expectf(t,normals_agree(m),"%s %v: normals",name,s.bevel_profile)
    for n in m.normals {
        if !testing.expectf(t,abs(linalg.length(n)-1)<1e-4,"%s %v: unit normals",name,s.bevel_profile) {break}
    }
    collision:=geom.mesh_buffer_view(&g.collision)
    lo,hi:=geom.mesh_bounds(m.positions)
    clo,chi:=geom.mesh_bounds(collision.positions)
    testing.expectf(t,linalg.length(lo-clo)<1e-6 && linalg.length(hi-chi)<1e-6,"%s %v: bounds %v %v",name,s.bevel_profile,lo,clo)
    prism:=volume6(collision)/6
    volume:=volume6(m)/6
    testing.expectf(t,volume>0 && volume<prism,"%s %v: volume %v of %v",name,s.bevel_profile,volume,prism)
    // No front triangle turns over, and none overlaps another.
    h:=0.5*s.depth
    front,cap:f64
    for i:=0;i<len(m.indices);i+=3 {
        z:=min(m.positions[m.indices[i]].z,m.positions[m.indices[i+1]].z,m.positions[m.indices[i+2]].z)
        if z<=0 {continue}
        a:=area_xy(m,i)
        testing.expectf(t,a>0,"%s %v: a front triangle turns over",name,s.bevel_profile)
        front+=a
        if z==h {cap+=a}
    }
    outline:=prism/f64(s.depth)*2
    testing.expectf(t,abs(front-outline)<1e-4*outline,"%s %v: front %v of %v",name,s.bevel_profile,front,outline)
    testing.expectf(t,cap>0 && cap<outline,"%s %v: cap %v of %v",name,s.bevel_profile,cap,outline)
}

// The square of one meter with its corners, sides and bevel as given.
@(private="file")
square_of :: proc(radius:f32=0,bevel:f32=0,profile:=Bevel_Profile.Round,smooth:f32=0,points:[]geom.Vec2=nil) -> Shape {
    s:=SHAPE_DEFAULT
    s.corner_radius,s.bevel,s.bevel_profile,s.smooth_angle=radius,bevel,profile,smooth
    s.bevel_point_count=u8(len(points))
    copy(s.bevel_points[:],points)
    return s
}

// A radius rounds what sticks out and what goes in, in what is drawn and in what collides, up to half of
// each side and short of what lies within a corner.
@(test)
a_corner_radius_rounds_the_outline_that_draws_and_collides :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    CUT :: 1-math.PI/4 // of the area of the square of its radius that a right angle loses
    l:=outline_of({{0,0},{2,0},{2,1},{1,1},{1,2},{0,2}})
    l.corner_radius=0.2
    // A hole whose corner is 0.02 m from the corner of the square along each side.
    holed:=SHAPE_DEFAULT
    holed.point_count,holed.loop_count,holed.loops[1]=7,2,3
    holed.points[4],holed.points[5],holed.points[6]={-0.48,-0.48},{-0.48,0},{0,-0.48}
    holed.corner_radius=0.4
    circle:=make([dynamic]geom.Vec2,context.temp_allocator)
    stamp_points(.Circle,{},0.5,0,&circle)
    smooth:=outline_of(circle[:])
    smooth.corner_radius=0.2
    Case :: struct {name:string,shape:Shape,area,error:f64}
    cases:=[]Case{
        {"sharp",square_of(),1,1e-5},
        {"rounded",square_of(0.2),1-4*CUT*0.04,1e-3},
        {"rounded to a circle",square_of(9),math.PI/4,3e-3},
        {"L, one of whose corners goes in",l,3-4*CUT*0.04,1e-3},
        {"held back by a hole",holed,-1,0},
        {"already round",smooth,0.25*16*math.sin(math.PI/16.0),1e-5},
    }
    g:Shape_Geometry
    shape_geometry_init(&g)
    defer shape_geometry_destroy(&g)
    for &c in cases {
        for body in ([]bool{false,true}) {
            if !testing.expectf(t,shape_geometry_build(&c.shape,nil,body,&g)==.None,"%s",c.name) {continue}
            m:=geom.mesh_buffer_view(&g.mesh)
            testing.expectf(t,geom.mesh_is_closed(m.positions,m.indices) && normals_agree(m),"%s: closed and facing out",c.name)
            area:=volume6(m)/6/f64(c.shape.depth)
            testing.expectf(t,c.area<0 || abs(area-c.area)<=c.error,"%s: area %v, expected %v",c.name,area,c.area)
            if body {
                testing.expectf(t,len(g.pieces.sizes)>0,"%s: pieces",c.name)
                lo,hi:=geom.mesh_bounds(g.pieces.points[:])
                mlo,mhi:=geom.mesh_bounds(m.positions)
                testing.expectf(t,linalg.length(lo-mlo)<1e-6 && linalg.length(hi-mhi)<1e-6,"%s: the pieces are as wide as the mesh",c.name)
            } else {
                testing.expectf(t,abs(volume6(geom.mesh_buffer_view(&g.collision))-volume6(m))<1e-4,"%s: it collides as it draws",c.name)
            }
        }
    }
    // Sides stay flat up to their arcs, whose normals are those of the circle, and the texture of an arc goes on from the side before it.
    s:=square_of(0.2)
    testing.expect(t,shape_geometry_build(&s,nil,false,&g)==.None)
    for p,i in g.mesh.positions {
        n:=g.mesh.normals[i]
        if n.z!=0 {continue}
        center:=geom.Vec2{math.copy_sign(f32(0.3),p.x),math.copy_sign(f32(0.3),p.y)}
        if !testing.expectf(t,linalg.length(p.xy-center-0.2*n.xy)<1e-5,"normal %v at %v",n,p) {break}
    }
    o,error:=outline_loops(&s)
    jumps:=0
    for i in 0..<o.sizes[0] {
        a,b:=outline_side(&o,0,o.sizes[0],i,SMOOTH_COS),outline_side(&o,0,o.sizes[0],(i+1)%o.sizes[0],SMOOTH_COS)
        if abs(a.u[1]-b.u[0])>1e-5 {jumps+=1}
    }
    testing.expectf(t,error==.None && jumps<=4,"the texture breaks at %d places of the outline",jumps)
}

// Whatever the outline and the radius, what comes of rounding it is an outline a Shape may have.
@(test)
rounding_the_corners_of_any_outline_leaves_a_clear_one :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    state:=rand.create(23)
    context.random_generator=rand.default_random_generator(&state)
    rounded:=0
    for round in 0..<400 {
        // A star of random points, and in half of them a star of a hole within it.
        s:=SHAPE_DEFAULT
        s.point_count,s.loop_count=0,0
        for loop in 0..<1+round%2 {
            n:=3+rand.int_max(60)
            for i in 0..<n {
                a:=2*math.PI*(f32(i)+rand.float32_range(0,0.9))/f32(n)
                r:=rand.float32_range(0.3,1) if loop==0 else rand.float32_range(0.02,0.29)
                s.points[s.point_count]={r*math.cos(a),r*math.sin(a)}
                s.point_count+=1
            }
            s.loops[loop]=u16(n)
            s.loop_count+=1
        }
        s.corner_radius=math.pow(10,rand.float32_range(-3,1))
        o,error:=outline_loops(&s)
        if error!=.None {
            testing.expectf(t,error==.Self_Intersecting,"star %d: %v",round,error)
            continue
        }
        made:=Shape{point_count=u16(len(o.points)),loop_count=u8(len(o.sizes))}
        copy(made.points[:],o.points)
        for size,l in o.sizes {made.loops[l]=u16(size)}
        if len(o.points)>len(o.source) {rounded+=1}
        testing.expectf(t,shape_valid_counts(&made)==.None && shape_outline_clear(&made),"star %d of %d points, radius %v: its rounded outline meets itself",round,s.point_count,s.corner_radius)
    }
    testing.expectf(t,rounded>200,"%d rounded",rounded)
}

// A bevel keeps its inset where its corners are rounded by less than it.
@(test)
a_bevel_wider_than_its_corner_radius_keeps_its_inset :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    g:Shape_Geometry
    shape_geometry_init(&g)
    defer shape_geometry_destroy(&g)
    for radius in ([]f32{0,0.01,0.08,0.1,0.3}) {
        s:=square_of(radius,0.1)
        if !testing.expectf(t,shape_geometry_build(&s,nil,false,&g)==.None,"radius %v",radius) {continue}
        reach:f32
        for p in g.mesh.positions {if p.z==0.5 {reach=max(reach,p.x)}}
        testing.expectf(t,abs(reach-0.4)<1e-5,"radius %v: its cap reaches %v",radius,reach)
        bevel_holds(t,&s,&g,"square")
    }
}

// Profiles that go out of the polygon, and back over themselves: closed, facing out, as wide as they say,
// and never through another part of the shape.
@(test)
a_profile_may_go_out_of_the_polygon :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    pillow:=[]geom.Vec2{{0.5,0.05},{0,0.4},{-0.3,1}}
    lip:=[]geom.Vec2{{0.1,0.1},{-0.5,0.3},{-0.5,0.5},{0,0.5}}
    ledge:=[]geom.Vec2{{0.9,0.3},{0.2,0.3},{0.7,0.6},{0,0.6}}
    Case :: struct {name:string,points:[]geom.Vec2,out,side:f32} // out: its widest; side: where its side lies
    g:Shape_Geometry
    shape_geometry_init(&g)
    defer shape_geometry_destroy(&g)
    for c in ([]Case{{"pillow",pillow,0.3,0.3},{"lip",lip,0.5,0},{"ledge",ledge,0,0}}) {
        for radius in ([]f32{0,0.05,0.5}) {
            s:=square_of(radius,0.1,.Points,0,c.points)
            if !testing.expectf(t,shape_geometry_build(&s,nil,false,&g)==.None,"%s",c.name) {continue}
            m:=geom.mesh_buffer_view(&g.mesh)
            testing.expectf(t,geom.mesh_is_valid(m) && geom.mesh_is_closed(m.positions,m.indices) && normals_agree(m),"%s, radius %v: closed and facing out",c.name,radius)
            _,hi:=geom.mesh_bounds(m.positions)
            testing.expectf(t,linalg.length(hi.xy-(0.5+0.1*c.out))<1e-5 && hi.z==0.5,"%s, radius %v: it reaches %v",c.name,radius,hi)
            middle:f32
            for p in m.positions {if abs(p.z)<0.401 && p.z!=0 {middle=max(middle,p.x)}}
            testing.expectf(t,abs(middle-(0.5+0.1*c.side))<1e-5,"%s, radius %v: its side lies at %v",c.name,radius,middle)
            _,chi:=geom.mesh_bounds(g.collision.positions[:])
            testing.expectf(t,abs(chi.x-0.5)<1e-6,"%s: it collides as the polygon",c.name)
        }
    }
    // Two teeth 2 cm apart, and a hole 4 cm wide: neither side of a gap goes through the other.
    comb:=outline_of({{0,0},{1,0},{1,1},{0.51,1},{0.51,0.2},{0.49,0.2},{0.49,1},{0,1}})
    holed:=SHAPE_DEFAULT
    holed.point_count,holed.loop_count,holed.loops[1]=8,2,4
    holed.points[4],holed.points[5],holed.points[6],holed.points[7]={-0.02,-0.02},{-0.02,0.02},{0.02,0.02},{0.02,-0.02}
    for shape,i in ([]Shape{comb,holed}) {
        for radius in ([]f32{0,0.005}) {
            s:=shape
            s.corner_radius,s.bevel,s.bevel_profile,s.bevel_point_count=radius,0.2,.Points,2
            s.bevel_points[0],s.bevel_points[1]={0,0.4},{-1,1}
            if !testing.expectf(t,shape_geometry_build(&s,nil,false,&g)==.None,"gap %d",i) {continue}
            m:=geom.mesh_buffer_view(&g.mesh)
            testing.expectf(t,geom.mesh_is_closed(m.positions,m.indices) && normals_agree(m),"gap %d, radius %v: closed and facing out",i,radius)
            lo,hi:=geom.mesh_bounds(m.positions)
            _,chi:=geom.mesh_bounds(g.collision.positions[:])
            testing.expectf(t,hi.x>chi.x+1e-3,"gap %d, radius %v: it still goes out, to %v",i,radius,hi.x)
            // What faces the gap from its left stays left of its middle.
            middle:=i==0?f32(0.5):0
            for p,k in m.positions {
                if m.normals[k].x<0.9 || p.x>middle+0.05 || p.x<middle-0.05 || p.y<middle-0.01 && i==0 || abs(p.y)>0.02 && i==1 {continue}
                if !testing.expectf(t,p.x<middle,"gap %d, radius %v: %v is past the middle",i,radius,p) {break}
            }
            testing.expect(t,lo.x<0)
        }
    }
    // Any star with any profile that never goes up.
    state:=rand.create(31)
    context.random_generator=rand.default_random_generator(&state)
    for round in 0..<300 {
        n:=3+rand.int_max(40)
        star:=make([]geom.Vec2,n,context.temp_allocator)
        for &p,i in star {
            a,r:=2*math.PI*(f32(i)+rand.float32_range(0,0.9))/f32(n),rand.float32_range(0.1,1)
            p={r*math.cos(a),r*math.sin(a)}
        }
        s:=outline_of(star)
        s.depth,s.bevel,s.bevel_profile=rand.float32_range(0.05,2),rand.float32_range(0.001,0.6),.Points
        s.corner_radius=round%2==0?0:rand.float32_range(0.001,1)
        s.smooth_angle=round%3==0?0:rand.float32_range(0,math.PI)
        s.bevel_point_count=u8(1+rand.int_max(BEVEL_POINTS))
        down:f32
        for &p in s.bevel_points[:s.bevel_point_count] {
            down+=rand.float32_range(0.01,0.12)
            p={rand.float32_range(-1,1),down}
        }
        if error:=shape_geometry_build(&s,nil,false,&g);error!=.None {
            testing.expectf(t,error==.Self_Intersecting,"star %d: %v",round,error)
            continue
        }
        m:=geom.mesh_buffer_view(&g.mesh)
        testing.expectf(t,geom.mesh_is_valid(m) && geom.mesh_is_closed(m.positions,m.indices),"star %d: closed",round)
        testing.expectf(t,volume6(m)>0,"star %d: volume",round)
        if s.smooth_angle==0 {testing.expectf(t,normals_agree(m),"star %d: facing out",round)}
        for v in m.normals {
            if !testing.expectf(t,abs(linalg.length(v)-1)<1e-4,"star %d: unit normals",round) {break}
        }
    }
}

// The turn up to which a shape shades as one, by the places where two of its normals differ.
@(test)
a_smooth_angle_says_where_a_shape_creases :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    DEGREES :: math.PI/180.0
    soft:=[]geom.Vec2{{0.45,0.2},{0.15,0.55}}
    Case :: struct {name:string,shape:Shape,creases:int}
    cases:=[]Case{
        // Four corners, in two caps and the two ends of a side.
        {"sharp square, round bevel",square_of(0,0.1),4},
        {"sharp square, round bevel, smooth",square_of(0,0.1,.Round,91*DEGREES),0},
        {"rounded square, round bevel",square_of(0.1,0.1),0},
        {"rounded square under a wider bevel",square_of(0.02,0.1),0},
        {"rounded square, chamfer",square_of(0.1,0.1,.Chamfer),-1},
        {"rounded square, chamfer, smooth",square_of(0.1,0.1,.Chamfer,46*DEGREES),0},
        {"rounded square, points",square_of(0.1,0.1,.Points,0,soft),0},
        {"rounded square, points, in facets",square_of(0.1,0.1,.Points,5*DEGREES,soft),-1},
        {"rounded pillow",square_of(0.1,0.1,.Points,60*DEGREES,{{0.5,0.05},{0,0.4},{-0.3,1}}),0},
    }
    g:Shape_Geometry
    shape_geometry_init(&g)
    defer shape_geometry_destroy(&g)
    for &c in cases {
        if !testing.expectf(t,shape_geometry_build(&c.shape,nil,false,&g)==.None,"%s",c.name) {continue}
        m:=geom.mesh_buffer_view(&g.mesh)
        testing.expectf(t,normals_agree(m),"%s: normals",c.name)
        // The columns of the outline, by quadrant, with a crease.
        corners:[4]bool
        creases:=0
        for p,i in m.positions {
            for q,j in m.positions[:i] {
                if linalg.length(p-q)>1e-6 || linalg.length(m.normals[i]-m.normals[j])<2e-3 {continue}
                creases+=1
                corners[(p.x>0?1:0)+(p.y>0?2:0)]=true
            }
        }
        held:=creases==0 if c.creases==0 else creases>0
        if c.creases>0 {for corner in corners {held&&=corner}}
        testing.expectf(t,held,"%s: %d creases",c.name,creases)
    }
    // Two parts of a profile that crease have a ring each at one place, and those that shade as one share it.
    s:=square_of(0,0.1,.Points,0,{{0.5,0},{0.5,0.5}})
    creased,_:=bevel_rings(&s,SMOOTH_COS)
    shared,_:=bevel_rings(&s,-1)
    testing.expectf(t,len(creased)==6 && len(shared)==4,"%d rings creased, %d shared",len(creased),len(shared))
}

// Without an edge_material a mesh has no slots of its own; with one its caps are of the first and its sides
// and bevel of the second, also among brushes, whose faces are of the first.
@(test)
an_edge_material_takes_the_sides_and_the_bevel :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    edge:=base.Asset_Id{7,7}
    cut:=[]Brush{brush_at(.Box,{0.5,0.5,0},{0.4,0.4,2},.Subtract)}
    Case :: struct {name:string,bevel:f32,brushes:[]Brush}
    g:Shape_Geometry
    shape_geometry_init(&g)
    defer shape_geometry_destroy(&g)
    for c in ([]Case{{"flat",0,nil},{"beveled",0.1,nil},{"cut",0,cut},{"beveled and cut",0.1,cut}}) {
        s:=square_of(0.05,c.bevel)
        testing.expectf(t,shape_geometry_build(&s,c.brushes,false,&g)==.None && len(g.mesh.materials)==0,"%s: no slots without it",c.name)
        key:=shape_key(&s,c.brushes,false)
        s.edge_material=edge
        testing.expectf(t,shape_key(&s,c.brushes,false)!=key,"%s: it is part of the key",c.name)
        if !testing.expectf(t,shape_geometry_build(&s,c.brushes,false,&g)==.None,"%s",c.name) {continue}
        m:=geom.mesh_buffer_view(&g.mesh)
        if !testing.expectf(t,len(m.materials)==len(m.indices)/3 && geom.mesh_is_valid(m),"%s: a slot per triangle",c.name) {continue}
        areas:[2]f32
        for slot,k in m.materials {
            a,b,d:=m.positions[m.indices[3*k]],m.positions[m.indices[3*k+1]],m.positions[m.indices[3*k+2]]
            n:=0.5*linalg.cross(b-a,d-a)
            areas[slot]+=linalg.length(n)
            // Of the brush: its walls at x and y 0.3.
            wall:=len(c.brushes)>0 && min(a.x,b.x,d.x)>0.299 && min(a.y,b.y,d.y)>0.299
            flat:=abs(a.z)==0.5 && a.z==b.z && b.z==d.z
            if linalg.length(n)>1e-7 && !testing.expectf(t,slot==(0 if flat || wall else 1),"%s: slot %d of %v %v %v",c.name,slot,a,b,d) {break}
        }
        testing.expectf(t,areas[0]>0 && areas[1]>0,"%s: areas %v",c.name,areas)
    }
}

@(test)
a_bevel_is_part_of_the_key_and_zero_builds_none :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    plain:=SHAPE_DEFAULT
    unused:=plain
    unused.bevel_profile,unused.bevel_point_count=.Points,1
    unused.bevel_points[0]={0.5,0.5}
    g,h:Shape_Geometry
    shape_geometry_init(&g)
    defer shape_geometry_destroy(&g)
    shape_geometry_init(&h)
    defer shape_geometry_destroy(&h)
    testing.expect(t,shape_geometry_build(&plain,nil,false,&g)==.None && shape_geometry_build(&unused,nil,false,&h)==.None)
    testing.expect(t,slice_equal(g.mesh.positions[:],h.mesh.positions[:]) && slice_equal(g.mesh.indices[:],h.mesh.indices[:]))
    round:=plain
    round.bevel=0.1
    point:=unused
    point.bevel=0.1
    moved:=point
    moved.bevel_points[0].x=0.4
    corner,shaded:=plain,plain
    corner.corner_radius,shaded.smooth_angle=0.1,1
    keys:=[]u64{shape_key(&corner,nil,false),shape_key(&shaded,nil,false),shape_key(&plain,nil,false),shape_key(&round,nil,false),shape_key(&point,nil,false),shape_key(&moved,nil,false)}
    for a,i in keys {
        for b in keys[i+1:] {testing.expect(t,a!=b)}
    }
}

@(private="file")
slice_equal :: proc(a,b:[]$T) -> bool {
    if len(a)!=len(b) {return false}
    for x,i in a {if x!=b[i] {return false}}
    return true
}
