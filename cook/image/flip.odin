package image

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:slice"
import "mirai:cook/movie"
import "mirai:std/jobs"

// FLIP, the difference a person sees between two images flipped back and
// forth at a viewing distance (Andersson et al., "FLIP: A Difference
// Evaluator for Alternating Images", HPG 2020), and HDR-FLIP over linear
// images ("Visualizing Errors in Rendered High Dynamic Range Images", EG
// 2021): a port of NVIDIA's reference (BSD-3, THIRD_PARTY_NOTICES.md) that
// gives its values. Each pixel has an error from 0 (the same) to 1 (as far
// apart as green and blue): the colours filtered as the eye blurs them at
// FLIP_PPD, compared in a perceptual space, raised where the edges and points
// of the two differ. HDR-FLIP is the largest LDR-FLIP of the images exposed
// at the stops their reference spans, each through the ACES tonemap.

// Pixels per degree: 0.7 m from a monitor 0.7 m wide of 3840 pixels.
FLIP_PPD :: f32(0.7*(3840.0/0.7)*(math.PI/180.0))
// The most pixels a comparison takes: a larger image is compared by regions.
FLIP_MAX_PIXELS :: 4096*4096
// Bins of the histogram the percentiles of the error map are read from.
FLIP_BINS :: 4096

// RGBA 32-bit float in linear Rec.709, rows from the top; no comparison looks at alpha.
Image_Wide :: struct {
    pixels:[]f32,
    width,height:int,
    allocator:runtime.Allocator,
}

Image_Flip :: struct {
    pixels:int,
    mean:f64,
    p50,p95,p99,max:f64,  // of the error of each pixel; a percentile within 1/FLIP_BINS
    hdr:bool,
    start_exposure,stop_exposure:f64, // HDR: the stops of the first and the last exposure
    exposures:int,
}

image_wide_load :: proc(path:string,allocator:=context.allocator) -> (image:Image_Wide,error:Error) {
    pixels,width,height,read_error:=movie.exr_read(path,allocator)
    switch read_error {
    case .None: return {pixels=pixels,width=width,height=height,allocator=allocator},.None
    case .Unreadable: return {},.Unreadable
    case .Out_Of_Memory: return {},.Out_Of_Memory
    case .Unsupported: return {},.Unsupported
    case .Too_Large,.Malformed,.Invalid,.Write_Failed: return {},.Undecodable
    }
    return {},.Undecodable
}

image_wide_destroy :: proc(image:^Image_Wide) {
    delete(image.pixels,image.allocator)
    image^={}
}

// LDR-FLIP of two sRGB images over the same region; error_map, when given,
// gets the error of each pixel in the magma colours (flip_magma). js spreads
// the work over its workers; nil runs it on the caller.
image_flip :: proc(reference,test:Image,region:Region,error_map:^Image=nil,js:^jobs.Job_System=nil,worker:=jobs.OWNER,allocator:=context.allocator) -> (result:Image_Flip,error:Error) {
    area:=flip_check(reference.width,reference.height,len(reference.pixels),test.width,test.height,len(test.pixels),region) or_return
    ref,tst:=Flip_Source{ldr=reference.pixels,stride=reference.width,region=area},Flip_Source{ldr=test.pixels,stride=test.width,region=area}
    return flip_run(&ref,&tst,area,false,error_map,js,worker,allocator)
}

// HDR-FLIP of two linear images over the same region, with error_map as
// image_flip. A value that is not finite is refused (.Not_Finite).
image_flip_hdr :: proc(reference,test:Image_Wide,region:Region,error_map:^Image=nil,js:^jobs.Job_System=nil,worker:=jobs.OWNER,allocator:=context.allocator) -> (result:Image_Flip,error:Error) {
    area:=flip_check(reference.width,reference.height,len(reference.pixels),test.width,test.height,len(test.pixels),region) or_return
    for image in ([2]Image_Wide{reference,test}) {
        for y in area.y..<area.y+area.h {
            for v in image.pixels[(y*image.width+area.x)*4:][:area.w*4] {
                if math.is_nan(v) || math.is_inf(v) {return {},.Not_Finite}
            }
        }
    }
    ref,tst:=Flip_Source{wide=reference.pixels,stride=reference.width,region=area,hdr=true},Flip_Source{wide=test.pixels,stride=test.width,region=area,hdr=true}
    return flip_run(&ref,&tst,area,true,error_map,js,worker,allocator)
}

// The error of a pixel, 0..1, as the colour FLIP shows it in (magma), RGBA8.
flip_magma :: proc(error:f32) -> [4]u8 {
    MAGMA :: [17][3]u8{{0,0,4},{10,8,34},{29,17,70},{54,16,106},{80,18,124},{105,28,129},{130,38,129},{156,46,127},{182,55,121},{207,65,112},{230,81,99},{245,105,92},{251,135,97},{254,165,113},{254,195,135},{253,224,162},{252,253,191}}
    magma:=MAGMA
    at:=(error>0?min(error,1):0)*16 // NaN: 0
    i:=min(int(at),15)
    f:=at-f32(i)
    out:[4]u8={3=255}
    for c in 0..<3 {out[c]=u8(f32(magma[i][c])*(1-f)+f32(magma[i+1][c])*f+0.5)}
    return out
}

@(private)
flip_check :: proc(rw,rh,rn,tw,th,tn:int,region:Region) -> (area:Region,error:Error) {
    if rw<=0 || rh<=0 || tw<=0 || th<=0 {return {},.Empty}
    if rw!=tw || rh!=th {return {},.Size_Mismatch}
    if rw>FLIP_MAX_PIXELS/rh {return {},.Too_Many_Pixels}
    if rn!=rw*rh*4 || tn!=tw*th*4 {return {},.Empty}
    return region_of(rw,rh,region)
}

// Where the pixels of an image come from: 8-bit sRGB or linear float, in a
// region of an image stride pixels wide; scale exposes a linear one.
@(private)
Flip_Source :: struct {
    ldr:[]u8,
    wide:[]f32,
    stride:int,
    region:Region,
    hdr:bool,
    scale:f32,
}

@(private)
FLIP_TAPS :: 32

@(private)
Flip_Filters :: struct {
    color_radius,feature_radius:int,
    y,cx,cz1,cz2:[FLIP_TAPS]f32, // the blur of the eye in each opponent channel; cz is a sum of two Gaussians
    g,dg,ddg:[FLIP_TAPS]f32,     // a Gaussian and its first and second derivatives, for edges and points
    cmax,pccmax:f32,
    linear:[256]f32,             // of each stored sRGB value
}

// The planes a comparison keeps: the rows of both images filtered across,
// those of each worker, and the error of each pixel.
@(private)
Flip_State :: struct {
    filters:Flip_Filters,
    sources:[2]^Flip_Source,
    width,height:int,
    planes:[2][7][]f32,      // per image: Y, Cx, Cz1, Cz2 blurred across; the Gaussian and its derivatives of the grey across
    rows:[][2][4][]f32,      // per worker and image: Y, Cx, Cz and grey of a row with RADIUS pixels repeated at each end
    sums:[][2][8][]f32,      // per worker and image: the sums down of a row
    errors:[]f32,
    combine:bool,            // keep the larger of the error a pixel has and the new one
}

@(private)
flip_gaussian :: proc(x2,a,b:f32) -> f32 {
    return a*math.sqrt(math.PI/b)*math.exp(-math.PI*math.PI*x2/b)
}

@(private)
flip_filters :: proc(f:^Flip_Filters) {
    A1 :: [3]f32{1,1,34.1}
    B1 :: [3]f32{0.0047,0.0053,0.04}
    A2 :: [3]f32{0,0,13.5}
    B2 :: [3]f32{1e-5,1e-5,0.025}
    widest:=max(max(B1.x,B1.y,B1.z),max(B2.x,B2.y,B2.z))
    f.color_radius=int(math.ceil(3*math.sqrt(widest/(2*math.PI*math.PI))*FLIP_PPD))
    sum_y,sum_cx,sum_cz1,sum_cz2:f32
    // The two Gaussians of Cz each separable: the square root of each weight across and down.
    for i in 0..=2*f.color_radius {
        x:=f32(i-f.color_radius)/FLIP_PPD
        x2:=x*x
        f.y[i]=flip_gaussian(x2,A1.x,B1.x)
        f.cx[i]=flip_gaussian(x2,A1.y,B1.y)
        f.cz1[i]=math.sqrt(A1.z*math.sqrt(math.PI/B1.z))*math.exp(-math.PI*math.PI*x2/B1.z)
        f.cz2[i]=math.sqrt(A2.z*math.sqrt(math.PI/B2.z))*math.exp(-math.PI*math.PI*x2/B2.z)
        sum_y+=f.y[i];sum_cx+=f.cx[i];sum_cz1+=f.cz1[i];sum_cz2+=f.cz2[i]
    }
    cz:=1/math.sqrt(sum_cz1*sum_cz1+sum_cz2*sum_cz2)
    for i in 0..=2*f.color_radius {
        f.y[i]/=sum_y;f.cx[i]/=sum_cx;f.cz1[i]*=cz;f.cz2[i]*=cz
    }
    deviation:=0.5*0.082*FLIP_PPD
    f.feature_radius=int(math.ceil(3*deviation))
    sum_g,dg_positive,dg_negative,ddg_positive,ddg_negative:f32
    for i in 0..=2*f.feature_radius {
        x:=f32(i-f.feature_radius)
        g:=math.exp(-(x*x)/(2*deviation*deviation))
        dg:=-x*g
        ddg:=(x*x/(deviation*deviation)-1)*g
        f.g[i],f.dg[i],f.ddg[i]=g,dg,ddg
        sum_g+=g
        if dg>0 {dg_positive+=dg} else {dg_negative-=dg}
        if ddg>0 {ddg_positive+=ddg} else {ddg_negative-=ddg}
    }
    for i in 0..=2*f.feature_radius {
        f.g[i]/=sum_g
        f.dg[i]/=f.dg[i]>0?dg_positive:dg_negative
        f.ddg[i]/=f.ddg[i]>0?ddg_positive:ddg_negative
    }
    green,blue:=flip_lab_hunt({0,1,0}),flip_lab_hunt({0,0,1})
    f.cmax=math.pow(flip_hyab(green,blue),0.7)
    f.pccmax=0.4*f.cmax
    for i in 0..<256 {
        v:=f32(i)/255
        f.linear[i]=v<=0.04045?v/12.92:math.pow((v+0.055)/1.055,2.4)
    }
}

@(private)
ILLUMINANT :: [3]f32{0.950428545,1,1.088900371}
@(private)
ILLUMINANT_INVERSE :: [3]f32{1.052156925,1,0.918357670}

@(private)
flip_xyz :: #force_inline proc "contextless" (c:[3]f32) -> [3]f32 {
    return {
        (10135552.0/24577794.0)*c.x+(8788810.0/24577794.0)*c.y+(4435075.0/24577794.0)*c.z,
        (2613072.0/12288897.0)*c.x+(8788810.0/12288897.0)*c.y+(887015.0/12288897.0)*c.z,
        (1425312.0/73733382.0)*c.x+(8788810.0/73733382.0)*c.y+(70074185.0/73733382.0)*c.z,
    }
}

// CIELab of a linear colour with the Hunt effect: chroma scaled by lightness.
@(private)
flip_lab_hunt :: #force_inline proc "contextless" (rgb:[3]f32) -> [3]f32 {
    DELTA :: f32(6.0/29.0)
    xyz:=flip_xyz(rgb)*ILLUMINANT_INVERSE
    for &v in xyz {v=v>DELTA*DELTA*DELTA?math.pow(v,1.0/3.0):v/(3*DELTA*DELTA)+4.0/29.0}
    l:=116*xyz.y-16
    return {l,0.01*l*500*(xyz.x-xyz.y),0.01*l*200*(xyz.y-xyz.z)}
}

@(private)
flip_hyab :: #force_inline proc "contextless" (a,b:[3]f32) -> f32 {
    return abs(a.x-b.x)+math.sqrt((a.y-b.y)*(a.y-b.y)+(a.z-b.z)*(a.z-b.z))
}

@(private)
flip_run :: proc(ref,tst:^Flip_Source,area:Region,hdr:bool,error_map:^Image,js:^jobs.Job_System,worker:int,allocator:runtime.Allocator) -> (result:Image_Flip,error:Error) {
    s:Flip_State
    flip_filters(&s.filters)
    s.sources={ref,tst}
    s.width,s.height=area.w,area.h
    count:=area.w*area.h
    workers:=js!=nil?len(js.workers):1
    radius:=max(s.filters.color_radius,s.filters.feature_radius)
    total:=14*count+workers*(2*4*(area.w+2*radius)+2*8*area.w)+count
    memory,alloc_error:=make([]f32,total,allocator)
    if alloc_error!=nil {return {},.Out_Of_Memory}
    defer delete(memory,allocator)
    s.rows,alloc_error=make([][2][4][]f32,workers,allocator)
    if alloc_error!=nil {return {},.Out_Of_Memory}
    defer delete(s.rows,allocator)
    s.sums,alloc_error=make([][2][8][]f32,workers,allocator)
    if alloc_error!=nil {return {},.Out_Of_Memory}
    defer delete(s.sums,allocator)
    at:=0
    cut :: proc(memory:[]f32,at:^int,n:int) -> []f32 {
        part:=memory[at^:][:n]
        at^+=n
        return part
    }
    for &image in s.planes {for &plane in image {plane=cut(memory,&at,count)}}
    for w in 0..<workers {
        for i in 0..<2 {
            for &row in s.rows[w][i] {row=cut(memory,&at,area.w+2*radius)}
            for &sum in s.sums[w][i] {sum=cut(memory,&at,area.w)}
        }
    }
    s.errors=cut(memory,&at,count)
    if !hdr {
        flip_pass(&s,js,worker)
    } else {
        // The exposures span the stops between the brightest pixel of the
        // reference and its median, both mapped to 0.85 by the tonemap.
        lumas,luma_error:=make([]f32,count,allocator)
        if luma_error!=nil {return {},.Out_Of_Memory}
        defer delete(lumas,allocator)
        brightest:=f32(0)
        for y in 0..<area.h {
            row:=ref.wide[((area.y+y)*ref.stride+area.x)*4:][:area.w*4]
            for x in 0..<area.w {
                l:=0.2126*row[x*4]+0.7152*row[x*4+1]+0.0722*row[x*4+2]
                lumas[y*area.w+x]=l
                brightest=max(brightest,l)
            }
        }
        slice.sort(lumas)
        median:=max(lumas[count/2],math.F32_EPSILON)
        brightest=max(brightest,median)
        T :: f32(0.85)
        a,b,c:=ACES.x-T*ACES.z,ACES.y-T*ACES.w,-T*ACES_F
        d1:=-0.5*(b/a)
        x_max:=d1+math.sqrt(d1*d1-c/a)
        start,stop:=math.log2(x_max/brightest),math.log2(x_max/median)
        n:=int(max(2,math.ceil(stop-start)))
        step:=(stop-start)/f32(n-1)
        for i in 0..<n {
            scale:=math.pow(f32(2),start+f32(i)*step)
            ref.scale,tst.scale=scale,scale
            s.combine=i>0
            flip_pass(&s,js,worker)
        }
        result.hdr,result.start_exposure,result.stop_exposure,result.exposures=true,f64(start),f64(stop),n
    }
    histogram,histogram_error:=make([]int,FLIP_BINS,allocator)
    if histogram_error!=nil {return {},.Out_Of_Memory}
    defer delete(histogram,allocator)
    sum:f64
    for e in s.errors {
        sum+=f64(e)
        result.max=max(result.max,f64(e))
        histogram[clamp(int(e*FLIP_BINS),0,FLIP_BINS-1)]+=1
    }
    result.pixels=count
    result.mean=sum/f64(count)
    percentile :: proc(histogram:[]int,count:int,fraction:f64) -> f64 {
        wanted:=int(math.ceil(fraction*f64(count)))
        seen:=0
        for n,bin in histogram {
            seen+=n
            if seen>=wanted {return (f64(bin)+0.5)/FLIP_BINS}
        }
        return 1
    }
    result.p50,result.p95,result.p99=percentile(histogram,count,0.5),percentile(histogram,count,0.95),percentile(histogram,count,0.99)
    if error_map!=nil {
        pixels,map_error:=make([]u8,count*4,allocator)
        if map_error!=nil {return {},.Out_Of_Memory}
        for e,i in s.errors {
            colour:=flip_magma(e)
            copy(pixels[i*4:][:4],colour[:])
        }
        error_map^={pixels=pixels,width=area.w,height=area.h,allocator=allocator}
    }
    return result,.None
}

// The ACES curve FLIP exposes through, (v²·x+v·y)/(v²·z+v·w+ACES_F), with
// 0.6 cancelling its pre-exposure.
@(private)
ACES :: [4]f32{0.6*0.6*2.51,0.6*0.03,0.6*0.6*2.43,0.6*0.59}
@(private)
ACES_F :: f32(0.14)

@(private)
flip_pass :: proc(s:^Flip_State,js:^jobs.Job_System,worker:int) {
    GRAIN :: 4
    if js==nil {
        flip_across(s,0,s.height,0)
        flip_down(s,0,s.height,0)
        return
    }
    jobs.parallel_for(js,worker,s.height,GRAIN,proc(s:^Flip_State,first,last:int,worker:int) {flip_across(s,first,last,worker)},s)
    jobs.parallel_for(js,worker,s.height,GRAIN,proc(s:^Flip_State,first,last:int,worker:int) {flip_down(s,first,last,worker)},s)
}

// The rows first..last of both images in YCxCz, each blurred across, and
// the grey of each through the Gaussian and its derivatives across.
@(private)
flip_across :: proc(s:^Flip_State,first,last,worker:int) #no_bounds_check {
    f:=&s.filters
    radius:=max(f.color_radius,f.feature_radius)
    width:=s.width
    for image in 0..<2 {
        source:=s.sources[image]
        rows:=&s.rows[worker][image]
        for y in first..<last {
            // A row of linear colour in YCxCz, its ends repeated.
            for x in -radius..<width+radius {
                at:=((source.region.y+y)*source.stride+source.region.x+clamp(x,0,width-1))*4
                rgb:[3]f32
                if source.hdr {
                    v:=[3]f32{source.wide[at],source.wide[at+1],source.wide[at+2]}*source.scale
                    rgb=(v*v*ACES.x+v*ACES.y)/(v*v*ACES.z+v*ACES.w+ACES_F)
                } else {
                    rgb={f.linear[source.ldr[at]],f.linear[source.ldr[at+1]],f.linear[source.ldr[at+2]]}
                }
                rgb={clamp(rgb.x,0,1),clamp(rgb.y,0,1),clamp(rgb.z,0,1)}
                xyz:=flip_xyz(rgb)*ILLUMINANT_INVERSE
                luma:=116*xyz.y-16
                rows[0][x+radius]=luma
                rows[1][x+radius]=500*(xyz.x-xyz.y)
                rows[2][x+radius]=200*(xyz.y-xyz.z)
                rows[3][x+radius]=luma*(1.0/116.0)+16.0/116.0
            }
            planes:=&s.planes[image]
            across:[7][]f32
            for &plane,i in across {
                plane=planes[i][y*width:][:width]
                slice.fill(plane,0)
            }
            c0:=radius-f.color_radius
            for k in 0..=2*f.color_radius {
                flip_add(across[0],rows[0][c0+k:][:width],f.y[k])
                flip_add(across[1],rows[1][c0+k:][:width],f.cx[k])
                flip_add(across[2],rows[2][c0+k:][:width],f.cz1[k])
                flip_add(across[3],rows[2][c0+k:][:width],f.cz2[k])
            }
            f0:=radius-f.feature_radius
            for k in 0..=2*f.feature_radius {
                grey:=rows[3][f0+k:][:width]
                flip_add(across[4],grey,f.g[k])
                flip_add(across[5],grey,f.dg[k])
                flip_add(across[6],grey,f.ddg[k])
            }
        }
    }
}

// out += weight·row, a tap of a filter over a row: in the order of the taps,
// as the reference sums them.
@(private)
flip_add :: #force_inline proc "contextless" (out,row:[]f32,weight:f32) #no_bounds_check {
    F8 :: #simd[8]f32
    w:=F8(weight)
    x:=0
    for ;x+8<=len(out);x+=8 {
        o:=(^F8)(&out[x])
        intrinsics.unaligned_store(o,intrinsics.unaligned_load(o)+w*intrinsics.unaligned_load((^F8)(&row[x])))
    }
    for ;x<len(out);x+=1 {out[x]+=weight*row[x]}
}

// The rows first..last blurred down, compared, and their error.
@(private)
flip_down :: proc(s:^Flip_State,first,last,worker:int) #no_bounds_check {
    f:=&s.filters
    width,height:=s.width,s.height
    sums:=&s.sums[worker]
    for y in first..<last {
        for image in 0..<2 {
            planes:=&s.planes[image]
            out:=&sums[image]
            for &sum in out {slice.fill(sum,0)}
            for k in 0..=2*f.color_radius {
                row:=clamp(y+k-f.color_radius,0,height-1)*width
                flip_add(out[0],planes[0][row:][:width],f.y[k])
                flip_add(out[1],planes[1][row:][:width],f.cx[k])
                flip_add(out[2],planes[2][row:][:width],f.cz1[k])
                flip_add(out[3],planes[3][row:][:width],f.cz2[k])
            }
            for k in 0..=2*f.feature_radius {
                row:=clamp(y+k-f.feature_radius,0,height-1)*width
                // The derivatives across blurred down, and the blur across derived down.
                flip_add(out[4],planes[5][row:][:width],f.g[k])
                flip_add(out[5],planes[6][row:][:width],f.g[k])
                flip_add(out[6],planes[4][row:][:width],f.dg[k])
                flip_add(out[7],planes[4][row:][:width],f.ddg[k])
            }
        }
        errors:=s.errors[y*width:][:width]
        for x in 0..<width {
            labs:[2][3]f32
            edges,points:[2]f32
            for image in 0..<2 {
                sum:=&sums[image]
                yn:=(sum[0][x]+16)/116
                xyz:=[3]f32{yn+sum[1][x]/500,yn,yn-(sum[2][x]+sum[3][x])/200}*ILLUMINANT
                rgb:=[3]f32{
                    3.241003275*xyz.x-1.537398934*xyz.y-0.498615861*xyz.z,
                    -0.969224334*xyz.x+1.875930071*xyz.y+0.041554224*xyz.z,
                    0.055639423*xyz.x-0.204011202*xyz.y+1.057148933*xyz.z,
                }
                labs[image]=flip_lab_hunt({clamp(rgb.x,0,1),clamp(rgb.y,0,1),clamp(rgb.z,0,1)})
                edges[image]=math.sqrt(sum[4][x]*sum[4][x]+sum[6][x]*sum[6][x])
                points[image]=math.sqrt(sum[5][x]*sum[5][x]+sum[7][x]*sum[7][x])
            }
            color:=math.pow(flip_hyab(labs[0],labs[1]),0.7)
            // Up to pc·cmax the error grows to pt; the rest of the way to 1 beyond.
            if color<f.pccmax {color*=0.95/f.pccmax} else {color=0.95+(color-f.pccmax)/(f.cmax-f.pccmax)*0.05}
            feature:=math.sqrt(max(abs(edges[0]-edges[1]),abs(points[0]-points[1]))/math.SQRT_TWO)
            e:=math.pow(color,1-feature)
            errors[x]=s.combine?max(errors[x],e):e
        }
    }
}
