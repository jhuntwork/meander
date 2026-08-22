pub const core = @import("core.zig");
pub const ipc = @import("ipc.zig");
pub const river_adapter = @import("river_adapter.zig");
pub const persist = @import("persist.zig");

test {
    _ = core;
    _ = ipc;
    _ = river_adapter;
    _ = persist;
}
