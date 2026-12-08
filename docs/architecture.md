# Working architecture

This project is exploratory. Its purpose is to discover a desktop interaction,
not to build a generic window-manager framework.

## River's affordance

River separates reliable compositing from replaceable policy. A window manager
receives state, computes a complete desired scene, and commits changes through
ordered manage/render transactions. It may be replaced without terminating the
applications in the session.

The architecture should preserve that shape:

```text
River events ─┐
keybindings ──┼─> typed actions ─> canonical model ─> projection ─> River commit
IPC/shell ────┘                         │
                                       └─> journal and snapshots
```

## Rules

1. Protocol callbacks translate events; they do not own desktop policy.
2. Keybindings, IPC, shell gestures, and rules dispatch the same action types.
3. The canonical model contains identity, membership, order, focus, and view
   state—not River proxy objects.
4. Projection is deterministic and separately testable.
5. River writes happen only in the adapter that applies a projection during the
   legal protocol phase.
6. Projection writes are edge-triggered. A compositor manage notification with
   no queued policy change must not reassert dimensions or focus.
7. A lens is a reversible view over a place. It must not silently mutate the
   place's base ordering.
8. The journal records intent, not low-level geometry updates.

## First model

A place currently contains:

- Stable identity and name.
- Ordered window IDs.
- Focused window.
- A stack of temporary lenses.

The base view is:

- `strip`: the place's windows sit side by side, each at its own width (a
  fraction of the usable output width, 1 by default). The place keeps a
  view offset, in the same units, and the projection shows the part of the
  strip it selects. Windows wholly off screen are unplaced (hidden).
  `Super+Left`/`Super+Right` move focus, and the view scrolls only as far as
  needed to show the focused window in full. With every window at width 1
  this is the earlier carousel.

Widths live in the model and change through actions (`set_window_width`,
`cycle_window_width`, `pair_window`), so keys, pointer drags and IPC share one
path. Working in screen widths keeps the model independent of output size:
a window's slot is `width * (area + gap)` pixels and the gap comes off its
right edge, so the screen is exactly one unit wide.

Reversible lenses layer over the base:

- `focus`: the focused window fills the place.

(The `compare` lens, which showed two chosen windows side by side, was
replaced by `pair_window`. It sets two neighbours to half width in the strip
itself, and pairing the unchanged pair again restores their earlier widths.)

The experiment is whether reversible views and durable place identity are
useful, not whether the geometry is polished.

The initial spatial grammar is two-dimensional:

- horizontal movement focuses and reorders windows within a place;
- vertical movement enters places and moves windows between places.

Vertical navigation has boundaries. Moving a window beyond a boundary creates
a new adjacent place, while ordinary navigation does not. Empty places remain
in the model because place identity is independent of current window membership.

## IPC boundary

The IPC layer exposes compositor-neutral typed commands and complete canonical
state snapshots. It does not expose River proxy objects or duplicate policy in
the shell. Socket tasks enqueue commands; only the Wayland thread mutates the
model and calls River.

Quickshell is the first presentation client. It is replaceable and should treat
subscribed snapshots as authoritative rather than maintaining a second desktop
model.

## Deferred concerns

- River protocol adapter and current v5 bindings.
- Outputs and seats.
- Quickshell place surface.
- Process/resource membership.
- Persistence across WM replacement.
- Selective undo.
- Animation.
- Cross-output continuous space.

`src/river_adapter.zig` models the transaction boundary without Wayland proxy
types. Its tests enforce that:

- queued actions mutate canonical state during the manage phase;
- queued string data remains owned until that manage phase;
- dimension and focus requests are emitted as manage operations;
- close and session-exit requests are deferred to a legal manage phase;
- unchanged manage sequences emit no repeated projection requests;
- position, visibility, and stacking requests are emitted as render operations;
- render projection does not append journal entries or otherwise mutate policy.

The next layer translates those operations to actual River protocol requests.
