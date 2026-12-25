//! Must not compile: choosing the fields of a row that writes its own JSON.

const cli = @import("cli");

const Row = struct {
    name: []const u8,

    pub fn jsonStringify(row: Row, json: anytype) !void {
        try json.write(row.name);
    }
};

fn run(_: *cli.Context) !void {}

const bad = cli.command(.{ .name = "app", .output = true, .columns = Row, .run = run });

comptime {
    _ = bad;
}
