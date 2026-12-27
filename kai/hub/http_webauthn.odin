package hub

import "core:bytes"
import "core:crypto"
import "core:crypto/ecdsa"
import "core:crypto/ed25519"
import "core:crypto/rsa"
import "core:crypto/sha2"
import "core:encoding/base64"
import "core:encoding/cbor"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "mirai:kai/authority"

@(private)
web_sha :: proc(data:[]u8) -> (digest:[32]u8) {
    h:sha2.Context_256
    sha2.init_256(&h)
    sha2.update(&h,data)
    sha2.final(&h,digest[:])
    return
}

@(private)
web_b64 :: proc(data:[]u8) -> string {
    return base64.encode(data,base64.ENC_URL_TABLE,context.temp_allocator,{.No_Padding})
}

@(private)
web_decode :: proc(text:string) -> []u8 {
    if len(text)>32768 {return nil}
    data,e:=base64.decode(text,base64.DEC_URL_TABLE,context.temp_allocator,{.Strict,.No_Padding})
    return e==nil?data:nil
}

// Never infer a public RP from an arbitrary Host or forwarding header.
@(private)
web_rp :: proc(q:^HTTP_Request) -> (origin,rp:string) {
    origin=strings.trim_suffix(q.sv.options.http_public,"/")
    if origin=="" {
        rp="127.0.0.1"
        if q.host==fmt.tprintf("localhost:%d",q.sv.http_port) {rp="localhost"}
        return fmt.tprintf("http://%s:%d",rp,q.sv.http_port),rp
    }
    host:=strings.trim_prefix(strings.trim_prefix(origin,"https://"),"http://")
    if strings.has_prefix(host,"[") {rp,_=http_split(host[1:],']')}
    else {rp,_=http_split(host,':')}
    return
}

@(private)
web_client :: proc(raw:[]u8,origin,kind:string,challenge:[32]u8) -> bool {
    c:struct {kind:string `json:"type"`,origin,challenge:string,crossOrigin:bool}
    if len(raw)==0 || json.unmarshal(raw,&c,.JSON,allocator=context.temp_allocator)!=nil {return false}
    expected:=challenge
    supplied:=web_decode(c.challenge)
    return c.kind==kind && c.origin==origin && !c.crossOrigin && len(supplied)==32 &&
           crypto.compare_constant_time(expected[:],supplied)==1
}

// Decode exactly one bounded, definite-length CBOR map. Authenticator
// extensions, when present, are a separate object after the public key.
@(private)
web_cbor :: proc(data:[]u8) -> (entries:cbor.Map,used:int,ok:bool) {
    if len(data)==0 || data[0]>>5!=5 {return}
    r:bytes.Reader
    v,e:=cbor.decode_from_reader(bytes.reader_init(&r,data),{.Disallow_Streaming},context.temp_allocator)
    if e!=nil {return}
    m,valid:=v.(^cbor.Map)
    if !valid {return}
    return m^,int(r.i),true
}

@(private)
web_extensions :: proc(data:[]u8,flags:u8) -> bool {
    if flags&0x80==0 {return len(data)==0}
    _,used,ok:=web_cbor(data)
    return ok && used==len(data)
}

@(private)
web_integer :: proc(v:cbor.Value) -> int {
    #partial switch x in v {
    case u8: return int(x)
    case cbor.Negative_U8: return int(cbor.negative_to_int(x))
    case cbor.Negative_U16: return int(cbor.negative_to_int(x))
    }
    return 0
}

@(private)
web_bytes :: proc(v:cbor.Value) -> []u8 {
    if b,ok:=v.(^cbor.Bytes);ok {return b^}
    return nil
}

// COSE_Key public parameters only. Reject duplicate, private and mismatched
// labels before passing the encoded point/modulus to the crypto library.
@(private)
web_cose :: proc(raw:[]u8,msg:[]u8=nil,sig:[]u8=nil) -> bool {
    fields,used,ok:=web_cbor(raw)
    if !ok || used!=len(raw) || len(fields)>5 {return false}
    values:[7]cbor.Value
    for f in fields {
        label:=web_integer(f.key)
        if label< -3 || label>3 || label==0 || label==2 || values[label+3]!=nil {return false}
        values[label+3]=f.value
    }
    kty,alg:=web_integer(values[4]),web_integer(values[6])
    crv,x,y:=web_integer(values[2]),web_bytes(values[1]),web_bytes(values[0])
    switch alg {
    case -7:
        if kty!=2 || crv!=1 || len(x)!=32 || len(y)!=32 {return false}
        point:[65]u8
        point[0]=4
        copy(point[1:33],x)
        copy(point[33:],y)
        key:ecdsa.Public_Key
        if !ecdsa.public_key_set_bytes(&key,.SECP256R1,point[:]) {return false}
        return msg==nil || ecdsa.verify_asn1(&key,.SHA256,msg,sig)
    case -8:
        key:ed25519.Public_Key
        if len(fields)!=4 || kty!=1 || crv!=6 || len(x)!=32 || !ed25519.public_key_set_bytes(&key,x) || !key._is_valid {return false}
        return msg==nil || ed25519.verify(&key,msg,sig)
    case -257:
        n,e:=web_bytes(values[2]),x
        key:rsa.Public_Key
        if len(fields)!=4 || kty!=3 || len(n)<256 || n[0]==0 || len(n)==256 && n[0]<128 ||
           len(e)==0 || len(e)>4 || e[0]==0 || !rsa.public_key_set_bytes(&key,n,e) {return false}
        return msg==nil || rsa.verify_pkcs1(&key,.SHA256,msg,sig)
    }
    return false
}

@(private)
web_auth_data :: proc(data:[]u8,rp:string,create:bool) -> (count:u32,ok:bool) {
    if len(data)<37 {return}
    hash:=web_sha(transmute([]u8)rp)
    flags:=data[32]
    if crypto.compare_constant_time(hash[:],data[:32])!=1 || flags&5!=5 ||
       (flags&0x40!=0)!=create || flags&0x18==0x10 {return}
    if !create && !web_extensions(data[37:],flags) {return}
    return endian.unchecked_get_u32be(data[33:]),true
}

Web_Attestation :: struct {clientDataJSON,attestationObject:string}
Web_Assertion :: struct {clientDataJSON,authenticatorData,signature,userHandle:string}

@(private)
web_attest :: proc(q:^HTTP_Request,challenge:[32]u8,response:Web_Attestation) -> (p:authority.Passkey,ok:bool) {
    origin,rp:=web_rp(q)
    if !web_client(web_decode(response.clientDataJSON),origin,"webauthn.create",challenge) {return}
    raw:=web_decode(response.attestationObject)
    fields,used,valid:=web_cbor(raw)
    if !valid || used!=len(raw) {return}
    // We request no attestation trust. Only the authenticator data is used.
    data:[]u8
    for f in fields {
        name,is_text:=f.key.(^cbor.Text)
        if !is_text || name^!="authData" {continue}
        if data!=nil {return}
        data=web_bytes(f.value)
        if len(data)<55 {return}
    }
    if data==nil {return}
    p.sign_count,valid=web_auth_data(data,rp,true)
    if !valid {return}
    // 37-byte header, 16-byte AAGUID, then a big-endian credential length.
    n:=int(endian.unchecked_get_u16be(data[53:]))
    if n<1 || n>256 || len(data)<=55+n {return}
    p.id=data[55:55+n]
    tail:=data[55+n:]
    _,size,parsed:=web_cbor(tail)
    if !parsed || size>2048 || !web_extensions(tail[size:],data[32]) {return}
    p.public_key=tail[:size]
    return p,web_cose(p.public_key)
}

@(private)
web_assertion :: proc(q:^HTTP_Request,challenge:[32]u8,p:authority.Passkey,response:Web_Assertion) -> (count:u32,ok:bool) {
    origin,rp:=web_rp(q)
    client:=web_decode(response.clientDataJSON)
    if !web_client(client,origin,"webauthn.get",challenge) {return}
    data,sig:=web_decode(response.authenticatorData),web_decode(response.signature)
    valid:bool
    count,valid=web_auth_data(data,rp,false)
    if !valid || len(sig)==0 {return}
    hash:=web_sha(client)
    msg:=make([]u8,len(data)+32,context.temp_allocator)
    copy(msg,data)
    copy(msg[len(data):],hash[:])
    return count,web_cose(p.public_key,msg,sig)
}
