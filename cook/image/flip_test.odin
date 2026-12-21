package image

import "core:math"
import "core:testing"
import "mirai:std/jobs"

// The pairs are drawn the same way in a script over NVIDIA's flip_evaluator
// 1.7, which gave the means and maxima of the tables.

@(private="file")
FLIP_TOLERANCE :: 2e-4

@(private="file")
pattern :: proc(kind:string) -> Image {
    W,H :: 48,40
    image:=solid(W,H,0,0,0)
    for y in 0..<H {
        for x in 0..<W {
            v:[3]int
            switch kind {
            case "gradient": v={(x*5)%256,(y*6)%256,((x+y)*3)%256}
            case "brighter": v={min((x*5)%256+30,255),(y*6)%256,((x+y)*3)%256}
            case "banded":   v={((x*5)%256)&~15,((y*6)%256)&~15,(((x+y)*3)%256)&~15}
            case "checker":  c:=((x/4+y/4)%2)*200+30;v={c,c,c}
            case "shifted":  c:=(((x+1)/4+y/4)%2)*200+30;v={c,c,c}
            case "gray":     v={128,128,128}
            case "dot":      v=x>=20 && x<23 && y>=18 && y<21?{255,255,255}:{128,128,128}
            }
            for c in 0..<3 {image.pixels[(y*W+x)*4+c]=u8(v[c])}
        }
    }
    return image
}

@(private="file")
wide_pattern :: proc(kind:string) -> Image_Wide {
    W,H :: 40,32
    pixels:=make([]f32,W*H*4,context.temp_allocator)
    for y in 0..<H {
        for x in 0..<W {
            v:=[3]f32{0.05*f32(x+1),0.1*f32(y+1),0.02*f32(x+y+1)}
            if x>=10 && x<12 && y>=10 && y<12 {v={50,50,50}}
            if kind=="darker" {v*=0.8}
            if kind=="patch" && x>=20 && x<24 && y>=4 && y<8 {v.z+=2}
            pixels[(y*W+x)*4],pixels[(y*W+x)*4+1],pixels[(y*W+x)*4+2],pixels[(y*W+x)*4+3]=v.x,v.y,v.z,1
        }
    }
    return {pixels=pixels,width=W,height=H,allocator=context.temp_allocator}
}

@(test)
flip_gives_the_values_of_the_reference :: proc(t:^testing.T) {
    Case :: struct {reference,test:string,mean,max:f64}
    cases:=[]Case{
        {"gradient","gradient",0,0},
        {"gradient","brighter",0.273516,0.406809},
        {"gradient","banded",0.168062,0.252140},
        {"checker","shifted",0.280914,0.973122},
        {"gray","dot",0.012123,0.862220},
    }
    for c in cases {
        result,error:=image_flip(pattern(c.reference),pattern(c.test),{},allocator=context.temp_allocator)
        testing.expect_value(t,error,Error.None)
        testing.expectf(t,abs(result.mean-c.mean)<FLIP_TOLERANCE && abs(result.max-c.max)<FLIP_TOLERANCE,"%s against %s: mean %.6f max %.6f, not %.6f and %.6f",c.reference,c.test,result.mean,result.max,c.mean,c.max)
        testing.expect(t,!result.hdr && result.pixels==48*40)
    }
}

@(test)
hdr_flip_gives_the_values_of_the_reference :: proc(t:^testing.T) {
    Case :: struct {test:string,mean,max:f64}
    cases:=[]Case{
        {"reference",0,0},
        {"darker",0.303702,0.366041},
        {"patch",0.024469,0.471452},
    }
    for c in cases {
        result,error:=image_flip_hdr(wide_pattern("reference"),wide_pattern(c.test),{},allocator=context.temp_allocator)
        testing.expect_value(t,error,Error.None)
        testing.expectf(t,abs(result.mean-c.mean)<FLIP_TOLERANCE && abs(result.max-c.max)<FLIP_TOLERANCE,"%s: mean %.6f max %.6f, not %.6f and %.6f",c.test,result.mean,result.max,c.mean,c.max)
        testing.expectf(t,result.hdr && result.exposures==6 && abs(result.start_exposure+4.560559)<1e-4 && abs(result.stop_exposure-0.540498)<1e-4,"%s: exposures %d from %f to %f",c.test,result.exposures,result.start_exposure,result.stop_exposure)
    }
}

// Workers split the rows; the values stay those of one thread.
@(test)
flip_on_workers_gives_the_same_error_map :: proc(t:^testing.T) {
    js:jobs.Job_System
    if !testing.expect(t,jobs.system_init(&js,{threads=3})) {return}
    defer jobs.system_destroy(&js)
    alone,together:Image
    a,_:=image_flip(pattern("checker"),pattern("shifted"),{},&alone,allocator=context.temp_allocator)
    b,_:=image_flip(pattern("checker"),pattern("shifted"),{},&together,&js,allocator=context.temp_allocator)
    testing.expect_value(t,a.mean,b.mean)
    testing.expect(t,len(alone.pixels)==48*40*4 && string(alone.pixels)==string(together.pixels),"the error maps are the same")
    h,_:=image_flip_hdr(wide_pattern("reference"),wide_pattern("patch"),{},js=&js,allocator=context.temp_allocator)
    testing.expect(t,abs(h.mean-0.024469)<FLIP_TOLERANCE)
    // A region is compared as an image of its own.
    region,_:=image_flip(pattern("gray"),pattern("dot"),{16,14,12,10},allocator=context.temp_allocator)
    testing.expect(t,region.pixels==120 && region.mean>0.012123 && abs(region.max-0.862220)<FLIP_TOLERANCE)
}

@(test)
flip_refuses_what_it_cannot_compare :: proc(t:^testing.T) {
    nan:=wide_pattern("reference")
    nan.pixels[100]=math.nan_f32()
    inf:=wide_pattern("reference")
    inf.pixels[7]=math.inf_f32(1)
    huge:=Image{width=1<<20,height=1<<20}
    short:=pattern("gray")
    short.pixels=short.pixels[:40]
    Case :: struct {name:string,reference,test:Image,wide:[2]Image_Wide,region:Region,wanted:Error}
    cases:=[]Case{
        {name="size",reference=pattern("gray"),test=solid(48,41,0,0,0),wanted=.Size_Mismatch},
        {name="empty",reference={},test={},wanted=.Empty},
        {name="pixels short",reference=short,test=short,wanted=.Empty},
        {name="huge",reference=huge,test=huge,wanted=.Too_Many_Pixels},
        {name="region",reference=pattern("gray"),test=pattern("dot"),region={40,30,20,20},wanted=.Bad_Region},
        {name="nan",wide={wide_pattern("reference"),nan},wanted=.Not_Finite},
        {name="inf",wide={inf,wide_pattern("reference")},wanted=.Not_Finite},
        {name="wide size",wide={wide_pattern("reference"),{pixels=make([]f32,8,context.temp_allocator),width=2,height=1}},wanted=.Size_Mismatch},
    }
    for c in cases {
        error:Error
        error_map:Image
        if c.wide[0].pixels!=nil {
            _,error=image_flip_hdr(c.wide[0],c.wide[1],c.region,&error_map,allocator=context.temp_allocator)
        } else {
            _,error=image_flip(c.reference,c.test,c.region,&error_map,allocator=context.temp_allocator)
        }
        testing.expectf(t,error==c.wanted,"%s: %v, not %v",c.name,error,c.wanted)
        testing.expectf(t,error_map.pixels==nil,"%s: no error map",c.name)
    }
}

@(test)
the_error_map_runs_through_magma :: proc(t:^testing.T) {
    testing.expect_value(t,flip_magma(0),[4]u8{0,0,4,255})
    testing.expect_value(t,flip_magma(1),[4]u8{252,253,191,255})
    testing.expect_value(t,flip_magma(math.nan_f32()),[4]u8{0,0,4,255})
    middle:=flip_magma(0.5)
    testing.expect_value(t,middle,[4]u8{182,55,121,255})
}
