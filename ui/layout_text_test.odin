package ui

import "core:math"
import "core:testing"

// Text as a leaf of the layout, the baseline of a row and the rows of a grid.

@(test)
measuring_spans_keeps_their_bytes_until_the_end_and_releases_them :: proc(t:^testing.T) {
    ctx:Context
    if !testing.expect(t,test_context_init(&ctx,TEST_FONT)) {return}
    defer context_destroy(&ctx)
    style:=Text_Style{size=14,wrap=.Words}
    width:=text_width(&ctx.font,"W",style.size)+1
    wanted:=text_height(&ctx,"WWWW",style,width,fit=false)
    prior:=text_store(&ctx,"previous")
    for cancel in ([2]bool{false,true}) {
        if !testing.expect(t,text_begin(&ctx,style,measure=true)) {return}
        buffer:=[4]u8{'W','W','W','W'}
        text_span(&ctx,string(buffer[:]))
        buffer={'i','i','i','i'}
        if cancel {text_end(&ctx)} else {testing.expect_value(t,text_end_height(&ctx,width,fit=false),wanted)}
        testing.expect_value(t,ctx.text_length,len(prior))
        testing.expect_value(t,prior,"previous")
    }
}

@(test)
a_text_breaks_to_the_width_the_layout_gives_it_in_the_same_frame :: proc(t:^testing.T) {
    ctx:Context
    testing.expect(t,test_context_init(&ctx,TEST_FONT))
    defer context_destroy(&ctx)
    CONTENT :: "The quick brown fox jumps over the lazy dog and keeps on running"
    STYLE :: Text_Style{size=14,color={255,255,255,255},wrap=.Words}
    // parent: the width of the column that holds the text; wide: the width the text ends with, its own when 0.
    Case :: struct {name:string,parent:f32,width:Size,wide:f32}
    Cases :: struct {cases:[]Case}
    cases:=[]Case{
        {"fit",600,FIT,0},
        {"fit in less",120,FIT,120},
        {"grow",150,GROW,150},
        {"grow to its most",400,grow(0,110),110},
        {"percent",300,percent(0.5),150},
        {"fixed",600,fixed(90),90},
    }
    s:=Cases{cases}
    build :: proc(ctx:^Context,user:rawptr) {
        s:=cast(^Cases)user
        y:f32
        for c,i in s.cases {
            if box(ctx,{id=id(ctx,"case",i+1),width=fixed(c.parent),height=FIT,direction=.Column,track=true,float={to=.Surface,offset={0,y}}}) {
                text(ctx,CONTENT,STYLE,c.width,FIT,id(ctx,"text",i+1))
                rich_text(ctx,id(ctx,"rich",i+1),CONTENT,STYLE,{width=c.width})
            }
            y+=300
        }
    }
    input:=test_input(800,2000)
    test_frame(&ctx,&input,build,&s)
    testing.expect_value(t,dropped_total(&ctx.stats),u32(0))
    whole:=text_width(&ctx.font,CONTENT,STYLE.size)
    line:=STYLE.size*TEXT_LINE
    // What a text asks for is rounded up to whole device pixels.
    for c,i in cases {
        r:=test_rect(t,&ctx,id(&ctx,"text",i+1))
        rich:=test_rect(t,&ctx,id(&ctx,"rich",i+1))
        testing.expectf(t,test_near(r.w,c.wide if c.wide>0 else math.ceil(whole),0.05),"%s: %v wide",c.name,r.w)
        lines:=int(r.h/line+0.5)
        testing.expectf(t,(lines>1)==(r.w<whole) && test_near(r.h,math.ceil(f32(lines)*line)),"%s: %v lines in %v",c.name,r.h/line,r.w)
        testing.expectf(t,test_near(r.h,text_height(&ctx,CONTENT,STYLE,r.w)),"%s: laid out %v, measured %v",c.name,r.h,text_height(&ctx,CONTENT,STYLE,r.w))
        // Spans in a line break where one span of words does, and what holds them took their height in this frame.
        testing.expectf(t,test_near(rich.w,r.w,0.05) && test_near(rich.h,r.h),"%s: rich text %v, text %v",c.name,rich,r)
        testing.expectf(t,test_near(test_rect(t,&ctx,id(&ctx,"case",i+1)).h,r.h+rich.h),"%s: its column is as high as its lines",c.name)
        broken:[16]string
        count:=test_text_lines(&ctx,id(&ctx,"text",i+1),broken[:])
        for shown in broken[:min(count,len(broken))] {
            testing.expectf(t,text_width(&ctx.font,shown,STYLE.size)<=r.w+0.05,"%s: %q is wider than %v",c.name,shown,r.w)
        }
    }
}

@(test)
a_text_keeps_the_lines_that_fit_and_its_own_line_breaks :: proc(t:^testing.T) {
    ctx:Context
    testing.expect(t,test_context_init(&ctx,TEST_FONT))
    defer context_destroy(&ctx)
    line:=f32(10)*TEXT_LINE
    Case :: struct {content:string,style:Text_Style,width,lines:f32}
    plain:=Text_Style{size=10}
    words:=Text_Style{size=10,wrap=.Words}
    for c in ([]Case{
        {"",words,100,1},
        // The empty line a newline at the end starts is the caret's: the text itself is no taller.
        {"a\n",words,100,1},
        {"a\n\nb",plain,100,3},
        // Without wrap only its own breaks break it, however narrow its box.
        {"alpha beta gamma",plain,10,1},
        {"alpha beta gamma",words,10,3},
        {"alpha beta gamma",words,-5,3},
        {"alpha beta gamma",words,max(f32),1},
    }) {
        testing.expectf(t,test_near(text_height(&ctx,c.content,c.style,c.width),c.lines*line),"%q at %v: %v lines",c.content,c.width,text_height(&ctx,c.content,c.style,c.width)/line)
    }
    // A box shorter than its lines shows those that fit, and the last one ends in an ellipsis.
    build :: proc(ctx:^Context,user:rawptr) {
        text(ctx,"one two three four five six seven eight nine ten",{size=10,color={255,255,255,255},wrap=.Words,ellipsis=true},fixed(60),fixed(2.5*10*TEXT_LINE),id(ctx,"cut"))
    }
    input:=test_input()
    test_frame(&ctx,&input,build)
    leaf:=&ctx.layout.texts[ctx.layout.nodes[layout_index(&ctx.layout,id(&ctx,"cut"))].text]
    testing.expect(t,leaf.shown==2 && leaf.lines_len>2 && ctx.layout.lines[leaf.lines_first+1].cut && !ctx.layout.lines[leaf.lines_first].cut)
}

@(test)
a_word_wider_than_its_line_breaks_inside_its_box :: proc(t:^testing.T) {
    ctx:Context
    testing.expect(t,test_context_init(&ctx,TEST_FONT))
    defer context_destroy(&ctx)
    STYLE :: Text_Style{size=14,color={255,255,255,255},wrap=.Words}
    font:=&ctx.font
    long:=make([]u8,10_000,context.temp_allocator)
    for &c in long {c='w'}
    // first: its first line, when the case says it; lines: how many, when it says it.
    Case :: struct {name,content:string,width:f32,first:string,lines:int}
    Cases :: struct {cases:[]Case}
    cases:=[]Case{
        {"a long word","Lebensversicherungsgesellschaft",60,"",0},
        {"after its hyphen","self-contained",text_width(font,"self-contained",14)*0.75,"self-",2},
        {"after its slash","assets/fonts/inter",text_width(font,"assets/fonts/",14)+1,"assets/fonts/",2},
        {"after an em dash","yes—no",text_width(font,"yes—",14)+1,"yes—",2},
        {"a number keeps its hyphen","x-5",text_width(font,"x-",14)+1,"",0},
        {"at a soft hyphen, drawn","Lebens\u00ADversicherung",text_width(font,"Lebens-",14)+1,"Lebens\u00AD",0},
        {"a soft hyphen takes no room","Lebens\u00ADversicherung",500,"Lebens\u00ADversicherung",1},
        {"invalid UTF-8","\xff\xfe\xc2\xe2\x80wordwordword\xc2",20,"",0},
        // Last: its lines may take all the room for lines of the frame.
        {"ten thousand characters",string(long),0,"w",0},
    }
    s:=Cases{cases}
    build :: proc(ctx:^Context,user:rawptr) {
        s:=cast(^Cases)user
        for c,i in s.cases {
            if box(ctx,{width=FIT,height=FIT,float={to=.Surface,offset={0,f32(i)*200}}}) {
                text(ctx,c.content,STYLE,fixed(c.width),FIT,id(ctx,"text",i+1))
            }
        }
    }
    input:=test_input(800,2000)
    test_frame(&ctx,&input,build,&s)
    glyph:=text_width(font,"W",14) // the widest glyph a box of no room holds on each line
    tree:=&ctx.layout
    for c,i in cases {
        index:=layout_index(tree,id(&ctx,"text",i+1))
        if !testing.expectf(t,index>0,"%s: laid out",c.name) {continue}
        leaf:=&tree.texts[tree.nodes[index].text]
        for &line in tree.lines[leaf.lines_first:][:leaf.lines_len] {
            testing.expectf(t,line.width<=max(c.width,glyph)+0.05,"%s: a line %v wide in %v",c.name,line.width,c.width)
        }
        if c.lines>0 {testing.expectf(t,int(leaf.lines_len)==c.lines,"%s: %v lines",c.name,leaf.lines_len)}
        first:[1]string
        test_text_lines(&ctx,id(&ctx,"text",i+1),first[:])
        if c.first!="" {testing.expectf(t,first[0]==c.first,"%s: first line %q",c.name,first[0])}
    }
    // A line that breaks at a soft hyphen draws a hyphen; one that does not draws nothing there.
    Shy :: struct {width:f32}
    shy:Shy
    draw_shy :: proc(ctx:^Context,user:rawptr) {
        text(ctx,"Lebens\u00ADversicherung",STYLE,fixed((cast(^Shy)user).width),FIT)
    }
    for width,i in ([2]f32{500,text_width(font,"Lebens-",14)+1}) {
        shy.width=width
        frame:=test_frame(&ctx,&input,draw_shy,&shy)
        testing.expectf(t,len(frame.vertices)==(18+i)*6,"%v glyphs at %v",len(frame.vertices)/6,width)
    }
}

@(test)
text_built_out_of_order_or_from_numbers_that_are_none_ends_no_frame :: proc(t:^testing.T) {
    ctx:Context
    testing.expect(t,test_context_init(&ctx,TEST_FONT))
    defer context_destroy(&ctx)
    nan:=math.nan_f32()
    build :: proc(ctx:^Context,user:rawptr) {
        nan:=math.nan_f32()
        // Spans and ends without a text, a text inside a text, and a text nobody ends.
        text_span(ctx,"stray")
        text_box(ctx,10,10,{})
        text_space(ctx)
        text_end(ctx)
        text_end_height(ctx,100)
        if text_begin(ctx,{size=12}) {
            text_begin(ctx,{size=12})
            text_span(ctx,"kept")
            text_end(ctx)
        }
        for size in ([]f32{nan,-4,0,1e30}) {
            text(ctx,"numbers that are none",{size=size,wrap=.Words,line_height=nan},fixed(nan),FIT)
            text(ctx,"numbers that are none",{size=12,wrap=.Words},grow(nan,nan),percent(nan))
        }
        if text_begin(ctx,{size=12,wrap=.Words},nan) {
            text_span(ctx,"a chip",{size=nan,pad=nan,height=nan})
            text_box(ctx,nan,nan,{kind=.Rect},gap=nan)
            text_box(ctx,1e30,-1,{})
            text_end(ctx,{width=fixed(40)},reveal=nan)
        }
        // A grid whose children ask for more rows than it has children, and tracks that say more than they hold.
        oversized:[2048]Size
        tracks:=grid_tracks_add(ctx,oversized[:])
        rows:=grid_tracks_add(ctx,[]Size{{kind=.Grow,value=nan},percent(nan)})
        if box(ctx,{width=fixed(100),height=fixed(nan),direction=.Grid,tracks=tracks,row_tracks=rows}) {
            for _ in 0..<5 {element_leaf(ctx,{layout={width=GROW,height=GROW,col_span=255,row_span=255}})}
        }
        if box(ctx,{width=FIT,height=FIT,direction=.Grid,columns=3,align_y=.Baseline,row_tracks=9999}) {
            for i in 0..<7 {element_leaf(ctx,{layout={width=fixed(10),height=fixed(nan if i==3 else 10),row_span=u8(i*40)}})}
        }
        if box(ctx,{width=FIT,height=FIT,align_y=.Baseline}) {
            if box(ctx,{width=FIT,height=FIT,align_y=.Baseline}) {}
            text(ctx,"",{size=12})
        }
        text_begin(ctx,{size=12})
    }
    input:=test_input()
    for _ in 0..<2 {test_frame(&ctx,&input,build)}
    testing.expect(t,ctx.stats.layout_errors>0,"a text left open is counted")
    for width in ([]f32{nan,-1,0,max(f32)}) {
        height:=text_height(&ctx,"numbers that are none",{size=12,wrap=.Words},width)
        testing.expect(t,height>=12*TEXT_LINE)
    }
}

@(test)
a_row_puts_the_first_lines_of_its_children_on_one_baseline :: proc(t:^testing.T) {
    ctx:Context
    testing.expect(t,test_context_init(&ctx,TEST_FONT))
    defer context_destroy(&ctx)
    build :: proc(ctx:^Context,user:rawptr) {
        white:=Color{255,255,255,255}
        if box(ctx,{id=id(ctx,"row"),width=FIT,height=FIT,gap=4,align_y=.Baseline,padding=padding_all(5),track=true}) {
            text(ctx,"Score",{size=12,color=white},id=id(ctx,"small"))
            text(ctx,"1200",{size=30,color=white},id=id(ctx,"large"))
            test_leaf(ctx,"mark",0,{width=fixed(8),height=fixed(8)})
            if box(ctx,{id=id(ctx,"chip"),width=FIT,height=FIT,direction=.Column,padding=padding_all(3),track=true}) {
                text(ctx,"x2",{size=16,color=white},id=id(ctx,"inner"))
                text(ctx,"bonus",{size=9,color=white})
            }
            test_leaf(ctx,"own",0,{width=fixed(8),height=fixed(8),self_y=.End})
        }
        // Without it the row centers them, as ever.
        if box(ctx,{id=id(ctx,"centered"),width=FIT,height=FIT,align_y=.Center,float={to=.Surface,offset={0,200}}}) {
            text(ctx,"Score",{size=12,color=white},id=id(ctx,"centered small"))
            text(ctx,"1200",{size=30,color=white},id=id(ctx,"centered large"))
        }
    }
    input:=test_input()
    test_frame(&ctx,&input,build)
    ascent:=face_ascent(&ctx.font,0)
    large:=test_rect(t,&ctx,id(&ctx,"large"))
    baseline:=large.y+ascent*30
    testing.expect(t,test_near(large.y,5))
    small:=test_rect(t,&ctx,id(&ctx,"small"))
    testing.expectf(t,test_near(small.y+ascent*12,baseline,PIXEL_EDGE),"small text: %v under %v",small.y+ascent*12,baseline)
    mark:=test_rect(t,&ctx,id(&ctx,"mark"))
    testing.expectf(t,test_near(mark.y+mark.h,baseline,PIXEL_EDGE),"what has no text stands on the baseline: %v",mark)
    inner:=test_rect(t,&ctx,id(&ctx,"inner"))
    testing.expectf(t,test_near(inner.y+ascent*16,baseline,PIXEL_EDGE),"the first line inside a container: %v",inner)
    // The row is as high as what goes over the baseline and what hangs under it.
    chip:=test_rect(t,&ctx,id(&ctx,"chip"))
    row:=test_rect(t,&ctx,id(&ctx,"row"))
    testing.expect(t,test_near(row.h,max(large.y+large.h,chip.y+chip.h)-row.y+5))
    own:=test_rect(t,&ctx,id(&ctx,"own"))
    testing.expect(t,test_near(own.y+own.h,row.y+row.h-5),"A child that aligns itself keeps its own place")
    a,b:=test_rect(t,&ctx,id(&ctx,"centered small")),test_rect(t,&ctx,id(&ctx,"centered large"))
    testing.expect(t,test_near(a.y+a.h*0.5,b.y+b.h*0.5))
}

@(test)
a_box_rounded_to_device_pixels_holds_its_text :: proc(t:^testing.T) {
    build :: proc(ctx:^Context,user:rawptr) {
        if box(ctx,{width=FIT,height=FIT,padding={10.3,7.6,0,0}}) {
            if box(ctx,{id=id(ctx,"holder"),width=FIT,height=FIT,clip_x=true,clip_y=true,track=true}) {
                text(ctx,"Directional light",{size=13,color={255,255,255,255}},id=id(ctx,"label"))
            }
        }
    }
    for density in ([]f32{1,1.25,1.5}) {
        ctx:Context
        testing.expect(t,test_context_init(&ctx,TEST_FONT))
        defer context_destroy(&ctx)
        testing.expect(t,context_set_density(&ctx,density))
        input:=test_input()
        test_frame(&ctx,&input,build)
        holder,label:=test_rect(t,&ctx,id(&ctx,"holder")),test_rect(t,&ctx,id(&ctx,"label"))
        testing.expectf(t,label.w>=text_width(&ctx.font,"Directional light",13),"density %v: the text measures %v",density,label.w)
        testing.expectf(t,holder.x<=label.x && holder.y<=label.y && label.x+label.w<=holder.x+holder.w && label.y+label.h<=holder.y+holder.h,
            "density %v: %v holds %v",density,holder,label)
    }
}

@(test)
a_grid_takes_the_heights_of_its_row_tracks_and_children_span_rows :: proc(t:^testing.T) {
    ctx:Context
    testing.expect(t,test_context_init(&ctx,TEST_SMALL))
    defer context_destroy(&ctx)
    build :: proc(ctx:^Context,user:rawptr) {
        // A child of two rows keeps its column in the row under it, and the children after it flow around it.
        if box(ctx,{id=id(ctx,"spans"),width=fixed(320),height=FIT,direction=.Grid,columns=3,gap=10,align_x=.Start,align_y=.Start,track=true}) {
            if box(ctx,{id=id(ctx,"tall"),width=GROW,height=fixed(50),row_span=2,track=true}) {}
            test_leaf(ctx,"b",0,{width=GROW,height=fixed(10)})
            test_leaf(ctx,"c",0,{width=GROW,height=fixed(12)})
            test_leaf(ctx,"wide",0,{width=GROW,height=fixed(10),col_span=2})
            test_leaf(ctx,"next",0,{width=GROW,height=fixed(10)})
            if box(ctx,{id=id(ctx,"filled"),width=GROW,height=GROW,row_span=2,col_span=2,track=true}) {}
            test_leaf(ctx,"last",0,{width=GROW,height=fixed(20)})
        }
        // Rows of a fixed height, of the height of their children and of what is left by their weights.
        rows:=grid_tracks_add(ctx,[]Size{fixed(30),FIT,GROW,{kind=.Grow,value=3}})
        if box(ctx,{id=id(ctx,"rows"),width=fixed(100),height=fixed(200),direction=.Grid,columns=1,row_tracks=rows,gap=10,track=true,float={to=.Surface,offset={400,0}}}) {
            test_leaf(ctx,"fixed",0,{width=GROW,height=GROW})
            test_leaf(ctx,"fit",0,{width=GROW,height=fixed(20)})
            test_leaf(ctx,"one",0,{width=GROW,height=GROW})
            test_leaf(ctx,"three",0,{width=GROW,height=percent(0.5)})
            test_leaf(ctx,"after",0,{width=GROW,height=fixed(8)})
        }
    }
    input:=test_input()
    test_frame(&ctx,&input,build)
    testing.expect_value(t,ctx.stats.layout_errors,u32(0))
    cell:=f32(320-20)/3
    rect :: proc(t:^testing.T,ctx:^Context,name:string) -> Rect {return test_rect(t,ctx,id(ctx,name))}
    testing.expect_value(t,rect(t,&ctx,"tall"),Rect{0,0,cell,50})
    testing.expect(t,test_rect_near(rect(t,&ctx,"b"),{cell+10,0,cell,10}) && test_rect_near(rect(t,&ctx,"c"),{2*(cell+10),0,cell,12}))
    // The first row is as high as its children of one row; the second takes what the tall one still needs.
    wide:=rect(t,&ctx,"wide")
    testing.expectf(t,test_rect_near(wide,{cell+10,12+10,2*cell+10,10}),"beside the tall one: %v",wide)
    next:=rect(t,&ctx,"next")
    testing.expectf(t,test_rect_near(next,{0,12+10+28+10,cell,10}),"under the tall one: %v",next)
    // What grows takes the rows and the columns it spans, with their gaps.
    filled,last:=rect(t,&ctx,"filled"),rect(t,&ctx,"last")
    testing.expectf(t,test_rect_near(filled,{cell+10,60,2*cell+10,10+10+20}) && test_rect_near(last,{0,80,cell,20}),"filled %v, last %v",filled,last)
    testing.expect_value(t,rect(t,&ctx,"spans").h,f32(100))
    // 200 high: 30, 20 and 8 are taken with four gaps, and 102 is shared by one to three.
    testing.expect(t,test_rect_near(rect(t,&ctx,"fixed"),{400,0,100,30}) && test_rect_near(rect(t,&ctx,"fit"),{400,40,100,20}))
    one,three:=rect(t,&ctx,"one"),rect(t,&ctx,"three")
    testing.expectf(t,test_near(one.y,70) && test_rect_snapped(one,{one.x,70,one.w,25.5}) && test_rect_snapped(three,{three.x,105.5,three.w,76.5*0.5}),"one %v, three %v",one,three)
    testing.expectf(t,test_near(rect(t,&ctx,"after").y,192,0.05),"after %v in %v",rect(t,&ctx,"after"),rect(t,&ctx,"rows"))
}

// Letter spacing puts its em after each character in every measure of a text:
// its width, the caret a point falls on, the start that fits, its width on
// one line in the layout, where it breaks, where its ellipsis cuts and where
// its glyphs are drawn. A text with none measures as before.
@(test)
letter_spacing_reaches_the_measure_the_lines_and_the_glyphs_of_a_text :: proc(t:^testing.T) {
    ctx:Context
    testing.expect(t,test_context_init(&ctx,TEST_FONT))
    defer context_destroy(&ctx)
    SIZE :: f32(20)
    PHRASE :: "FIRE AND ICE"
    Case :: struct {name:string,spacing:f32}
    cases:=[]Case{{"none",0},{"wide",0.25},{"tight",-0.04}}
    font:=&ctx.font
    for c in cases {
        gap:=c.spacing*SIZE
        plain,spaced:=text_width(font,"FIRE",SIZE),text_width(font,"FIRE",SIZE,0,c.spacing)
        testing.expectf(t,test_near(spaced,plain+4*gap,1e-3),"%s: FIRE is %v wide, %v without spacing",c.name,spaced,plain)
        testing.expectf(t,test_near(text_width(font,"FI",SIZE,0,c.spacing)+text_width(font,"RE",SIZE,0,c.spacing),spaced,0.5),"%s: a run measures the sum of its parts",c.name)
        before:=text_width(font,"FI",SIZE,0,c.spacing)
        testing.expectf(t,text_index_at(font,"FIRE",SIZE,before+1,true,0,c.spacing)==2,"%s: a point just after FI falls on R",c.name)
        cut,width:=text_prefix(font,"FIRE",SIZE,text_width(font,"FIR",SIZE,0,c.spacing)+0.001,0,c.spacing)
        testing.expectf(t,cut==3 && test_near(width,text_width(font,"FIR",SIZE,0,c.spacing),1e-3),"%s: FIR fits where it measures, not %d",c.name,cut)
    }
    whole:=text_width(font,PHRASE,SIZE)
    Built :: struct {spacing:f32,room:f32}
    build :: proc(ctx:^Context,user:rawptr) {
        b:=cast(^Built)user
        style:=Text_Style{size=SIZE,color={255,255,255,255},letter_spacing=b.spacing}
        if box(ctx,{width=fixed(800),height=FIT,direction=.Column}) {
            text(ctx,PHRASE,style,FIT,FIT,id(ctx,"fit"))
            style.wrap=.Words
            text(ctx,PHRASE,style,fixed(b.room),FIT,id(ctx,"wrap"))
            style.wrap,style.ellipsis=.None,true
            text(ctx,PHRASE,style,fixed(b.room),FIT,id(ctx,"cut"))
        }
    }
    unspaced:f32
    for c in cases {
        b:=Built{c.spacing,math.ceil(whole)+1}
        input:=test_input()
        test_frame(&ctx,&input,build,&b)
        test_frame(&ctx,&input,build,&b)
        fit:=test_rect(t,&ctx,id(&ctx,"fit"))
        if c.spacing==0 {unspaced=fit.w}
        testing.expectf(t,test_near(fit.w-unspaced,f32(len(PHRASE))*c.spacing*SIZE,1),"%s: on one line it is %v wide, %v without spacing",c.name,fit.w,unspaced)
        lines:[4]string
        count:=test_text_lines(&ctx,id(&ctx,"wrap"),lines[:])
        testing.expectf(t,(count>1)==(c.spacing>0),"%s: %d lines in the width of the text without spacing",c.name,count)
        t_:=&ctx.layout
        leaf:=&t_.texts[t_.nodes[layout_index(t_,id(&ctx,"cut"))].text]
        testing.expectf(t,t_.lines[leaf.lines_first].cut==(c.spacing>0),"%s: an ellipsis only where the spacing widens it",c.name)
    }
    // Each glyph is drawn spacing further than the one before it.
    lefts :: proc(ctx:^Context,spacing:f32) -> (x:[4]f32,count:int) {
        frame_begin(ctx,test_input())
        draw_text(ctx,"FIRE",0,0,SIZE,{255,255,255,255},0,spacing)
        frame:=frame_end(ctx)
        for i:=0;i+6<=len(frame.vertices) && count<4;i+=6 {
            if quad_kind(frame.vertices[i].quad)!=.Glyph {continue}
            x[count]=frame.vertices[i].position.x
            count+=1
        }
        return
    }
    plain,plain_count:=lefts(&ctx,0)
    spaced,spaced_count:=lefts(&ctx,0.25)
    testing.expect(t,plain_count==4 && spaced_count==4,"the glyphs of FIRE are drawn")
    for i in 0..<4 {testing.expectf(t,test_near(spaced[i]-plain[i],f32(i)*0.25*SIZE,0.5),"glyph %d is %v further, not %v",i,spaced[i]-plain[i],f32(i)*0.25*SIZE)}
}
