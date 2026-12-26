#+build linux
package platform

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"

// Moves a file or folder to the trash of the user, as the freedesktop.org
// trash specification describes it: the file goes to Trash/files and a
// .trashinfo with its path and the time goes to Trash/info, which file
// managers read to bring it back. path is absolute. A file on another device
// than the home trash goes to the trash of its own mount (trash_of_mount),
// since a rename cannot cross devices.
trash :: proc(path:string) -> bool {
    if path=="" {return false}
    data,error:=os.user_data_dir(context.temp_allocator)
    if error!=nil {return false}
    root:=strings.concatenate({data,"/Trash"},context.temp_allocator)
    if os.make_directory_all(root)!=nil {return false}
    home,item:posix.stat_t
    if posix.stat(strings.clone_to_cstring(root,context.temp_allocator),&home)!=.OK ||
       posix.lstat(strings.clone_to_cstring(path,context.temp_allocator),&item)!=.OK {return false}
    if item.st_dev!=home.st_dev {
        root=trash_of_mount(path,item.st_dev)
        if root=="" {return false}
    }
    files:=strings.concatenate({root,"/files"},context.temp_allocator)
    info:=strings.concatenate({root,"/info"},context.temp_allocator)
    if os.make_directory_all(files)!=nil {return false}
    if os.make_directory_all(info)!=nil {return false}
    now:=posix.time(nil)
    local:posix.tm
    if posix.localtime_r(&now,&local)==nil {return false}
    record:=fmt.tprintf("[Trash Info]\nPath=%s\nDeletionDate=%04d-%02d-%02dT%02d:%02d:%02d\n",trash_escape(path),
        local.tm_year+1900,local.tm_mon+1,local.tm_mday,local.tm_hour,local.tm_min,local.tm_sec)
    name:=filepath.base(path)
    for attempt in 1..=1000 {
        taken:=attempt==1?name:fmt.tprintf("%s.%d",name,attempt)
        // The info file is created first and alone: it is what reserves the name.
        info_path:=strings.concatenate({info,"/",taken,".trashinfo"},context.temp_allocator)
        handle:=posix.open(strings.clone_to_cstring(info_path,context.temp_allocator),{.WRONLY,.CREAT,.EXCL},{.IRUSR,.IWUSR})
        if handle<0 {
            if posix.errno()==.EEXIST {continue}
            return false
        }
        written:=posix.write(handle,raw_data(record),uint(len(record)))
        posix.close(handle)
        target:=strings.concatenate({files,"/",taken},context.temp_allocator)
        if written!=len(record) || os.exists(target) || posix.rename(strings.clone_to_cstring(path,context.temp_allocator),strings.clone_to_cstring(target,context.temp_allocator))!=0 {
            os.remove(info_path)
            if written==len(record) && os.exists(target) {continue}
            return false
        }
        return true
    }
    return false
}

// The trash of the mount that holds path, whose files are on device: the
// first of $topdir/.Trash/$uid, under a shared .Trash that is a sticky folder
// and no link, and $topdir/.Trash-$uid, which only the user may own. "": none.
@(private="file")
trash_of_mount :: proc(path:string,device:posix.dev_t) -> string {
    top:=os.dir(path)
    for {
        parent:=os.dir(top)
        if parent=="" {parent="/"}
        above:posix.stat_t
        if parent==top || posix.stat(strings.clone_to_cstring(parent,context.temp_allocator),&above)!=.OK ||
           above.st_dev!=device {break}
        top=parent
    }
    if top=="/" {top=""}
    uid:=posix.getuid()
    owner:=(posix.mode_t){.IRUSR,.IWUSR,.IXUSR}
    shared:=strings.concatenate({top,"/.Trash"},context.temp_allocator)
    info:posix.stat_t
    if posix.lstat(strings.clone_to_cstring(shared,context.temp_allocator),&info)==.OK &&
       posix.S_ISDIR(info.st_mode) && .ISVXT in info.st_mode {
        mine:=fmt.tprintf("%s/%d",shared,uid)
        if trash_folder_mine(mine,uid,owner) {return mine}
    }
    mine:=fmt.tprintf("%s/.Trash-%d",top,uid)
    return mine if trash_folder_mine(mine,uid,owner) else ""
}

// Whether folder is a folder of uid and no link, made with mode when missing.
@(private="file")
trash_folder_mine :: proc(folder:string,uid:posix.uid_t,mode:posix.mode_t) -> bool {
    name:=strings.clone_to_cstring(folder,context.temp_allocator)
    if posix.mkdir(name,mode)!=.OK && posix.errno()!=.EEXIST {return false}
    info:posix.stat_t
    return posix.lstat(name,&info)==.OK && posix.S_ISDIR(info.st_mode) && info.st_uid==uid
}

// A path as the Path key of a .trashinfo has it: the bytes that are not
// letters, digits, the unreserved marks or separators as %XX.
@(private="file")
trash_escape :: proc(path:string) -> string {
    b:=strings.builder_make(context.temp_allocator)
    for c in transmute([]u8)path {
        switch c {
        case 'a'..='z','A'..='Z','0'..='9','-','_','.','~','/':strings.write_byte(&b,c)
        case:fmt.sbprintf(&b,"%%%02X",c)
        }
    }
    return strings.to_string(b)
}
