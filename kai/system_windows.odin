package kai

import "core:os"
import win "core:sys/windows"
import "core:time"
import "kai:std/base"

// A request to stop this process: Ctrl+C, Ctrl+Break or the end of its
// console. The system calls the handler on a thread of its own and hands it
// nothing of the process's, so both find one event by the process's id.
Stop :: struct {
    event:win.HANDLE, // set once a stop was asked
}

@(private="file")
stop_event :: proc "contextless" () -> win.HANDLE {
    name:[32]u16
    n:=0
    for c in "kai-stop-" {
        name[n]=u16(c)
        n+=1
    }
    digits:[10]u16
    count:=0
    for id:=win.GetCurrentProcessId();id>0 || count==0;id/=10 {
        digits[count]=u16('0'+id%10)
        count+=1
    }
    for count>0 {
        count-=1
        name[n]=digits[count]
        n+=1
    }
    return win.CreateEventW(nil,true,false,cstring16(&name[0]))
}

// Begins to listen for a stop.
stop_listen :: proc(s:^Stop) -> bool {
    s.event=stop_event()
    if s.event==nil {return false}
    return bool(win.SetConsoleCtrlHandler(proc "system" (kind:win.DWORD) -> win.BOOL {
        event:=stop_event()
        if event==nil {return false}
        win.SetEvent(event)
        // When its console ends, the system ends the process as this returns:
        // it waits here, and the process ends once its stop did.
        if kind!=win.CTRL_C_EVENT && kind!=win.CTRL_BREAK_EVENT {win.Sleep(win.INFINITE)}
        return true
    },true))
}

// Whether a stop was asked, waited for up to wait.
stop_asked :: proc(s:^Stop,wait:time.Duration) -> bool {
    return win.WaitForSingleObject(s.event,win.DWORD(time.duration_milliseconds(wait)))==win.WAIT_OBJECT_0
}

// The lock of a workspace: a file held open with an exclusive LockFileEx,
// which the system lets go when the process ends.
Lock :: struct {
    file:^os.File,
}

@(private)
lock_take :: proc(path:string) -> (lock:Lock,error:Error) {
    file,e:=os.open(path,{.Read,.Write,.Create})
    if e!=nil {return {},.Io}
    overlapped:win.OVERLAPPED
    if !win.LockFileEx(win.HANDLE(os.fd(file)),win.LOCKFILE_EXCLUSIVE_LOCK|win.LOCKFILE_FAIL_IMMEDIATELY,0,1,0,&overlapped) {
        os.close(file)
        return {},.Locked
    }
    return {file},.None
}

@(private)
lock_release :: proc(lock:^Lock) {
    if lock.file==nil {return}
    os.close(lock.file)
    lock^={}
}

// What tells a file from another that took its place with the same size and
// time: nothing here. A folder's listing gives no file index, and one read
// from the file alone would differ from it in every row.
@(private)
file_inode :: proc(info:os.File_Info) -> u64 {return 0}

// Replaces to with from, retrying briefly while a scanner or reader holds to.
@(private)
file_rename :: proc(from,to:string) -> bool {return file_move(from,to,win.MOVEFILE_REPLACE_EXISTING)==.Done}

// Gives from the name to, unless something has it.
@(private)
file_rename_new :: proc(from,to:string) -> Rename_Result {return file_move(from,to,0)}

@(private="file")
file_move :: proc(from,to:string,flags:win.DWORD) -> Rename_Result {
    a,ea:=base.file_path(from)
    b,eb:=base.file_path(to)
    if ea!=nil || eb!=nil {return .Failed}
    wa:=win.utf8_to_wstring(a,context.temp_allocator)
    wb:=win.utf8_to_wstring(b,context.temp_allocator)
    if wa==nil || wb==nil {return .Failed}
    for attempt in 0..<25 {
        if win.MoveFileExW(wa,wb,flags) {return .Done}
        code:=win.GetLastError()
        if code==win.ERROR_ALREADY_EXISTS || code==win.ERROR_FILE_EXISTS {return .Taken}
        if code!=win.ERROR_SHARING_VIOLATION && code!=win.ERROR_ACCESS_DENIED {return .Failed}
        time.sleep(time.Duration(attempt+1)*time.Millisecond)
    }
    return .Failed
}

// This machine's host name, in buffer; empty when the system gives none.
host_name :: proc(buffer:[]u8) -> string {
    name,found:=os.lookup_env("COMPUTERNAME",context.temp_allocator)
    if !found {return ""}
    return string(buffer[:copy(buffer,name)])
}

// Makes a file a checkout wrote, open to write, outlive a power cut before it
// takes its name (FlushFileBuffers): Windows flushes a whole volume for an
// administrator alone.
@(private)
file_sync :: proc(file:^os.File) -> bool {return os.sync(file)==nil}

// The volume keeps its names in order by its own journal, and gives no
// program a folder to flush.
@(private)
files_sync :: proc(root:string,folders:[]string) -> bool {return true}
