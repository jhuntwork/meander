const std = @import("std");
const Scanner = @import("wayland").Scanner;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const core = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "meander-sim",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "mere_core", .module = core },
            },
        }),
    });
    b.installArtifact(exe);

    const scanner = Scanner.create(b, .{});
    scanner.addCustomProtocol(b.path("protocol/river-window-management-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-xkb-bindings-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-layer-shell-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-input-management-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-libinput-config-v1.xml"));
    scanner.generate("river_window_manager_v1", 5);
    scanner.generate("river_xkb_bindings_v1", 2);
    scanner.generate("river_layer_shell_v1", 1);
    scanner.generate("river_input_manager_v1", 2);
    scanner.generate("river_libinput_config_v1", 2);

    const wayland = b.createModule(.{ .root_source_file = scanner.result });
    const xkbcommon = b.dependency("xkbcommon", .{}).module("xkbcommon");
    const wm_module = b.createModule(.{
        .root_source_file = b.path("src/wm.zig"),
        .target = target,
        .optimize = optimize,
        // wayland-client and xkbcommon are C libraries and wm.zig calls libc
        // directly (execvp). Linking libc also makes std.posix.errno resolve
        // to the libc variant, which accepts the c_int returns of the
        // wl_display_* wrappers in zig-wayland.
        .link_libc = true,
        .imports = &.{
            .{ .name = "mere_core", .module = core },
            .{ .name = "wayland", .module = wayland },
            .{ .name = "xkbcommon", .module = xkbcommon },
        },
    });
    wm_module.linkSystemLibrary("wayland-client", .{});
    wm_module.linkSystemLibrary("xkbcommon", .{});

    const wm = b.addExecutable(.{
        .name = "meander",
        .root_module = wm_module,
    });
    b.installArtifact(wm);

    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run the interaction simulator").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = core });
    const run_tests = b.addRunArtifact(tests);
    const config_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/config.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const run_config_tests = b.addRunArtifact(config_tests);
    const test_step = b.step("test", "Run model, projection and config tests");
    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&run_config_tests.step);
}
