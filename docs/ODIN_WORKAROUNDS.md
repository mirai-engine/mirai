# Dependency workarounds and defects

Workarounds for defects in dependencies that Mirai does not control. When moving to a new version,
test each one without its workaround and remove those that are no longer needed, with their comment
and their mention in the skills. An entry without an issue is not yet reported; publishing it
requires the user's confirmation.

## Odin

Entries are for Odin `dev-2026-11`.

| Marker in code | Upstream | Remove when |
| --- | --- | --- |
| `base.file_path` (`std/base/file_path_windows.odin`): gives file APIs Win32 extended paths, since Odin omits the prefix when `LongPathsEnabled` is on even for executables without `longPathAware` | none | in `mirai test std/base file_path_windows_test.odin`, pass the original paths to the file APIs; it passes with `LongPathsEnabled` on or off |
| `fchtimes_whole_nanoseconds` (`cook/workspace/gpu.odin`): `text_write` sets the time of a file through its handle (`os.fchange_times`); on macOS and the BSDs `os.change_times` calls `utimes`, which keeps only microseconds | none | on macOS, `os.change_times(p, t, t)` with `t` of 123456789 ns past a second gives `os.stat(p).modification_time == t`; then run `mirai test cook/workspace a_holder_raises_its_charge_to_what_it_held` |
| `inner_procs_odin` (`cook/build/declare.odin`): writes the procedure types of a `foreign` block as `proc "odin"` | none | `@(default_calling_convention="odin") foreign x { f :: proc(cb:proc()) --- }` compiles with an Odin procedure passed as `cb` |
| `job_plugin_name` (`cook/build/build.odin`): names the output of a plugin library by its index, so the objects of `-use-separate-modules` stay under `MAX_PATH` on Windows | none | `odin build pkg -build-mode:dll -use-separate-modules` of a package that imports another links with an output folder of about 250 characters |
| `schema_push` (`std/serial/schema.odin`): never takes a key back out of a `map[typeid]T` | none | `delete_key` on a `map[typeid]u32` builds at `-o:speed` (a `main` that puts `typeid_of(int)` in it and takes it out) |
| `preview_shader` (`render/shader_assets.odin`): a `switch` instead of `for e in S` over a `bit_set` of an enum of more than 128 values | odin-lang/Odin#8047 | `for e in S {}` over `S :: bit_set[E; [4]u64]{.A, .B}` with `E :: enum u8 {A, B = 129}` builds and iterates both values |
| `child_environment` (`cook/build/platform.odin`): skips the empty entries of `os.environ` | odin-lang/Odin#7964 | `env -i A=1 B=2` gives `["A=1","B=2"]` on Linux, and no repeated first entry on Darwin and the BSDs |
| `// One store per value until odin-lang/Odin#7937`, `base.stable_sort_by` (sorts indices for large values) and `core.world_swap` (`core/world_data.odin`, which swaps the storages by memory): one assignment per value instead of a multiple assignment of more than 64 bytes | odin-lang/Odin#7937 | the multiple form no longer reaches LLVM as a whole-aggregate `store` or temporaries; `mirai test cook/build no_store_of_an_aggregate_of_more_than_64_bytes` (limit `IR_SPLIT_LIMIT`) lists the sites to revert, and `mirai build engine --release --force` does not get slower |
| Large constant returns are assigned to a local or named result before returning | none | `return Big{}` for a struct larger than 64 bytes emits a memory copy or zero fill at `-o:minimal -build-mode:llvm-ir` |
| `std/subprocess` on Windows (`subprocess_windows.odin`): creates the processes instead of `core:os` (no console window, handles that are not inherited, empty arguments kept, a wait that sleeps) | odin-lang/Odin#7966, #7967, #7968, #7969 | `core:os` does all of that; go back to it in `std/subprocess` and run `mirai test std/subprocess` |
| `.ptr spelled out` (`engine/render/render.odin`, `plugins/multiplayer/runtime`, `plugins/ragdoll/runtime`): the ternaries on a field of a `core.Ref` name `.ptr` | odin-lang/Odin#8093 (relative of #6548) | with `R :: struct($T:typeid) {using ptr:^T}`, `r.ptr!=nil?r.b:7` returns 7 for a nil `r.ptr` at `-o:none` |
| `swap_values` (`editor/documents.odin`): the eight swaps of `document_tab_exchange` | odin-lang/Odin#8113 (same lowering as #7937) | the Odin of Linux and macOS ships LLVM 22; go back to the multiple form and run `mirai test editor prefab_selection_and_file_overrides_share_the_undo_history --release` on Linux |
| `process_kill_pid` (`tools/mirai/session_windows.odin`): opens the process with `PROCESS_TERMINATE` | odin-lang/Odin#8092 | `os.process_kill` terminates a process from `os.process_open` (a `ping -n 30 127.0.0.1`) |
| `pipe_hup_with_in` (`std/subprocess/subprocess.odin`): on macOS, `subprocess.pipe_has_data` gives `.Broken_Pipe` for a pipe that `os.pipe_has_data` calls ready but that holds no bytes (`FIONREAD`); every pipe of the engine and its tests is polled through it | odin-lang/Odin#8466 | on macOS, `os.pipe_has_data` of the read end of a pipe whose write end is closed returns `(false, .Broken_Pipe)`; then call `os.pipe_has_data` again and run `mirai test std/subprocess` |
| `thread_name_buffer` (`rhi/thread.odin`): the threads of a device have no name; a new thread makes the buffer of its name with `make` from its context allocator, and when that allocator refuses it the copy into the empty buffer goes out of bounds before the procedure runs | odin-lang/Odin#8475 | a thread from `thread.create(p, name = "named")` with `init_context = runtime.Context{allocator = runtime.nil_allocator()}` starts, runs `p` and joins |
| `thread_join_unstarted` (`rhi/thread.odin`): `device_thread_destroy` starts a thread that never started before it destroys it; on Windows `thread.join` locks the mutex of the thread and then starts it, which locks it again | odin-lang/Odin#8430 | on Windows, `thread.destroy` of a thread from `thread.create` that was never started returns; go back to `thread.destroy` alone and run `mirai test rhi/tests` with `MIRAI_GPU_WATCHDOG_MS=1500` |
| `process_info_pid_0` (`cook/workspace/gpu.odin`): `engine_programs` skips pid 0; on Windows `os.process_info_by_pid(0, {.Executable_Path})` gives the executable of the caller (the module snapshot of pid 0 is the current process), so an editor named itself as another program | none | on Windows, `os.process_info_by_pid(0, {.Executable_Path})` returns an error or no path |
| `process_alive` (`std/subprocess/subprocess.odin`): takes a handle 0 for a process that is not there | odin-lang/Odin#8091 | `os.process_open` of the pid of an ended process returns an error |
| `base.dynamic_arena_allocator` (`std/base/alloc.odin`): every `Dynamic_Arena` of the engine uses it instead of `mem.dynamic_arena_allocator` | odin-lang/Odin#8103 | `dynamic_arena_without_memory_keeps_refusing` of `std/base` passes with `mem.dynamic_arena_allocator` |
| `base.dynamic_arena_destroy` (`std/base/alloc.odin`): an arena destroyed after the memory may have run out (the scratch of `materials_write` of the Unreal importer) uses it instead of `mem.dynamic_arena_destroy`, which first appends its blocks to `unused_blocks` and drops one when that append fails | none | `dynamic_arena_without_memory_for_its_lists_gives_its_blocks_back` of `std/base` passes with `mem.dynamic_arena_destroy` |
| `registry_scan` (`asset/registry.odin`): walks with `os.read_directory_iterator` and destroys each iterator | odin-lang/Odin#8112 | after `os.walker_walk` and `os.walker_destroy` over `W/D/maps`, `W/D` can be renamed on Windows; go back to the walker and run `mirai test editor a_folder_moves_and_copies_with_all_it_holds` |
| `files_fingerprint` (`editor/build.odin`) | [#8112][find-close] | [Check](#directory-listing) |
| `base.remove_all` (`std/base/remove_all.odin`): every folder of the engine and its tests is removed with it instead of `os.remove_all`, whose Windows version calls `SHFileOperationW`; the shell raises first-chance C++ exceptions inside it, and the vectored handler of `core:testing` stops the test for any of them ("Signal caught: Unknown"), or kills the runner when the cleanup of a stopped test runs on the main thread | none | `os.remove_all` on Windows walks the folder with `DeleteFileW` and `RemoveDirectoryW`, and `core:testing` on Windows lets an exception that a handler of the program catches go by; go back to `os.remove_all` and run the editor tests of `ai_subagents_test.odin` and `sections_test.odin` together |
| `base.make_directory_all` (`std/base/folders.odin`): takes `.Exist` for a folder that is already there as made, where a caller checks the result; the other callers accept `.Exist` with `os.is_dir` | odin-lang/Odin#8473 | on macOS and Linux, `os.make_directory_all` of a folder that is already there returns nil, as on Windows; go back to `os.make_directory_all` and run `mirai test std/base` |
| `base.copy_directory_all` (`std/base/folders.odin`): every folder the engine and its tests copy; on macOS `os.copy_directory_all` hands the folder to `copyfile` with `COPYFILE_RECURSIVE`, which copies the source itself into a destination that is already there | odin-lang/Odin#8474 | on macOS, `os.copy_directory_all(dst, src)` with `dst` already a folder leaves `src/a.txt` at `dst/a.txt`; go back to it and run `mirai test cook/author` |
| `file_share_delete` (`store/system_windows.odin`): the store opens its files with its own `CreateFileW` sharing read, write and delete, and replaces and removes them with POSIX semantics; `os.open` on Windows shares only read and write, so a file someone holds open can be neither renamed over nor removed | none (patch and repro in `bin/store/odin-share-delete.md`, not published) | `os.open` of a file on Windows passes `FILE_SHARE_DELETE`, and `os.rename` over it while another handle from `os.open` holds it succeeds; go back to `os.open` in `file_open` and run `mirai test store` on Windows |
| `fused_matrix_product` (`std/math/deterministic.odin`): what an import computes multiplies a matrix with an odd side through `mat3_mul_det` and `mat3_mul_vec_det` instead of `*`; the compiler emits `llvm.fma` for each product and sum of such a `*` on arm64 and a product and a sum on x86-64, so the same source rounds differently (`mirai test cook/import/sources the_import_program_computes_the_same_bits_on_every_target` lists the sites) | none (repro in `bin/odin-fused-matrix/`, not published) | `m*v` of a `matrix[3,3]f32` gives the same bits on arm64 and x86-64 (the repro prints 0 on both); go back to `*` and run that test |
| `constant_field_compare` (`engine/render/graphics_test.odin`): compares a field of a constant through `testing.expect_value` | [odin-lang/Odin#8321](https://github.com/odin-lang/Odin/issues/8321) | with `A :: struct {x:f32, e:E}` and `C :: A{x=1}`, `C.e == .Off` (a field the literal leaves out compared with `==`) is true; today it folds to false |

[find-close]: https://github.com/odin-lang/Odin/commit/1960f68520388ff918ba571f25b5309d2c71731a

### Directory listing

`files_fingerprint` reads metadata first because the Windows iterator closes a null handle for
regular files. With the upstream fix, verify that `os.read_all_directory_by_path` on a regular
file returns `.Invalid_Dir` without an access violation. Read metadata after a failed listing
and run `mirai test editor project_code_fingerprint_tracks_the_manifest_file --no-gpu`.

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
