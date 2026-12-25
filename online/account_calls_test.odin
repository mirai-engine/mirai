package online

import "core:testing"
import "mirai:kai"

@(test)
account_reply_rejects_short_reads_invalid_flags_and_trailing_data :: proc(t:^testing.T) {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,kai.Principal_Id{0=1})
    kai.write_sized(&w,"alice")
    kai.write_sized(&w,"Alice")
    flag:=len(w.data)
    kai.write_value(&w,u8(0))
    kai.write_value(&w,u16le(1))
    kai.write_value(&w,kai.Key{0=2})
    kai.write_sized(&w,"portable")
    kai.write_value(&w,i64le(1))
    kai.write_value(&w,i64le(0))
    kai.write_value(&w,u16le(0))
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
    for i in ([]int{valid-1,valid-17,valid-33,valid-49,flag}) {
        old:=w.data[i]
        w.data[i]=i==valid-1 || i==flag?2:0
        r:=kai.Reader{data=w.data[:valid]}
        _,e:=read_account(&r)
        testing.expect_value(t,e,kai.Error.Corrupt)
        w.data[i]=old
    }
}
