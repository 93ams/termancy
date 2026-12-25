//! A language server for configuration files: an editor that starts it shows what is wrong
//! in a TOML, YAML, JSON, or other file as it is typed, completes its keys and values, and
//! explains them, all from a JSON Schema.
//!
//! The schema is the one the file names (`schema.reference`), or `Options.schema`. An app
//! offers all that for its own settings with a command that calls
//!
//! ```zig
//! try cfg.lsp.serve(gpa, io, in, out, .{
//!     .schema = try cfg.schema.build(Settings, arena),
//! });
//! ```
//!
//! Schemas are read from this machine's files only, beside the document or by an absolute
//! path; one named by a URL is not fetched, and `Options.schema` takes its place. Values in
//! the document are never shown, nor a secret's default: a secret is what the schema marks
//! `writeOnly`.
//!
//! Protocol: the Language Server Protocol 3.17, over a `Content-Length` framed stream.
//! Documents are sent whole; positions are UTF-16, or UTF-8 when the client offers it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Json = std.json.Value;
const Diagnostic = @import("Diagnostic.zig");
const Format = @import("format.zig").Format;
const Table = @import("value.zig").Table;
const Value = @import("value.zig").Value;
const locate = @import("locate.zig");
const outline = @import("outline.zig");
const path = @import("path.zig");
const schemas = @import("schema.zig");
const Path = outline.Path;
const Range = outline.Range;
const Rules = schemas.Rules;

/// What `serve` works with.
pub const Options = struct {
    /// The JSON Schema for documents that name none, or one that is not a local file.
    schema: ?Value = null,
    /// What the editor's log calls the server.
    name: []const u8 = "cfg",
};

pub const Error = error{
    /// The input ended, or `exit` came, before `shutdown` did. The protocol asks for exit
    /// status 1 then.
    NotShutDown,
    /// What came was not a message, so that where the next begins is not known.
    InvalidHeader,
} || Io.Reader.Error || Io.Writer.Error || Allocator.Error || Io.Cancelable;

/// The longest message read; a longer one is passed over and answered with an error.
const max_message = 32 << 20;
/// The largest schema file read.
const max_schema = 16 << 20;
/// Problems shown for a document.
const max_problems = 1000;
/// Candidates offered at once.
const max_items = 2000;

/// Serves until the client says `exit`.
pub fn serve(
    gpa: Allocator,
    io: Io,
    in: *Io.Reader,
    out: *Io.Writer,
    options: Options,
) Error!void {
    var server: Server = .{ .gpa = gpa, .io = io, .out = out, .options = options };
    defer server.deinit();
    while (true) {
        const body = readMessage(gpa, in) catch |err| switch (err) {
            error.TooLong => {
                try server.fail(.null, .invalid_request, "the message is too long");
                continue;
            },
            error.EndOfStream => return error.NotShutDown,
            else => |e| return e,
        };
        defer gpa.free(body);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        if (try server.handle(arena_state.allocator(), body)) {
            return if (server.state == .shut_down) {} else error.NotShutDown;
        }
        // While more is waiting, what would be said now may be outdated already.
        if (in.bufferedLen() == 0) try server.publish();
    }
}

/// Reads one message's content.
pub fn readMessage(gpa: Allocator, in: *Io.Reader) (error{ TooLong, InvalidHeader } ||
    Io.Reader.Error || Allocator.Error)![]u8 {
    var length: ?u64 = null;
    var line_buffer: [256]u8 = undefined;
    var line: std.ArrayList(u8) = .initBuffer(&line_buffer);
    for (0..32) |_| {
        line.clearRetainingCapacity();
        while (true) {
            const c = try in.takeByte();
            if (c == '\n') break;
            line.appendBounded(c) catch return error.InvalidHeader;
        }
        const text = std.mem.trimEnd(u8, line.items, "\r");
        if (text.len == 0) {
            const len = length orelse return error.InvalidHeader;
            if (len > max_message) {
                try in.discardAll64(len);
                return error.TooLong;
            }
            return in.readAllocAll(gpa, @intCast(len));
        }
        const colon = std.mem.findScalar(u8, text, ':') orelse return error.InvalidHeader;
        if (!std.ascii.eqlIgnoreCase(text[0..colon], "content-length")) continue;
        const digits = std.mem.trim(u8, text[colon + 1 ..], " \t");
        for (digits) |c| if (!std.ascii.isDigit(c)) return error.InvalidHeader;
        length = std.fmt.parseInt(u64, digits, 10) catch return error.InvalidHeader;
    }
    return error.InvalidHeader;
}

const Code = enum(i32) {
    parse_error = -32700,
    invalid_request = -32600,
    method_not_found = -32601,
    invalid_params = -32602,
    not_initialized = -32002,
};

const Document = struct {
    text: []const u8,
    version: ?i64,
    format: ?Format,
    /// What is wrong in it was not told yet.
    changed: bool = true,
};

/// A schema's file, as it was read.
const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    modified: Io.Timestamp,
    size: u64,
    schema: ?Value,
};

const Server = struct {
    gpa: Allocator,
    io: Io,
    out: *Io.Writer,
    options: Options,
    state: enum { new, running, shut_down } = .new,
    encoding: Encoding = .utf16,
    markdown: bool = false,
    /// By URI.
    documents: std.StringArrayHashMapUnmanaged(Document) = .empty,
    /// By path.
    files: std.StringArrayHashMapUnmanaged(Loaded) = .empty,
    /// The log says it once.
    said_not_fetched: bool = false,

    fn deinit(s: *Server) void {
        for (s.documents.keys(), s.documents.values()) |uri, document| {
            s.gpa.free(uri);
            s.gpa.free(document.text);
        }
        s.documents.deinit(s.gpa);
        for (s.files.keys(), s.files.values()) |name, *loaded| {
            s.gpa.free(name);
            loaded.arena.deinit();
        }
        s.files.deinit(s.gpa);
    }

    /// Sends a message.
    fn send(s: *Server, message: anytype) (Io.Writer.Error || Allocator.Error)!void {
        var body: Io.Writer.Allocating = .init(s.gpa);
        defer body.deinit();
        const how: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
        std.json.Stringify.value(message, how, &body.writer) catch return error.OutOfMemory;
        try s.out.print("Content-Length: {d}\r\n\r\n{s}", .{ body.written().len, body.written() });
        try s.out.flush();
    }

    fn reply(s: *Server, id: Json, result: anytype) !void {
        try s.send(.{ .jsonrpc = "2.0", .id = id, .result = result });
    }

    fn fail(s: *Server, id: Json, code: Code, message: []const u8) !void {
        try s.send(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{
            .code = @backingInt(code),
            .message = message,
        } });
    }

    /// Answers one message; whether it was `exit`.
    fn handle(s: *Server, arena: Allocator, body: []const u8) !bool {
        const message = std.json.parseFromSliceLeaky(Json, arena, body, .{}) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try s.fail(.null, .parse_error, "the message is not JSON");
            return false;
        };
        const method = textAt(message, &.{"method"}) orelse {
            // The answer to a request, of which there are none, or nothing at all.
            if (get(message, &.{"result"}) == null and get(message, &.{"error"}) == null) {
                try s.fail(.null, .invalid_request, "the message has no method");
            }
            return false;
        };
        const params = get(message, &.{"params"}) orelse .null;
        const id = get(message, &.{"id"}) orelse {
            if (std.mem.eql(u8, method, "exit")) return true;
            if (s.state == .running) try s.notified(arena, method, params);
            return false;
        };
        if (std.mem.eql(u8, method, "initialize")) {
            if (s.state != .new) {
                try s.fail(id, .invalid_request, "already initialized");
            } else try s.initialize(id, params);
        } else if (s.state == .new) {
            try s.fail(id, .not_initialized, "not initialized");
        } else if (s.state == .shut_down) {
            try s.fail(id, .invalid_request, "shut down");
        } else if (std.mem.eql(u8, method, "shutdown")) {
            // What was not told yet, as when all of the session was there at once.
            try s.publish();
            s.state = .shut_down;
            try s.reply(id, null);
        } else if (std.mem.eql(u8, method, "textDocument/completion")) {
            const place = try s.placeOf(arena, params) orelse
                return s.badPlace(id);
            try s.reply(id, try complete(arena, place, s.markdown));
        } else if (std.mem.eql(u8, method, "textDocument/hover")) {
            const place = try s.placeOf(arena, params) orelse
                return s.badPlace(id);
            if (try hover(arena, place, s.markdown)) |found| {
                try s.reply(id, found);
            } else try s.reply(id, null);
        } else {
            try s.fail(id, .method_not_found, "no such method");
        }
        return false;
    }

    fn badPlace(s: *Server, id: Json) !bool {
        try s.fail(id, .invalid_params, "no such document, or no position in it");
        return false;
    }

    fn initialize(s: *Server, id: Json, params: Json) !void {
        s.state = .running;
        if (get(params, &.{ "capabilities", "general", "positionEncodings" })) |offered| {
            if (has(offered, "utf-8")) s.encoding = .utf8;
        }
        const hover_formats = &.{ "capabilities", "textDocument", "hover", "contentFormat" };
        if (get(params, hover_formats)) |formats| s.markdown = has(formats, "markdown");
        try s.reply(id, .{
            .capabilities = .{
                .positionEncoding = s.encoding.name(),
                .textDocumentSync = .{ .openClose = true, .change = 1, .save = true },
                .completionProvider = .{
                    .triggerCharacters = [_][]const u8{ "\"", ".", ":", "=", "[", " " },
                },
                .hoverProvider = true,
            },
            .serverInfo = .{ .name = s.options.name },
        });
    }

    fn notified(s: *Server, arena: Allocator, method: []const u8, params: Json) !void {
        const uri = textAt(params, &.{ "textDocument", "uri" }) orelse return;
        if (std.mem.eql(u8, method, "textDocument/didOpen")) {
            const content = textAt(params, &.{ "textDocument", "text" }) orelse return;
            const language = textAt(params, &.{ "textDocument", "languageId" }) orelse "";
            const file = try pathOf(arena, uri) orelse uri;
            var format = Format.fromPath(file) orelse Format.fromName(language);
            // Some `.json` files have comments, and editors know which.
            if (format == .json and std.mem.eql(u8, language, "jsonc")) format = .jsonc;
            try s.store(uri, content, version(params), format);
        } else if (std.mem.eql(u8, method, "textDocument/didChange")) {
            const document = s.documents.get(uri) orelse return;
            const changes = get(params, &.{"contentChanges"}) orelse return;
            if (changes != .array or changes.array.items.len == 0) return;
            const last = changes.array.items[changes.array.items.len - 1];
            const content = textAt(last, &.{"text"}) orelse return;
            try s.store(uri, content, version(params), document.format);
        } else if (std.mem.eql(u8, method, "textDocument/didSave")) {
            // It may be a schema of the others.
            for (s.documents.values()) |*document| document.changed = true;
        } else if (std.mem.eql(u8, method, "textDocument/didClose")) {
            const gone = s.documents.fetchOrderedRemove(uri) orelse return;
            defer {
                s.gpa.free(gone.key);
                s.gpa.free(gone.value.text);
            }
            try s.tell(uri, null, &.{});
        }
    }

    fn store(
        s: *Server,
        uri: []const u8,
        content: []const u8,
        number: ?i64,
        format: ?Format,
    ) Allocator.Error!void {
        const copy = try s.gpa.dupe(u8, content);
        errdefer s.gpa.free(copy);
        const entry = try s.documents.getOrPut(s.gpa, uri);
        if (entry.found_existing) s.gpa.free(entry.value_ptr.text) else {
            errdefer _ = s.documents.pop();
            entry.key_ptr.* = try s.gpa.dupe(u8, uri);
        }
        entry.value_ptr.* = .{ .text = copy, .version = number, .format = format };
    }

    /// Tells what is wrong in the documents that changed.
    fn publish(s: *Server) !void {
        for (s.documents.keys(), s.documents.values()) |uri, *document| {
            if (!document.changed) continue;
            document.changed = false;
            const format = document.format orelse continue;
            var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const found = try s.schemaOf(arena, uri, document.text, format);
            const problems = try diagnose(arena, format, document.text, found);
            const lines: Lines = try .init(arena, document.text, s.encoding);
            const shown = try arena.alloc(Shown, problems.len);
            for (problems, shown) |p, *out| out.* = .{
                .range = lines.span(p.range),
                .severity = if (p.warning) 2 else 1,
                .source = s.options.name,
                .message = p.message,
            };
            try s.tell(uri, document.version, shown);
        }
    }

    fn tell(s: *Server, uri: []const u8, number: ?i64, problems: []const Shown) !void {
        try s.send(.{ .jsonrpc = "2.0", .method = "textDocument/publishDiagnostics", .params = .{
            .uri = uri,
            .version = number,
            .diagnostics = problems,
        } });
    }

    /// The document and offset a request is about.
    fn placeOf(s: *Server, arena: Allocator, params: Json) !?Place {
        const uri = textAt(params, &.{ "textDocument", "uri" }) orelse return null;
        const document = s.documents.get(uri) orelse return null;
        const line = get(params, &.{ "position", "line" }) orelse return null;
        const character = get(params, &.{ "position", "character" }) orelse return null;
        if (line != .integer or character != .integer) return null;
        const lines: Lines = try .init(arena, document.text, s.encoding);
        const format = document.format orelse return .{ .lines = lines };
        const found = try s.schemaOf(arena, uri, document.text, format);
        return .{
            .format = format,
            .lines = lines,
            .offset = lines.offset(line.integer, character.integer),
            .rules = if (found.schema) |schema| try .init(arena, schema) else null,
        };
    }

    /// The schema for a document: the one it names, or `Options.schema`.
    fn schemaOf(
        s: *Server,
        arena: Allocator,
        uri: []const u8,
        source: []const u8,
        format: Format,
    ) !Found {
        const default: Found = .{ .schema = s.options.schema };
        const name = try schemas.reference(arena, format, source) orelse return default;
        const own = try pathOf(arena, uri);
        const file = if (try pathOf(arena, name)) |local|
            local
        else if (std.mem.find(u8, name, "://") != null) {
            if (!s.said_not_fetched) try s.send(.{
                .jsonrpc = "2.0",
                .method = "window/logMessage",
                .params = .{ .type = 3, .message = try std.fmt.allocPrint(
                    arena,
                    "{s} names its schema by a URL, which is not fetched",
                    .{uri},
                ) },
            });
            s.said_not_fetched = true;
            return default;
        } else if (isRemote(name)) null else if (std.fs.path.isAbsolute(name))
            name
        else if (own) |o|
            try std.fs.path.resolve(arena, &.{ std.fs.path.dirname(o) orelse ".", name })
        else
            return default;
        const schema = if (file) |f| try s.load(f) else null;
        // One that names itself, or its draft, as its `$schema` does not get here: that is
        // a URL.
        if (schema != null) return .{ .schema = schema };
        const at = std.mem.find(u8, source, name) orelse 0;
        const end = @min(at + name.len, source.len);
        return .{ .schema = null, .unreadable = .{ .start = at, .end = end } };
    }

    /// Reads a schema's file, or takes it as it was read, when it has not changed; null when
    /// it cannot be read.
    fn load(s: *Server, file: []const u8) (Allocator.Error || Io.Cancelable)!?Value {
        const cwd: Io.Dir = .cwd();
        // Anything but a file could keep the server waiting, or never end.
        const stat = cwd.statFile(s.io, file, .{}) catch |err|
            return if (err == error.Canceled) error.Canceled else null;
        if (stat.kind != .file or stat.size > max_schema) return null;
        if (s.files.getPtr(file)) |loaded| {
            if (loaded.modified.nanoseconds == stat.mtime.nanoseconds and
                loaded.size == stat.size) return loaded.schema;
            loaded.arena.deinit();
            const old = s.files.fetchSwapRemove(file).?;
            s.gpa.free(old.key);
        }
        var loaded: Loaded = .{
            .arena = .init(s.gpa),
            .modified = stat.mtime,
            .size = stat.size,
            .schema = null,
        };
        errdefer loaded.arena.deinit();
        const arena = loaded.arena.allocator();
        const source = cwd.readFileAlloc(s.io, file, arena, .limited(max_schema)) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => return null,
            };
        const parsed = (Format.fromPath(file) orelse Format.json).parse(arena, source, null);
        if (parsed) |schema| {
            if (schema == .table) loaded.schema = schema;
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        const key = try s.gpa.dupe(u8, file);
        errdefer s.gpa.free(key);
        try s.files.put(s.gpa, key, loaded);
        return loaded.schema;
    }
};

const Found = struct {
    schema: ?Value,
    /// Where the document names a schema that is not a file that can be read.
    unreadable: ?Range = null,
};

const Shown = struct {
    range: Span,
    severity: u8,
    source: []const u8,
    message: []const u8,
};

/// Where a request points, and what is known there.
const Place = struct {
    lines: Lines,
    format: ?Format = null,
    offset: usize = 0,
    rules: ?Rules = null,
};

fn get(value: Json, keys: []const []const u8) ?Json {
    var at = value;
    for (keys) |key| {
        if (at != .object) return null;
        at = at.object.get(key) orelse return null;
    }
    return at;
}

fn textAt(value: Json, keys: []const []const u8) ?[]const u8 {
    const found = get(value, keys) orelse return null;
    return if (found == .string) found.string else null;
}

fn version(params: Json) ?i64 {
    const found = get(params, &.{ "textDocument", "version" }) orelse return null;
    return if (found == .integer) found.integer else null;
}

fn has(list: Json, name: []const u8) bool {
    if (list != .array) return false;
    for (list.array.items) |item| {
        if (item == .string and std.mem.eql(u8, item.string, name)) return true;
    }
    return false;
}

/// Whether a path is another machine's, on Windows.
fn isRemote(name: []const u8) bool {
    return name.len >= 2 and (name[0] == '/' or name[0] == '\\') and
        (name[1] == '/' or name[1] == '\\');
}

/// The path a `file:` URI names; null for any other text, and for another machine's files.
fn pathOf(arena: Allocator, uri: []const u8) Allocator.Error!?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(uri, "file://")) return null;
    const rest = uri["file://".len..];
    const slash = std.mem.findScalar(u8, rest, '/') orelse return null;
    if (slash > 0 and !std.ascii.eqlIgnoreCase(rest[0..slash], "localhost")) return null;
    const end = std.mem.findAny(u8, rest, "?#") orelse rest.len;
    if (end < slash) return null;
    var decoded: []const u8 = std.Uri.percentDecodeInPlace(try arena.dupe(u8, rest[slash..end]));
    // `/C:/x` is `C:/x`.
    if (decoded.len > 2 and std.ascii.isAlphabetic(decoded[1]) and decoded[2] == ':') {
        decoded = decoded[1..];
    }
    if (isRemote(decoded) or std.mem.findScalar(u8, decoded, 0) != null) return null;
    return decoded;
}

// Positions.

const Encoding = enum {
    utf16,
    utf8,

    fn name(encoding: Encoding) []const u8 {
        return if (encoding == .utf8) "utf-8" else "utf-16";
    }
};

const Point = struct { line: usize, character: usize };
const Span = struct { start: Point, end: Point };

/// A text by lines, which end with `\n`, `\r\n`, or `\r`.
const Lines = struct {
    source: []const u8,
    starts: []const usize,
    encoding: Encoding,

    fn init(arena: Allocator, source: []const u8, encoding: Encoding) Allocator.Error!Lines {
        var starts: std.ArrayList(usize) = .empty;
        try starts.append(arena, 0);
        for (source, 1..) |c, next| {
            const ends = c == '\n' or (c == '\r' and (next == source.len or source[next] != '\n'));
            if (ends) try starts.append(arena, next);
        }
        return .{ .source = source, .starts = starts.items, .encoding = encoding };
    }

    fn lineOf(lines: *const Lines, at: usize) usize {
        const after = std.sort.upperBound(usize, lines.starts, at, struct {
            fn order(a: usize, b: usize) std.math.Order {
                return std.math.order(a, b);
            }
        }.order);
        return after - 1;
    }

    /// Where the line's text ends.
    fn end(lines: *const Lines, line: usize) usize {
        if (line + 1 == lines.starts.len) return lines.source.len;
        const next = lines.starts[line + 1];
        const start = lines.starts[line];
        return start + std.mem.trimEnd(u8, lines.source[start..next], "\r\n").len;
    }

    fn point(lines: *const Lines, at: usize) Point {
        const line = lines.lineOf(at);
        const start = lines.starts[line];
        const before = lines.source[start..@max(start, @min(at, lines.end(line)))];
        if (lines.encoding == .utf8) return .{ .line = line, .character = before.len };
        var units: usize = 0;
        for (before) |c| units += switch (c) {
            0x80...0xbf => 0, // The rest of a character.
            0xf0...0xff => 2,
            else => 1,
        };
        return .{ .line = line, .character = units };
    }

    fn span(lines: *const Lines, range: Range) Span {
        return .{ .start = lines.point(range.start), .end = lines.point(range.end) };
    }

    /// The offset of a position, or of the nearest there is.
    fn offset(lines: *const Lines, line: i64, character: i64) usize {
        if (line < 0) return 0;
        if (line >= lines.starts.len) return lines.source.len;
        var at = lines.starts[@intCast(line)];
        const stop = lines.end(@intCast(line));
        var left: usize = @intCast(@max(0, character));
        while (at < stop and left > 0) {
            const len = std.unicode.utf8ByteSequenceLength(lines.source[at]) catch 1;
            const units: usize = if (lines.encoding == .utf8) len else if (len == 4) 2 else 1;
            if (units > left) break;
            left -= units;
            at = @min(stop, at + len);
        }
        return at;
    }
};

// What is wrong.

const Problem = struct { range: Range, warning: bool, message: []const u8 };

/// The table of a document's profiles (`Config.profiles_key`), each a document itself.
const profiles_key = "profiles";

fn diagnose(
    arena: Allocator,
    format: Format,
    source: []const u8,
    found: Found,
) Allocator.Error![]const Problem {
    var out: std.ArrayList(Problem) = .empty;
    if (found.unreadable) |range| try out.append(arena, .{
        .range = range,
        .warning = true,
        .message = "this schema cannot be read",
    });
    var diagnostic: Diagnostic = .{};
    var tree = format.parse(arena, source, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => {
            try out.append(arena, .{
                .range = shownAt(source, offsetOf(source, diagnostic)),
                .warning = false,
                .message = diagnostic.message,
            });
            return out.items;
        },
    };
    var problems: std.ArrayList(Finding) = .empty;
    if (tree == .table) if (try declaresProfiles(arena, found.schema)) {} else if (tree.table.get(
        profiles_key,
    )) |profiles| if (profiles == .table) {
        _ = tree.table.orderedRemove(profiles_key);
        for (profiles.table.keys(), profiles.table.values()) |name, profile| {
            if (profile != .table) continue;
            const prefix = try path.join(arena, profiles_key, name);
            try check(arena, found.schema, profile, prefix, &problems);
        }
    };
    try check(arena, found.schema, tree, "", &problems);
    if (problems.items.len == 0) return out.items;
    const entries = (try outline.read(arena, format, source, null)).entries;
    for (problems.items[0..@min(problems.items.len, max_problems)]) |problem| {
        try out.append(arena, .{
            .range = try rangeOf(arena, format, source, entries, problem),
            .warning = problem.warning,
            .message = problem.message,
        });
    }
    return out.items;
}

const Finding = struct {
    key: Path,
    about: @FieldType(Diagnostic, "about"),
    message: []const u8,
    warning: bool,
};

/// Finds what is wrong in `tree`, which is the document, or the profile at `prefix`.
fn check(
    arena: Allocator,
    schema: ?Value,
    tree: Value,
    prefix: []const u8,
    out: *std.ArrayList(Finding),
) Allocator.Error!void {
    var found: std.ArrayList(Diagnostic) = .empty;
    if (schema) |s| _ = try schemas.validate(arena, s, tree, .{}, &found);
    const invalid = found.items.len;
    try schemas.lint(arena, schema, tree, .{ .undeclared = true }, &found);
    for (found.items, 0..) |problem, i| {
        const root = std.mem.eql(u8, problem.key, "(root)");
        // A reference is not the value yet.
        if (i < invalid and problem.about == .value and !root) {
            if (tree.lookup(problem.key)) |value| {
                if (value == .string and std.mem.find(u8, value.string, "${") != null) continue;
            }
        }
        // A profile says only what differs, and may name others to build on.
        if (prefix.len > 0 and (problem.about == .missing or
            std.mem.eql(u8, problem.key, "inherits"))) continue;
        const dot = if (prefix.len > 0 and !root) "." else "";
        const parts = [_][]const u8{ prefix, dot, problem.key };
        const key = try std.mem.concat(arena, u8, parts[0..if (root) 2 else 3]);
        try out.append(arena, .{
            .key = path.split(arena, key) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPath => &.{},
            },
            .about = problem.about,
            // It is shown at the table, so it says which.
            .message = if (problem.about == .missing)
                try std.fmt.allocPrint(arena, "'{s}' is missing", .{problem.key})
            else
                problem.message,
            .warning = i >= invalid,
        });
    }
}

fn declaresProfiles(arena: Allocator, schema: ?Value) Allocator.Error!bool {
    const rules: Rules = try .init(arena, schema orelse return false);
    return (try rules.child(arena, profiles_key)).list.items.len > 0;
}

/// Where to show a problem: at its key or value, or at the nearest key above it.
fn rangeOf(
    arena: Allocator,
    format: Format,
    source: []const u8,
    entries: []const outline.Entry,
    problem: Finding,
) Allocator.Error!Range {
    var want = problem.key;
    if (problem.about == .missing) want = want[0 .. want.len - 1];
    var best: ?outline.Entry = null;
    for (entries) |entry| {
        if (entry.path.len > want.len or !samePath(entry.path, want[0..entry.path.len])) continue;
        if (best == null or entry.path.len >= best.?.path.len) best = entry;
    }
    if (best) |entry| if (entry.path.len == want.len) {
        const value = entry.value orelse return entry.key;
        const bracket = std.mem.findScalar(u8, "[{.", source[value.start]) != null;
        return if (problem.about == .value and !bracket) value else entry.key;
    };
    // What the outline has no place for, as a block that is repeated.
    const key = try std.mem.join(arena, ".", want);
    if (try locate.locate(arena, format, source, key)) |place| {
        if (place.exact) return wordAt(source, place.offset);
    }
    if (best) |entry| return entry.key;
    // The document's: at its first key, or what is there in place of one.
    return if (entries.len > 0) entries[0].key else shownAt(source, 0);
}

fn samePath(a: Path, b: Path) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!locate.namesMatch(x, y)) return false;
    return true;
}

fn offsetOf(source: []const u8, diagnostic: Diagnostic) usize {
    var at: usize = 0;
    for (1..@max(1, diagnostic.line)) |_| {
        at = (std.mem.findScalarPos(u8, source, at, '\n') orelse return source.len) + 1;
    }
    return @min(source.len, at + diagnostic.column -| 1);
}

/// The word at an offset, or the character that is there.
fn wordAt(source: []const u8, start: usize) Range {
    var end = start;
    while (end < source.len and (std.ascii.isAlphanumeric(source[end]) or source[end] >= 0x80 or
        source[end] == '_' or source[end] == '-')) end += 1;
    if (end == start and end < source.len and source[end] != '\n' and source[end] != '\r') end += 1;
    return .{ .start = start, .end = end };
}

/// The word at an offset; the last one before it where there is none, as at a line's end,
/// for editors show nothing of an empty range.
fn shownAt(source: []const u8, at: usize) Range {
    const here = wordAt(source, at);
    if (here.end > here.start) return here;
    const end = std.mem.trimEnd(u8, source[0..at], " \t\r\n").len;
    if (end == 0) return here;
    var start = end - 1;
    while (start > 0 and source[start] & 0xc0 == 0x80) start -= 1;
    while (start > 0 and !std.ascii.isWhitespace(source[start - 1]) and
        std.ascii.isAlphanumeric(source[start])) start -= 1;
    return .{ .start = start, .end = end };
}

// What can be typed.

const Item = struct {
    label: []const u8,
    kind: u8,
    detail: []const u8,
    documentation: ?Markup,
    deprecated: ?bool,
    sortText: []const u8,
    filterText: []const u8,
    textEdit: struct { range: Span, newText: []const u8 },

    const property = 10;
    const module = 9;
    const value = 12;
};

const Markup = struct { kind: []const u8, value: []const u8 };

fn complete(arena: Allocator, place: Place, markdown: bool) Allocator.Error![]const Item {
    const format = place.format orelse return &.{};
    const rules = place.rules orelse return &.{};
    const source = place.lines.source;
    const found = try outline.read(arena, format, source, place.offset);
    const cursor = found.cursor orelse return &.{};
    // An edit is within a line, the cursor's.
    const line = place.lines.lineOf(place.offset);
    const start = @max(cursor.word.start, place.lines.starts[line]);
    const word: Range = .{
        .start = start,
        .end = @max(start, @min(cursor.word.end, place.lines.end(line))),
    };
    const before = source[place.lines.starts[line]..word.start];
    var c: Completion = .{
        .arena = arena,
        .format = format,
        .rules = rules,
        .entries = found.entries,
        .cursor = cursor,
        .markdown = markdown,
        .span = place.lines.span(word),
        .typed = source[word.start..word.end],
        .begins_line = std.mem.trim(u8, before, " \t").len == 0,
    };
    if (cursor.header > 0) try c.headers(rules, &.{}, 0);
    if (cursor.table) |table| {
        if (format == .dotenv) try c.variables(rules, &.{}, 0) else try c.keys(table);
    }
    if (cursor.value) |key| try c.values(key);
    return c.items.items;
}

const Completion = struct {
    arena: Allocator,
    format: Format,
    rules: Rules,
    entries: []const outline.Entry,
    cursor: outline.Cursor,
    markdown: bool,
    span: Span,
    typed: []const u8,
    begins_line: bool,
    items: std.ArrayList(Item) = .empty,

    const New = struct {
        label: []const u8,
        /// How it is written.
        token: []const u8,
        after: []const u8 = "",
        kind: u8,
        rules: *const Rules,
        first: bool = false,
        /// What typing narrows it down by, when that is not the label.
        filter: ?[]const u8 = null,
    };

    fn add(c: *Completion, new: New) Allocator.Error!void {
        const n = c.items.items.len;
        if (n == max_items) return;
        for (c.items.items) |have| if (std.mem.eql(u8, have.label, new.label)) return;
        const quoted = c.typed.len > 0 and (c.typed[0] == '"' or c.typed[0] == '\'' or
            c.typed[0] == '.');
        const about = try describe(c.arena, new.rules, c.markdown);
        try c.items.append(c.arena, .{
            .label = new.label,
            .kind = new.kind,
            .detail = try typeOf(c.arena, new.rules),
            .documentation = if (about.len > 0) .{
                .kind = if (c.markdown) "markdown" else "plaintext",
                .value = about,
            } else null,
            .deprecated = if (new.rules.is("deprecated")) true else null,
            .sortText = try std.fmt.allocPrint(c.arena, "{d}{d:0>4}", .{
                @intFromBool(!new.first),
                n,
            }),
            .filterText = new.filter orelse if (quoted) new.token else new.label,
            .textEdit = .{
                .range = c.span,
                .newText = try std.mem.concat(c.arena, u8, &.{ new.token, new.after }),
            },
        });
    }

    /// Whether the document has the key at `key` already, elsewhere than under the cursor.
    fn present(c: *const Completion, key: Path) bool {
        for (c.entries) |entry| {
            if (entry.key.start <= c.cursor.word.start and entry.key.end >= c.cursor.word.end and
                entry.key.end > entry.key.start) continue;
            if (samePath(entry.path, key)) return true;
        }
        return false;
    }

    /// The keys of a table that it does not have yet.
    fn keys(c: *Completion, table: Path) Allocator.Error!void {
        const here = try settingPath(c.arena, &c.rules, table) orelse return;
        const rules = try c.rules.at(c.arena, here);
        const required = rules.get("required") orelse Value{ .array = .empty };
        for (rules.list.items) |t| {
            const properties = t.get("properties") orelse continue;
            if (properties != .table) continue;
            for (properties.table.keys()) |name| {
                const full = try std.mem.concat(c.arena, []const u8, &.{ table, &.{name} });
                if (c.present(full)) continue;
                const child = try rules.child(c.arena, name);
                const container = isContainer(&child);
                var new: New = .{
                    .label = name,
                    .token = try keyToken(c.arena, c.format, &.{name}) orelse continue,
                    .kind = if (container) Item.module else Item.property,
                    .rules = &child,
                    .first = required == .array and for (required.array.items) |item| {
                        if (item == .string and std.mem.eql(u8, item.string, name)) break true;
                    } else false,
                };
                const list = container and std.mem.eql(u8, child.string("type"), "array");
                switch (c.format) {
                    .toml, .ini => if (container and !(list and !c.begins_line)) {
                        // A table has lines of its own, after a header.
                        if (c.begins_line) {
                            if (list and c.format == .ini) continue;
                            new.label = try header(c.arena, full, list);
                            new.token = new.label;
                            new.filter = name;
                        }
                    } else {
                        new.after = " = ";
                    },
                    .json, .jsonc => new.after = ": ",
                    .yaml => new.after = if (container) ":" else ": ",
                    .hcl => new.after = if (container) " " else " = ",
                    .zon => new.after = " = ",
                    .kdl => new.after = " ",
                    .dotenv, .csv, .tsv, .plist => {},
                }
                if (c.cursor.separated) new.after = "";
                try c.add(new);
            }
        }
    }

    /// The tables a TOML or INI header can name.
    fn headers(c: *Completion, rules: Rules, base: Path, depth: usize) Allocator.Error!void {
        if (depth == 8 or c.items.items.len == max_items) return;
        for (rules.list.items) |t| {
            const properties = t.get("properties") orelse continue;
            if (properties != .table) continue;
            for (properties.table.keys()) |name| {
                const child = try rules.child(c.arena, name);
                if (!isContainer(&child)) continue;
                const list = std.mem.eql(u8, child.string("type"), "array");
                const full = try std.mem.concat(c.arena, []const u8, &.{ base, &.{name} });
                if (list == (c.cursor.header == 2) and (list or !c.present(full))) {
                    const label = try header(c.arena, full, null);
                    try c.add(.{
                        .label = label,
                        .token = label,
                        .kind = Item.module,
                        .rules = &child,
                    });
                }
                const inner = if (list) try child.child(c.arena, "0") else child;
                try c.headers(inner, full, depth + 1);
            }
        }
    }

    /// The variables of a dotenv file: `SERVER__PORT` is `server.port`.
    fn variables(c: *Completion, rules: Rules, base: Path, depth: usize) Allocator.Error!void {
        if (depth == 8 or c.items.items.len == max_items) return;
        for (rules.list.items) |t| {
            const properties = t.get("properties") orelse continue;
            if (properties != .table) continue;
            for (properties.table.keys()) |name| {
                const child = try rules.child(c.arena, name);
                const full = try std.mem.concat(c.arena, []const u8, &.{ base, &.{name} });
                if (child.get("properties") != null) {
                    try c.variables(child, full, depth + 1);
                } else if (!c.present(full)) {
                    const token = try keyToken(c.arena, .dotenv, full) orelse continue;
                    try c.add(.{
                        .label = token,
                        .token = token,
                        .after = if (c.cursor.separated) "" else "=",
                        .kind = Item.property,
                        .rules = &child,
                    });
                }
            }
        }
    }

    /// The values the schema names for a key.
    fn values(c: *Completion, key: Path) Allocator.Error!void {
        const here = try settingPath(c.arena, &c.rules, key) orelse return;
        const rules = try c.rules.at(c.arena, here);
        const secret = rules.is("writeOnly");
        for (rules.list.items) |t| {
            const alone: Rules = .{
                .root = rules.root,
                .list = .fromOwnedSlice(try c.arena.dupe(Table, &.{t})),
            };
            if (t.get("const")) |value| try c.addValue(value, &alone);
            if (t.get("enum")) |all| if (all == .array) {
                for (all.array.items) |value| try c.addValue(value, &alone);
            };
            if (std.mem.eql(u8, alone.string("type"), "boolean")) {
                for ([_]bool{ true, false }) |b| try c.addValue(.{ .bool = b }, &alone);
            }
            if (secret) continue;
            if (t.get("default")) |value| try c.addValue(value, &alone);
            if (t.get("examples")) |all| if (all == .array) {
                for (all.array.items) |value| try c.addValue(value, &alone);
            };
        }
    }

    fn addValue(c: *Completion, v: Value, rules: *const Rules) Allocator.Error!void {
        const token = try valueToken(c.arena, c.format, v) orelse return;
        const default = if (rules.get("default")) |d| d.eql(v) else false;
        try c.add(.{
            .label = if (v == .string and v.string.len > 0) v.string else token,
            .token = token,
            .kind = Item.value,
            .rules = rules,
            .first = default,
        });
    }
};

/// The path of a setting: that of a profile's is the same without `profiles.<name>`. Null
/// for the profiles' names.
fn settingPath(arena: Allocator, rules: *const Rules, key: Path) Allocator.Error!?Path {
    if (key.len == 0 or !std.mem.eql(u8, key[0], profiles_key)) return key;
    if ((try rules.child(arena, profiles_key)).list.items.len > 0) return key;
    return if (key.len == 1) null else key[2..];
}

/// Whether a value is a table, or a list of them.
fn isContainer(rules: *const Rules) bool {
    if (rules.get("properties") != null) return true;
    if (rules.get("additionalProperties")) |more| if (more == .table) return true;
    const items = rules.get("items") orelse return false;
    if (items != .table) return false;
    return items.table.contains("properties") or items.table.contains("$ref");
}

/// A header's text: in one bracket, or two for a list; the name alone for null.
fn header(arena: Allocator, full: Path, list: ?bool) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const brackets: []const u8 = if (list) |l| if (l) "[[" else "[" else "";
    w.writeAll(brackets) catch return error.OutOfMemory;
    var first = true;
    for (full) |segment| {
        // shortcut: a list's element, not a key of digits, when a file has those.
        if (std.mem.findNone(u8, segment, "0123456789") == null) continue;
        if (!first) w.writeByte('.') catch return error.OutOfMemory;
        first = false;
        path.writeSegment(w, segment) catch return error.OutOfMemory;
    }
    for (brackets) |_| w.writeByte(']') catch return error.OutOfMemory;
    return out.written();
}

/// How `format` writes the last of `key`, or all of it in a dotenv name; null when it cannot.
fn keyToken(arena: Allocator, format: Format, key: Path) Allocator.Error!?[]const u8 {
    var tree: Value = .{ .int = 0 };
    var i = key.len;
    while (i > 0) : (i -= 1) {
        var table: Table = .empty;
        try table.put(arena, key[i - 1], tree);
        tree = .{ .table = table };
    }
    const source = try written(arena, format, tree) orelse return null;
    const entries = (try outline.read(arena, format, source, null)).entries;
    if (entries.len == 0) return null;
    const range = entries[entries.len - 1].key;
    return source[range.start..range.end];
}

/// How `format` writes a value on its key's line; null when it does not.
fn valueToken(arena: Allocator, format: Format, value: Value) Allocator.Error!?[]const u8 {
    var table: Table = .empty;
    try table.put(arena, "k", value);
    const source = try written(arena, format, .{ .table = table }) orelse return null;
    const entries = (try outline.read(arena, format, source, null)).entries;
    if (entries.len == 0) return null;
    const range = entries[0].value orelse return null;
    const token = source[range.start..range.end];
    return if (std.mem.findScalar(u8, token, '\n') == null) token else null;
}

fn written(arena: Allocator, format: Format, tree: Value) Allocator.Error!?[]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    format.write(&out.writer, tree) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        error.Unrepresentable => null,
    };
    return out.written();
}

// What a key is.

const Hover = struct { contents: Markup, range: Span };

fn hover(arena: Allocator, place: Place, markdown: bool) Allocator.Error!?Hover {
    const format = place.format orelse return null;
    const rules = place.rules orelse return null;
    const source = place.lines.source;
    var best: ?Range = null;
    var key: Path = &.{};
    for ((try outline.read(arena, format, source, null)).entries) |entry| {
        for ([_]?Range{ entry.key, entry.value }) |one| {
            const range = one orelse continue;
            if (place.offset < range.start or place.offset > range.end) continue;
            // Not all of what is in brackets.
            if (std.mem.findScalar(u8, "{[", source[range.start]) != null and
                range.start != entry.key.start) continue;
            if (best) |b| if (b.end - b.start <= range.end - range.start) continue;
            best = range;
            key = entry.path;
        }
    }
    const range = best orelse return null;
    const here = try rules.at(arena, try settingPath(arena, &rules, key) orelse return null);
    if (here.list.items.len == 0) return null;
    const name = try header(arena, key, null);
    const kind = try typeOf(arena, &here);
    const quote: []const u8 = if (markdown) "`" else "";
    const about = try describe(arena, &here, markdown);
    return .{
        .contents = .{
            .kind = if (markdown) "markdown" else "plaintext",
            .value = try std.mem.concat(arena, u8, &.{
                quote,                          name, quote,
                if (kind.len > 0) ": " else "", kind, if (about.len > 0) "\n\n" else "",
                about,
            }),
        },
        .range = place.lines.span(range),
    };
}

/// A value's type and bounds, in a line.
fn typeOf(arena: Allocator, rules: *const Rules) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    writeType(&out.writer, rules) catch return error.OutOfMemory;
    return out.written();
}

fn writeType(w: *Io.Writer, rules: *const Rules) Io.Writer.Error!void {
    if (rules.get("type")) |types| switch (types) {
        .string => |name| try w.writeAll(name),
        .array => |all| for (all.items, 0..) |one, i| {
            if (one != .string) continue;
            if (i > 0) try w.writeAll(" or ");
            try w.writeAll(one.string);
        },
        else => {},
    };
    if (rules.get("items")) |items| if (items == .table) if (items.table.get("type")) |of| {
        if (of == .string) try w.print(" of {s}s", .{of.string});
    };
    for ([_][3][]const u8{
        .{ "minimum", "maximum", "" },
        .{ "minLength", "maxLength", " characters" },
        .{ "minItems", "maxItems", " items" },
    }) |bounds| {
        const low = rules.get(bounds[0]);
        const high = rules.get(bounds[1]);
        if (low != null and high != null) {
            try w.print(", {f} to {f}{s}", .{ low.?, high.?, bounds[2] });
        } else if (low) |n| {
            try w.print(", at least {f}{s}", .{ n, bounds[2] });
        } else if (high) |n| try w.print(", at most {f}{s}", .{ n, bounds[2] });
    }
}

/// What the schema says of a value beside its type: paragraphs of Markdown, or lines.
fn describe(arena: Allocator, rules: *const Rules, markdown: bool) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    writeAbout(&out.writer, rules, markdown) catch return error.OutOfMemory;
    return std.mem.trimEnd(u8, out.written(), "\n");
}

fn writeAbout(w: *Io.Writer, rules: *const Rules, markdown: bool) Io.Writer.Error!void {
    const end: []const u8 = if (markdown) "\n\n" else "\n";
    const quote: []const u8 = if (markdown) "`" else "";
    const help = rules.string("description");
    if (help.len > 0) try w.print("{s}{s}", .{ help, end });
    if (rules.is("deprecated")) {
        const reason = rules.string("deprecationMessage");
        try w.print("Deprecated{s}{s}{s}", .{ if (reason.len > 0) ": " else "", reason, end });
    }
    if (rules.get("enum")) |all| if (all == .array) {
        try w.writeAll("One of ");
        for (all.array.items, 0..) |one, i| {
            if (i > 0) try w.writeAll(", ");
            if (i == 50) {
                try w.writeAll("...");
                break;
            }
            try w.print("{s}{f}{s}", .{ quote, one, quote });
        }
        try w.writeAll(end);
    };
    if (rules.is("writeOnly")) {
        try w.print("A secret: better not written here in plain text.{s}", .{end});
    } else if (rules.get("default")) |default| {
        try w.print("Default: {s}{f}{s}{s}", .{ quote, default, quote, end });
    }
    const env = rules.string(schemas.env_key);
    if (env.len > 0) try w.print("Environment: {s}${s}{s}{s}", .{ quote, env, quote, end });
}

/// Does all there is to a document at an offset, for `fuzz.zig`.
pub fn exercise(
    arena: Allocator,
    format: Format,
    source: []const u8,
    offset: usize,
    schema: Value,
) Allocator.Error!void {
    const lines: Lines = try .init(arena, source, .utf16);
    const place: Place = .{
        .format = format,
        .lines = lines,
        .offset = offset,
        .rules = try .init(arena, schema),
    };
    _ = try complete(arena, place, true);
    _ = try hover(arena, place, false);
    for (try diagnose(arena, format, source, .{ .schema = schema })) |problem| {
        const span = lines.span(problem.range);
        std.debug.assert(span.start.line <= span.end.line);
        std.debug.assert(lines.offset(@intCast(span.start.line), @intCast(span.start.character)) <=
            source.len);
    }
}

const testing = std.testing;

const Level = enum { debug, info };
const Example = struct {
    name: []const u8 = "app",
    token: ?[]const u8 = "hunter2",
    server: struct {
        port: u16 = 8080,
        host: []const u8,
        level: Level = .info,
        tls: bool = false,
        old: bool = false,
    },
    servers: []const struct { url: []const u8 = "" } = &.{},
};
const field = @import("field");
const settings = @import("settings.zig").settings;
const example = settings(Example, field.Set(.{
    field.Spec(Example){ .fields = .{ .token = .{ .help = "Signs in", .secret = true } } },
    field.Spec(@FieldType(Example, "server")){ .fields = .{
        .port = .{ .help = "Where to listen" },
        .old = .{ .deprecated = "use tls" },
    } },
}), .{ .fields = .{ .token = .{ .env = "APP_TOKEN" } } });

/// Runs a session: `messages` are sent after a handshake, and before a shutdown; what the
/// server sent after answering the first.
fn session(
    arena: Allocator,
    options: Options,
    capabilities: []const u8,
    messages: []const []const u8,
) ![]const Json {
    var input: std.ArrayList(u8) = .empty;
    const open = try std.fmt.allocPrint(arena,
        \\{{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {{"capabilities": {s}}}}}
    , .{capabilities});
    const all = try std.mem.concat(arena, []const u8, &.{
        &.{open}, messages,
        &.{
            \\{"jsonrpc": "2.0", "id": 99, "method": "shutdown"}
            ,
            \\{"jsonrpc": "2.0", "method": "exit"}
        },
    });
    for (all) |message| {
        try input.print(arena, "Content-Length: {d}\r\n\r\n{s}", .{ message.len, message });
    }
    // One byte at a time, so that every message is read before the next is there.
    var in: Io.Reader = .fixed(input.items);
    var one: [1]u8 = undefined;
    var slow = in.limited(.unlimited, &one);
    var out: Io.Writer.Allocating = .init(arena);
    try serve(testing.allocator, testing.io, &slow.interface, &out.writer, options);
    return try answers(arena, out.written());
}

fn answers(arena: Allocator, bytes: []const u8) ![]const Json {
    var sent: std.ArrayList(Json) = .empty;
    var reader: Io.Reader = .fixed(bytes);
    while (reader.bufferedLen() > 0) {
        const body = try readMessage(arena, &reader);
        try sent.append(arena, try std.json.parseFromSliceLeaky(Json, arena, body, .{}));
    }
    return sent.items[1..];
}

fn opening(arena: Allocator, uri: []const u8, source: []const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(arena, .{
        .method = "textDocument/didOpen",
        .params = .{ .textDocument = .{
            .uri = uri,
            .languageId = "",
            .version = 1,
            .text = source,
        } },
    }, .{});
}

/// Asks about the place of `|` in `marked`, a file called `name`.
fn ask(arena: Allocator, method: []const u8, name: []const u8, marked: []const u8) !Json {
    const at = std.mem.findScalar(u8, marked, '|').?;
    const source = try std.mem.concat(arena, u8, &.{ marked[0..at], marked[at + 1 ..] });
    const lines: Lines = try .init(arena, source, .utf16);
    const uri = try std.mem.concat(arena, u8, &.{ "file:///nowhere/", name });
    const question = try std.json.Stringify.valueAlloc(arena, .{
        .id = 1,
        .method = method,
        .params = .{ .textDocument = .{ .uri = uri }, .position = lines.point(at) },
    }, .{});
    const schema = try schemas.build(example, arena);
    for (try session(arena, .{ .schema = schema }, "{}", &.{
        try opening(arena, uri, source), question,
    })) |message| {
        const id = get(message, &.{"id"}) orelse continue;
        if (id == .integer and id.integer == 1) return get(message, &.{"result"}).?;
    }
    return error.TestUnexpectedResult;
}

/// Checks that completing at `|` gives `want`, as a new text for each, in order.
fn expectItems(name: []const u8, marked: []const u8, want: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const items = (try ask(arena, "textDocument/completion", name, marked)).array.items;
    const have = try arena.alloc([]const u8, items.len);
    for (items, have) |item, *h| h.* = textAt(item, &.{ "textEdit", "newText" }).?;
    errdefer for (have) |h| std.debug.print("{s}\n", .{h});
    try testing.expectEqual(want.len, have.len);
    for (want, have) |w, h| try testing.expectEqualStrings(w, h);
}

test "completion: keys that are not there yet, and values" {
    try expectItems("a.toml", "|\n", &.{
        "name = ", "token = ", "[server]", "[[servers]]",
    });
    try expectItems("a.toml", "name = 'x'\nto|\n[server]\n", &.{ "token = ", "[[servers]]" });
    try expectItems("a.toml", "[server]\nport = 1\n|", &.{
        "host = ", "level = ", "tls = ", "old = ",
    });
    try expectItems("a.toml", "[server]\nlevel = |", &.{ "\"debug\"", "\"info\"" });
    try expectItems("a.toml", "[server]\nlevel = \"de|", &.{ "\"debug\"", "\"info\"" });
    try expectItems("a.toml", "[server]\nport = |", &.{"8080"});
    try expectItems("a.toml", "[|", &.{"server"});
    try expectItems("a.toml", "[[|]]", &.{"servers"});
    try expectItems("a.toml", "[[servers]]\n|", &.{"url = "});
    try expectItems("a.toml", "[profiles.dev.server]\ntls = |", &.{ "true", "false" });
    try expectItems("a.yaml", "server:\n  port: 1\n  |", &.{
        "host: ", "level: ", "tls: ", "old: ",
    });
    try expectItems("a.yaml", "|", &.{ "name: ", "token: ", "server:", "servers:" });
    try expectItems("a.yaml", "servers:\n  - |", &.{"url: "});
    try expectItems("a.yaml", "server:\n  level: |", &.{ "debug", "info" });
    try expectItems("a.json", "{\"name\": 1, |}", &.{
        "\"token\": ", "\"server\": ", "\"servers\": ",
    });
    try expectItems("a.json", "{\"server\": {\"le|\": 1}}", &.{
        "\"port\"", "\"host\"", "\"level\"", "\"tls\"", "\"old\"",
    });
    try expectItems("a.json", "{\"server\": {\"level\": \"|\"}}", &.{ "\"debug\"", "\"info\"" });
    try expectItems("a.zon", ".{ .server = .{ .level = | } }", &.{ "\"debug\"", "\"info\"" });
    try expectItems("a.env", "SERVER__PORT=1\nSERVER__T|", &.{
        "NAME=",    "TOKEN=", "SERVER__HOST=", "SERVER__LEVEL=", "SERVER__TLS=", "SERVER__OLD=",
        "SERVERS=",
    });
    // Its default is not told.
    try expectItems("a.toml", "token = |", &.{});
    // Nor is anything where nothing goes.
    try expectItems("a.toml", "name = 'x' # |", &.{});
}

test "completion: what is typed is replaced, and narrows it down" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const items = try ask(arena, "textDocument/completion", "a.toml", "[server]\nlevel = \"d|eb\"");
    const first = items.array.items[0];
    try testing.expectEqualStrings("debug", textAt(first, &.{"label"}).?);
    try testing.expectEqualStrings("\"debug\"", textAt(first, &.{"filterText"}).?);
    const range = get(first, &.{ "textEdit", "range" }).?;
    try testing.expectEqual(8, get(range, &.{ "start", "character" }).?.integer);
    try testing.expectEqual(13, get(range, &.{ "end", "character" }).?.integer);
    // A required key comes first.
    const keys = try ask(arena, "textDocument/completion", "a.toml", "[server]\n|");
    for (keys.array.items) |item| {
        const host = std.mem.eql(u8, "host", textAt(item, &.{"label"}).?);
        try testing.expectEqual(host, textAt(item, &.{"sortText"}).?[0] == '0');
    }
}

test "hover: what the schema says, but no secret" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][3][]const u8{
        .{ "a.yaml", "server:\n  po|rt: 1", "server.port: integer, 0 to 65535\n\n" ++
            "Where to listen\nDefault: 8080" },
        .{ "a.toml", "server.level = \"in|fo\"", "server.level: string\n\n" ++
            "One of debug, info\nDefault: info" },
        .{ "a.json", "{\"to|ken\": \"abc\"}", "token: string\n\nSigns in\n" ++
            "A secret: better not written here in plain text.\nEnvironment: $APP_TOKEN" },
        .{ "a.toml", "[profiles.dev.server]\nold| = true", "profiles.dev.server.old: boolean\n\n" ++
            "Deprecated: use tls\nDefault: false" },
        .{ "a.toml", "[ser|ver]\nport = 1", "server: object" },
        .{ "a.toml", "[[servers]]\n[[ser|vers]]", "servers: object" },
    }) |case| {
        const result = try ask(arena, "textDocument/hover", case[0], case[1]);
        try testing.expectEqualStrings(case[2], textAt(result, &.{ "contents", "value" }).?);
    }
    try testing.expectEqual(.null, try ask(arena, "textDocument/hover", "a.toml", "other| = 1"));
    try testing.expectEqual(.null, try ask(arena, "textDocument/hover", "a.txt", "server| = 1"));
}

test "problems: with their places, in UTF-16 or UTF-8" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = try schemas.build(example, arena);
    const Case = struct { []const u8, []const u8, []const []const u8 };
    for ([_]Case{
        .{
            "a.toml", "name = 1",
            &.{
                "0:7-0:8 1 expected string, found an integer",
            },
        },
        .{ "a.toml", "[server]\nhost = 'x'\nport = 70000\n", &.{
            "2:7-2:12 1 must be at most 65535",
        } },
        .{ "a.toml", "[server]\nport = 1", &.{"0:0-0:8 1 'server.host' is missing"} },
        .{ "a.yaml", "server: {host: \"\u{1f600}\", prot: 1}", &.{
            "0:21-0:25 2 unknown key; did you mean 'port'?",
        } },
        .{ "a.yaml", "server:\n  host: x\n  old: true\nzzzz: 1", &.{
            "2:2-2:5 2 deprecated: use tls",
            "3:0-3:4 2 not a key the schema declares",
        } },
        .{ "a.json", "{\"server\": {\"host\": \"${env:H}\", \"port\": \"${env:P}\"}}", &.{} },
        .{ "a.toml", "[server]\nhost = 'x'\n[profiles.dev]\ninherits = 'a'\nname = 1", &.{
            "4:7-4:8 1 expected string, found an integer",
        } },
        .{ "a.toml", "[server]\nhost\n", &.{"1:0-1:4 1 expected '=' after a key"} },
        .{ "a.toml", "name = 'x'\nport = = 1", &.{"1:7-1:8 1 expected a value"} },
        .{ "a.toml", "[server]\nhost = 'x'\n[[servers]]\n[[servers]]\nurl = 1", &.{
            "4:6-4:7 1 expected string, found an integer",
        } },
    }) |case| {
        const uri = try std.mem.concat(arena, u8, &.{ "file:///nowhere/", case[0] });
        const sent = try session(arena, .{ .schema = schema }, "{}", &.{
            try opening(arena, uri, case[1]),
        });
        try expectProblems(arena, sent[0], case[2], case[1]);
    }
    const sent = try session(arena, .{ .schema = schema },
        \\{"general": {"positionEncodings": ["utf-8", "utf-16"]}}
    , &.{try opening(arena, "file:///a.yaml", "server: {host: \"\u{1f600}\", prot: 1}")});
    try expectProblems(arena, sent[0], &.{
        "0:23-0:27 2 unknown key; did you mean 'port'?",
    }, "utf-8");
}

fn expectProblems(
    arena: Allocator,
    message: Json,
    want: []const []const u8,
    about: []const u8,
) !void {
    const have = get(message, &.{ "params", "diagnostics" }).?.array.items;
    errdefer std.debug.print("{s}\n", .{about});
    for (have, 0..) |problem, i| {
        const line = try std.fmt.allocPrint(arena, "{d}:{d}-{d}:{d} {d} {s}", .{
            get(problem, &.{ "range", "start", "line" }).?.integer,
            get(problem, &.{ "range", "start", "character" }).?.integer,
            get(problem, &.{ "range", "end", "line" }).?.integer,
            get(problem, &.{ "range", "end", "character" }).?.integer,
            get(problem, &.{"severity"}).?.integer,
            textAt(problem, &.{"message"}).?,
        });
        try testing.expectEqualStrings(if (i < want.len) want[i] else "(none)", line);
    }
    try testing.expectEqual(want.len, have.len);
}

test "the file's own schema comes first; one that is not local is not read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "a schema.json",
        .data = "{\"properties\": {\"mine\": {\"type\": \"integer\"}}}",
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "secret", .data = "hunter2" });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    // On Windows, `C:\x` is `file:///C:/x`.
    std.mem.replaceScalar(u8, dir, '\\', '/');
    const slash = if (dir[0] == '/') "" else "/";
    const uri = try std.mem.concat(arena, u8, &.{ "file://", slash, dir, "/app.toml" });
    const base = try std.mem.concat(arena, u8, &.{ "file://", slash, dir, "/a%20schema.json" });
    const schema = try schemas.build(example, arena);
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "./a schema.json", &.{"1:7-1:10 1 expected integer, found a string"} },
        .{ base, &.{"1:7-1:10 1 expected integer, found a string"} },
        .{ "none.json", &.{"0:10-0:19 2 this schema cannot be read"} },
        .{ "secret", &.{"0:10-0:16 2 this schema cannot be read"} },
        .{ ".", &.{"0:10-0:11 2 this schema cannot be read"} },
        .{ "//host/share/a.json", &.{"0:10-0:29 2 this schema cannot be read"} },
    }) |case| {
        const source = try std.fmt.allocPrint(arena, "#:schema  {s}\nmine = 'x'\n", .{case[0]});
        const sent = try session(arena, .{ .schema = schema }, "{}", &.{
            try opening(arena, uri, source),
        });
        try expectProblems(arena, sent[0], case[1], source);
    }
    const url = "#:schema https://example.com/a.json\nmine = 'x'\n";
    const sent = try session(arena, .{ .schema = schema }, "{}", &.{try opening(arena, uri, url)});
    try testing.expectEqualStrings("window/logMessage", textAt(sent[0], &.{"method"}).?);
    try expectProblems(arena, sent[1], &.{"1:0-1:4 2 not a key the schema declares"}, url);
}

test "documents change and close; what is not understood is answered" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sent = try session(arena, .{}, "{}", &.{
        try opening(arena, "file:///a.toml", "a = "),
        \\{"method": "textDocument/didChange", "params": {"textDocument": {"uri": "file:///a.toml",
        \\  "version": 2}, "contentChanges": [{"text": "b = "}, {"text": "a = 1"}]}}
        ,
        \\{"method": "textDocument/didSave", "params": {"textDocument": {"uri": "file:///a.toml"}}}
        ,
        \\{"method": "textDocument/didClose", "params": {"textDocument": {"uri": "file:///a.toml"}}}
        ,
        \\{"method": "$/cancelRequest", "params": {"id": 1}}
        ,
        \\{"id": "x", "method": "textDocument/hover", "params": {"textDocument":
        \\  {"uri": "file:///a.toml"}}}
        ,
        \\{"id": 3, "method": "workspace/symbol"}
        ,
        \\{"id": 4, "method": "initialize"}
        ,
        "{",
        "[]",
        \\{"id": 5, "result": null}
    });
    try testing.expectEqual(10, sent.len);
    for ([_]?usize{ 1, 0, 0, 0 }, sent[0..4]) |count, message| {
        const problems = get(message, &.{ "params", "diagnostics" }).?.array.items;
        try testing.expectEqual(count.?, problems.len);
    }
    try testing.expectEqual(2, get(sent[1], &.{ "params", "version" }).?.integer);
    for ([_]i64{ -32602, -32601, -32600, -32700, -32600 }, sent[4..9]) |code, message| {
        try testing.expectEqual(code, get(message, &.{ "error", "code" }).?.integer);
    }
    try testing.expectEqualStrings("x", textAt(sent[4], &.{"id"}).?);
    try testing.expectEqual(.null, get(sent[9], &.{"result"}).?);
}

test "a session that is not begun, not ended, or not one" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for ([_]struct { []const u8, Error }{
        .{ "", error.NotShutDown },
        .{ "Content-Length: 18\r\n\r\n{\"method\": \"exit\"}", error.NotShutDown },
        .{ "Content-Length: 18\r\n\r\n{\"method\"", error.NotShutDown },
        .{ "GET / HTTP/1.1\r\n\r\n", error.InvalidHeader },
        .{ "Content-Length: +1\r\n\r\n", error.InvalidHeader },
        .{ "\r\n\r\n", error.InvalidHeader },
    }) |case| {
        var in: Io.Reader = .fixed(case[0]);
        const end = serve(testing.allocator, testing.io, &in, &out.writer, .{});
        try testing.expectError(case[1], end);
    }
    try testing.expectEqualStrings("", out.written());
    const early = "{\"id\": 1, \"method\": \"shutdown\"}";
    const framed = std.fmt.comptimePrint("content-length:{d}\nX: y\n\n{s}", .{ early.len, early });
    var in: Io.Reader = .fixed(framed);
    const end = serve(testing.allocator, testing.io, &in, &out.writer, .{});
    try testing.expectError(error.NotShutDown, end);
    try testing.expect(std.mem.find(u8, out.written(), "-32002") != null);
}

test "a message that is too long is passed over" {
    // Its length is said, and then it is there: zeros, as many as that.
    const Endless = struct {
        fn stream(_: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const n = limit.minInt(4096);
            try w.splatByteAll('0', n);
            return n;
        }
    };
    var buffer: [4096]u8 = undefined;
    const head = std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n", .{max_message + 1});
    @memcpy(buffer[0..head.len], head);
    var in: Io.Reader = .{
        .vtable = &.{ .stream = Endless.stream },
        .buffer = &buffer,
        .seek = 0,
        .end = head.len,
    };
    try testing.expectError(error.TooLong, readMessage(testing.failing_allocator, &in));
}
