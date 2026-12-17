package build

import "core:strings"
import "core:testing"
import "mirai:core"

// A message and a component for some ends reach the World_Info of both
// worlds, and a step that receives the inbox of a message reads its messages
// by its index; what the network cannot send is an error that says what to
// write.
@(test)
messages_and_replicated_components_reach_the_world_info :: proc(t:^testing.T) {
    core_source:="package core\n@(storage)\nNet_Messages :: struct {count:int}\nInbox :: struct($T:typeid) {items:[]T}\n"
    source:=`package game
import "mirai:core"
@(net_message,from="client",reliable)
Ping :: struct {value:u32}
@(net_message)
Tick :: struct {value:u32}
@(net_message,from="owner")
Move :: struct {value:u32}
@(component,replicated="owner")
Secret :: struct {value:f32}
@(component,replicated="object")
Taken :: struct {count:u32}
@(step="fixed")
heard :: proc(ticks:core.Inbox(Tick)) {}
`
    p,ok:=contracts_project(t,"replication",core_source,source)
    if !ok {return}
    output:=world_generate(&p,context.temp_allocator)
    if !testing.expect_value(t,len(output.errors),0) {return}
    for text in ([]string{output.game_world,output.editor_world}) {
        testing.expectf(t,strings.contains(text,`{"Ping","game",`) && strings.contains(text,`.Client,true}`),"%s",text)
        testing.expect(t,strings.contains(text,`{"Move","game",`) && strings.contains(text,`.Owner,false}`))
        testing.expect(t,strings.contains(text,`{"Tick","game",`) && strings.contains(text,`.Server,false}`))
        testing.expect(t,strings.contains(text,`.World,false,.Owner,true,nil,"",nil,false,false,`))
        testing.expect(t,strings.contains(text,`.World,false,.Object,true,`))
    }
    testing.expectf(t,strings.contains(output.game_world,`p_core.inbox(&w.`) && strings.contains(output.game_world,`,1,p_game.Tick))`),"%s",output.game_world)

    testing.expect_value(t,core.message_direction({}),core.Message_Direction.To_Client)
    for sender in ([2]core.Message_From{.Client,.Owner}) {
        testing.expect_value(t,core.message_direction({from=sender}),core.Message_Direction.To_Server)
    }

    wrong:=`package game
@(storage,replicated)
Score :: struct {value:u32}
@(component,net_message)
Both :: struct {value:u32}
@(net_message,from="anyone")
Shout :: struct {value:u32}
@(net_message,from="")
Blank :: struct {value:u32}
@(net_message,from="client",from="server")
Ambiguous :: struct {value:u32}
@(component,replicated="all")
Loud :: struct {value:u32}
`
    errors:=params_errors(t,&p,wrong)
    expected:=[]string{
        "Score is a storage and says replicated",
        "Both is a @(net_message) and a component or storage",
        `Shout has from="anyone"`,
        `Blank has from=""`,
        "Ambiguous repeats from",
        `Loud has replicated="all"`,
    }
    for text in expected {testing.expectf(t,errors_have(errors,text),"no error says %q: %v",text,errors)}
}
