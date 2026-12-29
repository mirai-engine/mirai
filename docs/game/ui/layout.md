# Responsive layout and spacing

## Spacing and overlap

Set `justify` on a node or a style. It distributes the room left after padding, gaps and growing
children. It runs horizontally in a row, vertically in a column and separately on each line of a
wrap. The default `start` keeps the main axis alignment from `align_x` or `align_y`.

- `center` and `end` move the children as a group.
- `space_between` puts all extra space between children. A lone child stays at the start.
- `space_around` leaves half a space at each end.
- `space_evenly` leaves equal spaces at both ends and between children.

Use `z_order` to bring a sibling forward without moving it. Higher values draw later and get the
pointer first. Ties follow declaration order, so the last sibling wins. Each sibling brings its
children with it. Values range from -32768 to 32767 and default to zero. Floats use their layer.

## Responsive rules

A style or node can change its layout and appearance as the surface changes. For example,
this toolbar stacks its controls on a narrow screen and adds space on an ultrawide one.

```json
{"kind":"Box","name":"tools","width":"grow","gap":16,"justify":"space_between",
 "responsive":[
   {"max_width":900,"direction":"column","gap":8,"padding":12,"fill":"#222633"},
   {"min_aspect":2,"padding":[48,12]}]}
```

Combine `min_width`, `max_width`, `min_height`, `max_height`, `min_aspect` and `max_aspect`.
Every bound in a rule must match. Bounds include their endpoints. Sizes use layout units and
aspect is width divided by height. The default scope is the surface, including an individual
player's area in split screen or a world panel's virtual size.

To adapt to a sidebar, put a rule such as `{"scope":"container","max_width":320,"gap":4}` on
its child. Fixed parent dimensions are available immediately. Dimensions decided by layout use
the last measured parent rectangle and request another frame on change. Give the parent a size
independent of this child to avoid alternating between two layouts.

Matching style rules apply first, then node rules, each in array order. Later values win.
A derived style inherits the array unless it supplies its own. Interaction states apply after
responsive rules. Keep `program` on the base style.
