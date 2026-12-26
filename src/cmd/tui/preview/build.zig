//! Builds the preview of a component (`termancy tui dev <component>`), which writes this file
//! again each time. `preview.zon` says which component, and where its source is.

const std = @import("std");
const preview = @import("preview.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const termancy = b.dependency("termancy", .{ .target = target, .optimize = optimize });
    const tui: std.Build.Module.Import = .{ .name = "tui", .module = termancy.module("tui") };
    const options = b.addOptions();
    options.addOption([]const u8, "name", preview.name);
    const exe = b.addExecutable(.{ .name = preview.name, .root_module = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            tui,
            .{ .name = "options", .module = options.createModule() },
            .{ .name = "demos", .module = b.createModule(.{
                .root_source_file = b.path("demos.zig"),
                .imports = &.{tui},
            }) },
            .{ .name = "component", .module = b.createModule(.{
                .root_source_file = .{ .cwd_relative = preview.source },
                .imports = &.{tui},
            }) },
        },
    }) });
    b.installArtifact(exe);
}
