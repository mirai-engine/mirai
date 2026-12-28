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
    Release_Room=kai.MSG_EXTENSION, // game, size i64: whether the account may publish that many bytes of it
    Release_Commit,        // signed manifest -> lacking u32: published when 0, else that many chunks of it are
                           // not in the store of the account (kai.RELEASES), where Put sends them
    Release_Resolve,       // game, release (zero: head) -> signed manifest
    Release_Get,           // game, release, target, count u16 x address -> as kai's Get, of that game's files
    Release_Packed,        // the same -> as kai's Packed
    Release_Rollback,      // game, release
    Release_List,          // game -> head, count u16 x release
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
