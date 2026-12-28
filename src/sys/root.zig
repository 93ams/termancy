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
/// Experimental: see docs/stability.md.
pub const listen = system.listen;
/// Experimental: see docs/stability.md.
pub const listenEverywhere = system.listenEverywhere;
pub const env = system.env;
/// Somebody else's text, made fit for a terminal (`term.plain`).
/// Experimental: see docs/stability.md.
pub const plain = @import("plain");
/// Experimental: see docs/stability.md.
pub const process = system.process;
pub const signal = system.signal;
/// Experimental: see docs/stability.md.
pub const files = system.files;
/// Experimental: see docs/stability.md.
pub const Cache = system.Cache;
/// Experimental: see docs/stability.md.
pub const daemon = system.daemon;
/// Experimental: see docs/stability.md.
pub const service = system.service;
/// Experimental: see docs/stability.md.
pub const proctitle = system.proctitle;
/// Experimental: see docs/stability.md.
pub const dynlib = system.dynlib;
pub const timezone = system.timezone;
/// Experimental: see docs/stability.md.
pub const event = system.event;
/// Experimental: see docs/stability.md.
pub const retry = system.retry;
/// Experimental: see docs/stability.md.
pub const walk = system.walk;
/// Experimental: see docs/stability.md.
pub const gitignore = system.gitignore;
/// Waiting until files change: inotify, kqueue, Windows change notifications, or polling.
/// Experimental: see docs/stability.md.
pub const watch = @import("watch");

/// Secure memory, path sandboxing, OAuth, WebAuthn.
pub const security = @import("security/root.zig");
pub const secure = security.secure;
pub const sandbox = security.sandbox;
pub const oauth = security.oauth;
/// Experimental: see docs/stability.md.
pub const login = security.login;
/// Experimental: see docs/stability.md.
pub const webauthn = security.webauthn;
/// Experimental: see docs/stability.md.
pub const ctap = security.ctap;
/// Experimental: see docs/stability.md.
pub const windows_hello = security.windows_hello;
/// Experimental: see docs/stability.md.
pub const mnemonic = security.mnemonic;

/// SSH keys, signatures, and a server for terminal programs.
/// Experimental: see docs/stability.md.
pub const ssh = @import("ssh/root.zig");

/// A terminal in the browser: a page and a WebSocket server for terminal programs.
/// Experimental: see docs/stability.md.
pub const web = @import("web/root.zig");
/// TLS 1.3 for servers, and the certificate one shows (see `tls.https`).
/// Experimental: see docs/stability.md.
pub const tls = @import("tls/root.zig");

/// A client for web APIs: credentials, JSON, retries, pages, server-sent events.
/// Experimental: see docs/stability.md.
pub const http = @import("http/root.zig");

/// HTTP/2 from the client's side, as far as gRPC needs it.
/// Experimental: see docs/stability.md.
pub const http2 = @import("http2/root.zig");

/// A client for gRPC services: credentials, deadlines, streams both ways.
/// Experimental: see docs/stability.md.
pub const grpc = @import("grpc/root.zig");

/// Messages between protobuf's binary form and its JSON.
/// Experimental: see docs/stability.md.
pub const protobuf = @import("protobuf/root.zig");

/// The Model Context Protocol over HTTP, for the tools of `cli.mcp`.
/// Experimental: see docs/stability.md.
pub const mcp = @import("mcp/root.zig");

/// Logging, crash reports, phase timing, trace context, opt-in telemetry.
pub const observability = @import("observability/root.zig");
pub const log = observability.log;
/// Experimental: see docs/stability.md.
pub const RotatingFile = observability.RotatingFile;
/// Experimental: see docs/stability.md.
pub const crash = observability.crash;
/// Experimental: see docs/stability.md.
pub const profiler = observability.profiler;
/// Experimental: see docs/stability.md.
pub const trace = observability.trace;
/// Experimental: see docs/stability.md.
pub const otlp = observability.otlp;
/// Experimental: see docs/stability.md.
pub const telemetry = observability.telemetry;

/// Semantic versions, self-update, package manifests.
pub const distribution = @import("distribution/root.zig");
pub const Version = distribution.Version;
pub const update = distribution.update;
/// Experimental: see docs/stability.md.
pub const delta = distribution.delta;
/// Experimental: see docs/stability.md.
pub const manifests = distribution.manifests;
/// Experimental: see docs/stability.md.
pub const packages = distribution.packages;
/// Experimental: see docs/stability.md.
pub const package_owner = distribution.package_owner;
/// Experimental: see docs/stability.md.
pub const sbom = distribution.sbom;
/// Experimental: see docs/stability.md.
pub const remote = distribution.remote;
/// `download(client, url, dir, sub_path, options)`: see `distribution.download`.
/// Experimental: see docs/stability.md.
pub const download = distribution.download.download;
/// Experimental: see docs/stability.md.
pub const update_notice = distribution.update_notice;
/// Experimental: see docs/stability.md.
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
