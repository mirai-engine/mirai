package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:host"
import "mirai:platform"
import "mirai:std/base"
import "mirai:std/subprocess"

// The folder the player of a_player_gets_whole_lines_and_every_tap_through_a_full_pipe works in.
PLAYER_INPUT_HELPER :: "MIRAI_PLAYER_INPUT_HELPER"

PLAYER_INPUT_FIRST :: 5000 // bytes the player reads between the gates

// The player of a_player_gets_whole_lines_and_every_tap_through_a_full_pipe,
// which runs this executable again with this test alone: it reads nothing
// until the folder has open, then PLAYER_INPUT_FIRST bytes, then the rest
// once it has rest, and keeps all of stdin in got. Without the variable it
// does nothing.
@(test)
player_input_helper_reads_after_the_gate :: proc(t:^testing.T) {
    folder,asked:=os.lookup_env(PLAYER_INPUT_HELPER,context.temp_allocator)
    if !asked {return}
    got:=make([dynamic]u8,context.temp_allocator)
    buffer:[4096]u8
    for gate,limit in ([2]string{"open","rest"}) {
        for _ in 0..<3000 {
            if os.is_file(fmt.tprintf("%s/%s",folder,gate)) {break}
            time.sleep(10*time.Millisecond)
        }
        for limit==1 || len(got)<PLAYER_INPUT_FIRST {
            n,error:=os.read(os.stdin,buffer[:limit==1?len(buffer):min(len(buffer),PLAYER_INPUT_FIRST-len(got))])
            if n<=0 || error!=nil {break}
            append(&got,..buffer[:n])
        }
    }
    _=os.write_entire_file(fmt.tprintf("%s/got",folder),got[:])
}

// A player that stops reading fills its pipe and then the queue of the
// editor, which the pipe takes in pieces that end anywhere. The player still
// reads whole lines in order; once a line found no room, the rest wait for
// a reset that releases what the lost lines held and gives the focus back,
// and a controller tap made meanwhile comes with the next sample.
@(test)
a_player_gets_whole_lines_and_every_tap_through_a_full_pipe :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"player-input")
    if folder=="" {return}
    environment,_:=subprocess.inherited_environment()
    append(&environment,strings.concatenate({PLAYER_INPUT_HELPER,"=",folder},context.temp_allocator))
    handle,error:=subprocess.start({command={os.args[0],"-tests:player_input_helper_reads_after_the_gate"},env=environment[:]},{},.Merged)
    if !testing.expect_value(t,error,nil) {return}
    process:=new(Player_Process,context.temp_allocator)
    process.handle=handle
    gate,rest:=fmt.tprintf("%s/open",folder),fmt.tprintf("%s/rest",folder)
    defer {
        _=os.write_entire_file(gate,[]u8{})
        _=os.write_entire_file(rest,[]u8{})
        subprocess.stdin_close(&process.handle)
        _,_=subprocess.wait(&process.handle,30*time.Second)
        subprocess.release(&process.handle)
    }
    drain :: proc(process:^Player_Process) {
        buffer:[4096]u8
        for {
            count,open:=subprocess.read(&process.handle,.Stdout,buffer[:])
            if count<len(buffer) || !open {break}
        }
    }

    player_focus(process,true)
    KEYS:=[2]string{"key 4 1 0","key 4 0 0"}
    sent:=0
    for sent<1<<20 && !process.reset {
        if player_send(process,KEYS[sent%2]) {sent+=1}
    }
    testing.expect(t,process.reset && process.queued>len(process.queue)-len(KEYS[0])-1)
    testing.expectf(t,(sent+1)*(len(KEYS[0])+1)>PLAYER_PROCESS_QUEUE+4096,"%d lines filled the pipe and the queue",sent)
    testing.expect(t,!player_send(process,"key 5 1 0"),"no line jumps over the reset")
    pad:=platform.Gamepad_State{connected=true,family=.Xbox,pressed={.South},released={.South}}
    player_gamepad_send(process,pad)
    pad.pressed,pad.released={},{}
    player_gamepad_send(process,pad)

    // The player takes a few bytes: the pipe takes part of the queue, cut
    // inside a line, and the rest waits for its turn.
    full:=process.queued
    testing.expect(t,os.write_entire_file(gate,[]u8{})==nil)
    for _ in 0..<3000 {
        drain(process)
        player_flush(process)
        if process.queued<full {break}
        time.sleep(time.Millisecond)
    }
    testing.expectf(t,process.queued>0 && process.queued<full,"the pipe took %d of %d bytes",full-process.queued,full)
    testing.expect(t,os.write_entire_file(rest,[]u8{})==nil)
    for _ in 0..<3000 {
        drain(process)
        player_gamepad_send(process,pad)
        if process.queued==0 && process.pad.connected {break}
        time.sleep(time.Millisecond)
    }
    testing.expect(t,process.queued==0 && !process.reset && process.taps=={})
    testing.expect(t,player_send(process,"key 6 1 0"))
    for _ in 0..<3000 {
        if process.queued==0 {break}
        drain(process)
        player_flush(process)
        time.sleep(time.Millisecond)
    }
    subprocess.stdin_close(&process.handle)
    for _ in 0..<3000 {
        drain(process)
        if state,_:=subprocess.wait(&process.handle,0);state.exited {break}
        time.sleep(10*time.Millisecond)
    }
    got,read_error:=os.read_entire_file(fmt.tprintf("%s/got",folder),context.temp_allocator)
    if !testing.expect_value(t,read_error,nil) {return}

    buffer:[128]u8
    tap:=host.player_gamepad_line(buffer[:],{connected=true,family=.Xbox,pressed={.South},released={.South}})
    expected:=strings.builder_make(context.temp_allocator)
    strings.write_string(&expected,"focus 1\n")
    for i in 0..<sent {fmt.sbprintf(&expected,"%s\n",KEYS[i%2])}
    fmt.sbprintf(&expected,"focus 0\nfocus 1\n%skey 6 1 0\n",tap)
    want:=strings.to_string(expected)
    if string(got)!=want {
        same:=0
        for same<min(len(got),len(want)) && got[same]==want[same] {same+=1}
        testing.expectf(t,false,"%d of %d bytes arrived; they differ from byte %d: %q",len(got),len(want),same,string(got[same:min(len(got),same+64)]))
    }
}
