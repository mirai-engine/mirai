package mirai_render

import "core:testing"

// Entries are written once, in order, each run after those before from the
// cursor of the view; past the rows they are counted for the lists and the
// rows they asked, without a write.
@(test)
cluster_entries_take_runs_in_order_and_count_past_their_rows :: proc(t: ^testing.T) {
	Case :: struct {
		rows:       int,
		rooms:      []u32,
		count, at:  u32,
		firsts:     []u32,
	}
	cases := []Case {
		{rows = 3, rooms = {4, 0, 7}, count = 3, at = 21, firsts = {10, 14, 14}},
		{rows = 2, rooms = {4, 0, 7}, count = 3, at = 21, firsts = {10, 14}},
		{rows = 0, rooms = {5}, count = 1, at = 15, firsts = {}},
	}
	for c, k in cases {
		backing: [4]Cluster_Entry
		for &entry in backing {entry = {instance = 99, filter = 99, first = 99, room = 99}}
		rows := Cluster_Rows{entries = backing[:c.rows], at = 10}
		for room, i in c.rooms {cluster_entry_add(&rows, u32(i), u32(i) + 100, room)}
		testing.expectf(t, rows.count == c.count && rows.at == c.at, "case %d: %d entries to %d", k, rows.count, rows.at)
		for first, i in c.firsts {
			want := Cluster_Entry{instance = u32(i), filter = u32(i) + 100, first = first, room = c.rooms[i]}
			testing.expectf(t, backing[i] == want, "case %d entry %d: %v", k, i, backing[i])
		}
		for entry, i in backing[len(c.firsts):] {
			testing.expectf(t, entry.first == 99, "case %d: row %d past the rows written", k, len(c.firsts) + i)
		}
	}
}
