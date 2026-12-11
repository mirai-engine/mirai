package rhi

import "core:testing"

@(test)
present_frame_uses_the_pair_wait_once_and_keeps_the_slot_wait :: proc(t: ^testing.T) {
	d := new(Device)
	defer free(d)
	d.presenter.wanted, d.presenter.active = true, true
	waits := Frame_Waits{submitted = true, submission = 7, slot_ns = 900, image_ns = -1}
	paced, ok := present_frame_begin(d, &waits)
	testing.expect(t, paced && ok)
	testing.expect_value(t, waits, Frame_Waits{
		submitted = true, submission = 7, slot_ns = 900, image_ns = d.presenter.waited_ns,
	})
}

@(test)
frame_waits_sum_slot_and_image_once :: proc(t: ^testing.T) {
	cases := []struct {waits: Frame_Waits, ms: f32}{
		{{}, 0},
		{{image_ns = 250_000}, 0.25},
		{{submitted = true, slot_ns = 1_500_000}, 1.5},
		{{submitted = true, slot_ns = 1_500_000, image_ns = 250_000}, 1.75},
	}
	for c in cases {
		testing.expect_value(t, waits_ms(c.waits), c.ms)
	}
}

// Frames that wait for their pairs go at the pace of the thread: counted, the
// interval would grow each frame by what the thread adds to it.
@(test)
present_interval_follows_the_frames_and_not_the_thread :: proc(t: ^testing.T) {
	FRAME :: 4_000_000
	OVERHEAD :: 200_000 // what the thread takes past the interval for each frame
	interval: f64
	ended: i64
	for _ in 0 ..< 300 {
		waited := max(i64(interval) + OVERHEAD - FRAME, 0)
		job := Present_Job{ended_ns = ended + FRAME + waited, waited_ns = waited}
		interval = present_interval(interval, ended, job)
		ended = job.ended_ns
	}
	testing.expectf(t, abs(interval - FRAME) < FRAME * 0.01, "interval %v ns for frames of %v ns", interval, FRAME)
	testing.expect_value(t, present_interval(interval, ended, {ended_ns = ended + PRESENT_INTERVAL_MAX_NS}), interval)
}
