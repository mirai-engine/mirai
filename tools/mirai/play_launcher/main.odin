package play_launcher

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "mirai:std/subprocess"

EDITOR_EXE :: "mirai-editor.exe" when ODIN_OS==.Windows else "mirai-editor"

main :: proc() {
    a:=context.temp_allocator
    self_dir,dir_err:=os.get_executable_directory(a)
    if dir_err!=nil || self_dir=="" {
        fmt.eprintln("Mirai Play: cannot find its installation folder")
        os.exit(1)
    }
    root:=play_package_root(self_dir)
    editor,e1:=filepath.join({root,".mirai","engine","release",EDITOR_EXE},a)
    app,e2:=filepath.join({root,"app"},a)
    if e1!=nil || e2!=nil || !os.is_file(editor) || !os.is_dir(app) {
        fmt.eprintfln("Mirai Play: incomplete installation in %s",root)
        os.exit(1)
    }
    cmd:=make([dynamic]string,0,8+len(os.args),a)
    append(&cmd,editor,"--project",app,"--engine",root,"--launcher","--play-only","--no-api")
    if len(os.args)>1 {append(&cmd,..os.args[1:])}
    process,err:=subprocess.start({
        working_dir=root,command=cmd[:],
        stdin=os.stdin,stdout=os.stdout,stderr=os.stderr,
    })
    if err!=nil {
        fmt.eprintfln("Mirai Play: could not start %s: %v",editor,err)
        os.exit(127)
    }
    state,wait_err:=subprocess.wait(&process)
    if wait_err!=nil {
        fmt.eprintfln("Mirai Play: %v",wait_err)
        os.exit(1)
    }
    os.exit(state.exit_code)
}

// Inside Mirai Play.app/Contents/MacOS the package root is three levels up;
// on Linux and Windows the launcher sits directly in the package root.
play_package_root :: proc(self_dir:string) -> string {
    if filepath.base(self_dir)=="MacOS" {
        contents:=filepath.dir(self_dir)
        if filepath.base(contents)=="Contents" {
            return filepath.dir(filepath.dir(contents))
        }
    }
    return self_dir
}
