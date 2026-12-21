---
name: mirai-platform
description: Mirai operating system layer (the `platform` package, over SDL3) and its audio library
  (the `audio` package). Use when working on window and custom chrome, per-frame and per-tick input,
  clock and frame pacing, crash reports, stack sampling for the profiler (its ELF, DWARF line and
  CFI readers), file watching, paths, mixer, voices, buses, positional audio and WAV/OGG decoding.
---

# Mirai platform and audio

`platform` (layer 4) knows neither the editor, the renderer nor the data world: it delivers flat
data and handles, and receives rectangles and descs. `audio` (layer 3) is a pure library without
SDL; `platform/audio_device.odin` is the only thing that joins the two.

## Map

- Context, frame and pacing, input and injection, window, display scale, custom chrome, dialogs,
  crashes, stack sampling, file watching, paths, trash, audio device:
  [context](references/platform.md#context), [frame](references/platform.md#frame),
  [input](references/platform.md#input), [window](references/platform.md#window),
  [cursor and its images](references/platform.md#cursor),
  [crashes](references/platform.md#crashes), [stack sampling](references/platform.md#sampling),
  [file watching](references/platform.md#file-watching), [paths](references/platform.md#paths) and
  [audio device](references/platform.md#audio-device).
- Mixer, threads, sounds, decoders, Vorbis setups, feeds, voices, batches, buses, sends, filters,
  bus effects, solo, meters, the master limiter, reverb, positional audio:
  [mixer](references/audio.md#mixer),
  [sounds](references/audio.md#sounds), [voices](references/audio.md#voices),
  [buses, sends and limiter](references/audio.md#buses),
  [reverb](references/audio.md#reverb) and [positional audio](references/audio.md#positional-audio).
- Code: one file per topic in `platform/` and `audio/`. What depends on the system goes in
  variants with build tags and the same signatures (`*_windows`, `*_posix`, `*_darwin`,
  `*_linux`, `*_other`). `events.odin` translates SDL; `mix.odin` is the voice on the audio
  thread.

## Workflow

1. Every event, from SDL or injected, goes through `input_apply`. A new input source is translated
   into an `Input_Event` and applied there; input state is not written anywhere else.
2. What the game thread asks of the mixer travels as a `Command` through the queue; what the audio
   thread reports comes back through atomics that `mixer_update` reads. A new voice or bus
   parameter follows that path and is ramped within the chunk.

## Invariants

- SDL state belongs to the process: a process has at most one `Platform` with a window, created on
  the main thread.
- A headless `Platform` starts no SDL subsystem; it only uses its clock and its waits. It accepts
  the same API as one with a window.
- These do not allocate: `frame_begin`, `frame_end`, `input_tick_take`, `input_inject*`,
  `window_set_regions`, `window_hit_at` and `watch_poll`. These are transactions: `create`,
  `watch_create`, `window_cursor_image_set`,
  `audio_device_open`, `audio_device_switch`, the lists of displays and audio outputs, the
  clipboard and the title with a window.
- `pressed` and `released` of `Input_Tick` hold for a single tick: `input_tick_take` delivers and
  clears them.
- The mixer is used by two threads at most: `mixer_render` on one and everything else on another;
  its own decoder thread, when it has one, only fills feeds. `mixer_render` is `"contextless"`: it
  can neither allocate nor take locks, and it never decodes: it reads what a decoder left.
- A sound loaded into the mixer stays as its file (of a WAV, its samples), whatever its form or
  length; each voice decodes it from a feed. Loading never decodes; a Vorbis setup is kept once
  for every sound that has the same headers.
- An exhausted capacity returns an error or handle 0 and adds to the statistics
  (`platform.stats`, `watch_stats`, `audio.mixer_stats`); nothing grows.
- Handles (`Watch`, `audio.Sound`, `audio.Voice`) are generational `base.Handle`s: a
  freed one does not affect whoever reuses its place.
- Tests send no synthetic input to the desktop nor open visible windows: SDL's `dummy` driver or a
  `hidden` window.

## Verification

- `mirai test platform --no-gpu` and `mirai test audio --no-gpu`; check macOS sources with
  `mirai check platform -vet -target:darwin_arm64` (`window_darwin.odin` runtime needs a Mac).
  Windows needs `SDL3.dll` from Odin `vendor/sdl3` in `bin/tests/` or `PATH`; Linux uses
  `scripts/setup_linux_deps.py` into `.deps/linux-amd64`.
- SDL video, events, gamepads and audio are process-global while tests run concurrently, so all SDL
  checks live as private procs inside `windowed_platform_works_through_sdl` (`platform`).
- On macOS, `mirai test platform window_sdl_test.odin -define:ODIN_TEST_INLINE=true` also opens
  a hidden Cocoa window on the main thread to test text services and the press-and-hold hint.
  Switching foreground applications and holding a physical key require a visible game.
- Platform extras: `platform/dpi_test.odin` (scale/coordinates), Windows-only
  `platform/window_native_test.odin` (hidden window, `WM_NCHITTEST`, veiling), and
  `-define:PLATFORM_TEST_VULKAN=true` with `VK_DRIVER_FILES` (lavapipe avoids GPU) for Vulkan
  surfaces. Native dialogs, drag/resize, maximize and fullscreen require manual testing.
- Audio tests render to memory deterministically without a decoder thread (call `mixer_decode`
  before each render); `audio/testdata/*.ogg` are fixed fixtures.
- Benchmarks (on request): `mirai test audio --release -define:AUDIO_BENCHMARK=true`,
  `mirai test platform --release -define:PLATFORM_BENCHMARK=true`, and
  `mirai test cook/import -define:COOK_BENCH=true`.
