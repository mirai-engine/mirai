#+build darwin
package rhi

import "core:testing"

@(test)
metal_whole_frames_charge_each_busy_interval_once :: proc(t: ^testing.T) {
	for c in ([]struct {begun, ended, previous, charged: f64} {
		{10, 31, 0, 21},
		{33, 45, 31, 12},
		{40, 61, 45, 16},
		{56, 60, 61, 0},
		{61, 78, 61, 17},
	}) {
		start := mtl_frame_begin_seconds(c.begun, c.ended, c.previous)
		testing.expectf(t, c.ended - start == c.charged, "%v: charged from %v", c, start)
	}
}

// The passes of a timed frame never overlap and sum to at most the span of its
// encoders, even when Metal writes the start of a small encoder before the wait
// it comes after (seen on an M4 as starts copied from earlier encoders).
@(test)
metal_passes_are_laid_end_to_end_within_the_frame :: proc(t: ^testing.T) {
	Case :: struct {
		name:   string,
		spans:  [][2]u64,
		bounds: [][2]u64, // nil: nothing was sampled
	}
	cases := []Case {
		{"serial passes", {{10, 20}, {21, 30}, {30, 45}}, {{10, 20}, {20, 30}, {30, 45}}},
		{"starts before the pass before ended", {{10, 20}, {12, 40}, {15, 41}, {11, 42}, {43, 50}}, {{10, 20}, {20, 40}, {40, 41}, {41, 42}, {42, 50}}},
		{"marks without encoders", {{0, 0}, {10, 20}, {0, 0}, {25, 30}, {0, 0}}, {{10, 10}, {10, 20}, {20, 20}, {20, 30}, {30, 30}}},
		{"an end before the pass before ended", {{10, 30}, {12, 25}, {31, 40}}, {{10, 30}, {30, 30}, {30, 40}}},
		{"a first pass without its start", {{0, 20}, {21, 30}}, {{20, 20}, {20, 30}}},
		{"nothing sampled", {{0, 0}, {0, 0}}, nil},
	}
	for c in cases {
		bounds: [8][2]u64
		laid := mtl_lay_passes(c.spans, bounds[:len(c.spans)])
		if !testing.expectf(t, laid == (c.bounds != nil), "%s: laid %v", c.name, laid) || !laid {continue}
		first, last, sum: u64 = max(u64), 0, 0
		for span in c.spans {
			if span[1] == 0 {continue}
			if span[0] != 0 {first = min(first, span[0])}
			first, last = min(first, span[1]), max(last, span[1])
		}
		for b, i in bounds[:len(c.spans)] {
			testing.expectf(t, b == c.bounds[i], "%s: pass %d is %v, not %v", c.name, i, b, c.bounds[i])
			testing.expectf(t, b[0] <= b[1], "%s: pass %d ends before it starts", c.name, i)
			if i > 0 {testing.expectf(t, b[0] >= bounds[i - 1][1], "%s: pass %d starts before pass %d ends", c.name, i, i - 1)}
			sum += b[1] - b[0]
		}
		testing.expectf(t, sum <= last - first, "%s: the passes sum %d, over the span %d", c.name, sum, last - first)
	}
}
