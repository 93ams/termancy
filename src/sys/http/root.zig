//! `sys/http` - a client for programs that are front ends to a web API.
//!
//! | name | |
//! |---|---|
//! | `Client` | base URL, credentials, JSON, retries, pages, streams, server-sent events |
//! | `path`, `expand`, `query`, `joined` | the parts of a URL, escaped |
//! | `Body` | JSON, a form, any bytes; a file or a stream, sent without being held in memory |
//! | `Response`, `Failure` | an answer, its links and rate limit; what went wrong |
//! | `Revalidation` | answers kept in a `sys.Cache` and asked for again conditionally |
//! | `Trace` | requests and answers shown without their secrets |
//! | `sse` | the parser of server-sent events alone |
//!
//! Only the calls of `Client` touch the network.

const std = @import("std");

pub const Client = @import("Client.zig");
pub const url = @import("url.zig");
pub const path = url.path;
pub const expand = url.expand;
pub const query = url.query;
pub const joined = url.joined;
pub const Param = url.Param;
pub const Body = @import("Body.zig");
pub const Response = @import("Response.zig");
pub const Failure = Response.Failure;
pub const Revalidation = @import("Revalidation.zig");
pub const Trace = @import("Trace.zig");
pub const sse = @import("sse.zig");

test {
    // `refAllDecls` is shallow, so every file is named here; a file missing from this list
    // would have its tests silently skipped.
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Client);
    std.testing.refAllDecls(url);
    std.testing.refAllDecls(Body);
    std.testing.refAllDecls(Response);
    std.testing.refAllDecls(Revalidation);
    std.testing.refAllDecls(Trace);
    std.testing.refAllDecls(sse);
    _ = @import("redact.zig");
    _ = @import("tests.zig");
}
