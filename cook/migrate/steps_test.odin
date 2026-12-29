package migrate

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:project"
import "mirai:std/base"

// The oldest version of each kind a project can migrate from. A kind whose
// version rises keeps its row and gains the step from the one before (STEPS):
// a project would otherwise be left with assets nothing reads. A new kind
// takes a row with its first version.
@(private="file")
Oldest :: struct {kind:string,version:u16}

@(private="file",rodata)
OLDEST:=[?]Oldest{
    {"MESH",17},{"TEX ",6},{"MAT ",8},{"SCEN",8},{"PREF",8},{"ANIM",8},{"SKEL",3},{"SND ",4},{"SSET",5},{"UI  ",26},
    {"FONT",1},{"STRG",1},{"PRMT",1},{"RCDS",3},
    // Of the plugins.
    {"CHAR",17},{"PART",16},{"FRAC",5},{"NAVM",3},{"PANT",2},{"PCGG",3},{"PCAC",2},{"TERR",14},
}

@(private="file")
Current :: struct {kind:asset.Fourcc,version:u16,name:string}

// The kinds this checkout writes: the engine's and those its plugins declare.
@(private="file")
current_kinds :: proc(t:^testing.T) -> []Current {
    kinds:=make([dynamic]Current,context.temp_allocator)
    for info in asset.KINDS {append(&kinds,Current{info.kind,info.version,info.name})}
    folder:=#directory+"/../../plugins"
    entries,error:=os.read_all_directory_by_path(folder,context.temp_allocator)
    if !testing.expect_value(t,error,nil) {return nil}
    for entry in entries {
        path:=fmt.tprintf("%s/%s/plugin.mirai",folder,entry.name)
        if !os.is_file(path) {continue}
        manifest,failed:=project.plugin_read(path)
        if !testing.expectf(t,failed.code==.None,"%s cannot be read: %v",path,failed) {continue}
        for &kind in manifest.asset_kinds {
            if base.text_len(kind.kind[:])==0 {continue}
            append(&kinds,Current{asset.fourcc(base.text_get(kind.kind[:])),kind.version,strings.clone(base.text_get(kind.extension[:]),context.temp_allocator)})
        }
    }
    return kinds[:]
}

@(test)
the_steps_take_every_kind_from_its_oldest_version_to_the_one_this_build_writes :: proc(t:^testing.T) {
    steps:=STEPS
    kinds:=current_kinds(t)
    for step,i in steps {
        buffer:[4]u8
        name:=asset.fourcc_text(step.kind,&buffer)
        testing.expectf(t,step.migrate!=nil && step.to==step.from+1,"%s %d to %d is one version, with what makes it",name,step.from,step.to)
        for other in steps[:i] {testing.expectf(t,other.kind!=step.kind || other.from!=step.from,"%s has two steps from version %d",name,step.from)}
        known:=false
        for current in kinds {known||=current.kind==step.kind && step.to<=current.version}
        testing.expectf(t,known,"%s %d is no version of a kind of this checkout",name,step.to)
    }
    for current in kinds {
        version:u16
        for oldest in OLDEST {
            if asset.fourcc(oldest.kind)==current.kind {version=oldest.version}
        }
        if !testing.expectf(t,version>0,"%s has no row in OLDEST: give it the version it has, %d",current.name,current.version) {continue}
        testing.expectf(t,version<=current.version,"%s: the oldest version, %d, is above the one written, %d",current.name,version,current.version)
        next: for version<current.version {
            for step in steps {
                if step.kind==current.kind && step.from==version {version=step.to;continue next}
            }
            testing.expectf(t,false,"%s: no step takes version %d to %d, and this build writes %d: register it in STEPS",current.name,version,version+1,current.version)
            break
        }
    }
}
