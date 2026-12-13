# Network overlay subscription takes other recipes' hook slots (open, 2026-12-13)

Found in the Ruler, which used the same overlay pattern as Parallelism and path-visualizer.
In Parallelism it is in `parallelism_menu_patch.lua` (the `builtin.ActionDescriptor` patch
calls `overlay.subscribe()`, around line 1360) and `parallelism_overlay.lua`
(`overlay.subscribe`).

## The flaw

`overlay.subscribe()` declares `react.useState(state.version)` (plus `onEvent` and `onStep`) in
whatever recipe is running when a descriptor is built.

react keeps state and ref hooks by position within a recipe, and a slot keeps its value
whatever declares it next. Two things make that go wrong here.

1. **Branches.** A descriptor is usually built partway through an action function, and often
   in one branch only. The hooks declared there take slots that the same recipe uses for
   different hooks in its other branch.
2. **On / off (Parallelism only).** `subscribe()` returns early while the overlay is off, so
   the same recipe declares the hook on one run and not on the next. Its hooks are also inside
   a `pcall`, which can stop partway.

## How it showed in the Ruler

The construction menu's action function (`gui/construction/construction.tl`, around line 4420)
declares two hooks, then draws one of two things:

- **An item is chosen:** its own `ActionDescriptor`, where the subscription took the third
  slot.
- **Nothing is chosen** (a search in the menu clears the choice):
  `selector_react_util.makeDefaultSelectorActionIfMouse(...)()`. Its first hook, also the third
  slot, is `selectedEntityRef`, the entity ref of the game's hover tooltip.

After a search, the tooltip's ref held the Ruler's state value, and `DefaultEntityToolTip`
(`gui/main/game_tooltips.tl` line 154) failed in `api.engine.entityExists`:

```
Error decoding argument #2: The lua object can't be cast to desired type
```

The Ruler's value was a string. Parallelism's is `state.version`, a number, so there is
probably no error: the tooltip gets a wrong entity id instead. It would show as a hover tooltip
for the wrong thing, or a missing one, in the construction menu after a search with the overlay
on. Not observed; worked out from the code.

## The fix (as done in the Ruler)

Every action function runs in `builtin.ActionFn` (`gui/main/builtin.lua`:
`afnParams.fn()` inside the ActionFn recipe). Wrap `builtin.ActionFn` the same way as the
ActionDescriptor, and replace `params.fn` with a function that declares the hooks first and
then calls the original. Keep one wrapper per original function (a weak-keyed table), so its
identity stays the same from render to render.

The hooks then always take the first slots of every action's recipe, whichever branch the
action draws. Declare them every time, the overlay on or off: no early return, no `pcall` that
could stop partway. Let the `onStep` compare a key that is fixed while the overlay is off. The
ActionDescriptor patch keeps adding the lines, with no hooks.

Reference: the Ruler's `mod/content/gui/ruler/ruler_replace.script.lua` (ActionFn wrapper,
header) and `ruler_overlay.lua` (`overlay.key()`).

Parallelism patches `builtin.ActionDescriptor` as a field. An ActionFn wrapper can be a field
patch the same way, `builtin.ActionFn = function(params, ...) ... end` (see
`2026-10-24_cross-mod-compatibility.md` for chaining).
