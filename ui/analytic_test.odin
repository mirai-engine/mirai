package ui

import "core:fmt"
import "core:math"
import "core:testing"

@(test)
analytic_shapes_keep_their_curves_gradients_and_borders_in_six_vertices :: proc(t:^testing.T) {
    ctx:Context
    testing.expect(t,test_context_init(&ctx,{no_font=true}))
    defer context_destroy(&ctx)
    frame_begin(&ctx,test_input())
    draw_shape(&ctx,{8,8,48,48},{fill={255,0,0,255},fill2={0,0,255,255},radii={16,16,16,16},stroke={0,255,0,255},stroke_width=2})
    frame:=frame_end(&ctx)
    testing.expect_value(t,len(frame.shapes),1)
    testing.expect_value(t,len(frame.vertices),6)
    image:=test_raster(&ctx,frame,64,64,1,{0,0,0,255})
    defer test_image_destroy(&image)
    testing.expect(t,test_color_near(test_pixel(&image,8,8),{0,0,0,255}))
    testing.expect(t,test_color_near(test_pixel(&image,32,8),{0,255,0,255}))
    top,bottom:=test_pixel(&image,32,12),test_pixel(&image,32,51)
    testing.expect(t,top.r>top.b && bottom.b>bottom.r)
    corner:=test_pixel(&image,12,12)
    testing.expect(t,corner.g>0 && corner.g<255,"rounded edges retain fractional coverage")
    test_image_dump(&image,"analytic-gradient-border")
}

@(test)
analytic_shadows_fade_outside_the_box_without_nested_rectangles :: proc(t:^testing.T) {
    ctx:Context
    testing.expect(t,test_context_init(&ctx,{no_font=true}))
    defer context_destroy(&ctx)
    frame_begin(&ctx,test_input())
    draw_blurred_shadow(&ctx,{24,16,32,32},6,4,{0,0},{255,255,255,255})
    frame:=frame_end(&ctx)
    testing.expect_value(t,len(frame.shapes),1)
    testing.expect_value(t,len(frame.vertices),6)
    image:=test_raster(&ctx,frame,80,64,1,{0,0,0,255})
    defer test_image_destroy(&image)
    inside,near,far:=test_pixel(&image,28,32),test_pixel(&image,22,32),test_pixel(&image,15,32)
    testing.expect(t,inside.r>near.r && near.r>far.r && far.r>0)
    testing.expect_value(t,test_pixel(&image,8,32).r,u8(0))
    test_image_dump(&image,"analytic-shadow")
}

@(test)
composition_applies_opacity_once_to_overlapping_children :: proc(t:^testing.T) {
    ctx:Context
    testing.expect(t,test_context_init(&ctx,{no_font=true}))
    defer context_destroy(&ctx)
    frame_begin(&ctx,test_input())
    composition_begin(&ctx,{0,0,64,64},{enabled=true,opacity=0.5})
    draw_rect(&ctx,{8,8,32,48},{255,0,0,255})
    draw_rect(&ctx,{24,8,32,48},{255,0,0,255})
    composition_end(&ctx)
    frame:=frame_end(&ctx)
    testing.expect_value(t,len(frame.layers),1)
    image:=test_raster(&ctx,frame,64,64,1,{0,0,255,255})
    defer test_image_destroy(&image)
    single,overlap:=test_pixel(&image,12,32),test_pixel(&image,32,32)
    testing.expect_value(t,single,overlap)
    testing.expect(t,test_color_near(overlap,{128,0,128,255}))
    testing.expect(t,test_color_near(test_pixel(&image,2,32),{0,0,255,255}))
    test_image_dump(&image,"composition-opacity")
}

@(test)
nested_composition_masks_all_children_to_the_rounded_group :: proc(t:^testing.T) {
    ctx:Context
    testing.expect(t,test_context_init(&ctx,{no_font=true}))
    defer context_destroy(&ctx)
    frame_begin(&ctx,test_input())
    composition_begin(&ctx,{4,4,56,56},{enabled=true,opacity=1,radius=16})
    draw_rect(&ctx,{0,0,64,64},{0,255,0,255})
    composition_begin(&ctx,{16,16,32,32},{enabled=true,opacity=0.5,radius=8})
    draw_rect(&ctx,{0,0,64,64},{255,0,0,255})
    composition_end(&ctx)
    composition_end(&ctx)
    frame:=frame_end(&ctx)
    image:=test_raster(&ctx,frame,64,64,1,{0,0,0,255})
    defer test_image_destroy(&image)
    testing.expect(t,test_color_near(test_pixel(&image,4,4),{0,0,0,255}))
    testing.expect(t,test_color_near(test_pixel(&image,32,8),{0,255,0,255}))
    testing.expect(t,test_color_near(test_pixel(&image,16,16),{0,255,0,255}))
    testing.expect(t,test_color_near(test_pixel(&image,32,32),{128,128,0,255}))
    test_image_dump(&image,"composition-nested-mask")
}

@(test)
a_backdrop_blurs_what_is_behind_and_preserves_pixels_outside_its_corners :: proc(t:^testing.T) {
    ctx:Context
    testing.expect(t,test_context_init(&ctx,{no_font=true}))
    defer context_destroy(&ctx)
    frame_begin(&ctx,test_input())
    for x in 0..<16 {draw_rect(&ctx,{f32(x*4),0,4,64},x%2==0 ? Color{255,0,0,255} : Color{0,0,255,255})}
    draw_backdrop(&ctx,{16,16,32,32},{8,8,8,8},2)
    frame:=frame_end(&ctx)
    image:=test_raster(&ctx,frame,64,64,1,{0,0,0,255})
    defer test_image_destroy(&image)
    center:=test_pixel(&image,32,32)
    testing.expect(t,center.r>40 && center.b>40,"backdrop contains contributions from neighbouring stripes")
    testing.expect(t,test_color_near(test_pixel(&image,8,32),{255,0,0,255}))
    testing.expect(t,test_color_near(test_pixel(&image,16,16),{255,0,0,255}))
    test_image_dump(&image,"backdrop")
}

@(test)
an_arc_is_one_analytic_shape_cut_where_it_starts_and_as_far_as_it_sweeps :: proc(t:^testing.T) {
    // A ring 8 wide around (32,32), 20 to its middle; the pixels are on that middle.
    Case :: struct {name:string,start,sweep:f32,round:bool,inside,outside:[2][2]int}
    cases:=[?]Case{
        {"a quarter from the top clockwise",0,0.25,false,{{46,18},{50,26}},{{46,46},{18,18}}},
        {"a quarter from the top counterclockwise",0,-0.25,false,{{18,18},{14,26}},{{46,18},{46,46}}},
        {"a gauge of three quarters open at the bottom",-0.375,0.75,false,{{32,12},{51,32}},{{32,51},{40,50}}},
        {"a start past a whole turn wraps",1.25,0.25,false,{{46,46},{50,38}},{{46,18},{18,46}}},
        {"round ends reach past the start",0,0.25,true,{{29,12},{46,18}},{{18,18},{46,46}}},
        {"square ends stop at the start",0,0.25,false,{{46,18},{50,26}},{{29,12},{18,46}}},
    }
    for c,i in cases {
        ctx:Context
        testing.expect(t,test_context_init(&ctx,{no_font=true}))
        defer context_destroy(&ctx)
        frame_begin(&ctx,test_input())
        draw_arc(&ctx,{32,32},20,8,c.start,c.sweep,{255,200,0,255},c.round)
        frame:=frame_end(&ctx)
        testing.expectf(t,len(frame.shapes)==1 && len(frame.vertices)==6,"%s: one shape on one quad",c.name)
        image:=test_raster(&ctx,frame,64,64,1,{0,0,0,255})
        defer test_image_destroy(&image)
        for p in c.inside {testing.expectf(t,test_pixel(&image,p.x,p.y).r>200,"%s: %v is inside, %v",c.name,p,test_pixel(&image,p.x,p.y))}
        for p in c.outside {testing.expectf(t,test_pixel(&image,p.x,p.y).r==0,"%s: %v is outside, %v",c.name,p,test_pixel(&image,p.x,p.y))}
        testing.expectf(t,test_pixel(&image,32,32).r==0,"%s: the hole of the ring is empty",c.name)
        if i==0 {
            edge:=test_pixel(&image,52,32)
            testing.expect(t,edge.r>0 && edge.r<255,"the cut at the quarter keeps fractional coverage")
        }
        test_image_dump(&image,fmt.tprintf("analytic-arc-%d",i))
    }
}

// A fill goes through its stops as the shader does from the shape it packs: a
// line turned from down whose corners take the ends, an ellipse through the
// corners, stops at their places, hard stops, and a transparent stop that only
// fades the others. Two colors along a line keep the shape of before (fill to
// fill2 in floats); more, or radial, pack their colors in fill2.
@(test)
gradients_go_through_their_stops_along_a_line_or_out_of_the_middle :: proc(t:^testing.T) {
    RED,GREEN,BLUE,CLEAR :: Color{255,0,0,255},Color{0,255,0,255},Color{0,0,255,255},Color{0,0,0,0}
    BLACK :: Color{0,0,0,255}
    R :: Rect{10,20,200,100}
    Probe :: struct {p:[2]f32,want:[4]f32}
    Case :: struct {name:string,fill,fill2:Color,gradient:Gradient,mode:f32,probes:[]Probe}
    cases:=[]Case{
        {"solid",RED,{},{},SHAPE_GRADIENT_NONE,{{{10,20},{1,0,0,1}},{{210,120},{1,0,0,1}}}},
        {"down",RED,BLUE,{},SHAPE_GRADIENT_TWO,{{{110,20},{1,0,0,1}},{{110,70},{0.5,0,0.5,1}},{{110,120},{0,0,1,1}}}},
        {"right",RED,BLUE,{angle=math.PI*0.5},SHAPE_GRADIENT_TWO,{{{10,70},{1,0,0,1}},{{210,70},{0,0,1,1}},{{110,20},{0.5,0,0.5,1}}}},
        {"corners take the ends at any angle",RED,BLUE,{angle=0.6},SHAPE_GRADIENT_TWO,{{{10,20},{1,0,0,1}},{{210,120},{0,0,1,1}},{{110,70},{0.5,0,0.5,1}}}},
        {"three stops at their places",RED,GREEN,{fill3=BLUE,stops={0,0.25,1,0}},SHAPE_GRADIENT_LINEAR,{{{110,20},{1,0,0,1}},{{110,45},{0,1,0,1}},{{110,120},{0,0,1,1}}}},
        {"a hard stop",RED,GREEN,{fill3=BLUE,fill4=BLACK,stops={0,0.5,0.5,1}},SHAPE_GRADIENT_LINEAR,{{{110,69},{0,0.98,0,1}},{{110,71},{0,0,0.98,1}}}},
        {"radial: the middle to the corners",RED,BLUE,{kind=.Radial},SHAPE_GRADIENT_RADIAL,{{{110,70},{1,0,0,1}},{{10,20},{0,0,1,1}},{{210,120},{0,0,1,1}}}},
        {"a vignette clear in the middle",CLEAR,BLACK,{kind=.Radial,stops={0.5,1,0,0}},SHAPE_GRADIENT_RADIAL,{{{110,70},{0,0,0,0}},{{150,70},{0,0,0,0}},{{10,20},{0,0,0,1}}}},
        {"a clear stop only fades",RED,CLEAR,{stops={0,1,0,0}},SHAPE_GRADIENT_LINEAR,{{{110,70},{1,0,0,0.5}},{{110,120},{0,0,0,0}}}},
    }
    for c in cases {
        shape:=Shape{bounds={R.x,R.y,R.w,R.h}}
        shape_fill(&shape,c.fill,c.fill2,c.gradient)
        testing.expectf(t,shape.params.w==c.mode,"%s: drawn as gradient %v, not %v",c.name,shape.params.w,c.mode)
        for probe in c.probes {
            got:=gradient_color(R,c.fill,c.fill2,c.gradient,probe.p)
            near:=true
            for k in 0..<4 {near&&=abs(got[k]-probe.want[k])<0.03}
            testing.expectf(t,near,"%s: at %v it is %v, not %v",c.name,probe.p,got,probe.want)
        }
    }
    // The raster, which mirrors the shader, draws the stops where they are.
    ctx:Context
    testing.expect(t,test_context_init(&ctx,{no_font=true}))
    defer context_destroy(&ctx)
    frame_begin(&ctx,test_input())
    draw_shape(&ctx,{0,0,64,64},{fill=RED,fill2=GREEN,gradient={kind=.Radial,fill3=BLUE,stops={0,0.3,1,0}}})
    frame:=frame_end(&ctx)
    testing.expect_value(t,len(frame.vertices),6)
    image:=test_raster(&ctx,frame,64,64,1,{0,0,0,255})
    defer test_image_destroy(&image)
    middle,corner:=test_pixel(&image,32,32),test_pixel(&image,1,1)
    testing.expectf(t,middle.r>200 && corner.b>200,"red in the middle and blue at the corners: %v, %v",middle,corner)
    test_image_dump(&image,"analytic-radial-stops")
}

// An image of the texture table in a mask mode cuts the fill of its node and
// its gradient to its shape in one analytic quad, with its part, its texture
// and whether its luminance cuts; its shadow is the same shape, blurred. Only
// an image of the texture table is a mask, and the color mode draws the image.
@(test)
an_image_mask_cuts_the_fill_and_its_gradient_to_the_shape_of_the_image :: proc(t:^testing.T) {
    GOLD,DEEP :: Color{255,200,60,255},Color{160,90,0,255}
    image:=Quad{.Image,7,{0.25,0,0.5,1}}
    Case :: struct {name:string,mode:Image_Mode,quad:Quad,shapes:int,luminance:bool}
    cases:=[]Case{
        {"alpha",.Alpha,image,1,false},
        {"luminance",.Luminance,image,1,true},
        {"color is no mask",.Color,image,0,false},
        {"a thumbnail is no mask",.Alpha,{quad_user(0),3,{0,0,1,1}},0,false},
    }
    for c in cases {
        ctx:Context
        testing.expect(t,test_context_init(&ctx,{no_font=true}))
        defer context_destroy(&ctx)
        frame_begin(&ctx,test_input())
        draw_image_mask(&ctx,{10,10,40,20},c.quad,c.mode,GOLD,DEEP,{angle=math.PI*0.5},{4,4,4,4})
        frame:=frame_end(&ctx)
        if !testing.expectf(t,len(frame.shapes)==c.shapes,"%s: %d shapes",c.name,len(frame.shapes)) || c.shapes==0 {continue}
        shape:=frame.shapes[0]
        texture:=transmute(u32)shape.params.x
        testing.expectf(t,shape.params.y==SHAPE_MASK && texture&0x3fffffff==7 && (texture&SHAPE_MASK_LUMINANCE!=0)==c.luminance,"%s: a mask of texture 7",c.name)
        testing.expectf(t,shape.stroke=={0.25,0,0.5,1} && shape.radii=={4,4,4,4},"%s: of its part, cut to its corners",c.name)
        testing.expectf(t,shape.params.w==SHAPE_GRADIENT_TWO && shape.params.z==math.PI*0.5,"%s: its gradient goes right",c.name)
        testing.expect_value(t,quad_kind(frame.vertices[0].quad),Quad_Kind.Shape)
        // The raster has no texture: the mask covers its whole rectangle with the gradient.
        raster:=test_raster(&ctx,frame,64,40,1,{0,0,0,255})
        defer test_image_dump(&raster,"analytic-mask")
        defer test_image_destroy(&raster)
        left,right:=test_pixel(&raster,12,20),test_pixel(&raster,47,20)
        testing.expectf(t,left.g>right.g && test_pixel(&raster,5,20)=={0,0,0,255},"%s: gold to deep inside its rectangle alone: %v %v",c.name,left,right)
    }

    // A node of a .ui whose image is an alpha mask draws its shadow and its fill as masks.
    s:Test_Shop
    test_shop_init(t,&s)
    defer test_shop_destroy(&s)
    tree_style(&s.tree,{})
    style,_:=tree_style(&s.tree,{fill=GOLD,fill2=DEEP,shadow=true,shadow_color={0,0,0,200},shadow_blur=3,shadow_offset={2,2}})
    logo,_:=tree_image(&s.tree,{quad=image,mode=.Alpha,size={32,32}})
    tree_node(&s.tree,-1,{kind=.Image,name="logo",style=style,image=logo,layout={width=fixed(32),height=fixed(32)}})
    testing.expect(t,test_shop_instance(&s))
    ctx:Context
    test_shop_context(t,&ctx)
    defer context_destroy(&ctx)
    input:=test_input()
    frame:=test_frame(&ctx,&input,test_shop_build,&s)
    masks:=0
    for shape in frame.shapes {if shape.params.y==SHAPE_MASK {masks+=1}}
    testing.expectf(t,masks==2 && len(frame.shapes)==2,"a shadow and a fill, each a mask: %d of %d",masks,len(frame.shapes))
    if len(frame.shapes)==2 {
        shadow,fill:=frame.shapes[0],frame.shapes[1]
        testing.expect(t,shadow.params.w==SHAPE_GRADIENT_NONE && shadow.params.z==3 && shadow.bounds.xy==fill.bounds.xy+{2,2},"the shadow is the shape moved by its offset and blurred")
        testing.expect(t,fill.params.w==SHAPE_GRADIENT_TWO,"the fill keeps its gradient")
    }
    for v in frame.vertices {testing.expect(t,quad_kind(v.quad)!=.Image,"the image is drawn as a mask only")}
}

@(test)
cut_corners_shape_gradients_strokes_shadows_images_and_hits :: proc(t:^testing.T) {
    ctx:Context
    if !testing.expect(t,test_context_init(&ctx,TEST_SMALL)) {return}
    defer context_destroy(&ctx)
    frame_begin(&ctx,test_input())
    look:=Node_Style{chamfer={12,0,200,0},radius={0,3,0,0},fill={255,0,0,255},
        fill2={0,0,255,255},stroke={0,255,0,255},stroke_width=2,
        shadow=true,shadow_color=WHITE,shadow_blur=2}
    key:=id(&ctx,"cut")
    if box(&ctx,{id=key,width=fixed(48),height=fixed(32),block=true,
        corners=style_corners(&look),fill=look.fill,fill2=look.fill2,stroke=look.stroke,
        stroke_width=2,shadow=true,shadow_color=WHITE,shadow_blur=2}) {}
    look.shadow=false
    look.stroke={}
    image(&ctx,{quad={.Image,4,{0,0,1,1}},tint=WHITE,width=fixed(48),height=fixed(32),look=&look})
    frame:=frame_end(&ctx)
    if !testing.expect_value(t,len(frame.shapes),3) {return}
    for s in frame.shapes {testing.expect_value(t,s.radii,[4]f32{-12,3,-16,0})}
    testing.expect_value(t,frame.shapes[1].params.w,f32(SHAPE_GRADIENT_TWO))
    raster:=test_raster(&ctx,frame,48,32,1,{0,0,0,255})
    defer test_image_destroy(&raster)
    testing.expect(t,test_pixel(&raster,1,1).g<10 && test_pixel(&raster,6,6).g>180)
    w:=widget_previous(&ctx,key)
    if !testing.expect(t,w!=nil) {return}
    testing.expect(t,!widget_contains(&ctx,w,{5,5}) && widget_contains(&ctx,w,{6,6}))
    testing.expect(t,!widget_contains(&ctx,w,{45,28}) && widget_contains(&ctx,w,{2,30}))
}
