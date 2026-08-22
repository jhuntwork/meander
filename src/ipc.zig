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
    focus_lens: core.WindowId,
    compare_lens: struct {
        left: core.WindowId,
        right: core.WindowId,
    },
    dismiss_lens,
    /// End the WM session, same as the exit_session keybinding. Not a
    /// core.Action (it's WM-process control, not model state), so it's
    /// handled separately in processIpcCommands rather than translated
    /// into one.
    exit_session,

    pub fn deinit(command: Command, allocator: std.mem.Allocator) void {
        switch (command) {
            .create_place => |name| allocator.free(name),
            .rename_place => |args| allocator.free(args.name),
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

    pub fn publish(self: *Server, model: *const core.Model, revision: u64) !void {
        const bytes = try encodeSnapshot(self.allocator, model, revision);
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
    if (std.mem.eql(u8, action, "focus_lens")) {
        return .{ .focus_lens = getU64(obj, "window") orelse return error.MissingWindow };
    }
    if (std.mem.eql(u8, action, "compare_lens")) {
        return .{ .compare_lens = .{
            .left = getU64(obj, "left") orelse return error.MissingWindow,
            .right = getU64(obj, "right") orelse return error.MissingWindow,
        } };
    }
    if (std.mem.eql(u8, action, "dismiss_lens")) return .dismiss_lens;
    if (std.mem.eql(u8, action, "exit_session")) return .exit_session;
    return error.UnknownAction;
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
            .compare => |pair| {
                try json.objectField("kind");
                try json.write("compare");
                try json.objectField("left");
                try json.write(pair.left);
                try json.objectField("right");
                try json.write(pair.right);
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

    const snapshot = try encodeSnapshot(std.testing.allocator, &model, 3);
    defer std.testing.allocator.free(snapshot);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"revision\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"name\":\"main\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"kind\":\"focus\"") != null);
}
