//! A software bill of materials for a Zig project's release: what it is, the packages it is
//! built from, and the files published, as a CycloneDX 1.6 JSON document
//! (https://cyclonedx.org/docs/1.6/json/), which `grype`, `trivy`, and Dependency-Track read.
//!
//! CycloneDX rather than SPDX: an SPDX 2.3 document must carry a creation time and a URI of
//! its own, so the same release would not give the same bytes, and has no field for a hash
//! like Zig's, which is neither hex nor of one file. Here it is the property
//! `zig:package-hash`. 1.6 rather than 1.7, which says nothing more here and fewer tools read.
//!
//! Only what `build.zig.zon` says is known: the packages it names, not theirs. The document
//! says so (`compositions`): the project's own list is complete, a dependency's unknown.

const std = @import("std");
const Writer = std.Io.Writer;

/// What the document describes.
pub const Bom = struct {
    name: []const u8,
    version: []const u8,
    /// An SPDX license expression: `Apache-2.0`. Left out when empty.
    license: []const u8 = "",
    /// Left out when empty.
    homepage: []const u8 = "",
    dependencies: []const Dependency = &.{},
    files: []const File = &.{},
};

/// One entry of `build.zig.zon`'s `.dependencies`.
pub const Dependency = struct {
    name: []const u8,
    /// `.url`; empty for a package of the same repository.
    url: []const u8 = "",
    /// `.hash`: the version is read from it when it holds one.
    hash: []const u8 = "",
    /// `.path`, relative to the project.
    path: []const u8 = "",
};

/// One published file.
pub const File = struct {
    name: []const u8,
    /// Hex.
    sha256: []const u8,
};

/// Why no document can be written.
pub const Error = Writer.Error || error{
    /// The name or version is empty.
    MissingName,
    /// A file's `sha256` is not 64 hex digits.
    InvalidChecksum,
    /// A name, URL, hash, or path is not UTF-8, which JSON cannot hold.
    InvalidText,
};

/// Writes the document. The same `bom` gives the same bytes: it has no time and no serial
/// number, which the format leaves optional.
pub fn write(writer: *Writer, bom: Bom) Error!void {
    if (bom.name.len == 0 or bom.version.len == 0) return error.MissingName;
    for (bom.files) |file| {
        if (file.sha256.len != 64) return error.InvalidChecksum;
        for (file.sha256) |byte| if (!std.ascii.isHex(byte)) return error.InvalidChecksum;
    }
    for ([_][]const u8{ bom.name, bom.version, bom.license, bom.homepage }) |text| {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidText;
    }
    for (bom.dependencies) |dependency| {
        inline for (.{ "name", "url", "hash", "path" }) |name| {
            const text = @field(dependency, name);
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidText;
        }
    }
    for (bom.files) |file| {
        if (!std.unicode.utf8ValidateSlice(file.name)) return error.InvalidText;
    }
    var json: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try field(&json, "$schema", "http://cyclonedx.org/schema/bom-1.6.schema.json");
    try field(&json, "bomFormat", "CycloneDX");
    try field(&json, "specVersion", "1.6");
    try json.objectField("version");
    try json.write(1);

    try json.objectField("metadata");
    try json.beginObject();
    try json.objectField("component");
    try json.beginObject();
    try field(&json, "type", "application");
    try field(&json, "bom-ref", root_ref);
    try field(&json, "name", bom.name);
    try field(&json, "version", bom.version);
    if (bom.license.len > 0) {
        try json.objectField("licenses");
        try json.write(.{.{ .expression = bom.license }});
    }
    if (bom.homepage.len > 0) try reference(&json, "website", bom.homepage);
    if (bom.files.len > 0) {
        try json.objectField("components");
        try json.beginArray();
        for (bom.files) |file| {
            try json.beginObject();
            try field(&json, "type", "file");
            try field(&json, "name", file.name);
            try json.objectField("hashes");
            try json.write(.{.{ .alg = "SHA-256", .content = file.sha256 }});
            try json.endObject();
        }
        try json.endArray();
    }
    try json.endObject();
    try json.endObject();

    try json.objectField("components");
    try json.beginArray();
    for (bom.dependencies) |dependency| try component(&json, dependency);
    try json.endArray();

    try json.objectField("dependencies");
    try json.beginArray();
    try json.beginObject();
    try field(&json, "ref", root_ref);
    try dependencyRefs(&json, "dependsOn", bom.dependencies);
    try json.endObject();
    try json.endArray();

    try json.objectField("compositions");
    try json.beginArray();
    try json.beginObject();
    try field(&json, "aggregate", "complete");
    try json.objectField("dependencies");
    try json.write(.{root_ref});
    try json.endObject();
    if (bom.dependencies.len > 0) {
        try json.beginObject();
        try field(&json, "aggregate", "unknown");
        try dependencyRefs(&json, "dependencies", bom.dependencies);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try writer.writeByte('\n');
}

const root_ref = "project";
/// Before a dependency's name, so that none is taken for the project.
const dependency_ref = "dependency:";

fn component(json: *std.json.Stringify, dependency: Dependency) Writer.Error!void {
    try json.beginObject();
    try field(json, "type", "library");
    try json.objectField("bom-ref");
    try json.print("\"{s}{f}\"", .{ dependency_ref, inString(dependency.name) });
    try field(json, "name", dependency.name);
    if (versionOf(dependency.hash)) |version| try field(json, "version", version);
    if (dependency.url.len > 0) try reference(json, "distribution", dependency.url);
    const property: ?[2][]const u8 = if (dependency.hash.len > 0)
        .{ "zig:package-hash", dependency.hash }
    else if (dependency.path.len > 0)
        .{ "zig:path", dependency.path }
    else
        null;
    if (property) |p| {
        try json.objectField("properties");
        try json.write(.{.{ .name = p[0], .value = p[1] }});
    }
    try json.endObject();
}

fn dependencyRefs(
    json: *std.json.Stringify,
    name: []const u8,
    dependencies: []const Dependency,
) Writer.Error!void {
    try json.objectField(name);
    try json.beginArray();
    for (dependencies) |dependency| {
        try json.print("\"{s}{f}\"", .{ dependency_ref, inString(dependency.name) });
    }
    try json.endArray();
}

fn field(json: *std.json.Stringify, name: []const u8, value: []const u8) Writer.Error!void {
    try json.objectField(name);
    try json.write(value);
}

fn reference(json: *std.json.Stringify, kind: []const u8, url: []const u8) Writer.Error!void {
    try json.objectField("externalReferences");
    try json.write(.{.{ .type = kind, .url = url }});
}

/// `text` escaped for the inside of a JSON string.
fn inString(text: []const u8) std.fmt.Alt([]const u8, writeInString) {
    return .{ .data = text };
}

fn writeInString(text: []const u8, writer: *Writer) Writer.Error!void {
    try std.json.Stringify.encodeJsonStringChars(text, .{}, writer);
}

/// The version in a package hash, `name-version-<44 bytes of base64>`; null for the older
/// `1220...`, and for a package that gave none (`N-V-...`).
fn versionOf(hash: []const u8) ?[]const u8 {
    if (hash.len < 48 or std.mem.startsWith(u8, hash, "N-V-")) return null;
    const front = hash[0 .. hash.len - 44];
    if (front[front.len - 1] != '-') return null;
    const dash = std.mem.indexOfScalar(u8, front, '-').?;
    if (dash + 1 >= front.len) return null;
    return front[dash + 1 .. front.len - 1];
}

const testing = std.testing;

test versionOf {
    const digest = "AAAAAG_-bcdefghijklmnopqrstuvwxyz0123456789-";
    comptime std.debug.assert(digest.len == 44);
    try testing.expectEqualStrings("1.2.3", versionOf("zap-1.2.3-" ++ digest).?);
    try testing.expectEqualStrings("0.1.0-dev.2", versionOf("a-0.1.0-dev.2-" ++ digest).?);
    try testing.expectEqual(null, versionOf("N-V-" ++ digest));
    try testing.expectEqual(null, versionOf("zap-" ++ digest));
    try testing.expectEqual(null, versionOf("1220" ++ &@as([64]u8, @splat('a'))));
    try testing.expectEqual(null, versionOf(""));
}

test "a project with a dependency and a file" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(&out.writer, .{
        .name = "app",
        .version = "1.0.0",
        .license = "MIT",
        .dependencies = &.{.{
            .name = "a\"b",
            .url = "https://x.test/zap.tar.gz",
            .hash = "zap-1.2.3-AAAAAG_-bcdefghijklmnopqrstuvwxyz0123456789-",
        }},
        .files = &.{.{ .name = "app.tar.gz", .sha256 = &@as([64]u8, @splat('a')) }},
    });
    // Checked against the official schema when this was written; here, that it stays JSON
    // and keeps what a reader looks for.
    const Read = struct {
        bomFormat: []const u8,
        metadata: struct { component: struct {
            components: []const struct { hashes: []const struct { content: []const u8 } },
        } },
        components: []const struct {
            @"bom-ref": []const u8,
            version: []const u8,
            properties: []const struct { name: []const u8, value: []const u8 },
        },
        dependencies: []const struct { dependsOn: []const []const u8 },
    };
    const read = try std.json.parseFromSlice(Read, testing.allocator, out.written(), .{
        .ignore_unknown_fields = true,
    });
    defer read.deinit();
    try testing.expectEqualStrings("CycloneDX", read.value.bomFormat);
    const found = read.value.components[0];
    try testing.expectEqualStrings("dependency:a\"b", found.@"bom-ref");
    try testing.expectEqualStrings(found.@"bom-ref", read.value.dependencies[0].dependsOn[0]);
    try testing.expectEqualStrings("1.2.3", found.version);
    try testing.expectEqualStrings("zig:package-hash", found.properties[0].name);
    const digest = read.value.metadata.component.components[0].hashes[0].content;
    try testing.expectEqual(64, digest.len);
}

test "what is not a release is refused" {
    var sink: Writer.Discarding = .init(&.{});
    const unnamed: Bom = .{ .name = "a", .version = "" };
    try testing.expectError(error.MissingName, write(&sink.writer, unnamed));
    try testing.expectError(error.InvalidChecksum, write(&sink.writer, .{
        .name = "a",
        .version = "1",
        .files = &.{.{ .name = "f", .sha256 = "zz" }},
    }));
    // The fuzzer's find: written as it was, the document was no JSON.
    try testing.expectError(error.InvalidText, write(&sink.writer, .{
        .name = "a",
        .version = "1",
        .dependencies = &.{.{ .name = "\xff" }},
    }));
}
