//! The tests of `Config.zig` that only need what it exports.

const std = @import("std");
const Value = @import("value.zig").Value;
const Diagnostic = @import("Diagnostic.zig");
const decoding = @import("decode.zig");
const settings_ = @import("settings.zig");
const field = @import("field");
const path = @import("path.zig");
const encrypted = @import("encrypted.zig");
const secret_command = @import("secret_command.zig");
const Config = @import("Config.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const cfg_settings = settings_;
const Layer = Config.Layer;
const Origin = Config.Origin;
const redacted = Config.redacted;
const Source = Config.Source;
const Ask = Config.Ask;
const FileEditOptions = Config.FileEditOptions;
const SecretCommandOptions = Config.SecretCommandOptions;
const testing = std.testing;

const AppSettings = struct {
    server: struct {
        host: []const u8 = "localhost",
        port: u16 = 8080,
    } = .{},
    debug: bool = false,
    token: ?[]const u8 = null,
};

const App = settings_.settings(AppSettings, field.Set(.{field.Spec(AppSettings){ .fields = .{
    .token = .{ .secret = true },
} }}), .{});

test "precedence across layers" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefaults(App, .{});
    try config.loadText("a.json", "{\"server\": {\"port\": 1, \"host\": \"file\"}}", .json, null);
    try config.loadText("b.json", "{\"server\": {\"port\": 2}}", .json, null);
    try testing.expectEqual(2, (try config.get("server.port")).?.int);
    try testing.expectEqualStrings("file", (try config.get("server.host")).?.string);

    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("APP_SERVER_PORT", "3");
    config.useEnv(&environ);
    try config.useEnvPrefix("app");
    try testing.expectEqual(3, (try config.getInt(u16, "server.port")).?);

    try config.setFlag("server.port", "4");
    try testing.expectEqual(4, (try config.getInt(u16, "server.port")).?);

    try config.set("server.port", 5);
    try testing.expectEqual(5, (try config.getInt(u16, "server.port")).?);
    try testing.expect(config.unset("server.port"));
    try testing.expectEqual(4, (try config.getInt(u16, "server.port")).?);
}

test "explain reports the origin" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefault("a", 1);
    try config.loadText("conf.toml", "{\"b\": 2, \"t\": {\"x\": 1}}", .json, null);
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("SECRET_C", "3");
    config.useEnv(&environ);
    try config.bindEnv("c", "SECRET_C");
    const records = [_]struct { name: []const u8, value: []const u8 }{.{
        .name = "dry-run",
        .value = "true",
    }};
    try config.bindFlags(&records, .{});

    try testing.expectEqual(Origin{ .layer = .default }, (try config.explain("a")).?);
    const b = (try config.explain("b")).?;
    try testing.expectEqual(Layer.file, b.layer);
    try testing.expectEqualStrings("conf.toml", b.source);
    try testing.expectEqualStrings("SECRET_C", (try config.explain("c")).?.source);
    try testing.expectEqualStrings("--dry-run", (try config.explain("dry_run")).?.source);
    try testing.expectEqual(true, (try config.get("dry_run")).?.bool);
    try testing.expectEqual(Layer.file, (try config.explain("t")).?.layer);
    try testing.expectEqual(null, try config.explain("missing"));
}

test "profiles overlay the files" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.json",
        \\{"port": 1, "profiles": {"staging": {"port": 2}, "prod": {"port": 3}}}
    , .json, null);
    try testing.expectEqual(2, config.profileNames().len);
    try testing.expectEqual(1, (try config.get("port")).?.int);
    try testing.expectEqual(null, try config.get("profiles"));
    try config.useProfile("prod");
    try testing.expectEqual(3, (try config.get("port")).?.int);
    const origin = (try config.explain("port")).?;
    try testing.expectEqual(Layer.profile, origin.layer);
    try testing.expectEqualStrings("c.json", origin.source);
}

test "a profile inherits others, parents first, and says which one set a value" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.toml",
        \\port = 1
        \\[profiles.base]
        \\port = 2
        \\host = "base"
        \\log = "base"
        \\[profiles.loud]
        \\log = "debug"
        \\[profiles.prod]
        \\inherits = ["base", "loud"]
        \\host = "prod"
    , .toml, null);
    try config.useProfile("prod");
    try testing.expectEqual(2, (try config.get("port")).?.int);
    try testing.expectEqualStrings("prod", (try config.get("host")).?.string);
    try testing.expectEqualStrings("debug", (try config.get("log")).?.string);
    try testing.expectEqual(null, try config.get("inherits"));
    const port = (try config.explain("port")).?;
    try testing.expectEqualStrings("base", port.profile);
    try testing.expectEqualStrings("prod", (try config.explain("host")).?.profile);
    var text: Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try text.writer.print("{f}", .{port});
    try testing.expectEqualStrings("profile base (c.toml)", text.written());
    try config.checkProfiles(null);
    const chain = try config.profileChainOf(config.cache.allocator(), "prod");
    try testing.expectEqual(3, chain.len);
    try testing.expectEqualStrings("loud", chain[1]);
    // The profile layer holds what the whole chain set, without `inherits`.
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{ .layer = .profile });
    try testing.expect(std.mem.indexOf(u8, out.written(), "inherits") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"port\": 2") != null);
}

test "inheriting nested tables leaves the parent profile as it was" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.toml",
        \\[profiles.base.server]
        \\host = "base"
        \\port = 1
        \\[profiles.prod]
        \\inherits = "base"
        \\[profiles.prod.server]
        \\host = "prod"
    , .toml, null);
    try config.useProfile("prod");
    try testing.expectEqualStrings("prod", (try config.get("server.host")).?.string);
    try testing.expectEqual(1, (try config.get("server.port")).?.int);
    try config.useProfile("base");
    try testing.expectEqualStrings("base", (try config.get("server.host")).?.string);
    try config.useProfile(null);
    try testing.expectEqual(null, try config.get("server.host"));
}

test "a missing parent or a cycle of profiles is reported, with a suggestion" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.toml",
        \\[profiles.base]
        \\port = 2
        \\[profiles.prod]
        \\inherits = "bsae"
        \\[profiles.a]
        \\inherits = "b"
        \\[profiles.b]
        \\inherits = "a"
        \\port = 3
    , .toml, null);
    try config.useProfile("prod");
    var diag: Diagnostic = .{};
    try testing.expectError(error.BadProfile, config.checkProfiles(&diag));
    try testing.expectEqualStrings("profiles.prod.inherits", diag.key);
    try testing.expectEqualStrings(
        "inherits \"bsae\", which is not a profile; did you mean \"base\"?",
        diag.message,
    );
    try config.useProfile("a");
    try testing.expectError(error.BadProfile, config.checkProfiles(&diag));
    try testing.expectEqualStrings("profiles inherit in a cycle: a -> b -> a", diag.message);
    // The rest of the chain still applies.
    try testing.expectEqual(3, (try config.get("port")).?.int);
}

test "a secret in an inherited profile stays secret" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.toml",
        \\[profiles.base.db]
        \\password = "hunter2"
        \\[profiles.prod]
        \\inherits = "base"
    , .toml, null);
    try config.markSecret("profiles.base.db.password");
    try config.useProfile("prod");
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "hunter2") == null);
}

test "decode reads the environment for declared keys" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("SVC_SERVER_HOST", "example.com");
    try environ.put("SVC_TOKEN", "hunter2");
    config.useEnv(&environ);
    try config.useEnvPrefix("svc");
    const app = try config.decode(App, .{}, null);
    try testing.expectEqualStrings("example.com", app.server.host);
    try testing.expectEqual(8080, app.server.port);
    try testing.expectEqualStrings("hunter2", app.token.?);
    try config.set("debug", true);
    // `app` was copied into the long-lived arena, so it survives the rebuild.
    _ = try config.resolve();
    try testing.expectEqualStrings("example.com", app.server.host);
}

test "write redacts secrets" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefaults(App, .{ .token = "hunter2" });
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "hunter2") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), redacted) != null);
    out.clearRetainingCapacity();
    try config.write(&out.writer, .json, .{ .redact = false });
    try testing.expect(std.mem.indexOf(u8, out.written(), "hunter2") != null);
}

test "keys are sorted leaves" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefaults(App, .{});
    const all = try config.keys();
    const expected = [_][]const u8{ "debug", "server.host", "server.port" };
    try testing.expectEqual(expected.len, all.len);
    for (expected, all) |e, k| try testing.expectEqualStrings(e, k);
}

test "repeated flags become arrays" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const records = [_]struct { name: []const u8, value: []const u8 }{
        .{ .name = "tag", .value = "a" },
        .{ .name = "tag", .value = "b" },
        .{ .name = "tag", .value = "c" },
    };
    try config.bindFlags(&records, .{ .prefix = "build" });
    const tags = (try config.getStringList("build.tag")).?;
    try testing.expectEqual(3, tags.len);
    try testing.expectEqualStrings("c", tags[2]);
}

test "typed getters report mismatches" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.set("name", "x");
    try config.set("timeout", "1m");
    try testing.expectEqual(std.time.ns_per_min, (try config.getDuration("timeout")).?.ns);
    try testing.expectEqual(null, try config.getBool("missing"));
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidValue, config.getAs(u8, "name", &diag));
    try testing.expectEqualStrings("name", diag.key);
}

test "a non-table document is rejected" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.SyntaxError, config.loadText("x.json", "[1]", .json, &diag));
    try testing.expectEqualStrings(
        "a configuration file must hold a table at the top level",
        diag.message,
    );
}

test "loadAppFile: the named file, the variable's, or the one in the configuration directory" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "conf/app");
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/app/config.toml", .data = "a = 1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other.toml", .data = "a = 2\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const conf = try std.fs.path.join(testing.allocator, &.{ root, "conf" });
    defer testing.allocator.free(conf);
    const other = try std.fs.path.join(testing.allocator, &.{ root, "other.toml" });
    defer testing.allocator.free(other);
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("XDG_CONFIG_HOME", conf);
    try environ.put("HOME", root);

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try testing.expectError(error.NoConfigDir, config.loadAppFile(io, "app", .{}, null));
    config.useEnv(&environ);
    if (@import("builtin").os.tag != .windows) {
        const found = try config.loadAppFile(io, "app", .{ .env = "APP_CONFIG" }, null);
        try testing.expect(found.found);
        try testing.expect(std.mem.endsWith(u8, found.path, "/conf/app/config.toml"));
        try testing.expectEqual(1, (try config.getInt(u8, "a")).?);
    }
    try environ.put("APP_CONFIG", other);
    const from_env = try config.loadAppFile(io, "app", .{ .env = "APP_CONFIG" }, null);
    try testing.expectEqualStrings(other, from_env.path);
    try testing.expectEqual(2, (try config.getInt(u8, "a")).?);
    // A missing file is not an error: it says where one would go.
    const missing = try config.loadAppFile(io, "app", .{ .path = "/nonexistent/app.toml" }, null);
    try testing.expect(!missing.found);
    try testing.expectEqualStrings("/nonexistent/app.toml", missing.path);
}

test "findFile searches directories and extensions" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "etc");
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/app.yaml", .data = "a: 1\n" });
    var base_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buffer);
    const base = base_buffer[0..base_len];

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("BASE", base);
    config.useEnv(&environ);
    const dirs = [_][]const u8{ "$UNSET/x", "$BASE", "$BASE/etc" };
    const found = (try config.findFile(io, .{ .name = "app", .dirs = &dirs })).?;
    try testing.expect(std.mem.endsWith(u8, found, "app.yaml"));
    try config.loadFile(io, .cwd(), found, null, null);
    try testing.expectEqual(1, (try config.get("a")).?.int);
    try testing.expectEqual(null, try config.findFile(io, .{ .name = "nope", .dirs = &dirs }));
}

test "findFile expands ~ from HOME and skips unset or empty variables" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, ".config/app");
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/app/app.json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/app/app.toml", .data = "" });
    var base_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = base_buffer[0..try tmp.dir.realPath(io, &base_buffer)];

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const dirs = [_][]const u8{ "$UNSET", "$EMPTY/.config/app", "~/.config/app" };
    // Without an environment, every variable is unset and `~` cannot expand.
    try testing.expectEqual(null, try config.findFile(io, .{ .name = "app", .dirs = &dirs }));

    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("EMPTY", "");
    config.useEnv(&environ);
    try testing.expectEqual(null, try config.findFile(io, .{ .name = "app", .dirs = &dirs }));

    try environ.put("HOME", base);
    const found = (try config.findFile(io, .{ .name = "app", .dirs = &dirs })).?;
    try testing.expect(std.mem.startsWith(u8, found, base));
    // Formats are tried in order, TOML first by default.
    try testing.expect(std.mem.endsWith(u8, found, "app.toml"));
    const json_only = (try config.findFile(io, .{
        .name = "app",
        .dirs = &.{"~/.config/app"},
        .formats = &.{.json},
    })).?;
    try testing.expect(std.mem.endsWith(u8, json_only, "app.json"));
    // `~` alone is the home directory; `~name` is not expanded.
    try testing.expectEqual(null, try config.findFile(io, .{ .name = "app", .dirs = &.{"~"} }));
    try testing.expectEqual(null, try config.findFile(io, .{ .name = "app", .dirs = &.{"~x"} }));
}

test "loadFile reports missing files, unknown formats, and syntax errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.toml", .data = "a = 1\nb = \n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "good.txt", .data = "a: 1\n" });

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try testing.expectError(
        error.FileNotFound,
        config.loadFile(io, tmp.dir, "missing.toml", null, null),
    );
    // The format is decided before the file is read.
    try testing.expectError(
        error.UnknownFormat,
        config.loadFile(io, tmp.dir, "missing.xml", null, null),
    );
    try testing.expectError(
        error.UnknownFormat,
        config.loadFile(io, tmp.dir, "good.txt", null, null),
    );
    var diag: Diagnostic = .{};
    try testing.expectError(
        error.SyntaxError,
        config.loadFile(io, tmp.dir, "bad.toml", null, &diag),
    );
    try testing.expectEqual(2, diag.line);
    try testing.expectEqual(5, diag.column);
    try testing.expectEqualStrings("expected a value", diag.message);
    try testing.expectEqualStrings("bad.toml", diag.file);
    var shown: [64]u8 = undefined;
    const line = try std.fmt.bufPrint(&shown, "{f}", .{diag});
    try testing.expectEqualStrings("bad.toml:2:5: expected a value", line);
    // A failed load adds nothing.
    try testing.expectEqual(0, (try config.keys()).len);
    // An explicit format overrides the extension.
    try config.loadFile(io, tmp.dir, "good.txt", .yaml, null);
    const origin = (try config.explain("a")).?;
    try testing.expectEqualStrings("good.txt", origin.source);
}

test "write one layer" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefault("a", 1);
    try config.loadText("f.json", "{\"b\": 2, \"profiles\": {\"p\": {\"b\": 3}}}", .json, null);
    try config.set("c", 3);
    try config.setDefault("token", "hunter2");
    try config.markSecret("token");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{ .layer = .default });
    try testing.expectEqualStrings(
        "{\n  \"a\": 1,\n  \"token\": \"<redacted>\"\n}\n",
        out.written(),
    );
    out.clearRetainingCapacity();
    // The file layer as loaded, profiles included.
    try config.write(&out.writer, .yaml, .{ .layer = .file });
    try testing.expectEqualStrings("b: 2\nprofiles:\n  p:\n    b: 3\n", out.written());
    out.clearRetainingCapacity();
    try config.write(&out.writer, .toml, .{ .layer = .override });
    try testing.expectEqualStrings("c = 3\n", out.written());
    out.clearRetainingCapacity();
    try config.write(&out.writer, .toml, .{ .layer = .env });
    try testing.expectEqualStrings("", out.written());
    // Redacting works on a copy: the layer keeps its value.
    try testing.expectEqualStrings("hunter2", (try config.getString("token")).?);
}

test "a dotenv source expands variables from the environment given to useEnv" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const source = "URL=http://${HOST:-localhost}:$PORT/\n";
    try config.loadText("a.env", source, .dotenv, null);
    try testing.expectEqualStrings("http://localhost:/", (try config.getString("url")).?);

    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("HOST", "example.com");
    try environ.put("PORT", "80");
    config.useEnv(&environ);
    try config.loadText("b.env", source, .dotenv, null);
    try testing.expectEqualStrings("http://example.com:80/", (try config.getString("url")).?);
    try testing.expectEqualStrings("b.env", (try config.explain("url")).?.source);
}

test "unknownEnv names variables with the prefix that no setting reads" {
    const Settings = struct {
        server: struct { host: []const u8 = "localhost", port: u16 = 8080 } = .{},
        token: ?[]const u8 = null,
    };
    const app = settings_.settings(Settings, field.none, .{ .fields = .{
        .token = .{ .env = "API_TOKEN" },
    } });
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("APP_SERVER_PORT", "1");
    try environ.put("APP_SERVR_PORT", "2");
    try environ.put("app_server_host", "h");
    try environ.put("APP_CONFIG", "x.toml");
    try environ.put("APP_ZZZZZZZZ", "?");
    try environ.put("API_TOKEN", "t");
    try environ.put("HOME", "/home/x");
    var config: Config = try .initFor(app, testing.allocator);
    defer config.deinit();
    config.useEnv(&environ);
    try config.useEnvPrefix("APP");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const unknown = try config.unknownEnv(arena.allocator(), .{ .ignore = &.{"APP_CONF*"} });
    try testing.expectEqual(2, unknown.len);
    try testing.expectEqualStrings("$APP_SERVR_PORT", unknown[0].key);
    const hint = "no setting reads it; did you mean $APP_SERVER_PORT?";
    try testing.expectEqualStrings(hint, unknown[0].message);
    try testing.expectEqualStrings("$APP_ZZZZZZZZ", unknown[1].key);
    try testing.expectEqualStrings("no setting reads it", unknown[1].message);
    // `app_server_host` lacks the prefix as written. Without registered keys, any
    // variable may be meant.
    var plain: Config = .init(testing.allocator);
    defer plain.deinit();
    plain.useEnv(&environ);
    try plain.useEnvPrefix("APP");
    try testing.expectEqual(0, (try plain.unknownEnv(arena.allocator(), .{})).len);
}

test "bindEnv wins over the automatic name" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefault("server.port", 1);
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("APP_SERVER_PORT", "2");
    try environ.put("PORT", "3");
    config.useEnv(&environ);
    try config.useEnvPrefix("app");
    try testing.expectEqual(2, (try config.getInt(u16, "server.port")).?);
    try config.bindEnv("server.port", "PORT");
    try testing.expectEqual(3, (try config.getInt(u16, "server.port")).?);
    try testing.expectEqualStrings("PORT", (try config.explain("server.port")).?.source);
    // A bound key reads only its own variable: when that is unset, the automatic name is
    // not consulted and the lower layers show through.
    try config.bindEnv("server.port", "UNSET_PORT");
    try testing.expectEqual(1, (try config.getInt(u16, "server.port")).?);
    try testing.expectEqual(Layer.default, (try config.explain("server.port")).?.layer);
    // A binding needs no other source for its key.
    try environ.put("ONLY_ENV", "x");
    try config.bindEnv("extra.key", "ONLY_ENV");
    try testing.expectEqualStrings("x", (try config.getString("extra.key")).?);
}

test "an environment variable that crosses a lower layer's scalar is ignored" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefault("a", 1);
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("AB", "x");
    try environ.put("A_B", "y");
    config.useEnv(&environ);
    try config.bindEnv("a.b", "AB");
    try config.useEnvPrefix("");
    try config.registerKeys(&.{"a.b"});
    try testing.expectEqual(1, (try config.get("a")).?.int);
    try testing.expectEqual(null, try config.get("a.b"));
    try testing.expectEqual(null, try config.explain("a.b"));
    try testing.expectEqual(Layer.default, (try config.explain("a")).?.layer);
}

test "useProfile(null) clears the profile, and profileNames lists them" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try testing.expectEqual(0, config.profileNames().len);
    try config.loadText("c.yaml",
        \\port: 1
        \\profiles:
        \\  staging: {port: 2}
        \\  prod:
        \\    port: 3
        \\    only: here
    , .yaml, null);
    const names = config.profileNames();
    try testing.expectEqual(2, names.len);
    try testing.expectEqualStrings("staging", names[0]);
    try testing.expectEqualStrings("prod", names[1]);
    try config.useProfile("prod");
    try testing.expectEqual(3, (try config.get("port")).?.int);
    try testing.expectEqualStrings("here", (try config.getString("only")).?);
    try config.useProfile(null);
    try testing.expectEqual(1, (try config.get("port")).?.int);
    try testing.expectEqual(null, try config.get("only"));
    try testing.expectEqual(Layer.file, (try config.explain("port")).?.layer);
    // A profile that does not exist changes nothing.
    try config.useProfile("nope");
    try testing.expectEqual(1, (try config.get("port")).?.int);
    // Profile keys are not part of the effective tree, so they have no origin either.
    try testing.expectEqual(null, try config.explain("profiles.prod.port"));
    try testing.expectEqual(null, try config.explain("profiles"));
}

test "profileNames is empty when profiles is not a table" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.json", "{\"profiles\": [1]}", .json, null);
    try testing.expectEqual(0, config.profileNames().len);
    try config.useProfile("x");
    try testing.expectEqual(0, (try config.keys()).len);
}

test "explain on a table key, a quoted spelling, and a replaced table" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefault("server.host", "h");
    try config.setDefault("server.port", 1);
    try config.loadText("f.toml", "[server]\nport = 2\n", .toml, null);
    // A table reports its last-recorded leaf.
    const table = (try config.explain("server")).?;
    try testing.expectEqual(Layer.file, table.layer);
    try testing.expectEqualStrings("f.toml", table.source);
    try testing.expectEqual(Layer.default, (try config.explain("\"server\".\"host\"")).?.layer);
    try testing.expectEqual(null, try config.explain("server.missing"));
    try testing.expectEqual(null, try config.explain("bad..path"));
    // An override replaces the table with a scalar: the old leaves have no origin.
    try config.set("server", "flat");
    try testing.expectEqual(Layer.override, (try config.explain("server")).?.layer);
    try testing.expectEqual(null, try config.explain("server.port"));
}

test "Origin.format" {
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writer.print("{f}; {f}", .{
        Origin{ .layer = .env, .source = "APP_PORT" },
        Origin{ .layer = .default },
    });
    try testing.expectEqualStrings("env (APP_PORT); default", writer.buffered());
}

test "setDefaults then decode rejecting unknown keys" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefaults(App, .{ .token = "t" });
    const app = try config.decode(App, .{ .unknown = .reject }, null);
    try testing.expectEqual(8080, app.server.port);
    try testing.expectEqualStrings("t", app.token.?);
    try testing.expect(config.isSecret("token"));
    try config.loadText("x.json", "{\"server\": {\"prot\": 1}}", .json, null);
    var diag: Diagnostic = .{};
    try testing.expectError(error.UnknownField, config.decode(App, .{ .unknown = .reject }, &diag));
    try testing.expectEqualStrings("server.prot", diag.key);
    _ = try config.decode(App, .{}, null);
}

test "keys' .env bind a variable to a field" {
    const Plain = struct {
        server: struct { port: u16 = 8080 } = .{},
        token: ?[]const u8 = null,
    };
    const Settings = settings_.settings(Plain, field.Set(.{field.Spec(Plain){ .fields = .{
        .token = .{ .secret = true },
    } }}), .{ .fields = .{
        .server = .{ .fields = .{ .port = .{ .env = "PORT" } } },
        .token = .{ .env = "API_TOKEN" },
    } });
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("PORT", "9000");
    try environ.put("API_TOKEN", "t");
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useEnv(&environ);
    try config.setDefaults(Settings, .{});
    try testing.expectEqual(9000, (try config.getInt(u16, "server.port")).?);
    try testing.expectEqual(Layer.env, (try config.explain("server.port")).?.layer);
    // `decode` binds them too, and an explicit `bindEnv` wins.
    var other: Config = .init(testing.allocator);
    defer other.deinit();
    other.useEnv(&environ);
    try other.bindEnv("server.port", "OTHER_PORT");
    const settings = try other.decode(Settings, .{}, null);
    try testing.expectEqualStrings("t", settings.token.?);
    try testing.expectEqual(8080, settings.server.port);
}

test "compile-time defaults from a .zon file" {
    const Settings = struct {
        server: struct { host: []const u8 = "localhost", port: u16 = 8080 } = .{},
        level: enum { info, debug } = .info,
        tags: []const []const u8 = &.{},
        ratio: f64 = 1,
        debug: bool = false,
        token: ?[]const u8 = null,
    };
    const Keyed = settings_.settings(Settings, field.Set(.{field.Spec(Settings){ .fields = .{
        .token = .{ .secret = true },
    } }}), .{});
    const defaults: Settings = @import("testdata/defaults.zon");
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefaults(Keyed, defaults);
    try testing.expectEqualStrings("0.0.0.0", (try config.getString("server.host")).?);
    try testing.expectEqual(9000, (try config.getInt(u16, "server.port")).?);
    try testing.expectEqualStrings("debug", (try config.getString("level")).?);
    try testing.expect(config.isSecret("token"));
    const settings = try config.decode(Keyed, .{ .unknown = .reject }, null);
    try testing.expectEqualStrings("api", settings.tags[1]);
    try testing.expectEqual(0.75, settings.ratio);
    try testing.expectEqual(false, settings.debug);

    // The ZON codec reads the same file to the same tree, apart from the field left to
    // its default.
    const a = config.arena.allocator();
    var tree = try @import("zon.zig").parse(a, @embedFile("testdata/defaults.zon"), null);
    try tree.put(a, "debug", .{ .bool = false });
    try testing.expect(tree.eql(config.layers[@backingInt(Layer.default)]));
}

test "a .zon file loads like any other" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.zon", ".{ .server = .{ .port = 1 }, .debug = true }", .zon, null);
    const app = try config.decode(App, .{ .unknown = .reject }, null);
    try testing.expectEqual(1, app.server.port);
    try testing.expectEqual(true, app.debug);
    var diag: Diagnostic = .{};
    try testing.expectError(
        error.SyntaxError,
        config.loadText("bad.zon", ".{\n    .a = 1,\n    .a = 2,\n}", .zon, &diag),
    );
    try testing.expectEqual(2, diag.line);
    try testing.expectEqualStrings("duplicate struct field name", diag.message);
    try testing.expectError(error.SyntaxError, config.loadText("s.zon", "1", .zon, &diag));
    try testing.expectEqualStrings(
        "a configuration file must hold a table at the top level",
        diag.message,
    );
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .zon, .{});
    try testing.expectEqualStrings(
        \\.{
        \\    .server = .{
        \\        .host = "localhost",
        \\        .port = 1,
        \\    },
        \\    .debug = true,
        \\}
        \\
    , out.written());
}

test "decode reports a bad environment value by key" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("APP_SERVER_PORT", "eighty");
    config.useEnv(&environ);
    try config.useEnvPrefix("APP");
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidValue, config.decode(App, .{}, &diag));
    try testing.expectEqualStrings("server.port", diag.key);
}

test "repeated mutation rebuilds without leaking or growing the cache" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefaults(App, .{});
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("APP_DEBUG", "true");
    config.useEnv(&environ);
    try config.useEnvPrefix("app");
    var settled: usize = 0;
    for (0..2000) |i| {
        try config.set("server.port", @as(u16, @intCast(i)));
        try testing.expectEqual(i, (try config.getInt(u16, "server.port")).?);
        try testing.expectEqual(true, (try config.getBool("debug")).?);
        _ = try config.keys();
        _ = try config.explain("server");
        if (i == 100) settled = config.cache.queryCapacity();
    }
    // The effective tree is rebuilt in a reset arena, so its memory stays bounded.
    try testing.expect(config.cache.queryCapacity() <= 2 * settled);
}

test "typed getters coerce and report" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.yaml",
        \\port: 8080
        \\ratio: 0.5
        \\on: "yes"
        \\size: 10KiB
        \\tags: [a, b]
        \\csv: "x,y"
        \\nested: {deep: {n: "not a number"}}
    , .yaml, null);
    try testing.expectEqualStrings("8080", (try config.getString("port")).?);
    try testing.expectEqual(0.5, (try config.getFloat("ratio")).?);
    try testing.expectEqual(8080.0, (try config.getFloat("port")).?);
    try testing.expectEqual(true, (try config.getBool("on")).?);
    try testing.expectEqual(10 * 1024, (try config.getByteSize("size")).?.bytes);
    try testing.expectEqual(2, (try config.getStringList("tags")).?.len);
    try testing.expectEqualStrings("y", (try config.getStringList("csv")).?[1]);
    try testing.expectError(error.InvalidValue, config.getInt(u8, "port"));
    try testing.expectError(error.InvalidValue, config.getString("nested"));
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidValue, config.getAs(u8, "nested.deep.n", &diag));
    try testing.expectEqualStrings("nested.deep.n", diag.key);
    try testing.expect(try config.isSet("nested.deep"));
    try testing.expect(!try config.isSet("nested.shallow"));
    try testing.expect(!config.unset("port")); // Only the override layer is unset.
    try testing.expectEqual(null, try config.getDuration("missing"));
}

test "bindFlags with a prefix, without snake case, and with typed text" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const Record = struct { name: []const u8, value: []const u8 };
    const records = [_]Record{
        .{ .name = "dry-run", .value = "true" },
        .{ .name = "level", .value = "3" },
        .{ .name = "ratio", .value = "0.25" },
        .{ .name = "name", .value = "x y" },
        .{ .name = "level", .value = "four" },
    };
    try config.bindFlags(&records, .{ .prefix = "cmd", .naming = .preserve });
    try testing.expectEqual(true, (try config.get("cmd.dry-run")).?.bool);
    // The deprecated boolean still keeps the name.
    try config.bindFlags(records[0..1], .{ .prefix = "old", .snake_case = false });
    try testing.expectEqual(true, (try config.get("old.dry-run")).?.bool);
    try testing.expectEqual(0.25, (try config.get("cmd.ratio")).?.float);
    const level = (try config.get("cmd.level")).?.array.items;
    try testing.expectEqual(3, level[0].int);
    try testing.expectEqualStrings("four", level[1].string);
    try testing.expectEqualStrings("--level", (try config.explain("cmd.level")).?.source);
    try config.setFlag("cmd.name", "z");
    try testing.expectEqualStrings("z", (try config.getString("cmd.name")).?);
    // Within one call, a flag cannot nest under another flag's value.
    const clash = [_]Record{
        .{ .name = "a", .value = "1" },
        .{ .name = "a.b", .value = "2" },
    };
    try testing.expectError(error.NotATable, config.bindFlags(&clash, .{}));
    // Across calls the layer merges as layers do: a later table replaces a scalar.
    try config.setFlag("cmd.name.x", "1");
    try testing.expectEqual(1, (try config.get("cmd.name.x")).?.int);
}

test "bindFlags sets the key a record names, and leaves out flags that are not settings" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefaults(struct {
        depth: u8 = 3,
        fetch: struct { concurrency: u8 = 4 } = .{},
    }, .{});
    const Record = struct { name: []const u8, value: []const u8, key: ?[]const u8 = null };
    const records = [_]Record{
        .{ .name = "config", .value = "/etc/app.toml" },
        .{ .name = "depth", .value = "1" },
        .{ .name = "jobs", .value = "8", .key = "fetch.concurrency" },
    };
    try config.bindFlags(&records, .{});
    try testing.expectEqual(null, try config.get("config"));
    try testing.expectEqual(1, (try config.getInt(u8, "depth")).?);
    try testing.expectEqual(8, (try config.getInt(u8, "fetch.concurrency")).?);
    try testing.expectEqualStrings("--jobs", (try config.explain("fetch.concurrency")).?.source);
    // `setFlag` names its key, so it always binds.
    try config.setFlag("extra", "x");
    try testing.expectEqualStrings("x", (try config.getString("extra")).?);
}

test "secrets nested and in arrays are redacted" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.json",
        \\{"db": {"url": "postgres://u:p@h"}, "keys": ["k1", "k2"]}
    , .json, null);
    try config.markSecret("db.url");
    try config.markSecret("keys.1");
    try config.markSecret("not.there");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{ .redact = true });
    try testing.expect(std.mem.indexOf(u8, out.written(), "postgres") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "k2") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "k1") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "not") == null);
    try testing.expect(config.isSecret("db.url"));
    try testing.expect(!config.isSecret("db"));
}

test "${secret:cmd:...} runs an allowed command, and is off until turned on" {
    const Answer = struct {
        fn run(
            _: ?*anyopaque,
            _: Io,
            _: Allocator,
            argv: []const []const u8,
            _: *const SecretCommandOptions,
        ) anyerror!secret_command.Output {
            if (std.mem.eql(u8, argv[1], "bad")) {
                return .{ .status = 2, .stdout = "", .stderr = "no such item" };
            }
            return .{ .status = 0, .stdout = "hunter2\n", .stderr = "" };
        }
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{
        .sub_path = "c.toml",
        .data = "token = \"${secret:cmd:vault 'kv/a}b'}\"\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "d.toml", .data = "x = \"${secret:cmd:vault bad}\"" });
    var off: Config = .init(testing.allocator);
    defer off.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.SecretNotFound, off.loadFile(io, tmp.dir, "c.toml", null, &diag));
    try testing.expectEqualStrings(
        "no secret ${secret:cmd:vault 'kv/a}b'}: command secrets are off " ++
            "(Config.useSecretCommands)",
        diag.message,
    );

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.useSecretCommands(.{ .allow = &.{"vault"}, .runner = .{ .run = Answer.run } });
    try config.loadFile(io, tmp.dir, "c.toml", null, null);
    try testing.expectEqualStrings("hunter2", (try config.get("token")).?.string);
    try testing.expect(config.isSecret("token"));
    const bad = config.loadFile(io, tmp.dir, "d.toml", null, &diag);
    try testing.expectError(error.SecretNotFound, bad);
    try testing.expectEqualStrings(
        "no secret ${secret:cmd:vault bad}: \"vault bad\" exited with status 2: no such item",
        diag.message,
    );
    const unclosed = "x = \"${secret:cmd:pass bob's}\"";
    try tmp.dir.writeFile(io, .{ .sub_path = "e.toml", .data = unclosed });
    const open = config.loadFile(io, tmp.dir, "e.toml", null, &diag);
    try testing.expectError(error.SecretNotFound, open);
    try testing.expect(std.mem.indexOf(u8, diag.message, "closing }") != null);

    // An app's own `cmd` provider is asked instead.
    var own: Config = .init(testing.allocator);
    defer own.deinit();
    try own.addSecretProvider("cmd", .{ .fetch = fakeVault });
    try tmp.dir.writeFile(io, .{ .sub_path = "f.toml", .data = "x = \"${secret:cmd:db}\"" });
    try own.loadFile(io, tmp.dir, "f.toml", null, null);
    try testing.expectEqualStrings("s3cret", (try own.get("x")).?.string);
}

test "a reference to a secret is redacted where it expands" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useReferences();
    try config.loadText("a.toml",
        \\[db]
        \\password = "hunter2"
        \\url = "pg://u:${db.password}@h"
        \\again = "${db.url}"
        \\[vault]
        \\token = "tok3n"
        \\[app]
        \\auth = "Bearer ${vault.token}"
        \\host = "h"
    , .toml, null);
    try config.markSecret("db.password");
    try config.markSecret("vault");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .toml, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "hunter2") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "tok3n") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "host = \"h\"") != null);
    // Only what is written is redacted; the value itself still expands.
    try testing.expectEqualStrings("pg://u:hunter2@h", (try config.get("db.url")).?.string);
}

test "marking a secret after a get redacts the references that expanded it" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useReferences();
    try config.loadText("a.toml",
        \\password = "hunter2"
        \\url = "pg://u:${password}@h"
    , .toml, null);
    try testing.expectEqualStrings("pg://u:hunter2@h", (try config.get("url")).?.string);
    try config.markSecret("password");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .toml, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "hunter2") == null);
}

test "a date-time expands to its text in a reference, and is redacted as a secret" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useReferences();
    try config.loadText("a.toml",
        \\born = 1979-05-27
        \\file = "backup-${born}.tar"
    , .toml, null);
    try config.markSecret("born");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .toml, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "1979") == null);
    try testing.expectEqualStrings("backup-1979-05-27.tar", (try config.get("file")).?.string);
}

test "a scalar or empty document is handled per format" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try testing.expectError(
        error.SyntaxError,
        config.loadText("x.yaml", "just text", .yaml, null),
    );
    try config.loadText("e.yaml", "", .yaml, null);
    try config.loadText("e.toml", "", .toml, null);
    try config.loadText("e.env", "", .dotenv, null);
    try testing.expectEqual(0, (try config.keys()).len);
}

test "write shows the derived profile and env layers" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("c.json",
        \\{"port": 1, "name": "n", "profiles": {"prod": {"port": 2}}}
    , .json, null);
    try config.useProfile("prod");
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("APP_NAME", "from-env");
    config.useEnv(&environ);
    try config.useEnvPrefix("APP");

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{ .layer = .profile });
    try testing.expectEqualStrings("{\n  \"port\": 2\n}\n", out.written());
    out.clearRetainingCapacity();
    try config.write(&out.writer, .json, .{ .layer = .env });
    try testing.expectEqualStrings("{\n  \"name\": \"from-env\"\n}\n", out.written());
}

test "lists at an append key accumulate across files and layers" {
    const Settings = settings_.settings(struct {
        plugins: []const []const u8 = &.{"core"},
        tags: []const []const u8 = &.{"default"},
    }, field.none, .{ .fields = .{ .plugins = .{ .merge = .append } } });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.setDefaults(Settings, .{});
    try config.loadText("a.json", "{\"plugins\": [\"a\"], \"tags\": [\"a\"]}", .json, null);
    try config.loadText("b.json", "{\"plugins\": [\"b\"], \"tags\": [\"b\"]}", .json, null);
    const plugins = (try config.get("plugins")).?.array.items;
    try testing.expectEqual(3, plugins.len);
    try testing.expectEqualStrings("core", plugins[0].string);
    try testing.expectEqualStrings("a", plugins[1].string);
    try testing.expectEqualStrings("b", plugins[2].string);
    // Without the strategy, the last list wins.
    const tags = (try config.get("tags")).?.array.items;
    try testing.expectEqual(1, tags.len);
    try testing.expectEqualStrings("b", tags[0].string);

    try config.setMerge("plugins", .replace);
    try config.set("plugins", &[_][]const u8{"only"});
    try testing.expectEqual(1, (try config.get("plugins")).?.array.items.len);
}

test "loadDir merges conf.d files in name order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "conf.d/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "conf.d/20-local.toml", .data = "port = 2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf.d/10-base.yaml", .data = "port: 1\nname: x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf.d/.hidden.toml", .data = "port = 9\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf.d/README.md", .data = "# not config\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf.d/sub/30.toml", .data = "port = 3\n" });

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try testing.expectEqual(2, try config.loadDir(io, tmp.dir, "conf.d", null));
    try testing.expectEqual(2, (try config.get("port")).?.int);
    try testing.expectEqualStrings("x", (try config.get("name")).?.string);
    const origin = (try config.explain("port")).?;
    try testing.expect(std.mem.endsWith(u8, origin.source, "20-local.toml"));
    try testing.expectError(error.FileNotFound, config.loadDir(io, tmp.dir, "missing", null));
}

test "reload re-reads files and reports what changed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = 1\nname = \"a\"\n" });

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    try config.loadText("inline", "{\"extra\": true}", .json, null);
    try config.set("forced", 1);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(0, (try config.reload(io, a, null)).len);

    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = 2\nadded = 3\n" });
    const changes = try config.reload(io, a, null);
    try testing.expectEqual(3, changes.len);
    try testing.expectEqualStrings("added", changes[0].key);
    try testing.expectEqualStrings("name", changes[1].key);
    try testing.expectEqual(null, changes[1].new);
    try testing.expectEqualStrings("port", changes[2].key);
    try testing.expectEqual(2, changes[2].new.?.int);
    // The other sources are untouched.
    try testing.expect((try config.get("extra")).?.bool);
    try testing.expectEqual(1, (try config.get("forced")).?.int);

    // A broken file changes nothing.
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = \n" });
    try testing.expectError(error.SyntaxError, config.reload(io, a, null));
    try testing.expectEqual(2, (try config.get("port")).?.int);
}

test "useCaseInsensitiveKeys makes keys from every source one key" {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("APP_SERVER_HOST", "from-env");
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useCaseInsensitiveKeys();
    config.useEnv(&environ);
    try config.useEnvPrefix("APP");
    try config.setDefault("Server.Port", 1);
    try config.loadText("a.yaml", "server:\n  PORT: 2\n  Host: file\nToken: s\n", .yaml, null);
    try config.markSecret("TOKEN");
    try testing.expectEqual(2, (try config.get("SERVER.port")).?.int);
    try testing.expectEqualStrings("from-env", (try config.get("server.host")).?.string);
    try testing.expectEqual(Layer.file, (try config.explain("Server.Port")).?.layer);
    try testing.expect(config.isSecret("token"));
    const keys_found = try config.keys();
    try testing.expectEqual(3, keys_found.len);
    try testing.expectEqualStrings("server.host", keys_found[0]);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"token\": \"<redacted>\"") != null);
}

test "an INI file with sections in any case and keys given more than once" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useCaseInsensitiveKeys();
    config.useIni(.{ .repeated = .list });
    try config.loadText(".plzconfig",
        \\[Build]
        \\Path = /usr/local/bin
        \\path = /usr/bin
        \\timeout = 600
        \\[build]
        \\path = /bin
        \\[cache]
        \\dir = .plz-cache
    , .ini, null);
    const Settings = struct {
        build: struct { path: []const []const u8 = &.{}, timeout: u32 = 0 } = .{},
        cache: struct { dir: []const u8 = "" } = .{},
    };
    const got = try config.decode(Settings, .{}, null);
    try testing.expectEqual(3, got.build.path.len);
    try testing.expectEqualStrings("/usr/local/bin", got.build.path[0]);
    try testing.expectEqualStrings("/bin", got.build.path[2]);
    try testing.expectEqual(600, got.build.timeout);
    try testing.expectEqualStrings(".plz-cache", got.cache.dir);
    // A key that is not a list, given twice, is an error naming it.
    try config.loadText("twice.ini", "[build]\ntimeout = 1\ntimeout = 2\n", .ini, null);
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidValue, config.decode(Settings, .{}, &diag));
    try testing.expectEqualStrings("build.timeout", diag.key);
}

test "references expand across layers, and cycles and missing keys are reported" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useReferences();
    try config.loadText("a.toml",
        \\host = "example.com"
        \\port = 8080
        \\url = "http://${host}:${port}/${path}"
        \\path = "v1"
        \\literal = "$${host}"
        \\[nested]
        \\again = "${url}"
    , .toml, null);
    try config.set("path", "v2");
    try testing.expectEqualStrings("http://example.com:8080/v2", (try config.get("url")).?.string);
    const again = (try config.get("nested.again")).?.string;
    try testing.expectEqualStrings("http://example.com:8080/v2", again);
    try testing.expectEqualStrings("${host}", (try config.get("literal")).?.string);
    try config.checkReferences(null);

    try config.set("a", "${b}");
    try config.set("b", "x${a}");
    try config.set("c", "${missing}");
    var diag: Diagnostic = .{};
    try testing.expectError(error.BadReference, config.checkReferences(&diag));
    // Reported at the key whose reference closes the cycle.
    try testing.expectEqualStrings("b", diag.key);
    try testing.expectEqualStrings("reference cycle: a -> b -> a", diag.message);
    try testing.expectEqualStrings("${b}", (try config.get("a")).?.string);
    try testing.expectEqualStrings("${missing}", (try config.get("c")).?.string);
}

test "references stop adding text at max_expanded_len" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useReferences();
    var source: std.Io.Writer.Allocating = .init(testing.allocator);
    defer source.deinit();
    try source.writer.writeAll("k0 = \"");
    try source.writer.splatByteAll('x', 64);
    try source.writer.writeAll("\"\n");
    for (1..24) |i| try source.writer.print("k{d} = \"${{k{d}}}${{k{d}}}\"\n", .{ i, i - 1, i - 1 });
    try config.loadText("a.toml", source.written(), .toml, null);
    var diag: Diagnostic = .{};
    try testing.expectError(error.BadReference, config.checkReferences(&diag));
    try testing.expectEqualStrings("expanded value is too long", diag.message);
    try testing.expectEqualStrings("${k22}${k22}", (try config.get("k23")).?.string);
}

test "what is secret in a profile is secret where the profile puts it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("API_TOKEN", "t0k3n");
    const source =
        \\[profiles.prod]
        \\token = "${secret:env:API_TOKEN}"
        \\[profiles.prod.db]
        \\password = "hunter2"
        \\[profiles.test.db]
        \\password = "hunter3"
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = source });
    for ([_][]const u8{ "prod", "test" }) |profile| {
        var config: Config = .init(testing.allocator);
        defer config.deinit();
        config.useEnv(&environ);
        try config.loadFile(io, tmp.dir, "app.toml", null, null);
        // Marked one key at a time, and a whole profile.
        try config.markSecret("profiles.prod.db.password");
        try config.markSecret("profiles.test");
        try config.useProfile(profile);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try config.write(&out.writer, .json, .{});
        for ([_][]const u8{ "t0k3n", "hunter2", "hunter3" }) |secret| {
            try testing.expect(std.mem.indexOf(u8, out.written(), secret) == null);
        }
        // `cfg explain` asks this way.
        try testing.expect(config.isSecret("db.password") or config.isSecret("db"));
    }
}

test "secret references resolve at load and are redacted" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "db-password", .data = "hunter2\n" });
    var base_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = base_buffer[0..try tmp.dir.realPath(io, &base_buffer)];
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("API_TOKEN", "t0k3n");

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    config.useEnv(&environ);
    try config.addSecretProvider("vault", .{ .fetch = fakeVault });
    var source: std.Io.Writer.Allocating = .init(testing.allocator);
    defer source.deinit();
    try source.writer.print(
        \\token = "${{secret:env:API_TOKEN}}"
        \\[db]
        \\password = '${{secret:file:{s}/db-password}}'
        \\url = "postgres://app:${{secret:vault:db}}@host"
        \\
    , .{base});
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = source.written() });
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    try testing.expectEqualStrings("t0k3n", (try config.get("token")).?.string);
    try testing.expectEqualStrings("hunter2", (try config.get("db.password")).?.string);
    const url = (try config.get("db.url")).?.string;
    try testing.expectEqualStrings("postgres://app:s3cret@host", url);
    try testing.expect(config.isSecret("db.url"));
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "hunter2") == null);

    try tmp.dir.writeFile(io, .{ .sub_path = "bad.toml", .data = "x = \"${secret:env:NOPE}\"\n" });
    var diag: Diagnostic = .{};
    const failed = config.loadFile(io, tmp.dir, "bad.toml", null, &diag);
    try testing.expectError(error.SecretNotFound, failed);
    try testing.expectEqualStrings("x", diag.key);
    try testing.expectEqualStrings("no secret ${secret:env:NOPE}", diag.message);

    // Not set anywhere: a keychain without it, or none at all, which the message says.
    const reference = "${secret:keychain:termancy-test/never-set}";
    try tmp.dir.writeFile(io, .{ .sub_path = "kc.toml", .data = "x = \"" ++ reference ++ "\"\n" });
    const missing = config.loadFile(io, tmp.dir, "kc.toml", null, &diag);
    try testing.expectError(error.SecretNotFound, missing);
    try testing.expect(std.mem.startsWith(u8, diag.message, "no secret " ++ reference));
}

fn fakeVault(_: ?*anyopaque, _: Io, _: Allocator, name: []const u8) anyerror!?[]const u8 {
    return if (std.mem.eql(u8, name, "db")) "s3cret" else null;
}

test "includes load first, relative to the including file, and cycles are errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "conf/shared");
    try tmp.dir.writeFile(io, .{
        .sub_path = "conf/app.toml",
        .data = "include = [\"shared/base.yaml\", \"local.json\"]\nport = 3\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "conf/shared/base.yaml",
        .data = "port: 1\nname: base\nhost: h\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/local.json", .data = "{\"name\": \"local\"}" });

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.useIncludes("include");
    try config.loadFile(io, tmp.dir, "conf/app.toml", null, null);
    try testing.expectEqual(3, (try config.get("port")).?.int);
    try testing.expectEqualStrings("local", (try config.get("name")).?.string);
    try testing.expectEqualStrings("conf/shared/base.yaml", (try config.explain("host")).?.source);
    try testing.expectEqual(null, try config.get("include"));

    try tmp.dir.writeFile(io, .{ .sub_path = "a.toml", .data = "include = \"b.toml\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.toml", .data = "include = \"a.toml\"\n" });
    var diag: Diagnostic = .{};
    const cycle = config.loadFile(io, tmp.dir, "a.toml", null, &diag);
    try testing.expectError(error.IncludeCycle, cycle);
    try testing.expectEqualStrings("a.toml -> b.toml -> a.toml", diag.message);

    // The same file spelled another way is still a cycle.
    try tmp.dir.createDirPath(io, "conf");
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/self.toml", .data = "include = \"./self.toml\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/up.toml", .data = "include = \"../conf/up.toml\"\n" });
    const self = config.loadFile(io, tmp.dir, "conf/self.toml", null, &diag);
    try testing.expectError(error.IncludeCycle, self);
    try testing.expect(std.mem.endsWith(u8, diag.message, "self.toml"));
    const up = config.loadFile(io, tmp.dir, "conf/up.toml", null, &diag);
    try testing.expectError(error.IncludeCycle, up);

    // A missing include loads nothing of its tree.
    const c = "include = [\"d.toml\", \"gone.toml\"]\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "c.toml", .data = c });
    try tmp.dir.writeFile(io, .{ .sub_path = "d.toml", .data = "from_d = 1\n" });
    try testing.expectError(error.FileNotFound, config.loadFile(io, tmp.dir, "c.toml", null, null));
    try testing.expectEqual(null, try config.get("from_d"));
}

test "decode with .unknown = .warn points at an unknown key and suggests a field" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = 1\nprot = 8080\n" });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    var warnings: std.ArrayList(Diagnostic) = .empty;
    const options: decoding.Options = .{ .warnings = &warnings, .unknown = .warn };
    _ = try config.decode(struct { port: u16 }, options, null);
    try testing.expectEqual(1, warnings.items.len);
    var buffer: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try w.print("{f}", .{warnings.items[0]});
    try testing.expectEqualStrings(
        "app.toml:2:8: prot: unknown key; did you mean 'port'?",
        w.buffered(),
    );
}

test "a missing key's message names its variable and its flag" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const Settings = cfg_settings.settings(struct {
        token: []const u8,
        name: []const u8,
    }, field.none, .{
        .fields = .{ .token = .{ .env = "APP_TOKEN" } },
    });
    const Record = struct { name: []const u8, key: ?[]const u8 = null };
    try config.nameFlags(&[_]Record{.{ .name = "token" }}, .{});
    var errors: std.ArrayList(Diagnostic) = .empty;
    var diag: Diagnostic = .{};
    try testing.expectError(
        error.MissingField,
        config.decode(Settings, .{ .errors = &errors }, &diag),
    );
    try testing.expectEqualStrings(
        "required key is missing; set it in a file, $APP_TOKEN, or --token",
        errors.items[0].message,
    );
    try testing.expectEqualStrings("required key is missing", errors.items[1].message);
}

test "a missing required key is asked for, by its field path" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const Settings = cfg_settings.settings(struct {
        token: []const u8,
        port: u16 = 1,
    }, field.none, .{
        .fields = .{ .token = .{ .key = "api_token" } },
    });
    const Asker = struct {
        asked: []const u8 = "",
        fn ask(context: *anyopaque, path_: []const u8) ?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.asked = path_;
            return "s3cret";
        }
    };
    var asker: Asker = .{};
    config.askWith(Ask{ .context = &asker, .ask = Asker.ask });
    const settings = try config.decode(Settings, .{}, null);
    try testing.expectEqualStrings("s3cret", settings.token);
    try testing.expectEqualStrings("token", asker.asked);
    try testing.expectEqual(Layer.flag, (try config.explain("api_token")).?.layer);
}

test "a check across a table's fields points at the table in its file" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const Listener = struct { host: []const u8 = "0.0.0.0", port: u16 = 80 };
    const local = struct {
        fn check(l: Listener, w: *Io.Writer) !void {
            if (!std.mem.startsWith(u8, l.host, "127.")) return field.fail(w, "must be local", .{});
        }
    }.check;
    const Settings = cfg_settings.settings(struct { admin: ?Listener = null }, field.Set(.{
        field.Spec(Listener){ .checks = &.{.from(local)} },
    }), .{});
    try config.loadText("app.toml", "name = 1\n\n[admin]\nhost = \"0.0.0.0\"\n", .toml, null);
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidValue, config.decode(Settings, .{}, &diag));
    var buffer: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try w.print("{f}", .{diag});
    try testing.expectEqualStrings(
        "app.toml:3:1: admin: must be local (defaults: port = 80)",
        w.buffered(),
    );
}

test "initFor knows the settings type's defaults before any decode" {
    var config: Config = try .initFor(AppSettings, testing.allocator);
    defer config.deinit();
    try testing.expectEqual(8080, (try config.get("server.port")).?.int);
    try testing.expectEqual(Layer.default, (try config.explain("server.port")).?.layer);
}

test "decode registers the struct's defaults, and keys and filters flags bound before" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const Settings = cfg_settings.settings(struct {
        port: u16 = 80,
        tls_cert: []const u8 = "",
        name: []const u8,
    }, field.none, .{ .fields = .{ .tls_cert = .{ .key = "certificate" } } });
    const Record = struct { name: []const u8, value: []const u8, key: ?[]const u8 };
    try config.bindFlags(&[_]Record{
        .{ .name = "tls-cert", .value = "c.pem", .key = "tls_cert" },
        .{ .name = "config", .value = "app.toml", .key = "config" },
    }, .{});
    var diag: Diagnostic = .{};
    try testing.expectError(error.MissingField, config.decode(Settings, .{}, &diag));
    try testing.expectEqualStrings("name", diag.key);
    try config.setFlag("name", "x");
    const s = try config.decode(Settings, .{ .unknown = .reject }, null);
    try testing.expectEqualStrings("c.pem", s.tls_cert);
    try testing.expectEqual(Layer.flag, (try config.explain("certificate")).?.layer);
    try testing.expectEqual(Layer.default, (try config.explain("port")).?.layer);
    try testing.expectEqual(null, try config.get("config"));
    // Other defaults replace the struct's.
    try config.setDefaults(Settings, .{ .port = 8080, .name = "d" });
    try testing.expectEqual(8080, (try config.decode(Settings, .{}, null)).port);
}

test "a later layer naming another variant of a choice replaces it; the same one merges" {
    const Storage = union(enum) {
        disk: struct { path: []const u8 = "" },
        s3: struct { bucket: []const u8, region: []const u8 = "us" },
        memory,
    };
    const Settings = struct { storage: Storage = .memory };
    for ([_]struct { []const u8, []const u8 }{
        .{ "[storage.disk]\npath = \"/d\"\n", "us" },
        .{ "[storage.s3]\nregion = \"eu\"\n", "eu" },
    }) |case| {
        var config: Config = .init(testing.allocator);
        defer config.deinit();
        try config.setDefaults(Settings, .{});
        try config.loadText("app.toml", case[0], .toml, null);
        try config.setFlag("storage.s3.bucket", "b");
        const s = try config.decode(Settings, .{}, null);
        try testing.expectEqualStrings("b", s.storage.s3.bucket);
        try testing.expectEqualStrings(case[1], s.storage.s3.region);
    }
}

test "keys set twice in a file are warned about, at the one that wins" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText("a.json", "{\"port\": 1,\n \"port\": 2}", .json, null);
    try config.loadText(".env", "HOST=a\nPORT=3\nHOST=b\n", .dotenv, null);
    var warnings: std.ArrayList(Diagnostic) = .empty;
    const settings = try config.decode(struct { port: u16 = 0, host: []const u8 = "" }, .{
        .warnings = &warnings,
    }, null);
    try testing.expectEqualStrings("b", settings.host);
    try testing.expectEqual(2, warnings.items.len);
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    for (warnings.items) |warning| try w.print("{f}\n", .{warning});
    try testing.expectEqualStrings(
        \\a.json:2:2: port: set again; this replaces the value on line 1
        \\.env:3:1: host: set again; this replaces the value on line 1
        \\
    , w.buffered());
}

test "decode errors and warnings point at the file and line that set the key" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{
        .sub_path = "app.toml",
        .data = "include = \"base.yaml\"\n\n[server]\nport = 70000\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "base.yaml", .data = "name: x\nold_level: 3\n" });
    const Settings = settings_.settings(struct {
        name: []const u8,
        level: u8 = 0,
        server: struct { port: u16 = 80, host: []const u8 } = .{ .host = "" },
    }, field.none, .{ .fields = .{ .level = .{ .renamed_from = "old_level" } } });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.useIncludes("include");
    try config.loadFile(io, tmp.dir, "app.toml", null, null);

    var diag: Diagnostic = .{};
    var errors: std.ArrayList(Diagnostic) = .empty;
    var warnings: std.ArrayList(Diagnostic) = .empty;
    const options: decoding.Options = .{ .errors = &errors, .warnings = &warnings };
    try testing.expectError(error.InvalidValue, config.decode(Settings, options, &diag));
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try w.print("{f}", .{diag});
    try testing.expectStringStartsWith(w.buffered(), "app.toml:4:8: server.port: ");
    try diag.writeSnippet(&w, config.sourceText("app.toml").?);
    try testing.expectStringEndsWith(w.buffered(), "  4 | port = 70000\n    |        ^\n");
    // A missing key points at its table; one from an included file at that file.
    try testing.expectEqual(2, errors.items.len);
    try testing.expectEqualStrings("server.host", errors.items[1].key);
    try testing.expectEqualStrings("app.toml", errors.items[1].file);
    try testing.expectEqual(3, errors.items[1].line);
    try testing.expectEqual(1, warnings.items.len);
    try testing.expectEqualStrings("base.yaml", warnings.items[0].file);
    try testing.expectEqual(2, warnings.items[0].line);

    // Set elsewhere than a file: no position.
    try config.set("server.port", "not a number");
    diag = .{};
    try testing.expectError(error.InvalidValue, config.decode(Settings, .{}, &diag));
    try testing.expectEqualStrings("server.port", diag.key);
    try testing.expectEqualStrings("", diag.file);
}

test "changed sees a file or an included file change, and reload settles it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "include = \"a.toml\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.toml", .data = "a = 1\n" });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.useIncludes("include");
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    try config.loadText("given", "given = true\n", .toml, null);
    try testing.expect(!config.changed(io));

    // Sizes differ, so the check does not lean on the file system's clock resolution.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.toml", .data = "a = 22\n" });
    try testing.expect(config.changed(io));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try config.reload(io, arena.allocator(), null);
    try testing.expect(!config.changed(io));
    try testing.expectEqual(22, (try config.get("a")).?.int);

    try tmp.dir.deleteFile(io, "a.toml");
    try testing.expect(config.changed(io));
}

test "changed sees a write of the same size within one clock tick" {
    // Found under TARDIS (a deterministic simulator): `writeAtomic` twice, both writes
    // in one tick, the second onto the inode number the first freed, left size, mtime
    // and inode as they were, and a watch loop kept the old value for good.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "level = 1\n" });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    try testing.expect(!config.changed(io));
    const before = try tmp.dir.statFile(io, "app.toml", .{});
    // The other write, made to look as the tick would: same size, same inode (written in
    // place), and the modification time set back to what it was.
    {
        var file = try tmp.dir.openFile(io, "app.toml", .{ .mode = .read_write });
        defer file.close(io);
        try file.writePositionalAll(io, "level = 2\n", 0);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = before.mtime } });
    }
    const after = try tmp.dir.statFile(io, "app.toml", .{});
    try testing.expectEqual(before.size, after.size);
    try testing.expectEqual(before.mtime.nanoseconds, after.mtime.nanoseconds);
    try testing.expectEqual(before.inode, after.inode);
    // Racy, unless loading took longer than the window: then nothing could tell.
    if (!config.files.items[0].stamp.?.racy) return error.SkipZigTest;
    try testing.expect(config.changed(io));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try config.reload(io, arena.allocator(), null);
    try testing.expect(!config.changed(io));
    try testing.expectEqual(2, (try config.get("level")).?.int);
}

test "changed stops reading a file once its window has passed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "level = 1\n" });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    // As if read just after a write long ago: still racy, but past the window now.
    const long_ago: Io.Timestamp = .{ .nanoseconds = Io.Clock.real.now(io).nanoseconds - 10 * std.time.ns_per_s };
    {
        var file = try tmp.dir.openFile(io, "app.toml", .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = long_ago } });
    }
    const stamp = &config.files.items[0].stamp.?;
    stamp.mtime = (try tmp.dir.statFile(io, "app.toml", .{})).mtime.nanoseconds;
    stamp.racy = true;
    // The bytes are the same: not changed, and from now on one stat is enough.
    try testing.expect(!config.changed(io));
    try testing.expect(!stamp.racy);
    // Loaded long after its last write, a file is not racy at all.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try config.reload(io, arena.allocator(), null);
    try testing.expect(!config.files.items[0].stamp.?.racy);
}

test "reload follows includes as they are now" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "include = \"a.toml\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.toml", .data = "from_a = 1\nshared = \"a\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.toml", .data = "from_b = 2\nshared = \"b\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.toml", .data = "include = \"c.toml\"\n" });

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.useIncludes("include");
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    try config.loadText("given", "given = true\n", .toml, null);
    try testing.expectEqual(1, (try config.get("from_a")).?.int);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // The included file changes: dropped, and another added.
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "include = [\"b.toml\"]\n" });
    var changes = try config.reload(io, arena.allocator(), null);
    try testing.expectEqual(3, changes.len);
    try testing.expectEqual(null, try config.get("from_a"));
    try testing.expectEqual(2, (try config.get("from_b")).?.int);
    try testing.expectEqualStrings("b.toml", (try config.explain("shared")).?.source);
    try testing.expectEqual(true, (try config.get("given")).?.bool);

    // No include at all any more.
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "own = 3\n" });
    changes = try config.reload(io, arena.allocator(), null);
    try testing.expectEqual(null, try config.get("from_b"));
    try testing.expectEqual(3, (try config.get("own")).?.int);

    // A reload that fails changes nothing: here, an include cycle.
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "include = \"c.toml\"\n" });
    var diag: Diagnostic = .{};
    try testing.expectError(error.IncludeCycle, config.reload(io, arena.allocator(), &diag));
    try testing.expectEqual(3, (try config.get("own")).?.int);
    try testing.expectEqual(true, (try config.get("given")).?.bool);
}

const CountingSource = struct {
    calls: u32 = 0,

    fn load(context: ?*anyopaque, _: Io, arena: Allocator, diag: ?*Diagnostic) anyerror!Value {
        const self: *CountingSource = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        if (self.calls == 3) {
            if (diag) |d| d.message = "store unreachable";
            return error.ConnectionRefused;
        }
        var tree: Value = .empty_table;
        try tree.put(arena, "remote.calls", .{ .int = self.calls });
        return tree;
    }
};

test "a Source loads like a file, and reload calls it again" {
    var counter: CountingSource = .{};
    const source: Source = .{
        .context = &counter,
        .name = "store:app",
        .load = CountingSource.load,
    };
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadFrom(testing.io, source, null);
    try testing.expectEqual(1, (try config.get("remote.calls")).?.int);
    try testing.expectEqualStrings("store:app", (try config.explain("remote.calls")).?.source);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const changes = try config.reload(testing.io, arena.allocator(), null);
    try testing.expectEqual(1, changes.len);
    try testing.expectEqual(2, (try config.get("remote.calls")).?.int);

    var diag: Diagnostic = .{};
    const failed = config.reload(testing.io, arena.allocator(), &diag);
    try testing.expectError(error.SourceFailed, failed);
    try testing.expectEqualStrings("store:app", diag.key);
    try testing.expectEqualStrings("ConnectionRefused: store unreachable", diag.message);
    try testing.expectEqual(2, (try config.get("remote.calls")).?.int);
}

test "an encrypted file loads with the passphrase, and its keys are secret" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const envelope = try encrypted.encrypt(
        io,
        arena.allocator(),
        "[db]\npassword = \"hunter2\"\n[profiles.prod.db]\nuser = \"admin\"\n",
        "pass",
        .toml,
        .{ .t = 1, .m = 64, .p = 1 },
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "secrets.toml.enc", .data = envelope });

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const name = "secrets.toml.enc";
    const locked = config.loadFile(io, tmp.dir, name, null, null);
    try testing.expectError(error.PassphraseRequired, locked);
    config.usePassphrase("nope");
    try testing.expectError(error.WrongPassphrase, config.loadFile(io, tmp.dir, name, null, null));
    config.usePassphrase("pass");
    try config.loadFile(io, tmp.dir, "secrets.toml.enc", null, null);
    try testing.expectEqualStrings("hunter2", (try config.get("db.password")).?.string);
    try testing.expect(config.isSecret("db.password"));
    // A profile's values are secret where it puts them, too.
    try config.useProfile("prod");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try config.write(&out.writer, .json, .{});
    try testing.expect(std.mem.indexOf(u8, out.written(), "admin") == null);
}

test "loadReader streams JSON and YAML and reads other formats whole" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    var json_reader: Io.Reader = .fixed("{\"a\": {\"b\": 1}}");
    try config.loadReader("stdin", &json_reader, .json, null);
    var toml_reader: Io.Reader = .fixed("c = 2\n");
    try config.loadReader("pipe", &toml_reader, .toml, null);
    try testing.expectEqual(1, (try config.get("a.b")).?.int);
    try testing.expectEqualStrings("pipe", (try config.explain("c")).?.source);
    var bad: Io.Reader = .fixed("[1]");
    try testing.expectError(error.SyntaxError, config.loadReader("x", &bad, .json, null));
    var yaml_reader: Io.Reader = .fixed("d:\n  e: 3\nf: [1, 2]\n");
    try config.loadReader("yaml", &yaml_reader, .yaml, null);
    try testing.expectEqual(3, (try config.get("d.e")).?.int);
    var list: Io.Reader = .fixed("- 1\n");
    var diag: Diagnostic = .{};
    try testing.expectError(error.SyntaxError, config.loadReader("y", &list, .yaml, &diag));
}

test "views read a section with relative keys, and decode it" {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadText(
        "app.toml",
        "[db]\nhost = \"h\"\nport = 70000\n[db.pool]\nsize = 4\n",
        .toml,
        null,
    );
    const db = config.view("db");
    try testing.expectEqualStrings("h", (try db.getString("host")).?);
    const pool = try db.view("pool");
    try testing.expectEqual(4, (try pool.getInt(u8, "size")).?);
    const Db = struct { host: []const u8, port: u16 };
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidValue, db.decode(Db, .{}, &diag));
    try testing.expectEqualStrings("db.port", diag.key);
    try testing.expectEqualStrings("app.toml", diag.file);
    try testing.expectEqual(3, diag.line);
    const Pool = struct { size: u8 = 1, idle: u8 = 2 };
    const decoded = try pool.decode(Pool, .{}, null);
    try testing.expectEqual(4, decoded.size);
    try testing.expectEqual(2, (try config.view("absent").decode(Pool, .{}, null)).idle);
}

test "resolvers expand ${name:argument} without making the key secret" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{
        .sub_path = "app.toml",
        .data = "greeting = \"hi ${upper:there}, ${ref}\"\nother = \"${missing:x}\"\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "ok.toml", .data = "g = \"${upper:abc}${x}\"\n" });
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.addResolver("upper", .{ .fetch = struct {
        fn fetch(_: ?*anyopaque, _: Io, arena: Allocator, name: []const u8) anyerror!?[]const u8 {
            const out = try arena.alloc(u8, name.len);
            return std.ascii.upperString(out, name);
        }
    }.fetch });
    try config.loadFile(io, tmp.dir, "ok.toml", null, null);
    try testing.expectEqualStrings("ABC${x}", (try config.getString("g")).?);
    try testing.expect(!config.isSecret("g"));
    try config.addResolver("missing", .{ .fetch = struct {
        fn fetch(_: ?*anyopaque, _: Io, _: Allocator, _: []const u8) anyerror!?[]const u8 {
            return null;
        }
    }.fetch });
    var diag: Diagnostic = .{};
    try testing.expectError(
        error.SecretNotFound,
        config.loadFile(io, tmp.dir, "app.toml", null, &diag),
    );
    try testing.expectEqualStrings("other", diag.key);
    try testing.expectEqualStrings("nothing for ${missing:x}", diag.message);
}

test "findFile looks upward first, when asked, then in dirs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/.toolrc.json", .data = "{}" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const start = try std.fs.path.join(testing.allocator, &.{ root, "a", "b" });
    defer testing.allocator.free(start);
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const found = try config.findFile(io, .{ .name = ".toolrc", .upward = true, .start = start });
    // In the separator `start` was written with.
    const sep = std.fs.path.sep_str;
    try testing.expect(std.mem.endsWith(u8, found.?, sep ++ "a" ++ sep ++ ".toolrc.json"));
    // Not upward: only `dirs`.
    try testing.expectEqual(
        null,
        try config.findFile(io, .{ .name = ".toolrc", .dirs = &.{start} }),
    );
    // Stops at $HOME.
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("HOME", start);
    config.useEnv(&environ);
    try testing.expectEqual(
        null,
        try config.findFile(io, .{ .name = ".toolrc", .upward = true, .start = start }),
    );
}

test "variants load over the base file, in order, and missing ones are skipped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "conf");
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/app.toml", .data = "port = 1\nname = \"a\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/app.production.toml", .data = "port = 2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/app.local.toml", .data = "name = \"me\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = "A=1\nB=1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".env.local", .data = "B=2\n" });

    var config: Config = .init(testing.allocator);
    defer config.deinit();
    const variants: []const []const u8 = &.{ "production", "staging", "local" };
    const found = try config.loadVariants(io, tmp.dir, "conf/app.toml", variants, null, null);
    try testing.expectEqual(2, found);
    try testing.expectEqual(2, (try config.get("port")).?.int);
    try testing.expectEqualStrings("me", (try config.get("name")).?.string);
    const origin = (try config.explain("port")).?;
    try testing.expect(std.mem.endsWith(u8, origin.source, "app.production.toml"));

    const local: []const []const u8 = &.{"local"};
    try testing.expectEqual(1, try config.loadVariants(io, tmp.dir, ".env", local, null, null));
    // dotenv keys are lowercased.
    try testing.expectEqualStrings("2", (try config.get("b")).?.string);
    try testing.expectError(
        error.FileNotFound,
        config.loadVariants(io, tmp.dir, "nope.toml", local, null, null),
    );
}

const EditServer = struct { host: []const u8 = "localhost", port: u16 = 8080 };

const EditSettings = settings_.settings(struct {
    server: EditServer = .{},
    mode: enum { fast, slow } = .fast,
}, field.Set(.{field.Spec(EditServer){ .fields = .{
    .port = .{ .checks = &.{.min(1024)} },
} }}), .{});

test "setInFile writes through a symbolic link" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dotfiles");
    try tmp.dir.writeFile(io, .{ .sub_path = "dotfiles/app.toml", .data = "port = 1\n" });
    try tmp.dir.symLink(io, "dotfiles/app.toml", "app.toml", .{});
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    try config.setInFile(io, struct { port: u16 = 0 }, "port", 2, .{}, null);
    const text = try tmp.dir.readFileAlloc(io, "dotfiles/app.toml", testing.allocator, .unlimited);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("port = 2\n", text);
}

/// Loads `name` holding `text` from a temporary directory, sets `server.port` to 9090 in
/// it, and checks the file then holds `expected` and the configuration reads it.
fn expectSetInFile(name: []const u8, text: []const u8, expected: []const u8) !void {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = text });
    var config: Config = try .initFor(EditSettings, testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, name, null, null);
    var diag: Diagnostic = .{};
    try config.setInFile(io, EditSettings, "server.port", 9090, .{}, &diag);
    const written = try tmp.dir.readFileAlloc(io, name, testing.allocator, .unlimited);
    defer testing.allocator.free(written);
    try testing.expectEqualStrings(expected, written);
    try testing.expectEqual(9090, (try config.getInt(u16, "server.port")).?);
    try testing.expect(!config.changed(io));
}

test "setInFile from several programs at once loses none of their changes" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // no `replace.hold`
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = "a = 0\nb = 0\nc = 0\nd = 0\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = before });
    const Program = struct {
        fn run(dir: Io.Dir, key: []const u8) !void {
            const Letters = struct { a: u8, b: u8, c: u8, d: u8 };
            for (1..6) |i| {
                var config: Config = .init(testing.allocator);
                defer config.deinit();
                try config.loadFile(testing.io, dir, "app.toml", null, null);
                try config.setInFile(testing.io, Letters, key, i, .{}, null);
            }
        }
    };
    var tasks: [4]Io.Future(@typeInfo(@TypeOf(Program.run)).@"fn".return_type.?) = undefined;
    for (&tasks, [_][]const u8{ "a", "b", "c", "d" }) |*task, key| {
        task.* = try io.concurrent(Program.run, .{ tmp.dir, key });
    }
    var failed: ?anyerror = null;
    for (&tasks) |*task| task.await(io) catch |err| {
        failed = err;
    };
    if (failed) |err| return err;
    const text = try tmp.dir.readFileAlloc(io, "app.toml", testing.allocator, .unlimited);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("a = 5\nb = 5\nc = 5\nd = 5\n", text);
}

test "setInFile edits each format in place" {
    try expectSetInFile(
        "app.toml",
        "# the server\n[server]\nport = 8080 # its port\n",
        "# the server\n[server]\nport = 9090 # its port\n",
    );
    try expectSetInFile(
        "app.json",
        "{\n  \"server\": { \"port\": 8080 }\n}\n",
        "{\n  \"server\": { \"port\": 9090 }\n}\n",
    );
    try expectSetInFile(
        "app.yaml",
        "server:\n  # its port\n  port: 8080\n",
        "server:\n  # its port\n  port: 9090\n",
    );
    try expectSetInFile(
        "app.ini",
        "; the server\n[server]\nport = 8080\n",
        "; the server\n[server]\nport = 9090\n",
    );
    try expectSetInFile(
        ".env",
        "# the server\nSERVER__PORT=8080\n",
        "# the server\nSERVER__PORT=9090\n",
    );
    // A key the file does not have yet.
    try expectSetInFile("app.toml", "# empty\n", "# empty\n\n[server]\nport = 9090\n");
}

test "setInFile refuses what the settings refuse, and leaves the file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = "[server]\nport = 8080\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = text });
    var config: Config = try .initFor(EditSettings, testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    var diag: Diagnostic = .{};
    try testing.expectError(
        error.InvalidValue,
        config.setInFile(io, EditSettings, "server.port", 80, .{}, &diag),
    );
    try testing.expectEqualStrings("server.port", diag.key);
    try testing.expectEqualStrings("app.toml", diag.file);
    try testing.expectError(
        error.InvalidValue,
        config.setInFile(io, EditSettings, "server.port", "many", .{}, &diag),
    );
    try testing.expectError(
        error.InvalidValue,
        config.setInFile(io, EditSettings, "mode", "medium", .{}, &diag),
    );
    try testing.expectError(
        error.InvalidValue,
        config.setInFile(io, EditSettings, "server.prot", 9090, .{}, &diag),
    );
    const written = try tmp.dir.readFileAlloc(io, "app.toml", testing.allocator, .unlimited);
    defer testing.allocator.free(written);
    try testing.expectEqualStrings(text, written);
    try testing.expectEqual(8080, (try config.getInt(u16, "server.port")).?);
    try config.setInFile(io, EditSettings, "mode", "slow", .{}, &diag);
    try testing.expectEqualStrings("slow", (try config.getString("mode")).?);
}

test "setInFile writes the file that sets the key, or the one given" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "base.toml", .data = "mode = \"fast\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "local.toml", .data = "[server]\nhost = \"a\"\n" });
    var config: Config = try .initFor(EditSettings, testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "base.toml", null, null);
    try config.loadFile(io, tmp.dir, "local.toml", null, null);
    try config.setInFile(io, EditSettings, "mode", "slow", .{}, null);
    // Set by neither: the file loaded last.
    try config.setInFile(io, EditSettings, "server.port", 2000, .{}, null);
    const base = try tmp.dir.readFileAlloc(io, "base.toml", testing.allocator, .unlimited);
    defer testing.allocator.free(base);
    try testing.expectEqualStrings("mode = \"slow\"\n", base);
    const local = try tmp.dir.readFileAlloc(io, "local.toml", testing.allocator, .unlimited);
    defer testing.allocator.free(local);
    try testing.expectEqualStrings("[server]\nhost = \"a\"\nport = 2000\n", local);
    try testing.expectEqualStrings("local.toml", (try config.explain("server.port")).?.source);

    // A file not loaded is made, and loaded over the others.
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const user = try std.fs.path.join(testing.allocator, &.{ root, "user", "app.toml" });
    defer testing.allocator.free(user);
    try config.setInFile(io, EditSettings, "server.host", "b", .{ .file = user }, null);
    try testing.expectEqualStrings("b", (try config.getString("server.host")).?);
    const made = try tmp.dir.readFileAlloc(io, "user/app.toml", testing.allocator, .unlimited);
    defer testing.allocator.free(made);
    try testing.expectEqualStrings("[server]\nhost = \"b\"\n", made);
}

test "unsetInFile removes the key, and the default applies again" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "app.yaml",
        .data = "# kept\nmode: slow\nserver:\n  host: a\n  port: 9000\n",
    });
    var config: Config = try .initFor(EditSettings, testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.yaml", null, null);
    try testing.expect(try config.unsetInFile(io, EditSettings, "server.port", .{}, null));
    try testing.expect(!try config.unsetInFile(io, EditSettings, "server.port", .{}, null));
    try testing.expectEqual(8080, (try config.getInt(u16, "server.port")).?);
    const written = try tmp.dir.readFileAlloc(io, "app.yaml", testing.allocator, .unlimited);
    defer testing.allocator.free(written);
    try testing.expectEqualStrings("# kept\nmode: slow\nserver:\n  host: a\n", written);
}

test "reload over and over holds steady memory, whatever fails" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var counting: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var config: Config = .init(counting.allocator());
    defer config.deinit();
    try config.useIncludes("include");
    // A source that is down every third time.
    const Flaky = struct {
        loads: usize = 0,

        fn load(context: ?*anyopaque, _: Io, arena: Allocator, diag: ?*Diagnostic) anyerror!Value {
            const s: *@This() = @ptrCast(@alignCast(context.?));
            s.loads += 1;
            if (s.loads % 3 == 0) {
                diag.?.message = try std.fmt.allocPrint(arena, "no answer to {d}", .{s.loads});
                return error.Down;
            }
            var tree: Value = .empty_table;
            try tree.put(arena, "loads", .{ .int = @intCast(s.loads % 10) });
            return tree;
        }
    };
    var flaky: Flaky = .{};
    try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = "port = 0\n" });
    try config.loadFile(io, tmp.dir, "app.toml", null, null);
    try config.loadFrom(io, .{ .context = &flaky, .name = "flaky", .load = Flaky.load }, null);
    const texts = [_][]const u8{
        "port = 1\nname = \"a longer value, to be freed\"\n",
        "port = = 1\n",
        "include = \"more.toml\"\nport = 2\n",
        "include = \"app.toml\"\n",
        "include = \"missing.toml\"\n",
        "token = \"${secret:env:NOT_SET}\"\n",
        "include = 3\n",
    };
    var peak: usize = 0;
    var failures: usize = 0;
    for (0..700) |i| {
        try tmp.dir.writeFile(io, .{ .sub_path = "app.toml", .data = texts[i % texts.len] });
        try tmp.dir.writeFile(io, .{
            .sub_path = "more.toml",
            .data = if (i % 2 == 0) "more = 1\n" else "more = [1, 2]\n",
        });
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var diag: Diagnostic = .{};
        if (config.reload(io, arena.allocator(), &diag)) |_| {} else |err| {
            failures += 1;
            try testing.expect(diag.message.len > 0 or err == error.FileNotFound);
        }
        const live = counting.allocated_bytes - counting.freed_bytes;
        // Every pairing of a text with a source that is up or down, twice over.
        // Arenas keep blocks of varying sizes, so the bound has a little room.
        if (i < 2 * 3 * texts.len) {
            peak = @max(peak, live);
        } else try testing.expect(live <= peak + 4096);
    }
    try testing.expect(failures > 400);
    // What was loaded still is: the last good reload's.
    try testing.expect((try config.get("port")) != null);
}

test "setInFile names a format it cannot edit in place, and rewrites when allowed" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "app.kdl", .data = "// a comment\nmode (u8)1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app.hcl", .data = "mode = \"fast${x}\"\n" });
    var config: Config = try .initFor(EditSettings, testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "app.hcl", null, null);
    try config.loadFile(io, tmp.dir, "app.kdl", null, null);
    var diag: Diagnostic = .{};
    try testing.expectError(
        error.NotEditable,
        config.setInFile(io, EditSettings, "mode", "slow", .{}, &diag),
    );
    try testing.expectEqualStrings(
        "app.kdl: kdl cannot make this change in place; " ++
            "rewrite would write the whole file, losing its comments",
        try std.fmt.allocPrint(config.arena.allocator(), "{f}", .{diag}),
    );
    try config.setInFile(io, EditSettings, "mode", "slow", .{ .rewrite = true }, null);
    try testing.expectEqualStrings("slow", (try config.getString("mode")).?);
    try testing.expectError(
        error.NotEditable,
        config.setInFile(io, EditSettings, "mode", "slow", .{ .file = "app.hcl" }, &diag),
    );
    try testing.expectEqualStrings(
        "hcl cannot make this change: only literal attributes are set or removed, in place",
        diag.message,
    );

    try config.loadText("given", "mode = \"fast\"\n", .toml, null);
    try testing.expectError(
        error.NotEditable,
        config.setInFile(io, EditSettings, "mode", "slow", .{}, &diag),
    );
}

test "setInFile checks the value written, though a higher layer sets the key" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "user.toml", .data = "[server]\nport = 8080\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "local.toml", .data = "[server]\nport = 9000\n" });
    var config: Config = try .initFor(EditSettings, testing.allocator);
    defer config.deinit();
    try config.loadFile(io, tmp.dir, "user.toml", null, null);
    try config.loadFile(io, tmp.dir, "local.toml", null, null);
    const options: FileEditOptions = .{ .file = "user.toml" };
    try testing.expectError(
        error.InvalidValue,
        config.setInFile(io, EditSettings, "server.port", 80, options, null),
    );
    try config.set("server.port", 9001);
    try testing.expectError(
        error.InvalidValue,
        config.setInFile(io, EditSettings, "server.port", 81, .{}, null),
    );
    const user = try tmp.dir.readFileAlloc(io, "user.toml", testing.allocator, .unlimited);
    defer testing.allocator.free(user);
    try testing.expectEqualStrings("[server]\nport = 8080\n", user);
    const local = try tmp.dir.readFileAlloc(io, "local.toml", testing.allocator, .unlimited);
    defer testing.allocator.free(local);
    try testing.expectEqualStrings("[server]\nport = 9000\n", local);
}
