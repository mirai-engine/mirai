#+build darwin
package subprocess

import "core:c"
import "core:sys/posix"
import "core:testing"

@(test)
watcher_closes_every_batch_before_signaling_ready :: proc(t:^testing.T) {
    pipe:[2]posix.FD
    if !testing.expect_value(t,posix.pipe(&pipe),.OK) {return}
    defer posix.close(pipe[0])
    defer posix.close(pipe[1])

    copies:[70]posix.FD
    opened:=0
    defer for fd in copies[:opened] {_=posix.close(fd)}
    for &fd in copies {
        fd=posix.FD(posix.fcntl(pipe[1],.DUPFD,128))
        if !testing.expect(t,fd>=128) {return}
        opened+=1
    }

    watcher:=posix.fork()
    if watcher==0 {
        descriptors_close(pipe[1])
        if posix.fcntl(pipe[1],.GETFD)<0 || posix.fcntl(pipe[0],.GETFD)>=0 {posix._exit(1)}
        for fd in copies {if posix.fcntl(fd,.GETFD)>=0 {posix._exit(1)}}
        posix._exit(0)
    }
    if !testing.expect(t,watcher>0) {return}
    status:c.int
    waited:=posix.waitpid(watcher,&status,{})
    for waited<0 && posix.errno()==.EINTR {waited=posix.waitpid(watcher,&status,{})}
    testing.expect_value(t,waited,watcher)
    testing.expect(t,posix.WIFEXITED(status) && posix.WEXITSTATUS(status)==0)
}
