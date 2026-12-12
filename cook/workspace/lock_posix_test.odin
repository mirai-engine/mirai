#+build !windows
package workspace

import "core:fmt"
import "core:sys/posix"
import "core:testing"
import "mirai:std/base"

// A fork duplicates the open file until exec even with CLOEXEC. Only a deliberate
// handover lets that duplicate keep the lock.
@(test)
only_a_handover_leaves_the_lock_with_an_inherited_descriptor :: proc(t:^testing.T) {
    root:=base.test_folder(t,"inherit")
    if root=="" {return}
    path:=fmt.tprintf("%s/test.lock",root)
    for hand_over in ([2]bool{false,true}) {
        lock,taken:=lock_acquire(path,"parent")
        if !testing.expect(t,taken) {return}
        defer lock_release(&lock)
        child:=posix.dup(posix.FD(lock.handle))
        if !testing.expect(t,child>=0) {return}
        if hand_over {lock_hand_over(&lock)} else {lock_release(&lock)}
        available:=lock_wait(path,limit=1)
        posix.close(child)
        testing.expect_value(t,available,!hand_over)
        testing.expect(t,lock_wait(path,limit=1))
    }
}
