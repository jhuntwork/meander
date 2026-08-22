# First experiment

## Claim under test

Task interruption is easier to recover from when the desktop preserves a named
place and its view independently from whichever place is currently active.

## Implemented

- Canonical places with stable IDs, names, window order, and focus.
- Typed actions as the only policy mutation API.
- Flow, focus, and compare projections.
- A stack of temporary lenses; dismissal leaves base membership and order
  unchanged.
- An intent journal.
- A River transaction adapter with separate manage and render operations.
- A minimal River protocol v5 client.

## Demonstration

`zig build run` performs this sequence:

1. Create a `river design` place.
2. Add editor, protocol, and terminal windows.
3. Enter a compare lens for editor and protocol.
4. Dismiss the lens.
5. Create and enter an `interruption` place.
6. Add an incident-log window.
7. Return to `river design`.

The final projection has the original window order and focus. The journal
records the user-level transitions rather than the emitted geometry writes.

## What this does not establish

- That naming places is low-friction in daily use.
- That lenses are better than familiar fullscreen/layout toggles.
- That process and resource membership belongs in the WM.
- That action undo has honest semantics.
- That the Rill-like flow projection is the right base view.
- That Quickshell can express the model clearly.

The next meaningful experiment needs an external control surface so the
workflow can be exercised rather than scripted.

