# IPC protocol

`meander` exposes newline-delimited JSON over one Unix stream socket:

```text
$XDG_RUNTIME_DIR/meander/$WAYLAND_DISPLAY/ipc.sock
```

The protocol is River-first but contains no Wayland proxy identifiers.
Quickshell is the first intended client, not part of the policy engine.

## State

Send:

```json
{"op":"state"}
```

The server returns one state event and closes the connection:

```json
{
  "event": "state",
  "revision": 4,
  "data": {
    "layout": {
      "area": {"x": 0, "y": 34, "width": 1920, "height": 1046},
      "gap": 6
    },
    "active_place": 1,
    "places": [
      {
        "id": 1,
        "index": 0,
        "name": "main",
        "focused_window": 2,
        "windows": [1, 2],
        "view_offset": 0,
        "active": true
      }
    ],
    "windows": [
      {
        "id": 1,
        "title": "terminal",
        "app_id": "Alacritty",
        "place": 1,
        "width": 0.5
      }
    ],
    "active_lens": null
  }
}
```

IDs are stable for the lifetime of the WM process. Array order is meaningful:
place order is vertical and each place's window order is horizontal.

`layout` and the width fields are enough to draw a place exactly as meander
projects it. `area` is the usable output area (minus layer-shell exclusive
zones). A window's `width` is a fraction of that area's width. Walking a
place's `windows` in order, window *i* starts at `x_i`, the sum of the widths
before it, in screen widths. On screen it spans
`left = round((x_i - view_offset) * (area.width + gap))` to
`round((x_i + width - view_offset) * (area.width + gap)) - gap`, relative to
`area.x`. `active_lens` (`{"kind": "focus", "window": id}` or `null`)
overrides this with one window filling the area.

## Subscribe

Send:

```json
{"op":"subscribe"}
```

The connection remains open. It receives an initial state event followed by
complete replacement snapshots whenever canonical state or window metadata
changes. Revisions increase monotonically.

Delivery is intentionally lossy under backpressure. A stalled shell cannot
block window management; because every event is a complete snapshot, the next
delivered event restores current state.

## Dispatch

Commands return:

```json
{"ok":true,"status":"accepted"}
```

Accepted means queued for the Wayland thread. A subscribed state event is the
authoritative result.

Supported commands:

```json
{"op":"dispatch","action":"create_place","name":"research"}
{"op":"dispatch","action":"rename_place","place":1,"name":"river design"}
{"op":"dispatch","action":"enter_place","place":1}
{"op":"dispatch","action":"focus_window","window":2}
{"op":"dispatch","action":"move_window","window":2,"place":1}
{"op":"dispatch","action":"reorder_window","window":2,"direction":"previous"}
{"op":"dispatch","action":"set_window_width","window":2,"width":0.5}
{"op":"dispatch","action":"cycle_window_width","window":2,"direction":"next","wrap":true}
{"op":"dispatch","action":"pair_window","window":2}
{"op":"dispatch","action":"focus_lens","window":2}
{"op":"dispatch","action":"dismiss_lens"}
{"op":"dispatch","action":"activate_app","app_id":"firefox-default"}
```

Directions are `previous` or `next`. Widths are clamped to 0.15–1.
`set_window_width` doesn't snap, so a shell that wants snapping applies it
first. `wrap` defaults to `true`. `pair_window` sets the window and its
neighbour (the next window, or the previous one for the last window) to 0.5
each. Sent again for the same unchanged pair, it restores their earlier
widths. The former `compare_lens` command has been removed.

`activate_app` is an attention request for an application, for example after
`xdg-open` hands a URL to a browser that opens a tab in an existing window.
River has no activation or urgency event, so a client cannot ask for focus
itself. Meander picks one window with that `app_id`: the focused window of
the active place, else the focused window of any place, else the first
matching window. It then focuses it, switching places if needed. An unknown
`app_id` is ignored.

## Manual probing

BusyBox `nc -f` opens a regular file rather than connecting to a Unix
stream socket, so probes use `python3` (or any tool that speaks
`AF_UNIX` directly):

```sh
socket="$XDG_RUNTIME_DIR/meander/$WAYLAND_DISPLAY/ipc.sock"
python3 - <<EOF
import json, socket
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect("$socket")
s.sendall(b'{"op":"state"}\n')
print(s.makefile("rb").readline().decode())
EOF
```

`scripts/ipc-probe` runs the full battery (state, dispatch, subscribe)
against a running session.

The protocol parser is intentionally small for the first experiment. String
escaping beyond ordinary simple names is not yet supported.
