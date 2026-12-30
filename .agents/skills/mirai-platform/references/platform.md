# Package `platform`

Operating system layer over SDL3 (`vendor:sdl3`) and `core:os`. It imports `mirai:std/base` and
`mirai:audio` (only for the audio device).

## Context

`create(Platform_Desc)` sets capacities and allocator. With a window it starts SDL video. Headless
does not start SDL: size and density come from the desc, input is what is injected, and title,
cursor, maximized state and clipboard are kept and read with the same API.

## Frame

```odin
for running {
    platform.frame_begin(p)   // SDL events, injected events, dt, dialog response
    frame:=platform.input_frame(p)
    // ... fixed ticks with platform.input_tick_take(p), drawing ...
    platform.frame_end(p,presented)
}
```

`dt` is the real time since the previous frame, capped at `FRAME_DT_MAX`. With `vsync`, a presented
frame and a known refresh rate it is a whole number of refresh periods, because the clock only says
when the swapchain released the loop and that jitter would make movement uneven. The difference is
carried over: the sum never strays more than one period from real time.

### Pacing

`Frame_Pacing{limit,vsync}`: `vsync` is data that the graphics backend applies. One or the other
paces: `create` and `set_pacing` drop the `limit` given with `vsync`. `frame_end` waits what is left
of `1/limit`, and also:

- without a presented image, or minimized or hidden, an idle budget, so the loop does not spin;
- with `on_demand` in a focused window and no presentation, until that budget or an SDL event.
  `window.exposed` asks for a new presentation. Headless on-demand frames use normal pacing;
- without focus and with `set_background`, `1/limit`: for whoever does not need to run behind other
  windows (the editor outside Play), not a game. Work the screen does not show runs on its own
  threads, never at the loop's pace;
- with `vsync`, one refresh period: the swapchain releases the loop unevenly
  (the Windows compositor, in pairs) and input and movement would follow it.

Each end is spaced from the one the previous frame aimed at, so errors do not accumulate, and a
frame that overran leaves no debt. On Windows the refresh rate comes from the system, not SDL, which
can report a mode the display does not use when the GPU scales the desktop.

## Input

Every event goes through `input_apply`, which maintains two views:

- **`Input_Frame`** (`input_frame(p)`, stable pointer): state and edges of the frame, and the last
  used device. `input_events` gives the ordered events, valid until the next frame.
- **`Input_Tick`** (`input_tick_take(p)`): current state plus the edges and deltas accumulated since
  the previous tick. Delivering clears them: a press holds in a single tick however many frames are
  drawn in between. A key pressed and released between two ticks arrives as `pressed` and `released`
  without `down`. A paused simulation takes them and discards them.

Rules:

- `Key` is the US keyboard; its values are bit indices of `Keys` and are only added at the end.
- Releasing what was not pressed is not a `released`. The first event that brings the pointer inside
  adds no delta. Outside the window and without buttons, the position is `MOUSE_OUTSIDE`; a drag
  keeps its place.
- Losing focus releases held keys and mouse buttons, and an unfocused window ignores key presses and
  text; controllers keep their state. `input_tick_discard_keyboard_mouse` and
  `input_tick_discard_mouse` drop only those pending edges.
- Relative capture needs keyboard and mouse focus and a visible window. Losing any of them, or
  pressing Super (Command), releases it: macOS keeps the game active under the Cmd+Tab switcher and
  the screenshot crosshair, and the cursor would stay pinned.
  `Window_Frame.mouse_interrupted` records that even if focus returns in the same frame. Capture
  suspends text input. On macOS a game disables press-and-hold accents for its own process.
- Gamepad axes have no dead zone and Y points down. Disconnecting releases the buttons. The family
  comes from the SDL type (unknown is `Xbox`) and decides how prompts are drawn.
- `device` changes with a key, a button, the wheel or a motion past a threshold, so the jitter of a
  stick or mouse does not change it. It reaches the tick and `core.Input.device`.
- The tablet pen gives `pressure` and `eraser` while the tip touches; without a pen `pressure` is 1.
  Its position and clicks are the mouse events SDL synthesizes.
- `QUIT` and the window close request arrive as `close_requested`: the application decides.
- Events beyond `event_capacity` change the state but do not enter the list; the host reports the
  loss as the [problem](../../mirai-core/references/core.md#problems) `input.events`.
- `input_inject*` queue events that the next `frame_begin` applies after SDL's through the same
  path; with the queue full they return false. In headless, `window_set_size` injects a `Resized`.

## Window

Without `Window_Desc.rect` the window is centered; `no_surface` creates it without Vulkan or Metal,
as the `dummy` driver requires. Read its state from the frame, which reflects what the system did.

**It appears with its first image.** A window without `hidden` is created with its final state, so
the surface is born with its size, but it stays veiled until the first
`frame_end(p,presented=true)`. If nothing is presented within `WINDOW_VEIL_FRAMES` it is shown
anyway. Since the system may not know the frame when creating it, placement is repeated until it is.

**Displays** are named by their index in the system's order (`display_names`). Moving keeps the
maximized or full screen state. Headless there are none, and moving fails.

### Display scale

- `Window_Frame.size` and the absolute pointer are in UI points; `pixel_size` is the drawable.
  `density` is pixels per UI point; `pixel_density` is pixels per SDL coordinate. They differ
  outside Retina: Windows at 200 % usually gives 2 and 1, Retina 2 and 2.
- When the scale changes, absolute positions are re-based and the deltas of a captured mouse stay in
  device units, to preserve sensitivity.

### Custom chrome

With `chrome=.Custom` the application draws its bar. On Windows and Linux the window has no borders;
on macOS it is an AppKit window with a transparent bar and the native buttons.

Each frame gives `window_set_regions(p,regions,resizable)` rectangles in points: `Client` (common
input, even at the edge), `Control` (a bar button; its outer strip still resizes) and `Drag` (moves
the window; double click maximizes). Precedence: `Client` and `Control`, then borders and corners,
then `Drag`; the rest is `Client`. Maximized, full screen, fixed size or `resizable=false` (while
the application drags something of its own) has no borders.

### Cursor

`window_set_cursor` shows a shape, its image when `custom` and it has one.
`window_cursor_image_set` gives a shape RGBA8 levels, the first at 1x and the larger ones for dense
displays. `host` is the only caller ([gui](../../mirai-gameplay/references/libraries.md#gui)).

### Live frame

While a border or the bar is dragged the system can hold the loop: `frame_begin` does not return
until the button is released. `set_live_frame(p,proc,user)` registers a procedure that draws
meanwhile. In it `input_frame` shows the held state without edges or events, with the current size
and its own `dt`. It calls neither `frame_begin` nor `frame_end`.

### Surface for the graphics backend

`surface_source(p)` gives the native window, the Vulkan needs or the Metal layer, without importing
`rhi`.

### Dialogs

`dialog_show` opens one native dialog at a time; the response arrives in a later frame through
`dialog_result`, only in that frame. SDL can answer from another thread and after the `Platform` is
destroyed, so the response goes through a mailbox in the process heap that the last user frees.
Headless it stays open until `dialog_answer`.

## Crashes

`crash_handler_install()` is called by the launchers (`editor.launch`, `host.player_run`), never by
a library. When a failure ends the process it writes the cause and each stack frame as module and
offset to stderr, and to the file `MIRAI_CRASH_REPORT` names.

- Windows adds procedure, file and line for modules with a PDB. Without one it names nothing:
  `dbghelp` would give the nearest export, which is another procedure.
- The text is built on the stack, without heap. For a stack overflow, the handler has an alternate
  stack on Linux and macOS, and on Windows a thread of its own writes the report.
- **Two handlers on Windows.** Windows calls the unhandled exception filter only after walking the
  stack by its unwind data, and it ends the process with no report when it gets lost on the way
  ([procedures without unwind data](#sampling)). A vectored exception handler runs before that
  walk: it walks the stack itself and reports only a fault that Windows would lose before reaching
  anything that may handle it. Any other fault goes on to its handler, or to the filter.
- The release engine binaries are always compiled with debug information, the dev ones are not; a
  project's libraries, with `build.debug`.
- **Events before the failure.** `crash_events_open(path)` memory-maps a ring of lines and
  `crash_event` adds one without allocating. The system keeps the file when the process ends, and if
  `MIRAI_CRASH_EVENTS` names it the report copies its lines after the stack, the oldest first.

## Sampling

`platform/sampler*.odin` samples the stacks of threads of this process for the profiler
(`profile.capture samples:true`). It records addresses into a buffer the caller owns (what does not
fit counts in `lost`); naming them is the reader's job.

- **Windows x64** suspends each thread every 1 ms, copies its registers and used stack, resumes it
  and unwinds the copy. Nothing that can take a lock the stopped thread holds may run while it is
  stopped: no allocation, unwinder or DbgHelp.
- **Linux x86-64** uses `perf_event_open`: the kernel copies registers and the top 32 KiB of the
  stack, so no thread stops. Unwinding and names come from the ELF, CFI and DWARF 2 to 5 readers of
  the package, whose input is hostile; compressed sections are not read.
- Elsewhere (`SAMPLER_SUPPORTED` false: macOS, ARM64) `sampler_start` returns false.
- **What a sample means.** Windows samples each thread every period, so a waiting thread has
  samples; Linux samples the time a thread runs. On Windows a stop costs 10-30 us, more with more
  busy threads than cores (`stopped_ns`).
- **Which threads.** `host/profile.odin` samples the threads with rings: the main thread and the
  workers of the job system. A thread of its own, as the audio device's, has no samples, and a job
  it hands to a worker shows from `jobs.worker_main` up.
- **Names.** As in a crash report, a procedure and its line need debug information. The release
  engine binaries have it and the dev ones do not; a project's plugins and game, only with
  `build.debug`. Without it `profile.samples` names a frame by module and the start of its procedure
  (`plugin-physics-runtime-speed-….dll+0xea410`): the stack goes on above them.
- **Procedures without unwind data.** With `-o:speed` Odin (dev-2026-12a) gives no `uwtable` to what
  LLVM finds `nounwind`, so on Windows many procedures that use the stack have no `.pdata` (700 of
  2185 in the release physics plugin, `gjk_run` among them). `stack_step` (`unwind_windows.odin`)
  finds their caller from their code (`std/x86/unwind.odin`), for samples and crash reports. It
  gives only a return address that follows a call, and ends the stack where the code does not say:
  about 2 of 100 points of the release libraries. Debuggers outside Mirai lose the stack there.

## File watching

`watch_poll(p,w,budget,events)` walks the folder and writes `Created`, `Changed` (size or date) and
`Removed` with relative paths and `/` slashes, valid until the next call. If `events` fills up the
next call continues; nothing is lost. The budget is counted in listed files.

- Where the system notifies (Windows by subtree, macOS with `kqueue`) a quiet pass lists nothing.
  macOS falls back to ordinary walks for a watch with links, unsupported entries or too many
  descriptors. Linux always walks.
- The first pass reports nothing unless `report_existing`. The room for files grows as they appear,
  up to `file_capacity` (`WATCH_FILES`) and `path_bytes`. What does not fit is not watched and is
  counted in every pass that walks (`untracked`), and the host scans the whole registry for it.
  Links to folders are not walked, nor more than `WATCH_DEPTH` levels.
- If the watched folder disappears its files come out as `Removed`, and as `Created` if it returns.

## Paths

`path_*` give the folders of the executable, of the user's data (created if missing) and temporary.
`trash(absolute path)` sends to the system trash. On Linux an item on a different device from
the home trash needs a writable trash on its own mount. Failure leaves the item in place.

## Audio device

`audio_device_open` opens the output that `desc.device` names, or the default if the system does not
list it, at the mixer's rate and channels. `audio_device_switch` moves the same mixer to another
output without touching its state. Closing or switching guarantees that the audio thread no longer
touches the mixer. It works with a headless `Platform`. Destroy the mixer after closing the device.

SDL moves a stream opened as the default to the next default, but one opened by name stays on its
output when it leaves, playing to nowhere. `audio_device_changes` gives `Lost` and `Added`, each
taken once; `engine/audio` plays the default while the chosen output is away and returns to it.

## What it does not do

Sockets (`net` uses `core:net`), several windows, IME, text composition, touch, native notifications
of file changes on Linux and child processes
([std/subprocess](../../mirai-std/references/subprocess.md)).
