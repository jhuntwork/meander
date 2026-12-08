const std = @import("std");
const core = @import("core.zig");

pub const WindowHandle = u32;

pub const RiverWindow = struct {
    handle: WindowHandle,
    id: core.WindowId,
    width: i32 = 0,
    height: i32 = 0,
};

/// Tiled edges of a window, protocol-neutral so the adapter stays testable
/// without the Wayland bindings. Maps to river_window_v1's edges bitfield.
pub const Edges = struct {
    top: bool = false,
    bottom: bool = false,
    left: bool = false,
    right: bool = false,
};

pub const ManageOp = union(enum) {
    propose_dimensions: struct {
        handle: WindowHandle,
        width: i32,
        height: i32,
    },
    /// Inform the window it is part of a tiled layout. Clients (foot, GTK/Qt)
    /// use this to fill the tile exactly and drop CSD shadows/rounded corners
    /// on tiled edges. Without it, cell-grid terminals round their surface
    /// down to whole cells and leave a gap the compositor paints black.
    set_tiled: struct {
        handle: WindowHandle,
        edges: Edges,
    },
    focus: WindowHandle,
    clear_focus,
    close: WindowHandle,
    exit_session,
    use_ssd: WindowHandle,
    /// Grant a client's fullscreen request: the compositor takes over the
    /// window's geometry and clips it to the output. wm.zig supplies the
    /// output object and also informs the window it is fullscreen.
    fullscreen: WindowHandle,
    /// Return a window from fullscreen; the same manage cycle re-proposes its
    /// tiled dimensions via the normal placement path.
    exit_fullscreen: WindowHandle,
};

pub const RenderOp = union(enum) {
    position: struct {
        handle: WindowHandle,
        x: i32,
        y: i32,
    },
    show: WindowHandle,
    hide: WindowHandle,
    raise: WindowHandle,
    /// Turn the focus border on or off. wm.zig supplies width and colour.
    border: struct {
        handle: WindowHandle,
        enabled: bool,
    },
};

/// Protocol-independent bridge between River's transaction phases and the
/// canonical desktop model.
///
/// A Wayland implementation will translate protocol callbacks into these
/// methods and translate returned operations into River requests. Keeping this
/// object free of proxy types makes the policy and phase ordering testable
/// without a compositor.
pub const Adapter = struct {
    allocator: std.mem.Allocator,
    model: *core.Model,
    windows: std.ArrayList(RiverWindow) = .empty,
    pending_actions: std.ArrayList(core.Action) = .empty,
    pending_closes: std.ArrayList(WindowHandle) = .empty,
    pending_ssd: std.ArrayList(WindowHandle) = .empty,
    exit_requested: bool = false,
    projection_dirty: bool = false,
    output: core.Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 },
    /// The window a client asked to render fullscreen, if any. Transient
    /// runtime state (not part of the carousel model / persisted layout): the
    /// compositor owns its geometry, so it overrides the normal projection.
    fullscreen_id: ?core.WindowId = null,
    /// Handle currently in the compositor's fullscreen state, tracked to emit
    /// the fullscreen/exit_fullscreen requests only on transitions.
    fullscreen_handle: ?WindowHandle = null,

    pub fn init(allocator: std.mem.Allocator, model: *core.Model) Adapter {
        return .{
            .allocator = allocator,
            .model = model,
        };
    }

    pub fn deinit(self: *Adapter) void {
        self.clearPendingActions();
        self.windows.deinit(self.allocator);
        self.pending_actions.deinit(self.allocator);
        self.pending_closes.deinit(self.allocator);
        self.pending_ssd.deinit(self.allocator);
    }

    pub fn setOutput(self: *Adapter, output: core.Rect) void {
        if (std.meta.eql(self.output, output)) return;
        self.output = output;
        self.projection_dirty = true;
    }

    /// Mark a window as requesting fullscreen. Overrides the normal projection
    /// until cleared. No-op if already the fullscreen window.
    pub fn setFullscreen(self: *Adapter, id: core.WindowId) void {
        if (self.fullscreen_id == id) return;
        self.fullscreen_id = id;
        self.projection_dirty = true;
    }

    /// Clear any fullscreen window, returning to the normal projection.
    pub fn clearFullscreen(self: *Adapter) void {
        if (self.fullscreen_id == null) return;
        self.fullscreen_id = null;
        self.projection_dirty = true;
    }

    /// If a fullscreen window is set and still exists, replace the projection
    /// with that single window filling the output (others are hidden). A
    /// fullscreen window whose client vanished clears the state.
    fn applyFullscreenOverride(self: *Adapter, allocator: std.mem.Allocator, placements: *std.ArrayList(core.Placement)) !void {
        const fid = self.fullscreen_id orelse return;
        if (self.findById(fid) == null) {
            self.fullscreen_id = null;
            return;
        }
        placements.clearRetainingCapacity();
        try placements.append(allocator, .{ .window = fid, .rect = self.output, .focused = true });
    }

    /// Force the next manage cycle to re-project even without a queued action.
    /// Used when a layer-shell surface releases keyboard focus, so the WM
    /// re-emits its focus op and returns focus to the active window.
    pub fn markDirty(self: *Adapter) void {
        self.projection_dirty = true;
    }

    pub fn discoverWindow(self: *Adapter, handle: WindowHandle, id: core.WindowId, title: []const u8) !void {
        if (self.findByHandle(handle) != null or self.findById(id) != null) {
            return error.WindowAlreadyExists;
        }
        try self.windows.append(self.allocator, .{ .handle = handle, .id = id });
        errdefer _ = self.windows.pop();
        try self.queue(.{
            .open_window = .{ .id = id, .title = title },
        });
    }

    pub fn closeWindow(self: *Adapter, handle: WindowHandle) !void {
        const idx = self.findIndexByHandle(handle) orelse return error.UnknownWindowHandle;
        const id = self.windows.items[idx].id;
        try self.queue(.{ .close_window = id });
        _ = self.windows.orderedRemove(idx);
    }

    pub fn updateDimensions(self: *Adapter, handle: WindowHandle, width: i32, height: i32) !void {
        const window = self.findByHandle(handle) orelse return error.UnknownWindowHandle;
        window.width = width;
        window.height = height;
    }

    pub fn queue(self: *Adapter, action: core.Action) !void {
        const owned = try cloneAction(self.allocator, action);
        errdefer deinitAction(self.allocator, owned);
        try self.pending_actions.append(self.allocator, owned);
        self.projection_dirty = true;
    }

    pub fn requestClose(self: *Adapter, handle: WindowHandle) !void {
        if (self.findByHandle(handle) == null) return error.UnknownWindowHandle;
        for (self.pending_closes.items) |pending| {
            if (pending == handle) return;
        }
        try self.pending_closes.append(self.allocator, handle);
    }

    pub fn requestExit(self: *Adapter) void {
        self.exit_requested = true;
    }

    /// Queue a server-side decoration request for the window. The adapter
    /// will emit a use_ssd op on the next manage cycle. Clients that only
    /// support CSD ignore this per the protocol; clients that support SSD
    /// drop their own decorations.
    pub fn requestSsd(self: *Adapter, handle: WindowHandle) !void {
        try self.pending_ssd.append(self.allocator, handle);
    }

    /// Apply state changes and compute River's window-management requests.
    pub fn manage(self: *Adapter, allocator: std.mem.Allocator) !std.ArrayList(ManageOp) {
        var ops: std.ArrayList(ManageOp) = .empty;
        errdefer ops.deinit(allocator);

        if (self.projection_dirty) {
            defer self.clearPendingActions();
            for (self.pending_actions.items) |action| try self.model.apply(action);

            var placements = try self.model.project(allocator, self.output);
            defer placements.deinit(allocator);
            try self.applyFullscreenOverride(allocator, &placements);

            var focused: ?WindowHandle = null;
            var fs_handle: ?WindowHandle = null;
            for (placements.items) |placement| {
                const window = self.findById(placement.window) orelse continue;
                const is_fullscreen = self.fullscreen_id != null and placement.window == self.fullscreen_id.?;
                if (is_fullscreen) {
                    // The compositor owns a fullscreen window's geometry:
                    // propose_dimensions/set_tiled are ignored, so skip them.
                    fs_handle = window.handle;
                } else {
                    try ops.append(allocator, .{
                        .propose_dimensions = .{
                            .handle = window.handle,
                            .width = placement.rect.width,
                            .height = placement.rect.height,
                        },
                    });
                    // Every placed window fills its slot in the strip, so it
                    // is tiled on all four edges.
                    try ops.append(allocator, .{
                        .set_tiled = .{
                            .handle = window.handle,
                            .edges = .{ .top = true, .bottom = true, .left = true, .right = true },
                        },
                    });
                }
                if (placement.focused) focused = window.handle;
            }
            // Drive the fullscreen state machine on transitions only. A window
            // leaving fullscreen gets exit_fullscreen here and its normal
            // propose_dimensions above in the same manage sequence.
            if (self.fullscreen_handle) |prev| {
                const still = fs_handle != null and fs_handle.? == prev;
                if (!still and self.findByHandle(prev) != null) {
                    try ops.append(allocator, .{ .exit_fullscreen = prev });
                }
            }
            if (fs_handle) |handle| {
                if (self.fullscreen_handle == null or self.fullscreen_handle.? != handle) {
                    try ops.append(allocator, .{ .fullscreen = handle });
                }
            }
            self.fullscreen_handle = fs_handle;
            if (focused) |handle| {
                try ops.append(allocator, .{ .focus = handle });
            } else {
                try ops.append(allocator, .clear_focus);
            }
            self.projection_dirty = false;
        }

        for (self.pending_closes.items) |handle| {
            try ops.append(allocator, .{ .close = handle });
        }
        self.pending_closes.clearRetainingCapacity();

        for (self.pending_ssd.items) |handle| {
            try ops.append(allocator, .{ .use_ssd = handle });
        }
        self.pending_ssd.clearRetainingCapacity();

        if (self.exit_requested) {
            try ops.append(allocator, .exit_session);
            self.exit_requested = false;
        }

        return ops;
    }

    /// Compute rendering-only requests from the same canonical projection.
    pub fn render(self: *Adapter, allocator: std.mem.Allocator) !std.ArrayList(RenderOp) {
        var ops: std.ArrayList(RenderOp) = .empty;
        errdefer ops.deinit(allocator);

        var placements = try self.model.project(allocator, self.output);
        defer placements.deinit(allocator);
        try self.applyFullscreenOverride(allocator, &placements);

        for (self.windows.items) |window| {
            const placement = findPlacement(placements.items, window.id);
            if (placement) |item| {
                try ops.append(allocator, .{
                    .position = .{
                        .handle = window.handle,
                        .x = item.rect.x,
                        .y = item.rect.y,
                    },
                });
                try ops.append(allocator, .{ .show = window.handle });
                try ops.append(allocator, .{ .border = .{ .handle = window.handle, .enabled = item.bordered } });
                if (item.focused) try ops.append(allocator, .{ .raise = window.handle });
            } else {
                try ops.append(allocator, .{ .hide = window.handle });
            }
        }
        return ops;
    }

    fn findByHandle(self: *Adapter, handle: WindowHandle) ?*RiverWindow {
        const idx = self.findIndexByHandle(handle) orelse return null;
        return &self.windows.items[idx];
    }

    fn findById(self: *Adapter, id: core.WindowId) ?*RiverWindow {
        for (self.windows.items) |*window| {
            if (window.id == id) return window;
        }
        return null;
    }

    fn findIndexByHandle(self: *const Adapter, handle: WindowHandle) ?usize {
        for (self.windows.items, 0..) |window, idx| {
            if (window.handle == handle) return idx;
        }
        return null;
    }

    fn clearPendingActions(self: *Adapter) void {
        for (self.pending_actions.items) |action| {
            deinitAction(self.allocator, action);
        }
        self.pending_actions.clearRetainingCapacity();
    }
};

fn cloneAction(allocator: std.mem.Allocator, action: core.Action) !core.Action {
    return switch (action) {
        .create_place => |name| .{ .create_place = try allocator.dupe(u8, name) },
        .rename_place => |args| .{ .rename_place = .{
            .place = args.place,
            .name = try allocator.dupe(u8, args.name),
        } },
        .move_window_to_adjacent_place => |args| .{ .move_window_to_adjacent_place = .{
            .window = args.window,
            .direction = args.direction,
            .new_place_name = try allocator.dupe(u8, args.new_place_name),
        } },
        else => action,
    };
}

fn deinitAction(allocator: std.mem.Allocator, action: core.Action) void {
    switch (action) {
        .create_place => |name| allocator.free(name),
        .rename_place => |args| allocator.free(args.name),
        .move_window_to_adjacent_place => |args| allocator.free(args.new_place_name),
        else => {},
    }
}

fn findPlacement(placements: []const core.Placement, id: core.WindowId) ?core.Placement {
    for (placements) |placement| {
        if (placement.window == id) return placement;
    }
    return null;
}

test "manage mutates model while render only emits scene operations" {
    var model = core.Model.init(std.testing.allocator);
    defer model.deinit();
    try model.apply(.{ .create_place = "main" });

    var adapter = Adapter.init(std.testing.allocator, &model);
    defer adapter.deinit();
    adapter.setOutput(.{ .x = 0, .y = 0, .width = 1200, .height = 800 });

    try adapter.discoverWindow(100, 1, "editor");
    try adapter.discoverWindow(101, 2, "docs");
    try std.testing.expectEqual(@as(usize, 0), model.windows.items.len);

    var manage_ops = try adapter.manage(std.testing.allocator);
    defer manage_ops.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), model.windows.items.len);
    // Carousel base view: propose_dimensions + set_tiled for the focused
    // window plus one focus op. The unfocused window is left unplaced.
    try std.testing.expectEqual(@as(usize, 3), manage_ops.items.len);

    const journal_len = model.journal.items.len;
    var render_ops = try adapter.render(std.testing.allocator);
    defer render_ops.deinit(std.testing.allocator);
    try std.testing.expectEqual(journal_len, model.journal.items.len);
    // Focused window: position + show + border + raise (4). Unfocused
    // window: hide (1).
    try std.testing.expectEqual(@as(usize, 5), render_ops.items.len);
}

test "strip shows resized neighbours and hides the rest without changing membership" {
    var model = core.Model.init(std.testing.allocator);
    defer model.deinit();
    try model.apply(.{ .create_place = "main" });

    var adapter = Adapter.init(std.testing.allocator, &model);
    defer adapter.deinit();
    adapter.setOutput(.{ .x = 0, .y = 0, .width = 1200, .height = 800 });
    try adapter.discoverWindow(100, 1, "editor");
    try adapter.discoverWindow(101, 2, "docs");
    try adapter.discoverWindow(102, 3, "terminal");
    var initial_manage = try adapter.manage(std.testing.allocator);
    initial_manage.deinit(std.testing.allocator);

    try adapter.queue(.{ .focus_window = 1 });
    try adapter.queue(.{ .pair_window = 1 });
    var pair_manage = try adapter.manage(std.testing.allocator);
    pair_manage.deinit(std.testing.allocator);
    var render_ops = try adapter.render(std.testing.allocator);
    defer render_ops.deinit(std.testing.allocator);

    var shown: usize = 0;
    var hidden_terminal = false;
    var bordered_editor = false;
    for (render_ops.items) |op| {
        switch (op) {
            .show => shown += 1,
            .hide => |handle| hidden_terminal = hidden_terminal or handle == 102,
            .border => |b| bordered_editor = bordered_editor or (b.handle == 100 and b.enabled),
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 2), shown);
    try std.testing.expect(hidden_terminal);
    try std.testing.expect(bordered_editor);
    try std.testing.expectEqual(@as(usize, 3), model.activePlace().?.windows.items.len);
}

test "unchanged manage sequence emits no repeated projection requests" {
    var model = core.Model.init(std.testing.allocator);
    defer model.deinit();
    try model.apply(.{ .create_place = "main" });

    var adapter = Adapter.init(std.testing.allocator, &model);
    defer adapter.deinit();
    adapter.setOutput(.{ .x = 0, .y = 0, .width = 1200, .height = 800 });
    try adapter.discoverWindow(100, 1, "terminal");

    var first = try adapter.manage(std.testing.allocator);
    defer first.deinit(std.testing.allocator);
    // propose_dimensions + set_tiled + focus for the single placed window.
    try std.testing.expectEqual(@as(usize, 3), first.items.len);

    var unchanged = try adapter.manage(std.testing.allocator);
    defer unchanged.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), unchanged.items.len);
}

test "placed window is informed it is tiled on all edges" {
    var model = core.Model.init(std.testing.allocator);
    defer model.deinit();
    try model.apply(.{ .create_place = "main" });

    var adapter = Adapter.init(std.testing.allocator, &model);
    defer adapter.deinit();
    adapter.setOutput(.{ .x = 0, .y = 0, .width = 1200, .height = 800 });
    try adapter.discoverWindow(100, 1, "terminal");

    var ops = try adapter.manage(std.testing.allocator);
    defer ops.deinit(std.testing.allocator);

    var tiled: ?Edges = null;
    for (ops.items) |op| {
        if (op == .set_tiled) tiled = op.set_tiled.edges;
    }
    // A cell-grid terminal only fills its tile (no bottom gap) when told it is
    // tiled, so the carousel must mark every placed window tiled on all edges.
    try std.testing.expectEqual(Edges{ .top = true, .bottom = true, .left = true, .right = true }, tiled orelse return error.NoSetTiled);
}

test "fullscreen overrides projection and drives enter/exit transitions" {
    var model = core.Model.init(std.testing.allocator);
    defer model.deinit();
    try model.apply(.{ .create_place = "main" });

    var adapter = Adapter.init(std.testing.allocator, &model);
    defer adapter.deinit();
    adapter.setOutput(.{ .x = 0, .y = 0, .width = 1200, .height = 800 });
    // The last-opened window (id 2, handle 101) becomes the focused one, so
    // the carousel places it again once fullscreen is cleared.
    try adapter.discoverWindow(100, 1, "notes");
    try adapter.discoverWindow(101, 2, "player");

    // Enter fullscreen on the player (handle 101).
    adapter.setFullscreen(2);
    var enter = try adapter.manage(std.testing.allocator);
    defer enter.deinit(std.testing.allocator);

    var saw_fullscreen = false;
    for (enter.items) |op| {
        // The fullscreen window must not be sized/tiled by the WM.
        if (op == .propose_dimensions) try std.testing.expect(op.propose_dimensions.handle != 101);
        if (op == .set_tiled) try std.testing.expect(op.set_tiled.handle != 101);
        if (op == .fullscreen and op.fullscreen == 101) saw_fullscreen = true;
    }
    try std.testing.expect(saw_fullscreen);

    // Only the fullscreen window is shown; the other is hidden.
    var render = try adapter.render(std.testing.allocator);
    defer render.deinit(std.testing.allocator);
    var hid_notes = false;
    var showed_player = false;
    for (render.items) |op| {
        if (op == .hide and op.hide == 100) hid_notes = true;
        if (op == .show and op.show == 101) showed_player = true;
    }
    try std.testing.expect(hid_notes and showed_player);

    // Exiting fullscreen emits exit_fullscreen and re-proposes its dimensions
    // in the same manage sequence.
    adapter.clearFullscreen();
    var exit = try adapter.manage(std.testing.allocator);
    defer exit.deinit(std.testing.allocator);
    var saw_exit = false;
    var reproposed = false;
    for (exit.items) |op| {
        if (op == .exit_fullscreen and op.exit_fullscreen == 101) saw_exit = true;
        if (op == .propose_dimensions and op.propose_dimensions.handle == 101) reproposed = true;
    }
    try std.testing.expect(saw_exit and reproposed);
}

test "queued strings remain valid until the manage phase" {
    var model = core.Model.init(std.testing.allocator);
    defer model.deinit();
    try model.apply(.{ .create_place = "main" });

    var adapter = Adapter.init(std.testing.allocator, &model);
    defer adapter.deinit();

    var name = [_]u8{ 'w', 'o', 'r', 'k' };
    try adapter.queue(.{ .create_place = &name });
    @memset(&name, 'x');

    var ops = try adapter.manage(std.testing.allocator);
    defer ops.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("work", model.places.items[1].name);
}

test "queued adjacent place name remains valid until the manage phase" {
    var model = core.Model.init(std.testing.allocator);
    defer model.deinit();
    try model.apply(.{ .create_place = "main" });

    var adapter = Adapter.init(std.testing.allocator, &model);
    defer adapter.deinit();
    try adapter.discoverWindow(100, 1, "terminal");
    var initial = try adapter.manage(std.testing.allocator);
    initial.deinit(std.testing.allocator);

    var name = [_]u8{ 'b', 'e', 'l', 'o', 'w' };
    try adapter.queue(.{ .move_window_to_adjacent_place = .{
        .window = 1,
        .direction = .next,
        .new_place_name = &name,
    } });
    @memset(&name, 'x');

    var ops = try adapter.manage(std.testing.allocator);
    defer ops.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("below", model.places.items[1].name);
}

test "close and exit requests are emitted once during manage" {
    var model = core.Model.init(std.testing.allocator);
    defer model.deinit();
    try model.apply(.{ .create_place = "main" });

    var adapter = Adapter.init(std.testing.allocator, &model);
    defer adapter.deinit();
    try adapter.discoverWindow(100, 1, "terminal");
    var initial = try adapter.manage(std.testing.allocator);
    initial.deinit(std.testing.allocator);

    try adapter.requestClose(100);
    adapter.requestExit();
    var requested = try adapter.manage(std.testing.allocator);
    defer requested.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), requested.items.len);
    try std.testing.expect(requested.items[0] == .close);
    try std.testing.expect(requested.items[1] == .exit_session);

    var repeated = try adapter.manage(std.testing.allocator);
    defer repeated.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), repeated.items.len);
}

test "closed window dirties and updates canonical state" {
    var model = core.Model.init(std.testing.allocator);
    defer model.deinit();
    try model.apply(.{ .create_place = "main" });

    var adapter = Adapter.init(std.testing.allocator, &model);
    defer adapter.deinit();
    try adapter.discoverWindow(100, 1, "terminal");
    var initial = try adapter.manage(std.testing.allocator);
    initial.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), model.windows.items.len);

    try adapter.closeWindow(100);
    var closed = try adapter.manage(std.testing.allocator);
    defer closed.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), model.windows.items.len);
    try std.testing.expectEqual(@as(usize, 1), closed.items.len);
    try std.testing.expect(closed.items[0] == .clear_focus);
}
