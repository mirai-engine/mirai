package rhi

import "core:testing"

@(test)
tlas_refits_only_consecutive_compatible_builds_until_expiry :: proc(t: ^testing.T) {
	Case :: struct {
		frame, revision: u64,
		count: u32,
		same: bool,
	}
	for c in ([]Case{
		{3, 1, 8, false}, // replaced at the same count
		{3, 2, 8, true},  // native BLAS table changed
		{3, 1, 7, true},  // shorter final batch
		{3, 1, 0, true},
		{4, 1, 8, true},  // idle frame
		{2, 1, 8, true},  // another build in the same frame
	}) {
		h: Tlas_History
		allow, refit := tlas_next(&h, 1, 1, 8, true)
		testing.expect(t, !allow && !refit)
		allow, refit = tlas_next(&h, 2, 1, 8, true)
		testing.expect(t, allow && !refit)
		allow, refit = tlas_next(&h, c.frame, c.revision, c.count, c.same)
		testing.expectf(t, !allow && !refit && h.remaining == 0, "rebuild for %v", c)
	}
	h: Tlas_History
	for frame in 0 ..< 124 {
		allow, refit := tlas_next(&h, u64(frame), 1, 8, true)
		testing.expect_value(t, allow, frame > 0)
		testing.expect_value(t, refit, frame >= 2 && frame != 122)
	}
}
