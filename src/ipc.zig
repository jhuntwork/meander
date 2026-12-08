const std = @import("std");
const core = @import("core.zig");

const Io = std.Io;
const net = std.Io.net;
const posix = std.posix;
const log = std.log.scoped(.ipc);

pub const Command = union(enum) {
    create_place: []u8,
    rename_place: struct {
        place: core.PlaceId,
        name: []u8,
    },
    enter_place: core.PlaceId,
    remove_place: core.PlaceId,
    focus_window: core.WindowId,
    move_window: struct {
        window: core.WindowId,
        place: core.PlaceId,
    },
    reorder_window: struct {
        window: core.WindowId,
        direction: core.Direction,
    },
    set_window_width: struct {
        window: core.WindowId,
        width: f32,
    },
    cycle_window_width: struct {
        window: core.WindowId,
        direction: core.Direction,
        wrap: bool,
    },
    pair_window: core.WindowId,
    focus_lens: core.WindowId,
    dismiss_lens,
    /// Focus a window of the application with this app_id, as an
    /// attention request (see resolveActivation). Owned string. Not a
    /// core.Action: the target is resolved against the model in
    /// processIpcCommands.
    activate_app: []u8,
    /// End the WM session, same as the exit_session keybinding. Not a
    /// core.Action (it's WM-process control, not model state), so it's
    /// handled separately in processIpcCommands rather than translated
    /// into one.
    exit_session,

    pub fn deinit(command: Command, allocator: std.mem.Allocator) void {
        switch (command) {
            .create_place => |name| allocator.free(name),
            .rename_place => |args| allocator.free(args.name),
            .activate_app => |app_id| allocator.free(app_id),
            else => {},
        }
    }
};

const Subscriber = struct {
    id: u64,
    stream: net.Stream,
};

const QueueItem = struct {
    bytes: []u8,
};

const EventQueue = std.Io.Queue(QueueItem);

pub const Server = struct {
    allocator: std.mem.Allocator,
    runtime_dir: []u8,
    display_name: []u8,
    wake_write_fd: i32 = -1,
    pending_commands: std.ArrayList(Command) = .empty,
    commands_mutex: std.atomic.Mutex = .unlocked,
    snapshot: []u8,
    snapshot_mutex: std.atomic.Mutex = .unlocked,
    subscribers: std.ArrayList(Subscriber) = .empty,
    subscribers_mutex: std.atomic.Mutex = .unlocked,
    next_subscriber_id: u64 = 1,
    event_queue_buffer: [128]QueueItem = undefined,
    event_queue: EventQueue = undefined,
    event_queue_initialized: bool = false,
    io: ?Io = null,

    pub fn init(
        allocator: std.mem.Allocator,
        environ: *const std.process.Environ.Map,
    ) !Server {
        const runtime = environ.get("XDG_RUNTIME_DIR") orelse return error.XDG_RUNTIME_DIRNotSet;
        const display = environ.get("WAYLAND_DISPLAY") orelse "default";
        const runtime_dir = try allocator.dupe(u8, runtime);
        errdefer allocator.free(runtime_dir);
        const display_name = try allocator.dupe(u8, display);
        errdefer allocator.free(display_name);
        const snapshot = try allocator.dupe(u8, "{\"event\":\"state\",\"revision\":0,\"data\":null}\n");
        return .{
            .allocator = allocator,
            .runtime_dir = runtime_dir,
            .display_name = display_name,
            .snapshot = snapshot,
        };
    }

    pub fn deinit(self: *Server) void {
        for (self.pending_commands.items) |command| command.deinit(self.allocator);
        self.pending_commands.deinit(self.allocator);
        self.allocator.free(self.snapshot);
        self.allocator.free(self.runtime_dir);
        self.allocator.free(self.display_name);
        self.subscribers.deinit(self.allocator);
    }

    pub fn wake(self: *const Server) void {
        if (self.wake_write_fd < 0) return;
        const byte: [1]u8 = .{0};
        _ = std.os.linux.write(self.wake_write_fd, &byte, 1);
    }

    pub fn drainCommands(self: *Server) std.ArrayList(Command) {
        lock(&self.commands_mutex);
        defer self.commands_mutex.unlock();
        const commands = self.pending_commands;
        self.pending_commands = .empty;
        return commands;
    }

    /// `area` is the usable output area (output minus layer-shell exclusive
    /// zones) that the strip is laid out in.
    pub fn publish(self: *Server, model: *const core.Model, area: core.Rect, revision: u64) !void {
        const bytes = try encodeSnapshot(self.allocator, model, area, revision);
        errdefer self.allocator.free(bytes);
        {
            lock(&self.snapshot_mutex);
            defer self.snapshot_mutex.unlock();
            const old = self.snapshot;
            self.snapshot = try self.allocator.dupe(u8, bytes);
            self.allocator.free(old);
        }

        if (!self.event_queue_initialized) {
            self.allocator.free(bytes);
            return;
        }
        const io = self.io orelse {
            self.allocator.free(bytes);
            return;
        };
        const item = QueueItem{ .bytes = bytes };
        const queued = try self.event_queue.put(io, &.{item}, 0);
        if (queued == 0) self.allocator.free(bytes);
    }

    fn enqueue(self: *Server, command: Command) !void {
        lock(&self.commands_mutex);
        defer self.commands_mutex.unlock();
        try self.pending_commands.append(self.allocator, command);
        self.wake();
    }

    fn snapshotCopy(self: *Server) ![]u8 {
        lock(&self.snapshot_mutex);
        defer self.snapshot_mutex.unlock();
        return self.allocator.dupe(u8, self.snapshot);
    }
};

pub fn worker(io: Io, server: *Server) !void {
    server.io = io;
    server.event_queue = EventQueue.init(&server.event_queue_buffer);
    server.event_queue_initialized = true;

    var dir_buf: [posix.PATH_MAX]u8 = undefined;
    const dir = try std.fmt.bufPrint(
        &dir_buf,
        "{s}/meander/{s}",
        .{ server.runtime_dir, server.display_name },
    );
    std.Io.Dir.cwd().createDirPath(io, dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    var path_buf: [posix.PATH_MAX]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/ipc.sock", .{dir});
    std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const address: net.UnixAddress = try .init(path);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    log.info("listening on {s}", .{path});
    _ = io.concurrent(dispatchEvents, .{ io, server }) catch |err| {
        log.err("start event dispatcher: {}", .{err});
    };

    while (true) {
        const stream = listener.accept(io) catch |err| {
            log.err("accept: {}", .{err});
            continue;
        };
        _ = io.concurrent(handleConnection, .{ io, server, stream }) catch |err| {
            log.err("start connection handler: {}", .{err});
            stream.close(io);
        };
    }
}

fn handleConnection(io: Io, server: *Server, stream: net.Stream) !void {
    var read_buffer: [4096]u8 = undefined;
    var reader_object = stream.reader(io, &read_buffer);
    const line = reader_object.interface.takeDelimiterExclusive('\n') catch {
        stream.close(io);
        return;
    };

    var parsed = std.json.parseFromSlice(std.json.Value, server.allocator, line, .{}) catch {
        defer stream.close(io);
        return writeError(io, stream, "bad json");
    };
    defer parsed.deinit();

    const obj = switch (parsed.value) {
        .object => |o| o,
        else => {
            defer stream.close(io);
            return writeError(io, stream, "expected object");
        },
    };

    const op = getString(obj, "op") orelse {
        defer stream.close(io);
        return writeError(io, stream, "missing op");
    };

    if (std.mem.eql(u8, op, "state")) {
        defer stream.close(io);
        const snapshot = try server.snapshotCopy();
        defer server.allocator.free(snapshot);
        return writeBytes(io, stream, snapshot);
    }
    if (std.mem.eql(u8, op, "subscribe")) {
        return subscribe(io, server, stream);
    }
    if (std.mem.eql(u8, op, "dispatch")) {
        defer stream.close(io);
        const command = commandFromObject(server.allocator, obj) catch {
            return writeError(io, stream, "bad command");
        };
        server.enqueue(command) catch |err| {
            command.deinit(server.allocator);
            log.err("enqueue command: {}", .{err});
            return writeError(io, stream, "enqueue failed");
        };
        return writeBytes(io, stream, "{\"ok\":true,\"status\":\"accepted\"}\n");
    }

    defer stream.close(io);
    return writeError(io, stream, "unknown op");
}

fn subscribe(io: Io, server: *Server, stream: net.Stream) !void {
    const snapshot = try server.snapshotCopy();
    defer server.allocator.free(snapshot);
    try writeBytes(io, stream, snapshot);

    const id = blk: {
        lock(&server.subscribers_mutex);
        defer server.subscribers_mutex.unlock();
        const id = server.next_subscriber_id;
        server.next_subscriber_id += 1;
        try server.subscribers.append(server.allocator, .{ .id = id, .stream = stream });
        break :blk id;
    };
    defer removeSubscriber(io, server, id);

    var buffer: [16]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    _ = reader.interface.discard(.unlimited) catch {};
}

fn dispatchEvents(io: Io, server: *Server) !void {
    while (true) {
        const item = server.event_queue.getOne(io) catch return;
        defer server.allocator.free(item.bytes);

        lock(&server.subscribers_mutex);
        defer server.subscribers_mutex.unlock();
        var index: usize = 0;
        while (index < server.subscribers.items.len) {
            const subscriber = server.subscribers.items[index];
            writeBytes(io, subscriber.stream, item.bytes) catch {
                subscriber.stream.close(io);
                _ = server.subscribers.swapRemove(index);
                continue;
            };
            index += 1;
        }
    }
}

fn removeSubscriber(io: Io, server: *Server, id: u64) void {
    lock(&server.subscribers_mutex);
    defer server.subscribers_mutex.unlock();
    for (server.subscribers.items, 0..) |subscriber, index| {
        if (subscriber.id != id) continue;
        subscriber.stream.close(io);
        _ = server.subscribers.swapRemove(index);
        return;
    }
}

fn parseCommand(allocator: std.mem.Allocator, line: []const u8) !Command {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.ExpectedObject,
    };
    return commandFromObject(allocator, obj);
}

fn commandFromObject(allocator: std.mem.Allocator, obj: std.json.ObjectMap) !Command {
    const action = getString(obj, "action") orelse return error.MissingAction;
    if (std.mem.eql(u8, action, "create_place")) {
        const name = getString(obj, "name") orelse return error.MissingName;
        return .{ .create_place = try allocator.dupe(u8, name) };
    }
    if (std.mem.eql(u8, action, "rename_place")) {
        const place = getU64(obj, "place") orelse return error.MissingPlace;
        const name = getString(obj, "name") orelse return error.MissingName;
        return .{ .rename_place = .{
            .place = place,
            .name = try allocator.dupe(u8, name),
        } };
    }
    if (std.mem.eql(u8, action, "enter_place")) {
        return .{ .enter_place = getU64(obj, "place") orelse return error.MissingPlace };
    }
    if (std.mem.eql(u8, action, "remove_place")) {
        return .{ .remove_place = getU64(obj, "place") orelse return error.MissingPlace };
    }
    if (std.mem.eql(u8, action, "focus_window")) {
        return .{ .focus_window = getU64(obj, "window") orelse return error.MissingWindow };
    }
    if (std.mem.eql(u8, action, "move_window")) {
        return .{ .move_window = .{
            .window = getU64(obj, "window") orelse return error.MissingWindow,
            .place = getU64(obj, "place") orelse return error.MissingPlace,
        } };
    }
    if (std.mem.eql(u8, action, "reorder_window")) {
        return .{ .reorder_window = .{
            .window = getU64(obj, "window") orelse return error.MissingWindow,
            .direction = try directionFromObject(obj),
        } };
    }
    if (std.mem.eql(u8, action, "set_window_width")) {
        const width = getFloat(obj, "width") orelse return error.MissingWidth;
        if (!std.math.isFinite(width)) return error.InvalidWidth;
        return .{ .set_window_width = .{
            .window = getU64(obj, "window") orelse return error.MissingWindow,
            .width = @floatCast(width),
        } };
    }
    if (std.mem.eql(u8, action, "cycle_window_width")) {
        return .{ .cycle_window_width = .{
            .window = getU64(obj, "window") orelse return error.MissingWindow,
            .direction = try directionFromObject(obj),
            .wrap = getBool(obj, "wrap") orelse true,
        } };
    }
    if (std.mem.eql(u8, action, "pair_window")) {
        return .{ .pair_window = getU64(obj, "window") orelse return error.MissingWindow };
    }
    if (std.mem.eql(u8, action, "focus_lens")) {
        return .{ .focus_lens = getU64(obj, "window") orelse return error.MissingWindow };
    }
    if (std.mem.eql(u8, action, "dismiss_lens")) return .dismiss_lens;
    if (std.mem.eql(u8, action, "activate_app")) {
        const app_id = getString(obj, "app_id") orelse return error.MissingAppId;
        if (app_id.len == 0) return error.MissingAppId;
        return .{ .activate_app = try allocator.dupe(u8, app_id) };
    }
    if (std.mem.eql(u8, action, "exit_session")) return .exit_session;
    return error.UnknownAction;
}

/// Pick the window to focus when an application asks for attention.
/// Preference: the active place's focused window, then any place's focused
/// window, then the first window with that app_id.
pub fn resolveActivation(model: *const core.Model, app_id: []const u8) ?core.WindowId {
    const active = model.active_place;
    var any_focused: ?core.WindowId = null;
    for (model.places.items) |place| {
        const focused = place.focused orelse continue;
        if (!windowHasAppId(model, focused, app_id)) continue;
        if (active != null and place.id == active.?) return focused;
        if (any_focused == null) any_focused = focused;
    }
    if (any_focused) |id| return id;
    for (model.windows.items) |window| {
        const id = window.app_id orelse continue;
        if (std.mem.eql(u8, id, app_id)) return window.id;
    }
    return null;
}

fn windowHasAppId(model: *const core.Model, window_id: core.WindowId, app_id: []const u8) bool {
    for (model.windows.items) |window| {
        if (window.id != window_id) continue;
        const id = window.app_id orelse return false;
        return std.mem.eql(u8, id, app_id);
    }
    return false;
}

fn directionFromObject(obj: std.json.ObjectMap) !core.Direction {
    const direction = getString(obj, "direction") orelse return error.MissingDirection;
    if (std.mem.eql(u8, direction, "previous")) return .previous;
    if (std.mem.eql(u8, direction, "next")) return .next;
    return error.InvalidDirection;
}

fn getString(obj: std.json.ObjectMap, field: []const u8) ?[]const u8 {
    const v = obj.get(field) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn getFloat(obj: std.json.ObjectMap, field: []const u8) ?f64 {
    const v = obj.get(field) orelse return null;
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

fn getBool(obj: std.json.ObjectMap, field: []const u8) ?bool {
    const v = obj.get(field) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

fn getU64(obj: std.json.ObjectMap, field: []const u8) ?u64 {
    const v = obj.get(field) orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        else => null,
    };
}

fn encodeSnapshot(
    allocator: std.mem.Allocator,
    model: *const core.Model,
    area: core.Rect,
    revision: u64,
) ![]u8 {
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    const writer = &allocating.writer;
    var json: std.json.Stringify = .{ .writer = writer };

    try json.beginObject();
    try json.objectField("event");
    try json.write("state");
    try json.objectField("revision");
    try json.write(revision);
    try json.objectField("data");
    try json.beginObject();
    // Enough for a shell to redraw the strip exactly as the WM projects it:
    // a window's slot is width * (area.width + gap) px, the gap comes off
    // its right edge, and view_offset is in the same screen-width units.
    try json.objectField("layout");
    try json.beginObject();
    try json.objectField("area");
    try json.write(area);
    try json.objectField("gap");
    try json.write(model.gap);
    try json.endObject();
    try json.objectField("active_place");
    if (model.active_place) |id| try json.write(id) else try json.write(null);

    try json.objectField("places");
    try json.beginArray();
    for (model.places.items, 0..) |place, index| {
        try json.beginObject();
        try json.objectField("id");
        try json.write(place.id);
        try json.objectField("index");
        try json.write(index);
        try json.objectField("name");
        try json.write(place.name);
        try json.objectField("focused_window");
        if (place.focused) |id| try json.write(id) else try json.write(null);
        try json.objectField("windows");
        try json.write(place.windows.items);
        try json.objectField("view_offset");
        try json.write(place.view);
        try json.objectField("active");
        try json.write(model.active_place == place.id);
        try json.endObject();
    }
    try json.endArray();

    try json.objectField("windows");
    try json.beginArray();
    for (model.windows.items) |window| {
        try json.beginObject();
        try json.objectField("id");
        try json.write(window.id);
        try json.objectField("title");
        try json.write(window.title);
        try json.objectField("app_id");
        if (window.app_id) |app_id| try json.write(app_id) else try json.write(null);
        try json.objectField("place");
        try json.write(window.place);
        try json.objectField("width");
        try json.write(window.width);
        try json.endObject();
    }
    try json.endArray();

    try json.objectField("active_lens");
    if (model.activeLens()) |lens| {
        try json.beginObject();
        switch (lens) {
            .focus => |window| {
                try json.objectField("kind");
                try json.write("focus");
                try json.objectField("window");
                try json.write(window);
            },
        }
        try json.endObject();
    } else {
        try json.write(null);
    }

    try json.endObject();
    try json.endObject();
    try writer.writeAll("\n");
    return allocating.toOwnedSlice();
}

fn writeBytes(io: Io, stream: net.Stream, bytes: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

fn writeError(io: Io, stream: net.Stream, message: []const u8) !void {
    var buffer: [512]u8 = undefined;
    const response = try std.fmt.bufPrint(&buffer, "{{\"ok\":false,\"error\":\"{s}\"}}\n", .{message});
    try writeBytes(io, stream, response);
}

fn lock(mutex: *std.atomic.Mutex) void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

test "parse supported commands" {
    const command = try parseCommand(
        std.testing.allocator,
        "{\"op\":\"dispatch\",\"action\":\"rename_place\",\"place\":4,\"name\":\"work\"}",
    );
    defer command.deinit(std.testing.allocator);
    try std.testing.expect(command == .rename_place);
    try std.testing.expectEqual(@as(core.PlaceId, 4), command.rename_place.place);
    try std.testing.expectEqualStrings("work", command.rename_place.name);
}

test "rename_place name decodes JSON string escapes" {
    const command = try parseCommand(
        std.testing.allocator,
        "{\"op\":\"dispatch\",\"action\":\"rename_place\",\"place\":1,\"name\":\"hello \\\"world\\\"\"}",
    );
    defer command.deinit(std.testing.allocator);
    try std.testing.expect(command == .rename_place);
    try std.testing.expectEqualStrings("hello \"world\"", command.rename_place.name);
}

test "parseCommand rejects malformed JSON" {
    try std.testing.expectError(
        error.SyntaxError,
        parseCommand(std.testing.allocator, "{not json"),
    );
}

test "snapshot exposes places windows and lens" {
    var model = core.Model.init(std.testing.allocator);
    defer model.deinit();
    try model.apply(.{ .create_place = "main" });
    try model.apply(.{ .open_window = .{ .id = 7, .title = "terminal" } });
    try model.apply(.{ .enter_lens = .{ .focus = 7 } });

    const snapshot = try encodeSnapshot(std.testing.allocator, &model, .{ .x = 0, .y = 30, .width = 1280, .height = 770 }, 3);
    defer std.testing.allocator.free(snapshot);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"revision\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"name\":\"main\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"kind\":\"focus\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"area\":{\"x\":0,\"y\":30,\"width\":1280,\"height\":770}") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"width\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"view_offset\":0") != null);
}

test "parse width commands" {
    const set = try parseCommand(
        std.testing.allocator,
        "{\"op\":\"dispatch\",\"action\":\"set_window_width\",\"window\":3,\"width\":0.5}",
    );
    try std.testing.expectEqual(@as(f32, 0.5), set.set_window_width.width);
    const whole = try parseCommand(
        std.testing.allocator,
        "{\"op\":\"dispatch\",\"action\":\"set_window_width\",\"window\":3,\"width\":1}",
    );
    try std.testing.expectEqual(@as(f32, 1), whole.set_window_width.width);
    const cycle = try parseCommand(
        std.testing.allocator,
        "{\"op\":\"dispatch\",\"action\":\"cycle_window_width\",\"window\":3,\"direction\":\"previous\",\"wrap\":false}",
    );
    try std.testing.expectEqual(core.Direction.previous, cycle.cycle_window_width.direction);
    try std.testing.expect(!cycle.cycle_window_width.wrap);
    const pair = try parseCommand(
        std.testing.allocator,
        "{\"op\":\"dispatch\",\"action\":\"pair_window\",\"window\":9}",
    );
    try std.testing.expectEqual(@as(core.WindowId, 9), pair.pair_window);
    try std.testing.expectError(error.MissingWidth, parseCommand(
        std.testing.allocator,
        "{\"op\":\"dispatch\",\"action\":\"set_window_width\",\"window\":3}",
    ));
}

test "snapshot writes fractional widths as plain JSON numbers" {
    var model = core.Model.init(std.testing.allocator);
    defer model.deinit();
    try model.apply(.{ .create_place = "main" });
    try model.apply(.{ .open_window = .{ .id = 1, .title = "a" } });
    try model.apply(.{ .set_window_width = .{ .window = 1, .width = 2.0 / 3.0 } });
    const snapshot = try encodeSnapshot(std.testing.allocator, &model, .{ .x = 0, .y = 0, .width = 100, .height = 100 }, 1);
    defer std.testing.allocator.free(snapshot);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, snapshot, .{});
    defer parsed.deinit();
    const window = parsed.value.object.get("data").?.object.get("windows").?.array.items[0];
    try std.testing.expectApproxEqAbs(@as(f64, 2.0 / 3.0), window.object.get("width").?.float, 0.0001);
}

test "parse activate_app" {
    const command = try parseCommand(
        std.testing.allocator,
        "{\"op\":\"dispatch\",\"action\":\"activate_app\",\"app_id\":\"firefox-default\"}",
    );
    defer command.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("firefox-default", command.activate_app);
    try std.testing.expectError(error.MissingAppId, parseCommand(
        std.testing.allocator,
        "{\"op\":\"dispatch\",\"action\":\"activate_app\",\"app_id\":\"\"}",
    ));
}

test "resolveActivation prefers the active place, then any focused window" {
    var model = core.Model.init(std.testing.allocator);
    defer model.deinit();
    try model.apply(.{ .create_place = "a" });
    try model.apply(.{ .create_place = "b" });
    const a = model.places.items[0].id;
    const b = model.places.items[1].id;
    try model.apply(.{ .enter_place = a });
    try model.apply(.{ .open_window = .{ .id = 1, .title = "t1" } });
    try model.apply(.{ .open_window = .{ .id = 2, .title = "t2" } });
    try model.apply(.{ .enter_place = b });
    try model.apply(.{ .open_window = .{ .id = 3, .title = "t3" } });
    _ = try model.updateWindowAppId(1, "firefox");
    _ = try model.updateWindowAppId(2, "term");
    _ = try model.updateWindowAppId(3, "firefox");

    // Active place b: its focused firefox window wins.
    try std.testing.expectEqual(@as(?core.WindowId, 3), resolveActivation(&model, "firefox"));
    // Active place a: window 2 is focused there but is a terminal; window 3
    // is the focused firefox window of another place.
    try model.apply(.{ .enter_place = a });
    try std.testing.expectEqual(@as(?core.WindowId, 3), resolveActivation(&model, "firefox"));
    // Window 1 is firefox but not focused, and no other firefox exists:
    // fall back to the first window with that app_id.
    _ = try model.updateWindowAppId(3, "term");
    try std.testing.expectEqual(@as(?core.WindowId, 1), resolveActivation(&model, "firefox"));
    try std.testing.expectEqual(@as(?core.WindowId, null), resolveActivation(&model, "missing"));
}
