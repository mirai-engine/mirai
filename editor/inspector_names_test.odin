package editor

import "core:testing"
import "mirai:core"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:ui"

@(private="file")
Named_Value :: struct {
    clip:[16]u8 `mirai:"text,names=clip"`,
    bone:struct {path:[16]u8 `mirai:"text,names=clip"`},
    modes:u32 `mirai:"names=mode"`,
    other:[16]u8 `mirai:"text,names=nobody"`,
}

@(private="file")
names_test_list :: proc(q:Names_Query) -> ([]string,bool) {
    @(static,rodata) clips:=[]string{"Idle","Run"}
    @(static,rodata) modes:=[]string{"","walking","flying"}
    switch q.kind {
    case "clip": return clips,true
    case "mode": return modes,true
    }
    return nil,false
}

// A text that names something is a list of the names there are, one gone shows as missing, and an
// integer shows its named bits; a kind nobody lists stays a text.
@(test)
a_field_that_names_something_lists_the_names :: proc(t:^testing.T) {
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx)) {return}
    defer ui.context_destroy(&ctx)
    gui:=Editor_Ui{ctx=&ctx}
    inspector:Inspector
    world:core.World_Info
    s:=new(Session);defer free(s)
    s.gui,s.inspector,s.info=&gui,&inspector,&world
    value,defaults:Named_Value
    base.text_set(value.clip[:],"Walk")
    schema:serial.Schema
    serial.schema_init(&schema,context.temp_allocator)
    index,_:=serial.schema_add(&schema,Named_Value)
    source:=Held_Values{names=names_test_list}
    c:=Inspect{s=s,w={info=&world},held=1,source=&source,schema=&schema,of=index,value=cast([^]u8)&value,defaults=cast([^]u8)&defaults,size=size_of(Named_Value),width=300}
    frame :: proc(t:^testing.T,ctx:^ui.Context,c:^Inspect,input:ui.Input) {
        input:=input
        input.size,input.dt={400,600},1.0/60
        ui.frame_begin(ctx,input)
        if ui.box(ctx,{width=ui.fixed(300),height=ui.FIT,direction=.Column}) {
            for field in serial.schema_fields(c.schema,c.of) {field_row(c,field,field.name,uintptr(field.offset),0)}
        }
        output:=ui.frame_end(ctx)
        testing.expect(t,!output.overflow && ctx.stats.layout_errors==0)
    }
    click :: proc(t:^testing.T,ctx:^ui.Context,c:^Inspect,id:ui.Id) {
        rect,found:=ui.widget_rect(ctx,id)
        if !testing.expect(t,found) {return}
        at:=ui.rect_center(rect)
        frame(t,ctx,c,{pointer=at})
        frame(t,ctx,c,{pointer=at,down={.Left},pressed={.Left}})
        frame(t,ctx,c,{pointer=at,released={.Left}})
        frame(t,ctx,c,{pointer=at})
    }
    for _ in 0..<2 {frame(t,&ctx,&c,{pointer_absent=true})}
    shows :: proc(ctx:^ui.Context,text:string) -> bool {
        for &paint in ctx.paints[:ctx.paint_count] {if paint.text==text {return true}}
        return false
    }
    testing.expect(t,shows(&ctx,"Walk (missing)"))
    field_id:=ui.id(&ctx,"name",int(offset_of(Named_Value,clip))+1)
    click(t,&ctx,&c,field_id)
    testing.expect(t,shows(&ctx,"Idle") && shows(&ctx,"Run"))
    // Enter takes what the search leaves.
    typed:=ui.Input{pointer_absent=true,text_count=2}
    typed.text[0],typed.text[1]='r','u'
    frame(t,&ctx,&c,typed)
    frame(t,&ctx,&c,{pointer_absent=true,keys_pressed={.Enter}})
    frame(t,&ctx,&c,{pointer_absent=true})
    testing.expect_value(t,base.text_get(value.clip[:]),"Run")
    // A struct of one name is one row under its own label.
    _,nested:=ui.widget_rect(&ctx,ui.id(&ctx,"name",int(offset_of(Named_Value,bone))+1))
    testing.expect(t,nested && shows(&ctx,"bone") && !shows(&ctx,"Path"))
    // Bit 0 has no name, so the first box is that of walking.
    click(t,&ctx,&c,ui.id_derive(&ctx,ui.id(&ctx,"name_bits",int(offset_of(Named_Value,modes))+1),"member",1))
    testing.expect_value(t,value.modes,u32(2))
    _,plain:=ui.widget_rect(&ctx,ui.id(&ctx,"text",int(offset_of(Named_Value,other))+1))
    testing.expect(t,plain)
}

// A field shows by the enum its mode names, or by the field mode of its struct; one that names no enum always does.
@(test)
a_field_shows_by_the_enum_its_mode_names :: proc(t:^testing.T) {
    Model :: enum u8 {Constant,Linear,Polynomial}
    Fluid :: struct {mode:Model,density_model:Model,density:f32}
    schema:serial.Schema;serial.schema_init(&schema);defer serial.schema_destroy(&schema)
    index,_:=serial.schema_add(&schema,Fluid)
    type:=schema.types[index]
    fields:=schema.fields[type.first:][:type.count]
    value:=Fluid{mode=.Constant,density_model=.Linear}
    c:=Inspect{schema=&schema,value=cast([^]u8)&value,size=size_of(value)}
    for x in ([]struct {modes:string,shows:bool}{
        {"density_model:Linear|Polynomial",true},{"density_model:Constant",false},{"density_model:Polynomial",false},
        {"Constant",true},{"Linear|Polynomial",false},{"density:Linear",true},{"absent:Linear",true},
    }) {
        testing.expectf(t,mode_shows(&c,fields,0,x.modes)==x.shows,"%s: shows %v",x.modes,!x.shows)
    }
}
