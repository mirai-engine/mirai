# Automatic port opening

`transport/portmap*.odin` asks the router (PCP, then NAT-PMP) for an external address for a UDP port
the application already has open. A public local IPv4 address is `Direct`. It uses no external
service.

## API and lifecycle

`mapping_start` runs a thread with the allocator of the context, `mapping_poll` copies the status
without waiting, and `mapping_close` gives the port back. `Port_Mapping` cannot move meanwhile, and
the application keeps its socket.

**`Mapped` is a candidate, not a proof** that a guest can arrive: only the handshake confirms it.
The address can change on a renewal: `host_advertise_port` of `net`, called every frame, tells the
coordinator the new one.

## Protocols

Only answers of the gateway that match the request are accepted. The router may grant another port.
Half of the lease later it is renewed; expired, the candidate is `Unavailable`.

## Scope and limits

- Only IPv4. It does not cross a second NAT or a CGNAT without support of the router, nor touch the
  local firewall, nor authenticate anyone.
- Private, loopback, CGNAT and reserved addresses are never announced as public.
- Removing the mapping at close is not guaranteed; its lease ends it.
- The tests use a local gateway: they do not prove that a real router lets traffic in.
