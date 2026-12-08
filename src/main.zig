const std = @import("std");
const mere = @import("mere_core");
const core = mere.core;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var model = core.Model.init(allocator);
    defer model.deinit();

    try model.apply(.{ .create_place = "river design" });
    try model.apply(.{ .open_window = .{ .id = 1, .title = "editor" } });
    try model.apply(.{ .open_window = .{ .id = 2, .title = "protocol" } });
    try model.apply(.{ .open_window = .{ .id = 3, .title = "terminal" } });
    try printState(&model, allocator, "strip");

    try model.apply(.{ .focus_window = 1 });
    try model.apply(.{ .pair_window = 1 });
    try printState(&model, allocator, "pair");

    try model.apply(.{ .pair_window = 1 });
    try model.apply(.{ .create_place = "interruption" });
    try model.apply(.{ .enter_place = 2 });
    try model.apply(.{ .open_window = .{ .id = 4, .title = "incident logs" } });
    try printState(&model, allocator, "interruption");

    try model.apply(.{ .enter_place = 1 });
    try printState(&model, allocator, "resumed");

    std.debug.print("\njournal:\n", .{});
    for (model.journal.items) |entry| {
        std.debug.print("  {d}: {s} place={?d} window={?d}\n", .{
            entry.sequence,
            @tagName(entry.action),
            entry.place,
            entry.window,
        });
    }
}

fn printState(model: *const core.Model, allocator: std.mem.Allocator, label: []const u8) !void {
    var placements = try model.project(allocator, .{
        .x = 0,
        .y = 0,
        .width = 1440,
        .height = 900,
    });
    defer placements.deinit(allocator);

    const place = model.findPlaceConst(model.active_place.?).?;
    std.debug.print("\n{s}: place \"{s}\"\n", .{ label, place.name });
    for (placements.items) |placement| {
        const window = model.findWindowConst(placement.window).?;
        std.debug.print("  {d} \"{s}\" at {d},{d} {d}x{d}{s}\n", .{
            window.id,
            window.title,
            placement.rect.x,
            placement.rect.y,
            placement.rect.width,
            placement.rect.height,
            if (placement.focused) " focused" else "",
        });
    }
}
