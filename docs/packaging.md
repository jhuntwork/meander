# Packaging meander for Mere

Status: **mapping / partially built**. Describes how meander ships as part of
Mere (musl, non-systemd, River-based). The installable artifacts now live in
the tree (`scripts/mere-session`, `dist/`); the recipe itself is blocked on a
forge home for the source (see Build).

## Principles

- meander is a **River window-management client**, not a compositor. River is a
  runtime dependency.
- **Usable without the shell.** The Material You quickshell UI is optional; a
  bare meander is a complete, launchable session on its own.
- No supervisor / no relaunch-on-crash. Live config reload (`Super+Shift+R`)
  replaces restart-based workflows.
- Installed paths only — no `$HOME` assumptions, no `zig-out`, no `/usr/local`.

## Package split (decided)

Two packages, so a bare WM never pulls the shell stack:

- **`meander`** — WM binary + `mere-session` launcher + bare session entry +
  bare default config. Depends: `river`, `wayland`, `libxkbcommon`, `dbus`,
  `foot` (default terminal, bound to Super+Return).
- **`meander-shell`** — the quickshell UI. Depends: `meander`, `quickshell`,
  `python` (`shell/helpers/*.py` IPC bridges), `glib` (`gdbus` network applet).
  Installs the QML/assets/shaders/helpers, the with-shell config, and the
  with-shell session entry.

## Install layout

`meander`:

| Path | Source in tree |
|---|---|
| `/usr/bin/meander` | `zig-out/bin/meander` |
| `/usr/bin/mere-session` | `scripts/mere-session` |
| `/usr/share/wayland-sessions/mere.desktop` | `dist/mere.desktop` |
| `/etc/meander/config.zon` | `dist/config.zon` |

`meander-shell`:

| Path | Source in tree |
|---|---|
| `/usr/share/meander/shell/` | `shell/**` |
| `/usr/share/wayland-sessions/mere-shell.desktop` | `dist/mere-shell.desktop` |
| `/etc/meander/config-shell.zon` | `dist/config-shell.zon` |

## Session launcher (`scripts/mere-session`)

The single, path-agnostic entry point (replaces `start-river` and the old
`start-river-test` launch role). Sets `XDG_CURRENT_DESKTOP`/`XDG_SESSION_TYPE`,
exports the chosen system-default config, and `exec dbus-run-session river -c
$wm`. `$1` selects the system default config; `MEANDER_BIN` overrides the
binary for uninstalled dev builds. `dbus-run-session` is always used —
notifications/portals are wanted even without the shell (decided).

## Two session entries + config selection (decided)

The shell is turned on by choosing a session, not by merging config:

- **Mere** → `mere-session` → default config `/etc/meander/config.zon` (bare:
  session audio only).
- **Mere (with shell)** → `mere-session /etc/meander/config-shell.zon` (audio +
  quickshell UI).

Config search order (in `config.zig`, decided/implemented):

1. `$XDG_CONFIG_HOME/meander/config.zon`
2. `$HOME/.config/meander/config.zon`
3. `$MEANDER_DEFAULT_CONFIG` (set by the launcher per session entry)
4. `/etc/meander/config.zon` (last resort, launcher not used)

A user's own config (1–2) always wins over the session's system default, so the
bare/with-shell choice only affects users without a personal config. A
found-but-broken file stops the search (its error is surfaced, not masked).

## greetd integration

`command` points at `/usr/bin/mere-session` (today it is
`agreety --cmd /usr/local/bin/start-river`), or a graphical greeter lists the
`wayland-sessions` entries.

## Build (recipe shape)

Lives at `recipes/desktop/meander` in the Mere recipes repo.

- **Build deps**: `zig=0.16.0`, `wayland-dev` + `wayland-protocols-dev`
  (meander also vendors its River protocol XMLs under `protocol/`),
  `libxkbcommon-dev`, `pkgconf`; runtime `river`, `wayland`, `libxkbcommon`,
  `foot`.
- **Zig package deps**: `build.zig.zon` fetches `zig-wayland` / `zig-xkbcommon`
  from codeberg. The `river` recipe (same situation) just runs `zig build` and
  builds fine, so the sandbox permits Zig's fetch — meander mirrors that. (Trade-off:
  a build-time network dependency, same as river.)
- **Source**: **BLOCKED** — meander has no forge home yet, so there is no
  `source` URL/hash. Once pushed to codeberg, the recipe is otherwise ready.

## Dev vs. shipped launch

The repo carries only the shippable launcher (`scripts/mere-session`).
Machine-local dev concerns (uninstalled `zig-out` binary, debug log) live in the
local, non-repo `/usr/local/bin/start-river`, which sets `MEANDER_BIN` and
`exec`s `mere-session` directly.

- **Shipped**: greetd → `/usr/bin/mere-session [config]` → `dbus-run-session
  river -c /usr/bin/meander`.
- **Dev**: greetd → `/usr/local/bin/start-river` (sets `MEANDER_BIN` to the
  `zig-out` build + redirects a log) → `scripts/mere-session`.

## Resolved / remaining

- Decided: package split; two session entries; `/etc` config fallback + search
  order; always-dbus.
- Built: `scripts/mere-session`, `dist/*.desktop`, `dist/config*.zon`,
  `config.zig` search path, `start-river-test` rewritten as dev wrapper.
- Remaining: the recipe (blocked on forge home); confirm Zig-dep fetch in a real
  `mere dev build`; point greetd at `mere-session` once installed.
