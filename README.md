# Meander

An experimental window manager for the [River](https://codeberg.org/river/river)
compositor.

Inspired by [rill](https://codeberg.org/lzj15/rill), with the addition of
IPC interoperability with [Quickshell](https://quickshell.outfoxxed.me/) and
durable named places that persist across sessions.

## How it works

Meander organizes your desktop around **places**, named groups of windows
that remember what you were doing. When you leave a place and come back,
your windows are where you left them, in the order you left them, with the
same one focused.

You move between places with `Super+Up` and `Super+Down`, or jump directly
with `Super+1` through `Super+9`. Create a new place with `Super+N`.
Move a window to another place with `Super+Shift+Up/Down`.

Each place is a horizontal **strip** of windows. A window is a full screen
wide until you change it: `Super+R` cycles it through ⅓, ½, ⅔ and full
width, `Super+Shift+C` shows it beside its neighbour at half width each (press
again to undo), and `Super`+drag with the left mouse button resizes it
freely, snapping near those widths. The strip scrolls only as far as it needs
to keep the focused window in view, so with every window at full width it
behaves like a carousel.

**Lenses** are temporary views that don't rearrange anything. `Super+F`
zooms in on a single window. Press `Super+Escape` and you're back to exactly
where you were.

Places persist across restarts — close your session and reopen it, and your
places, their names, and their window assignments are still there.

## Building

Requires [Zig](https://ziglang.org/) 0.16+.

```sh
zig build
```

## Running

From a River session:

```sh
river -c zig-out/bin/meander
```

Or use the example session script:

```sh
scripts/session-example
```

## Default keybindings

All bindings use `Super` and are configurable via `config.zon`:

- `Return`: launch foot
- `Q`: close the focused window
- `Shift+Q`: exit the session
- `N`: create and enter a new place
- `Left` / `Right`: focus previous or next window
- `Shift+Left` / `Shift+Right`: reorder the focused window
- `Up` / `Down`: enter the previous or next place
- `Shift+Up` / `Shift+Down`: move the focused window between places
- `1`–`9`: enter place by number
- `R`: cycle the focused window's width (⅓, ½, ⅔, full)
- `Minus` / `Equal`: narrower / wider
- `Shift+C`: pair the focused window with its neighbour at ½ each; again to undo
- Left-drag: resize the window under the pointer
- `F`: toggle focus lens (fullscreen single window)
- `Escape`: dismiss the active lens
- `Shift+R`: reload the config

## Configuration

Meander reads `$XDG_CONFIG_HOME/meander/config.zon` at startup. See
[examples/config.zon](examples/config.zon) for the full schema with defaults.

If the file is missing, meander runs with built-in defaults.

## IPC

A Unix-socket JSON protocol for shell integration. See [docs/ipc.md](docs/ipc.md).

```sh
scripts/ipc-probe    # end-to-end IPC validation
```

## Architecture

See [docs/architecture.md](docs/architecture.md) for design boundaries and
invariants.

## Status

Early experimental. Single output. Used as a daily-driver session but not yet
stable for general use.
