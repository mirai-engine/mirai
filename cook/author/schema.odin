package author

import "base:runtime"
import "core:fmt"
import "core:os"
import "mirai:cook/workspace"
import "mirai:core"
import erender "mirai:engine/render"
import escene "mirai:engine/scene"
import "mirai:project"
import "mirai:std/serial"

Schema_Generate :: proc(p:^project.Project) -> (data:[]u8,problem:string)

// The author program supplies the build package's generator. A cache hit reads
// only metadata and the portable layouts, never the project library.
@(private)
scene_types :: proc(p:^Project,opened:^project.Project,generate:Schema_Generate) -> string {
    path:=project.path(opened.root,".mirai","gen",core.WORLD_SCHEMA_FILE,allocator=context.temp_allocator)
    current,ok:=workspace.schema_fingerprint(opened)
    if !ok {return "could not inspect component sources"}
    if data,error:=os.read_entire_file(path,context.temp_allocator);error==nil {
        sources,problem:=scene_tables(p,data)
        if problem==.None && current==sources {return ""}
        if problem==.Out_Of_Memory {return "out of memory reading component layouts"}
    }
    data,why:=generate(opened)
    if why!="" {return why}
    sources,problem:=scene_tables(p,data)
    if problem!=.None {return fmt.tprintf("could not generate component layouts (%v)",problem)}
    if sources!=current {return "component sources changed during generation, retry the command"}
    if os.make_directory_all(os.dir(path))!=nil ||
       serial.file_write_atomic(path,data)!=.None {return fmt.tprintf("cannot write %s",path)}
    return ""
}

@(private)
scene_tables :: proc(p:^Project,data:[]u8) -> (sources:u64,problem:serial.Schema_Error) {
    context.allocator=context.temp_allocator
    ws:=new(core.World_Schema)
    if ws==nil {return 0,.Out_Of_Memory}
    ws.allocator=context.allocator
    entries,fingerprint,error:=core.world_schema_read(data,&ws.schema)
    if error!=.None {return 0,error}
    tables,failed:=make([]core.Table_Info,len(entries))
    values,no_values:=make([]core.Value_Schema,len(entries))
    if failed!=nil || no_values!=nil {return 0,.Out_Of_Memory}
    n:=0
    for e in entries {
        if e.type==serial.TYPE_NONE || e.storage || e.derived || e.place!=.World {continue}
        tables[n]={name=e.name,library=e.library,was=ws.schema.types[e.type].was}
        for id in ([]typeid{core.Transform,core.Name,core.Id,core.Parent,core.Disabled,
                            erender.Hidden,escene.Prefab_Instance,escene.Prefab_Member,
                            escene.Section_Member,erender.Material_Values,erender.Camera,
                            erender.Draw_Offset}) {
            named:=type_info_of(id).variant.(^runtime.Type_Info_Named)
            if named.pkg==e.library && named.name==e.name {tables[n].type=id;break}
        }
        if !core.value_schema_init(ws,&values[n],e.type) {return 0,.Out_Of_Memory}
        values[n].default_unavailable=e.default_unavailable
        n+=1
    }
    if n==0 {return 0,.Invalid_Type}
    ws.tables=values[:n]
    p.portable={schema=ws,tables=tables[:n]}
    p.info=&p.portable
    return fingerprint,.None
}
