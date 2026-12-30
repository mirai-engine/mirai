# Network Play scenarios

With the multiplayer plugin, replace `start` with `network`. The editor runs the server and
each client in a separate world. Each `play.step` advances all peers together. `params.player`
selects the peer that receives input, drives, evaluates `until`, checks state or captures an image.
Player 0 is the server and the default target. Clients are numbered 1 through `clients` (1 to 3).
The server has one local seat unless `dedicated` is true, when it has none.

Each client link can delay packets (`latency_ms`, 0 to 500 each way), vary the delay
(`jitter_ms`, 0 to 10000) and drop packets (`loss_percent`, 0 to 100). All default to zero.
Delays count in the time of the ticks, however fast they run: 50 ms last 3 ticks at 60 Hz.
A client has its role before it has joined. Wait for a replicated local seat on each client
before sending input. If the game spawns bodies later, also wait for the body you want to drive.

```json
{"network": {"clients": 2, "dedicated": true, "latency_ms": 35,
             "jitter_ms": 8, "loss_percent": 1.5}, "steps": [
  {"method": "play.step", "params": {"player": 1, "for": 3600, "until": [
    {"component": "Seat", "count": true, "compare": "At_Least", "value": 2},
    {"component": "Net_Link", "match": "Any", "field": "Seat.remote",
     "compare": "Equal", "value": false}]}},
  {"method": "play.step", "params": {"player": 2, "for": 3600, "until": [
    {"component": "Seat", "count": true, "compare": "At_Least", "value": 2},
    {"component": "Net_Link", "match": "Any", "field": "Seat.remote",
     "compare": "Equal", "value": false}]}},
  {"method": "play.step", "params": {"player": 1, "for": 30, "keys": ["W"]}},
  {"method": "play.check", "params": {"player": 2, "conditions": [
    {"component": "Seat", "count": true, "compare": "At_Least", "value": 2}]}}
]}
```

Run the file with `mirai play test` like a solo scenario. Network scenarios cannot use
`--rollback`. Failed steps report the peer and tick. Inspect `evidence.recent_events` and
`evidence.peer` (the selected run from `play.network.status`) for connection and rollback details.

## Test packaged multiplayer

```bash
mirai play test . --packaged --clients 2 --ticks 120 --latency 35 --jitter 8 --loss 1.5
```

This builds the dedicated server and game, then launches the packaged programs without a GPU.
Clients use separate player identities and connect to the server over loopback UDP. The server
uses its normal network bind on a temporary port. The default is one client and 60 ticks.
Use 1 to 8 clients, 1 to 100000 ticks, 0 to 10000 ms for latency and jitter, and 0 to 100 percent
loss. Impairment defaults to zero. `--timeout` limits the run in seconds (default 180).

Each peer must advance at least the requested ticks after all have joined. The runner checks
status every ten ticks and fails on a refused handshake, disconnect, reported problem, early
exit or timeout. It closes the programs and checks their exits. This mode runs independently of
scenario files and the editor.
