package editor

import "core:fmt"
import "core:unicode"
import "core:unicode/utf8"
import "mirai:ui"

// Shared tokens and layout primitives for the launcher views
// (Projects, New Project, Explore, Friends, Teams, Account, Settings).

// Semantic field and control widths; no launcher text input spans full width.
LAUNCHER_SEARCH_WIDTH   :: f32(207)
LAUNCHER_SEARCH_COMPACT :: f32(156)
LAUNCHER_FIELD_SHORT    :: f32(288)
LAUNCHER_FIELD_PATH     :: f32(328)
LAUNCHER_ICON_BUTTON    :: f32(32)
LAUNCHER_HEADER_HEIGHT  :: f32(35)
LAUNCHER_ROW_HEIGHT     :: f32(52)

LAUNCHER_PANEL  :: ui.Color{0x14,0x15,0x1c,255}
LAUNCHER_WELL   :: ui.Color{0x0d,0x0e,0x14,255}
LAUNCHER_LINE   :: ui.Color{0x25,0x28,0x33,255}
LAUNCHER_CARD   :: ui.Color{0x1b,0x1d,0x26,255}
LAUNCHER_FIELD  :: ui.Color{0x26,0x28,0x32,255}
LAUNCHER_DIM    :: ui.Color{0x9f,0xa6,0xba,255}
LAUNCHER_AVATAR :: ui.Color{0xbe,0xc4,0xd5,255}
LAUNCHER_RING   :: ui.Color{0x35,0x3a,0x4a,255}
LAUNCHER_HOVER  :: ui.Color{0x31,0x35,0x46,255}
LAUNCHER_BODY   :: ui.Color{0xc3,0xc8,0xd9,255}
LAUNCHER_ONLINE :: ui.Color{0x68,0xd5,0xa3,255}
LAUNCHER_LINK   :: ui.Color{0xc4,0xb5,0xfd,255}
LAUNCHER_DISABLED :: ui.Color{0x32,0x34,0x42,255}

@(private)
launcher_button :: proc(ctx:^ui.Context,id:ui.Id,b:ui.Button,font:=u8(ui.FONT_REGULAR),
                        color:ui.Color={}) -> ui.Interaction {
    b:=b
    if b.variant=="" {b.variant="ghost"}
    if b.size==0 {b.size=13}
    if b.height==0 {b.height=32}
    if b.icon_size==0 {b.icon_size=17}
    if b.padding==0 && b.label!="" {b.padding=13}
    states:=ui.widget_states(ctx,id,b.active,b.disabled)
    look:=ui.sheet_look(ctx,"button",b.variant,states)
    look.radius,look.text.font=ui.padding_all(7),font
    look.text.letter_spacing=0.01
    if .Disabled not_in states {
        if color!={} {look.text.color=color}
        if b.variant=="field" {
            look.fill=.Hovered in states?LAUNCHER_HOVER:LAUNCHER_FIELD
            look.stroke,look.stroke_width=ui.color_alpha(ui.WHITE,16),1
        } else if b.variant=="ghost" {
            if b.active {look.fill=ui.tone(ctx,"accent_soft")}
            else if .Hovered in states {look.fill=LAUNCHER_FIELD}
        }
        if .Focused in states || .Pressed in states {look.stroke,look.stroke_width=ui.tone(ctx,"focus"),1}
    }
    b.look=&look
    return ui.button(ctx,id,b)
}

@(private)
launcher_primary :: proc(ctx:^ui.Context,id:ui.Id,label:string,icon:ui.Icon=.None,
                         disabled:=false) -> bool {
    states:=ui.widget_states(ctx,id,false,disabled)
    look:=ui.sheet_look(ctx,"button","accent",states)
    look.radius,look.text.font=ui.padding_all(7),ui.FONT_SEMIBOLD
    if .Disabled in states {look.fill,look.text.color=LAUNCHER_DISABLED,LAUNCHER_DIM}
    layout:=ui.Layout{width=ui.GROW,height=ui.fixed(40),gap=8,align_x=.Center,align_y=.Center}
    return ui.button(ctx,id,{label=label,icon=icon,icon_after=true,size=14,disabled=disabled,
                      look=&look,layout=&layout,holds=true}).clicked
}

@(private)
launcher_tab :: proc(ctx:^ui.Context,id:ui.Id,label:string,active:bool,count:=-1,
                     disabled:=false,height:f32=35) -> bool {
    it:=ui.interact(ctx,id,{.Disabled,.Passive} if disabled else {.Focusable})
    color:=LAUNCHER_DIM
    if active || it.hot || ctx.focus==id {color=ui.tone(ctx,"text")}
    if disabled {color=ui.color_faded(color)}
    if ui.box(ctx,{id=id,width=ui.FIT,height=ui.fixed(height),direction=.Column}) {
        if ui.box(ctx,{width=ui.FIT,height=ui.GROW,padding={1,2,1,0},gap=5,align_y=.Center}) {
            ui.label(ctx,label,14,color,font=active?ui.FONT_MEDIUM:ui.FONT_REGULAR)
            if count>=0 {ui.label(ctx,fmt.tprintf("%d",count),12,LAUNCHER_DIM)}
        }
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(2),fill=active?ui.tone(ctx,"accent"):ui.Color{}}) {}
    }
    return it.clicked
}

@(private)
launcher_search :: proc(ctx:^ui.Context,id:ui.Id,buffer:[]u8,length:^int,placeholder:string,
                        keep_caret:=false,width:f32=LAUNCHER_SEARCH_WIDTH) -> ui.Text_Result {
    focused:=ctx.edit.id==id || ctx.edit_request==id
    if ui.box(ctx,{width=ui.fixed(width),height=ui.fixed(32),
       fill=LAUNCHER_WELL,stroke=focused?ui.tone(ctx,"focus"):LAUNCHER_RING,stroke_width=1,
       radius=7,align_y=.Center}) {
        if ui.box(ctx,{width=ui.fixed(17),height=ui.fixed(17),
           float={to=.Parent,offset={11,7}}}) {
            ui.icon(ctx,ui.icon_user(u8(User_Icon.Search)),LAUNCHER_DIM,17)
        }
        return ui.text_field(ctx,id,buffer,length,{placeholder=placeholder,live=true,
            bare=true,padding=36,height=32,text={size=13},keep_caret=keep_caret})
    }
    return {}
}

// Square icon-only action button with tooltip and accessible label.
@(private)
launcher_icon_button :: proc(ctx:^ui.Context,id:ui.Id,icon:ui.Icon,label:string,variant:="ghost",
                             size:f32=LAUNCHER_ICON_BUTTON,danger:=false,active:=false,disabled:=false,tip:="") -> ui.Interaction {
    color:=ui.tone(ctx,"danger") if danger && ctx.hot==id else LAUNCHER_DIM
    return launcher_button(ctx,id,{icon=icon,icon_color=color,width=size,height=size,
        variant=variant,tip=tip if tip!="" else label,active=active,disabled=disabled})
}

// Standard overflow ("...") icon button opening popup anchored to itself.
@(private)
launcher_overflow_button :: proc(ctx:^ui.Context,id,popup:ui.Id,label:="More options",
                                 size:f32=LAUNCHER_ICON_BUTTON,disabled:=false) -> bool {
    if !launcher_icon_button(ctx,id,ui.icon_user(u8(User_Icon.More)),label,size=size,
                             active=ui.popup_is_open(ctx,popup),disabled=disabled).clicked {return false}
    rect,_:=ui.widget_rect(ctx,id)
    ui.popup_open(ctx,popup,rect)
    return true
}

// Constrained-width text input with label; defaults to LAUNCHER_FIELD_SHORT.
@(private)
launcher_field :: proc(ctx:^ui.Context,name:string,buffer:[]u8,length:^int,label:string,
                       hint:="",password:=false,width:=LAUNCHER_FIELD_SHORT) {
    if ui.box(ctx,{width=ui.grow(0,width),height=ui.FIT,direction=.Column,gap=6,padding={0,4,0,4}}) {
        ui.label(ctx,label,ui.metric(ctx,"font"),ui.tone(ctx,"text"),font=ui.FONT_MEDIUM)
        id:=ui.id(ctx,name)
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(35),fill=LAUNCHER_WELL,radius=6,
           stroke=ctx.edit.id==id?ui.tone(ctx,"focus"):LAUNCHER_RING,stroke_width=1}) {
            ui.text_field(ctx,id,buffer,length,{placeholder=hint,live=true,height=35,
                          password=password,bare=true,padding=10,text={size=14}})
        }
    }
}

// Constrained-width vertical column for launcher forms and confirmation strips.
@(private,deferred_in=launcher_form_end)
launcher_form :: proc(ctx:^ui.Context,max_width:f32=LAUNCHER_FIELD_PATH,gap:f32=8) -> bool {
    ui.box_begin(ctx,{width=ui.grow(0,max_width),height=ui.FIT,direction=.Column,gap=gap})
    return true
}
@(private) launcher_form_end :: proc(ctx:^ui.Context,max_width:f32=LAUNCHER_FIELD_PATH,gap:f32=8) {ui.box_end(ctx,{})}

// The header leaves the right edge for the actions of this page.
@(private,deferred_in=launcher_header_end)
launcher_header :: proc(ctx:^ui.Context,title:string,back:^bool=nil,back_id:ui.Id=0,back_tip:="") -> bool {
    ui.box_begin(ctx,{width=ui.GROW,height=ui.fixed(LAUNCHER_HEADER_HEIGHT),gap=8,align_y=.Center})
    if back!=nil && launcher_icon_button(ctx,back_id,ui.icon_user(u8(User_Icon.Back)),back_tip,size=30).clicked {back^=false}
    ui.label(ctx,title,22,ui.tone(ctx,"text"),font=ui.FONT_SEMIBOLD,spacing=-0.7/22)
    ui.spacer(ctx)
    return true
}
@(private) launcher_header_end :: proc(ctx:^ui.Context,title:string,back:^bool=nil,back_id:ui.Id=0,back_tip:="") {ui.box_end(ctx,{})}

@(private)
launcher_section_head :: proc(ctx:^ui.Context,title:string,count:=-1) {
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(28),gap=8,align_y=.Center}) {
        ui.label(ctx,title,ui.metric(ctx,"font_heading"),ui.tone(ctx,"text"),0,font=ui.FONT_SEMIBOLD,fade=true)
        if count>=0 {ui.label(ctx,fmt.tprintf("%d",count),ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))}
    }
}

// Centered empty-state container; place optional action controls inside the block.
@(private,deferred_in=launcher_empty_end)
launcher_empty_box :: proc(ctx:^ui.Context,icon:ui.Icon,title:string,height:f32=190,icon_size:f32=32,muted:=true) -> bool {
    ui.box_begin(ctx,{width=ui.GROW,height=ui.fixed(height),direction=.Column,gap=14,align_x=.Center,align_y=.Center})
    ui.icon(ctx,icon,ui.tone(ctx,"text_faint"),icon_size)
    ui.label(ctx,title,ui.metric(ctx,"font_heading"),ui.tone(ctx,muted?"text_muted":"text"),font=ui.FONT_SEMIBOLD)
    return true
}
@(private) launcher_empty_end :: proc(ctx:^ui.Context,icon:ui.Icon,title:string,height:f32=190,icon_size:f32=32,muted:=true) {ui.box_end(ctx,{})}
@(private) launcher_empty :: proc(ctx:^ui.Context,icon:ui.Icon,title:string) {if launcher_empty_box(ctx,icon,title) {}}

// Two-line card/row header: semibold title with optional muted or danger subtitle.
@(private)
launcher_identity :: proc(ctx:^ui.Context,title,subtitle:string,title_tone:="text",subtitle_tone:="text_muted",
                          title_size:f32=0,subtitle_size:f32=0,gap:f32=3) {
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=gap}) {
        size:=title_size if title_size>0 else 15
        ui.text(ctx,title,{size=size,font=ui.FONT_SEMIBOLD,letter_spacing=-0.22/size,
            color=ui.tone(ctx,title_tone),ellipsis=true,align_y=.Center},ui.GROW,ui.fixed(size+3))
        if subtitle!="" {
            small:=subtitle_size if subtitle_size>0 else 12
            tone:=LAUNCHER_DIM if subtitle_tone=="text_muted" else ui.tone(ctx,subtitle_tone)
            ui.text(ctx,subtitle,{size=small,color=tone,ellipsis=true,align_y=.Center},
                    ui.GROW,ui.fixed(small+3))
        }
    }
}

// The thumbnail atlas contains square images. Crop the center without stretching it.
@(private)
launcher_cover :: proc(ctx:^ui.Context,width,height:f32,image:ui.Quad,fallback:ui.Icon,
                       radius:f32=8,active:=false,fluid:=false) {
    empty :: ui.Color{0x72,0x7b,0x94,255}
    frame:=ui.Box{width=ui.fixed(width),height=ui.fixed(height),align_x=.Center,
        align_y=.Center,radius=radius}
    if fluid {frame.width,frame.height,frame.aspect=ui.GROW,ui.FIT,width/height}
    if ui.box(ctx,frame) {
        if image.kind==.Solid {
            if ui.box(ctx,{width=ui.GROW,height=ui.GROW,align_x=.Center,align_y=.Center,
               fill=LAUNCHER_CARD,stroke=active?ui.tone(ctx,"accent"):LAUNCHER_LINE,stroke_width=active?2:1,radius=radius}) {
                ui.icon(ctx,fallback,empty,fluid?30:min(30,height*0.47))
            }
        } else {
            if ui.box(ctx,{width=ui.GROW,height=ui.GROW,image=image,image_fit=.Cover,
               image_size={1,1},fill=ui.WHITE,layer={enabled=true,opacity=1,radius=radius}}) {
                if ui.box(ctx,{width=ui.GROW,height=ui.GROW,radius=radius,
                   stroke=active?ui.tone(ctx,"accent"):ui.color_alpha(ui.WHITE,14),
                   stroke_width=active?2:1}) {}
            }
        }
    }
}

@(private)
launcher_team_icon :: proc(ctx:^ui.Context) {
    if ui.box(ctx,{width=ui.fixed(42),height=ui.fixed(42),align_x=.Center,align_y=.Center,
       stroke=LAUNCHER_RING,stroke_width=1,radius=9}) {
        ui.icon(ctx,ui.icon_user(u8(User_Icon.Teams)),LAUNCHER_AVATAR,22)
    }
}

@(private)
launcher_tile :: proc(ctx:^ui.Context,name:string,side:f32,missing:=false,image:ui.Quad={},
                      online:=false,fill:ui.Color={},ink:=LAUNCHER_AVATAR) {
    if image.kind!=.Solid || name=="" || missing {
        launcher_cover(ctx,side,side,missing?ui.Quad{}:image,ui.icon_user(u8(User_Icon.Folder_Outline)))
        return
    }
    if ui.box(ctx,{width=ui.fixed(side),height=ui.fixed(side),align_x=.Center,align_y=.Center,
       fill=fill,stroke=LAUNCHER_RING,stroke_width=fill=={}?1:0,radius=side/2}) {
        initials:=ui.text_reserve(ctx,8)
        length,count:=0,0
        start:=true
        for r in name {
            if r==' ' {start=true;continue}
            if !start {continue}
            bytes,n:=utf8.encode_rune(unicode.to_upper(r))
            length+=copy(initials[length:],bytes[:n])
            count+=1
            if count==2 {break}
            start=false
        }
        ui.label(ctx,ui.text_commit(ctx,string(initials[:length])),min(24,side*0.34),ink,
                 font=ui.FONT_SEMIBOLD)
        if online {
            if ui.box(ctx,{width=ui.fixed(12),height=ui.fixed(12),radius=6,
               float={to=.Parent,anchor=.Bottom_Right,pivot=.Bottom_Right,offset={2,1}},
               fill=LAUNCHER_ONLINE,stroke=LAUNCHER_PANEL,stroke_width=2}) {}
        }
    }
}

@(private) launcher_tile_visible :: proc(ctx:^ui.Context,id:ui.Id) -> bool {
    rect,known:=ui.widget_rect(ctx,id)
    return !known || rect.y+rect.h>=0 && rect.y<=ctx.size.y
}
@(private) launcher_divider :: proc(ctx:^ui.Context) {if ui.box(ctx,{width=ui.GROW,height=ui.fixed(1),fill=LAUNCHER_LINE}) {}}
@(private) launcher_count_text :: proc(count:int) -> string {return count>0?fmt.tprintf("%d",count):""}

@(private)
launcher_checkbox_row :: proc(ctx:^ui.Context,id:ui.Id,value:^bool,label:string,disabled:=false) -> bool {
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(32),gap=10,align_y=.Center}) {
        changed:=ui.checkbox(ctx,id,value,disabled=disabled)
        ui.label(ctx,label,ui.metric(ctx,"font"))
        return changed
    }
    return false
}

@(private)
launcher_modal_actions :: proc(ctx:^ui.Context,cancel_id,confirm_id:ui.Id,confirm_label:string,
                               confirm_variant:="danger",disabled:=false) -> (cancelled,confirmed:bool) {
    h:=ui.metric(ctx,"control")
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(h),gap=8,align_x=.End,align_y=.Center}) {
        cancelled=launcher_button(ctx,cancel_id,{label="Cancel",variant="field",width=90,height=h,center=true}).clicked
        confirmed=launcher_button(ctx,confirm_id,{label=confirm_label,variant=confirm_variant,height=h,center=true,disabled=disabled}).clicked
    }
    return
}
