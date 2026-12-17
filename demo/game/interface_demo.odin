package game

import "core:math"
import "mirai:core"
import "mirai:engine/gui"
import inp "mirai:engine/input"
import "mirai:std/base"
import instruments "plugins:instruments/runtime"

// The scene assets/interface/interface.scene: a HUD whose style H changes
// (variants of its styles), a menu M opens over it with the controls of a
// game's options, an inventory I opens with a grid of items to drag, and a
// conversation T starts. The four are .ui of assets/interface on entities
// of their own that bind this component of another entity. What the items are
// and what the conversation says are rows of the tables of assets/interface,
// which the editor and the API edit.

INTERFACE_ITEMS :: 12
INTERFACE_HUD :: "Interface HUD"
INTERFACE_MENU :: "Interface menu"
INTERFACE_INVENTORY :: "Interface inventory"
INTERFACE_DIALOGUE :: "Interface dialogue"
// The variants the HUD takes, by Interface_Demo.style.
INTERFACE_STYLES :: [3]string{"","minimal","neon"}

INTERFACE_CHOICES :: 4
INTERFACE_FLAGS :: 16

Interface_Item :: struct {
    item:core.Record(Item), // none: an empty slot
    count:i32,
}

// What the interfaces of the scene show and edit.
@(component)
Interface_Demo :: struct {
    player:[24]u8 `mirai:"text"`,
    health,most:f32,
    coins:i32,
    seconds:f32,                     // played
    cooldown:instruments.ProgressRing `mirai:"transient,readonly"`,
    style:i32,                       // of INTERFACE_STYLES
    quality:i32,
    subtitles:bool,
    items:[INTERFACE_ITEMS]Interface_Item,
    item_count:i32,
    equipped:Interface_Item,
    talk:core.Record(Dialogue_Line), // the line the conversation T starts begins with
    // The conversation: the line it is at (none: over), the flags its answers
    // set, and what the dialogue shows of it.
    line:core.Record(Dialogue_Line) `mirai:"transient"`,
    flags:[INTERFACE_FLAGS]u64 `mirai:"transient,hidden"`, // name_hash of each
    choices:[INTERFACE_CHOICES]core.Record(Dialogue_Choice) `mirai:"transient,readonly"`,
    choice_count:i32 `mirai:"transient,readonly"`,
    answers_generation:u32 `mirai:"transient,hidden"`,
}

Interface_Page :: enum u8 {Closed,Menu,Inventory}

@(storage)
Interface_Panels :: struct {
    page:Interface_Page,
    talking:bool,
    advance:bool,
}

// What the interfaces asked for, the actions that open them and the time
// that goes by.
@(step="fixed",stage="react")
interface_demo :: proc(
    demos:core.Owned(Interface_Demo),screens:core.Owned(gui.UI_Screen),panels:^Interface_Panels,
    names:^core.Table(core.Name,.Read),ui_events:core.Ref(gui.UI_Events),actions:inp.Input_Of(Action),time:core.Time,
    items:core.Records(Item),lines:core.Records(Dialogue_Line),answers:core.Records(Dialogue_Choice),problems:^core.Problems,
) {
    holder,found:=core.sole(demos.table)
    if !found {return}
    demo:=core.edit(demos,holder)
    if demo==nil {return}
    events:=ui_events
    hud,menu,inventory:=core.entity_named(names,INTERFACE_HUD),core.entity_named(names,INTERFACE_MENU),core.entity_named(names,INTERFACE_INVENTORY)
    dialogue:=core.entity_named(names,INTERFACE_DIALOGUE)
    dt:=f32(time.dt)
    demo.seconds+=dt
    demo.health=demo.most*(0.55+0.4*math.sin(demo.seconds*0.6))
    demo.cooldown={value=math.mod(demo.seconds,4)/4,segments=8}
    if math.mod(demo.seconds,2)<dt {demo.coins+=1}

    styles:=INTERFACE_STYLES
    if inp.pressed(actions,.Hud_Style) {demo.style=(demo.style+1)%%i32(len(styles))}
    if inp.pressed(actions,.Interface_Menu) {panels.page=.Closed if panels.page==.Menu else .Menu}
    if inp.pressed(actions,.Inventory) {panels.page=.Closed if panels.page==.Inventory else .Inventory}
    if gui.back(events,menu) || gui.back(events,inventory) {panels.page=.Closed}

    // Swap has already exchanged the slots. Matching stacks fill the destination first.
    if drop,ok:=gui.dropped(events,inventory,"slot");ok && drop.from==base.name_hash("slot") {
        a,b:=drop.item,drop.from_item
        if a>=0 && b>=0 && a<INTERFACE_ITEMS && b<INTERFACE_ITEMS && a!=b {
            to,from:=&demo.items[a],&demo.items[b]
            if to.item==from.item && to.item!={} {
                row,_:=core.record(items,to.item,problems,holder)
                moved:=clamp(max(row.stack,1)-to.count,0,from.count)
                to.count+=moved
                from.count-=moved
                if from.count==0 {from^={}}
            }
        }
    }

    // The conversation: T starts it, an answer clicked goes where it leads,
    // and Continue goes on from a line without answers.
    at:=demo.line
    answered:=false
    if inp.pressed(actions,.Talk) && demo.talk!={} && demo.line=={} {
        demo.line,demo.flags=demo.talk,{}
    }
    if demo.line!={} {
        if item,ok:=gui.clicked_item(events,dialogue,"choice");ok && item>=0 && item<demo.choice_count {
            answer,_:=core.record(answers,demo.choices[item],problems,holder)
            if flag:=base.text_get(answer.sets[:]);flag!="" {interface_flag_set(demo,base.name_hash(flag))}
            demo.line,answered=answer.to,true
        }
        if panels.advance && demo.choice_count==0 {
            line,_:=core.record(lines,demo.line,problems,holder)
            demo.line=line.next
        }
        if gui.back(events,dialogue) {demo.line={}}
    }
    panels.talking,panels.advance=demo.line!={},false

    variant:=styles[clamp(int(demo.style),0,len(styles)-1)]
    if screen,ok:=core.get(screens,hud);ok && base.text_get(screen.variant[:])!=variant {
        if row:=core.edit(screens,hud);row!=nil {base.text_set(row.variant[:],variant)}
    }

    // Only the eligibility of answers depends on game rules.
    generation:=core.records_generation(answers)
    if !answered && demo.line==at && demo.answers_generation==generation {return}
    demo.answers_generation,demo.choice_count=generation,0
    if demo.line=={} {return}
    for i in 0..<core.records_count(answers) {
        answer,ref:=core.records_at(answers,i)
        if answer.line!=demo.line || !interface_offered(demo,answer) {continue}
        if int(demo.choice_count)>=INTERFACE_CHOICES {break}
        demo.choices[demo.choice_count]=ref
        demo.choice_count+=1
    }
}

@(private)
interface_offered :: proc(demo:^Interface_Demo,answer:Dialogue_Choice) -> bool {
    answer:=answer
    requires,refuses:=base.text_get(answer.requires[:]),base.text_get(answer.refuses[:])
    if requires!="" && !interface_flag(demo,base.name_hash(requires)) {return false}
    if refuses!="" && interface_flag(demo,base.name_hash(refuses)) {return false}
    return true
}

@(private)
interface_flag :: proc(demo:^Interface_Demo,flag:u64) -> bool {
    for f in demo.flags {
        if f==flag {return true}
    }
    return false
}

// Sets a flag in the first free place; with none free, it is not kept.
@(private)
interface_flag_set :: proc(demo:^Interface_Demo,flag:u64) {
    if interface_flag(demo,flag) {return}
    for &f in demo.flags {
        if f==0 {f=flag;return}
    }
}
