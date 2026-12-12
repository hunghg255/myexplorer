//! myexplorer: a native file explorer built with myzig.
//!
//!     zig build                                 # zig-out/bin/myexplorer (+ the index service on Windows)
//!     zig build run                             # run it
//!     zig build test                            # unit and view tests (offscreen)
//!     zig build lines                           # every .zig file is at most 600 lines
//!     zig build -Dtarget=x86_64-windows-gnu     # the Windows app, from any machine
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug information");
    const win32_res = b.option([]const u8, "win32-res", "A compiled resource file (.res) to link on Windows");
    const windows_gui = b.option(bool, "windows-gui", "A Windows app without a console") orelse false;
    const is_windows = target.result.os.tag == .windows;

    const dep = b.dependency("myzig", .{ .target = target, .optimize = optimize });
    const myzig = dep.module("myzig");
    const mainthread = dep.module("mainthread");

    const options = b.addOptions();
    options.addOption([]const u8, "version", "0.5.0");

    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        .imports = &.{
            .{ .name = "myzig", .module = myzig },
            .{ .name = "mainthread", .module = mainthread },
        },
    });
    root.addOptions("build_options", options);
    const updater_mod = b.createModule(.{
        .root_source_file = dep.path("plugins/updater/src/updater.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "myzig", .module = myzig }, .{ .name = "mainthread", .module = mainthread } },
    });
    root.addImport("updater", updater_mod);
    if (win32_res) |res| if (is_windows) root.addObjectFile(.{ .cwd_relative = res });

    const exe = b.addExecutable(.{ .name = "myexplorer", .root_module = root });
    if (windows_gui) exe.subsystem = .windows;
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run myexplorer").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = root });
    const test_step = b.step("test", "Run unit and view tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // The quick-search index service (Windows only).
    const service_mod = b.createModule(.{
        .root_source_file = b.path("src/service_main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{.{ .name = "mainthread", .module = mainthread }},
    });
    service_mod.addOptions("build_options", options);
    if (is_windows) b.installArtifact(b.addExecutable(.{ .name = "MyExplorerIndexService", .root_module = service_mod }));
    const service_tests = b.addTest(.{ .root_module = service_mod });
    b.step("test-service", "Run the quick-search and index service tests").dependOn(&b.addRunArtifact(service_tests).step);

    const lines = b.addExecutable(.{
        .name = "lines",
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/lines.zig"), .target = b.graph.host }),
    });
    const check = b.addRunArtifact(lines);
    check.setCwd(b.path("."));
    b.step("lines", "Check that every file is at most 600 lines").dependOn(&check.step);
}
