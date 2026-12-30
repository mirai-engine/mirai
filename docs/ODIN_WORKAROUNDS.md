# Dependency workarounds and defects

Workarounds for defects in dependencies that Mirai does not control. When moving to a new version,
test each one without its workaround and remove those that are no longer needed, with their comment
and their mention in the skills. An entry without an issue is not yet reported; publishing it
requires the user's confirmation.

## Odin

Entries are for Odin `dev-2026-12a`.

| Marker in code | Upstream | Remove when |
| --- | --- | --- |
| `plugin_modules` (`scripts/package_build.py`): keep Odin's default module mode for plugin optimization levels. Parallel modules at speed fail on a nested comparison helper in the previews editor. | none | [Parallel module reproducer](#parallel-module-reproducer) builds without the missing procedure assertion. |
| `test_dso_tls` (`cook/build/build.odin`): project tests under AddressSanitizer default to the main thread. Each shared library has its own thread-local cleaners. An Odin worker runs only those in its executable, leaving `core:os` arenas of the libraries it called. | none | A worker in a sanitized test calls `os.is_dir(".")` in a separate Odin library built with `-Wl,-Bsymbolic` and exits without leaking. Run `mirai test demo/tools/content physics_gallery_test.odin --no-gpu -sanitize:address -define:ODIN_TEST_INLINE=false`. |
| `test_filter_leak` (`cook/build/tests.odin`): filtered AddressSanitizer runs pass names through `ODIN_TEST_NAMES`. The Odin test runner keeps the builder of its `-tests:` argument after parsing it. | none | `odin build . -build-mode:test -sanitize:address` on a package with a passing test `one`, then running the executable with `-tests:one`, exits 0 with LeakSanitizer enabled. Repeat `mirai test ui layout_text_test.odin --no-gpu -sanitize:address` with the runtime filter. |
| `base.file_path` (`std/base/file_path_windows.odin`): gives file APIs Win32 extended paths; with `LongPathsEnabled` on, Odin takes an absolute path past `MAX_PATH` as it is, but not one with a `..` in it, a relative one or a UNC one (`.Not_Exist`) | none | in `mirai test std/base file_path_windows_test.odin`, pass the original paths to the file APIs, and a relative and a UNC one beside them; it passes with `LongPathsEnabled` on or off |
| `fchtimes_whole_nanoseconds` (`cook/workspace/gpu.odin`): `text_write` sets the time of a file through its handle (`os.fchange_times`); on macOS and the BSDs `os.change_times` calls `utimes`, which keeps only microseconds | none | on macOS, `os.change_times(p, t, t)` with `t` of 123456789 ns past a second gives `os.stat(p).modification_time == t`; then run `mirai test cook/workspace a_holder_raises_its_charge_to_what_it_held` |
| `inner_procs_odin` (`cook/build/declare.odin`): writes the procedure types of a `foreign` block as `proc "odin"` | none | `@(default_calling_convention="odin") foreign x { f :: proc(cb:proc()) --- }` compiles with an Odin procedure passed as `cb` |
| `or_chain_phi` (`editor/names.odin`, `plugins/animation/editor/names.odin`): tests a set (`e in bit_set[E]{.A,.B,.C}`), not three or more `==` on one value joined by `\|\|`; at `-o:minimal`, when that chain chooses or returns a string or a slice a procedure gave, the build ends with `PHI node has multiple entries for the same basic block` | none (new in `dev-2026-12a`; the other optimizations build it) | with `to,name:=get(n),get(n+1)` strings, `if e:=f(n);e!=.Ok {g(e,e==.A \|\| e==.B \|\| e==.C?to:name)}` builds at `-o:minimal` |
| `inherited_environment` (`std/subprocess/subprocess.odin`): skips the empty entries of `os.environ` | odin-lang/Odin#7964 | `env -i A=1 B=2` gives `["A=1","B=2"]` on Linux, and no repeated first entry on Darwin and the BSDs |
| `variadic_named_any` (`cook/build/shaders_test.odin`): a named argument after variadic ones is made before the call when it is the result of a procedure with `..any` arguments (such as `fmt.tprintf`); its call overwrites the variadic arguments of the outer call | odin-lang/Odin#8912 | with `show :: proc(parts:..string,text:="") -> int {return len(parts[0])}` and `inner :: proc(f:string,v:..any) -> string {return f}`, `show("/root",text=inner("t","x"))` returns 5 |
| `std/subprocess` on Windows (`subprocess_windows.odin`): creates the processes instead of `core:os` (no console window, handles that are not inherited, empty arguments kept, a wait that sleeps) | odin-lang/Odin#7966, #7967, #7968, #7969 | `core:os` does all of that; go back to it in `std/subprocess` and run `mirai test std/subprocess` |
| `.ptr spelled out` (`engine/render/render.odin`, `plugins/multiplayer/runtime`, `plugins/ragdoll/runtime`): the ternaries on a field of a `core.Ref` name `.ptr` | odin-lang/Odin#8093 (relative of #6548) | with `R :: struct($T:typeid) {using ptr:^T}`, `r.ptr!=nil?r.b:7` returns 7 for a nil `r.ptr` at `-o:none` |
| `swap_values` (`editor/documents.odin`): the eight swaps of `document_tab_exchange` go through memory; at `-o:speed` with LLVM 20 `a^,b^=b^,a^` of a value with an array of more than 1024 elements after a field writes the second copy from memory the first overwrote | odin-lang/Odin#8113 | the Odin of Linux and macOS ships LLVM 22 (`odin report`; `dev-2026-12a` ships 20.1.8 there and 22.1.8 on Windows); go back to the multiple form and run `mirai test editor prefab_selection_and_file_overrides_share_the_undo_history --release` on Linux and macOS |
| `darwin_cpu_ticks` (`std/subprocess/subprocess_darwin.odin`): `subprocess.wait` reads the processor time of a child from `proc_pid_rusage` with `mach_timebase_info`; on macOS `os.process_wait` divides the `mach_absolute_time` ticks of `ri_user_time` and `ri_system_time` by 20 MHz into seconds and adds the remainder as nanoseconds, so on Apple silicon (24 MHz) a child that spun 400 ms reports about 10 ms and one of 10 s about 12 s | none | on macOS, `os.process_wait` of a child that spun 400 ms gives `user_time+system_time` within 10% of 400 ms; then take `state.user_time+state.system_time` in `subprocess.wait` and run `mirai test std/subprocess the_processor_time_of_a_child_stays_once_it_exits` |
| `pipe_hup_with_in` (`std/subprocess/subprocess.odin`): on macOS, `subprocess.pipe_has_data` gives `.Broken_Pipe` for a pipe that `os.pipe_has_data` calls ready but that holds no bytes (`FIONREAD`); every pipe of the engine and its tests is polled through it | odin-lang/Odin#8466 | on macOS, `os.pipe_has_data` of the read end of a pipe whose write end is closed returns `(false, .Broken_Pipe)`; then call `os.pipe_has_data` again and run `mirai test std/subprocess` |
| `process_info_pid_0` (`cook/workspace/gpu.odin`): `engine_programs` skips pid 0; on Windows `os.process_info_by_pid(0, {.Executable_Path})` gives the executable of the caller (the module snapshot of pid 0 is the current process), so an editor named itself as another program | none | on Windows, `os.process_info_by_pid(0, {.Executable_Path})` returns an error or no path |
| `base.folder_link` (`std/base/folder_link_windows.odin`): links a folder with a junction it writes itself, since `os.symlink` is `.Unsupported` on Windows | none | on Windows, `os.symlink(target, link)` of a folder returns nil and `os.lstat(link)` gives `.Symlink`; go back to `os.symlink` and run `mirai test std/base remove_all_test.odin` and `mirai test tools/mirai session_test.odin` |
| `base.socket_option` (`std/base/socket_option_windows.odin`, `std/base/socket_option_posix.odin`): sets the options of a socket that take a number or a boolean (buffer sizes, `TCP_Nodelay`, `Keep_Alive`, `Reuse_Address`, `Broadcast`) with the system's `setsockopt`; on every system `net.set_option` reads them from the first bytes of its `any` (the data pointer) in the cases that name two types, so a buffer of 4 MiB was set to an address's low bits (negative, or about a gigabyte) and a boolean to that pointer's low byte | [odin-lang/Odin#7794](https://github.com/odin-lang/Odin/issues/7794), fixed by [#8167](https://github.com/odin-lang/Odin/pull/8167) once merged | `net.set_option(s,.Receive_Buffer_Size,4<<20)` followed by `getsockopt` gives 4194304 (8388608 on Linux), and `net.set_option(s,.TCP_Nodelay,false)` gives 0 |
| `base.folder_list` (`std/base/folder_list_windows.odin`): lists a folder with `FindFirstFileW`; on Windows `os.read_all_directory_by_path` opens every entry for reading to state it, about 2 ms a file once the files are new to the system (a working copy of 17,000 files listed in 35 s, against 0.3 s) | none | on Windows, `os.read_all_directory_by_path` of a folder of files written a moment ago opens none of them (Process Monitor shows no `CreateFile` per entry); go back to it and run `mirai test std/base folders_test.odin` and `mirai test kai` |
| `base.file_state` (`std/base/file_state_posix.odin`, with `base.is_file`, `base.is_folder` and `base.file_modified`): states a path with `stat` for the build, the tool refresh, the shader and cook currency checks, the generator and the asset registry; on macOS and the BSDs `os.stat` (and so `os.is_file`, `os.is_dir` and `os.modification_time_by_path`) opens the path to read its absolute name back, 28-110 µs a call against 1-3 µs for `stat` on a Mac with endpoint security software, fails with `.Permission_Denied` on a file that cannot be read, and wakes a writer blocked opening a FIFO; on Linux it opens with `O_PATH` and reads `/proc/self/fd` (2 µs against 0.7 µs) | https://github.com/odin-lang/Odin/issues/8907 | on macOS, `os.stat` of a path opens nothing (the repro of the issue gives `os.stat` within 2x of `posix.stat` and succeeds on a file without read permission); go back to `os.stat`, `os.is_file`, `os.is_dir` and `os.modification_time_by_path` and run `mirai test std/base file_state_test.odin` |
| `base.copy_directory_all` (`std/base/folders.odin`): every folder the engine and its tests copy; on macOS `os.copy_directory_all` hands the folder to `copyfile` with `COPYFILE_RECURSIVE`, which copies the source itself into a destination that is already there | odin-lang/Odin#8474 | on macOS, `os.copy_directory_all(dst, src)` with `dst` already a folder leaves `src/a.txt` at `dst/a.txt`; go back to it and run `mirai test cook/author` |
| `posix_replace` (`store/system_windows.odin`): the store replaces and removes its files with POSIX semantics; on Windows `os.rename` cannot replace a file someone holds open, and a file `os.remove` takes out keeps its name until its last handle closes | none | on Windows, `os.rename` over a file that another handle from `os.open` holds succeeds, and `os.remove` of one frees its name at once; go back to both in `rename_replace` and `file_remove` and run `mirai test store` |
| `fused_matrix_product` (`std/math/deterministic.odin`): what an import computes multiplies a matrix with an odd side through `mat3_mul_det` and `mat3_mul_vec_det` instead of `*`; the compiler emits `llvm.fma` for each product and sum of such a `*` on arm64 and a product and a sum on x86-64, so the same source rounds differently (`mirai test cook/import/sources the_import_program_computes_the_same_bits_on_every_target` lists the sites) | none (repro in `bin/odin-fused-matrix/`, not published) | `m*v` of a `matrix[3,3]f32` gives the same bits on arm64 and x86-64 (the repro prints 0 on both); go back to `*` and run that test |
| `padded_undefined` (`plugins/physics/runtime/sim`, `std/spatial`): the scratch structs on the hot paths have their padding spelled as `_` fields and a `#assert` of their size; the compiler clears the whole of a variable declared `---` when its struct has padding, 7 KB twice for each contact of two hulls | none | with `Padded :: struct {a:[255]f32,p:rawptr}`, a procedure that declares `q:Padded=---` and fills part of `q.a` has no call to `memset` at `-o:speed`, as with `a:[256]f32` |
| `code_step` (`platform/unwind_windows.odin`, with `std/x86/unwind.odin` and `crash_vectored` of `platform/crash_windows.odin`): finds the caller of a procedure without unwind data from its code, and reports a crash before Windows walks the stack; on Windows Odin asks LLVM for no `uwtable`, so with `-o:speed` a procedure that LLVM finds `nounwind` has no `.pdata` though it moves the stack, which the Win64 ABI asks for | none | a DLL built with `-o:speed` has a `.pdata` entry for every procedure with a `sub rsp`; then `stack_step` needs only the unwind data, and the unhandled exception filter gets every fault |

### Parallel module reproducer

With Odin `dev-2026-12a`, run
`odin build . -build-mode:dll -o:speed -use-separate-modules -thread-count:3` on this package.
The compiler asserts in `llvm_backend_general.cpp` at line 4577 with missing procedure `order`.
Leaving out `-use-separate-modules` builds the library.

```odin
package repro
import "core:slice"
@(export) sort :: proc(fields:[]string) {
    slice.sort_by(fields,proc(a,b:string)->bool {
        order :: proc(name:string)->int {
            for key,i in ([]string{"target","clip","space"}) {if name==key {return i}}
            return 100
        }
        return order(a)<order(b)
    })
}
```

## Slang and SPIRV

Defects of the tools that translate the shaders (`cook/shaders`).

| Marker in code | Upstream | Remove when |
| --- | --- | --- |
| `metal_table_buffer` (`cook/shaders/shaders.odin`): moves the argument buffer of the texture table to `TEXTURE_TABLE_METAL_BUFFER` (`rhi/rhi.odin`) | none | the SPIRV-Cross of `.deps` and of the SDK has `--msl-resource-binding`; use it to place the table |

## Drivers

Defects of GPU drivers that the GPU tests reach.

| Marker in code | Upstream | Remove when |
| --- | --- | --- |
| `keep_one` (`rhi/shared_device/shared_device.odin`): the GPU tests of a process keep one device alive from the first `hold` to the end; the NVIDIA Windows driver 616.92 (`nvoglv64.dll`) frees the context of the worker threads of the last device of a process while they still run, and one of them then calls through freed memory (0xC0000005) | none | without `keep_one`, `mirai test rhi/tests rhi_devices_are_created_and_destroyed_in_turn_and_on_several_threads` passes 20 runs in a row under `MIRAI_VALIDATION=1` on that driver's successor |
| `fault_query_unqueued` (`rhi/vulkan_device.odin`): with the validation layer on, `vk_lost` asks no fault description of a loss that pipeline creation reported; the layer counts a device as lost only once a submission or a wait reported it, and flags `vkGetDeviceFaultInfoEXT` after any other `VK_ERROR_DEVICE_LOST` (VUID-vkGetDeviceFaultInfoEXT-device-07336) | none | the layer takes a loss from any call: `vk_lost` asks on every loss, and a run under validation that loses the device in `vkCreateComputePipelines` has no validation message |
