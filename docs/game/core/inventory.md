---
name: inventory
description: Grid inventories, stack limits, equipment, transfers and crafting from typed records.
---

# Inventory and crafting

Enable `inventory` in the project and import `inv "plugins:inventory/runtime"`. Give each container
an `Inventory`. A grid has `width * height` cells, at most 64. Its `slots` hold stacks at their
top-left cell, numbered from zero across each row. Leave the other cells of a rectangle empty.
The eight equipment slots start at `inv.CELLS`, regardless of grid size. Each accepts one item
with all the [tags](gameplay.md#tags) in `equipment[i]`. A zero mask disables that slot.

## Requests

A game step sends requests to `^inv.Inventory_Requests`. The server or single-player world applies
them in order in the fixed apply stage. Read `core.Ref(inv.Inventory_Results).items` in react.
Each result carries the request (including its optional `tag`) and an `error`. A failed request
leaves both inventories and any pending job unchanged.

```odin
inv.request(requests, {op=.Move, owner=actor, to=chest, amount={item,2}, from=0, at=inv.AUTO})
inv.request(requests, {op=.Move, owner=actor, amount={tool,1}, from=3, at=inv.CELLS})
inv.request(requests, {op=.Start, owner=actor, recipe=recipe, station=station})
```

- Omit `to` to move within the same container, including equipping and unequipping. Moving an
  entire slot between explicit `from` and `at` anchors swaps them atomically when the destination
  is occupied and both sides fit.
- `Consume` takes an amount from `from`. `Produce` places one at `at`. Each amount names the item
  and a positive count. Use the anchor of a stack for an exact move.
- `inv.AUTO` as source takes matching items in order, including equipment last. As destination it
  fills matching stacks and then free rectangles in row order, skipping equipment.

## Records and jobs

Create [tables](records.md) with `rows_of` set to the plugin's types. The project supplies the rows.

- `Inventory_Item` gives the rectangle, maximum `stack`, tags and whether another source such as
  gathering can supply the item (`external`).
- `Craft_Recipe` specifies up to eight ingredient amounts, four reusable tools, required station
  tags, one output amount and a duration in seconds. Leave unused entries zero. Zero station tags
  allow crafting anywhere. The project decides when the actor can use that station.
- `inv.validate(catalog)` checks dependencies without a world. The editor and game run it when
  records load or change. `No_Source` identifies a missing input or one without a producer.
  `Cycle` means that no external supply or alternative recipe opens a dependency cycle. This
  checks reachability, leaving quantities available in a particular run to the project.

`Start` checks the whole operation and saves one job per inventory. Materials stay usable. Send
`Finish` once `core.due(time, bag.job.ends)` is true. It rechecks the station, takes ingredients,
checks tools still present and places the output in one transaction. A failed finish can be
retried. `Cancel` clears the job at any time. [Saves](saves.md) preserve quantities, item and
recipe references, the station and the deadline. Occupied cells derive from the loaded anchors.
