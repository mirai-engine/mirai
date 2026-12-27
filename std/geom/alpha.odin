package geom

Alpha_Polygon :: struct {
    vertices:[8]Vec2, // texel edges, positive signed area, in triangle fan order
    count:int,        // zero for an empty mask
}

// A convex cover of the whole unit squares whose alpha reaches min_alpha in
// a tightly packed row-major image. Integer texel edges must fit exactly in f32.
// The cover is of the given level, before filtering or mipmapping.
alpha_polygon :: proc "contextless" (
    alpha:[]u8,width,height:int,min_alpha:u8=1,max_vertices:int=8,
) -> (polygon:Alpha_Polygon,ok:bool) {
    if width<=0 || height<=0 || width>1<<24 || height>1<<24 ||
       len(alpha)!=width*height || max_vertices<4 || max_vertices>8 {return}

    // Only the outermost covered texels of each row can determine any of
    // the eight supporting lines (x, y, x+y and x-y, both ways).
    x0,y0,x1,y1:=width,height,0,0
    sum_min,sum_max:=width+height,0
    diff_min,diff_max:=width,-height
    for y in 0..<height {
        row:=alpha[y*width:][:width]
        left,right:=0,width
        for left<width && row[left]<min_alpha {left+=1}
        if left==width {continue}
        for row[right-1]<min_alpha {right-=1}
        x0,x1=min(x0,left),max(x1,right)
        y0,y1=min(y0,y),y+1
        sum_min,sum_max=min(sum_min,left+y),max(sum_max,right+y+1)
        diff_min,diff_max=min(diff_min,left-y-1),max(diff_max,right-y)
    }
    if x1==0 {return {},true}

    // Each diagonal trims a right triangle from a different box corner.
    // Every side still touches at least one whole texel edge, so the cuts
    // are disjoint. Keep the largest cuts first when vertices are limited.
    cut:=[4]int{sum_min-x0-y0,x1-y0-diff_max,x1+y1-sum_max,diff_min-x0+y1}
    trim:[4]int
    for _ in 0..<max_vertices-4 {
        best:=0
        for d,i in cut {if d>cut[best] {best=i}}
        if cut[best]==0 {break}
        trim[best],cut[best]=cut[best],0
    }
    corners:=[4]Vec2{{f32(x0),f32(y0)},{f32(x1),f32(y0)},{f32(x1),f32(y1)},{f32(x0),f32(y1)}}
    edges:=[4]Vec2{{1,0},{0,1},{-1,0},{0,-1}}
    for p,i in corners {
        d:=f32(trim[i])
        if d>0 {
            polygon.vertices[polygon.count]=p-edges[(i+3)%4]*d
            polygon.count+=1
        }
        polygon.vertices[polygon.count]=p+edges[i]*d
        polygon.count+=1
    }
    return polygon,true
}
