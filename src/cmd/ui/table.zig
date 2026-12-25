//! `termancy ui table`: show CSV or TSV as a table, and choose a row.

const std = @import("std");
const cli = @import("cli");
const cfg = @import("cfg");
const field_ = @import("field");
const tui = @import("tui");
const term = @import("term.zig");
const styles = @import("styles.zig");
const Table = @import("../tui/registry/table.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Flags = struct {
    separator: []const u8 = ",",
    columns: []const []const u8 = &.{},
    widths: []const usize = &.{},
    height: usize = 0,
    print: bool = false,
    file: []const u8 = "",
    border: styles.Border = .rounded,
    show_help: bool = true,
    hide_count: bool = false,
    lazy_quotes: bool = false,
    fields_per_record: isize = 0,
    return_column: usize = 0,
    timeout: cfg.Duration = .zero,
    padding: styles.Spacing = .{},
    border_style: styles.Styles = .{},
    cell_style: styles.Styles = .{},
    header_style: styles.Styles = .{},
    selected_style: styles.Styles = .{},
};
const flags_flags = cli.flags(Flags, field_.Set(.{ field_.Spec(Flags){ .fields = .{
    .separator = .{ .help = "The field separator: one character, or \\t (or tab) for TSV" },
    .columns = .{
        .help = "Column titles, comma-separated; then the first line is data, not titles",
    },
    .widths = .{ .help = "Column widths, comma-separated; 0 fits the column to its cells" },
    .height = .{
        .help = "The table's height in lines, header and border included; 0 fits the terminal",
    },
    .print = .{ .help = "Print the table to standard output instead of choosing a row" },
    .file = .{ .help = "Read the table from this file instead of standard input" },
    .border = .{ .help = "Border style: none, normal, rounded, thick, double, hidden, or ascii" },
    .show_help = .{ .help = term.help.show_help },
    .hide_count = .{ .help = "Leave the row count off the help line" },
    .lazy_quotes = .{
        .help = "Allow a quote in an unquoted field, and a lone quote in a quoted one",
    },
    .fields_per_record = .{
        .help = "The fields each line must have: 0 as many as the first, -1 any number",
    },
    .return_column = .{
        .help = "Print only this field of the chosen row (1 is the first); 0 prints the row",
    },
    .timeout = .{ .help = term.help.timeout },
    .padding = .{ .help = term.help.padding },
} }, styles.spec }), .{ .env_prefix = "TERMANCY_TABLE", .fields = .{
    .separator = .{ .short = 's' },
    .columns = .{ .short = 'c', .value_name = "titles", .split = ',' },
    .widths = .{ .short = 'w', .split = ',' },
    .print = .{ .short = 'p' },
    .file = .{ .short = 'f', .value_name = "path" },
    .border = .{ .short = 'b', .value_name = "style" },
    .fields_per_record = .{ .value_name = "n" },
    .return_column = .{ .short = 'r', .value_name = "n" },
    .border_style = styles.group("border"),
    .cell_style = styles.group("cell"),
    .header_style = styles.group("header"),
    .selected_style = styles.group("selected"),
} });

pub const command = cli.command(.{
    .name = "table",
    .summary = "Show CSV or TSV as a table and choose a row",
    .description =
    \\Read CSV (or, with --separator, any one-character-separated values) from standard
    \\input or --file: the first line holds the column titles unless --columns gives them.
    \\Fields may be quoted ("a, b"), with "" for a quote inside. Every line must have as
    \\many fields as the first (see --fields-per-record), and a stray quote is an error
    \\unless --lazy-quotes.
    \\
    \\Interactively, up/down move, enter prints the chosen row as a line of the same
    \\format (or with --return-column, one of its fields), esc or q cancels (status 1), and
    \\Ctrl-C interrupts (status 130). --height counts the table's lines, header and
    \\border included; 0 fits the terminal. --timeout ends with status 124. With --print,
    \\the whole table is written to standard output instead, colored only where standard
    \\output shows colors.
    \\
    \\Style a part with --header.*, --cell.*, --selected.*, and --border.* (foreground,
    \\background, bold, and the rest of `ui style`'s flags). Every flag can also come
    \\from a variable: TERMANCY_TABLE_SEPARATOR, TERMANCY_TABLE_HEADER_FOREGROUND.
    ,
    .flags = flags_flags,
    .examples =
    \\termancy ui table < people.csv
    \\termancy ui table --file people.csv --return-column 1
    \\ps -eo pid,comm | tr -s ' ' | sed 's/^ //' | termancy ui table -s ' ' -r 1
    \\termancy ui table --print --border double --separator tab < data.tsv
    ,
    .run = run,
});

fn run(ctx: *cli.Context, flags: Flags) !void {
    const separator = parseSeparator(flags.separator) orelse
        return ctx.usageError("invalid --separator \"{s}\" (use one character, or \\t)", .{
            flags.separator,
        });
    const source = if (flags.file.len > 0) flags.file else "standard input";
    const text = try read(ctx, flags.file);
    var csv: Csv = .{
        .separator = separator,
        .lazy_quotes = flags.lazy_quotes,
        .fields_per_record = flags.fields_per_record,
    };
    const records = csv.parse(ctx.arena, text) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnterminatedQuote => ctx.fail("{s}: a quoted field never ends", .{source}),
        error.BareQuote => ctx.fail(
            "{s}: line {d}: a quote in an unquoted field (--lazy-quotes allows it)",
            .{ source, csv.line },
        ),
        error.Quote => ctx.fail(
            "{s}: line {d}: a quote in a quoted field must be doubled (--lazy-quotes allows it)",
            .{ source, csv.line },
        ),
        error.FieldCount => ctx.fail(
            "{s}: line {d}: expected {d} fields, found {d} (see --fields-per-record)",
            .{ source, csv.line, csv.wanted, csv.found },
        ),
    };
    if (records.len == 0) return ctx.fail("{s} holds no table", .{source});
    const titles = if (flags.columns.len > 0) flags.columns else records[0];
    for (records) |record| if (record.len > titles.len) {
        return ctx.fail("{s}: a row has {d} fields, more than the {d} columns", .{
            source, record.len, titles.len,
        });
    };
    var table = try build(ctx.arena, records, flags, ctx.theme);
    if (flags.print) {
        var block: Writer.Allocating = .init(ctx.arena);
        try table.view(&block.writer);
        try term.writeStyled(ctx.out, block.written(), try term.stdoutColor(ctx));
        try ctx.out.writeByte('\n');
        return;
    }
    var model = framed(ctx.gpa, table, flags);
    const options = term.timed(term.suspend_options, flags.timeout);
    if (try term.run(ctx, @TypeOf(model), &model, options)) return term.exitInterrupted(ctx);
    if (model.inner.status != .submitted) return error.CommandFailed;
    try writeChosen(ctx.out, &model.inner, flags.return_column, separator);
}

/// The text of `--file`, or of standard input.
fn read(ctx: *cli.Context, path: []const u8) ![]const u8 {
    if (path.len > 0) {
        return std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .unlimited) catch |err|
            switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.FileNotFound => ctx.fail("{s}: no such file", .{path}),
                else => |e| ctx.fail("{s}: {s}", .{ path, @errorName(e) }),
            };
    }
    return try term.readStdin(ctx) orelse
        ctx.usageError("no table: give CSV on standard input or with --file", .{});
}

/// The separator `--separator` names: one UTF-8 character, or a tab for `\t` and `tab`.
pub fn parseSeparator(text: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, text, "\\t") or std.mem.eql(u8, text, "tab")) return "\t";
    const len = std.unicode.utf8ByteSequenceLength(if (text.len > 0) text[0] else 0) catch
        return null;
    if (text.len != len or !std.unicode.utf8ValidateSlice(text)) return null;
    if (std.mem.indexOfAny(u8, text, "\"\n\r") != null) return null;
    return text;
}

/// The table for `records` and the flags: titles from `--columns` or the first record,
/// styled as the flags say over `theme`.
pub fn build(
    arena: Allocator,
    records: []const []const []const u8,
    flags: Flags,
    theme: *const cli.Theme,
) Allocator.Error!Table {
    const titles = if (flags.columns.len > 0)
        flags.columns
    else if (records.len > 0)
        records[0]
    else
        &.{};
    const rows = if (flags.columns.len > 0 or records.len == 0) records else records[1..];
    const columns = try arena.alloc(Table.Column, titles.len);
    for (columns, titles, 0..) |*column, title, i| {
        const width = if (i < flags.widths.len) flags.widths[i] else 0;
        column.* = .{ .title = title, .width = if (width == 0) null else width };
    }
    const border: ?Table.Border = switch (flags.border) {
        .none => null,
        inline else => |tag| @field(Table.Border, @tagName(tag)),
    };
    // The header, and with a border, the rules above, under, and below it.
    const chrome: usize = if (border != null) 4 else 1;
    var selected = theme.accent;
    selected.bold = true;
    return .{
        .columns = columns,
        .rows = rows,
        // --print shows every row; a height of 0 fits the terminal.
        .height = if (flags.print or flags.height == 0) null else flags.height -| chrome,
        .selectable = !flags.print,
        .border = border,
        .styles = .{
            .header = flags.header_style.over(theme.heading),
            .cell = flags.cell_style.over(.{}),
            .selected = flags.selected_style.over(selected),
            .border = flags.border_style.over(theme.note),
        },
    };
}

const hints = [_]term.Hint{
    .{ .keys = &.{ "up", "down" }, .action = .hint, .help = "navigate" },
    .{ .keys = &.{"enter"}, .action = .hint, .help = "select" },
    .{ .keys = &.{"esc"}, .action = .hint, .help = "quit" },
};

/// `table` with the help line and row count (unless `--no-show-help`, `--hide-count`)
/// and `--padding`.
pub fn framed(gpa: Allocator, table: Table, flags: Flags) term.Framed(Table) {
    return .{
        .inner = table,
        .gpa = gpa,
        .padding = flags.padding.sides,
        .hints = if (flags.show_help) &hints else &.{},
        .status = if (flags.hide_count) null else writeCount,
    };
}

/// The row count before the keys: ` 2/12 • `, as wide as the count of rows.
fn writeCount(table: *const Table, w: *Writer) Writer.Error!void {
    const total = table.rows.len;
    const at = @min(table.cursor + 1, total);
    const dim: tui.Style = .{ .dim = true };
    try dim.writeSgr(w);
    try w.splatByteAll(' ', std.fmt.count("{d}", .{total}) - std.fmt.count("{d}", .{at}));
    try w.print("{d}/{d} • ", .{ at, total });
    try w.writeAll(tui.ansi.reset);
}

/// Writes the chosen row, or its field `column` (1 is the first; 0, or one past the
/// columns, writes the row), as a record.
pub fn writeChosen(
    w: *Writer,
    table: *const Table,
    column: usize,
    separator: []const u8,
) Writer.Error!void {
    const row = table.selected().?;
    if (column == 0 or column > table.columns.len) return writeRecord(w, row, separator);
    const cell = if (column <= row.len) row[column - 1] else "";
    // An empty cell is an empty line, for scripts, not CSV's `""`.
    if (cell.len == 0) return w.writeByte('\n');
    try writeRecord(w, &.{cell}, separator);
}

/// The CSV reader and writer are `cfg.csv`'s.
const Csv = cfg.csv.Reader;
const writeRecord = cfg.csv.writeRecord;

const testing = std.testing;

fn parse(arena: *std.heap.ArenaAllocator, text: []const u8, csv: Csv) ![]const []const []const u8 {
    var reader = csv;
    return reader.parse(arena.allocator(), text);
}

test parseSeparator {
    try testing.expectEqualStrings("\t", parseSeparator("\\t").?);
    try testing.expectEqualStrings("\t", parseSeparator("tab").?);
    try testing.expectEqualStrings(";", parseSeparator(";").?);
    try testing.expectEqualStrings("│", parseSeparator("│").?);
    try testing.expectEqual(null, parseSeparator(";;"));
    try testing.expectEqual(null, parseSeparator(""));
    try testing.expectEqual(null, parseSeparator("\xff"));
    try testing.expectEqual(null, parseSeparator("\""));
}

fn buildOf(
    arena: *std.heap.ArenaAllocator,
    records: []const []const []const u8,
    flags: Flags,
) !Table {
    return build(arena.allocator(), records, flags, &cli.Theme.default);
}

test "build: titles from the first record or from --columns, widths, and height" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const records = [_][]const []const u8{ &.{ "a", "b" }, &.{ "1", "2" } };
    const from_data = try buildOf(&arena, &records, .{ .widths = &.{ 0, 4 }, .height = 6 });
    try testing.expectEqualStrings("b", from_data.columns[1].title);
    try testing.expectEqual(null, from_data.columns[0].width);
    try testing.expectEqual(4, from_data.columns[1].width.?);
    try testing.expectEqual(1, from_data.rows.len);
    // Six lines less the header and three rules.
    try testing.expectEqual(2, from_data.height.?);
    const named = try buildOf(&arena, &records, .{ .columns = &.{ "x", "y" } });
    try testing.expectEqual(2, named.rows.len);
    try testing.expectEqual(null, named.height);
    try testing.expectEqual(0, named.reserved); // `term.Framed` takes the help line off
    const printed = try buildOf(&arena, &.{}, .{ .print = true, .border = .none, .height = 5 });
    try testing.expectEqual(0, printed.columns.len);
    try testing.expect(!printed.selectable and printed.border == null and printed.height == null);
}

test "the styles: the theme's, with the flags over them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const records = [_][]const []const u8{&.{"a"}};
    const table = try buildOf(&arena, &records, .{
        .header_style = .{ .foreground = .{ .indexed = 99 } },
        .cell_style = .{ .italic = true },
    });
    try testing.expectEqual(tui.Color{ .indexed = 99 }, table.styles.header.fg);
    try testing.expect(table.styles.header.bold and table.styles.cell.italic);
    try testing.expectEqual(cli.Theme.default.accent.fg, table.styles.selected.fg);
    try testing.expect(table.styles.selected.bold);
    try testing.expectEqual(cli.Theme.default.note, table.styles.border);
}

test "choosing a row: the help line with the count, and --return-column" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const records = try parse(&arena, "n,v\nx,1\ny,2\n", .{});
    const flags: Flags = .{ .border = .ascii };
    const model = framed(testing.allocator, try buildOf(&arena, records, flags), flags);
    var d: tui.testing.Driver(term.Framed(Table)) = try .init(testing.allocator, model, .{});
    defer d.deinit();
    try d.expectFrame("+---+---+\n| n | v |\n+---+---+\n| x | 1 |\n| y | 2 |\n+---+---+\n\n" ++
        "1/2 • ↑/↓ navigate • enter select • esc quit");
    try d.press("down");
    try d.expectFrame("+---+---+\n| n | v |\n+---+---+\n| x | 1 |\n| y | 2 |\n+---+---+\n\n" ++
        "2/2 • ↑/↓ navigate • enter select • esc quit");
    try d.press("enter");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeChosen(&out.writer, &d.model().inner, 0, ",");
    try writeChosen(&out.writer, &d.model().inner, 2, ",");
    try writeChosen(&out.writer, &d.model().inner, 3, ",");
    try testing.expectEqualStrings("y,2\n2\ny,2\n", out.written());
}

test "--hide-count, --no-show-help, and --height" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const records = try parse(&arena, "n\n1\n2\n3\n", .{});
    const counted: Flags = .{ .border = .none, .hide_count = true, .height = 3 };
    const model = framed(testing.allocator, try buildOf(&arena, records, counted), counted);
    var d: tui.testing.Driver(term.Framed(Table)) = try .init(testing.allocator, model, .{});
    defer d.deinit();
    try d.expectFrame("n\n1\n2\n\n↑/↓ navigate • enter select • esc quit");
    const bare: Flags = .{ .border = .none, .show_help = false };
    const plain = framed(testing.allocator, try buildOf(&arena, records, bare), bare);
    var e: tui.testing.Driver(term.Framed(Table)) = try .init(testing.allocator, plain, .{});
    defer e.deinit();
    try e.expectFrame("n\n1\n2\n3");
}

test "a narrow terminal: the rows fit its height, the help line with the count its width" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const records = try parse(&arena, "n\n1\n2\n3\n", .{});
    const flags: Flags = .{ .border = .none };
    const model = framed(testing.allocator, try buildOf(&arena, records, flags), flags);
    var d: tui.testing.Driver(term.Framed(Table)) = try .init(testing.allocator, model, .{
        .program = .{ .size = .{ .width = 20, .height = 5 } },
    });
    defer d.deinit();
    // Five rows: the header, two of the three, and the help line under a blank one.
    try d.expectFrame("n\n1\n2\n\n1/3 • ↑/↓ navigate …");
}
