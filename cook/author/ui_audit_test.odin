package author

import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:std/base"

@(test)
ui_audit_includes_binding_failures_and_continues_with_valid_documents :: proc(t:^testing.T) {
    info:core.World_Info
    p:=Project{info=&info}
    p.assets={&p.registry,&p.types}
    if !testing.expect(t,asset.registry_init(&p.registry,base.test_folder(t,"audit"))) {return}
    defer asset.registry_destroy(&p.registry)
    asset.types_init(&p.types)
    defer asset.types_destroy(&p.types)
    good :: `{"version":1,"id":"1234567890abcdef1234567890abcdef","nodes":[
        {"kind":"Button","name":"start","text":"Start","width":100,"height":30}]}`
    bad :: `{"version":1,"id":"2234567890abcdef1234567890abcdef","nodes":[
        {"kind":"Text","name":"score","text":"{Missing.points}"},
        {"kind":"Button","name":"wide","text":"Go","action":"missing","width":700,"height":32}]}`
    for text,i in ([]string{good,bad}) {
        path:="clean.ui" if i==0 else "bad.ui"
        if !testing.expect_value(t,asset.registry_memory_set(&p.registry,path,transmute([]u8)text),asset.Error.None) {return}
        output,errors:=strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator)
        code:=ui_audit_command(&p,{"json","640","480"},strings.to_writer(&output),strings.to_writer(&errors))
        result:=strings.to_string(output)
        testing.expectf(t,code==i && strings.contains(result,"clean.ui") &&
            strings.contains(result,`"checked":1`) && strings.contains(result,"Missing.points")==(i==1),
            "%d: %s %s",code,result,strings.to_string(errors))
        if i==1 {
            testing.expectf(t,strings.contains(result,"unknown input action") &&
                strings.contains(result,"viewport_overflow"),"%s",result)
        }
    }
    output,errors:=strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator)
    ui_audit_command(&p,{"text","640","480"},strings.to_writer(&output),strings.to_writer(&errors))
    testing.expect(t,strings.contains(strings.to_string(output),"default binding values and empty bound lists"))
}
