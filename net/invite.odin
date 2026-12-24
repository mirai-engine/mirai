package mirai_net

import "core:crypto"
import "core:crypto/x25519"
import "core:encoding/base64"
import "core:encoding/endian"
import "core:hash"
import "core:mem"
import "mirai:transport"

// Unpadded Base64url record with version, LAN and public IPv4, IPv6, the host public
// key, the admission secret and CRC-16. Absent endpoints are all zeroes.
//
// Holding the code is what lets in: the host answers only who knows its public
// key, and refuses who does not present the secret under it. Nobody can try
// secrets against recorded traffic without the private key, and against the host
// only as fast as it takes handshakes.

// The key of an invitation: a key pair and the secret. It belongs to one share: the
// one who serves makes it (invite_key) when the share starts, keeps it in
// memory and gives it to its Host, and it ends with the share; it is never
// written down. A client holds what its code carries, without private.
Invite_Key :: struct {
    private:transport.Key, // only the host that serves holds it
    public:transport.Key,  // what the code carries
    secret:u64,  // never zero
}

Invitation :: struct {
    lan:transport.Address,    // IPv4 on the host network
    public:transport.Address, // where its router mapped its port; none without a mapping
    ipv6:transport.Address,   // direct IPv6
    key:Invite_Key, // without private
}

// Why a text is not an invitation code.
Invite_Error :: enum u8 {
    None,
    Character,
    Length,
    Check,
    Version,
    Invalid,
}

INVITE_TEXT_BYTES :: (INVITE_RECORD_BYTES*8+5)/6

@(private) INVITE_VERSION :: 3
@(private) INVITE_IP6_AT :: 1+2*6
@(private) INVITE_KEY_AT :: INVITE_IP6_AT+18
@(private) INVITE_SECRET_AT :: INVITE_KEY_AT+transport.KEY_BYTES
@(private) INVITE_CHECK_AT :: INVITE_SECRET_AT+8
@(private) INVITE_RECORD_BYTES :: INVITE_CHECK_AT+2

// A new key for a share. Not ok when the system gives no secure random bytes.
invite_key :: proc() -> (key:Invite_Key,ok:bool) {
    when !crypto.HAS_RAND_BYTES {return}
    secret:u64
    crypto.rand_bytes(mem.ptr_to_bytes(&secret))
    return invite_key_from(transport.key_pair().private,secret),true
}

// The key of a share made from its private key and a secret; zero becomes one.
invite_key_from :: proc(private:transport.Key,secret:u64) -> Invite_Key {
    pair:=transport.key_pair_from(private)
    return {pair.private,pair.public,secret!=0?secret:1}
}

// Discover addresses only when creating or refreshing a code.
invite_make :: proc(key:Invite_Key,port:int,mapping:^transport.Port_Mapping=nil,ipv6:=true) -> Invitation {
    if port<=0 || port>65535 {return {}}
    invitation:=Invitation{lan=transport.address_local(.IP4,port),key={public=key.public,secret=key.secret}}
    if ipv6 {invitation.ipv6=transport.address_local(.IP6,port)}
    if mapping!=nil {
        if status:=transport.mapping_poll(mapping);status.phase==.Mapped && status.external.kind==.IP4 && status.external!=invitation.lan {invitation.public=status.external}
    }
    return invitation
}

// The parts of an invitation key that a client receives.
invite_key_valid :: proc(key:Invite_Key) -> bool {
    return key.secret!=0 && key.public[len(key.public)-1]&0x80==0 && key_usable(key.public)
}

// Whether a key is one to share a secret with: not zero nor another of the few points that share the
// same one with everybody.
@(private)
key_usable :: proc(key:transport.Key) -> bool {
    key:=key
    scalar,shared:transport.Key
    scalar[0]=1
    x25519.scalarmult(shared[:],scalar[:],key[:])
    return shared!={}
}

// Where the host of an invitation may be, the likeliest first.
invite_addresses :: proc(invite:Invitation) -> (addresses:[3]transport.Address,count:int) {
    for address in ([3]transport.Address{invite.lan,invite.public,invite.ipv6}) {
        if address.kind==.None {continue}
        addresses[count]=address
        count+=1
    }
    return
}

@(private)
invite_addresses_valid :: proc(invite:Invitation) -> bool {
    any_present:=false
    for a,i in ([3]transport.Address{invite.lan,invite.public,invite.ipv6}) {
        if a.kind==.None {continue}
        if a.kind!=(i==2?transport.Address_Kind.IP6:transport.Address_Kind.IP4) ||
           a.zone!=0 || transport.address_normalize(a)!=a {return false}
        any_present=true
    }
    return any_present
}

invite_encode :: proc(invitation:Invitation,allocator:=context.allocator) -> string {
    if !invite_addresses_valid(invitation) {return ""}
    record:[INVITE_RECORD_BYTES]u8
    record[0]=INVITE_VERSION
    at:=1
    for address,i in ([3]transport.Address{invitation.lan,invitation.public,invitation.ipv6}) {
        size:=i==2?16:4
        if address.kind!=.None {
            ip:=address.ip
            copy(record[at:at+size],ip[:size])
            endian.unchecked_put_u16be(record[at+size:],address.port)
        }
        at+=size+2
    }
    if !invite_key_valid(invitation.key) {return ""}
    public:=invitation.key.public
    copy(record[INVITE_KEY_AT:INVITE_SECRET_AT],public[:])
    endian.unchecked_put_u64be(record[INVITE_SECRET_AT:INVITE_CHECK_AT],invitation.key.secret)
    check:=hash.crc16_ccitt_0x1021(record[:INVITE_CHECK_AT])
    endian.unchecked_put_u16be(record[INVITE_CHECK_AT:],check)
    code,err:=base64.encode(record[:],base64.ENC_URL_TABLE,allocator,{.No_Padding})
    return err==nil?code:""
}

// The invitation of a code, or why it is not one.
invite_decode :: proc(text:string) -> (invitation:Invitation,error:Invite_Error) {
    if len(text)>INVITE_TEXT_BYTES {return {},.Length}
    record:[INVITE_RECORD_BYTES]u8
    bytes,err:=base64.decode_into_buf(record[:],text,base64.DEC_URL_TABLE,{.Strict,.No_Padding})
    if len(text)!=INVITE_TEXT_BYTES {
        // A complete, shorter record from another version is not a copying error.
        n:=len(bytes)-2
        if err==nil && n>0 && bytes[0]!=INVITE_VERSION &&
           hash.crc16_ccitt_0x1021(bytes[:n])==endian.unchecked_get_u16be(bytes[n:]) {
            return {},.Version
        }
        return {},.Length
    }
    if err!=nil || len(bytes)!=len(record) {return {},.Character}
    check:=hash.crc16_ccitt_0x1021(record[:INVITE_CHECK_AT])
    if endian.unchecked_get_u16be(record[INVITE_CHECK_AT:])!=check {return {},.Check}
    if record[0]!=INVITE_VERSION {return {},.Version}
    at:=1
    for address,i in ([3]^transport.Address{&invitation.lan,&invitation.public,&invitation.ipv6}) {
        size:=i==2?16:4
        copy(address.ip[:size],record[at:at+size])
        address.port=endian.unchecked_get_u16be(record[at+size:])
        at+=size+2
        if address.port==0 && address.ip=={} {continue}
        address.kind=i==2?.IP6:.IP4
    }
    if !invite_addresses_valid(invitation) {return {},.Invalid}
    key:=&invitation.key
    copy(key.public[:],record[INVITE_KEY_AT:INVITE_SECRET_AT])
    key.secret=endian.unchecked_get_u64be(record[INVITE_SECRET_AT:INVITE_CHECK_AT])
    if !invite_key_valid(key^) {return {},.Invalid}
    return invitation,.None
}

// What to tell whoever typed a text that is not an invitation code.
invite_error_text :: proc(error:Invite_Error) -> string {
    switch error {
    case .None:      return ""
    case .Character: return "an invitation uses unpadded Base64url. Copy the code exactly"
    case .Length:    return "the invitation length is wrong. Copy the whole code again"
    case .Check:     return "the invitation checksum failed. Copy the code again"
    case .Version:   return "the host and guest need the same version of Mirai"
    case .Invalid:   return "the invitation data is invalid. Ask the host for a new code"
    }
    return ""
}
