package eval

// Adapted from Epic Games' nls/geometry/PCA.h and SparseMatrixPCA::calculateResult.
// Copyright Epic Games, Inc. All Rights Reserved. Unreal Engine EULA applies.
import "core:math"
import "core:mem"

UE_Region :: enum {Eyes,Nose,Mouth,Jaw,Cheeks,Cranium}
UE_Mask :: [UE_Region]f32
UE_Part :: struct {
    rows:[]int,
    modes:[]V3, // mode-major, scaled by sample standard deviation and partition weight
    global_to_modes:[]f32, // mode-major projection of one-hot training identities
    rank:int,
}
UE_PCA :: struct {
    mean:[]V3,
    parts:[UE_Region]UE_Part,
    samples:int,
    allocator:mem.Allocator,
}

ue_pca_destroy :: proc(model:^UE_PCA) {
    if model==nil || len(model.mean)==0 {return}
    a:=model.allocator
    delete(model.mean,a)
    for part in model.parts {
        if len(part.rows)>0 {delete(part.rows,a)}
        if len(part.modes)>0 {delete(part.modes,a)}
        if len(part.global_to_modes)>0 {delete(part.global_to_modes,a)}
    }
    model^={}
}

// Cyclic symmetric Jacobi on the sample Gram matrix. Columns of v are eigenvectors.
@(private)
ue_eigen :: proc(g,v:[]f64,n:int) -> bool {
    for &x in v {x=0}
    for i in 0..<n {v[i*n+i]=1}
    for sweep in 0..<64 {
        changed:=false
        for i in 0..<n {
            for j in i+1..<n {
                a,b,c:=g[i*n+i],g[j*n+j],g[i*n+j]
                if abs(c)<=1e-14*(abs(a)+abs(b))+1e-30 {continue}
                angle:=0.5*math.atan2(2*c,b-a)
                s,h:=math.sin(angle),math.cos(angle)
                for k in 0..<n {
                    x,y:=v[k*n+i],v[k*n+j]
                    v[k*n+i],v[k*n+j]=h*x-s*y,s*x+h*y
                    if k==i || k==j {continue}
                    x,y=g[k*n+i],g[k*n+j]
                    g[k*n+i],g[k*n+j]=h*x-s*y,s*x+h*y
                    g[i*n+k],g[j*n+k]=g[k*n+i],g[k*n+j]
                }
                g[i*n+i]=h*h*a+s*s*b-2*s*h*c
                g[j*n+j]=s*s*a+h*h*b+2*s*h*c
                g[i*n+j],g[j*n+i]=0,0
                changed=true
            }
        }
        if !changed {return true}
    }
    return false
}

// shapes[sample][vertex] must share canonical indexing. Masks form a partition of unity.
ue_pca_build :: proc(shapes:[][]V3,masks:[]UE_Mask,max_modes:int,a:mem.Allocator) ->
                     (result:UE_PCA,err:Eval_Error) {
    n,m:=len(shapes),len(masks)
    if n<2 || n>int(max(i32)) || max_modes<1 || m==0 {return {},.Invalid_Model}
    for shape in shapes {if len(shape)!=m || !ue_valid(shape) {return {},.Invalid_Geometry}}
    counts:[UE_Region]int
    for mask in masks {
        total:=f32(0)
        for w,r in mask {
            if !(w>=0 && w<=1) {return {},.Invalid_Model}
            if w>0 {counts[r]+=1}
            total+=w
        }
        if abs(total-1)>1e-5 {return {},.Invalid_Model}
    }
    model:UE_PCA
    model.allocator,model.samples=a,n
    model.mean=ue_alloc(V3,m,a) or_return
    defer if err!=.None {ue_pca_destroy(&model)}
    for &p,i in model.mean {
        sum:[3]f64
        for shape in shapes {sum+=([3]f64)(shape[i])}
        p=V3(sum/f64(n))
    }
    g:=ue_alloc(f64,n*n,a) or_return
    defer delete(g,a)
    v:=ue_alloc(f64,n*n,a) or_return
    defer delete(v,a)
    scale:=math.sqrt(f64(n-1))
    cap_modes:=min(max_modes,n-1)
    for &part,r in model.parts {
        size:=counts[r]
        if size==0 {continue}
        part.rows=ue_alloc(int,size,a) or_return
        part.modes=ue_alloc(V3,size*cap_modes,a) or_return
        part.global_to_modes=ue_alloc(f32,n*cap_modes,a) or_return
        cursor:=0
        for mask,i in masks {
            if mask[r]>0 {part.rows[cursor]=i;cursor+=1}
        }
        for shape,i in shapes {
            for j in 0..=i {
                dot:f64
                for k in part.rows {
                    x,y:=([3]f64)(shape[k]-model.mean[k]),([3]f64)(shapes[j][k]-model.mean[k])
                    dot+=x.x*y.x+x.y*y.y+x.z*y.z
                }
                g[i*n+j],g[j*n+i]=dot/f64(n-1),dot/f64(n-1)
            }
        }
        if !ue_eigen(g,v,n) {err=.Invalid_Geometry;return}
        largest:f64
        for mode in 0..<cap_modes {
            best:=0
            for i in 1..<n {if g[i*n+i]>g[best*n+best] {best=i}}
            value:=g[best*n+best]
            largest=max(largest,value)
            if value<=max(1e-24,largest*1e-12) {break}
            g[best*n+best]=-1
            column:=part.modes[mode*size:][:size]
            peak:=f32(0)
            for k,j in part.rows {
                sum:[3]f64
                for shape,i in shapes {sum+=([3]f64)(shape[k]-model.mean[k])*v[i*n+best]}
                column[j]=V3(sum/scale)
                for x in column[j] {if abs(x)>abs(peak) {peak=x}}
            }
            sign:=peak<0 ? f32(-1) : f32(1)
            for &p,j in column {p*=sign*masks[part.rows[j]][r]}
            for i in 0..<n {
                part.global_to_modes[mode*n+i]=sign*f32(scale*v[i*n+best])
            }
            part.rank+=1
        }
    }
    return model,.None
}

// Each region accepts independent identity weights. Zero weights select the mean.
ue_pca_eval :: proc(model:^UE_PCA,weights:[UE_Region][]f32,out:[]V3) -> Eval_Error {
    if model==nil || len(out)!=len(model.mean) || model.samples<2 ||
       raw_data(model.mean)==raw_data(out) {return .Invalid_Model}
    copy(out,model.mean)
    n:=model.samples
    for &part,r in model.parts {
        input:=weights[r]
        if len(input)==0 {continue}
        size:=len(part.rows)
        if len(input)!=n || part.rank<0 || part.rank>len(part.global_to_modes)/n ||
           part.rank>len(part.modes)/max(size,1) {return .Invalid_Model}
        for w in input {if !(abs(w)<=100) {return .Invalid_Target}}
        for k in part.rows {if k<0 || k>=len(out) {return .Invalid_Model}}
        for mode in 0..<part.rank {
            coeff:=f32(0)
            for w,i in input {coeff+=w*part.global_to_modes[mode*n+i]}
            if coeff==0 {continue}
            column:=part.modes[mode*size:][:size]
            for k,i in part.rows {out[k]+=column[i]*coeff}
        }
    }
    for p in out {if !bounded(p) {return .Invalid_Geometry}}
    return .None
}
