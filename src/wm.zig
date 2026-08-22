const std = @import("std");
const mere = @import("mere_core");
const core = mere.core;
const ipc = mere.ipc;
const bridge = mere.river_adapter;
const persist = mere.persist;
const config_mod = @import("config.zig");

const wayland = @import("wayland");
const river = wayland.client.river;
const xkb = @import("xkbcommon");
const Keysym = xkb.Keysym;

/// Runtime gate for debug-level logging. Debug messages are compiled in (see
/// `std_options.log_level`) but suppressed unless `MEANDER_DEBUG` is set in the
/// environment — so verbose per-cycle/per-event tracing can be turned on
/// without a rebuild, and stays off (and silent) by default.
var debug_logging: bool = false;

pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = logFn,
};

fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (level == .debug and !debug_logging) return;
    std.log.defaultLog(level, scope, format, args);
}

const LiveWindow = struct {
    handle: bridge.WindowHandle,
    window: *river.WindowV1,
    node: *river.NodeV1,
    title: ?[]u8 = null,
    app_id: ?[]u8 = null,
    // Stable, never-reused identifier from river_window_v1.identifier. Unlike
    // the internal WindowId this survives a WM restart, so it is the key used
    // to re-home a window into its saved place (see persist.zig).
    identifier: ?[]u8 = null,

    fn deinit(self: *LiveWindow, allocator: std.mem.Allocator) void {
        if (self.title) |title| allocator.free(title);
        if (self.app_id) |app_id| allocator.free(app_id);
        if (self.identifier) |identifier| allocator.free(identifier);
        self.node.destroy();
        self.window.destroy();
    }
};

const StoredBinding = struct {
    object: *river.XkbBindingV1,
    action: config_mod.Action,
};

/// Where a restored window (matched by stable identifier) should be placed
/// when the compositor re-announces it after a WM restart.
const RestoreTarget = struct {
    place: core.PlaceId,
    index: usize,
    focused: bool,
};

const EventSource = enum {
    none,
    window_manager,
    window,
    output,
    seat,
    binding,
};

/// Keyboard-focus ownership between normal windows and layer-shell surfaces.
/// While a layer surface holds focus (an interactive panel like a launcher or
/// the overview), the WM must not assert window focus during a manage cycle.
const LayerFocus = enum {
    none,
    exclusive,
    non_exclusive,
};

const State = struct {
    allocator: std.mem.Allocator,
    registry: *wayland.client.wl.Registry,
    river_wm: ?*river.WindowManagerV1 = null,
    xkb_bindings: ?*river.XkbBindingsV1 = null,
    seat: ?*river.SeatV1 = null,
    layer_shell: ?*river.LayerShellV1 = null,
    layer_shell_output: ?*river.LayerShellOutputV1 = null,
    layer_shell_seat: ?*river.LayerShellSeatV1 = null,
    layer_shell_default_pending: bool = false,
    input_manager: ?*river.InputManagerV1 = null,
    libinput_config: ?*river.LibinputConfigV1 = null,
    // Devices that reported tap support, so a config reload can re-apply
    // tap_to_click without needing the compositor to re-announce them.
    tap_capable_devices: std.ArrayList(*river.LibinputDeviceV1) = .empty,
    model: core.Model,
    adapter: bridge.Adapter,
    windows: std.ArrayList(LiveWindow) = .empty,
    stored_bindings: std.ArrayList(StoredBinding) = .empty,
    next_handle: bridge.WindowHandle = 1,
    next_window_id: core.WindowId = 1,
    output: core.Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 },
    // The compositor output object, needed to grant fullscreen requests.
    // Mere is single-output today; this holds the most recently announced one.
    output_obj: ?*river.OutputV1 = null,
    bindings_enabled: bool = false,
    running: bool = true,
    next_place_num: u32 = 2,
    event_source: EventSource = .none,
    event_name: []const u8 = "startup",
    manage_sequence: u64 = 0,
    ipc_server: ?*ipc.Server = null,
    ipc_revision: u64 = 0,
    config: config_mod.Config = .{},
    startup_spawned: bool = false,
    // Set by the reload keybinding; the actual reload runs at the top of the
    // event loop, not inside the binding's event callback, so we never destroy
    // the pressed binding's proxy mid-dispatch.
    reload_pending: bool = false,
    layer_focus: LayerFocus = .none,
    io: std.Io = undefined,
    // Held so a config reload can re-resolve the config path. Lives for the
    // process lifetime (owned by std.process.Init).
    environ_map: ?*std.process.Environ.Map = null,
    state_path: ?[]u8 = null,
    restore_plan: std.StringHashMapUnmanaged(RestoreTarget) = .empty,

    fn init(allocator: std.mem.Allocator, registry: *wayland.client.wl.Registry) !State {
        // Places are populated after construction by initPlaces(), which either
        // restores a saved layout or creates the default "main" place.
        return .{
            .allocator = allocator,
            .registry = registry,
            .model = core.Model.init(allocator),
            .adapter = bridge.Adapter.init(allocator, undefined),
        };
    }

    fn finishInit(self: *State) void {
        self.adapter.model = &self.model;
    }

    fn deinit(self: *State) void {
        for (self.stored_bindings.items) |b| b.object.destroy();
        self.stored_bindings.deinit(self.allocator);
        self.tap_capable_devices.deinit(self.allocator);
        for (self.windows.items) |*live| live.deinit(self.allocator);
        self.windows.deinit(self.allocator);
        var keys = self.restore_plan.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.restore_plan.deinit(self.allocator);
        if (self.state_path) |path| self.allocator.free(path);
        self.adapter.deinit();
        self.model.deinit();
        self.registry.destroy();
    }

    fn saveState(self: *State) void {
        const path = self.state_path orelse return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var places: std.ArrayList(mere.persist.SavedPlace) = .empty;
        for (self.model.places.items) |place| {
            var idents: std.ArrayList([]const u8) = .empty;
            for (place.windows.items) |wid| {
                const ident = self.identifierForWindowId(wid) orelse continue;
                idents.append(a, ident) catch return;
            }
            const focused = if (place.focused) |fid| self.identifierForWindowId(fid) else null;
            places.append(a, .{
                .name = place.name,
                .focused = focused,
                .windows = idents.items,
            }) catch return;
        }
        const active = if (self.model.active_place) |ap| self.placeIndex(ap) else null;
        const bytes = mere.persist.encode(a, .{ .active = active, .places = places.items }) catch |err| {
            std.log.err("encode saved state: {}", .{err});
            return;
        };
        mere.persist.writeFile(self.io, path, bytes) catch |err|
            std.log.err("write saved state {s}: {}", .{ path, err });
    }

    fn identifierForWindowId(self: *State, id: core.WindowId) ?[]const u8 {
        for (self.windows.items) |live| {
            const live_id = windowIdForHandle(self, live.handle) orelse continue;
            if (live_id == id) return live.identifier;
        }
        return null;
    }

    fn placeIndex(self: *State, id: core.PlaceId) ?usize {
        for (self.model.places.items, 0..) |place, idx| {
            if (place.id == id) return idx;
        }
        return null;
    }

    fn liveByHandle(self: *State, handle: bridge.WindowHandle) ?*LiveWindow {
        for (self.windows.items) |*live| {
            if (live.handle == handle) return live;
        }
        return null;
    }

    fn liveByWindow(self: *State, window: *river.WindowV1) ?*LiveWindow {
        for (self.windows.items) |*live| {
            if (live.window == window) return live;
        }
        return null;
    }

    fn removeWindow(self: *State, window: *river.WindowV1) void {
        for (self.windows.items, 0..) |live, idx| {
            if (live.window != window) continue;
            self.adapter.closeWindow(live.handle) catch |err|
                std.log.err("queue close: {}", .{err});
            var removed = self.windows.orderedRemove(idx);
            removed.deinit(self.allocator);
            return;
        }
    }

    fn noteEvent(self: *State, source: EventSource, name: []const u8) void {
        self.event_source = source;
        self.event_name = name;
    }

    fn publishIpcState(self: *State) void {
        const server = self.ipc_server orelse return;
        self.ipc_revision += 1;
        server.publish(&self.model, self.ipc_revision) catch |err|
            std.log.err("publish IPC state: {}", .{err});
    }
};

pub fn main(init: std.process.Init) !void {
    debug_logging = init.environ_map.*.get("MEANDER_DEBUG") != null;
    std.log.info("meander starting", .{});
    reapChildrenAutomatically();
    const display = try wayland.client.wl.Display.connect(null);
    defer display.disconnect();
    std.log.debug("connected to wayland display", .{});

    const registry = try display.getRegistry();
    var state = try State.init(init.gpa, registry);
    state.finishInit();
    state.config = config_mod.load(init.gpa, init.io, init.environ_map.*);
    defer state.deinit();

    state.io = init.io;
    state.environ_map = init.environ_map;
    state.state_path = statePath(init.gpa, init.environ_map.*);
    initPlaces(&state);

    var ipc_server = ipc.Server.init(init.gpa, init.environ_map) catch |err| {
        std.log.err("initialize IPC: {}", .{err});
        return err;
    };
    defer ipc_server.deinit();
    state.ipc_server = &ipc_server;

    registry.setListener(*State, registryListener, &state);
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

    const river_wm = state.river_wm orelse {
        std.log.err("river_window_manager_v1 not advertised", .{});
        return error.MissingRiverWindowManager;
    };
    std.log.debug("bound river_window_manager_v1", .{});
    river_wm.setListener(*State, windowManagerListener, &state);

    var pipe_fds: [2]i32 = undefined;
    const pipe_flags: std.os.linux.O = .{ .NONBLOCK = true, .CLOEXEC = true };
    const pipe_result = std.os.linux.pipe2(&pipe_fds, pipe_flags);
    if (pipe_result != 0) return error.WakePipeFailed;
    defer _ = std.os.linux.close(pipe_fds[0]);
    defer _ = std.os.linux.close(pipe_fds[1]);
    ipc_server.wake_write_fd = pipe_fds[1];

    state.publishIpcState();
    var ipc_future = init.io.concurrent(ipc.worker, .{ init.io, &ipc_server }) catch |err| future: {
        std.log.err("start IPC: {}", .{err});
        break :future null;
    };
    defer {
        if (ipc_future) |*future| future.cancel(init.io) catch {};
    }

    const wayland_fd = display.getFd();
    while (state.running) {
        if (display.dispatchPending() != .SUCCESS) break;
        if (state.reload_pending) {
            state.reload_pending = false;
            reloadConfig(&state);
        }
        while (!display.prepareRead()) {
            if (display.dispatchPending() != .SUCCESS) return;
        }
        if (display.flush() != .SUCCESS) {
            display.cancelRead();
            break;
        }

        var poll_fds = [_]std.posix.pollfd{
            .{ .fd = wayland_fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = pipe_fds[0], .events = std.posix.POLL.IN, .revents = 0 },
        };
        const ready = std.posix.poll(&poll_fds, -1) catch |err| {
            display.cancelRead();
            std.log.err("poll: {}", .{err});
            break;
        };
        if (ready == 0) {
            display.cancelRead();
            continue;
        }

        if (poll_fds[1].revents & std.posix.POLL.IN != 0) {
            drainWakePipe(pipe_fds[0]);
            processIpcCommands(&state);
            river_wm.manageDirty();
        }

        if (poll_fds[0].revents & std.posix.POLL.IN != 0) {
            if (display.readEvents() != .SUCCESS) break;
        } else {
            display.cancelRead();
        }
    }
    std.log.debug("dispatch loop exited", .{});
}

fn drainWakePipe(fd: i32) void {
    var buffer: [64]u8 = undefined;
    while (true) {
        const count = std.posix.read(fd, &buffer) catch break;
        if (count == 0) break;
    }
}

fn statePath(allocator: std.mem.Allocator, env: std.process.Environ.Map) ?[]u8 {
    // Namespaced by WAYLAND_DISPLAY (like the IPC socket) so a nested test
    // session doesn't clobber a real session's saved layout. The display name
    // is stable across a supervisor restart of the same River session, so
    // restore still works there.
    const display = env.get("WAYLAND_DISPLAY") orelse "default";
    if (env.get("XDG_STATE_HOME")) |base|
        return std.fmt.allocPrint(allocator, "{s}/meander/{s}/places.json", .{ base, display }) catch null;
    if (env.get("HOME")) |home|
        return std.fmt.allocPrint(allocator, "{s}/.local/state/meander/{s}/places.json", .{ home, display }) catch null;
    return null;
}

/// Populate the model's places at startup: restore a saved layout if one
/// exists, otherwise create the default "main" place.
fn initPlaces(state: *State) void {
    if (restoreState(state)) {
        std.log.info("restored {d} place(s) from saved state", .{state.model.places.items.len});
        return;
    }
    state.model.apply(.{ .create_place = "main" }) catch |err|
        std.log.err("create default place: {}", .{err});
}

/// Recreate places from the on-disk snapshot and build the identifier ->
/// place restore plan used to re-home windows as the compositor announces
/// them. Returns true if at least one place was restored.
fn restoreState(state: *State) bool {
    const path = state.state_path orelse return false;
    const bytes = (persist.readFile(state.io, state.allocator, path) catch |err| {
        std.log.err("read saved state: {}", .{err});
        return false;
    }) orelse return false;
    defer state.allocator.free(bytes);

    var parsed = persist.decode(state.allocator, bytes) catch |err| {
        std.log.err("parse saved state: {}", .{err});
        return false;
    };
    defer parsed.deinit();

    const snap = parsed.value;
    if (snap.version != persist.current_version or snap.places.len == 0) return false;

    // Suppress open_window focus-steal until the saved layout is rebuilt (or a
    // new, unsaved window shows up / the user acts — see restoreWindowPlacement
    // and handleBinding).
    state.model.restoring = true;

    var place_ids: std.ArrayList(core.PlaceId) = .empty;
    defer place_ids.deinit(state.allocator);
    for (snap.places) |sp| {
        const id = state.model.next_place_id;
        state.model.apply(.{ .create_place = sp.name }) catch |err| {
            std.log.err("restore place '{s}': {}", .{ sp.name, err });
            continue;
        };
        place_ids.append(state.allocator, id) catch {};
        for (sp.windows, 0..) |ident, widx| {
            const key = state.allocator.dupe(u8, ident) catch continue;
            const focused = if (sp.focused) |f| std.mem.eql(u8, f, ident) else false;
            state.restore_plan.put(state.allocator, key, .{ .place = id, .index = widx, .focused = focused }) catch
                state.allocator.free(key);
        }
    }
    if (snap.active) |idx| {
        if (idx < place_ids.items.len)
            state.model.apply(.{ .enter_place = place_ids.items[idx] }) catch {};
    }
    return state.model.places.items.len > 0;
}

/// Re-home a freshly announced window into its saved place, if its stable
/// identifier was recorded in a previous session. Called once the identifier
/// event arrives. The move is queued after the window's open_window action
/// and is a no-op if the window already sits in the right place.
fn restoreWindowPlacement(state: *State, live: *LiveWindow) void {
    const ident = live.identifier orelse return;
    const target = state.restore_plan.get(ident) orelse {
        // Not a saved window — the restore era is over; resume normal focus.
        state.model.restoring = false;
        return;
    };
    const id = windowIdForHandle(state, live.handle) orelse return;
    // restore_window re-homes at the saved index and (only if focused) sets the
    // place's focus, so saved order and focus are reproduced exactly.
    state.adapter.queue(.{ .restore_window = .{
        .window = id,
        .place = target.place,
        .index = target.index,
        .focused = target.focused,
    } }) catch return;
    if (state.river_wm) |wm| wm.manageDirty();
}

fn processIpcCommands(state: *State) void {
    const server = state.ipc_server orelse return;
    var commands = server.drainCommands();
    defer {
        for (commands.items) |command| command.deinit(state.allocator);
        commands.deinit(state.allocator);
    }

    for (commands.items) |command| {
        if (command == .exit_session) {
            std.log.debug("ipc: exit_session", .{});
            state.adapter.requestExit();
            continue;
        }
        const action: core.Action = switch (command) {
            .create_place => |name| .{ .create_place = name },
            .rename_place => |args| .{ .rename_place = .{
                .place = args.place,
                .name = args.name,
            } },
            .enter_place => |place| .{ .enter_place = place },
            .remove_place => |place| .{ .remove_place = place },
            .focus_window => |window| .{ .focus_window = window },
            .move_window => |args| .{ .move_window = .{
                .window = args.window,
                .place = args.place,
            } },
            .reorder_window => |args| .{ .reorder_window = .{
                .window = args.window,
                .direction = args.direction,
            } },
            .focus_lens => |window| .{ .enter_lens = .{ .focus = window } },
            .compare_lens => |args| .{ .enter_lens = .{ .compare = .{
                .left = args.left,
                .right = args.right,
            } } },
            .dismiss_lens => .dismiss_lens,
            .exit_session => unreachable, // handled above
        };
        state.adapter.queue(action) catch |err|
            std.log.err("queue IPC action: {}", .{err});
    }
}

fn riverMods(m: config_mod.Modifiers) river.SeatV1.Modifiers {
    return .{
        .shift = m.shift,
        .ctrl = m.ctrl,
        .mod1 = m.alt,
        .mod4 = m.super,
    };
}

fn setupBindings(state: *State) void {
    const xkb_bind = state.xkb_bindings orelse return;
    const seat = state.seat orelse return;

    for (state.config.keybindings) |kb| {
        const key_z = state.allocator.dupeZ(u8, kb.key) catch |err| {
            std.log.err("dup key name '{s}': {}", .{ kb.key, err });
            continue;
        };
        defer state.allocator.free(key_z);
        const keysym = Keysym.fromName(key_z, .case_insensitive);
        if (keysym == .NoSymbol) {
            std.log.warn("unknown keysym '{s}', skipping", .{kb.key});
            continue;
        }
        const mods = riverMods(kb.modifiers);
        const binding = xkb_bind.getXkbBinding(seat, @intFromEnum(keysym), mods) catch |err| {
            std.log.err("create binding for '{s}': {}", .{ kb.key, err });
            continue;
        };
        binding.setListener(*State, bindingListener, state);
        state.stored_bindings.append(state.allocator, .{
            .object = binding,
            .action = kb.action,
        }) catch |err| {
            std.log.err("store binding: {}", .{err});
            binding.destroy();
        };
    }
    std.log.debug("keybindings created ({d})", .{state.stored_bindings.items.len});
}

/// Re-read the config file and apply it in place. Keybindings are rebuilt;
/// spawn_at_startup is deliberately NOT re-run (a reload is not a restart, and
/// the startup programs are already running). A broken config is ignored so a
/// half-saved file can never take down the session.
fn reloadConfig(state: *State) void {
    std.log.debug("binding: reload config", .{});
    const environ = state.environ_map orelse {
        std.log.err("reload: environ unavailable", .{});
        return;
    };
    switch (config_mod.find(state.allocator, state.io, environ.*)) {
        .config => |cfg| state.config = cfg,
        .no_file => state.config = .{}, // file removed -> revert to defaults
        .parse_failed => {
            std.log.err("reload: config did not parse; keeping current", .{});
            return;
        },
    }
    rebuildBindings(state);
    reapplyTapToClick(state);
    std.log.info("config reloaded", .{});
}

/// Tear down the live keybindings and recreate them from the current config.
/// The new bindings are enabled by the next manage cycle (requested here).
fn rebuildBindings(state: *State) void {
    for (state.stored_bindings.items) |b| b.object.destroy();
    state.stored_bindings.clearRetainingCapacity();
    state.bindings_enabled = false;
    setupBindings(state);
    if (state.river_wm) |wm| wm.manageDirty();
}

fn bindingListener(binding: *river.XkbBindingV1, event: river.XkbBindingV1.Event, state: *State) void {
    state.noteEvent(.binding, @tagName(event));
    switch (event) {
        .pressed => {
            for (state.stored_bindings.items) |b| {
                if (b.object == binding) {
                    handleBinding(state, b.action);
                    return;
                }
            }
        },
        else => {},
    }
}

fn handleBinding(state: *State, action: config_mod.Action) void {
    state.model.restoring = false; // a user action ends the restore era
    switch (action) {
        .spawn => |argv| {
            if (argv.len > 0) {
                std.log.debug("binding: spawn {s}", .{argv[0]});
                spawnProcess(argv);
            }
        },
        .close_window => {
            std.log.debug("binding: close window", .{});
            const place = state.model.activePlace() orelse return;
            const focused = place.focused orelse return;
            for (state.adapter.windows.items) |w| {
                if (w.id == focused) {
                    state.adapter.requestClose(w.handle) catch |err|
                        std.log.err("queue close request: {}", .{err});
                    return;
                }
            }
        },
        .exit_session => {
            std.log.debug("binding: exit", .{});
            state.adapter.requestExit();
        },
        .reload_config => {
            // Defer: this runs inside the reload binding's own .pressed
            // callback, and the reload destroys that binding's proxy.
            std.log.debug("binding: reload requested", .{});
            state.reload_pending = true;
        },
        .new_place => {
            var buf: [32]u8 = undefined;
            const name = std.fmt.bufPrint(&buf, "place-{d}", .{state.next_place_num}) catch return;
            state.next_place_num += 1;
            std.log.debug("binding: new place \"{s}\"", .{name});
            state.adapter.queue(.{ .create_place = name }) catch return;
            const id = state.model.next_place_id;
            state.adapter.queue(.{ .enter_place = id }) catch return;
        },
        .remove_place => {
            const active = state.model.active_place orelse return;
            std.log.debug("binding: remove place {d}", .{active});
            state.adapter.queue(.{ .remove_place = active }) catch return;
        },
        .enter_prev_place => {
            std.log.debug("binding: prev place", .{});
            state.adapter.queue(.{ .enter_adjacent_place = .previous }) catch return;
        },
        .enter_next_place => {
            std.log.debug("binding: next place", .{});
            state.adapter.queue(.{ .enter_adjacent_place = .next }) catch return;
        },
        .enter_place_number => |num| {
            const index = num - 1;
            if (index < state.model.places.items.len) {
                const place_id = state.model.places.items[index].id;
                if (state.model.active_place != place_id) {
                    std.log.debug("binding: enter place {d}", .{num});
                    state.adapter.queue(.{ .enter_place = place_id }) catch return;
                }
            }
        },
        .toggle_focus_lens => {
            const current = state.model.activeLens();
            if (current != null and current.? == .focus) {
                std.log.debug("binding: dismiss focus lens", .{});
                state.adapter.queue(.dismiss_lens) catch return;
                return;
            }
            if (current != null) {
                state.adapter.queue(.dismiss_lens) catch return;
            }
            const place = state.model.activePlace() orelse return;
            const focused = place.focused orelse return;
            std.log.debug("binding: focus lens", .{});
            state.adapter.queue(.{ .enter_lens = .{ .focus = focused } }) catch return;
        },
        .toggle_compare_lens => {
            const current = state.model.activeLens();
            if (current != null and current.? == .compare) {
                std.log.debug("binding: dismiss compare lens", .{});
                state.adapter.queue(.dismiss_lens) catch return;
                return;
            }
            if (current != null) {
                state.adapter.queue(.dismiss_lens) catch return;
            }
            const place = state.model.activePlace() orelse return;
            if (place.windows.items.len < 2) return;
            const focused = place.focused orelse return;
            // Compare focused with the next window in order
            const idx = for (place.windows.items, 0..) |id, i| {
                if (id == focused) break i;
            } else return;
            const other_idx = if (idx + 1 < place.windows.items.len) idx + 1 else 0;
            const other = place.windows.items[other_idx];
            std.log.debug("binding: compare lens", .{});
            state.adapter.queue(.{ .enter_lens = .{ .compare = .{ .left = focused, .right = other } } }) catch return;
        },
        .dismiss_lens => {
            if (state.model.activeLens() == null) return;
            std.log.debug("binding: dismiss lens", .{});
            state.adapter.queue(.dismiss_lens) catch return;
        },
        .focus_next_window => {
            if (shiftComparePair(state, .next)) return;
            const place = state.model.activePlace() orelse return;
            if (place.windows.items.len < 2) return;
            const focused = place.focused orelse return;
            const idx = for (place.windows.items, 0..) |id, i| {
                if (id == focused) break i;
            } else return;
            const next = if (idx + 1 < place.windows.items.len) place.windows.items[idx + 1] else place.windows.items[0];
            state.adapter.queue(.{ .focus_window = next }) catch return;
        },
        .focus_prev_window => {
            if (shiftComparePair(state, .previous)) return;
            const place = state.model.activePlace() orelse return;
            if (place.windows.items.len < 2) return;
            const focused = place.focused orelse return;
            const idx = for (place.windows.items, 0..) |id, i| {
                if (id == focused) break i;
            } else return;
            const prev = if (idx == 0) place.windows.items[place.windows.items.len - 1] else place.windows.items[idx - 1];
            state.adapter.queue(.{ .focus_window = prev }) catch return;
        },
        .reorder_next => {
            if (swapComparePair(state)) return;
            const place = state.model.activePlace() orelse return;
            const focused = place.focused orelse return;
            std.log.debug("binding: reorder window right", .{});
            state.adapter.queue(.{ .reorder_window = .{
                .window = focused,
                .direction = .next,
            } }) catch return;
        },
        .reorder_prev => {
            if (swapComparePair(state)) return;
            const place = state.model.activePlace() orelse return;
            const focused = place.focused orelse return;
            std.log.debug("binding: reorder window left", .{});
            state.adapter.queue(.{ .reorder_window = .{
                .window = focused,
                .direction = .previous,
            } }) catch return;
        },
        .move_to_next_place => {
            const place = state.model.activePlace() orelse return;
            const focused = place.focused orelse return;
            std.log.debug("binding: move window to next place", .{});
            queueAdjacentMove(state, focused, .next);
        },
        .move_to_prev_place => {
            const place = state.model.activePlace() orelse return;
            const focused = place.focused orelse return;
            std.log.debug("binding: move window to prev place", .{});
            queueAdjacentMove(state, focused, .previous);
        },
    }
}

/// While the compare lens is active, carousel navigation (focus_next_window /
/// focus_prev_window) slides the compared pair as a unit through the place's
/// window order, rather than moving `place.focused` to a window outside the
/// pair — the projection only ever renders lens.left/lens.right, so the plain
/// full-list cycle left the screen unchanged while focus silently landed on
/// a window that wasn't shown. Returns true if it handled the navigation
/// (caller should skip the normal cycle), false if no compare lens is active.
fn shiftComparePair(state: *State, direction: core.Direction) bool {
    const lens = state.model.activeLens() orelse return false;
    const pair = switch (lens) {
        .compare => |pair| pair,
        else => return false,
    };
    const place = state.model.activePlace() orelse return false;
    const len = place.windows.items.len;
    if (len < 2) return false;
    const left_idx = for (place.windows.items, 0..) |id, i| {
        if (id == pair.left) break i;
    } else return false;
    const new_left_idx = switch (direction) {
        .next => (left_idx + 1) % len,
        .previous => (left_idx + len - 1) % len,
    };
    const new_right_idx = (new_left_idx + 1) % len;
    const new_left = place.windows.items[new_left_idx];
    const new_right = place.windows.items[new_right_idx];
    state.adapter.queue(.dismiss_lens) catch return true;
    state.adapter.queue(.{ .enter_lens = .{ .compare = .{ .left = new_left, .right = new_right } } }) catch return true;
    state.adapter.queue(.{ .focus_window = new_left }) catch return true;
    return true;
}

/// While the compare lens is active, reorder_next/reorder_prev swap which
/// side each compared window is on — with only the pinned pair visible,
/// swapping sides is the only reorder that can show up on screen at all.
/// Both directions collapse to the same operation: there's only one
/// non-trivial permutation of two items. Returns true if handled.
fn swapComparePair(state: *State) bool {
    const lens = state.model.activeLens() orelse return false;
    const pair = switch (lens) {
        .compare => |pair| pair,
        else => return false,
    };
    state.adapter.queue(.dismiss_lens) catch return true;
    state.adapter.queue(.{ .enter_lens = .{ .compare = .{ .left = pair.right, .right = pair.left } } }) catch return true;
    return true;
}

fn queueAdjacentMove(state: *State, window: core.WindowId, direction: core.Direction) void {
    var name_buf: [32]u8 = undefined;
    const active = state.model.active_place orelse return;
    const needs_place = state.model.adjacentPlaceId(active, direction) == null;
    const name = if (needs_place)
        std.fmt.bufPrint(&name_buf, "place-{d}", .{state.next_place_num}) catch return
    else
        "";

    state.adapter.queue(.{ .move_window_to_adjacent_place = .{
        .window = window,
        .direction = direction,
        .new_place_name = name,
    } }) catch return;
    if (needs_place) state.next_place_num += 1;
}

extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

/// Ask the kernel to reap our children so exited spawned processes don't
/// linger as zombies for the WM's lifetime. Setting SIGCHLD to SIG_IGN with
/// SA_NOCLDWAIT means children are cleaned up automatically; the WM never
/// waits on them itself.
fn reapChildrenAutomatically() void {
    const act = std.posix.Sigaction{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = std.os.linux.SA.NOCLDWAIT,
    };
    std.posix.sigaction(std.posix.SIG.CHLD, &act, null);
}

/// Close every inherited file descriptor above stdio in a freshly forked
/// child. The WM's Wayland connection, IPC listener, epoll, and wake pipe
/// must not leak into spawned apps; they open their own Wayland connection
/// via WAYLAND_DISPLAY. stdio (0,1,2) is kept so child output reaches the
/// WM log. Best effort: on kernels without close_range this is a no-op.
fn closeInheritedFds() void {
    _ = std.os.linux.syscall3(.close_range, 3, std.math.maxInt(u32), 0);
}

fn spawnProcess(argv: []const []const u8) void {
    if (argv.len == 0 or argv.len >= 16) {
        std.log.err("invalid process argument count", .{});
        return;
    }

    const state_allocator = std.heap.page_allocator;
    var owned: [15]?[:0]u8 = .{null} ** 15;
    defer {
        for (&owned) |*arg| {
            if (arg.*) |value| state_allocator.free(value);
        }
    }

    for (argv, 0..) |arg, i| {
        owned[i] = state_allocator.dupeZ(u8, arg) catch |err| {
            std.log.err("prepare process argument: {}", .{err});
            return;
        };
    }

    const linux = std.os.linux;
    const rc = linux.fork();
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        else => |err| {
            std.log.err("fork: {}", .{err});
            return;
        },
    }
    const pid: std.posix.pid_t = @intCast(rc);
    if (pid == 0) {
        closeInheritedFds();
        var argv_buf: [16]?[*:0]const u8 = .{null} ** 16;
        for (owned, 0..) |arg, i| {
            argv_buf[i] = if (arg) |value| value.ptr else null;
        }
        _ = execvp(owned[0].?.ptr, @ptrCast(&argv_buf));
        linux.exit(1);
    }
}

fn registryListener(
    registry: *wayland.client.wl.Registry,
    event: wayland.client.wl.Registry.Event,
    state: *State,
) void {
    state.noteEvent(.window_manager, @tagName(event));
    switch (event) {
        .global => |global| {
            const interface = std.mem.span(global.interface);
            if (std.mem.eql(u8, interface, "river_window_manager_v1")) {
                state.river_wm = registry.bind(global.name, river.WindowManagerV1, 5) catch null;
            } else if (std.mem.eql(u8, interface, "river_xkb_bindings_v1")) {
                state.xkb_bindings = registry.bind(global.name, river.XkbBindingsV1, 2) catch null;
            } else if (std.mem.eql(u8, interface, "river_layer_shell_v1")) {
                state.layer_shell = registry.bind(global.name, river.LayerShellV1, 1) catch null;
            } else if (std.mem.eql(u8, interface, "river_input_manager_v1")) {
                state.input_manager = registry.bind(global.name, river.InputManagerV1, 2) catch null;
            } else if (std.mem.eql(u8, interface, "river_libinput_config_v1")) {
                state.libinput_config = registry.bind(global.name, river.LibinputConfigV1, 2) catch null;
                if (state.libinput_config) |lc| lc.setListener(*State, libinputConfigListener, state);
            }
        },
        .global_remove => {},
    }
}

fn windowManagerListener(
    river_wm: *river.WindowManagerV1,
    event: river.WindowManagerV1.Event,
    state: *State,
) void {
    switch (event) {
        .unavailable => {
            state.noteEvent(.window_manager, "unavailable");
            std.log.err("another River window manager is active; exiting", .{});
            // Exit rather than idle with no role, so the session supervisor
            // can decide whether to relaunch or fall back.
            state.running = false;
        },
        .window => |data| {
            state.noteEvent(.window_manager, "window");
            std.log.debug("window event: handle={d}", .{state.next_handle});
            addWindow(state, data.id);
        },
        .output => |data| {
            state.noteEvent(.window_manager, "output");
            std.log.debug("output announced", .{});
            state.output_obj = data.id;
            data.id.setListener(*State, outputListener, state);
            if (state.layer_shell) |ls| {
                if (state.layer_shell_output == null) {
                    if (ls.getOutput(data.id)) |lso| {
                        lso.setListener(*State, layerShellOutputListener, state);
                        state.layer_shell_output = lso;
                        state.layer_shell_default_pending = true;
                        std.log.debug("layer-shell output acquired", .{});
                    } else |err| std.log.err("layer-shell get_output: {}", .{err});
                }
            }
        },
        .seat => |data| {
            state.noteEvent(.window_manager, "seat");
            std.log.debug("seat announced", .{});
            state.seat = data.id;
            data.id.setListener(*State, seatListener, state);
            if (state.layer_shell) |ls| {
                if (state.layer_shell_seat == null) {
                    if (ls.getSeat(data.id)) |lss| {
                        lss.setListener(*State, layerShellSeatListener, state);
                        state.layer_shell_seat = lss;
                        std.log.debug("layer-shell seat acquired", .{});
                    } else |err| std.log.err("layer-shell get_seat: {}", .{err});
                }
            }
            setupBindings(state);
        },
        .manage_start => {
            state.manage_sequence += 1;
            const journal_before = state.model.journal.items.len;
            if (!state.bindings_enabled) {
                for (state.stored_bindings.items) |b| b.object.enable();
                state.bindings_enabled = true;
                std.log.debug("keybindings enabled", .{});
            }
            if (!state.startup_spawned) {
                for (state.config.spawn_at_startup) |argv| {
                    if (argv.len == 0) continue;
                    std.log.debug("startup spawn: {s}", .{argv[0]});
                    spawnProcess(argv);
                }
                state.startup_spawned = true;
            }
            if (state.layer_shell_default_pending) {
                if (state.layer_shell_output) |lso| {
                    lso.setDefault();
                    state.layer_shell_default_pending = false;
                    std.log.debug("layer-shell default output set", .{});
                }
            }
            const trigger_source = state.event_source;
            const trigger_name = state.event_name;
            const op_count = applyManage(state) catch |err| failed: {
                std.log.err("manage: {}", .{err});
                break :failed 0;
            };
            const metadata_changed = syncWindowMetadata(state);
            const journal_changed = state.model.journal.items.len != journal_before;
            // Only log cycles that actually did something. River volunteers a
            // manage cycle on every pointer motion (trigger=seat.pointer_position,
            // ops=0, no state change); logging those produced tens of MB/s and
            // once filled the disk. No-op cycles are now silent.
            if (op_count > 0 or journal_changed or metadata_changed) {
                std.log.debug(
                    "manage #{d}: trigger={s}.{s} windows={d} ops={d}",
                    .{
                        state.manage_sequence,
                        @tagName(trigger_source),
                        trigger_name,
                        state.windows.items.len,
                        op_count,
                    },
                );
            }
            state.noteEvent(.none, "none");
            if (journal_changed or metadata_changed) state.publishIpcState();
            if (journal_changed) state.saveState();
            river_wm.manageFinish();
        },
        .render_start => {
            state.noteEvent(.window_manager, "render_start");
            applyRender(state) catch |err| std.log.err("render: {}", .{err});
            river_wm.renderFinish();
        },
        .finished => {
            state.noteEvent(.window_manager, "finished");
            std.log.debug("window manager finished by compositor", .{});
            river_wm.destroy();
            state.running = false;
        },
        else => {},
    }
}

fn addWindow(state: *State, window: *river.WindowV1) void {
    const node = window.getNode() catch |err| {
        std.log.err("window node: {}", .{err});
        return;
    };
    const handle = state.next_handle;
    state.next_handle = handle + 1;
    const id = state.next_window_id;
    state.next_window_id = id + 1;

    state.windows.append(state.allocator, .{
        .handle = handle,
        .window = window,
        .node = node,
    }) catch |err| {
        node.destroy();
        std.log.err("track window: {}", .{err});
        return;
    };
    state.adapter.discoverWindow(handle, id, "window") catch |err|
        std.log.err("discover window: {}", .{err});
    state.adapter.requestSsd(handle) catch |err|
        std.log.err("queue ssd: {}", .{err});
    window.setListener(*State, windowListener, state);
}

fn windowListener(window: *river.WindowV1, event: river.WindowV1.Event, state: *State) void {
    state.noteEvent(.window, @tagName(event));
    switch (event) {
        .closed => {
            std.log.debug("window closed", .{});
            state.removeWindow(window);
        },
        .dimensions => |data| {
            const live = state.liveByWindow(window) orelse return;
            state.adapter.updateDimensions(live.handle, data.width, data.height) catch {};
        },
        .title => |data| {
            const live = state.liveByWindow(window) orelse return;
            replaceOptionalString(
                state.allocator,
                &live.title,
                if (data.title) |title| std.mem.span(title) else null,
            ) catch return;
            const id = windowIdForHandle(state, live.handle) orelse return;
            if (state.model.updateWindowTitle(id, live.title orelse "") catch false) state.publishIpcState();
        },
        .app_id => |data| {
            const live = state.liveByWindow(window) orelse return;
            replaceOptionalString(
                state.allocator,
                &live.app_id,
                if (data.app_id) |app_id| std.mem.span(app_id) else null,
            ) catch return;
            const id = windowIdForHandle(state, live.handle) orelse return;
            if (state.model.updateWindowAppId(id, live.app_id) catch false) state.publishIpcState();
        },
        .identifier => |data| {
            const live = state.liveByWindow(window) orelse return;
            // Sent once per window. Record it and, if this window belongs to a
            // saved place from a previous session, re-home it there.
            replaceOptionalString(state.allocator, &live.identifier, std.mem.span(data.identifier)) catch return;
            restoreWindowPlacement(state, live);
        },
        .fullscreen_requested => |data| {
            // Single output for now: honor the request on our announced output
            // rather than the client's (optional) hint.
            _ = data;
            const live = state.liveByWindow(window) orelse return;
            const id = windowIdForHandle(state, live.handle) orelse return;
            state.adapter.setFullscreen(id);
        },
        .exit_fullscreen_requested => {
            // The request comes from the fullscreen window; return to normal.
            state.adapter.clearFullscreen();
        },
        else => {},
    }
}

fn windowIdForHandle(state: *State, handle: bridge.WindowHandle) ?core.WindowId {
    for (state.adapter.windows.items) |window| {
        if (window.handle == handle) return window.id;
    }
    return null;
}

fn replaceOptionalString(
    allocator: std.mem.Allocator,
    destination: *?[]u8,
    value: ?[]const u8,
) !void {
    const replacement = if (value) |string| try allocator.dupe(u8, string) else null;
    if (destination.*) |old| allocator.free(old);
    destination.* = replacement;
}

fn syncWindowMetadata(state: *State) bool {
    var changed = false;
    for (state.windows.items) |live| {
        const id = windowIdForHandle(state, live.handle) orelse continue;
        if (live.title) |title| {
            changed = (state.model.updateWindowTitle(id, title) catch false) or changed;
        }
        changed = (state.model.updateWindowAppId(id, live.app_id) catch false) or changed;
    }
    return changed;
}

fn layerShellOutputListener(
    _: *river.LayerShellOutputV1,
    event: river.LayerShellOutputV1.Event,
    state: *State,
) void {
    state.noteEvent(.output, @tagName(event));
    switch (event) {
        .non_exclusive_area => |data| {
            std.log.debug(
                "layer-shell non-exclusive area: {d},{d} {d}x{d}",
                .{ data.x, data.y, data.width, data.height },
            );
            state.output.x = data.x;
            state.output.y = data.y;
            state.output.width = data.width;
            state.output.height = data.height;
            state.adapter.setOutput(state.output);
        },
    }
}

fn layerShellSeatListener(
    _: *river.LayerShellSeatV1,
    event: river.LayerShellSeatV1.Event,
    state: *State,
) void {
    state.noteEvent(.seat, @tagName(event));
    switch (event) {
        .focus_exclusive => {
            std.log.debug("layer-shell seat: focus_exclusive", .{});
            state.layer_focus = .exclusive;
        },
        .focus_non_exclusive => {
            std.log.debug("layer-shell seat: focus_non_exclusive", .{});
            state.layer_focus = .non_exclusive;
        },
        .focus_none => {
            std.log.debug("layer-shell seat: focus_none", .{});
            state.layer_focus = .none;
            // Re-project so the following manage re-emits the focus op and
            // returns keyboard focus to the active window, and explicitly
            // request that manage cycle rather than relying on River to
            // volunteer one — otherwise the surrendered focus can strand.
            state.adapter.markDirty();
            if (state.river_wm) |wm| wm.manageDirty();
        },
    }
}

fn outputListener(_: *river.OutputV1, event: river.OutputV1.Event, state: *State) void {
    state.noteEvent(.output, @tagName(event));
    switch (event) {
        .position => |data| {
            state.output.x = data.x;
            state.output.y = data.y;
            state.adapter.setOutput(state.output);
        },
        .dimensions => |data| {
            std.log.debug("output dimensions: {d}x{d}", .{ data.width, data.height });
            state.output.width = data.width;
            state.output.height = data.height;
            state.adapter.setOutput(state.output);
        },
        else => {},
    }
}

fn libinputConfigListener(_: *river.LibinputConfigV1, event: river.LibinputConfigV1.Event, state: *State) void {
    switch (event) {
        .libinput_device => |data| {
            data.id.setListener(*State, libinputDeviceListener, state);
        },
        .finished => {},
    }
}

fn libinputDeviceListener(device: *river.LibinputDeviceV1, event: river.LibinputDeviceV1.Event, state: *State) void {
    switch (event) {
        .tap_support => |data| {
            if (data.finger_count <= 0) return;
            state.tap_capable_devices.append(state.allocator, device) catch |err| {
                std.log.err("track tap-capable device: {}", .{err});
            };
            applyTapToClick(state, device);
        },
        .removed => {
            for (state.tap_capable_devices.items, 0..) |d, i| {
                if (d == device) {
                    _ = state.tap_capable_devices.swapRemove(i);
                    break;
                }
            }
            device.destroy();
        },
        else => {},
    }
}

fn applyTapToClick(state: *State, device: *river.LibinputDeviceV1) void {
    const wanted: river.LibinputDeviceV1.TapState = if (state.config.input.tap_to_click) .enabled else .disabled;
    const result = device.setTap(wanted) catch |err| {
        std.log.err("set_tap: {}", .{err});
        return;
    };
    result.setListener(*State, libinputResultListener, state);
}

/// Re-apply tap_to_click to every touchpad found so far. Called after a
/// config reload; devices discovered later pick up the current config
/// value when their tap_support event arrives.
fn reapplyTapToClick(state: *State) void {
    for (state.tap_capable_devices.items) |device| applyTapToClick(state, device);
}

fn libinputResultListener(result: *river.LibinputResultV1, event: river.LibinputResultV1.Event, state: *State) void {
    _ = state;
    switch (event) {
        .success => std.log.debug("tap-to-click applied", .{}),
        .unsupported => std.log.warn("tap-to-click unsupported on this device", .{}),
        .invalid => std.log.err("tap-to-click: invalid set_tap request", .{}),
    }
    result.destroy();
}

fn seatListener(_: *river.SeatV1, event: river.SeatV1.Event, state: *State) void {
    state.noteEvent(.seat, @tagName(event));
    switch (event) {
        .window_interaction => |data| {
            state.model.restoring = false; // a user click ends the restore era
            const river_window = data.window orelse return;
            const live = state.liveByWindow(river_window) orelse return;
            const canonical = state.adapter.model.findWindowConst(
                for (state.adapter.windows.items) |window| {
                    if (window.handle == live.handle) break window.id;
                } else return,
            ) orelse return;
            state.adapter.queue(.{ .focus_window = canonical.id }) catch return;
        },
        else => {},
    }
}

fn applyManage(state: *State) !usize {
    var ops = try state.adapter.manage(state.allocator);
    defer ops.deinit(state.allocator);

    for (ops.items) |op| {
        switch (op) {
            .propose_dimensions => |data| {
                const live = state.liveByHandle(data.handle) orelse continue;
                live.window.proposeDimensions(data.width, data.height);
            },
            .set_tiled => |data| {
                const live = state.liveByHandle(data.handle) orelse continue;
                live.window.setTiled(.{
                    .top = data.edges.top,
                    .bottom = data.edges.bottom,
                    .left = data.edges.left,
                    .right = data.edges.right,
                });
            },
            .focus => |handle| {
                // A layer-shell surface owns keyboard focus this cycle; leave it be.
                if (state.layer_focus != .none) continue;
                const seat = state.seat orelse continue;
                const live = state.liveByHandle(handle) orelse continue;
                seat.focusWindow(live.window);
            },
            .clear_focus => {
                if (state.layer_focus != .none) continue;
                if (state.seat) |seat| seat.clearFocus();
            },
            .close => |handle| {
                const live = state.liveByHandle(handle) orelse continue;
                live.window.close();
            },
            .exit_session => {
                const river_wm = state.river_wm orelse continue;
                river_wm.exitSession();
            },
            .use_ssd => |handle| {
                const live = state.liveByHandle(handle) orelse continue;
                live.window.useSsd();
            },
            .fullscreen => |handle| {
                const live = state.liveByHandle(handle) orelse continue;
                const out = state.output_obj orelse continue;
                // Compositor takes over geometry and clips to the output;
                // inform the client so it adapts its decorations.
                live.window.fullscreen(out);
                live.window.informFullscreen();
            },
            .exit_fullscreen => |handle| {
                const live = state.liveByHandle(handle) orelse continue;
                live.window.exitFullscreen();
                live.window.informNotFullscreen();
            },
        }
    }
    return ops.items.len;
}

fn applyRender(state: *State) !void {
    var ops = try state.adapter.render(state.allocator);
    defer ops.deinit(state.allocator);

    for (ops.items) |op| {
        switch (op) {
            .position => |data| {
                const live = state.liveByHandle(data.handle) orelse continue;
                live.node.setPosition(data.x, data.y);
            },
            .show => |handle| {
                const live = state.liveByHandle(handle) orelse continue;
                live.window.show();
            },
            .hide => |handle| {
                const live = state.liveByHandle(handle) orelse continue;
                live.window.hide();
            },
            .raise => |handle| {
                const live = state.liveByHandle(handle) orelse continue;
                live.node.placeTop();
            },
        }
    }
}
