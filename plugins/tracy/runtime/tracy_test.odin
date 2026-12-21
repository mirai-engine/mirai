package tracy

import "core:testing"
import "mirai:core"
import "mirai:std/base"

// A stack of zones takes them by start, the outer one first, and closes each
// before the next at its depth: a zone that lasted nothing still begins
// before it ends, also when it starts where its parent does.
@(test)
zones_come_out_as_a_stack_takes_them :: proc(t: ^testing.T) {
	zones := []base.Profile_Zone{
		{name = "child", start = 10, duration = 0, depth = 1},
		{name = "sibling", start = 10, duration = 5, depth = 1},
		{name = "first", start = 10, duration = 0, depth = 2},
		{name = "frame", start = 10, duration = 20, depth = 0},
	}
	out: [8]Zone_Event
	events := zone_events(zones, out[:])
	expected := []Zone_Event{
		{10, "frame", true}, {10, "child", true}, {10, "", false},
		{10, "sibling", true}, {10, "first", true}, {10, "", false}, {15, "", false}, {30, "", false},
	}
	if !testing.expect_value(t, len(events), len(expected)) {return}
	for event, i in events {
		testing.expectf(t, event.begin == expected[i].begin && event.time == expected[i].time && event.name == expected[i].name, "event %d: %v, expected %v", i, event, expected[i])
	}
}

// The source of a zone of a loop function takes the file and line of its
// code, which the server asks for with its location; other sources keep none.
@(test)
the_sources_of_loop_functions_say_where_they_are :: proc(t: ^testing.T) {
	tracy := new(Tracy)
	defer free(tracy)
	client := &tracy.profiler.client
	frame := tracy_client_register_source(client, "frame")
	step := tracy_client_register_source(client, "game_logic")
	steps := []core.Step_Info{{name = "game_logic", file = "game/logic.odin", line = 42}}
	tracy_sources_locate(tracy, steps)
	entry, found := tracy_client_find_source(client, step)
	testing.expect(t, found && entry.file == "game/logic.odin" && entry.line == 42)
	entry, found = tracy_client_find_source(client, frame)
	testing.expect(t, found && entry.file == "" && entry.line == 0)
	testing.expect_value(t, tracy.located, 2)
	// A source registered later is looked up on the next frame; with the same
	// table, the earlier ones are not again.
	steps = []core.Step_Info{{name = "game_logic", file = "game/logic.odin", line = 42}, {name = "late", file = "core/late.odin", line = 3}}
	tracy.steps = raw_data(steps) // as if this were the table of the frame before
	later := tracy_client_register_source(client, "late")
	tracy_sources_locate(tracy, steps)
	entry, _ = tracy_client_find_source(client, later)
	testing.expect(t, entry.file == "core/late.odin" && entry.line == 3)
	// A reload gives another table: every source is looked up again in it.
	reloaded := []core.Step_Info{{name = "frame", file = "x.odin", line = 1}}
	tracy_sources_locate(tracy, reloaded)
	entry, _ = tracy_client_find_source(client, frame)
	testing.expect(t, entry.file == "x.odin" && entry.line == 1, "after a reload, looked up again")
	entry, _ = tracy_client_find_source(client, step)
	testing.expect(t, entry.file == "", "a function the new table lacks has no place left")
	testing.expect(t, !tracy_client_locate_source(client, 99, "a.odin", 1), "no such source")
}
