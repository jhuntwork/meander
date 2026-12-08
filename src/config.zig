// User configuration for meander.
//
// Loaded from $XDG_CONFIG_HOME/meander/config.zon, or
// $HOME/.config/meander/config.zon as a fallback. If neither file is
// present or the file fails to parse, the defaults below apply and the
// WM continues with sane behavior.
//
// The Config returned from load() leaks intentionally: it lives for the
// process lifetime, so allocator-tracked strings and slices remain valid
// for as long as the WM is running.

const std = @import("std");
const Io = std.Io;

pub const Modifiers = struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    super: bool = false,
};

pub const Action = union(enum) {
    /// Spawn an external command. The slice is the argv (argv[0] is the
    /// program; further entries are arguments).
    spawn: []const []const u8,
    close_window,
    exit_session,
    new_place,
    remove_place,
    enter_prev_place,
    enter_next_place,
    enter_place_number: u32,
    toggle_focus_lens,
    /// Show the focused window and its neighbour at half width each; again
    /// on the same unchanged pair restores their earlier widths.
    toggle_pair,
    /// Former name of toggle_pair, kept so existing configs still parse.
    toggle_compare_lens,
    /// Step the focused window through the width presets, wrapping around.
    cycle_width,
    /// Next smaller / larger width preset, stopping at either end.
    narrower,
    wider,
    dismiss_lens,
    focus_prev_window,
    focus_next_window,
    reorder_prev,
    reorder_next,
    move_to_prev_place,
    move_to_next_place,
    /// Re-read this config file and apply it in place (keybindings, options).
    /// Does not re-run spawn_at_startup — a reload is not a restart.
    reload_config,
};

pub const Keybinding = struct {
    /// xkbcommon keysym name (case-insensitive). Examples: "Return",
    /// "Escape", "Left", "j", "XF86AudioRaiseVolume".
    key: []const u8,
    modifiers: Modifiers = .{},
    action: Action,
};

pub const InputConfig = struct {
    /// Whether tapping a touchpad registers as a click. Applied to every
    /// detected device that reports tap support (libinput's own signal for
    /// "this is a touchpad", since there's no separate touchpad device type).
    tap_to_click: bool = true,
};

pub const LayoutConfig = struct {
    /// Pixels between adjacent windows in a place's strip.
    gap: i32 = 6,
    /// Width of the focus border, drawn only when several windows are on
    /// screen. 0 disables it.
    border_width: i32 = 2,
    /// Focus border colour as 0xRRGGBBAA.
    border_color: u32 = 0xff4f00ff,
};

pub const Config = struct {
    /// Commands to spawn once the WM is ready. Each entry is an argv
    /// array; argv[0] is the executable. Inherits the WM's environment,
    /// so WAYLAND_DISPLAY etc. are visible to the child.
    spawn_at_startup: []const []const []const u8 = &.{},

    /// Keybindings. Replacing this list replaces the entire default set;
    /// to add a key while keeping the defaults, copy the defaults into
    /// the file and add to them.
    keybindings: []const Keybinding = &default_keybindings,

    /// Input device configuration (currently: touchpad tap-to-click).
    input: InputConfig = .{},

    /// Strip layout: gaps and the focus border.
    layout: LayoutConfig = .{},
};

const default_keybindings = [_]Keybinding{
    .{ .key = "Return", .modifiers = .{ .super = true }, .action = .{ .spawn = &.{"foot"} } },
    .{ .key = "q", .modifiers = .{ .super = true }, .action = .close_window },
    .{ .key = "q", .modifiers = .{ .super = true, .shift = true }, .action = .exit_session },
    .{ .key = "n", .modifiers = .{ .super = true }, .action = .new_place },
    .{ .key = "BackSpace", .modifiers = .{ .super = true, .shift = true }, .action = .remove_place },
    .{ .key = "Up", .modifiers = .{ .super = true }, .action = .enter_prev_place },
    .{ .key = "Down", .modifiers = .{ .super = true }, .action = .enter_next_place },
    .{ .key = "Left", .modifiers = .{ .super = true }, .action = .focus_prev_window },
    .{ .key = "Right", .modifiers = .{ .super = true }, .action = .focus_next_window },
    .{ .key = "j", .modifiers = .{ .super = true }, .action = .focus_next_window },
    .{ .key = "k", .modifiers = .{ .super = true }, .action = .focus_prev_window },
    .{ .key = "f", .modifiers = .{ .super = true }, .action = .toggle_focus_lens },
    .{ .key = "c", .modifiers = .{ .super = true, .shift = true }, .action = .toggle_pair },
    .{ .key = "r", .modifiers = .{ .super = true }, .action = .cycle_width },
    .{ .key = "minus", .modifiers = .{ .super = true }, .action = .narrower },
    .{ .key = "equal", .modifiers = .{ .super = true }, .action = .wider },
    .{ .key = "r", .modifiers = .{ .super = true, .shift = true }, .action = .reload_config },
    .{ .key = "Escape", .modifiers = .{ .super = true }, .action = .dismiss_lens },
    .{ .key = "Left", .modifiers = .{ .super = true, .shift = true }, .action = .reorder_prev },
    .{ .key = "Right", .modifiers = .{ .super = true, .shift = true }, .action = .reorder_next },
    .{ .key = "Up", .modifiers = .{ .super = true, .shift = true }, .action = .move_to_prev_place },
    .{ .key = "Down", .modifiers = .{ .super = true, .shift = true }, .action = .move_to_next_place },
};

const Candidate = struct {
    env: []const u8,
    suffix: []const u8,
};

// Per-user config, highest priority: a user's own config always wins over any
// system default, regardless of which session (bare / with-shell) was chosen.
const user_candidates = [_]Candidate{
    .{ .env = "XDG_CONFIG_HOME", .suffix = "meander/config.zon" },
    .{ .env = "HOME", .suffix = ".config/meander/config.zon" },
};

// System default selected by the session launcher (mere-session). The two
// installed session entries point this at different files (bare vs. with-shell),
// so the choice is made at login without touching per-user config.
const system_default_env = "MEANDER_DEFAULT_CONFIG";

// Last-resort system default, for running meander without the launcher.
const system_default_path = "/etc/meander/config.zon";

pub const LoadOutcome = union(enum) {
    /// A config file was found and parsed successfully.
    config: Config,
    /// No config file was present at any candidate path.
    no_file,
    /// A config file was found but failed to parse.
    parse_failed,
};

/// Try one path. Returns null if the file is absent (caller falls through to
/// the next candidate); `.config`/`.parse_failed` if it exists.
fn tryLoadPath(allocator: std.mem.Allocator, io: Io, path: []const u8) ?LoadOutcome {
    const content = Io.Dir.cwd().readFileAllocOptions(
        io,
        path,
        allocator,
        .unlimited,
        .@"16",
        0,
    ) catch return null;
    // Note: content is freed by std.zon's parser arena on failure; on success
    // the parsed Config holds references into it and we intentionally leak so
    // the strings live for process lifetime.

    std.log.debug("loading config: {s}", .{path});
    const parsed = std.zon.parse.fromSliceAlloc(
        Config,
        allocator,
        content,
        null,
        .{},
    ) catch |err| {
        allocator.free(content);
        std.log.err("config parse failed at {s}: {}", .{ path, err });
        return .parse_failed;
    };
    return .{ .config = parsed };
}

/// Resolve and parse config, distinguishing "absent" from "present but broken".
/// Search order: per-user config, then the launcher-selected system default,
/// then the last-resort system default. Reload uses this to decide whether to
/// fall back to defaults (file removed) or keep the config already in effect
/// (file broken). A found-but-broken file stops the search — its error is
/// surfaced rather than masked by falling through to a system default.
pub fn find(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: std.process.Environ.Map,
) LoadOutcome {
    for (user_candidates) |c| {
        const root = environ_map.get(c.env) orelse continue;
        const path = std.fmt.allocPrint(
            allocator,
            "{s}/{s}",
            .{ root, c.suffix },
        ) catch continue;
        defer allocator.free(path);
        if (tryLoadPath(allocator, io, path)) |outcome| return outcome;
    }

    if (environ_map.get(system_default_env)) |path| {
        if (tryLoadPath(allocator, io, path)) |outcome| return outcome;
    }

    if (tryLoadPath(allocator, io, system_default_path)) |outcome| return outcome;

    std.log.debug("no config file found; using defaults", .{});
    return .no_file;
}

/// Load config for startup. Both a missing file and a parse failure fall back
/// to defaults — the WM must always come up.
pub fn load(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: std.process.Environ.Map,
) Config {
    return switch (find(allocator, io, environ_map)) {
        .config => |cfg| cfg,
        .no_file, .parse_failed => .{},
    };
}

test "configs naming the old compare action still parse" {
    const source =
        \\.{ .keybindings = .{
        \\    .{ .key = "c", .modifiers = .{ .super = true, .shift = true }, .action = .toggle_compare_lens },
        \\}, .layout = .{ .gap = 0 } }
    ;
    const parsed = try std.zon.parse.fromSliceAlloc(Config, std.testing.allocator, source, null, .{});
    defer std.zon.parse.free(std.testing.allocator, parsed);
    try std.testing.expect(parsed.keybindings[0].action == .toggle_compare_lens);
    try std.testing.expectEqual(@as(i32, 0), parsed.layout.gap);
    try std.testing.expectEqual(@as(i32, 2), parsed.layout.border_width);
}
