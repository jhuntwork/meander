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
};

/// Window widths are fractions of the place's usable width. A width of 1
/// fills the screen, so a place where nothing was resized behaves like the
/// original carousel.
pub const min_width: f32 = 0.15;
pub const max_width: f32 = 1.0;

/// Widths that keyboard cycling steps through and pointer resizing snaps to.
pub const width_presets = [_]f32{ 1.0 / 3.0, 0.5, 2.0 / 3.0, 1.0 };

const width_epsilon: f32 = 0.004;

pub fn clampWidth(width: f32) f32 {
    if (std.math.isNan(width)) return max_width;
    return std.math.clamp(width, min_width, max_width);
}

/// Snap `width` to a preset when it lies within `tolerance` of one.
pub fn snapWidth(width: f32, tolerance: f32) f32 {
    for (width_presets) |preset| {
        if (@abs(width - preset) <= tolerance) return preset;
    }
    return clampWidth(width);
}

fn widthsEqual(a: f32, b: f32) bool {
    return @abs(a - b) < width_epsilon;
}

/// Saved widths of a pair made by `pair_window`, so toggling it again can
/// put them back.
pub const PairRestore = struct {
    first: WindowId,
    second: WindowId,
    first_width: f32,
    second_width: f32,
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
    /// Set a window's width as a fraction of the usable output width. The
    /// value is clamped to [min_width, max_width]; callers snap if they want.
    set_window_width: struct {
        window: WindowId,
        width: f32,
    },
    /// Step a window's width to the next or previous preset. With `wrap`,
    /// stepping past either end continues from the other end.
    cycle_window_width: struct {
        window: WindowId,
        direction: Direction,
        wrap: bool = true,
    },
    /// Show the window and its neighbour (the next one, or the previous one
    /// for the last window) at half width each. Applied again to the same
    /// unchanged pair, it restores their earlier widths.
    pair_window: WindowId,
    /// Restore a window into a place at an exact index (used when rebuilding
    /// a saved layout after a WM restart). Unlike move_window it inserts at a
    /// position rather than appending, and only sets the place's focus when
    /// `focused` is set — so saved order and focus are reproduced exactly.
    restore_window: struct {
        window: WindowId,
        place: PlaceId,
        index: usize,
        focused: bool,
        width: f32 = 1.0,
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
    /// Draw the focus border. Set on the focused window only when more than
    /// one window is on screen, so a lone window looks as it always did.
    bordered: bool = false,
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
        window_resized,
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
    /// Left edge of the visible part of the strip, in screen widths from the
    /// strip's start. Kept so the strip scrolls only as far as it must to
    /// show the focused window in full.
    view: f32 = 0,
    pair_restore: ?PairRestore = null,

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
    /// Fraction of the usable output width; see `min_width`/`max_width`.
    width: f32 = 1.0,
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
    /// Pixels between adjacent windows in the strip. Set from config.
    gap: i32 = 0,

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
        try self.applyAction(action);
        for (self.places.items) |*place| settleView(place, self);
    }

    fn applyAction(self: *Model, action: Action) !void {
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
                // A new window takes the focused window's width and opens
                // just after it. While restoring, windows append at width 1
                // and restore_window puts them back where they were.
                var width: f32 = 1.0;
                var insert_at = place.windows.items.len;
                if (!self.restoring) {
                    if (place.focused) |fid| {
                        if (self.findWindowConst(fid)) |focused| width = focused.width;
                        if (indexOf(place.windows.items, fid)) |idx| insert_at = idx + 1;
                    }
                }
                try self.windows.append(self.allocator, .{
                    .id = args.id,
                    .title = try self.allocator.dupe(u8, args.title),
                    .place = place_id,
                    .width = width,
                });
                try place.windows.insert(self.allocator, insert_at, args.id);
                if (!self.restoring) place.focused = args.id;
                try self.record(.window_opened, place_id, args.id);
            },
            .close_window => |id| {
                const window_idx = self.findWindowIndex(id) orelse return error.UnknownWindow;
                const place_id = self.windows.items[window_idx].place;
                const place = self.findPlace(place_id).?;
                const removed_at = removeWindowId(place, id);
                removeWindowFromLenses(place, id);
                if (place.focused == id) place.focused = neighbourAt(place, removed_at);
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
                const removed_at = removeWindowId(source, args.window);
                if (window.place != args.place) {
                    removeWindowFromLenses(source, args.window);
                    if (source.focused == args.window) source.focused = neighbourAt(source, removed_at);
                    window.place = args.place;
                }
                window.restore_index = args.index;
                window.width = clampWidth(args.width);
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
            .set_window_width => |args| {
                const window = self.findWindow(args.window) orelse return error.UnknownWindow;
                const width = clampWidth(args.width);
                if (widthsEqual(window.width, width)) return;
                window.width = width;
                try self.record(.window_resized, window.place, args.window);
            },
            .cycle_window_width => |args| {
                const window = self.findWindow(args.window) orelse return error.UnknownWindow;
                const width = nextPreset(window.width, args.direction, args.wrap) orelse return;
                if (widthsEqual(window.width, width)) return;
                window.width = width;
                try self.record(.window_resized, window.place, args.window);
            },
            .pair_window => |id| try self.pairWindow(id),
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
        const focused = place.focused orelse place.windows.items[0];

        if (place.lens_stack.items.len > 0) {
            switch (place.lens_stack.items[place.lens_stack.items.len - 1]) {
                .focus => {
                    try placements.append(allocator, .{
                        .window = focused,
                        .rect = area,
                        .focused = true,
                    });
                },
            }
            return placements;
        }

        // Strip base view: windows sit side by side at their widths and the
        // place's view decides which part of the strip is on screen. Windows
        // wholly off screen are left unplaced, so the adapter hides them.
        // Each window's slot is width * (area + gap) and the gap is taken
        // from its right edge, so a width-1 window fills the area exactly.
        const gap = @max(self.gap, 0);
        const slot: f32 = @floatFromInt(area.width + gap);
        var visible: usize = 0;
        var x: f32 = 0;
        for (place.windows.items) |id| {
            const width = self.windowWidth(id);
            if (stripSpan(x, width, place.view, slot, gap, area.width)) |_| visible += 1;
            x += width;
        }

        x = 0;
        for (place.windows.items) |id| {
            const width = self.windowWidth(id);
            defer x += width;
            const span = stripSpan(x, width, place.view, slot, gap, area.width) orelse continue;
            try placements.append(allocator, .{
                .window = id,
                .rect = .{
                    .x = area.x + span.left,
                    .y = area.y,
                    .width = span.right - span.left,
                    .height = area.height,
                },
                .focused = id == focused,
                .bordered = id == focused and visible > 1,
            });
        }
        return placements;
    }

    fn windowWidth(self: *const Model, id: WindowId) f32 {
        return if (self.findWindowConst(id)) |w| w.width else 1.0;
    }

    fn pairWindow(self: *Model, id: WindowId) !void {
        const window = self.findWindow(id) orelse return error.UnknownWindow;
        const place = self.findPlace(window.place).?;
        const items = place.windows.items;
        const idx = indexOf(items, id).?;
        if (items.len < 2) return;
        const partner_idx = if (idx + 1 < items.len) idx + 1 else idx - 1;
        const partner_id = items[partner_idx];
        const partner = self.findWindow(partner_id).?;

        if (place.pair_restore) |saved| {
            const same_pair = (saved.first == id and saved.second == partner_id) or
                (saved.first == partner_id and saved.second == id);
            if (same_pair and widthsEqual(window.width, 0.5) and widthsEqual(partner.width, 0.5)) {
                self.findWindow(saved.first).?.width = saved.first_width;
                self.findWindow(saved.second).?.width = saved.second_width;
                place.pair_restore = null;
                try self.record(.window_resized, place.id, id);
                return;
            }
        }

        place.pair_restore = .{
            .first = id,
            .second = partner_id,
            .first_width = window.width,
            .second_width = partner.width,
        };
        window.width = 0.5;
        partner.width = 0.5;
        // Start the view at the pair's left window so both are on screen.
        place.view = stripOffset(self, place, @min(idx, partner_idx));
        try self.record(.window_resized, place.id, id);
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
        const removed_at = removeWindowId(source, window_id);
        removeWindowFromLenses(source, window_id);
        if (source.focused == window_id) source.focused = neighbourAt(source, removed_at);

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
    }
}

/// Remove `id` from the place's order, returning the index it had.
fn removeWindowId(place: *Place, id: WindowId) ?usize {
    const idx = indexOf(place.windows.items, id) orelse return null;
    _ = place.windows.orderedRemove(idx);
    return idx;
}

/// The window that takes focus after the one at `removed_at` left: the one
/// that slid into its slot, else the one before it.
fn neighbourAt(place: *const Place, removed_at: ?usize) ?WindowId {
    const items = place.windows.items;
    if (items.len == 0) return null;
    const idx = removed_at orelse return items[items.len - 1];
    return items[@min(idx, items.len - 1)];
}

const Span = struct { left: i32, right: i32 };

/// Pixel span of a strip window starting at `x` screen widths, or null when
/// no part of it is on screen.
fn stripSpan(x: f32, width: f32, view: f32, slot: f32, gap: i32, area_width: i32) ?Span {
    const left: i32 = @intFromFloat(@round((x - view) * slot));
    const right: i32 = @as(i32, @intFromFloat(@round((x + width - view) * slot))) - gap;
    if (right <= left or right <= 0 or left >= area_width) return null;
    return .{ .left = left, .right = right };
}

fn nextPreset(width: f32, direction: Direction, wrap: bool) ?f32 {
    switch (direction) {
        .next => {
            for (width_presets) |preset| {
                if (preset > width + width_epsilon) return preset;
            }
            return if (wrap) width_presets[0] else null;
        },
        .previous => {
            var i: usize = width_presets.len;
            while (i > 0) {
                i -= 1;
                if (width_presets[i] < width - width_epsilon) return width_presets[i];
            }
            return if (wrap) width_presets[width_presets.len - 1] else null;
        },
    }
}

/// Start of window `index` in the strip, in screen widths.
fn stripOffset(model: *const Model, place: *const Place, index: usize) f32 {
    var x: f32 = 0;
    for (place.windows.items[0..index]) |wid| {
        x += if (model.findWindowConst(wid)) |w| w.width else 1.0;
    }
    return x;
}

fn stripLength(model: *const Model, place: *const Place) f32 {
    return stripOffset(model, place, place.windows.items.len);
}

/// Scroll the place's view as little as possible so its focused window is
/// fully visible, then keep the view inside the strip. Working in screen
/// widths keeps this independent of the output size: with the gap counted
/// as part of each window's slot, the screen is exactly one unit wide.
fn settleView(place: *Place, model: *const Model) void {
    const items = place.windows.items;
    if (items.len == 0) {
        place.view = 0;
        return;
    }
    const focused = place.focused orelse items[0];
    if (indexOf(items, focused)) |idx| {
        const x = stripOffset(model, place, idx);
        const width = if (model.findWindowConst(focused)) |w| w.width else 1.0;
        if (width >= 1.0 - width_epsilon or x < place.view) {
            place.view = x;
        } else if (x + width > place.view + 1.0) {
            place.view = x + width - 1.0;
        }
    }
    const max_view = @max(stripLength(model, place) - 1.0, 0);
    place.view = std.math.clamp(place.view, 0, max_view);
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
    };
}

fn lensPrimaryWindow(lens: Lens) WindowId {
    return switch (lens) {
        .focus => |id| id,
    };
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

    try model.apply(.{ .set_window_width = .{ .window = 2, .width = 0.5 } });
    try model.apply(.{ .set_window_width = .{ .window = 3, .width = 0.5 } });
    try model.apply(.{ .enter_lens = .{ .focus = 3 } });
    var zoomed = try model.project(std.testing.allocator, .{
        .x = 0,
        .y = 0,
        .width = 1200,
        .height = 800,
    });
    defer zoomed.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), zoomed.items.len);
    try std.testing.expectEqual(@as(i32, 1200), zoomed.items[0].rect.width);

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

fn testModel(ids: []const WindowId) !Model {
    var model = Model.init(std.testing.allocator);
    errdefer model.deinit();
    try model.apply(.{ .create_place = "main" });
    for (ids) |id| try model.apply(.{ .open_window = .{ .id = id, .title = "w" } });
    return model;
}

const test_area: Rect = .{ .x = 0, .y = 30, .width = 1210, .height = 800 };

test "a lone full-width window fills the area with no border" {
    var model = try testModel(&.{ 1, 2 });
    defer model.deinit();
    model.gap = 10;

    var placements = try model.project(std.testing.allocator, test_area);
    defer placements.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), placements.items.len);
    try std.testing.expectEqual(@as(WindowId, 2), placements.items[0].window);
    try std.testing.expect(std.meta.eql(test_area, placements.items[0].rect));
    try std.testing.expect(!placements.items[0].bordered);
}

test "strip places windows side by side at their widths" {
    var model = try testModel(&.{ 1, 2, 3 });
    defer model.deinit();
    model.gap = 10;
    try model.apply(.{ .focus_window = 1 });
    try model.apply(.{ .set_window_width = .{ .window = 1, .width = 0.5 } });
    try model.apply(.{ .set_window_width = .{ .window = 2, .width = 0.5 } });

    var placements = try model.project(std.testing.allocator, test_area);
    defer placements.deinit(std.testing.allocator);
    // Slot = 1210 + 10 = 1220 px per screen width; window 3 starts off screen.
    try std.testing.expectEqual(@as(usize, 2), placements.items.len);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 30, .width = 600, .height = 800 }, placements.items[0].rect);
    try std.testing.expectEqual(Rect{ .x = 610, .y = 30, .width = 600, .height = 800 }, placements.items[1].rect);
    try std.testing.expect(placements.items[0].focused and placements.items[0].bordered);
    try std.testing.expect(!placements.items[1].focused and !placements.items[1].bordered);
}

test "the view scrolls only as far as the focused window needs" {
    var model = try testModel(&.{ 1, 2, 3 });
    defer model.deinit();
    for ([_]WindowId{ 1, 2, 3 }) |id| {
        try model.apply(.{ .set_window_width = .{ .window = id, .width = 0.5 } });
    }
    try model.apply(.{ .focus_window = 3 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), model.activePlace().?.view, 0.001);
    try model.apply(.{ .focus_window = 2 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), model.activePlace().?.view, 0.001);
    try model.apply(.{ .focus_window = 1 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), model.activePlace().?.view, 0.001);
}

test "new windows open after the focused one at its width" {
    var model = try testModel(&.{ 1, 2 });
    defer model.deinit();
    try model.apply(.{ .focus_window = 1 });
    try model.apply(.{ .set_window_width = .{ .window = 1, .width = 1.0 / 3.0 } });
    try model.apply(.{ .open_window = .{ .id = 3, .title = "new" } });

    try std.testing.expectEqualSlices(WindowId, &.{ 1, 3, 2 }, model.activePlace().?.windows.items);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 3.0), model.findWindowConst(3).?.width, 0.001);
    try std.testing.expectEqual(@as(WindowId, 3), model.activePlace().?.focused.?);
}

test "closing the focused window focuses its neighbour" {
    var model = try testModel(&.{ 1, 2, 3 });
    defer model.deinit();
    try model.apply(.{ .focus_window = 2 });
    try model.apply(.{ .close_window = 2 });
    try std.testing.expectEqual(@as(WindowId, 3), model.activePlace().?.focused.?);
    try model.apply(.{ .close_window = 3 });
    try std.testing.expectEqual(@as(WindowId, 1), model.activePlace().?.focused.?);
}

test "width cycling steps through presets" {
    var model = try testModel(&.{1});
    defer model.deinit();
    try model.apply(.{ .cycle_window_width = .{ .window = 1, .direction = .next } });
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 3.0), model.findWindowConst(1).?.width, 0.001);
    try model.apply(.{ .cycle_window_width = .{ .window = 1, .direction = .next } });
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), model.findWindowConst(1).?.width, 0.001);
    try model.apply(.{ .cycle_window_width = .{ .window = 1, .direction = .previous, .wrap = false } });
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 3.0), model.findWindowConst(1).?.width, 0.001);
    const journal_len = model.journal.items.len;
    try model.apply(.{ .cycle_window_width = .{ .window = 1, .direction = .previous, .wrap = false } });
    try std.testing.expectEqual(journal_len, model.journal.items.len);
    try std.testing.expectEqual(JournalEntry.Kind.window_resized, model.journal.items[journal_len - 1].action);
}

test "widths are clamped and snap to presets on request" {
    try std.testing.expectEqual(min_width, clampWidth(0.01));
    try std.testing.expectEqual(max_width, clampWidth(3));
    try std.testing.expectEqual(@as(f32, 0.5), snapWidth(0.51, 0.02));
    try std.testing.expectApproxEqAbs(@as(f32, 0.45), snapWidth(0.45, 0.02), 0.0001);
}

test "pairing halves a window and its neighbour, and toggles back" {
    var model = try testModel(&.{ 1, 2, 3 });
    defer model.deinit();
    try model.apply(.{ .focus_window = 2 });
    try model.apply(.{ .set_window_width = .{ .window = 3, .width = 2.0 / 3.0 } });

    try model.apply(.{ .pair_window = 2 });
    try std.testing.expectEqual(@as(f32, 0.5), model.findWindowConst(2).?.width);
    try std.testing.expectEqual(@as(f32, 0.5), model.findWindowConst(3).?.width);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), model.activePlace().?.view, 0.001);

    var placements = try model.project(std.testing.allocator, test_area);
    defer placements.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), placements.items.len);

    try model.apply(.{ .pair_window = 2 });
    try std.testing.expectEqual(@as(f32, 1.0), model.findWindowConst(2).?.width);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0 / 3.0), model.findWindowConst(3).?.width, 0.001);
}

test "pairing the last window pairs it with the one before" {
    var model = try testModel(&.{ 1, 2 });
    defer model.deinit();
    try model.apply(.{ .pair_window = 2 });
    try std.testing.expectEqual(@as(f32, 0.5), model.findWindowConst(1).?.width);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), model.activePlace().?.view, 0.001);
}

test "a changed pair is paired again rather than restored" {
    var model = try testModel(&.{ 1, 2 });
    defer model.deinit();
    try model.apply(.{ .focus_window = 1 });
    try model.apply(.{ .pair_window = 1 });
    try model.apply(.{ .set_window_width = .{ .window = 1, .width = 2.0 / 3.0 } });
    try model.apply(.{ .pair_window = 1 });
    try std.testing.expectEqual(@as(f32, 0.5), model.findWindowConst(1).?.width);
    try std.testing.expectEqual(@as(f32, 0.5), model.findWindowConst(2).?.width);
}

test "restore_window brings back a saved width" {
    var model = try testModel(&.{});
    defer model.deinit();
    model.restoring = true;
    try model.apply(.{ .open_window = .{ .id = 5, .title = "w" } });
    try model.apply(.{ .restore_window = .{ .window = 5, .place = 1, .index = 0, .focused = true, .width = 0.5 } });
    try std.testing.expectEqual(@as(f32, 0.5), model.findWindowConst(5).?.width);
}
