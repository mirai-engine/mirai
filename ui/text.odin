package ui

import "core:math"
import "core:unicode/utf8"

// Text is one leaf of the layout: spans of words in their styles, with boxes
// in their lines, which the layout measures once for what they say, breaks
// into lines at the width it gives the leaf and whose height it takes in the
// same frame. A label, a block of text, rich text and Markdown are this leaf
// with different spans.

// What a span of a text is drawn with. size 0: the font, the size and the
// color of its text.
Text_Span :: struct {
    font:u8,
    size:f32,
    color:Color,
    decoration:Text_Decorations,
    back:Color,   // behind it, as tall as height, or as its line when height is 0
    radius:f32,   // of the corners of back
    pad:f32,      // a chip: room beside its text, half on each side, which does not break at spaces
    height:f32,   // of a chip
    icon:Icon,    // of a chip: before its text, as large as it and 6 units from it
    edge:Color,   // of a chip: its outline
    solid:bool,   // its text breaks at no space, only where each line ends (code)
    spacing:f32,  // em of letter spacing; 0: that of its text
}

// The text being built between text_begin and text_end.
@(private)
Text_Open :: struct {
    open,measure,hits,selectable:bool,
    style:Text_Style,
    text_mark:int, // a measurement gives the bytes of its spans back at the end
}

@(private)
text_line_size :: proc(size,height:f32) -> f32 {
    line:=size*(height if height>0 else TEXT_LINE)
    if whole:=math.round(line);abs(line-whole)<1e-3 && whole>0 {return whole}
    return line
}

// Starts a text of a style: the spans put until text_end are what it says.
// line: the box of its lines when the style does not say it. measure: nothing
// is built; end it with text_end_height. False when the frame has no room for
// it, and then the spans and the end do nothing.
text_begin :: proc(ctx:^Context,style:Text_Style,line:f32=0,measure:=false) -> bool {
    o:=&ctx.text_open
    if o.open {ctx.stats.layout_errors+=1;return false}
    t:=&ctx.layout
    if measure {
        // Before the layout of the frame starts, its rows are free.
        if !ctx.layout_started {t.text_count,t.span_count=0,0}
    } else {
        if ctx.skipped>0 || ctx.elements+ELEMENT_RESERVE>=ctx.max_elements {
            if ctx.skipped==0 {ctx.stats.dropped_elements+=1}
            return false
        }
        layout_start(ctx)
    }
    box:=line if line>0 else text_line_size(style.size,style.line_height)
    desc:=Layout_Text_Desc{size=style.size,line=box,wrap=style.wrap,ellipsis=style.ellipsis,align_x=style.align_x,align_y=style.align_y}
    if !layout_text_begin(t,desc) {
        ctx.stats.dropped_elements+=1
        return false
    }
    o^={open=true,measure=measure,style=style,text_mark=ctx.text_length}
    return true
}

@(private)
text_put :: proc(ctx:^Context,s:Layout_Span) {
    o:=&ctx.text_open
    s:=s
    if s.size<=0 {s.font,s.size,s.color=o.style.font,o.style.size,o.style.color}
    if s.spacing==0 {s.spacing=o.style.letter_spacing}
    // Italics are drawn with the italic of the font when it has one, its glyphs leaning otherwise.
    if o.style.italic && !s.box {s.decoration+={.Italic}}
    if .Italic in s.decoration {
        if italic:=ctx.font.italics[s.font] if int(s.font)<len(ctx.font.italics) else 0;italic!=0 && int(italic)<ctx.font.font_count {s.font=italic;s.decoration-={.Italic}}
    }
    t:=&ctx.layout
    // Every span after the first takes the room of an element.
    if !o.measure && t.texts[t.text_count].spans_len>0 {
        if ctx.elements+ELEMENT_RESERVE>=ctx.max_elements {ctx.stats.dropped_elements+=1;return}
        ctx.elements+=1
    }
    o.hits||=s.widget!=0
    if !layout_text_span(t,&ctx.font,s) {ctx.stats.dropped_elements+=1}
}

// The widget the last interact registered for id, plus one: what a span of a
// text gives its pieces to.
@(private)
text_widget :: proc(ctx:^Context,id:Id) -> i32 {
    if id==0 || ctx.widget_count==0 || ctx.widgets[ctx.widget_count-1].id!=id {return 0}
    return i32(ctx.widget_count)
}

// Words of the text begun, in its style or in that of span.
text_span :: proc(ctx:^Context,content:string,span:Text_Span={}) {
    text_span_widget(ctx,content,span,0)
}
// Words of the text begun that take the pointer as the widget id, on every
// line they end up on: a link.
text_link :: proc(ctx:^Context,id:Id,content:string,span:Text_Span={}) -> Interaction {
    if !ctx.text_open.open || ctx.text_open.measure {
        text_span(ctx,content,span)
        return {}
    }
    it:=interact(ctx,id)
    text_span_widget(ctx,content,span,text_widget(ctx,id))
    return it
}
@(private)
text_span_widget :: proc(ctx:^Context,content:string,span:Text_Span,widget:i32) {
    o:=&ctx.text_open
    if !o.open || content=="" {return}
    stored:=text_store(ctx,content)
    if stored!="" {text_put(ctx,{text=stored,look=span,widget=widget})}
}
// Room as wide as a space of the text begun, where a word ends: what joins two
// lines of its source.
text_space :: proc(ctx:^Context) {
    o:=&ctx.text_open
    if !o.open {return}
    text_put(ctx,{width=text_width(&ctx.font," ",o.style.size,int(o.style.font),o.style.letter_spacing)})
}
// A box in the line of the text begun, which does not break: an image, a
// pill. gap: room after it. After interact(ctx,id), it takes the pointer as
// that widget.
text_box :: proc(ctx:^Context,width,height:f32,paint:Paint,id:Id=0,gap:f32=0) {
    o:=&ctx.text_open
    if !o.open {return}
    s:=Layout_Span{box=true,width=width,gap=gap,look={height=height}}
    if !o.measure {s.paint,s.widget=paint_add(ctx,paint),text_widget(ctx,id)}
    text_put(ctx,s)
}

// Ends the text begun as an element of layout. reveal: the part of its
// characters drawn, 0 to 1, each where the whole text puts it. fade: width
// in layout units over which a line wider than the element fades at its end.
text_end :: proc(ctx:^Context,layout:Layout={},id:Id=0,reveal:f32=1,fade:f32=0) {
    o:=&ctx.text_open
    if !o.open {return}
    o.open=false
    t:=&ctx.layout
    text:=&t.texts[t.text_count]
    if o.measure {
        t.span_count=int(text.spans_first)
        ctx.text_length=o.text_mark
        return
    }
    revealed:i32
    if reveal<1 {
        total:=0
        for &s in t.spans[text.spans_first:][:text.spans_len] {total+=1 if s.box else utf8.rune_count_in_string(s.text)}
        revealed=i32(math.round(f32(total)*max(reveal,0)))+1
    }
    paint:=paint_add(ctx,{kind=.None,style=o.style,fade=fade,revealed=revealed})
    if paint!=nil {
        words:=0
        for &s in t.spans[text.spans_first:][:text.spans_len] {if !s.box && s.text!="" {words+=1;paint.text=s.text}}
        if words!=1 {paint.text=""}
    }
    if !o.selectable {widget_add(ctx,id,{.Passive})}
    text.hits=o.hits
    if paint==nil || !layout_text_end(t,&ctx.font,{id=id,layout=layout,custom=paint}) {
        t.span_count=int(text.spans_first)
        ctx.stats.dropped_elements+=1
        return
    }
    ctx.elements+=1
}
// FIT keeps the widest word. A constrained width can break inside it.
text_end_height :: proc(ctx:^Context,width:f32,fit:=true) -> f32 {
    o:=&ctx.text_open
    if !o.open {return 0}
    o.open=false
    t:=&ctx.layout
    text:=&t.texts[t.text_count]
    room:=width if width>0 else 0
    if fit {
        _,least:=layout_text_ask(t,&ctx.font,text)
        room=max(room,least)
    }
    height:=layout_text_wrap(t,&ctx.font,text,room,false)
    t.span_count=int(text.spans_first)
    if o.measure {ctx.text_length=o.text_mark}
    return context_whole(ctx,height)
}

// Text in a style inside a box of width by height. A FIT width is the width
// of the text on one line, and a text that wraps breaks down to its widest
// word when its parent is narrower; any other width is what the layout gives
// it, and the text breaks to it. A FIT height holds the lines it takes.
// reveal: the part of its characters drawn, 0 to 1, each where the whole text
// puts it (a typewriter).
text :: proc(ctx:^Context,content:string,style:Text_Style,width:Size=FIT,height:Size=FIT,id:Id=0,reveal:f32=1,selectable:=false) {
    if !text_begin(ctx,style) {return}
    if selectable {text_selectable(ctx,id)}
    text_span(ctx,content)
    text_end(ctx,{width=width,height=height},id,reveal)
}

// Height at the available width. Set fit=false for a GROW or fixed text.
text_height :: proc(ctx:^Context,content:string,style:Text_Style,width:f32,fit:=true) -> f32 {
    if !text_begin(ctx,style,measure=true) {return 0}
    // This single span is consumed before the caller can reuse its buffer.
    if content!="" {text_put(ctx,{text=content})}
    return text_end_height(ctx,width,fit)
}

// The style of the running text of the editor: wrapped, its lines
// PARAGRAPH_LINE sizes apart in whole units. size: font_small when 0; color:
// text_muted when transparent.
prose :: proc(ctx:^Context,size:f32=0,color:Color={},font:u8=0) -> Text_Style {
    size:=size if size>0 else metric(ctx,"font_small")
    return {font=font,size=size,color=color if color!={} else tone(ctx,"text_muted"),wrap=.Words,line_height=math.floor(size*PARAGRAPH_LINE)/size}
}

// ---------------------------------------------------------------- drawing

// The characters a text says before a piece, a box counting as one.
@(private)
text_chars_before :: proc(t:^Layout_Tree,text:^Layout_Text,piece:^Layout_Piece) -> int {
    count:=0
    for &s in t.spans[text.spans_first:piece.span] {count+=1 if s.box else utf8.rune_count_in_string(s.text)}
    return count+utf8.rune_count_in_string(t.spans[piece.span].text[:piece.start])
}

// The style a piece of a span is drawn in.
@(private)
text_piece_style :: #force_inline proc(p:^Paint,s:^Layout_Span) -> (style:Text_Style,decoration:Text_Decorations) {
    style=p.style
    style.font,style.size,style.color,style.letter_spacing=s.font,s.size,s.color,s.spacing
    return style,p.decoration+s.decoration
}

// Draws a line of a text where the layout placed it.
@(private)
text_draw_line :: proc(ctx:^Context,n:^Layout_Node,index:i32) {
    p:=cast(^Paint)n.custom
    if p==nil || p.hidden {return}
    t:=&ctx.layout
    text:=&t.texts[n.text]
    line:=&t.lines[index]
    pieces:=t.pieces[line.pieces_first:][:line.pieces_len]
    font:=&ctx.font
    r:=n.box
    limit:=int(p.revealed)-1
    if limit==0 {return}
    paint_select(ctx,p.surface,p.scope)
    x:=line.x
    // A line that is cut ends in an ellipsis, in the style of the piece it is
    // cut in: after as much of its text as leaves it room (cut_length), or in
    // the place of a box that does not.
    cut_piece,cut_length:=-1,0
    cut_width:f32
    if line.cut {
        for &piece,i in pieces {
            s:=&t.spans[piece.span]
            style,_:=text_piece_style(p,s)
            dots:=text_width(font,ELLIPSIS,style.size,int(style.font),style.letter_spacing)
            room:=r.w-dots-piece.x
            last:=i==len(pieces)-1
            cut_piece=i
            if s.box {
                fits:=piece.width<=room
                cut_length,cut_width=1 if fits else 0,piece.width if fits else 0
                if !fits || last {break}
                continue
            }
            shown:=s.text[piece.start:][:piece.length]
            cut_length,cut_width=text_prefix(font,shown,style.size,room-s.pad,int(style.font),style.letter_spacing)
            cut_width+=s.pad
            if cut_length<len(shown) || last {
                x=r.x+align_offset(text.align_x,r.w-(piece.x+cut_width+dots))
                break
            }
        }
    }
    wide:=line.width>r.w+LAYOUT_EPSILON
    clipped:=wide || text.height>r.h+LAYOUT_EPSILON
    d:=&ctx.draw
    fade:=d.fade
    if clipped {
        if p.fade>0 && wide {
            d.fade={r.x+r.w-p.fade,r.x+r.w}
            clip_push(ctx,r)
        } else {
            margin:=p.style.outline+max(abs(p.style.shadow.x),abs(p.style.shadow.y))+(p.style.size*TEXT_ITALIC if .Italic in p.decoration else 0)
            clip_push(ctx,{r.x-margin,r.y-margin,r.w+2*margin,r.h+2*margin})
        }
    }
    defer if clipped {
        clip_pop(ctx)
        d.fade=fade
    }
    for &piece,i in pieces {
        s:=&t.spans[piece.span]
        left:=-1
        if limit>0 {
            left=limit-text_chars_before(t,text,&piece)
            if left<=0 {return}
        }
        style,decoration:=text_piece_style(p,s)
        px,py:=x+piece.x,line.y+piece.y
        if s.box {
            if (cut_piece!=i || cut_length>0) && s.paint!=nil {
                paint_draw(ctx,{px,py,piece.width,s.height if s.height>0 else line.height},s.paint)
            }
            if cut_piece==i {
                draw_text_decorated(ctx,ELLIPSIS,px+cut_width,line.y+text_leading(style.size,line.height),style,decoration)
                return
            }
            continue
        }
        high:=s.height if s.height>0 else line.height
        chip:=Rect{px,line.y+(line.height-high)*0.5,piece.width,high}
        if s.back[3]>0 {draw_rounded(ctx,chip,s.radius,s.back)}
        if s.edge[3]>0 {draw_shape(ctx,chip,{stroke=s.edge,stroke_width=1.5,radii={s.radius,s.radius,s.radius,s.radius}})}
        // A chip wider than its line shows what fits in it.
        narrowed:=s.pad>0 && piece.width<s.width-LAYOUT_EPSILON
        if narrowed {clip_push(ctx,chip)}
        defer if narrowed {clip_pop(ctx)}
        end:=px+cut_width
        if s.pad>0 {
            px+=s.pad*0.5
            py+=text_leading(style.size,s.height if s.height>0 else style.size*TEXT_LINE)
        }
        if s.icon!=.None {
            draw_icon(ctx,s.icon,{px,line.y+(line.height-style.size)*0.5,style.size,style.size},style.color)
            px+=style.size+6
        }
        shown:=s.text[piece.start:][:piece.length]
        whole:=true
        if cut_piece==i {shown=shown[:cut_length]}
        if left>=0 {
            count:=0
            for _,at in shown {
                if count==left {shown,whole=shown[:at],false;break}
                count+=1
            }
        }
        if n.text==ctx.selection.row {
            sel:=&ctx.selection
            offset:=selection_offset(t,text,&piece)
            lo:=clamp(min(sel.anchor,sel.cursor)-offset,0,len(shown))
            hi:=clamp(max(sel.anchor,sel.cursor)-offset,0,len(shown))
            if hi>lo {
                start:=text_width(font,shown[:lo],style.size,int(style.font),style.letter_spacing)
                end:=text_width(font,shown[:hi],style.size,int(style.font),style.letter_spacing)
                draw_rect(ctx,{px+start,line.y,end-start,line.height},color_alpha(style.color,style.color.a/3))
            }
        }
        draw_text_decorated(ctx,shown,px,py,style,decoration)
        if cut_piece==i {
            if whole {draw_text_decorated(ctx,ELLIPSIS,end,py,style,decoration)}
            return
        }
        // A line that breaks at a soft hyphen draws it as a hyphen.
        if whole && i==len(pieces)-1 && shown!="" && text_mark(shown,len(shown))==2 {
            draw_text_decorated(ctx,"-",px+text_width(font,shown,style.size,int(style.font),style.letter_spacing),py,style,decoration)
        }
    }
}

// After the layout: the pieces of the spans that take the pointer are the
// widgets of their spans, one for each piece on each line.
@(private)
text_widgets_place :: proc(ctx:^Context) {
    t:=&ctx.layout
    ctx.widget_pieces=ctx.widget_count
    for &text in t.texts[:t.text_count] {
        if !text.hits {continue}
        for &line in t.lines[text.lines_first:][:text.shown] {
            for &piece in t.pieces[line.pieces_first:][:line.pieces_len] {
                s:=&t.spans[piece.span]
                widget:=s.widget
                if widget==0 {continue}
                rect:=Rect{line.x+piece.x,line.y,piece.width,line.height}
                w:=&ctx.widgets[widget-1]
                if w.rect.h==0 {
                    w.paint_order=t.nodes[text.node].paint_order
                    w.rect=rect
                    continue
                }
                if ctx.widget_count>=len(ctx.widgets) {ctx.stats.dropped_widgets+=1;continue}
                other:=w^
                other.rect,other.piece_of=rect,widget
                ctx.widgets[ctx.widget_count]=other
                ctx.widget_count+=1
            }
        }
    }
}

// Selection follows the laid out pieces, including wraps and mixed faces. Its byte
// offsets count visible span text, so neither markup nor inline images reach copy.
@(private)
Text_Selection :: struct {
    id:Id,
    row:i32,
    anchor,cursor:int,
    pointer:[2]f32,
    pressed,drag:bool,
}

@(private)
text_selectable :: proc(ctx:^Context,id:Id) {
    if id==0 || !ctx.text_open.open || ctx.text_open.measure {return}
    ctx.text_open.selectable=true
    selection_input(ctx,id,interact(ctx,id,{.Focusable}))
}

@(private)
selection_input :: proc(ctx:^Context,id:Id,it:Interaction) {
    if it.hot || it.active {ctx.cursor=.Text}
    if it.pressed {focus_set(ctx,id)}
    if ctx.focus!=id || ctx.disabled_depth>0 || ctx.invisible>0 {return}
    sel:=&ctx.selection
    if sel.id!=id {sel^={id=id}}
    sel.row=i32(ctx.layout.text_count)
    sel.pointer=ctx.pointer
    sel.pressed,sel.drag=it.pressed,it.active && ctx.pointer!=ctx.press
}

@(private)
selection_offset :: proc(t:^Layout_Tree,text:^Layout_Text,piece:^Layout_Piece) -> int {
    at:=int(piece.start)
    for &s in t.spans[text.spans_first:piece.span] {at+=len(s.text)}
    return at
}

@(private)
selection_hit :: proc(ctx:^Context,text:^Layout_Text,point:[2]f32,cell:bool) -> int {
    t:=&ctx.layout
    at:=0
    for &line in t.lines[text.lines_first:][:text.shown] {
        for &piece in t.pieces[line.pieces_first:][:line.pieces_len] {
            s:=&t.spans[piece.span]
            x:=point.x-line.x-piece.x
            at=selection_offset(t,text,&piece)
            if point.y<line.y+line.height && x<=piece.width {
                return at+text_index_at(&ctx.font,s.text[piece.start:][:piece.length],s.size,x,cell,int(s.font),s.spacing)
            }
            at+=int(piece.length)
        }
        if point.y<line.y+line.height {break}
    }
    return at
}

@(private)
selection_place :: proc(ctx:^Context) {
    sel,t:=&ctx.selection,&ctx.layout
    if sel.row<0 || int(sel.row)>=t.text_count || ctx.focus!=sel.id {sel.row=-1;return}
    text:=&t.texts[sel.row]
    spans:=t.spans[text.spans_first:][:text.spans_len]
    total:=0
    for &s in spans {total+=len(s.text)}
    if total==0 {sel.anchor,sel.cursor=0,0;return}
    // The frame owns every span. Only a word selection or copy needs a contiguous string.
    word:=sel.pressed && ctx.input.clicks==2
    keys:=.Primary in ctx.input.modifiers && (.C in ctx.input.keys_pressed || .A in ctx.input.keys_pressed)
    value:string
    if word || keys {
        if len(spans)==1 {value=spans[0].text} else {
            buf:=text_reserve(ctx,total)
            if len(buf)<total {return}
            at:=0
            for &s in spans {at+=copy(buf[at:],s.text)}
            value=string(buf)
        }
    }
    for pos in ([2]^int{&sel.anchor,&sel.cursor}) {
        pos^=min(pos^,total)
        if value!="" {for pos^>0 && pos^<total && value[pos^]&0xc0==0x80 {pos^-=1}}
    }
    if sel.pressed {
        at:=selection_hit(ctx,text,sel.pointer,word)
        selection_press(ctx,&sel.anchor,&sel.cursor,at,total,word,value)
    } else if sel.drag {sel.cursor=selection_hit(ctx,text,sel.pointer,false)}
    if keys {selection_keys(ctx,value,&sel.anchor,&sel.cursor,false)}
}
