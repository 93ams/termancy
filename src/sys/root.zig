//! `sys` - the operating system, as a command-line program needs it, grouped by concern:
//! `system`, `security`, `observability`, `distribution`, `tls`, `http`, `http2`, `grpc`,
//! `protobuf`, `mcp`. Every file is also re-exported under a flat name (`sys.dirs`, `sys.log`, ...).
//!
//! The module imports only `std`, `watch`, the file watcher it shares with `cfg` and
//! `tui` (`sys.watch`), `proctree`, which it shares with `tui` (`sys.process.Tree`),
//! `replace`, which it shares with `cfg`, `cli`, and `tui` (`sys.files.replace`), `plain`
//! (`sys.plain`), and `walk`, which it shares with `cli` (`sys.walk`, `sys.gitignore`). Nothing
//! here starts a thread, opens a socket, or writes a file unless the caller calls a function
//! that says it does.

const std = @import("std");

/// Directories, processes, signals, files, daemons: the OS as a program uses it.
pub const system = @import("system/root.zig");
pub const dirs = system.dirs;
pub const exe = system.exe;
pub const listen = system.listen;
pub const listenEverywhere = system.listenEverywhere;
pub const env = system.env;
/// Somebody else's text, made fit for a terminal (`term.plain`).
pub const plain = @import("plain");
pub const process = system.process;
pub const signal = system.signal;
pub const files = system.files;
pub const Cache = system.Cache;
pub const daemon = system.daemon;
pub const service = system.service;
pub const proctitle = system.proctitle;
pub const dynlib = system.dynlib;
pub const timezone = system.timezone;
pub const event = system.event;
pub const retry = system.retry;
pub const walk = system.walk;
pub const gitignore = system.gitignore;
/// Waiting until files change: inotify, kqueue, Windows change notifications, or polling.
pub const watch = @import("watch");

/// Secure memory, path sandboxing, OAuth, WebAuthn.
pub const security = @import("security/root.zig");
pub const secure = security.secure;
pub const sandbox = security.sandbox;
pub const oauth = security.oauth;
pub const login = security.login;
pub const webauthn = security.webauthn;
pub const ctap = security.ctap;
pub const windows_hello = security.windows_hello;
pub const mnemonic = security.mnemonic;

/// SSH keys, signatures, and a server for terminal programs.
pub const ssh = @import("ssh/root.zig");

/// A terminal in the browser: a page and a WebSocket server for terminal programs.
pub const web = @import("web/root.zig");
/// TLS 1.3 for servers, and the certificate one shows (see `tls.https`).
pub const tls = @import("tls/root.zig");

/// A client for web APIs: credentials, JSON, retries, pages, server-sent events.
pub const http = @import("http/root.zig");

/// HTTP/2 from the client's side, as far as gRPC needs it.
pub const http2 = @import("http2/root.zig");

/// A client for gRPC services: credentials, deadlines, streams both ways.
pub const grpc = @import("grpc/root.zig");

/// Messages between protobuf's binary form and its JSON.
pub const protobuf = @import("protobuf/root.zig");

/// The Model Context Protocol over HTTP, for the tools of `cli.mcp`.
pub const mcp = @import("mcp/root.zig");

/// Logging, crash reports, phase timing, trace context, opt-in telemetry.
pub const observability = @import("observability/root.zig");
pub const log = observability.log;
pub const RotatingFile = observability.RotatingFile;
pub const crash = observability.crash;
pub const profiler = observability.profiler;
pub const trace = observability.trace;
pub const otlp = observability.otlp;
pub const telemetry = observability.telemetry;

/// Semantic versions, self-update, package manifests.
pub const distribution = @import("distribution/root.zig");
pub const Version = distribution.Version;
pub const update = distribution.update;
pub const delta = distribution.delta;
pub const manifests = distribution.manifests;
pub const packages = distribution.packages;
pub const package_owner = distribution.package_owner;
pub const sbom = distribution.sbom;
pub const remote = distribution.remote;
/// `download(client, url, dir, sub_path, options)`: see `distribution.download`.
pub const download = distribution.download.download;
pub const update_notice = distribution.update_notice;
pub const Proxy = distribution.Proxy;

test {
    // `refAllDecls` is shallow, so every file is named here; a file missing from this list
    // would have its tests silently skipped.
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(system);
    std.testing.refAllDecls(security);
    std.testing.refAllDecls(observability);
    std.testing.refAllDecls(distribution);
    std.testing.refAllDecls(ssh);
    std.testing.refAllDecls(web);
    std.testing.refAllDecls(http);
    std.testing.refAllDecls(http2);
    std.testing.refAllDecls(grpc);
    std.testing.refAllDecls(protobuf);
    std.testing.refAllDecls(tls);
    std.testing.refAllDecls(mcp);
    _ = @import("fuzz.zig");
}
