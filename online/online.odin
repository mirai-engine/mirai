// Mirai's own services on a Kai server, as whoever asks for them sees them:
// friends, the releases of games, and the leases and tickets of their matches,
// all of the users of that server. The records both ends read are here with what a machine asks
// over its connection to the server (kai/remote); the server's side is
// online/service, which plugs into kai/hub.
// Kai itself knows none of it.
package online

import "mirai:kai"
import "mirai:kai/remote"

// The kinds of messages these services add to a server's own (kai.Msg), each
// asked and answered as those are.
Msg :: enum u8 {
    Release_Upload_Begin=kai.MSG_EXTENSION,  // digest, size i64 -> offset i64, sealed u8
    Release_Upload_Chunk,  // offset i64, bytes (on the grant of Begin)
    Release_Upload_Copy,   // package, from i64, offset i64, size u32, digest -> copied u8: that
                           // range of a sealed package of the account, if those are its bytes
    Release_Upload_Finish, // seal the current upload
    Release_Commit,        // signed manifest
    Release_Resolve,       // game, release (zero: head) -> signed manifest
    Release_Download_Chunk,// game, release, target, offset i64, size u32 (<= FRAME_FILL) -> bytes
    Release_Rollback,      // game, release
    Release_List,          // game -> head, count u16 x release
    Release_Room,          // game, size i64: whether the account may publish that many bytes of it
    Release_Locate,        // game, release, target, count u16 x Release_Span -> reads u16 x (URL,
                           // offset u64, size u32, parts u16 x kai.Located_Part): what of the
                           // package a bucket gives. The rest comes by Download_Chunk
    Release_Remove,        // game, operator secret (zero: its publisher's own), allow u8
    Account_Me,            // -> presence u8, match (zero: none), game, release, joinable u8
    Account_Presence_Set,  // presence u8
    Friend_Request, Friend_Respond, Friend_Remove, Friend_Block, Friend_List,
    Friend_Match_Invite, Friend_Invites_Poll,
    Account_Watch,
}

@(private)
ask :: proc(l:^remote.Session,kind:Msg,body:[]u8,more:[]u8=nil) -> (id:u32,error:kai.Error) {
    return remote.ask(l,kai.Msg(kind),body,more)
}

@(private)
call :: proc(l:^remote.Session,kind:Msg,body:[]u8) -> (answer:[]u8,error:kai.Error) {
    return remote.call(l,kai.Msg(kind),body)
}

@(private)
send :: proc(l:^remote.Session,kind:Msg,w:^kai.Writer) -> (answer:[]u8,error:kai.Error) {
    return remote.send(l,kai.Msg(kind),w)
}
