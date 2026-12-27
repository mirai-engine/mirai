package editor

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:editor/acp"
import "mirai:project"
import "mirai:std/base"

@(test)
deleting_files_is_asked_of_the_user_and_moving_them_is_not :: proc(t:^testing.T) {
    parse :: proc(text:string) -> json.Value {
        value,_:=json.parse_string(text,allocator=context.temp_allocator)
        return value
    }
    testing.expect(t,ai_command_deletes("rm -rf Assets/old"))
    testing.expect(t,ai_command_deletes(`cd src && Remove-Item "a.odin"`))
    testing.expect(t,ai_command_deletes("FOO=1 sudo /usr/bin/rm a"))
    testing.expect(t,ai_command_deletes("git clean -fd"))
    testing.expect(t,ai_command_deletes("del.exe a.txt"))
    testing.expect(t,ai_command_deletes(`"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -Command 'rm zz_victim.txt'`),"the shell that wraps it is skipped")
    testing.expect(t,ai_command_deletes("cmd /c del a.txt"))
    testing.expect(t,!ai_command_deletes(`powershell.exe -Command 'Move-Item a b'`))
    testing.expect(t,!ai_command_deletes("mv a.odin b.odin"))
    testing.expect(t,!ai_command_deletes("git mv a b; git status"))
    testing.expect(t,!ai_command_deletes("odin build . -define:rm=1"))
    // A command of Codex, as text or as words.
    testing.expect(t,ai_permission_deletes(parse(`{"toolCall":{"rawInput":{"command":"rm Assets/a.tex"}}}`),""))
    testing.expect(t,ai_permission_deletes(parse(`{"toolCall":{"rawInput":{"command":["git","rm","a"]}}}`),""))
    testing.expect(t,!ai_permission_deletes(parse(`{"toolCall":{"rawInput":{"command":"curl example.com"}}}`),""))
    testing.expect(t,ai_permission_deletes(parse(`{"toolCall":{"kind":"execute","title":"rm zz_victim.txt"}}`),""),"or by its title")
    // A tool of the editor, by its title or by the tool call it refers to.
    testing.expect(t,ai_permission_deletes(parse(`{"_meta":{"is_mcp_tool_approval":true},"toolCall":{"toolCallId":"7"}}`),"mirai.asset_delete"))
    testing.expect(t,ai_permission_deletes(parse(`{"_meta":{"is_mcp_tool_approval":true},"toolCall":{"title":"MCP tool call approval","rawInput":{"description":"Allow the mirai MCP server to run tool \"panel_delete\"?"}}}`),""))
    testing.expect(t,!ai_permission_deletes(parse(`{"_meta":{"is_mcp_tool_approval":true},"toolCall":{"toolCallId":"8"}}`),"mirai.scene_delete"))
}

// Both agents ask the user before each method of the editor that deletes,
// by its own tool, through the tool that calls any method, and in a batch.
@(test)
every_deleting_method_of_the_editor_asks_the_user_with_both_agents :: proc(t:^testing.T) {
    parse :: proc(text:string) -> json.Value {
        value,_:=json.parse_string(text,allocator=context.temp_allocator)
        return value
    }
    listed :: proc(ask:json.Array,rule:string) -> bool {
        for x in ask {if acp.text(x)==rule {return true}}
        return false
    }
    cases:=[?]struct {method:string,asks:bool} {
        {"asset.delete",true},{"panel.delete",true},
        {"kai.restore",true},{"kai.drop",true},{"kai.undo",true},{"kai.redo",true},{"kai.clean",true},{"kai.resolve",true},{"kai.branch",true},
        {"kai.status",false},{"kai.log",false},{"kai.commit",false},{"scene.write",false},
    }
    APPROVAL :: `{{"_meta":{{"is_mcp_tool_approval":true}},"toolCall":{{"toolCallId":"9"%s}}}}`
    for meta_text in ([2]string{AI_CLAUDE_SESSION_META,AI_CLAUDE_LIVE_META}) {
        ask,_:=acp.at(parse(meta_text),"claudeCode","options","settings","permissions","ask").(json.Array)
        for x in cases {
            tool,_:=strings.replace_all(x.method,".","_",context.temp_allocator)
            testing.expectf(t,listed(ask,fmt.tprintf("mcp__mirai__%s",tool))==x.asks,"Claude and the tool of %s",x.method)
            testing.expectf(t,listed(ask,fmt.tprintf("mcp__mirai__call(method:%s)",x.method))==x.asks,"Claude and a call of %s",x.method)
        }
    }
    for x in cases {
        tool,_:=strings.replace_all(x.method,".","_",context.temp_allocator)
        by_tool:=parse(fmt.tprintf(APPROVAL,""))
        testing.expectf(t,ai_permission_deletes(by_tool,fmt.tprintf("mirai.%s",tool))==x.asks,"Codex and the tool of %s",x.method)
        called:=parse(fmt.tprintf(APPROVAL,fmt.tprintf(`,"rawInput":{{"server":"mirai","tool":"call","arguments":{{"method":"%s","params":{{"remove":"look","remote":true}}}}}}`,x.method)))
        testing.expectf(t,ai_permission_deletes(called,"mirai.call")==x.asks,"Codex and a call of %s",x.method)
        batched:=parse(fmt.tprintf(APPROVAL,fmt.tprintf(`,"rawInput":{{"arguments":{{"method":"batch","params":{{"calls":[{{"method":"scene.inspect"}},{{"method":"%s"}}]}}}}}}`,x.method)))
        testing.expectf(t,ai_permission_deletes(batched,"mirai.call")==x.asks,"Codex and a batch with %s",x.method)
    }
}

@(test)
codex_trusts_the_project_to_read_its_rules_and_claude_gets_them_as_settings :: proc(t:^testing.T) {
    config:=strings.trim_prefix(ai_codex_session_config(`C:\game "one"`),"CODEX_CONFIG=")
    value,error:=json.parse_string(config,allocator=context.temp_allocator)
    testing.expect_value(t,error,json.Error.None)
    testing.expect_value(t,acp.text(acp.at(value,"projects",`C:\game "one"`,"trust_level")),"trusted")
    limit,is_number:=acp.at(value,"project_doc_max_bytes").(json.Float)
    testing.expect(t,is_number && limit==0,"the session keeps the rest of its settings")
    meta,meta_error:=json.parse_string(AI_CLAUDE_SESSION_META,allocator=context.temp_allocator)
    testing.expect_value(t,meta_error,json.Error.None)
    ask,_:=acp.at(meta,"claudeCode","options","settings","permissions","ask").(json.Array)
    testing.expect(t,len(ask)>0 && acp.text(ask[0])=="Bash(rm:*)")
    folder:=base.test_folder(t,"codex-rules");if folder=="" {return}
    testing.expect(t,ai_codex_rules_write(folder))
    data,read_error:=os.read_entire_file(project.path(folder,AI_CODEX_RULES_PATH,allocator=context.temp_allocator),context.temp_allocator)
    testing.expect(t,read_error==nil && string(data)==AI_CODEX_RULES)
    testing.expect(t,ai_codex_rules_write(folder))
}
