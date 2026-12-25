# Tasks (`std/jobs`)

Scheduler with work stealing and an explicit context.

## Workers

- Whoever calls `system_init` is worker 0 (`OWNER`). Each call passes the index of the worker that
  makes it, and a task the one it received. No other thread can call the system.
- Two threads never run at once with the same index, so it serves to index buffers. A task that
  waits can run another nested with its same index.
- The allocator given must allow calls from several threads: not the temporary one of a test. The
  system does not move once made.
- `Worker_Ref` is how code that may or may not have a system receives it.

## Tasks and counters

`run` queues a task and `wait` runs others until its counter reaches zero. The counter lives until
then. With the queue full the task runs in the call.

## Classes

What a frame waits for and what outlives it never share a waiter:

- **`.Frame`**: loop functions, `parallel_for`, drawing. **`.Background`**: loads, bakes, writes to
  disk. If you do not wait for it in the same frame, it is `.Background`.
- **A wait runs** frame tasks and the background ones of its own counter. So a long task never
  enters a frame that does not wait for it. It never runs an unrelated one: a lock held across the
  wait would be taken twice by the same thread.
- Background tasks take every thread but one. One that waits without anything to run gives its
  place.
- If everybody waits and nobody can go on, each one runs the last of its own queue, which is the
  only way out.
- A frame task never waits for background work: with one thread nobody could do it.

## `parallel_for`

Range `k` is always the same, whatever the number of workers; who runs it and when changes. Ranges
cannot depend on each other. It can be nested.

## Temporary memory

In a task, `context.temp_allocator` is that of its thread and is freed when it returns. What fits in
`temp_bytes` does not allocate; the blocks past it return to the allocator of the system with the
task. `host.app_create` has glibc unmap freed blocks of 1 MiB or more
(`base.process_heap_give_back`): otherwise the heap of each thread keeps them.

## Without threads

With `threads=0` everything runs in the caller by the same path and with the same ranges: the mode
of tests and of repeatable runs.

## Profile zones and statistics

`system_profile_set` records zones for tasks, ranges and waits, with the mark of who queued them.
The profile must outlive the system.
