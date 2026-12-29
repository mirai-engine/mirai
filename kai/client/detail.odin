package client

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import lines_diff "kai:std/diff"
import "kai:store"
import vcs "kai:kai"

// What a commit did to one file, as the editor and kai.log show it: a text file as its lines with their numbers, the runs it did not
// touch folded; an asset as the rows and fields the structural driver tells
// apart; a binary or oversized file as its sizes. Bounded: past DETAIL_ROWS
// rows the rest is only counted, and a line keeps DETAIL_LINE bytes.

DETAIL_ROWS :: 1000    // rows a detail keeps
DETAIL_BYTES :: 1<<22  // bytes of a side past which a file is oversized
DETAIL_LINE :: 512     // bytes of a row's text
DETAIL_CONTEXT :: 3    // lines kept around what changed

// How much of a text a detail keeps: its rows, the bytes of each row and the
// lines of both sides past which it is not compared (Too_Large).
Detail_Text :: struct {rows,line,lines:int}
DETAIL_TEXT :: Detail_Text{rows=DETAIL_ROWS,line=DETAIL_LINE,lines=max(int)}

Detail_Kind :: enum u8 {Text,Asset,Binary,Oversized}

Detail_Row_Kind :: enum u8 {
    Fold,    // kept lines folded: skipped says how many
    Kept,
    Added,
    Removed,
    Changed, // a field of an asset
}

// The mark of each kind of row, as kai.log and the detail show it.
DETAIL_MARKS :: [Detail_Row_Kind]string{.Fold="",.Kept=" ",.Added="+",.Removed="-",.Changed="~"}

Detail_Row :: struct {
    kind:Detail_Row_Kind,
    old,new:i32, // of a text: its line on each side, from 1; 0 where it is not
    skipped:i32, // of a fold: the lines it stands for
    text:string, // the line, or the path in the asset and its values
    key:u64,     // of an asset: the entity or row it is on; 0 none
    name:string, // the entity of key
}

File_Detail :: struct {
    path:string,
    mark:u8,                 // A added, D removed, M changed, C in conflict
    kind:Detail_Kind,
    before,after:u64,        // bytes of each side
    added,removed,changed:int, // lines; of an asset, its rows and fields
    rows:[]Detail_Row,
    cut:int,                 // rows past DETAIL_ROWS, not kept
    missing:[2]store.Hash,   // when it returns Missing: the side before and after whose bytes a peer has
}

// What the commit at revision did to the file at path, in allocator:
// Invalid_Argument when the commit did not change it; Missing, with
// out.missing, while the bytes of a side are not in the store.
file_detail :: proc(w:^vcs.Workspace,revision:vcs.Revision,path:string,out:^File_Detail,allocator:=context.temp_allocator,host:=Host{}) -> vcs.Error {
    diffs:=make([dynamic]vcs.Diff,context.temp_allocator)
    diff(w,revision,&diffs) or_return
    return diff_detail(w,diffs[:],path,out,allocator,host)
}

// Look up a file in the sorted diff once computed for the whole report.
// A conflict inherited unchanged from a parent has no entry.
diff_detail :: proc(w:^vcs.Workspace,diffs:[]vcs.Diff,path:string,out:^File_Detail,allocator:=context.temp_allocator,host:=Host{},stat:=false) -> vcs.Error {
    at,found:=slice.binary_search_by(diffs,path,proc(d:vcs.Diff,p:string) -> slice.Ordering {return slice.cmp(d.path,p)})
    if !found {return .Invalid_Argument}
    d:=diffs[at]
    out^={path=strings.clone(path,allocator),before=d.before.size,after=d.after.size,mark=vcs.diff_mark(d)}
    if d.before.size>DETAIL_BYTES || d.after.size>DETAIL_BYTES {
        out.kind=.Oversized
        return .None
    }
    sides:[2][]u8
    missing:=false
    for f,k in ([2]vcs.File{d.before,d.after}) {
        if f.address=={} {continue}
        e:vcs.Error
        if sides[k],e=vcs.file_bytes(w.repo.s,f.address,context.temp_allocator);e==.Missing {
            out.missing[k],missing=f.address,true
        } else if e!=.None {
            return e
        }
    }
    if missing {return .Missing}
    return detail_bytes(sides,DETAIL_TEXT,out,allocator,host,stat)
}

// What new is to old, both in memory, into the kind and rows of out: a nil
// side is an addition or removal. Too_Large past text.lines lines.
detail_bytes :: proc(sides:[2][]u8,text:Detail_Text,out:^File_Detail,allocator:=context.temp_allocator,host:=Host{},stat:=false) -> vcs.Error {
    if out==nil || text.line<0 || text.rows<0 || text.lines<0 {return .Invalid_Argument}
    if len(sides[0])>DETAIL_BYTES || len(sides[1])>DETAIL_BYTES {
        out.kind=.Oversized
        return .None
    }
    if host.detail!=nil && host.detail(sides,out,allocator) {return .None}
    for side in sides {
        if !utf8.valid_string(string(side)) || strings.index_byte(string(side),0)>=0 {
            out.kind=.Binary
            return .None
        }
    }
    old,new:=string(sides[0]),string(sides[1])
    if len(old)+len(new)>text.lines && strings.count(old,"\n")+strings.count(new,"\n")>text.lines {return .Too_Large}
    lines:=make([dynamic]lines_diff.Line,context.temp_allocator)
    stats,e:=lines_diff.lines(old,new,&lines,context.temp_allocator)
    if e!=.None {return e==.Too_Large?.Too_Large:.Out_Of_Memory}
    out.kind,out.added,out.removed=.Text,stats.added,stats.removed
    if stat {return .None}
    rows:=make([dynamic]lines_diff.Row,context.temp_allocator)
    if lines_diff.rows(lines[:],DETAIL_CONTEXT,&rows)!=.None {return .Out_Of_Memory}
    kept:=min(len(rows),text.rows)
    out.rows=make([]Detail_Row,kept,allocator)
    out.cut=len(rows)-kept
    for row,i in rows[:kept] {
        if row.line<0 {
            out.rows[i]={skipped=row.skipped}
            continue
        }
        l:=lines[row.line]
        kinds:=[lines_diff.Op]Detail_Row_Kind{.Same=.Kept,.Add=.Added,.Remove=.Removed}
        side:=l.op==.Remove?old:new
        out.rows[i]={kind=kinds[l.op],old=l.old,new=l.new,text=detail_line(side[l.start:l.end],text.line,allocator)}
    }
    return .None
}

// A line cut to limit bytes between characters, in allocator.
detail_line :: proc(text:string,limit:int,allocator:runtime.Allocator) -> string {
    cut:=min(len(text),limit)
    for cut>0 && cut<len(text) && text[cut]&0xC0==0x80 {cut-=1}
    return strings.clone(text[:cut],allocator)
}
