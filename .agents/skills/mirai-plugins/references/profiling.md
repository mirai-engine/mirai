# Tracy

The development plugin reads the CPU zones and GPU passes of the
[host](../../mirai-core/references/host.md#the-frame). The built-in
[Profiler](../../mirai-editor/references/panels.md#layout) uses the same source.

## `tracy` (`Runtime`)

Client of the [Tracy](https://github.com/wolfpld/tracy) protocol written in Odin: the program
listens and the Tracy GUI (`tracy-profiler`) or `tracy-capture` connect.

- Off except with `MIRAI_TRACY=1`; `MIRAI_TRACY_PORT`, `MIRAI_TRACY_ANY` (all interfaces instead
  of loopback) and `MIRAI_TRACY_NAME` configure it. It announces the port by UDP broadcast while
  it waits.
- On-demand sessions: a GUI that connects late receives the frames counted before, and what
  precedes the session is not recorded. While there is a session, `tracy_frame` (once per
  application frame) requests profiling with `host.profile_request` and sends the frame mark, the
  GPU intervals and the zone trees of each ring whose outer zone finished.
- The zones of a tree come out in stack order, the outer one first; a tree that does not fit in the
  queue is discarded whole.
- Nothing waits on the network: a frame that the socket does not take is completed at the next
  poll, what does not fit in the queue is discarded and counted, and a server that does not
  identify itself in time is cut.
- GPU times arrive in the CPU clock (`rhi.Gpu_Timing`), so the GPU context is born with the two
  clocks equal: Metal calibrated, Vulkan approximate
  ([statistics](../../mirai-rendering/references/frame-graph.md#statistics)).
- `tracy_protocol.odin` mirrors the subset of `TracyProtocol.hpp` and `TracyQueue.hpp` of the
  version that `PROTOCOL_VERSION` names: `Queue_Type` uses their exact positions, zone names are
  copied deduplicated into a fixed pool and each queue frame travels compressed with the LZ4 block
  of `lz4.odin`, the format the Tracy server reads.

The GUI is the official Tracy one, of the protocol's version (`brew install tracy` on macOS; on
Windows x64, the binaries of [5hif7y/tracy](https://github.com/5hif7y/tracy/releases)). It does
not ship with the engine.

## Verification

- `mirai test plugins/tracy/runtime`: LZ4 against a decoder that demands the block-end rules, the
  welcome and the records as server bytes, a fake server over loopback (on-demand session, a
  server that stops reading does not hold back the frames, a mute connection is cut) and the order
  of the zone trees.
- `mirai test host a_request_reserves_the_rings_and_lasts_a_frame`.
- A session with the real Tracy GUI is tested on a machine with the GUI installed.
