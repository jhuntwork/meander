// Place persistence across WM restarts.
//
// The canonical model keys windows by an internal WindowId that is only
// stable for one WM process. To survive a restart we serialize place layout
// keyed by each window's stable river_window_v1.identifier, which the
// compositor re-issues unchanged for a window that outlived the WM. On the
// next start the identifiers are matched back to the freshly announced
// windows to re-home them into their saved places.
//
// This module is pure: it (de)serializes a Snapshot and reads/writes the
// file. Assembling a Snapshot from the live model and applying a parsed one
// as a restore plan lives in wm.zig, which owns the id <-> identifier bridge.

const std = @import("std");
const Io = std.Io;

pub const SavedPlace = struct {
    name: []const u8,
    /// Identifier of the focused window, if any.
    focused: ?[]const u8 = null,
    /// Ordered window identifiers (place order is meaningful).
    windows: []const []const u8 = &.{},
    /// Window widths, parallel to `windows`. Files written before widths
    /// existed have none; missing entries mean full width.
    widths: []const f32 = &.{},
};

pub const Snapshot = struct {
    /// Bumped if the on-disk shape changes; unknown versions are ignored.
    version: u32 = 1,
    /// Index into `places` of the active place, if any.
    active: ?usize = null,
    places: []const SavedPlace = &.{},
};

pub const current_version: u32 = 1;

/// Serialize a snapshot to JSON bytes owned by the caller.
pub fn encode(allocator: std.mem.Allocator, snapshot: Snapshot) ![]u8 {
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var json: std.json.Stringify = .{ .writer = &allocating.writer };
    try json.write(snapshot);
    return allocating.toOwnedSlice();
}

/// Parse JSON bytes into an owned Snapshot. Caller must call `.deinit()` on
/// the result to free the backing arena.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Snapshot) {
    return std.json.parseFromSlice(Snapshot, allocator, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

/// Write bytes to `path`, creating parent directories as needed.
pub fn writeFile(io: Io, path: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        Io.Dir.cwd().createDirPath(io, dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

/// Read the whole file at `path`, or null if it does not exist. Caller owns
/// the returned bytes.
pub fn readFile(io: Io, allocator: std.mem.Allocator, path: []const u8) !?[]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

test "snapshot round-trips through JSON" {
    const allocator = std.testing.allocator;
    const snapshot = Snapshot{
        .active = 1,
        .places = &.{
            .{ .name = "code", .focused = "id-2", .windows = &.{ "id-1", "id-2" }, .widths = &.{ 0.5, 1.0 } },
            .{ .name = "mail", .windows = &.{} },
        },
    };

    const bytes = try encode(allocator, snapshot);
    defer allocator.free(bytes);

    var parsed = try decode(allocator, bytes);
    defer parsed.deinit();

    try std.testing.expectEqual(current_version, parsed.value.version);
    try std.testing.expectEqual(@as(?usize, 1), parsed.value.active);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.places.len);
    try std.testing.expectEqualStrings("code", parsed.value.places[0].name);
    try std.testing.expectEqualStrings("id-2", parsed.value.places[0].focused.?);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.places[0].windows.len);
    try std.testing.expectEqualStrings("id-1", parsed.value.places[0].windows[0]);
    try std.testing.expectEqualSlices(f32, &.{ 0.5, 1.0 }, parsed.value.places[0].widths);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.places[1].widths.len);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.places[1].windows.len);
    try std.testing.expect(parsed.value.places[1].focused == null);
}

test "files saved before widths existed still load" {
    const allocator = std.testing.allocator;
    var parsed = try decode(allocator,
        \\{"version":1,"active":0,"places":[{"name":"main","focused":"a","windows":["a","b"]}]}
    );
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.places[0].windows.len);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.places[0].widths.len);
}
