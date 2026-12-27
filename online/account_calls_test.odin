package online

import "core:testing"
import "mirai:kai"

@(test)
account_reply_rejects_short_reads_invalid_flags_and_trailing_data :: proc(t:^testing.T) {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,u8(0))
    kai.write_value(&w,Match_Id{0=1})
    kai.write_value(&w,Game_Id{0=2})
    kai.write_value(&w,Release_Id{0=3})
    kai.write_value(&w,u8(1))
    valid:=len(w.data)
    kai.write_value(&w,u8(1))
    for n in 0..=len(w.data) {
        r:=kai.Reader{data=w.data[:n]}
        _,e:=read_account(&r)
        testing.expect(t,(e==.None)==(n==valid))
    }
    // Each of the match, its game and its release is there or none is.
    for i in ([]int{valid-1,valid-17,valid-33,valid-49,0}) {
        old:=w.data[i]
        w.data[i]=i==valid-1 || i==0?2:0
        r:=kai.Reader{data=w.data[:valid]}
        _,e:=read_account(&r)
        testing.expect_value(t,e,kai.Error.Corrupt)
        w.data[i]=old
    }
}
