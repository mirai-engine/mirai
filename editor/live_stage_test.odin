package editor

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "mirai:std/base"
import "mirai:store"

@(private="file")
stage_test_write :: proc(t:^testing.T,root,path,text:string) {
    full:=fmt.tprintf("%s/%s",root,path)
    _=os.make_directory_all(filepath.dir(full))
    testing.expect(t,os.write_entire_file(full,transmute([]u8)text)==nil)
}

@(private="file")
stage_test_read :: proc(root,path:string) -> string {
    data,error:=os.read_entire_file(fmt.tprintf("%s/%s",root,path),context.temp_allocator)
    return string(data) if error==nil else "<missing>"
}

@(test)
a_stage_path_names_a_file_of_the_project_only :: proc(t:^testing.T) {
    cases:=[]struct {path:string,valid:bool}{
        {"game/player.odin",true},{"assets/props/rock (2).mesh",true},
        {"",false},{"/etc/passwd",false},{"game//a.odin",false},{"../outside.odin",false},
        {"game/./a.odin",false},{"game/../../a.odin",false},{"c:/game/a.odin",false},
        {`game\a.odin`,false},{"game/a\x00.odin",false},{"game/",false},
    }
    for c in cases {
        testing.expectf(t,live_stage_path_valid(c.path)==c.valid,"%q valid: %v",c.path,c.valid)
    }
    code:=[]struct {path:string,kept:bool}{
        {"game/player.odin",true},{"editor/tools/paint.odin",true},{"game/notes.md",false},
        {"plugins/x/runtime/a.odin",false},{"gameplay/a.odin",false},{"a.odin",false},
    }
    for c in code {
        testing.expectf(t,live_stage_code_path(c.path)==c.kept,"%q proposed as code: %v",c.path,c.kept)
    }
}

// What an agent writes in its stage is proposed by content: the files it
// changed or added, with what each one held; the project is not touched.
@(test)
a_code_stage_proposes_what_differs_and_leaves_the_project :: proc(t:^testing.T) {
    root:=base.test_folder(t,"live-stage-code");if root=="" {return}
    stages:=base.test_folder(t,"live-stage-code-stages");if stages=="" {return}
    stage_test_write(t,root,"game/player.odin","package game // before\n")
    stage_test_write(t,root,"game/same.odin","package game // same\n")
    stage_test_write(t,root,"editor/tool.odin","package editor_game\n")
    stage_test_write(t,root,"game/notes.txt","not code")
    stage_test_write(t,root,"assets/scene.scene","not code")
    stage:Live_Stage
    defer live_stage_close(&stage)
    if !testing.expect(t,live_stage_open(&stage,stages,"turn-*")) {return}
    testing.expect_value(t,live_stage_copy_code(&stage,root),"")
    testing.expect_value(t,len(stage.before),3)
    testing.expect_value(t,stage_test_read(stage.folder,"game/notes.txt"),"<missing>")
    testing.expect_value(t,stage_test_read(stage.folder,"assets/scene.scene"),"<missing>")

    stage_test_write(t,stage.folder,"game/player.odin","package game // after\n")
    stage_test_write(t,stage.folder,"game/jump.odin","package game // new\n")
    stage_test_write(t,stage.folder,"game/readme.md","not proposed")
    stage_test_write(t,stage.folder,"shaders/x.slang","not proposed")
    stage_test_write(t,stage.folder,".hidden/x.odin","not seen")
    testing.expect(t,os.remove(fmt.tprintf("%s/editor/tool.odin",stage.folder))==nil)
    when ODIN_OS!=.Windows {stage_test_write(t,stage.folder,`game/a\b.odin`,"not proposed")}

    changes,skipped,removed,problem:=live_stage_changes(&stage,live_stage_code_path)
    defer live_stage_changes_free(&changes)
    testing.expect_value(t,problem,"")
    testing.expect_value(t,removed,1)
    testing.expect_value(t,skipped,3 when ODIN_OS!=.Windows else 2)
    if !testing.expect_value(t,len(changes),2) {return}
    testing.expect_value(t,changes[0].path,"game/jump.odin")
    testing.expect(t,changes[0].before=={},"A new file replaces nothing")
    testing.expect_value(t,string(changes[0].data),"package game // new\n")
    testing.expect_value(t,changes[1].path,"game/player.odin")
    testing.expect(t,changes[1].before==store.address_of_bytes(transmute([]u8)string("package game // before\n")),"A changed file names what it replaces")
    testing.expect_value(t,stage_test_read(root,"game/player.odin"),"package game // before\n")
    testing.expect_value(t,stage_test_read(root,"game/jump.odin"),"<missing>")
    testing.expect_value(t,stage_test_read(root,"editor/tool.odin"),"package editor_game\n")

    folder:=strings.clone(stage.folder,context.temp_allocator)
    live_stage_close(&stage)
    testing.expect(t,!os.exists(folder),"The stage goes once closed")
}

// A guest's import finds what earlier imports of its source wrote and keeps
// the other names taken; writing over one of those is no proposal.
@(test)
an_import_stage_keeps_names_and_refuses_what_it_did_not_copy :: proc(t:^testing.T) {
    root:=base.test_folder(t,"live-stage-import");if root=="" {return}
    stages:=base.test_folder(t,"live-stage-import-stages");if stages=="" {return}
    stage_test_write(t,root,"assets/props/rock.mesh","another source's mesh")
    stage_test_write(t,root,"assets/props/deep/leaf.tex","another source's texture")
    stage_test_write(t,root,"assets/other/far.mesh","outside the folder")
    stage:Live_Stage
    defer live_stage_close(&stage)
    if !testing.expect(t,live_stage_open(&stage,stages,"import-*")) {return}
    testing.expect_value(t,live_stage_copy_imported(&stage,fmt.tprintf("%s/assets",root),"props","rock.glb"),"")
    testing.expect_value(t,len(stage.before),2)
    testing.expect_value(t,stage_test_read(stage.folder,"assets/props/rock.mesh"),"")
    testing.expect_value(t,stage_test_read(stage.folder,"assets/props/deep/leaf.tex"),"")
    testing.expect_value(t,stage_test_read(stage.folder,"assets/other/far.mesh"),"<missing>")

    stage_test_write(t,stage.folder,"assets/props/rock (2).mesh","the import's mesh")
    stage_test_write(t,stage.folder,"shaders/rock.slang","a program")
    changes,skipped,removed,problem:=live_stage_changes(&stage,import_stage_asset)
    testing.expect_value(t,problem,"")
    testing.expect_value(t,skipped,1)
    testing.expect_value(t,removed,0)
    if testing.expect_value(t,len(changes),1) {
        testing.expect_value(t,changes[0].path,"assets/props/rock (2).mesh")
        testing.expect(t,changes[0].before=={})
    }
    live_stage_changes_free(&changes)

    stage_test_write(t,stage.folder,"assets/props/rock.mesh","written over")
    changes,_,_,problem=live_stage_changes(&stage,import_stage_asset)
    testing.expect(t,problem!="" && len(changes)==0,"A stand-in written over is no proposal")
    live_stage_changes_free(&changes)
    testing.expect_value(t,stage_test_read(root,"assets/props/rock.mesh"),"another source's mesh")
}

// A guest's turn writes only in its stage and proposes what it wrote when it
// ends: its review holds no file, so nothing reverts the project from it.
@(test)
a_guest_turn_works_in_a_stage_and_reverts_no_file :: proc(t:^testing.T) {
    root:=base.test_folder(t,"live-stage-turn");if root=="" {return}
    stage_test_write(t,root,"game/player.odin","package game // before\n")
    m:=new(Ai);defer free(m)
    defer ai_code_free(m)
    m.task_count=1
    task:=&m.tasks[0];task.id=1
    defer ai_review_free(&task.review)
    guest:Live_Open
    s:=Session{ai=m,project_root=root,live=&guest}
    testing.expect_value(t,ai_code_begin(&s,m,task),"")
    if !testing.expect(t,task.stage.folder!="" && m.stages!="" && strings.has_prefix(task.stage.folder,m.stages),"The turn has its stage in the agents' folder") {return}
    testing.expect(t,!strings.has_prefix(task.stage.folder,root),"The stage is outside the project")
    testing.expect_value(t,ai_task_folder(&s,task),task.stage.folder)
    stage_test_write(t,task.stage.folder,"game/player.odin","package game // after\n")
    folder:=strings.clone(task.stage.folder,context.temp_allocator)
    testing.expect(t,ai_code_end(&s,m,task))
    testing.expect(t,!os.exists(folder) && task.stage.folder=="","The stage goes when the turn ends")
    testing.expect_value(t,len(task.review.transactions),0)
    testing.expect_value(t,stage_test_read(root,"game/player.odin"),"package game // before\n")
    noted:=false
    for i in 0..<task.transcript.count {
        text,_:=ai_transcript_line(&task.transcript,i)
        noted||=strings.contains(text,"not proposed to the host")
    }
    testing.expect(t,noted,"Without a joined session the transcript says the code was not proposed")
    s.mode=.Edit
    testing.expect_value(t,ai_review_file_revert(&s,m,task,"game/player.odin"),AI_GUEST_FILES)
}
