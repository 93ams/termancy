//! A program with one of the larger parts of the libraries in it, for `zig build budget`: what
//! that part adds to a program is this one's size less that of `none`.

const std = @import("std");
const sys = @import("sys");
const term = @import("term");
const feature = @import("feature");

const Feature = enum { none, http, web, ssh_client, ssh_server, grpc, grpc_tls, mcp_client, markdown, highlight };

/// The part's ways in. Never called: that the program keeps their addresses links all of it.
const entries: []const *const anyopaque = switch (@field(Feature, feature.name)) {
    .none => &.{},
    .http => &.{&sys.http.Client.fetch},
    .web => &.{&sys.web.Server.serve},
    .ssh_client => &.{&sys.ssh.Client.connect},
    .ssh_server => &.{&sys.ssh.Server.serve},
    .grpc => &.{&sys.grpc.Client.unary},
    .grpc_tls => &.{ &sys.grpc.Client.unary, &sys.grpc.tls },
    .mcp_client => &.{&sys.mcp.Client.connect},
    .markdown => &.{&term.markdown.render},
    .highlight => &.{ &term.highlight.write, &term.highlight.language },
};

pub fn main() void {
    std.mem.doNotOptimizeAway(entries.ptr);
}
