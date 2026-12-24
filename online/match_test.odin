package online

import "core:testing"
import "mirai:kai"


@(test)
match_ticket_scope_and_replay :: proc(t:^testing.T) {
    hub,host:=kai.identity_make(),kai.identity_make()
    lease:=Match_Lease{match_id={0=1},game_id={0=2},release_id={0=3},host_dh={0=4},
                       epoch=5,max_players=8,guests_allowed=1,joining_open=1}
    testing.expect_value(t,match_lease_sign(.Announce,&lease,&host),kai.Error.None)
    testing.expect(t,!match_lease_verify(.Renew,&lease))
    testing.expect_value(t,u64(lease.seq),u64(1))
    for i in 0..<3 {
        changed:=lease
        switch i {
        case 0: changed.seq+=1
        case 1: changed.current_players+=1
        case 2: changed.host_dh[31]~=1
        }
        testing.expect(t,!match_lease_verify(.Announce,&changed))
    }
    ticket:=Match_Ticket{match_id=([16]u8)(lease.match_id),game_id=([16]u8)(lease.game_id),
                         release_id=([16]u8)(lease.release_id),ticket_id={0=1},
                         host_key=([32]u8)(host.key),epoch=5,guest_session_key={0=6},
                         expires_at=20,is_guest=1}
    testing.expect_value(t,match_ticket_sign(&ticket,&hub),kai.Error.None)
    ledger:Ticket_Ledger
    guest:=kai.Key(ticket.guest_session_key)
    testing.expect_value(t,match_ticket_verify(&ticket,hub.key,20),kai.Error.Expired)
    ticket.epoch+=1
    testing.expect_value(t,match_ticket_verify(&ticket,hub.key,10),kai.Error.Unauthorized)
    ticket.epoch-=1
    take :: proc(t:^Match_Ticket,k:kai.Key,l:^Match_Lease,g:kai.Key,u:^Ticket_Ledger) -> kai.Error {
        return match_ticket_consume(t,k,10,l,g,u)
    }
    testing.expect_value(t,take(&ticket,hub.key,&lease,{},&ledger),kai.Error.Unauthorized)
    lease.epoch+=1
    testing.expect_value(t,take(&ticket,hub.key,&lease,guest,&ledger),kai.Error.Unauthorized)
    lease.epoch-=1
    testing.expect_value(t,take(&ticket,hub.key,&lease,guest,&ledger),kai.Error.None)
    testing.expect_value(t,take(&ticket,hub.key,&lease,guest,&ledger),kai.Error.Unauthorized)
    ticket.ticket_id={0=2}
    testing.expect_value(t,match_ticket_sign(&ticket,&hub),kai.Error.None)
    testing.expect_value(t,take(&ticket,hub.key,&lease,guest,&ledger),kai.Error.None)
}
