const std = @import("std");

pub const PlaceId = u64;
pub const WindowId = u64;

pub const Direction = enum {
    previous,
    next,
};

pub const Rect = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
};

pub const Lens = union(enum) {
    focus: WindowId,
    compare: struct {
        left: WindowId,
        right: WindowId,
    },
};

pub const Action = union(enum) {
    create_place: []const u8,
    rename_place: struct {
        place: PlaceId,
        name: []const u8,
    },
    remove_place: PlaceId,
    enter_place: PlaceId,
    enter_adjacent_place: Direction,
    open_window: struct {
        id: WindowId,
        title: []const u8,
    },
    close_window: WindowId,
    move_window: struct {
        window: WindowId,
        place: PlaceId,
    },
    move_window_to_adjacent_place: struct {
        window: WindowId,
        direction: Direction,
        new_place_name: []const u8,
    },
    reorder_window: struct {
        window: WindowId,
        direction: Direction,
    },
    /// Restore a window into a place at an exact index (used when rebuilding
    /// a saved layout after a WM restart). Unlike move_window it inserts at a
    /// position rather than appending, and only sets the place's focus when
    /// `focused` is set — so saved order and focus are reproduced exactly.
    restore_window: struct {
        window: WindowId,
        place: PlaceId,
        index: usize,
        focused: bool,
    },
    focus_window: WindowId,
    enter_lens: Lens,
    dismiss_lens,
};

pub const Placement = struct {
    window: WindowId,
    rect: Rect,
    visible: bool = true,
    focused: bool = false,
};

pub const JournalEntry = struct {
    sequence: u64,
    action: Kind,
    place: ?PlaceId = null,
    window: ?WindowId = null,

    pub const Kind = enum {
        place_created,
        place_renamed,
        place_removed,
        place_entered,
        window_opened,
        window_closed,
        window_moved,
        window_reordered,
        window_focused,
        lens_entered,
        lens_dismissed,
    };
};

pub const Place = struct {
    id: PlaceId,
    name: []u8,
    windows: std.ArrayList(WindowId) = .empty,
    focused: ?WindowId = null,
    lens_stack: std.ArrayList(Lens) = .empty,

    fn deinit(self: *Place, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        self.windows.deinit(allocator);
        self.lens_stack.deinit(allocator);
    }
};

pub const Window = struct {
    id: WindowId,
    title: []u8,
    app_id: ?[]u8 = null,
    place: PlaceId,
    /// Saved position within its place during a layout restore, so windows
    /// re-announced in any order settle back into the saved order. Transient.
    restore_index: ?usize = null,

    fn deinit(self: *Window, allocator: std.mem.Allocator) void {
        allocator.free(self.title);
        if (self.app_id) |app_id| allocator.free(app_id);
    }
};

pub const Model = struct {
    allocator: std.mem.Allocator,
    places: std.ArrayList(Place) = .empty,
    windows: std.ArrayList(Window) = .empty,
    journal: std.ArrayList(JournalEntry) = .empty,
    active_place: ?PlaceId = null,
    next_place_id: PlaceId = 1,
    next_sequence: u64 = 1,
    /// While true, open_window does not steal a place's focus. Set during a
    /// layout restore so restore_window is the sole authority on focus.
    restoring: bool = false,

    pub fn init(allocator: std.mem.Allocator) Model {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Model) void {
        for (self.places.items) |*place| place.deinit(self.allocator);
        for (self.windows.items) |*window| window.deinit(self.allocator);
        self.places.deinit(self.allocator);
        self.windows.deinit(self.allocator);
        self.journal.deinit(self.allocator);
    }

    pub fn apply(self: *Model, action: Action) !void {
        switch (action) {
            .create_place => |name| {
                const id = try self.createPlaceAt(self.places.items.len, name);
                if (self.active_place == null) self.active_place = id;
            },
            .rename_place => |args| {
                const place = self.findPlace(args.place) orelse return error.UnknownPlace;
                const name = try self.allocator.dupe(u8, args.name);
                self.allocator.free(place.name);
                place.name = name;
                try self.record(.place_renamed, args.place, null);
            },
            .remove_place => |id| {
                // Never remove the last place.
                if (self.places.items.len <= 1) return;
                const idx = self.findPlaceIndex(id) orelse return error.UnknownPlace;
                // Windows move to the adjacent place (previous, else next) so
                // nothing is orphaned; their order is preserved.
                const target_id = self.adjacentPlaceId(id, .previous) orelse
                    self.adjacentPlaceId(id, .next).?;
                for (self.places.items[idx].windows.items) |wid| {
                    if (self.findWindow(wid)) |w| w.place = target_id;
                }
                {
                    const target = self.findPlace(target_id).?;
                    try target.windows.appendSlice(self.allocator, self.places.items[idx].windows.items);
                }
                if (self.active_place == id) self.active_place = target_id;
                var removed = self.places.orderedRemove(idx);
                removed.deinit(self.allocator);
                try self.record(.place_removed, target_id, null);
            },
            .enter_place => |id| {
                if (self.findPlace(id) == null) return error.UnknownPlace;
                self.active_place = id;
                try self.record(.place_entered, id, null);
            },
            .enter_adjacent_place => |direction| {
                const active = self.active_place orelse return error.NoActivePlace;
                const target = self.adjacentPlaceId(active, direction) orelse return;
                self.active_place = target;
                try self.record(.place_entered, target, null);
            },
            .open_window => |args| {
                if (self.findWindow(args.id) != null) return error.WindowAlreadyExists;
                const place_id = self.active_place orelse return error.NoActivePlace;
                const place = self.findPlace(place_id).?;
                try self.windows.append(self.allocator, .{
                    .id = args.id,
                    .title = try self.allocator.dupe(u8, args.title),
                    .place = place_id,
                });
                try place.windows.append(self.allocator, args.id);
                if (!self.restoring) place.focused = args.id;
                try self.record(.window_opened, place_id, args.id);
            },
            .close_window => |id| {
                const window_idx = self.findWindowIndex(id) orelse return error.UnknownWindow;
                const place_id = self.windows.items[window_idx].place;
                const place = self.findPlace(place_id).?;
                removeWindowId(place, id);
                removeWindowFromLenses(place, id);
                if (place.focused == id) place.focused = lastWindow(place);
                var removed = self.windows.orderedRemove(window_idx);
                removed.deinit(self.allocator);
                try self.record(.window_closed, place_id, id);
            },
            .move_window => |args| {
                try self.moveWindow(args.window, args.place);
            },
            .restore_window => |args| {
                const window = self.findWindow(args.window) orelse return error.UnknownWindow;
                if (self.findPlace(args.place) == null) return error.UnknownPlace;
                const source = self.findPlace(window.place).?;
                removeWindowId(source, args.window);
                if (window.place != args.place) {
                    removeWindowFromLenses(source, args.window);
                    if (source.focused == args.window) source.focused = lastWindow(source);
                    window.place = args.place;
                }
                window.restore_index = args.index;
                // Insert keeping the place's restored windows in ascending
                // saved-index order, regardless of arrival order. Windows with
                // no restore_index (e.g. new ones) sort after.
                const target = self.findPlace(args.place).?;
                var pos: usize = target.windows.items.len;
                for (target.windows.items, 0..) |wid, i| {
                    const other = self.findWindowConst(wid) orelse continue;
                    const oidx = other.restore_index orelse continue;
                    if (oidx > args.index) {
                        pos = i;
                        break;
                    }
                }
                try target.windows.insert(self.allocator, pos, args.window);
                if (args.focused) target.focused = args.window;
                try self.record(.window_moved, args.place, args.window);
            },
            .move_window_to_adjacent_place => |args| {
                const window = self.findWindow(args.window) orelse return error.UnknownWindow;
                const source_id = window.place;
                const source_idx = self.findPlaceIndex(source_id).?;
                const target_id = self.adjacentPlaceId(source_id, args.direction) orelse target: {
                    const insert_idx = switch (args.direction) {
                        .previous => source_idx,
                        .next => source_idx + 1,
                    };
                    break :target try self.createPlaceAt(insert_idx, args.new_place_name);
                };
                try self.moveWindow(args.window, target_id);
            },
            .reorder_window => |args| {
                const window = self.findWindow(args.window) orelse return error.UnknownWindow;
                const place = self.findPlace(window.place).?;
                const idx = indexOf(place.windows.items, args.window).?;
                const target = switch (args.direction) {
                    .previous => if (idx == 0) return else idx - 1,
                    .next => if (idx + 1 == place.windows.items.len) return else idx + 1,
                };
                std.mem.swap(WindowId, &place.windows.items[idx], &place.windows.items[target]);
                try self.record(.window_reordered, place.id, args.window);
            },
            .focus_window => |id| {
                const window = self.findWindow(id) orelse return error.UnknownWindow;
                const place = self.findPlace(window.place).?;
                place.focused = id;
                self.active_place = window.place;
                try self.record(.window_focused, window.place, id);
            },
            .enter_lens => |lens| {
                const place = self.activePlace() orelse return error.NoActivePlace;
                try validateLens(place, lens);
                try place.lens_stack.append(self.allocator, lens);
                try self.record(.lens_entered, place.id, lensPrimaryWindow(lens));
            },
            .dismiss_lens => {
                const place = self.activePlace() orelse return error.NoActivePlace;
                if (place.lens_stack.items.len == 0) return error.NoActiveLens;
                const lens = place.lens_stack.pop().?;
                try self.record(.lens_dismissed, place.id, lensPrimaryWindow(lens));
            },
        }
    }

    pub fn activePlace(self: *Model) ?*Place {
        return self.findPlace(self.active_place orelse return null);
    }

    pub fn activeLens(self: *const Model) ?Lens {
        const place = self.findPlaceConst(self.active_place orelse return null) orelse return null;
        if (place.lens_stack.items.len == 0) return null;
        return place.lens_stack.items[place.lens_stack.items.len - 1];
    }

    pub fn project(self: *const Model, allocator: std.mem.Allocator, area: Rect) !std.ArrayList(Placement) {
        var placements: std.ArrayList(Placement) = .empty;
        errdefer placements.deinit(allocator);

        const place = self.findPlaceConst(self.active_place orelse return placements) orelse return placements;
        if (place.windows.items.len == 0) return placements;

        if (place.lens_stack.items.len > 0) {
            const lens = place.lens_stack.items[place.lens_stack.items.len - 1];
            switch (lens) {
                .focus => {
                    if (place.focused) |id| {
                        try placements.append(allocator, .{
                            .window = id,
                            .rect = area,
                            .focused = true,
                        });
                    }
                },
                .compare => |pair| {
                    const gap: i32 = 2;
                    const width = @divTrunc(area.width - gap, 2);
                    try placements.append(allocator, .{
                        .window = pair.left,
                        .rect = .{
                            .x = area.x,
                            .y = area.y,
                            .width = width,
                            .height = area.height,
                        },
                        .focused = place.focused == pair.left,
                    });
                    try placements.append(allocator, .{
                        .window = pair.right,
                        .rect = .{
                            .x = area.x + width + gap,
                            .y = area.y,
                            .width = area.width - width - gap,
                            .height = area.height,
                        },
                        .focused = place.focused == pair.right,
                    });
                },
            }
            return placements;
        }

        // Carousel base view: the focused window fills the place; the other
        // windows are left unplaced, so the adapter hides them. Super+Left/
        // Right change focus, sliding the carousel to an adjacent window.
        // Window-count and position indicators are drawn by the shell from
        // the IPC snapshot, not projected here.
        const focused = place.focused orelse place.windows.items[0];
        try placements.append(allocator, .{
            .window = focused,
            .rect = area,
            .focused = true,
        });
        return placements;
    }

    pub fn findPlace(self: *Model, id: PlaceId) ?*Place {
        for (self.places.items) |*place| {
            if (place.id == id) return place;
        }
        return null;
    }

    pub fn findPlaceConst(self: *const Model, id: PlaceId) ?*const Place {
        for (self.places.items) |*place| {
            if (place.id == id) return place;
        }
        return null;
    }

    pub fn adjacentPlaceId(self: *const Model, id: PlaceId, direction: Direction) ?PlaceId {
        const idx = self.findPlaceIndex(id) orelse return null;
        return switch (direction) {
            .previous => if (idx == 0) null else self.places.items[idx - 1].id,
            .next => if (idx + 1 == self.places.items.len) null else self.places.items[idx + 1].id,
        };
    }

    pub fn findWindow(self: *Model, id: WindowId) ?*Window {
        const idx = self.findWindowIndex(id) orelse return null;
        return &self.windows.items[idx];
    }

    pub fn findWindowConst(self: *const Model, id: WindowId) ?*const Window {
        for (self.windows.items) |*window| {
            if (window.id == id) return window;
        }
        return null;
    }

    pub fn updateWindowTitle(self: *Model, id: WindowId, title: []const u8) !bool {
        const window = self.findWindow(id) orelse return error.UnknownWindow;
        if (std.mem.eql(u8, window.title, title)) return false;
        const owned = try self.allocator.dupe(u8, title);
        self.allocator.free(window.title);
        window.title = owned;
        return true;
    }

    pub fn updateWindowAppId(self: *Model, id: WindowId, app_id: ?[]const u8) !bool {
        const window = self.findWindow(id) orelse return error.UnknownWindow;
        if (optionalStringEqual(window.app_id, app_id)) return false;
        const owned = if (app_id) |value| try self.allocator.dupe(u8, value) else null;
        if (window.app_id) |old| self.allocator.free(old);
        window.app_id = owned;
        return true;
    }

    fn findWindowIndex(self: *const Model, id: WindowId) ?usize {
        for (self.windows.items, 0..) |window, idx| {
            if (window.id == id) return idx;
        }
        return null;
    }

    fn findPlaceIndex(self: *const Model, id: PlaceId) ?usize {
        for (self.places.items, 0..) |place, idx| {
            if (place.id == id) return idx;
        }
        return null;
    }

    fn createPlaceAt(self: *Model, index: usize, name: []const u8) !PlaceId {
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        const id = self.next_place_id;
        try self.places.insert(self.allocator, index, .{
            .id = id,
            .name = owned_name,
        });
        self.next_place_id = id + 1;
        try self.record(.place_created, id, null);
        return id;
    }

    fn moveWindow(self: *Model, window_id: WindowId, target_id: PlaceId) !void {
        const window = self.findWindow(window_id) orelse return error.UnknownWindow;
        if (window.place == target_id) return;
        if (self.findPlace(target_id) == null) return error.UnknownPlace;

        const source_id = window.place;
        const source = self.findPlace(source_id).?;
        removeWindowId(source, window_id);
        removeWindowFromLenses(source, window_id);
        if (source.focused == window_id) source.focused = lastWindow(source);

        const target = self.findPlace(target_id).?;
        try target.windows.append(self.allocator, window_id);
        target.focused = window_id;
        window.place = target_id;
        try self.record(.window_moved, target_id, window_id);
    }

    fn record(self: *Model, action: JournalEntry.Kind, place: ?PlaceId, window: ?WindowId) !void {
        try self.journal.append(self.allocator, .{
            .sequence = self.next_sequence,
            .action = action,
            .place = place,
            .window = window,
        });
        self.next_sequence = self.next_sequence + 1;
    }
};

fn validateLens(place: *const Place, lens: Lens) !void {
    switch (lens) {
        .focus => |id| {
            if (indexOf(place.windows.items, id) == null) return error.WindowNotInActivePlace;
        },
        .compare => |pair| {
            if (pair.left == pair.right) return error.CompareNeedsTwoWindows;
            if (indexOf(place.windows.items, pair.left) == null or
                indexOf(place.windows.items, pair.right) == null)
            {
                return error.WindowNotInActivePlace;
            }
        },
    }
}

fn removeWindowId(place: *Place, id: WindowId) void {
    const idx = indexOf(place.windows.items, id) orelse return;
    _ = place.windows.orderedRemove(idx);
}

fn removeWindowFromLenses(place: *Place, id: WindowId) void {
    var write: usize = 0;
    for (place.lens_stack.items) |lens| {
        if (lensContains(lens, id)) continue;
        place.lens_stack.items[write] = lens;
        write += 1;
    }
    place.lens_stack.shrinkRetainingCapacity(write);
}

fn lensContains(lens: Lens, id: WindowId) bool {
    return switch (lens) {
        .focus => |focused| focused == id,
        .compare => |pair| pair.left == id or pair.right == id,
    };
}

fn lensPrimaryWindow(lens: Lens) WindowId {
    return switch (lens) {
        .focus => |id| id,
        .compare => |pair| pair.left,
    };
}

fn lastWindow(place: *const Place) ?WindowId {
    if (place.windows.items.len == 0) return null;
    return place.windows.items[place.windows.items.len - 1];
}

fn indexOf(items: []const WindowId, id: WindowId) ?usize {
    for (items, 0..) |item, idx| {
        if (item == id) return idx;
    }
    return null;
}

fn optionalStringEqual(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

fn inset(rect: Rect, amount: i32) Rect {
    return .{
        .x = rect.x + amount,
        .y = rect.y + amount,
        .width = @max(rect.width - amount * 2, 1),
        .height = @max(rect.height - amount * 2, 1),
    };
}

test "interruption preserves each place and resumes by identity" {
    var model = Model.init(std.testing.allocator);
    defer model.deinit();

    try model.apply(.{ .create_place = "river design" });
    try model.apply(.{ .open_window = .{ .id = 10, .title = "editor" } });
    try model.apply(.{ .open_window = .{ .id = 11, .title = "protocol docs" } });
    try model.apply(.{ .create_place = "incident" });
    try model.apply(.{ .enter_place = 2 });
    try model.apply(.{ .open_window = .{ .id = 20, .title = "logs" } });
    try model.apply(.{ .enter_place = 1 });

    try std.testing.expectEqual(@as(PlaceId, 1), model.active_place.?);
    try std.testing.expectEqual(@as(usize, 2), model.activePlace().?.windows.items.len);
    try std.testing.expectEqual(@as(WindowId, 11), model.activePlace().?.focused.?);
}

test "lenses are reversible views over stable place order" {
    var model = Model.init(std.testing.allocator);
    defer model.deinit();

    try model.apply(.{ .create_place = "design" });
    try model.apply(.{ .open_window = .{ .id = 1, .title = "editor" } });
    try model.apply(.{ .open_window = .{ .id = 2, .title = "docs" } });
    try model.apply(.{ .open_window = .{ .id = 3, .title = "terminal" } });

    const before = try std.testing.allocator.dupe(WindowId, model.activePlace().?.windows.items);
    defer std.testing.allocator.free(before);

    try model.apply(.{ .enter_lens = .{ .compare = .{ .left = 1, .right = 2 } } });
    var compare = try model.project(std.testing.allocator, .{
        .x = 0,
        .y = 0,
        .width = 1200,
        .height = 800,
    });
    defer compare.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), compare.items.len);

    try model.apply(.dismiss_lens);
    try std.testing.expectEqualSlices(WindowId, before, model.activePlace().?.windows.items);
    try std.testing.expect(model.activeLens() == null);
}

test "journal records intent in reducer order" {
    var model = Model.init(std.testing.allocator);
    defer model.deinit();

    try model.apply(.{ .create_place = "one" });
    try model.apply(.{ .open_window = .{ .id = 42, .title = "terminal" } });
    try model.apply(.{ .enter_lens = .{ .focus = 42 } });
    try model.apply(.dismiss_lens);

    try std.testing.expectEqual(@as(usize, 4), model.journal.items.len);
    try std.testing.expectEqual(JournalEntry.Kind.place_created, model.journal.items[0].action);
    try std.testing.expectEqual(JournalEntry.Kind.lens_dismissed, model.journal.items[3].action);
    try std.testing.expectEqual(@as(u64, 4), model.journal.items[3].sequence);
}

test "reordering changes base order and keeps focus" {
    var model = Model.init(std.testing.allocator);
    defer model.deinit();

    try model.apply(.{ .create_place = "main" });
    try model.apply(.{ .open_window = .{ .id = 1, .title = "one" } });
    try model.apply(.{ .open_window = .{ .id = 2, .title = "two" } });
    try model.apply(.{ .open_window = .{ .id = 3, .title = "three" } });

    try model.apply(.{ .reorder_window = .{ .window = 3, .direction = .previous } });
    try std.testing.expectEqualSlices(WindowId, &.{ 1, 3, 2 }, model.activePlace().?.windows.items);
    try std.testing.expectEqual(@as(WindowId, 3), model.activePlace().?.focused.?);
    try std.testing.expectEqual(JournalEntry.Kind.window_reordered, model.journal.items[4].action);

    try model.apply(.{ .reorder_window = .{ .window = 3, .direction = .next } });
    try std.testing.expectEqualSlices(WindowId, &.{ 1, 2, 3 }, model.activePlace().?.windows.items);
}

test "reordering stops at place boundaries" {
    var model = Model.init(std.testing.allocator);
    defer model.deinit();

    try model.apply(.{ .create_place = "main" });
    try model.apply(.{ .open_window = .{ .id = 1, .title = "one" } });
    try model.apply(.{ .open_window = .{ .id = 2, .title = "two" } });

    const journal_len = model.journal.items.len;
    try model.apply(.{ .reorder_window = .{ .window = 1, .direction = .previous } });
    try model.apply(.{ .reorder_window = .{ .window = 2, .direction = .next } });

    try std.testing.expectEqualSlices(WindowId, &.{ 1, 2 }, model.activePlace().?.windows.items);
    try std.testing.expectEqual(journal_len, model.journal.items.len);
}

test "adjacent navigation stops at vertical boundaries" {
    var model = Model.init(std.testing.allocator);
    defer model.deinit();

    try model.apply(.{ .create_place = "one" });
    try model.apply(.{ .create_place = "two" });
    const journal_len = model.journal.items.len;

    try model.apply(.{ .enter_adjacent_place = .previous });
    try std.testing.expectEqual(@as(PlaceId, 1), model.active_place.?);
    try std.testing.expectEqual(journal_len, model.journal.items.len);

    try model.apply(.{ .enter_adjacent_place = .next });
    try std.testing.expectEqual(@as(PlaceId, 2), model.active_place.?);
    try model.apply(.{ .enter_adjacent_place = .next });
    try std.testing.expectEqual(@as(PlaceId, 2), model.active_place.?);
}

test "moving past a vertical edge creates an ordered place" {
    var model = Model.init(std.testing.allocator);
    defer model.deinit();

    try model.apply(.{ .create_place = "middle" });
    try model.apply(.{ .open_window = .{ .id = 1, .title = "terminal" } });

    try model.apply(.{ .move_window_to_adjacent_place = .{
        .window = 1,
        .direction = .previous,
        .new_place_name = "above",
    } });

    try std.testing.expectEqual(@as(usize, 2), model.places.items.len);
    try std.testing.expectEqualStrings("above", model.places.items[0].name);
    try std.testing.expectEqualStrings("middle", model.places.items[1].name);
    try std.testing.expectEqual(@as(usize, 0), model.places.items[1].windows.items.len);
    try std.testing.expectEqual(@as(PlaceId, model.places.items[0].id), model.findWindowConst(1).?.place);

    try model.apply(.{ .move_window_to_adjacent_place = .{
        .window = 1,
        .direction = .next,
        .new_place_name = "unused",
    } });
    try std.testing.expectEqual(@as(usize, 2), model.places.items.len);
    try std.testing.expectEqual(@as(PlaceId, 1), model.findWindowConst(1).?.place);
}

test "moving below the last place appends and preserves the empty source" {
    var model = Model.init(std.testing.allocator);
    defer model.deinit();

    try model.apply(.{ .create_place = "top" });
    try model.apply(.{ .open_window = .{ .id = 1, .title = "terminal" } });
    try model.apply(.{ .move_window_to_adjacent_place = .{
        .window = 1,
        .direction = .next,
        .new_place_name = "below",
    } });

    try std.testing.expectEqualStrings("top", model.places.items[0].name);
    try std.testing.expectEqualStrings("below", model.places.items[1].name);
    try std.testing.expectEqual(@as(usize, 0), model.places.items[0].windows.items.len);
    try std.testing.expectEqual(model.places.items[1].id, model.findWindowConst(1).?.place);
}

test "window metadata updates do not enter the intent journal" {
    var model = Model.init(std.testing.allocator);
    defer model.deinit();
    try model.apply(.{ .create_place = "main" });
    try model.apply(.{ .open_window = .{ .id = 1, .title = "window" } });
    const journal_len = model.journal.items.len;

    try std.testing.expect(try model.updateWindowTitle(1, "terminal"));
    try std.testing.expect(!(try model.updateWindowTitle(1, "terminal")));
    try std.testing.expect(try model.updateWindowAppId(1, "Alacritty"));
    try std.testing.expect(!(try model.updateWindowAppId(1, "Alacritty")));
    try std.testing.expect(try model.updateWindowAppId(1, null));
    try std.testing.expectEqual(journal_len, model.journal.items.len);
}

test "restore rebuilds saved order and focus regardless of arrival order" {
    var model = Model.init(std.testing.allocator);
    defer model.deinit();
    try model.apply(.{ .create_place = "active" }); // id 1, becomes active
    try model.apply(.{ .create_place = "target" }); // id 2

    model.restoring = true;
    // Windows re-announced into the active place in scrambled order.
    try model.apply(.{ .open_window = .{ .id = 30, .title = "c" } });
    try model.apply(.{ .open_window = .{ .id = 10, .title = "a" } });
    try model.apply(.{ .open_window = .{ .id = 20, .title = "b" } });
    // open_window must not steal a place's focus while restoring.
    try std.testing.expect(model.findPlace(1).?.focused == null);

    // Re-home into place 2 at saved indices 0,1,2 (20 focused), arriving c,b,a.
    try model.apply(.{ .restore_window = .{ .window = 30, .place = 2, .index = 2, .focused = false } });
    try model.apply(.{ .restore_window = .{ .window = 20, .place = 2, .index = 1, .focused = true } });
    try model.apply(.{ .restore_window = .{ .window = 10, .place = 2, .index = 0, .focused = false } });

    const target = model.findPlace(2).?;
    try std.testing.expectEqualSlices(WindowId, &.{ 10, 20, 30 }, target.windows.items);
    try std.testing.expectEqual(@as(WindowId, 20), target.focused.?);
    try std.testing.expectEqual(@as(usize, 0), model.findPlace(1).?.windows.items.len);
}

test "removing a place moves its windows to a neighbor; the last place stays" {
    var model = Model.init(std.testing.allocator);
    defer model.deinit();
    try model.apply(.{ .create_place = "one" }); // id 1
    try model.apply(.{ .open_window = .{ .id = 1, .title = "a" } });
    try model.apply(.{ .create_place = "two" }); // id 2
    try model.apply(.{ .enter_place = 2 });
    try model.apply(.{ .open_window = .{ .id = 2, .title = "b" } });
    try model.apply(.{ .open_window = .{ .id = 3, .title = "c" } });

    // remove the active place; windows fold into the previous place, active follows
    try model.apply(.{ .remove_place = 2 });
    try std.testing.expectEqual(@as(usize, 1), model.places.items.len);
    try std.testing.expectEqual(@as(PlaceId, 1), model.active_place.?);
    try std.testing.expectEqualSlices(WindowId, &.{ 1, 2, 3 }, model.findPlace(1).?.windows.items);
    try std.testing.expectEqual(@as(PlaceId, 1), model.findWindowConst(2).?.place);

    // removing the last remaining place is a no-op
    try model.apply(.{ .remove_place = 1 });
    try std.testing.expectEqual(@as(usize, 1), model.places.items.len);
}
