package kai

import "mirai:store"

// A mount: an entry of a tree that stands for another repository of the org
// at one revision of it. The entry names a Mount object, so two trees that
// pin one revision share it, and the record names the repository and the
// revision. Only the format is here: every walk carries the record with the
// folders of its tree (reach.odin), whatever lists or compares the files of
// a tree refuses one that holds a mount (tree_files, tree_diff), and a merge
// takes a mount only whole, from the one side that moved it (merge_terms), so
// no snapshot, checkout or merge ever takes one for a file.

MOUNT_FILE :: u8(1) // the repository holds one file, which stands where the entry is, and not a folder

// What a mount pins.
Mount_Pin :: struct {
    repo:Repo_Id,
    revision:Revision,
}

@(private)
Mount_Record :: struct #packed {
    magic:u32,
    flags:u8, // MOUNT_FILE
    reserved:[3]u8,
    repo:Repo_Id,
    revision:Revision,
}

mount_encode :: proc(pin:Mount_Pin,flags:u8=0) -> (bytes:[size_of(Mount_Record)]u8,error:Error) {
    if pin.repo=={} || pin.revision=={} || flags&~MOUNT_FILE!=0 {return {},.Invalid_Argument}
    return transmute([size_of(Mount_Record)]u8)Mount_Record{magic=KAI_MAGIC,flags=flags,repo=pin.repo,revision=pin.revision},.None
}

// What the bytes of a mount pin, checked: their size, every flag and that
// they name a repository and a revision.
mount_decode :: proc(bytes:[]u8) -> (pin:Mount_Pin,flags:u8,error:Error) {
    if len(bytes)!=size_of(Mount_Record) {return {},0,.Corrupt}
    r:=Reader{data=bytes}
    record:=read_value(&r,Mount_Record)
    if record.magic!=KAI_MAGIC || record.flags&~MOUNT_FILE!=0 || record.reserved!={} || record.repo=={} || record.revision=={} {return {},0,.Corrupt}
    return {record.repo,record.revision},record.flags,.None
}

// Puts the record of a mount: its entry, without a name.
mount_put :: proc(s:^store.Store,pin:Mount_Pin,flags:u8=0) -> (entry:Tree_Entry,error:Error) {
    bytes:=mount_encode(pin,flags) or_return
    entry.kind,entry.files=.Mount,1
    entry.address=object_put(s,.Mount,bytes[:]) or_return
    return
}

mount_get :: proc(s:^store.Store,address:store.Hash) -> (pin:Mount_Pin,flags:u8,error:Error) {
    bytes:=object_get(s,address,.Mount,context.temp_allocator,limit=size_of(Mount_Record)) or_return
    return mount_decode(bytes)
}
