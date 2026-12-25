//! The HTTP proxy termancy's own requests go through: `HTTPS_PROXY`, `HTTP_PROXY`,
//! `ALL_PROXY`, and `NO_PROXY`, as curl reads them (`sys.Proxy`).

const cli = @import("cli");
const sys = @import("sys");

/// Reads the variables into `proxy`; one that cannot be used fails the command, rather than
/// have it go around the proxy.
pub fn init(ctx: *cli.Context, proxy: *sys.Proxy) !void {
    proxy.init(ctx.gpa, ctx.io, ctx.environ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail("{s}", .{proxy.failure().?}),
    };
}

/// After a failed request: says so when it was the proxy's doing.
pub fn explain(ctx: *cli.Context, proxy: *sys.Proxy) void {
    if (proxy.failure()) |why| ctx.warn("{s}", .{why});
}
