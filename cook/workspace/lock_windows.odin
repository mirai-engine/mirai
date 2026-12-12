package workspace

import win "core:sys/windows"

// An open that shares nothing: a second process fails with a sharing violation.
@(private)
lock_try :: proc(path:string,mode:=Lock_Mode.Exclusive) -> (handle:uintptr,taken,failed:bool) {
    name:=win.utf8_to_wstring(path,context.temp_allocator)
    share:win.DWORD=win.FILE_SHARE_READ|win.FILE_SHARE_WRITE if mode!=.Exclusive else 0
    h:=win.CreateFileW(name,win.GENERIC_READ|win.GENERIC_WRITE,share,nil,win.OPEN_ALWAYS,win.FILE_ATTRIBUTE_NORMAL,nil)
    if h!=win.INVALID_HANDLE_VALUE {
        if mode==.Exclusive {return uintptr(h),true,false}
        flags:=win.DWORD(win.LOCKFILE_FAIL_IMMEDIATELY)
        if mode==.Observer {flags|=win.LOCKFILE_EXCLUSIVE_LOCK}
        at:win.OVERLAPPED
        if win.LockFileEx(h,flags,0,1,0,&at) {return uintptr(h),true,false}
        code:=win.GetLastError()
        win.CloseHandle(h)
        return 0,false,code!=win.ERROR_LOCK_VIOLATION && code!=win.ERROR_IO_PENDING
    }
    error:=win.GetLastError()
    busy:=error==win.ERROR_SHARING_VIOLATION || error==win.ERROR_ACCESS_DENIED
    return 0,false,!busy
}

@(private)
lock_close :: proc(handle:uintptr,hand_over:=false) {
    win.CloseHandle(win.HANDLE(handle))
}
