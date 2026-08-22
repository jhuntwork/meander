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
    "active_place": 1,
    "places": [
      {
        "id": 1,
        "index": 0,
        "name": "main",
        "focused_window": 2,
        "windows": [1, 2],
        "active": true
      }
    ],
    "windows": [
      {
        "id": 1,
        "title": "terminal",
        "app_id": "Alacritty",
        "place": 1
      }
    ],
    "active_lens": null
  }
}
```

IDs are stable for the lifetime of the WM process. Array order is meaningful:
place order is vertical and each place's window order is horizontal.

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
{"op":"dispatch","action":"focus_lens","window":2}
{"op":"dispatch","action":"compare_lens","left":1,"right":2}
{"op":"dispatch","action":"dismiss_lens"}
```

Directions are `previous` or `next`.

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
