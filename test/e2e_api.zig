//! End-to-end tests for `termancy cli init --from`: a project is written from a description of
//! an API, builds with its own `build.zig`, and passes its own tests; and its commands say the
//! right things to a server on the loopback (`test/api/`).

const std = @import("std");

const Case = struct {
    name: []const u8,
    from: []const u8,
    args: []const []const u8 = &.{},
    is_directory: bool = false,
    /// The files `from` refers to, for the build to know of them.
    others: []const []const u8 = &.{},
    tests: []const u8,
    /// Build it as its user would, too: with `zig build`, through its `build.zig`.
    is_built: bool = false,
    /// In place of the project's `src/client.zig`; it gets `login_hooks`.
    client: ?[]const u8 = null,
};

const cases = [_]Case{
    .{
        .name = "shop",
        .from = "test/api/shop.yaml",
        .others = &.{"test/api/types.yaml"},
        .tests = "test/api/openapi.zig",
        .is_built = true,
    },
    .{
        .name = "kiosk",
        .from = "test/api/kiosk.yaml",
        .tests = "test/api/swagger.zig",
    },
    .{
        .name = "club",
        .from = "test/api/club.yaml",
        .tests = "test/api/login.zig",
        .client = "test/api/login_client.zig",
        .is_built = true,
    },
    .{
        .name = "depot",
        .from = "test/api/proto",
        .args = &.{"--protocol=connect"},
        .is_directory = true,
        .others = &protos,
        .tests = "test/api/connect.zig",
    },
    .{
        .name = "depot_grpc",
        .from = "test/api/proto",
        .args = &.{"--protocol=grpc"},
        .is_directory = true,
        .others = &protos,
        .tests = "test/api/grpc.zig",
    },
    .{
        // `.http`, as there are rules.
        .name = "depot_rest",
        .from = "test/api/proto",
        .is_directory = true,
        .others = &protos,
        .tests = "test/api/rest.zig",
    },
};

const protos = [_][]const u8{
    "test/api/proto/depot/v1/depot.proto",
    "test/api/proto/common/money.proto",
};

/// `modules` are what a project imports, for this machine.
pub fn addCases(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    modules: []const std.Build.Module.Import,
    step: *std.Build.Step,
) void {
    for (cases) |case| {
        const init = b.addRunArtifact(exe);
        init.setName(b.fmt("e2e: cli init --from {s}", .{case.from}));
        init.clearEnvironment();
        init.addArgs(&.{ "cli", "init", case.name, "--force" });
        init.addPrefixedDirectoryArg("--module-path=", b.path("."));
        init.addArgs(case.args);
        if (case.is_directory)
            init.addPrefixedDirectoryArg("--from=", b.path(case.from))
        else
            init.addPrefixedFileArg("--from=", b.path(case.from));
        for (case.others) |other| init.addFileInput(b.path(other));
        const project = init.addPrefixedOutputDirectoryArg("--dir=", case.name);
        init.expectExitCode(0);
        // What the generator leaves out of these, which its own tests check.
        _ = init.captureStdErr(.{});

        const source = if (case.client) |client| source: {
            const copy = b.addWriteFiles();
            const root = copy.addCopyDirectory(project.path(b, "src"), "src", .{
                .exclude_extensions = &.{"client.zig"},
            });
            _ = copy.addCopyFile(b.path(client), "src/client.zig");
            break :source root;
        } else project.path(b, "src");
        const app = b.createModule(.{
            .root_source_file = source.path(b, "main.zig"),
            .target = b.graph.host,
            .imports = modules,
        });
        const own = b.addRunArtifact(b.addTest(.{ .root_module = app }));
        own.setName(b.fmt("e2e: the tests of {s}", .{case.name}));
        step.dependOn(&own.step);

        const root = b.createModule(.{
            .root_source_file = b.path(case.tests),
            .target = b.graph.host,
            .imports = modules,
        });
        root.addImport(case.name, app);
        if (case.client != null) {
            const hooks = b.createModule(.{
                .root_source_file = b.path("test/api/login_hooks.zig"),
                .target = b.graph.host,
                .imports = modules,
            });
            app.addImport("login_hooks", hooks);
            root.addImport("login_hooks", hooks);
        }
        const talk = b.addRunArtifact(b.addTest(.{ .root_module = root }));
        talk.setName(b.fmt("e2e: {s}", .{case.tests}));
        step.dependOn(&talk.step);

        if (!case.is_built) continue;
        const build = std.Build.Step.Run.create(b, b.fmt("e2e: zig build in {s}", .{case.name}));
        build.addArg(b.graph.zig_exe);
        build.addArgs(&.{ "build", "test", "install", "--prefix" });
        _ = build.addOutputDirectoryArg("installed");
        build.addArg("--cache-dir");
        build.addDirectoryArg(.{
            .relative = .{ .base = .local_cache, .sub_path = "e2e-api-project" },
        });
        build.setCwd(project);
        build.expectExitCode(0);
        // The build reports on standard error; only the status matters.
        _ = build.captureStdErr(.{});
        step.dependOn(&build.step);
    }
}
