package multiplayer_editor

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/history"
import "mirai:host"
import wire "mirai:net"
import "mirai:platform"
import "mirai:std/base"
import "mirai:std/subprocess"
import "mirai:transport"
import multiplayer "plugins:multiplayer/runtime"

// Bytes of the server read as if its pipe gave them; why they end the game.
@(private)
dedicated_take :: proc(n:^Net_Play,bytes:[]u8) -> string {
    read:=Dedicated_Read{n=n}
    editor.process_output_lines(&n.server.output,bytes,&read,dedicated_line)
    return read.error
}

// Prints its second argument and exits with 5 at once.
@(init)
dedicated_say_probe :: proc "contextless" () {
    if len(os.args)!=3 || os.args[1]!="mirai-test-dedicated-say" {return}
    context=runtime.default_context()
    _,_=os.write(os.stdout,transmute([]u8)os.args[2])
    os.exit(5)
}

@(private)
Said :: struct {lines:[dynamic]string}

@(private)
said_logger :: proc(said:^Said) -> log.Logger {
    return {data=said,lowest_level=.Debug,procedure=proc(data:rawptr,level:log.Level,text:string,options:log.Options,location:=#caller_location) {
        said:=(^Said)(data)
        // log formats in a temp region it gives back: the line is kept apart.
        append(&said.lines,strings.clone(text))
    }}
}

// A server that ends leaves all it printed in the console, its last unended
// line too; a cut line or a last one never becomes, nor shows, an invitation.
@(test)
the_last_output_of_a_dedicated_server_is_read_and_no_invitation_shows :: proc(t:^testing.T) {
    exe,_:=os.get_executable_path(context.temp_allocator)
    key,made:=wire.invite_key()
    if !testing.expect(t,made) {return}
    port:=27501
    code:=wire.invite_encode({lan=transport.address_ip4(127,0,0,1,port),key=key},context.temp_allocator)
    invitation:=fmt.tprintf("%s%s",multiplayer.INVITATION_PREFIX,code)
    long:=strings.repeat("x",editor.PLAYER_PROCESS_LINE+40,context.temp_allocator)
    Case :: struct {last:string,said:string}
    for c in ([]Case{{"bye","server: bye"},{invitation,""}}) {
        text:=fmt.tprintf("one\r\n%s%s\n%s",long,invitation,c.last)
        child,error:=subprocess.start({command={exe,"mirai-test-dedicated-say",text}},pipes=.Merged)
        if !testing.expect(t,error==nil) {return}
        n:=Net_Play{port=port}
        n.server.handle=child
        defer dedicated_close(&n.server)
        state,_:=subprocess.wait(&n.server.handle,5*time.Second)
        if !testing.expect(t,state.exited) {return}
        said:Said
        logger:=context.logger
        context.logger=said_logger(&said)
        reason:=dedicated_poll(&n)
        context.logger=logger
        defer {
            for line in said.lines {delete(line)}
            delete(said.lines)
        }
        testing.expect_value(t,reason,"The dedicated server exited with code 5")
        testing.expect(t,n.invite.secret==0 && n.server.output.length==0 && !n.server.output.cut)
        wanted:=make([dynamic]string,context.temp_allocator)
        append(&wanted,"server: one",fmt.tprintf("server: %s",long[:editor.PLAYER_PROCESS_LINE]))
        if c.said!="" {append(&wanted,c.said)}
        if !testing.expect_value(t,len(said.lines),len(wanted)) {continue}
        for line,i in said.lines {
            testing.expect_value(t,line,wanted[i])
            testing.expect(t,!strings.contains(line,code))
        }
    }
}

// The first player opens the Play scene the server read, though the document
// changed since without an edit of its own, and only on the library the
// server loaded; whatever fails ends the game with its reason.
@(test)
the_first_player_of_a_dedicated_game_opens_the_scene_of_the_server :: proc(t:^testing.T) {
    exe,_:=os.get_executable_path(context.temp_allocator)
    info,described:=test_info(t,Play_World)
    if !described {return}
    defer test_info_destroy(&info)
    p,error:=platform.create({headless=true,fixed_dt=0.1,pacing=platform.Frame_Pacing{}})
    if !testing.expect(t,error==.None && p!=nil) {return}
    defer platform.destroy(p)
    shared:Play_Shared
    defer core.world_destroy(&info,.Shared,&shared)
    tools:=new(Play_Editor);defer free(tools)
    app:=host.App{info=&info,shared=&shared,platform=p,allocator=context.allocator,tick_dt=1.0/60}
    defer host.app_content_destroy(&app)
    defer delete(app.worlds)
    data:=host.app_world_create(&app)
    defer host.app_world_free(&app,data)
    edited:=cast(^Play_World)data
    local:=core.create(&edited.entities)
    core.add(&edited.transforms,local,core.Transform{position={22,0,0}})
    edits:history.Edits
    defer history.edits_free(&edits)
    selection:history.Selection
    defer delete(selection.entities)
    viewport:=editor.Viewport{orbit=editor.ORBIT_DEFAULT}
    gui:=new(editor.Editor_Ui);defer free(gui)
    document:editor.Document
    build:=new(editor.Build_State);defer free(build)
    players:=editor.Play_Players{players=1}
    processes:=new(editor.Player_Processes);defer free(processes)
    s:=new(editor.Session);defer free(s)
    s^={app=&app,info=&info,edit_world=data,editor_world=tools,edits=&edits,selection=&selection,
        viewport=&viewport,gui=gui,document=&document,build=build,play_players=&players,processes=processes}
    s.project_root=base.test_folder(t,"dedicated-first")
    if s.project_root=="" {return}
    history.edits_rebase(&edits,editor.edited_world(s))
    defer delete(s.edit_selection.entities)
    defer editor.runs_stop(s)
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=s.project_root,capacity=8})) {return}
    defer host.assets_destroy(&assets)
    app.assets=&assets
    served:asset.Scene
    asset.scene_init(&served,&assets.types,{4,5})
    defer asset.scene_destroy(&served)
    asset.scene_entity_add(&served,12,0,"Served")
    bytes,encoded:=asset.scene_bytes(&served,context.temp_allocator)
    if !testing.expect_value(t,encoded,asset.Error.None) {return}
    key,made:=wire.invite_key()
    if !testing.expect(t,made) {return}
    file:=editor.play_copy_file(s,editor.PLAY_SCENE)
    Case :: struct {name,reason:string}
    cases:=[]Case{
        {"served",""},
        {"build","The code of the project changed"},
        {"reload","The code of the project changed"},
        {"library","The code of the project changed"},
        {"missing","could not be opened"},
        {"corrupt","could not be opened"},
    }
    for c in cases {
        build^={sources=7}
        if c.name=="missing" {_=os.remove(file)}
        else if !testing.expect(t,os.write_entire_file(file,c.name=="corrupt"?bytes[:len(bytes)/2]:bytes)==nil) {return}
        child,started:=subprocess.start({command={exe,"mirai-test-dedicated"}},pipes=.Merged)
        if !testing.expect(t,started==nil) {return}
        n:=&tools.play
        n^={phase=.Waiting,role=.Server,port=27501,serial=1}
        n.server={handle=child,library=7}
        n.invite={public=key.public,secret=key.secret}
        switch c.name {
        case "build":   build.phase=.Running
        case "reload":  build.reload=true
        case "library": build.sources=8
        }
        // Another editor of the session moves what this one edits: no edit of its own, no undo.
        cursor,state:=edits.cursor,history.edits_scene_state(&edits)
        core.edit(&edited.transforms,local).position.x+=1
        testing.expect(t,history.edits_scene_state(&edits)==state)
        testing.expect(t,!dedicated_update(s,n))
        r:=editor.run_find(s,0)
        if c.reason=="" {
            if !testing.expect(t,r!=nil && s.mode==.Play && n.phase==.Running) {return}
            w:=cast(^Play_World)r.world
            testing.expect(t,core.entity_of(&w.entities,12)!=core.NONE && w.entities.alive==1)
            testing.expect(t,w.seats.count==1 && w.request.open.new_player && w.request.open.connect[0]!=0)
            testing.expect(t,dedicated_update(s,n))
            editor.play_stop(s)
        } else {
            testing.expectf(t,strings.contains(base.text_get(n.reason[:]),c.reason),"%s: %s",c.name,base.text_get(n.reason[:]))
            testing.expect(t,r==nil)
        }
        testing.expect(t,s.mode==.Edit && n.phase==.Idle && n.server.handle.pid==0 && !subprocess.process_alive(child.pid))
        moved,_:=core.get(&edited.transforms,local)
        testing.expect(t,edits.cursor==cursor && s.edit_world==data && moved.position.x>22)
    }
}
