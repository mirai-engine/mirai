package build

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:project"
import "mirai:std/base"

@(test)
component_descriptions_preserve_quoted_text_in_both_generated_worlds :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"description")
    if folder=="" {return}
    engine:=project.path(folder,"engine",allocator=context.temp_allocator)
    game:=project.path(folder,"project",allocator=context.temp_allocator)
    for path in ([]string{project.path(engine,"core",allocator=context.temp_allocator),project.path(game,"game",allocator=context.temp_allocator)}) {
        if !testing.expect(t,base.make_directory_all(path)==nil) {return}
    }
    source:=`package core
@(component, description="Uses a \"pose\".\nShared rig.")
Described :: struct {value:f32}
@(component)
Unspecified :: struct {value:f32}
@(component,far)
Ground :: struct {value:f32}
@(component)
Commented :: struct {
    reach:f32, // where it "stops"
    plain:f32,
    a,b:f32,   // both
}
`
    testing.expect(t,os.write_entire_file(project.path(engine,"core","data.odin",allocator=context.temp_allocator),source)==nil)
    p:=project.Project{root=game,engine_root=engine}
    output:=world_generate(&p,context.temp_allocator)
    if !testing.expect_value(t,len(output.errors),0) {return}
    description:=fmt.tprintf("%q","Uses a \"pose\".\nShared rig.")
    for text in ([]string{output.game_world,output.editor_world}) {
        testing.expect(t,strings.contains(text,description))
        testing.expect(t,strings.contains(text,`,false,.None,false,nil,"",nil,false,false,`))
        // A component that draws a far form of its own says so.
        testing.expect(t,strings.contains(text,`{"Ground","core",`) && strings.contains(text,`,false,.None,false,nil,"",nil,false,true,`))
        // The comment on the line of a field is its description.
        testing.expectf(t,strings.contains(text,`fields_commented:=[3]p_core.Field_Description{{"reach","where it \"stops\""},{"a","both"},{"b","both"}}`),"%s",text)
        testing.expect(t,strings.contains(text,`,false,.None,false,nil,"",fields_commented[:],false,false,`))
    }
}

// What a plugin outside the worlds of a project would add to a scene is read from its sources: the
// components a scene can hold, with what each says of itself.
@(test)
the_components_a_folder_declares_are_read_without_building_it :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"declared")
    if folder=="" {return}
    source:=`package modular
@(component,replicated,description="The root of a part.")
Module :: struct {}
@(component, description="Where it \"joins\".")
Port :: struct {sealed:bool}
@(component,derived)
Port_State :: struct {open:bool}
@(storage)
Hulls :: struct {seen:u64}
Plain :: struct {value:f32}
`
    testing.expect(t,os.write_entire_file(project.path(folder,"data.odin",allocator=context.temp_allocator),source)==nil)
    found:=components_declared(folder,context.temp_allocator)
    if testing.expect_value(t,len(found),2) {
        testing.expect_value(t,found[0],Declared_Component{"Module","The root of a part."})
        testing.expect_value(t,found[1],Declared_Component{"Port","Where it \"joins\"."})
    }
    // A plugin without a runtime folder declares none.
    testing.expect_value(t,len(components_declared(project.path(folder,"missing",allocator=context.temp_allocator),context.temp_allocator)),0)
}

// A tag std/serial does not read is an error of the build that names the
// field and the tags there are, in any struct of a package the world reads.
@(test)
a_tag_that_is_not_one_is_an_error_of_the_build :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"tags")
    if folder=="" {return}
    engine:=project.path(folder,"engine",allocator=context.temp_allocator)
    game:=project.path(folder,"project",allocator=context.temp_allocator)
    for path in ([]string{project.path(engine,"core",allocator=context.temp_allocator),project.path(game,"game",allocator=context.temp_allocator)}) {
        if !testing.expect(t,base.make_directory_all(path)==nil) {return}
    }
    source:="package core\n@(component)\nTagged :: struct {\n    reach:f32 `mirai:\"min=0,unit=m,label=How far, in a line\"`,\n    speed:f32 `mirai:\"min=0,unti=m/s\"`,\n}\nPlain :: struct {inner:struct {limit:f32 `mirai:\"max=high\"`}}\n"
    testing.expect(t,os.write_entire_file(project.path(engine,"core","data.odin",allocator=context.temp_allocator),source)==nil)
    p:=project.Project{root=game,engine_root=engine}
    output:=world_generate(&p,context.temp_allocator)
    wanted:=[][]string{{"data.odin(5:","Tagged.speed",`"unti" is not a tag of a field`,"unit="},{"data.odin(7:","Plain.limit","max="}}
    for want in wanted {
        found:=false
        for message in output.errors {
            whole:=true
            for part in want {whole&&=strings.contains(message,part)}
            found||=whole
        }
        testing.expectf(t,found,"no error says %v: %v",want,output.errors)
    }
    testing.expect_value(t,len(output.errors),len(wanted))
}

// @(storage,setting) is a setting of the project and setting="machine" one of
// the machine; any other kind is an error that says what to write.
// @(storage,scene) is no more: the message says to make it a component.
@(test)
settings_are_of_the_project_or_of_the_machine :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"setting")
    if folder=="" {return}
    engine:=project.path(folder,"engine",allocator=context.temp_allocator)
    game:=project.path(folder,"project",allocator=context.temp_allocator)
    for path in ([]string{project.path(engine,"core",allocator=context.temp_allocator),project.path(game,"game",allocator=context.temp_allocator)}) {
        if !testing.expect(t,base.make_directory_all(path)==nil) {return}
    }
    file:=project.path(engine,"core","data.odin",allocator=context.temp_allocator)
    source:=`package core
@(storage,setting)
Rules :: struct {value:f32}
@(storage,setting="machine")
Quality :: struct {value:f32}
`
    testing.expect(t,os.write_entire_file(file,source)==nil)
    p:=project.Project{root=game,engine_root=engine}
    output:=world_generate(&p,context.temp_allocator)
    if !testing.expect_value(t,len(output.errors),0) {return}
    for text in ([]string{output.game_world,output.editor_world}) {
        testing.expect(t,strings.contains(text,`offset_of(World,rules),.World,.Project,nil,false,nil,false,false,"",false,`),text)
        testing.expect(t,strings.contains(text,`offset_of(World,quality),.World,.Machine,nil,false,nil,false,false,"",false,`),text)
    }
    testing.expect(t,len(output.machine_settings)==1 && output.machine_settings[0]=="Quality")

    // A setting with a value for each GPU gives it to the settings.
    testing.expect(t,os.write_entire_file(file,strings.concatenate({source,"quality_for_device :: proc(device:rhi.Device_Info) -> Quality {return {}}\n"},context.temp_allocator))==nil)
    output=world_generate(&p,context.temp_allocator)
    if !testing.expect_value(t,len(output.errors),0) {return}
    for text in ([]string{output.game_world,output.editor_world}) {
        testing.expect(t,strings.contains(text,`import gen_rhi "mirai:rhi"`),text)
        testing.expect(t,strings.contains(text,`for_device_quality :: proc(dst:rawptr,device:rawptr) {(cast(^p_core.Quality)dst)^=p_core.quality_for_device((cast(^gen_rhi.Device_Info)device)^)}`),text)
        testing.expect(t,strings.contains(text,`.World,.Machine,nil,false,for_device_quality,false,false,"",false,`),text)
    }

    testing.expect(t,os.write_entire_file(file,"package core\n@(storage,setting=\"engine\")\nQuality :: struct {value:f32}\n")==nil)
    output=world_generate(&p,context.temp_allocator)
    if !testing.expect_value(t,len(output.errors),1) {return}
    testing.expect(t,strings.contains(output.errors[0],`setting="engine"`) && strings.contains(output.errors[0],`@(storage,setting="machine")`),output.errors[0])

    testing.expect(t,os.write_entire_file(file,"package core\n@(storage,scene)\nAmbient :: struct {value:f32}\n")==nil)
    output=world_generate(&p,context.temp_allocator)
    if !testing.expect_value(t,len(output.errors),1) {return}
    testing.expect(t,strings.contains(output.errors[0],"Ambient says scene") && strings.contains(output.errors[0],"@(component)"),output.errors[0])
}
