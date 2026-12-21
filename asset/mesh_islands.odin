package asset

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "mirai:std/geom"
import mm "mirai:std/math"

// The levels of the islands of a mesh (mesh_chain.odin), the pieces of it that
// share no place: of a small mesh that is islands (a clump of grass), all of
// it; of another, its cards (cards_split, card_levels). Each island has rungs,
// its triangles simplified to fewer and fewer (ISLAND_RUNG_SHARES). Each level
// of a clump either steps every island to its next rung or keeps half of
// them, the first in an order spread over the clump, grown so they draw the
// area all of them drew, a long one across its longest axis (blades keep their
// length) and another all over (a leaf keeps its shape): whichever costs the
// less error, until neither can, at the coarsest rung and one island or where
// a survivor would reach past ISLAND_CLOUD_REACH of the sphere of the clump.
// The error of a rung is the largest of its islands, times the widening; that
// of a halving, how far a widened survivor moved or a dropped island is from
// the nearest survivor. The growth is in the vertices of each level, and each
// vertex says where it is in the next level: an island the next level drops
// contracts to its middle, a survivor widens, and a vertex a simpler rung
// leaves out goes onto the vertex its collapses moved it to, each rung the one
// before simplified.

ISLAND_CLOUD_REACH :: f32(1.3) // of the sphere of a clump, how far a widened island of its levels may reach
ISLAND_RUNGS :: 5
ISLAND_RUNG_SHARES :: [ISLAND_RUNGS]f32{1, 0.7, 0.5, 0.3, 0} // of the triangles of an island, what each of its rungs keeps, at least two
ISLAND_LONG :: f32(2)          // of the length of an island, times its width past which it grows across its length alone
ISLAND_CARD_TRIANGLES :: 64    // the most triangles of a card of a mesh (cards_split)
ISLAND_CARD_SHARE :: f32(0.25) // of the sphere of a mesh, the largest a card of it reaches

// An island of a mesh: its middle, its longest axis, which a long one keeps as
// it grows, how far it reaches, and off that axis, and its rungs, three indices a triangle, the
// finest first, with the area of each.
Island :: struct {center, axis: [3]f32, radius, across: f32, long: bool, rungs: [ISLAND_RUNGS][dynamic]u32, areas: [ISLAND_RUNGS]f32}

// The islands of a mesh: that of each vertex; of each vertex of a rung, the
// vertex of the next one its collapses moved it onto; the error of each rung,
// the largest of its islands; and the sphere and the area of them all.
Islands :: struct {
	at:         [dynamic]Island,
	of:         []int,
	onto:       [ISLAND_RUNGS][]u32,
	rung_error: [ISLAND_RUNGS]f32,
	cloud:      [3]f32,
	radius:     f32,
	area:       f32,
}

// The islands of the triangles and their rungs: the triangles of each
// simplified to a share of them, at least two, at the error of the
// simplification or of how far apart the rung and the island are, which a tip
// it cuts off or a gap it fills shows. Each rung is the one before
// simplified. In the temp allocator; false without memory.
@(private = "file")
islands_make :: proc(positions: [][3]f32, indices: []u32) -> (set: Islands, ok: bool) {
	shares := ISLAND_RUNG_SHARES
	scratch := context.temp_allocator
	vertex_count, triangle_count := len(positions), len(indices) / 3
	set.at = make([dynamic]Island, scratch)
	count: int
	set.of, count = islands_find(positions, indices, scratch)
	if set.of == nil {return set, false}
	for _ in 0 ..< count {
		island: Island
		for &rung in island.rungs {rung = make([dynamic]u32, scratch)}
		append(&set.at, island)
	}
	islands, island_of := set.at[:], set.of
	low := make([][3]f32, count, scratch)
	high := make([][3]f32, count, scratch)
	for &l in low {l = max(f32)}
	for &h in high {h = min(f32)}
	cloud_low, cloud_high := [3]f32{max(f32), max(f32), max(f32)}, [3]f32{min(f32), min(f32), min(f32)}
	for p, i in positions {
		k := island_of[i]
		low[k], high[k] = linalg.min(low[k], p), linalg.max(high[k], p)
		cloud_low, cloud_high = linalg.min(cloud_low, p), linalg.max(cloud_high, p)
	}
	for &island, k in islands {island.center = (low[k] + high[k]) * 0.5}
	set.cloud = (cloud_low + cloud_high) * 0.5
	far := make([][3]f32, count, scratch)
	for p, i in positions {
		k := island_of[i]
		d := linalg.length(p - islands[k].center)
		if d >= islands[k].radius {islands[k].radius, far[k] = d, p}
		set.radius = max(set.radius, linalg.length(p - set.cloud))
	}
	reach := make([]f32, count, scratch)
	for p, i in positions {
		k := island_of[i]
		d := linalg.length(p - far[k])
		if d >= reach[k] {
			reach[k] = d
			islands[k].axis = linalg.normalize0(p - far[k])
		}
	}
	// Long: its length past ISLAND_LONG times how far it reaches off it.
	across := make([]f32, count, scratch)
	for p, i in positions {
		k := island_of[i]
		d := p - islands[k].center
		across[k] = max(across[k], linalg.length(d - islands[k].axis * linalg.dot(d, islands[k].axis)))
	}
	for &island, k in islands {island.long, island.across = reach[k] > ISLAND_LONG * 2 * across[k], across[k]}
	for t in 0 ..< triangle_count {
		island := &islands[island_of[indices[3 * t]]]
		append(&island.rungs[0], indices[3 * t], indices[3 * t + 1], indices[3 * t + 2])
	}
	simplified := make([dynamic]u32, scratch)
	collapse := make([]u32, vertex_count, scratch)
	for r in 1 ..< ISLAND_RUNGS {
		set.onto[r] = make([]u32, vertex_count, scratch)
		for &v, i in set.onto[r] {v = u32(i)}
	}
	for &island in islands {
		fine := island.rungs[0][:]
		for r in 1 ..< ISLAND_RUNGS {
			before := island.rungs[r - 1][:]
			target := max(2, int(math.ceil(shares[r] * f32(len(fine) / 3))))
			resize(&simplified, len(before))
			result, failed := geom.simplify(simplified[:], before, positions, target * 3, max(f32), {.Sparse, .Error_Absolute}, collapsed = collapse)
			if failed != .None || result.index_count == 0 || result.index_count >= len(before) {
				append(&island.rungs[r], ..before)
				continue
			}
			for v in before {set.onto[r][v] = collapse[v]}
			append(&island.rungs[r], ..simplified[:result.index_count])
			set.rung_error[r] = max(set.rung_error[r], result.position_error, island_apart(positions, fine, island.rungs[r][:]))
		}
		for &area, r in island.areas {
			rung := island.rungs[r][:]
			for t := 0; t + 2 < len(rung); t += 3 {
				a, b, c := positions[rung[t]], positions[rung[t + 1]], positions[rung[t + 2]]
				area += 0.5 * linalg.length(linalg.cross(b - a, c - a))
			}
		}
		set.area += island.areas[0]
	}
	for r in 1 ..< ISLAND_RUNGS {set.rung_error[r] = max(set.rung_error[r], set.rung_error[r - 1])}
	return set, true
}

// A point of an island grown to by times its area, its middle moved to center:
// a long one grows across its length alone and stays where it is. Grown no
// farther than reach from center, if given.
@(private = "file")
island_grown :: proc(p: [3]f32, island: Island, by: f32, center: [3]f32, reach := max(f32)) -> [3]f32 {
	d := p - island.center
	if !island.long {return center + d * island_scale(island, by, reach)}
	along := island.axis * linalg.dot(d, island.axis)
	return island.center + along + (d - along) * island_scale(island, by, reach)
}

// How much island_grown widens an island: to by times its area, at most to reach.
@(private = "file")
island_scale :: proc(island: Island, by, reach: f32) -> f32 {
	if island.long {return clamp(reach / max(island.across, 1e-12), 1, max(by, 1))}
	return clamp(reach / max(island.radius, 1e-12), 1, max(math.sqrt(by), 1))
}

// The levels of a clump from its finest one, into chain, with the one without
// triangles; made false for one of a single island, which reduces as a body.
// ok false without memory.
@(private)
clump_levels :: proc(chain: ^Chain, first: Chain_Level, middle: [3]f32, radius: f32) -> (made, ok: bool) {
	vertices, indices := first.vertices[:], first.indices[:]
	vertex_count := len(vertices)
	triangle_count := len(indices) / 3
	scratch := context.temp_allocator
	positions := make([][3]f32, vertex_count, scratch)
	for v, i in vertices {positions[i] = v.position}
	set, found := islands_make(positions, indices)
	if !found {return false, false}
	islands, island_of, onto, rung_error := set.at, set.of, set.onto, set.rung_error
	cloud, cloud_radius, total_area := set.cloud, set.radius, set.area
	n := len(islands)
	if n < 2 {return false, true}
	widen :: proc(p: [3]f32, island: Island, by: f32) -> [3]f32 {return island_grown(p, island, by, island.center)}
	// The order: the island nearest the middle, then each the farthest from those before.
	placed := make([]bool, n, scratch)
	nearest := make([]f32, n, scratch)
	sequence := make([]int, n, scratch)
	pick := 0
	for island, k in islands {if linalg.length(island.center - cloud) < linalg.length(islands[pick].center - cloud) {pick = k}}
	for &d in nearest {d = max(f32)}
	for at in 0 ..< n {
		sequence[at] = pick
		placed[pick] = true
		next, farthest := -1, f32(-1)
		for island, k in islands {
			if placed[k] {continue}
			nearest[k] = min(nearest[k], linalg.length(island.center - islands[pick].center))
			if nearest[k] > farthest {next, farthest = k, nearest[k]}
		}
		pick = next
		if pick < 0 {break}
	}
	kept := make([]bool, n, scratch)
	keep_first :: proc(kept: []bool, sequence: []int, count: int) {
		for &k in kept {k = false}
		for each in sequence[:count] {kept[each] = true}
	}
	drawn_by :: proc(islands: []Island, sequence: []int, keep, rung: int) -> (count: int) {
		for k in sequence[:keep] {count += len(islands[k].rungs[rung]) / 3}
		return
	}
	// The levels: each the step of the two that costs the less error.
	Step :: struct {keep, rung: int, grow, error: f32}
	steps := make([dynamic]Step, scratch)
	rung, keep, drawn := 0, n, triangle_count
	grow, prune_error := f32(1), f32(0)
	for {
		step_error, halve_error := max(f32), max(f32)
		step_drawn, halve_drawn := 0, 0
		if rung + 1 < ISLAND_RUNGS {
			step_drawn = drawn_by(islands[:], sequence, keep, rung + 1)
			if step_drawn < drawn {step_error = max(rung_error[rung + 1] * grow, prune_error)}
		}
		halve_keep := (keep + 1) / 2
		halve_grow, halve_moved: f32
		if halve_keep < keep {
			kept_area: f32
			for at in 0 ..< halve_keep {kept_area += islands[sequence[at]].areas[0]}
			halve_grow = total_area / max(kept_area, 1e-12)
			keep_first(kept, sequence, halve_keep)
			worst, moved_most: f32
			for p, i in positions {
				if !kept[island_of[i]] {continue}
				moved := widen(p, islands[island_of[i]], halve_grow)
				worst = max(worst, linalg.length(moved - cloud))
				moved_most = max(moved_most, linalg.length(moved - p))
			}
			if worst <= cloud_radius * ISLAND_CLOUD_REACH {
				for at in halve_keep ..< n {
					apart := max(f32)
					for each in 0 ..< halve_keep {apart = min(apart, linalg.length(islands[sequence[at]].center - islands[sequence[each]].center))}
					moved_most = max(moved_most, apart)
				}
				halve_moved = moved_most
				halve_drawn = drawn_by(islands[:], sequence, halve_keep, rung)
				if halve_drawn < drawn {halve_error = max(rung_error[rung] * halve_grow, halve_moved)}
			}
		}
		if step_error == max(f32) && halve_error == max(f32) {break}
		error: f32
		if step_error <= halve_error {
			rung, drawn, error = rung + 1, step_drawn, step_error
		} else {
			keep, grow, prune_error, drawn, error = halve_keep, halve_grow, halve_moved, halve_drawn, halve_error
		}
		near := len(steps) > 0 && error < steps[len(steps) - 1].error * CHAIN_STEP
		if near {pop(&steps)} // too near the one before, it takes its place: the two are one
		if len(steps) > 0 {error = max(error, steps[len(steps) - 1].error * CHAIN_STEP)}
		append(&steps, Step{keep = keep, rung = rung, grow = grow, error = error})
	}
	// Where each island is in the order the levels keep them.
	place := make([]int, n, scratch)
	for k, at in sequence {place[k] = at}
	// Where vertex v of island k of a level is in the level of step next.
	// An island the next level drops contracts to its middle; in a step of
	// rung, a vertex goes onto the one its collapses moved it to; a survivor
	// widens as much as the next level widens it.
	target :: proc(vertices: []Vertex, onto: [ISLAND_RUNGS][]u32, island: Island, place: int, v: u32, rung: int, next: Step) -> Chain_Target {
		if place >= next.keep {
			at := chain_target_of(vertices[v])
			at.position = island.center
			return at
		}
		u := v
		for r in rung + 1 ..= next.rung {u = onto[r][u]}
		at := chain_target_of(vertices[u])
		at.position = widen(vertices[u].position, island, next.grow)
		return at
	}
	if len(steps) == 0 {return false, true}
	base := first
	if resize(&base.targets, vertex_count) != nil {return false, false}
	for v in 0 ..< vertex_count {
		k := island_of[v]
		base.targets[v] = target(vertices, onto, islands[k], place[k], u32(v), 0, steps[0])
	}
	if !chain_islands_add(chain, base) {return false, false}
	remap := make([]u32, vertex_count, scratch)
	for step, s in steps {
		keep_first(kept, sequence, step.keep)
		for &r in remap {r = max(u32)}
		level := islands_level_make(step.error)
		for island, k in islands {
			if !kept[k] {continue}
			for v in island.rungs[step.rung] {
				if remap[v] == max(u32) {
					remap[v] = u32(len(level.vertices))
					moved := vertices[v]
					moved.position = widen(moved.position, island, step.grow)
					next := chain_target_of(moved)
					if s + 1 < len(steps) {next = target(vertices, onto, island, place[k], v, step.rung, steps[s + 1])}
					if !islands_vertex_add(&level, moved, next, first.origins[v]) {return false, false}
				}
				if _, error := append(&level.indices, remap[v]); error != nil {return false, false}
			}
		}
		if !chain_islands_add(chain, level) {return false, false}
	}
	return true, islands_end(chain, middle, radius)
}

@(private = "file")
islands_level_make :: proc(error: f32) -> Chain_Level {
	scratch := context.temp_allocator
	return {error = error, vertices = make([dynamic]Vertex, scratch), origins = make([dynamic]u32, scratch), targets = make([dynamic]Chain_Target, scratch), next = make([dynamic]u16, scratch), indices = make([dynamic]u32, scratch)}
}

@(private = "file")
islands_vertex_add :: proc(level: ^Chain_Level, v: Vertex, target: Chain_Target, origin: u32) -> bool {
	_, e1 := append(&level.vertices, v)
	_, e2 := append(&level.targets, target)
	_, e3 := append(&level.origins, origin)
	return e1 == nil && e2 == nil && e3 == nil
}

@(private = "file")
chain_islands_add :: proc(chain: ^Chain, level: Chain_Level) -> bool {
	level := level
	if resize(&level.next, len(level.vertices)) != nil {return false}
	for &next in level.next {next = NEXT_NONE}
	_, e := append(&chain.levels, level)
	return e == nil
}

// The last level of islands contracts to the middle of the mesh, and the one
// without triangles follows.
@(private = "file")
islands_end :: proc(chain: ^Chain, middle: [3]f32, radius: f32) -> bool {
	last := &chain.levels[len(chain.levels) - 1]
	for v, i in last.vertices {
		last.targets[i] = chain_target_of(v)
		last.targets[i].position = middle
	}
	_, e := append(&chain.levels, Chain_Level{error = max(radius, last.error * CHAIN_VANISH_STEP, 1e-6)})
	return e == nil
}

// A card of a level of the cards of a mesh: the island drawn, where its middle
// goes, the area of the islands it stands for and how far from center they
// reach, which it grows no farther than.
@(private = "file")
Card :: struct {island: int, center: [3]f32, area, reach: f32}

@(private = "file")
CARD_LEAST :: 16 // cards the coarsest level of the cards of a mesh holds, about
@(private = "file")
CARD_JOIN_SPAN :: f32(2) // of the median of how far the cards of a join lie from their middle, the most of any join of a level
@(private = "file")
CARD_TAIL :: f32(3) // of the farthest an island of a level is from the card that stands for it, the least its error is

// The levels of the cards of a mesh (cards_split) from their finest one, into
// chain, with the one without triangles; made false for cards that make none,
// which reduce as a body. ok false without memory. Each level either steps every
// card to its next rung or joins each few that lie together into one: the one
// nearest their middle stands for them there, grown to their area, so what
// the cards cover stays where it was, though no farther than they reach. A
// join spans no more than CARD_JOIN_SPAN times what the joins of its level
// span, so no leaf crosses a crown to stand for another, and only cards of
// one material and shape join, so no twig of bark stands for leaves. A card
// that goes folds onto its longest axis as it moves to the one that stands for
// it, so the area drawn hardly changes on the way. The error of a level is how far
// its islands are from the cards that stand for them, the root of the mean of
// the squares by area, which is what shows of a crowd of leaves, and no less
// than the farthest over CARD_TAIL.
@(private)
card_levels :: proc(chain: ^Chain, first_level: Chain_Level, middle: [3]f32, radius: f32) -> (made, ok: bool) {
	vertices, indices := first_level.vertices[:], first_level.indices[:]
	vertex_count := len(vertices)
	steps := MESH_MAX_LEVELS - 2
	scratch := context.temp_allocator
	positions := make([][3]f32, vertex_count, scratch)
	for v, i in vertices {positions[i] = v.position}
	set, found := islands_make(positions, indices)
	if !found {return false, false}
	islands := set.at[:]
	n := len(islands)
	if n < 2 {return false, true}
	// Of each island, what only its like stands for: its material, and whether it is long.
	kinds := make([]u32, n, scratch)
	for island, k in islands {kinds[k] = vertices[island.rungs[0][0]].material << 1 | u32(island.long)}
	State :: struct {cards: []Card, owner: []int, rung: int, error: f32} // owner: of each island, the card that stands for it
	first := State{cards = make([]Card, n, scratch), owner = make([]int, n, scratch)}
	for island, k in islands {first.cards[k], first.owner[k] = Card{k, island.center, island.areas[0], island.radius}, k}
	triangles_at :: proc(islands: []Island, cards: []Card, rung: int) -> (count: int) {
		for c in cards {count += len(islands[c.island].rungs[rung]) / 3}
		return
	}
	measure :: proc(set: Islands, state: ^State) {
		total, mean, farthest: f32
		for island, k in set.at {
			card := state.cards[state.owner[k]]
			stands := set.at[card.island]
			widened := stands.across if stands.long else stands.radius
			grown := widened * (island_scale(stands, card.area / max(stands.areas[state.rung], 1e-12), card.reach) - 1)
			apart := max(linalg.length(island.center - card.center), grown)
			farthest = max(farthest, apart)
			mean += island.areas[0] * apart * apart
			total += island.areas[0]
		}
		state.error = max(math.sqrt(mean / max(total, 1e-12)), farthest / CARD_TAIL, set.rung_error[state.rung])
	}
	// The steps that reduce a rung leave the rest of them to joins, which go to CARD_LEAST.
	reduces := 0
	for r in 1 ..< ISLAND_RUNGS {if triangles_at(islands, first.cards, r) < triangles_at(islands, first.cards, r - 1) {reduces += 1}}
	joins := max(steps - reduces, 1)
	few := clamp(int(math.ceil(math.pow(f32(n) / CARD_LEAST, 1 / f32(joins)))), 2, 5)
	states := make([dynamic]State, scratch)
	append(&states, first)
	for len(states) <= steps {
		now := states[len(states) - 1]
		best: State
		if now.rung + 1 < ISLAND_RUNGS && triangles_at(islands, now.cards, now.rung + 1) < triangles_at(islands, now.cards, now.rung) {
			best = State{cards = now.cards, owner = now.owner, rung = now.rung + 1}
			measure(set, &best)
		}
		if len(now.cards) >= 2 && len(now.cards) > CARD_LEAST / 2 {
			joined := State{rung = now.rung}
			joined.cards, joined.owner = cards_join(islands, kinds, now.cards, now.owner, few)
			measure(set, &joined)
			if best.cards == nil || joined.error < best.error {best = joined}
		}
		if best.cards == nil {break}
		// A step too near the one before takes its place: the two are one.
		near := len(states) > 1 && best.error < now.error * CHAIN_STEP
		before := states[len(states) - 2] if near else now
		best.error = max(best.error, before.error * CHAIN_STEP)
		if near {states[len(states) - 1] = best} else {append(&states, best)}
	}
	// Where vertex v of a card of a state is in the next one.
	target :: proc(vertices: []Vertex, set: Islands, from: Card, now: int, next: State, v: u32) -> Chain_Target {
		island := set.at[from.island]
		to := next.cards[next.owner[from.island]]
		if to.island == from.island {
			u := v
			for r in now + 1 ..= next.rung {u = set.onto[r][u]}
			at := chain_target_of(vertices[u])
			at.position = island_grown(vertices[u].position, island, to.area / max(island.areas[next.rung], 1e-12), to.center, to.reach)
			return at
		}
		at := chain_target_of(vertices[v])
		// A line can acquire area when its vertices round independently.
        at.position = island.center if island.long else from.center
        return at
	}
	if len(states) < 2 {return false, true}
	base := first_level
	if resize(&base.targets, vertex_count) != nil {return false, false}
	for v in 0 ..< vertex_count {base.targets[v] = target(vertices, set, first.cards[set.of[v]], 0, states[1], u32(v))}
	if !chain_islands_add(chain, base) {return false, false}
	remap := make([]u32, vertex_count, scratch)
	for state, s in states {
		if s == 0 {continue}
		for &r in remap {r = max(u32)}
		level := islands_level_make(state.error)
		for card in state.cards {
			island := islands[card.island]
			for v in island.rungs[state.rung] {
				if remap[v] == max(u32) {
					remap[v] = u32(len(level.vertices))
					moved := vertices[v]
					moved.position = island_grown(moved.position, island, card.area / max(island.areas[state.rung], 1e-12), card.center, card.reach)
					next := chain_target_of(moved)
					if s + 1 < len(states) {next = target(vertices, set, card, state.rung, states[s + 1], v)}
					if !islands_vertex_add(&level, moved, next, first_level.origins[v]) {return false, false}
				}
				if _, error := append(&level.indices, remap[v]); error != nil {return false, false}
			}
		}
		if !chain_islands_add(chain, level) {return false, false}
	}
	return true, islands_end(chain, middle, radius)
}

// The cards joined about few at a time, those that lie together: the box of
// their middles is cut across its longest side, as many on either side, until
// each part is few of them, and a part that spans more than CARD_JOIN_SPAN
// times the median of them all is cut on. Cards of other kinds (material slot
// and long or not) never share a part. Of each part the card nearest its
// middle by area stands for it there. owner: of each island, its card.
@(private = "file")
cards_join :: proc(islands: []Island, kinds: []u32, cards: []Card, owner: []int, few: int) -> (joined: []Card, owners: []int) {
	scratch := context.temp_allocator
	order := make([]int, len(cards), scratch)
	for &o, i in order {o = i}
	Part :: struct {first, count: int}
	Kinds :: struct {cards: []Card, kinds: []u32}
	by_kind := Kinds{cards, kinds}
	context.user_ptr = &by_kind
	slice.sort_by(order, proc(a, b: int) -> bool {
		k := (^Kinds)(context.user_ptr)
		x, y := k.kinds[k.cards[a].island], k.kinds[k.cards[b].island]
		return x < y || (x == y && a < b)
	})
	Sort :: struct {cards: []Card, axis: int}
	// Cuts a part across the longest side of the box of its middles, left of them in the first.
	split :: proc(cards: []Card, order: []int, part: Part, left: int) -> (a, b: Part) {
		own := order[part.first:][:part.count]
		low, high := [3]f32{max(f32), max(f32), max(f32)}, [3]f32{min(f32), min(f32), min(f32)}
		for o in own {low, high = linalg.min(low, cards[o].center), linalg.max(high, cards[o].center)}
		size := high - low
		axis := 0 if size.x >= size.y && size.x >= size.z else 1 if size.y >= size.z else 2
		sort := Sort{cards, axis}
		context.user_ptr = &sort
		slice.sort_by(own, proc(a, b: int) -> bool {
			sort := (^Sort)(context.user_ptr)
			x, y := sort.cards[a].center[sort.axis], sort.cards[b].center[sort.axis]
			return x < y || (x == y && a < b)
		})
		return Part{part.first, left}, Part{part.first + left, part.count - left}
	}
	// The middle of a part by area, how far its cards lie from it and how far the islands they stand for reach.
	middle_of :: proc(cards: []Card, own: []int) -> (middle: [3]f32, area, span, reach: f32) {
		for o in own {middle, area = middle + cards[o].center * cards[o].area, area + cards[o].area}
		middle /= max(area, 1e-12)
		for o in own {
			apart := linalg.length(cards[o].center - middle)
			span, reach = max(span, apart), max(reach, apart + cards[o].reach)
		}
		return
	}
	stack := make([dynamic]Part, scratch)
	parts := make([dynamic]Part, scratch)
	// A card stands only for those of its kind: a twig of bark for no leaf.
	for first := 0; first < len(order); {
		end := first + 1
		for end < len(order) && kinds[cards[order[end]].island] == kinds[cards[order[first]].island] {end += 1}
		append(&stack, Part{first, end - first})
		first = end
	}
	for len(stack) > 0 {
		part := pop(&stack)
		wanted := (part.count + few - 1) / few
		if wanted <= 1 {
			append(&parts, part)
			continue
		}
		a, b := split(cards, order, part, part.count * (wanted / 2) / wanted)
		append(&stack, b, a)
	}
	spans := make([dynamic]f32, scratch)
	for part in parts {
		if part.count < 2 {continue}
		_, _, span, _ := middle_of(cards, order[part.first:][:part.count])
		append(&spans, span)
	}
	if len(spans) > 0 {
		slice.sort(spans[:])
		most := spans[len(spans) / 2] * CARD_JOIN_SPAN
		clear(&stack)
		for part in parts {append(&stack, part)}
		clear(&parts)
		for len(stack) > 0 {
			part := pop(&stack)
			if part.count >= 2 {
				if _, _, span, _ := middle_of(cards, order[part.first:][:part.count]); span > most {
					a, b := split(cards, order, part, part.count / 2)
					append(&stack, b, a)
					continue
				}
			}
			append(&parts, part)
		}
	}
	joined = make([]Card, len(parts), scratch)
	of := make([]int, len(cards), scratch) // of each card, the one it joins
	for part, p in parts {
		own := order[part.first:][:part.count]
		middle, area, _, reach := middle_of(cards, own)
		nearest := own[0]
		for o in own {
			of[o] = p
			if linalg.length(cards[o].center - middle) < linalg.length(cards[nearest].center - middle) {nearest = o}
		}
		joined[p] = Card{cards[nearest].island, middle, area, reach}
		if islands[joined[p].island].long {
			joined[p].center = islands[joined[p].island].center
			joined[p].reach = reach + linalg.length(middle - joined[p].center)
		}
	}
	owners = make([]int, len(owner), scratch)
	for &o, i in owners {o = of[owner[i]]}
	return
}

// The island of each vertex, those its triangles join and those at one place
// together, numbered from 0 in the order of their first vertex, and how many;
// nil without memory.
@(private = "file")
islands_find :: proc(positions: [][3]f32, indices: []u32, allocator: mem.Allocator) -> (island_of: []int, count: int) {
	vertex_count := len(positions)
	parent, e1 := make([]u32, vertex_count, allocator)
	of, e2 := make([]int, vertex_count, allocator)
	at := make(map[[3]f32]u32, allocator)
	defer delete(at)
	if e1 != nil || e2 != nil {return nil, 0}
	for &p, i in parent {p = u32(i)}
	find :: proc(parent: []u32, v: u32) -> u32 {
		v := v
		for parent[v] != v {
			parent[v] = parent[parent[v]]
			v = parent[v]
		}
		return v
	}
	join :: proc(parent: []u32, a, b: u32) {
		ra, rb := find(parent, a), find(parent, b)
		if ra != rb {parent[max(ra, rb)] = min(ra, rb)}
	}
	for t := 0; t + 2 < len(indices); t += 3 {
		join(parent, indices[t], indices[t + 1])
		join(parent, indices[t + 1], indices[t + 2])
	}
	for p, i in positions {
		if first, seen := at[p]; seen {join(parent, first, u32(i))} else {at[p] = u32(i)}
	}
	for &k in of {k = -1}
	for v in 0 ..< vertex_count {
		r := find(parent, u32(v))
		if of[r] < 0 {
			of[r] = count
			count += 1
		}
		of[v] = of[r]
	}
	return of, count
}

// The triangles of a mesh that are its cards, its islands of at most
// ISLAND_CARD_TRIANGLES triangles that reach at most ISLAND_CARD_SHARE of its
// sphere (leaves, blades), apart from the rest of it, its body: collapses of
// edges would drop a card whole, so its cards reduce by their islands. No
// cards when fewer than two. ok false without memory.
@(private)
cards_split :: proc(positions: [][3]f32, indices: []u32) -> (body, cards_of: []u32, ok: bool) {
	scratch := context.temp_allocator
	island_of, count := islands_find(positions, indices, scratch)
	if island_of == nil {return}
	low, high := [3]f32{max(f32), max(f32), max(f32)}, [3]f32{min(f32), min(f32), min(f32)}
	for index in indices {low, high = linalg.min(low, positions[index]), linalg.max(high, positions[index])}
	middle := (low + high) * 0.5
	radius: f32
	for index in indices {radius = max(radius, linalg.length(positions[index] - middle))}
	triangles := make([]int, count, scratch)
	island_low := make([][3]f32, count, scratch)
	island_high := make([][3]f32, count, scratch)
	for &l in island_low {l = max(f32)}
	for &h in island_high {h = min(f32)}
	for p, i in positions {
		k := island_of[i]
		island_low[k], island_high[k] = linalg.min(island_low[k], p), linalg.max(island_high[k], p)
	}
	for t := 0; t + 2 < len(indices); t += 3 {triangles[island_of[indices[t]]] += 1}
	card := make([]bool, count, scratch)
	cards := 0
	for k in 0 ..< count {
		card[k] = triangles[k] > 0 && triangles[k] <= ISLAND_CARD_TRIANGLES && 0.5 * linalg.length(island_high[k] - island_low[k]) <= ISLAND_CARD_SHARE * radius
		if card[k] {cards += 1}
	}
	if cards < 2 {for &c in card {c = false}}
	out, no_out := make([]u32, len(indices), scratch)
	if no_out != nil {return}
	at := 0
	for wanted in 0 ..< 2 {
		for t := 0; t + 2 < len(indices); t += 3 {
			if card[island_of[indices[t]]] != (wanted == 1) {continue}
			copy(out[at:], indices[t:][:3])
			at += 3
		}
		if wanted == 0 {body = out[:at]}
	}
	return body, out[len(body):], true
}

// How far apart two sets of triangles of the same positions are, both ways:
// the vertices of fine from coarse, and the middles and the midpoints of the
// edges of coarse from fine.
@(private = "file")
island_apart :: proc(positions: [][3]f32, fine, coarse: []u32) -> f32 {
	nearest :: proc(positions: [][3]f32, triangles: []u32, p: [3]f32) -> f32 {
		best := max(f32)
		for t := 0; t + 2 < len(triangles); t += 3 {
			triangle := mm.Triangle{positions[triangles[t]], positions[triangles[t + 1]], positions[triangles[t + 2]]}
			best = min(best, linalg.length(mm.closest_point_triangle(p, triangle) - p))
		}
		return best
	}
	apart: f32
	for v in fine {apart = max(apart, nearest(positions, coarse, positions[v]))}
	for t := 0; t + 2 < len(coarse); t += 3 {
		a, b, c := positions[coarse[t]], positions[coarse[t + 1]], positions[coarse[t + 2]]
		samples := [4][3]f32{(a + b + c) / 3, (a + b) * 0.5, (b + c) * 0.5, (c + a) * 0.5}
		for p in samples {apart = max(apart, nearest(positions, fine, p))}
	}
	return apart
}
