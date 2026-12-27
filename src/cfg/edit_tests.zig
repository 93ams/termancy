//! The tests of `edit.zig`.

const std = @import("std");
const Value = @import("value.zig").Value;
const Format = @import("format.zig").Format;
const edit = @import("edit.zig");
const Edit = edit.Edit;
const Change = edit.Change;
const apply = edit.apply;
const applyAll = edit.applyAll;
const rename = edit.rename;
const reformat = edit.reformat;
const sort = edit.sort;
const testing = std.testing;

test "Change is Edit" {
    try std.testing.expect(Change == Edit);
}

fn expectEdit(format: Format, source: []const u8, change: Edit, expected: ?[]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const edited = try apply(arena.allocator(), format, source, change);
    if (expected) |text| {
        try testing.expectEqualStrings(text, edited orelse return error.TestExpectedEdit);
    } else {
        try testing.expectEqual(null, edited);
    }
}

test "KDL: change, add, and remove, keeping comments" {
    const source =
        \\// A service.
        \\name "demo" // shown
        \\ports 80 443
        \\server tls=#true host="a" // here
        \\/* old */ level (u8)1
        \\
        \\// The listener.
        \\listen "a" {
        \\  addr #"C:\x"#
        \\  /- old 1
        \\}
        \\listen "b" { addr "y"; }
        \\hook { run 1 }
        \\hook { run 2 }
        \\hook { run 3 }
        \\
    ;
    const Case = struct { Edit, []const u8, []const u8 };
    var two: [2]Value = .{ .{ .int = 1 }, .{ .string = "x y" } };
    var table: Value = .empty_table;
    defer table.table.deinit(testing.allocator);
    try table.table.put(testing.allocator, "k", .{ .array = .fromOwnedSlice(&two) });
    for ([_]Case{
        .{ setTo("name", .{ .string = "a \"b\"" }), "\"demo\"", "\"a \\\"b\\\"\"" },
        .{ setTo("name", .{ .array = .fromOwnedSlice(&two) }), "\"demo\"", "1 \"x y\"" },
        .{ setTo("ports", .{ .int = 1 }), "80 443", "1" },
        .{ setTo("ports.1", .{ .int = 444 }), "80 443", "80 444" },
        .{ setTo("ports.2", .{ .int = 444 }), "80 443", "80 443 444" },
        .{ setTo("server.tls", .{ .bool = false }), "tls=#true", "tls=#false" },
        .{ setTo("server.port", .{ .int = 1 }), "host=\"a\"", "host=\"a\" port=1" },
        .{ setTo("level", .{ .int = 2 }), "(u8)1", "(u8)2" },
        .{ setTo("listen.a.addr", .{ .string = "z" }), "#\"C:\\x\"#", "\"z\"" },
        .{ setTo("listen.a.new", .null), "old 1\n", "old 1\n  new #null\n" },
        .{ setTo("listen.b.new", .{ .int = 1 }), "\"y\";", "\"y\"; new 1;" },
        .{ setTo("hook.1.new", .{ .int = 1 }), "run 2", "run 2; new 1" },
        .{ setTo("hook.2.run", .{ .int = 9 }), "run 3", "run 9" },
        .{ setTo("listen.a.t", table), "old 1\n", "old 1\n  t {\n      k 1 \"x y\"\n  }\n" },
        .{ setTo("a.b", .{ .int = 1 }), "run 3 }\n", "run 3 }\na {\n    b 1\n}\n" },
        .{ .{ .unset = "name" }, "// A service.\nname \"demo\" // shown\n", "" },
        .{ .{ .unset = "level" }, "level (u8)1", "" },
        .{ .{ .unset = "server.tls" }, " tls=#true", "" },
        .{ .{ .unset = "hook.0" }, "hook { run 1 }\n", "" },
        .{ .{ .unset = "listen.b.addr" }, "addr \"y\"; ", "" },
        .{
            .{ .unset = "listen" },
            source[std.mem.indexOf(u8, source, "// The").?..std.mem.indexOf(u8, source, "hook").?],
            "",
        },
    }) |case| try expectReplaced(.kdl, source, case[0], case[1], case[2]);
    // A type names the value's; what is a table is not one value; two are not one.
    try expectEdit(.kdl, source, setTo("level", .{ .string = "x" }), null);
    try expectEdit(.kdl, source, setTo("listen", .{ .int = 1 }), null);
    try expectEdit(.kdl, source, .{ .unset = "ports.0" }, null);
    try expectEdit(.kdl, "a 1 /* c */ 2\n", setTo("a", .{ .int = 1 }), null);
    try expectEdit(.kdl, "a", setTo("a", .{ .int = 1 }), "a 1");
    try expectEdit(.kdl, "a {}\n", setTo("a.b", .{ .int = 1 }), "a { b 1 }\n");
    try expectEdit(.kdl, "a 1", setTo("b", .{ .int = 1 }), "a 1\nb 1\n");
}

test "HCL: literal attributes change, and what is evaluated does not" {
    const source =
        \\# A service.
        \\name = "demo" # shown
        \\tags = ["a", { k = 1 }]
        \\made = "x-${var.y}"
        \\some = [
        \\  1, # one
        \\]
        \\
        \\# Where to listen.
        \\server "a" {
        \\  port = 80 // default
        \\  tls {}
        \\}
        \\hook { run = 1 }
        \\hook { run = 2 }
        \\text = <<EOT
        \\name = "demo"
        \\EOT
        \\
    ;
    const Case = struct { Edit, []const u8, []const u8 };
    var two: [2]Value = .{ .{ .int = 1 }, .{ .float = 2 } };
    for ([_]Case{
        .{ setTo("name", .{ .string = "a \"b\"\n" }), "\"demo\" #", "\"a \\\"b\\\"\\n\" #" },
        .{ setTo("tags.1.k", .{ .bool = true }), "k = 1", "k = true" },
        .{ setTo("tags", .null), "[\"a\", { k = 1 }]", "null" },
        .{ setTo("server.a.port", .{ .int = 81 }), "80 //", "81 //" },
        .{ setTo("server.a.on", .{ .bool = true }), "// default\n", "// default\n  on = true\n" },
        .{ setTo("server.a.tls.on", .{ .bool = true }), "{}", "{ on = true }" },
        .{ setTo("hook.1.run", .{ .int = 3 }), "run = 2", "run = 3" },
        .{
            setTo("new", .{ .array = .fromOwnedSlice(&two) }),
            "\"demo\"\nEOT\n",
            "\"demo\"\nEOT\nnew = [1, 2.0]\n",
        },
        .{ .{ .unset = "name" }, "# A service.\nname = \"demo\" # shown\n", "" },
        .{ .{ .unset = "server.a.port" }, "  port = 80 // default\n", "" },
        .{ .{ .unset = "hook.0.run" }, "run = 1 ", "" },
    }) |case| try expectReplaced(.hcl, source, case[0], case[1], case[2]);
    var table: Value = .empty_table;
    defer table.table.deinit(testing.allocator);
    try table.table.put(testing.allocator, "k", .{ .int = 1 });
    for ([_]Edit{
        // A template, a comment within, a heredoc, and what would become a template.
        setTo("made", .{ .int = 1 }),
        .{ .unset = "made" },
        setTo("some", .{ .int = 1 }),
        setTo("text", .{ .string = "x" }),
        .{ .unset = "text" },
        setTo("name", .{ .string = "${x}" }),
        // Blocks, and what could be one.
        setTo("server.a", table),
        .{ .unset = "server" },
        .{ .unset = "server.a.tls" },
        setTo("new", table),
        setTo("new.k", .{ .int = 1 }),
        // A block on one line has one attribute.
        setTo("hook.0.new", .{ .int = 1 }),
        setTo("a b", .{ .int = 1 }),
        .{ .unset = "tags.0" },
        setTo("name", .{ .float = std.math.nan(f64) }),
    }) |change| try expectEdit(.hcl, source, change, null);
    try expectEdit(.hcl, "", setTo("a", .{ .int = 1 }), "a = 1\n");
    try expectEdit(.hcl, "b {\n}", setTo("b.a", .{ .int = 1 }), "b {\n  a = 1\n}");
}

test "property lists: change, add, and remove, keeping comments" {
    const source =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<plist version="1.0">
        \\<!-- The job. -->
        \\<dict>
        \\  <key>Label</key>
        \\  <string>a &amp; b</string> <!-- its name -->
        \\  <!-- How. -->
        \\  <key>Args</key>
        \\  <array>
        \\    <string>x</string>
        \\    <!-- last -->
        \\    <string>y</string>
        \\  </array>
        \\  <key>Env</key> <dict><key>A</key><string>1</string></dict>
        \\  <key>Icon</key>
        \\  <data>
        \\    AAEC
        \\  </data>
        \\  <key>None</key> <dict/>
        \\</dict>
        \\</plist>
        \\
    ;
    const Case = struct { Edit, []const u8, []const u8 };
    var two: [2]Value = .{ .{ .int = 1 }, .{ .bool = true } };
    const list: Value = .{ .array = .fromOwnedSlice(&two) };
    for ([_]Case{
        .{ setTo("Label", .{ .string = "<c>" }), "a &amp; b", "&lt;c&gt;" },
        .{ setTo("Label", .{ .int = 3 }), "<string>a &amp; b</string>", "<integer>3</integer>" },
        .{ setTo("Args.1", .{ .string = "z" }), ">y<", ">z<" },
        .{ setTo("Args.2", .{ .bool = true }), ">y</string>\n", ">y</string>\n    <true/>\n" },
        .{ setTo("Icon", .{ .string = "AAED" }), "\n    AAEC\n  ", "AAED" },
        .{
            setTo("Label", list),
            "<string>a &amp; b</string>",
            "<array>\n    <integer>1</integer>\n    <true/>\n  </array>",
        },
        .{ setTo("Env.B", .{ .bool = true }), "g></dict>", "g><key>B</key><true/></dict>" },
        .{
            setTo("None.a.b", .{ .int = 1 }),
            "<dict/>",
            "<dict>\n    <key>a</key>\n    <dict>\n      <key>b</key>\n      " ++
                "<integer>1</integer>\n    </dict>\n  </dict>",
        },
        .{ setTo("New", .{ .bool = true }), "<dict/>\n", "<dict/>\n  <key>New</key> <true/>\n" },
        .{
            .{ .unset = "Label" },
            "  <key>Label</key>\n  <string>a &amp; b</string> <!-- its name -->\n",
            "",
        },
        .{ .{ .unset = "Args.1" }, "    <!-- last -->\n    <string>y</string>\n", "" },
        .{ .{ .unset = "Env.A" }, "<key>A</key><string>1</string>", "" },
    }) |case| try expectReplaced(.plist, source, case[0], case[1], case[2]);
    // A comment within what would be replaced, and what a property list cannot hold.
    try expectEdit(.plist, source, setTo("Args", .{ .int = 1 }), null);
    try expectEdit(.plist, source, setTo("Label", .null), null);
    try expectEdit(.plist, source, setTo("Args.7", .{ .int = 1 }), null);
    // The rest of a document may hold what the writer writes as something else.
    try expectEdit(
        .plist,
        "<dict><key>a</key><real>inf</real><key>b</key><true/></dict>",
        setTo("b", .{ .bool = false }),
        "<dict><key>a</key><real>inf</real><key>b</key><false/></dict>",
    );
}

test "CSV: fields and rows change where they are" {
    const source = "name,\"note\"\nAda,\"says \"\"hi\"\"\"\n\nBob,x\n";
    const Case = struct { Edit, []const u8, []const u8 };
    var row: Value = .empty_table;
    defer row.table.deinit(testing.allocator);
    try row.table.put(testing.allocator, "note", .{ .string = "a,b" });
    try row.table.put(testing.allocator, "name", .{ .int = 7 });
    for ([_]Case{
        .{ setTo("0.note", .{ .string = "\"" }), "\"says \"\"hi\"\"\"", "\"\"\"\"" },
        .{ setTo("1.note", .{ .string = "a\nb" }), "Bob,x", "Bob,\"a\nb\"" },
        .{ setTo("1.name", .{ .int = 3 }), "Bob", "3" },
        .{ setTo("1.name", .null), "Bob", "" },
        .{ setTo("0", row), "Ada,\"says \"\"hi\"\"\"", "7,\"a,b\"" },
        .{ setTo("2", row), "Bob,x\n", "Bob,x\n7,\"a,b\"\n" },
        .{ .{ .unset = "1" }, "Bob,x\n", "" },
    }) |case| try expectReplaced(.csv, source, case[0], case[1], case[2]);
    try expectEdit(.csv, source, .{ .unset = "0.note" }, null);
    try expectEdit(.csv, source, setTo("0.new", .{ .int = 1 }), null);
    try expectEdit(.csv, source, setTo("3", row), null);
    try expectEdit(.csv, "a\nx", setTo("0.a", .null), "a\n\"\"");
    const tabbed = setTo("0.b", .{ .string = "x\ty" });
    try expectEdit(.tsv, "a\tb\n1\t2\n", tabbed, "a\tb\n1\t\"x\ty\"\n");
}

/// Expects `change` to replace `old`, which `source` has once, with `new`, and no more; and
/// the same with every line ended by CRLF, and after a byte order mark.
fn expectReplaced(
    format: Format,
    source: []const u8,
    change: Edit,
    old: []const u8,
    new: []const u8,
) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(1, std.mem.count(u8, source, old));
    const expected = try std.mem.replaceOwned(u8, a, source, old, new);
    errdefer std.debug.print("{t}: \"{s}\" to \"{s}\"\n", .{ format, old, new });
    try expectEdit(format, source, change, expected);
    const bom = "\xEF\xBB\xBF";
    try expectEdit(
        format,
        try std.mem.concat(a, u8, &.{ bom, source }),
        change,
        try std.mem.concat(a, u8, &.{ bom, expected }),
    );
    // A line break within a CSV field is written as it was given.
    if (change == .set and change.set.value == .string and
        std.mem.indexOfScalar(u8, change.set.value.string, '\n') != null) return;
    try expectEdit(
        format,
        try std.mem.replaceOwned(u8, a, source, "\n", "\r\n"),
        change,
        try std.mem.replaceOwned(u8, a, expected, "\n", "\r\n"),
    );
}

test "edits keep a byte order mark" {
    const bom = "\xEF\xBB\xBF";
    try expectEdit(.toml, bom ++ "# c\na = 1\n", setTo("b", .{ .int = 2 }), bom ++ "# c\na = 1\nb = 2\n");
    try expectEdit(.toml, bom ++ "a = 1\n", setTo("a", .{ .int = 2 }), bom ++ "a = 2\n");
    try expectEdit(.json, bom ++ "{\"a\": 1}", setTo("a", .{ .int = 2 }), bom ++ "{\"a\": 2}");
    try expectEdit(.dotenv, bom ++ "A=1\n", setTo("a", .{ .string = "2" }), bom ++ "A=2\n");
    try expectEdit(.ini, bom ++ "a=1\n", setTo("a", .{ .int = 2 }), bom ++ "a=2\n");
    try expectEdit(.yaml, bom ++ "a: 1\n", setTo("b", .{ .int = 2 }), bom ++ "a: 1\nb: 2\n");
    try expectEdit(.toml, bom ++ "[s]\nx = 1\n", setTo("a", .{ .int = 2 }), bom ++ "a = 2\n\n[s]\nx = 1\n");
    try expectEdit(.dotenv, bom, setTo("a", .{ .string = "1" }), bom ++ "A=1\n");
    try expectEdit(.zon, bom ++ ".{ .a = 1 }", setTo("a", .{ .int = 2 }), bom ++ ".{ .a = 2 }");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]Format{ .toml, .dotenv }) |format| {
        const source = if (format == .toml) bom ++ "a   =   1\n" else bom ++ "A=1\n";
        const formatted = (try reformat(arena.allocator(), format, source)).?;
        try testing.expect(std.mem.startsWith(u8, formatted, bom));
    }
}

fn setTo(key: []const u8, value: Value) Edit {
    return .{ .set = .{ .key = key, .value = value } };
}

const toml_source =
    \\# Service configuration.
    \\name = "demo" # shown in logs
    \\
    \\[server]
    \\# Where to listen.
    \\host = 'localhost'
    \\port = 8080 # default
    \\
    \\# Upstreams, in order.
    \\[[upstream]]
    \\url = "http://a"
    \\
    \\[[upstream]]
    \\url = "http://b"
    \\
;

test "TOML: changing a value keeps everything else" {
    try expectEdit(.toml, toml_source, setTo("server.port", .{ .int = 9090 }),
        \\# Service configuration.
        \\name = "demo" # shown in logs
        \\
        \\[server]
        \\# Where to listen.
        \\host = 'localhost'
        \\port = 9090 # default
        \\
        \\# Upstreams, in order.
        \\[[upstream]]
        \\url = "http://a"
        \\
        \\[[upstream]]
        \\url = "http://b"
        \\
    );
}

test "TOML: a value in an array of tables" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const edited = (try apply(arena.allocator(), .toml, toml_source, setTo(
        "upstream.1.url",
        .{ .string = "http://c" },
    ))).?;
    try testing.expect(std.mem.indexOf(u8, edited, "url = \"http://a\"") != null);
    try testing.expect(std.mem.indexOf(u8, edited, "url = \"http://c\"") != null);
    try testing.expect(std.mem.indexOf(u8, edited, "# Upstreams, in order.") != null);
}

test "TOML: a new key goes into the deepest matching section" {
    try expectEdit(.toml, toml_source, setTo("server.tls.cert", .{ .string = "c.pem" }),
        \\# Service configuration.
        \\name = "demo" # shown in logs
        \\
        \\[server]
        \\# Where to listen.
        \\host = 'localhost'
        \\port = 8080 # default
        \\tls.cert = "c.pem"
        \\
        \\# Upstreams, in order.
        \\[[upstream]]
        \\url = "http://a"
        \\
        \\[[upstream]]
        \\url = "http://b"
        \\
    );
    try expectEdit(.toml, "# Only a comment.\n", setTo("debug", .{ .bool = true }),
        \\# Only a comment.
        \\debug = true
        \\
    );
    try expectEdit(.toml, "[a]\nx = 1\n", setTo("top", .{ .int = 1 }),
        \\top = 1
        \\
        \\[a]
        \\x = 1
        \\
    );
    try expectEdit(.toml, "a = 1", setTo("b", .{ .int = 2 }), "a = 1\nb = 2\n");
    try expectEdit(.toml, "", setTo("a.\"b.c\"", .{ .int = 2 }), "[a]\n\"b.c\" = 2\n");
}

test "TOML: a nested key nothing starts yet gets its own section, at the end" {
    try expectEdit(.toml, "# Mine.\nroots = [\"/src\"]\n\n", setTo("fetch.concurrency", .{
        .int = 8,
    }), "# Mine.\nroots = [\"/src\"]\n\n[fetch]\nconcurrency = 8\n");
    // Where the table is started already, by a dotted key, the key joins it there.
    const dotted = "fetch.timeout = 1\n";
    const joined = "fetch.timeout = 1\nfetch.concurrency = 8\n";
    try expectEdit(.toml, dotted, setTo("fetch.concurrency", .{ .int = 8 }), joined);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const changes = [_]Edit{
        setTo("roots", .{ .string = "/src" }),
        setTo("fetch.concurrency", .{ .int = 8 }),
        setTo("depth", .{ .int = 2 }),
    };
    const written = (try applyAll(arena.allocator(), .toml, "", &changes)).?;
    try testing.expectEqualStrings(
        \\roots = "/src"
        \\depth = 2
        \\
        \\[fetch]
        \\concurrency = 8
        \\
    , written);
    const bad = [_]Edit{ changes[0], .{ .unset = "missing" } };
    try testing.expectEqual(null, try applyAll(arena.allocator(), .toml, "", &bad));
}

test "TOML: removing a key, a table, and an array of tables" {
    try expectEdit(.toml, toml_source, .{ .unset = "server.port" },
        \\# Service configuration.
        \\name = "demo" # shown in logs
        \\
        \\[server]
        \\# Where to listen.
        \\host = 'localhost'
        \\
        \\# Upstreams, in order.
        \\[[upstream]]
        \\url = "http://a"
        \\
        \\[[upstream]]
        \\url = "http://b"
        \\
    );
    try expectEdit(.toml, toml_source, .{ .unset = "upstream" },
        \\# Service configuration.
        \\name = "demo" # shown in logs
        \\
        \\[server]
        \\# Where to listen.
        \\host = 'localhost'
        \\port = 8080 # default
        \\
    );
    try expectEdit(.toml, "a.b = 1\na.c = 2\nd = 3\n", .{ .unset = "a" }, "d = 3\n");
    // A first key and the blank line after it go together, so set then unset is a round trip.
    try expectEdit(.toml, "x = 1\n\n[t]\ny = 2\n", .{ .unset = "x" }, "[t]\ny = 2\n");
}

test "removing takes the comment directly above, and a blank line left over" {
    // The comment block right above a key or a table goes with it; one set apart by a
    // blank line stays.
    try expectEdit(.toml, "a = 1\n\n# About b.\n# More.\nb = 2\nc = 3\n", .{ .unset = "b" },
        \\a = 1
        \\
        \\c = 3
        \\
    );
    try expectEdit(.toml, "a = 1\n\n# Not about b.\n\nb = 2\n", .{ .unset = "b" },
        \\a = 1
        \\
        \\# Not about b.
        \\
    );
    try expectEdit(.toml, "a = 1\n\n# T.\n[t]\nx = 1\n\n[u]\ny = 2\n", .{ .unset = "t" },
        \\a = 1
        \\
        \\[u]
        \\y = 2
        \\
    );
    // A trailing comment is part of its line, not of the next key.
    try expectEdit(.toml, "a = 1 # one\nb = 2\n", .{ .unset = "b" }, "a = 1 # one\n");
    try expectEdit(.toml, "a = 1\r\n\r\n# B.\r\nb = 2\r\n", .{ .unset = "b" }, "a = 1\r\n");
    // The other formats do the same.
    try expectEdit(.yaml, "a: 1\n\n# About b.\nb:\n  c: 2\n\nd: 3\n", .{ .unset = "b" },
        \\a: 1
        \\
        \\d: 3
        \\
    );
    // In YAML, a `#` line indented under a block scalar is its text, not a comment.
    try expectEdit(.yaml, "t: |\n  # text\nb: 1\n", .{ .unset = "b" }, "t: |\n  # text\n");
    try expectEdit(.ini, "; About a.\na = 1\nb = 2\n", .{ .unset = "a" }, "b = 2\n");
    try expectEdit(.zon, ".{\n    // About a.\n    .a = 1,\n    .b = 2,\n}\n", .{ .unset = "a" },
        \\.{
        \\    .b = 2,
        \\}
        \\
    );
    try expectEdit(.jsonc, "{\n  // About a.\n  \"a\": 1,\n  \"b\": 2\n}\n", .{ .unset = "a" },
        \\{
        \\  "b": 2
        \\}
        \\
    );
}

test "TOML: edge cases" {
    // Line breaks stay CRLF, in place and in a line added.
    try expectEdit(.toml, "a = 1\r\nb = 2\r\n", setTo("a", .{ .int = 3 }), "a = 3\r\nb = 2\r\n");
    try expectEdit(.toml, "a = 1\r\n", setTo("b", .{ .int = 2 }), "a = 1\r\nb = 2\r\n");
    try expectEdit(
        .toml,
        "a = 1\r\n\r\n[t]\r\nx = 1\r\n",
        setTo("t.y", .{ .int = 2 }),
        "a = 1\r\n\r\n[t]\r\nx = 1\r\ny = 2\r\n",
    );
    // A literal string stays one when the new text can be.
    try expectEdit(.toml, "host = 'a'\n", setTo("host", .{ .string = "b\\c" }), "host = 'b\\c'\n");
    try expectEdit(
        .toml,
        "host = 'a'\n",
        setTo("host", .{ .string = "it's" }),
        "host = \"it's\"\n",
    );
    try expectEdit(.toml, "host = 'a'\n", setTo("host", .{ .int = 1 }), "host = 1\n");
    // Only the nested key changes, not the root one of the same name.
    try expectEdit(
        .toml,
        "port = 1\n\n[server]\nport = 2\n",
        setTo("server.port", .{ .int = 3 }),
        "port = 1\n\n[server]\nport = 3\n",
    );
    try expectEdit(
        .toml,
        "url = \"a#b\" # c\n",
        setTo("url", .{ .string = "x#y" }),
        "url = \"x#y\" # c\n",
    );
    // A commented-out key is not the key.
    try expectEdit(.toml, "# port = 1\n", setTo("port", .{ .int = 2 }), "# port = 1\nport = 2\n");
    // A root key added before a table does not double the blank line.
    try expectEdit(
        .toml,
        "a = 1\n\n[t]\nx = 1\n",
        setTo("b", .{ .int = 2 }),
        "a = 1\nb = 2\n\n[t]\nx = 1\n",
    );
    try expectEdit(
        .toml,
        "# Top.\n\n[t]\nx = 1\n",
        setTo("b", .{ .int = 2 }),
        "# Top.\n\nb = 2\n\n[t]\nx = 1\n",
    );
    // A comment right above the first table stays with it.
    try expectEdit(
        .toml,
        "# T.\n[t]\nx = 1\n",
        setTo("b", .{ .int = 2 }),
        "b = 2\n\n# T.\n[t]\nx = 1\n",
    );
}

test "YAML: single quotes stay, CRLF stays" {
    try expectEdit(.yaml, "a: 'x'\n", setTo("a", .{ .string = "y z" }), "a: 'y z'\n");
    try expectEdit(.yaml, "a: 1\r\n", setTo("b", .{ .int = 2 }), "a: 1\r\nb: 2\r\n");
}

test "TOML: what cannot be done in place returns null" {
    // A key inside an inline table or array.
    try expectEdit(.toml, "p = { x = 1 }\n", setTo("p.x", .{ .int = 2 }), null);
    try expectEdit(.toml, "t = [1, 2]\n", setTo("t.0", .{ .int = 5 }), null);
    // TOML has no null.
    try expectEdit(.toml, "a = 1\n", setTo("a", .null), null);
    // Not there to remove; not valid TOML to begin with.
    try expectEdit(.toml, "a = 1\n", .{ .unset = "b" }, null);
    try expectEdit(.toml, "a = \n", setTo("a", .{ .int = 1 }), null);
}

test "dotenv: set and unset in place" {
    const source =
        \\# Database.
        \\export DB__HOST=localhost # local only
        \\DB__PORT="5432"
        \\
        \\DEBUG=true
        \\
    ;
    try expectEdit(.dotenv, source, setTo("db.port", .{ .int = 6543 }),
        \\# Database.
        \\export DB__HOST=localhost # local only
        \\DB__PORT=6543
        \\
        \\DEBUG=true
        \\
    );
    try expectEdit(.dotenv, source, setTo("db.user", .{ .string = "ann lee" }),
        \\# Database.
        \\export DB__HOST=localhost # local only
        \\DB__PORT="5432"
        \\
        \\DEBUG=true
        \\DB__USER="ann lee"
        \\
    );
    // The comment above goes with them, and the blank line after, at the start.
    try expectEdit(.dotenv, source, .{ .unset = "db" }, "DEBUG=true\n");
    try expectEdit(.dotenv, "A=1\nA=2\n", setTo("a", .{ .int = 3 }), "A=1\nA=3\n");
    try expectEdit(.dotenv, "A=1", setTo("b", .{ .int = 2 }), "A=1\nB=2\n");
    // A variable by its own name.
    try expectEdit(.dotenv, "A=1\n", setTo("A", .{ .int = 2 }), "A=2\n");
    try expectEdit(.dotenv, "A=1\nB=2\n", .{ .unset = "A" }, "B=2\n");
    try expectEdit(.dotenv, "A__B=1\n", setTo("A__B", .{ .int = 2 }), "A__B=2\n");
}

test "dotenv: what cannot be done in place returns null" {
    // A later value expands the one being changed.
    // A name no shell takes stays as it is; a new one is written as a shell takes it.
    try expectEdit(.dotenv, "X-Y=1\n", setTo("a-b", .{ .int = 2 }), "X-Y=1\nA_B=2\n");
    try expectEdit(.dotenv, "X-Y=1\nX_Y=2\n", setTo("x-y", .{ .int = 3 }), "X-Y=3\nX_Y=2\n");
    try expectEdit(.dotenv, "A=1\nB=${A}\n", setTo("a", .{ .int = 2 }), null);
    try expectEdit(.dotenv, "A=1\n", setTo("x.\"y.z\"", .{ .int = 2 }), null);
}

test "ZON: change, add, and remove, keeping comments and style" {
    const source =
        \\// Service.
        \\.{
        \\    .name = "demo", // shown in logs
        \\    .server = .{
        \\        .host = "localhost",
        \\        .port = 8080,
        \\    },
        \\    .tags = .{ "a", "b" },
        \\}
        \\
    ;
    try expectEdit(.zon, source, setTo("server.port", .{ .int = 9090 }),
        \\// Service.
        \\.{
        \\    .name = "demo", // shown in logs
        \\    .server = .{
        \\        .host = "localhost",
        \\        .port = 9090,
        \\    },
        \\    .tags = .{ "a", "b" },
        \\}
        \\
    );
    try expectEdit(.zon, source, setTo("server.tls.cert", .{ .string = "c.pem" }),
        \\// Service.
        \\.{
        \\    .name = "demo", // shown in logs
        \\    .server = .{
        \\        .host = "localhost",
        \\        .port = 8080,
        \\        .tls = .{ .cert = "c.pem" },
        \\    },
        \\    .tags = .{ "a", "b" },
        \\}
        \\
    );
    try expectEdit(.zon, source, .{ .unset = "server.host" },
        \\// Service.
        \\.{
        \\    .name = "demo", // shown in logs
        \\    .server = .{
        \\        .port = 8080,
        \\    },
        \\    .tags = .{ "a", "b" },
        \\}
        \\
    );
    const added = ".{ .a = 1, .b = true }\n";
    try expectEdit(.zon, ".{ .a = 1 }\n", setTo("b", .{ .bool = true }), added);
    try expectEdit(.zon, ".{ .a = 1, .b = 2 }\n", .{ .unset = "a" }, ".{ .b = 2 }\n");
    try expectEdit(.zon, ".{}\n", setTo("a", .{ .int = 1 }), ".{ .a = 1 }\n");
    try expectEdit(.zon, ".{ .@\"a b\" = 1 }", setTo("a b", .{ .int = 2 }), ".{ .@\"a b\" = 2 }");
}

test "JSON: change, add, and remove, keeping layout" {
    const source =
        \\{
        \\  "name": "demo",
        \\  "server": {"host": "a", "port": 1},
        \\  "tags": [{"x": 1}]
        \\}
        \\
    ;
    try expectEdit(.json, source, setTo("server.port", .{ .int = 2 }),
        \\{
        \\  "name": "demo",
        \\  "server": {"host": "a", "port": 2},
        \\  "tags": [{"x": 1}]
        \\}
        \\
    );
    try expectEdit(.json, source, setTo("debug", .{ .bool = true }),
        \\{
        \\  "name": "demo",
        \\  "server": {"host": "a", "port": 1},
        \\  "tags": [{"x": 1}],
        \\  "debug": true
        \\}
        \\
    );
    try expectEdit(.json, source, setTo("server.tls.on", .{ .bool = true }),
        \\{
        \\  "name": "demo",
        \\  "server": {"host": "a", "port": 1, "tls": {"on": true}},
        \\  "tags": [{"x": 1}]
        \\}
        \\
    );
    try expectEdit(.json, source, .{ .unset = "tags" },
        \\{
        \\  "name": "demo",
        \\  "server": {"host": "a", "port": 1}
        \\}
        \\
    );
    try expectEdit(.json, source, .{ .unset = "server.port" },
        \\{
        \\  "name": "demo",
        \\  "server": {"host": "a"},
        \\  "tags": [{"x": 1}]
        \\}
        \\
    );
    try expectEdit(.json, source, .{ .unset = "name" },
        \\{
        \\  "server": {"host": "a", "port": 1},
        \\  "tags": [{"x": 1}]
        \\}
        \\
    );
    try expectEdit(.json, "{}", setTo("a", .{ .int = 1 }), "{\"a\": 1}");
    try expectEdit(.json, "{\"a\": 1}", .{ .unset = "a" }, "{}");
    try expectEdit(
        .json,
        "{\"a\": 1, \"a\": 2}",
        setTo("a", .{ .int = 3 }),
        "{\"a\": 1, \"a\": 3}",
    );
    // Inside an array, or below a scalar, is not done in place.
    try expectEdit(.json, source, setTo("tags.0.x", .{ .int = 2 }), null);
    try expectEdit(.json, "[1]", setTo("a", .{ .int = 1 }), null);
}

test "JSON with comments: comments and trailing commas stay" {
    const source =
        \\// Settings.
        \\{
        \\  "a": 1, // one
        \\  /* two */ "b": 2,
        \\}
        \\
    ;
    try expectEdit(.jsonc, source, setTo("b", .{ .int = 3 }),
        \\// Settings.
        \\{
        \\  "a": 1, // one
        \\  /* two */ "b": 3,
        \\}
        \\
    );
    try expectEdit(.jsonc, source, setTo("c", .{ .string = "x" }),
        \\// Settings.
        \\{
        \\  "a": 1, // one
        \\  /* two */ "b": 2,
        \\  "c": "x",
        \\}
        \\
    );
    try expectEdit(.jsonc, source, .{ .unset = "a" },
        \\// Settings.
        \\{
        \\  /* two */ "b": 2,
        \\}
        \\
    );
    const no_trailing =
        \\{
        \\  "a": 1 // one
        \\}
        \\
    ;
    try expectEdit(.jsonc, "{\n  \"a\": 1,\n  \"b\": 2 // two\n}\n", .{ .unset = "b" },
        \\{
        \\  "a": 1
        \\}
        \\
    );
    try expectEdit(.jsonc, no_trailing, setTo("b", .{ .int = 2 }),
        \\{
        \\  "a": 1, // one
        \\  "b": 2
        \\}
        \\
    );
}

test "INI: change, add, and remove, keeping comments" {
    const source =
        \\; Service.
        \\name = demo
        \\
        \\[server]
        \\host = a   ; the host
        \\port: 1
        \\
        \\[server.tls]
        \\cert = c.pem
        \\
    ;
    try expectEdit(.ini, source, setTo("server.host", .{ .string = "b;c" }),
        \\; Service.
        \\name = demo
        \\
        \\[server]
        \\host = "b;c"   ; the host
        \\port: 1
        \\
        \\[server.tls]
        \\cert = c.pem
        \\
    );
    try expectEdit(.ini, source, setTo("server.workers", .{ .int = 4 }),
        \\; Service.
        \\name = demo
        \\
        \\[server]
        \\host = a   ; the host
        \\port: 1
        \\workers = 4
        \\
        \\[server.tls]
        \\cert = c.pem
        \\
    );
    try expectEdit(.ini, source, setTo("debug", .{ .bool = true }),
        \\; Service.
        \\name = demo
        \\debug = true
        \\
        \\[server]
        \\host = a   ; the host
        \\port: 1
        \\
        \\[server.tls]
        \\cert = c.pem
        \\
    );
    try expectEdit(.ini, source, setTo("log.level", .{ .string = "info" }), source ++
        \\
        \\[log]
        \\level = info
        \\
    );
    try expectEdit(.ini, source, .{ .unset = "server.tls" },
        \\; Service.
        \\name = demo
        \\
        \\[server]
        \\host = a   ; the host
        \\port: 1
        \\
    );
    try expectEdit(.ini, source, .{ .unset = "server.port" },
        \\; Service.
        \\name = demo
        \\
        \\[server]
        \\host = a   ; the host
        \\
        \\[server.tls]
        \\cert = c.pem
        \\
    );
    try expectEdit(.ini, "[a]\n", setTo("b", .{ .int = 1 }), "b = 1\n\n[a]\n");
    try expectEdit(.ini, "a = 1\n", setTo("b", .empty_table), null);
}

const yaml_source =
    \\# Service.
    \\name: demo # shown in logs
    \\
    \\server:
    \\  # Where to listen.
    \\  host: localhost
    \\  port: 8080
    \\
    \\# Upstreams.
    \\upstreams:
    \\  - url: http://a
    \\    weight: 1
    \\  - url: http://b
    \\
;

test "YAML: change, add, and remove, keeping comments" {
    try expectEdit(.yaml, yaml_source, setTo("server.port", .{ .int = 9090 }),
        \\# Service.
        \\name: demo # shown in logs
        \\
        \\server:
        \\  # Where to listen.
        \\  host: localhost
        \\  port: 9090
        \\
        \\# Upstreams.
        \\upstreams:
        \\  - url: http://a
        \\    weight: 1
        \\  - url: http://b
        \\
    );
    try expectEdit(.yaml, yaml_source, setTo("server.tls.cert", .{ .string = "c.pem" }),
        \\# Service.
        \\name: demo # shown in logs
        \\
        \\server:
        \\  # Where to listen.
        \\  host: localhost
        \\  port: 8080
        \\  tls:
        \\    cert: c.pem
        \\
        \\# Upstreams.
        \\upstreams:
        \\  - url: http://a
        \\    weight: 1
        \\  - url: http://b
        \\
    );
    try expectEdit(.yaml, yaml_source, setTo("upstreams.1.weight", .{ .int = 2 }),
        \\# Service.
        \\name: demo # shown in logs
        \\
        \\server:
        \\  # Where to listen.
        \\  host: localhost
        \\  port: 8080
        \\
        \\# Upstreams.
        \\upstreams:
        \\  - url: http://a
        \\    weight: 1
        \\  - url: http://b
        \\    weight: 2
        \\
    );
    try expectEdit(.yaml, yaml_source, .{ .unset = "server" },
        \\# Service.
        \\name: demo # shown in logs
        \\
        \\# Upstreams.
        \\upstreams:
        \\  - url: http://a
        \\    weight: 1
        \\  - url: http://b
        \\
    );
    try expectEdit(.yaml, "a: 1", setTo("b", .{ .string = "two words" }), "a: 1\nb: two words\n");
    try expectEdit(.yaml, "", setTo("a.b", .{ .bool = true }), "a:\n  b: true\n");
    // A block value cannot be replaced in place: the caller rewrites the file.
    try expectEdit(.yaml, "a:\n  b: 1\n", setTo("a", .{ .int = 2 }), null);
    try expectEdit(.yaml, "t: |\n  text\n", setTo("t", .{ .int = 2 }), null);
}

fn expectReformat(format: Format, source: []const u8, expected: ?[]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const formatted = try reformat(arena.allocator(), format, source);
    if (expected) |text| {
        try testing.expectEqualStrings(text, formatted orelse return error.TestExpectedFormat);
    } else {
        try testing.expectEqual(null, formatted);
    }
}

test "TOML date-like strings stay strings, and date-times stay bare" {
    try expectReformat(
        .toml,
        "s   =   \"2024-01-01\"\nd = 2024-01-01\nl = [ '07:32:00', 1979-05-27 ]\nn   =   1\n",
        "s = \"2024-01-01\"\nd = 2024-01-01\nl = [\"07:32:00\", 1979-05-27]\nn = 1\n",
    );
    try expectEdit(.toml, "s = \"2024-01-01\"\n", setTo("s", .{ .string = "2025-02-02" }), "s = \"2025-02-02\"\n");
    try expectEdit(.toml, "d = 2024-01-01\n", setTo("d", .{ .datetime = "2025-02-02" }), "d = 2025-02-02\n");
    // The value's kind decides, not the text it replaces: a string is quoted.
    try expectEdit(.toml, "d = 2024-01-01\n", setTo("d", .{ .string = "2025-02-02" }), "d = \"2025-02-02\"\n");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sorted = (try sort(arena.allocator(), .toml, "s = \"2024-01-01\"\na = 1\n")).?;
    try testing.expectEqualStrings("a = 1\ns = \"2024-01-01\"\n", sorted);
}

test "a date-time is set in every format" {
    const day: Value = .{ .datetime = "2024-01-01" };
    try expectEdit(.toml, "a = 1\n", setTo("d", day), "a = 1\nd = 2024-01-01\n");
    try expectEdit(.json, "{\"a\": 1}\n", setTo("d", day), "{\"a\": 1, \"d\": \"2024-01-01\"}\n");
    try expectEdit(.yaml, "a: 1\n", setTo("d", day), "a: 1\nd: 2024-01-01\n");
    try expectEdit(.zon, ".{ .a = 1 }\n", setTo("d", day), ".{ .a = 1, .d = \"2024-01-01\" }\n");
    try expectEdit(.dotenv, "A=1\n", setTo("d", day), "A=1\nD=2024-01-01\n");
    try expectEdit(.ini, "a = 1\n", setTo("d", day), "a = 1\nd = 2024-01-01\n");
}

test "reformat TOML keeps comments" {
    try expectReformat(.toml,
        \\
        \\
        \\# Service.
        \\name='demo'   # shown in logs
        \\   port=0x1F
        \\
        \\
        \\
        \\[ server ]
        \\  # Where.
        \\  host   =   "h"
        \\tls . cert = "c"
        \\[[ upstream ]]
        \\url="a"
        \\[[upstream]]
        \\url="b"
        \\
    ,
        \\# Service.
        \\name = "demo" # shown in logs
        \\port = 31
        \\
        \\[server]
        \\# Where.
        \\host = "h"
        \\tls.cert = "c"
        \\
        \\[[upstream]]
        \\url = "a"
        \\
        \\[[upstream]]
        \\url = "b"
        \\
    );
    // A comment inside a multi-line array has nowhere to go.
    try expectReformat(.toml, "a = [\n  1, # one\n  2,\n]\n", null);
}

test "reformat TOML keeps a comment directly above a table there" {
    try expectReformat(.toml, "a = 1\n# The table.\n[t]\nx = 1\n# Apart.\n\n[u]\n",
        \\a = 1
        \\
        \\# The table.
        \\[t]
        \\x = 1
        \\# Apart.
        \\
        \\[u]
        \\
    );
}

fn expectSort(source: []const u8, expected: ?[]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sorted = try sort(arena.allocator(), .toml, source);
    if (expected) |text| {
        try testing.expectEqualStrings(text, sorted orelse return error.TestExpectedSort);
    } else {
        try testing.expectEqual(null, sorted);
    }
}

test "sort TOML keeps comments with their keys and tables" {
    try expectSort(
        \\# The file.
        \\
        \\zeta = 1 # last
        \\# About alpha.
        \\alpha = { y = 1, x = 2 }
        \\
        \\# A group of its own.
        \\b = 2
        \\a = 1
        \\
        \\# Upstreams.
        \\[[upstream]]
        \\url = "b"
        \\
        \\[[upstream]]
        \\url = "a"
        \\
        \\[server]
        \\port = 1
        \\# The host.
        \\host = "h"
        \\
    ,
        \\# The file.
        \\
        \\# About alpha.
        \\alpha = { x = 2, y = 1 }
        \\zeta = 1 # last
        \\
        \\# A group of its own.
        \\a = 1
        \\b = 2
        \\
        \\[server]
        \\# The host.
        \\host = "h"
        \\port = 1
        \\
        \\# Upstreams.
        \\[[upstream]]
        \\url = "b"
        \\
        \\[[upstream]]
        \\url = "a"
        \\
    );
    // Arrays of tables keep their order, ten after two.
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    for (0..11) |i| try source.print(testing.allocator, "[[a]]\nn = {d}\n\n", .{i});
    source.items.len -= 1;
    try expectSort(source.items, source.items);
    try expectSort("b = 1\na = [\n  1, # one\n]\n", null);
}

test "reformat ZON is zig fmt" {
    try expectReformat(.zon, ".{ // note\n.a=1,\n    .b = .{1,2},}\n",
        \\.{ // note
        \\    .a = 1,
        \\    .b = .{ 1, 2 },
        \\}
        \\
    );
}

test "reformat YAML keeps comments beside their entries" {
    try expectReformat(.yaml,
        \\---
        \\# The service.
        \\name:   demo   # its name
        \\
        \\
        \\server:     # where it listens
        \\    # The host.
        \\    host: 'a'
        \\    port: 1
        \\tags:
        \\    - x
        \\    - "y"
        \\servers:
        \\  - name: one  # first
        \\    # Its port.
        \\    port: 2
        \\# The end.
        \\
    ,
        \\---
        \\# The service.
        \\name: demo # its name
        \\
        \\server: # where it listens
        \\  # The host.
        \\  host: a
        \\  port: 1
        \\tags:
        \\  - x
        \\  - y
        \\servers:
        \\  - name: one # first
        \\    # Its port.
        \\    port: 2
        \\# The end.
        \\
    );
    // A block scalar's lines are its value, even one that starts with `#`.
    try expectReformat(
        .yaml,
        "text: |  # kept\n  # not a comment\n  line\nnext: 1\n",
        "text: \"# not a comment\\nline\\n\" # kept\nnext: 1\n",
    );
    // Sequence items keep the comments before and after them.
    try expectReformat(
        .yaml,
        "list:\n  # first\n  - a   # one\n  - 'b c' # two\n  - - -4\n",
        "list:\n  # first\n  - a # one\n  - b c # two\n  - - -4\n",
    );
    // What cannot keep its comments in place is declined.
    try expectReformat(.yaml, "list: [a, b] # flow\nmore:\n  - x # item\n", null);
    try expectReformat(.yaml, "list:\n  - |\n    text\n", null);
    try expectReformat(.yaml, "flow: [a,\n  b]\n", null);
    try expectReformat(.yaml, "# only a comment\n", null);
    // Found by the fuzzer: a negative number in a sequence is a scalar, not an indicator.
    try expectReformat(.yaml, "counts: [3, -4]\n", "counts:\n  - 3\n  - -4\n");
    try expectReformat(.yaml, "\"a\\\"b\": # c\n  - 1\n", "a\"b: # c\n  - 1\n");
    // And a `#` inside a key starts no comment, so what this writes reformats again.
    try expectReformat(.yaml, "c#ounts:\n  - 3 # c\n", "c#ounts:\n  - 3 # c\n");
}

test "reformat dotenv keeps comments and values" {
    try expectReformat(.dotenv, "\n# db\n  DB__HOST = h # local\n\n\n\nexport  A=${DB__HOST}\n",
        \\# db
        \\DB__HOST=h # local
        \\
        \\export A=${DB__HOST}
        \\
    );
}

fn expectRename(
    format: Format,
    source: []const u8,
    from: []const u8,
    to: []const u8,
    expected: ?[]const u8,
) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const actual = try rename(arena.allocator(), format, source, from, to);
    if (expected) |text| {
        try testing.expectEqualStrings(text, actual orelse return error.Declined);
    } else if (actual) |text| {
        std.debug.print("expected a refusal, found:\n{s}\n", .{text});
        return error.TestExpectedEqual;
    }
}

test "rename rewrites the key where it is" {
    try expectRename(
        .toml,
        "# top\nport  =  80 # why\n[a]\nb.c = 1\n[a.b.d]\nx = 1\n[[a.b.e]]\ny = 1\n",
        "a.b",
        "a.\"n w\"",
        "# top\nport  =  80 # why\n[a]\n\"n w\".c = 1\n[a.\"n w\".d]\nx = 1\n" ++
            "[[a.\"n w\".e]]\ny = 1\n",
    );
    try expectRename(
        .toml,
        "# all\n[ log ] # l\nlevel = 1\n",
        "log",
        "sys.log",
        "# all\n[ sys.log ] # l\nlevel = 1\n",
    );
    // Before any header, a dotted key does.
    try expectRename(.toml, "port = 80 # c\n", "port", "server.port", "server.port = 80 # c\n");
    try expectRename(.yaml, "# n\nport:   80  # w\nz: 1\n", "port", "p", "# n\np:   80  # w\nz: 1\n");
    try expectRename(.yaml, "a:\n  # n\n  'b': [1]\n", "a.b", "a.c", "a:\n  # n\n  c: [1]\n");
    try expectRename(.json, "{ \"a\": {\"b\" : 1} }", "a.b", "a.c", "{ \"a\": {\"c\" : 1} }");
    try expectRename(
        .jsonc,
        "{\n  // n\n  \"a\": 1, // w\n}\n",
        "a",
        "b",
        "{\n  // n\n  \"b\": 1, // w\n}\n",
    );
    try expectRename(
        .zon,
        ".{\n    // n\n    .a = 1, // w\n}\n",
        "a",
        "b c",
        ".{\n    // n\n    .@\"b c\" = 1, // w\n}\n",
    );
    try expectRename(.ini, "; n\n[a]\nb = 1\n", "a.b", "a.c", "; n\n[a]\nc = 1\n");
    try expectRename(.ini, "; n\n[a]\nb = 1\n", "a", "x", "; n\n[x]\nb = 1\n");
    try expectRename(
        .dotenv,
        "# n\nexport PORT=80 # w\n",
        "port",
        "server.port",
        "# n\nexport SERVER__PORT=80 # w\n",
    );
    try expectRename(.kdl, "// n\nport 80 // w\n", "port", "p", "// n\np 80 // w\n");
    try expectRename(.hcl, "# n\nport = 80 # w\n", "port", "p", "# n\np = 80 # w\n");
    // Windows' line endings and a byte order mark stay.
    const bom = "\xef\xbb\xbf";
    try expectRename(.yaml, bom ++ "a: 1\r\nb: 2\r\n", "a", "c", bom ++ "c: 1\r\nb: 2\r\n");
}

test "rename to another table takes the comments along" {
    try expectRename(
        .toml,
        "# p\n# q\nport = 80 # c\n\n[server]\nhost = 'h'\n",
        "port",
        "server.port",
        "[server]\nhost = 'h'\n# p\n# q\nport = 80 # c\n",
    );
    try expectRename(
        .yaml,
        "# p\nport: 80 # c\nserver:\n  host: h\n",
        "port",
        "server.port",
        "server:\n  host: h\n  # p\n  port: 80 # c\n",
    );
    try expectRename(
        .jsonc,
        "{\n  // p\n  \"port\": 80, // c\n  \"server\": {\n    \"host\": \"h\"\n  }\n}\n",
        "port",
        "server.port",
        "{\n  \"server\": {\n    \"host\": \"h\",\n    // p\n    \"port\": 80 // c\n  }\n}\n",
    );
}

test "rename refuses a key that is not there, and one that is" {
    try expectRename(.toml, "a = 1\n", "b", "c", null);
    try expectRename(.toml, "a = 1\nb = 2\n", "a", "b", null);
    try expectRename(.toml, "a = 1\nb = 2\n", "a", "b.c", null);
    try expectRename(.toml, "a = ", "a", "b", null);
    try expectRename(.csv, "a,b\n1,2\n", "0.a", "0.c", null);
}
