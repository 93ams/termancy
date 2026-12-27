# Zig issues found while building termancy

Fifteen problems in Zig 0.17.0's standard library: eight met while making termancy run on
Windows (issues 1 to 6, 13, and 14), two found by fuzzing (7 and 12), four (8 to 11) in
`std.http.Client`, and one (15) in the TLS client, on every platform. They are kept to say why termancy works around them, and when a workaround can go.

**Do not file these with Zig, as they are or reworded.** They were found and written with an AI
assistant, and Zig's [rules](https://ziglang.org/code-of-conduct/) allow neither on its
[tracker](https://codeberg.org/ziglang/zig/issues). Others have reported issues 7 and 10, and
part of issue 8.

All of them were reproduced on 2026-10-17 (issue 6 on 2026-10-18, issues 7 to
10 on 2026-12-25 and issues 11 and 12 on 2026-12-26, on Linux, and issues 13 to 15 on 2026-12-27) with:

- Zig 0.17.0 (release), `x86_64-windows`, Debug
- Windows 11 Pro 25H2 (build 26200)
- `std.Io.Threaded`, the `Io` that `std.process.Init` provides

The Linux comparisons use the same Zig 0.17.0 on `x86_64-linux` (WSL 2). Line numbers refer
to `lib/std/Io/Threaded.zig` in the 0.17.0 release.

| # | Title | Upstream | Severity |
|---|---|---|---|
| 1 | `Io.Batch` is corrupted when `awaitConcurrent` returns `ConcurrencyUnavailable` on Windows | not reported | panic in safe modes; illegal behaviour in `ReleaseFast` |
| 2 | Reading a socket after its own `shutdown` returns `error.Unexpected` on Windows | related: [#31956](https://codeberg.org/ziglang/zig/issues/31956) | wrong error, stack trace in Debug |
| 3 | Writing to a reset connection returns `error.Unexpected` on Windows | related: [#31956](https://codeberg.org/ziglang/zig/issues/31956) | wrong error, stack trace in Debug |
| 4 | `Stream.shutdown` does not wake a read blocked on the same socket on Windows | not reported | hang |
| 5 | `Dir.setTimestamps` panics on Windows | not reported | panic |
| 6 | `Dir.rename` cannot move a running executable on Windows | not reported | wrong error, after 5 s of retries |
| 7 | `parseCharLiteral` reads past a literal cut inside a UTF-8 sequence | already open: [#38044](https://codeberg.org/ziglang/zig/issues/38044) | panic in safe modes; out-of-bounds read in `ReleaseFast` |
| 8 | `std.http.Client` sends https requests to a proxy unencrypted | related: [#35294](https://codeberg.org/ziglang/zig/issues/35294) | requests and credentials in the clear |
| 9 | `std.http.Client` panics when redirected from http to https | not reported | panic in safe modes; illegal behaviour in `ReleaseFast` |
| 10 | `std.http.Client` never sends `privileged_headers` | already open: [#37024](https://codeberg.org/ziglang/zig/issues/37024) | requests without their credentials |
| 11 | `std.http.Client` waits for the body of a 204 or 304, which has none | not searched for | hang until the server closes the connection |
| 12 | `std.http` panics on a head that ends in `\r\n\n\r\n` | not searched for | panic in safe modes; illegal behaviour in `ReleaseFast` |
| 13 | `process.spawn` with `.stdout = .{ .file = f }` fails on Windows unless `f` is on a disk | not searched for | wrong error; nothing starts |
| 14 | `IpAddress.listen` shares a port that is in use on Windows | not searched for | two servers on one port, with no error |
| 15 | The TLS client loses its place when a handshake message goes on in another record | not searched for | hang, or a failed handshake |

Searched for duplicates on 2026-10-17 (issues 8 to 10 on 2026-12-25). Related but different:
[#36190](https://codeberg.org/ziglang/zig/issues/36190) (another `awaitConcurrent`
bookkeeping bug, on the net receive fast path),
[#36047](https://codeberg.org/ziglang/zig/issues/36047) (`ConcurrencyUnavailable` for UDP
receive with a timeout, whose obvious workaround runs into issue 1), and
[#36632](https://codeberg.org/ziglang/zig/issues/36632) (closed; mapped `REMOTE_DISCONNECT`
and `IO_TIMEOUT` in the same functions as issues 2 and 3).

---

## 1. `Io.Batch` is corrupted when `awaitConcurrent` returns `ConcurrencyUnavailable` on Windows

**Labels:** bug, lib/std, os-windows

### Description

On Windows, `Io.Batch.awaitConcurrent` returns `error.ConcurrencyUnavailable` when an
operation cannot be waited on concurrently, for example a read from a synchronous handle
such as a console. Before it returns, it has already drained that operation out of the
batch in a way that leaves the batch's lists inconsistent. The documented fallback, calling
`awaitAsync` on the same batch, then reads a storage slot as the wrong union field and
panics.

### Steps to reproduce

1. Save as `batch.zig`:

   ```zig
   const std = @import("std");

   pub fn main(init: std.process.Init) !void {
       const io = init.io;
       var buffer: [16]u8 = undefined;
       var data = [1][]u8{&buffer};
       var storage: [1]std.Io.Operation.Storage = undefined;
       var batch: std.Io.Batch = .init(&storage);
       defer batch.cancel(io);
       batch.addAt(0, .{ .file_read_streaming = .{ .file = .stdin(), .data = &data } });
       const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } };
       batch.awaitConcurrent(io, timeout) catch |err| switch (err) {
           // Fall back to waiting without concurrency.
           error.ConcurrencyUnavailable => try batch.awaitAsync(io),
           else => |e| return e,
       };
   }
   ```

2. Build it with `zig build-exe batch.zig`, then run `batch.exe` in a console window
   (Windows Terminal or conhost), so that standard input is a synchronous console handle.

### Expected behaviour

`awaitConcurrent` returns `error.ConcurrencyUnavailable` and leaves the batch as it was, so
`awaitAsync` performs the read: the program waits for a line of input.

### Actual behaviour

```
thread 24960 panic: access of union field 'submission' while field 'unused' is active
error return context:
lib\std\Io\Threaded.zig:3138:38: in batchDrainSubmittedWindows
                    if (concurrency) return error.ConcurrencyUnavailable;
lib\std\Io\Threaded.zig:2763:9: in batchAwaitConcurrent
        try batchDrainSubmittedWindows(t, b, true);

stack trace:
lib\std\Io\Threaded.zig:3089:35: in batchDrainSubmittedWindows
        const submission = storage.submission;
lib\std\Io\Threaded.zig:2606:35: in batchAwaitAsync
        batchDrainSubmittedWindows(t, b, false) catch |err| switch (err) {
batch.zig:15:61: in main
        error.ConcurrencyUnavailable => try batch.awaitAsync(io),
```

### Cause

In `batchDrainSubmittedWindows` (line 3084), each submitted operation goes through these
steps in order:

1. Its storage slot is overwritten from `.submission` to `.pending` and appended to the
   pending list.
2. An `errdefer` is registered that completes the operation as `CANCELLED` through
   `batchApc`, which moves the slot to the **unused** list.
3. Only then does the operation's branch check `if (concurrency) return
   error.ConcurrencyUnavailable` (lines 3138, 3194, 3249, 3280, 3287, 3294, 3304).

On that return, the step-2 `errdefer` puts the slot on the unused list. Then the outer
`errdefer b.submitted.head = index` points the submitted list back at the **same slot**. The
slot is now on two lists. The next drain reads `storage.submission` from a slot that holds
`.unused`. The operation the caller added is also lost: it is neither performed nor
reported.

### Impact

- It affects every operation kind that can return `ConcurrencyUnavailable` on Windows:
  `file_read_streaming` and `file_write_streaming` on synchronous handles,
  `device_io_control`, and all four net operations.
- The fallback the error invites, `awaitAsync`, panics in Debug and ReleaseSafe and is
  illegal behaviour in ReleaseFast. The workaround suggested in
  [#36047](https://codeberg.org/ziglang/zig/issues/36047) runs into this.
- Even code that never retries the batch loses the operation silently.
- Any portable code that reads console input through a batch with a timeout is affected.
  termancy works around it on Windows by waiting on the console handle itself instead of
  through `Io.Batch`.

### Suggested fix

Decide whether the operation can run concurrently **before** converting its slot to
`.pending`. Alternatively, on `ConcurrencyUnavailable` restore the slot to `.submission`,
take it off the pending list, and skip the cancelling `errdefer`. Either way the batch is
left exactly as the caller built it.

---

## 2. Reading a socket after its own `shutdown` returns `error.Unexpected` on Windows

**Filing:** as a comment on [#31956](https://codeberg.org/ziglang/zig/issues/31956)
("std.Io.Threaded on Windows leaves several common NTSTATUS values unmapped in socket
paths"), which does not list this status.

### Description

When a program calls `Stream.shutdown(io, .both)` or `.recv` and then reads from the same
stream, `netReadWindows` gets `STATUS_PIPE_DISCONNECTED` (`0xC00000B0`). It is not mapped,
so it reaches `windows.unexpectedStatus` and comes back as `error.Unexpected`, with a stack
trace in Debug. On Linux the same read returns end of stream.

### Steps to reproduce

1. Save as `net_read_after.zig`:

   ```zig
   const std = @import("std");
   const net = std.Io.net;

   pub fn main(init: std.process.Init) !void {
       const io = init.io;
       const loopback: net.IpAddress = try .parseIp4("127.0.0.1", 0);
       var server = try loopback.listen(io, .{});
       defer server.deinit(io);
       const client = try server.socket.address.connect(io, .{ .mode = .stream });
       defer client.close(io);
       const conn = try server.accept(io);
       defer conn.close(io);

       try conn.shutdown(io, .both); // `.recv` behaves the same
       var buffer: [64]u8 = undefined;
       var reader = conn.reader(io, &buffer);
       _ = reader.interface.takeByte() catch {};
       std.debug.print("read error: {any}\n", .{reader.err});
   }
   ```

2. Run it with `zig run net_read_after.zig`.

### Expected behaviour

`read error: null`: the reader reports end of stream, as it does on Linux.

### Actual behaviour

```
error.Unexpected NTSTATUS=0xc00000b0 (PIPE_DISCONNECTED)
lib\std\Io\Threaded.zig:13014:57: in netReadWindows
        else => |status| return windows.unexpectedStatus(status),
lib\std\Io\Threaded.zig:12889:61: in netRead
...
read error: error.Unexpected
```

A read after the **peer** closes is fine on Windows (end of stream). Only the local
shutdown case fails.

### Impact

Shutting a connection down and then draining it is the normal way to end a session.
Callers that treat `error.Unexpected` as a real failure log an error for every connection
that closes cleanly. termancy's SSH transport has to treat this one `Unexpected` as a hang-up on
Windows.

### Suggested fix

In `netReadWindows`, map `.PIPE_DISCONNECTED` to a return of `0` (end of stream), matching
`recv` after `SHUT_RD` on POSIX.

---

## 3. Writing to a reset connection returns `error.Unexpected` on Windows

**Filing:** as a comment on [#31956](https://codeberg.org/ziglang/zig/issues/31956), which
lists `LOCAL_DISCONNECT` for `netReadWindows` but not for `netWriteWindows`.

### Description

After the peer resets a TCP connection, a write on it fails in `netWriteWindows` with
`STATUS_LOCAL_DISCONNECT` (`0xC000013B`). It is not mapped, so the writer reports
`error.Unexpected`, with a stack trace in Debug, instead of `error.ConnectionResetByPeer`.

### Steps to reproduce

1. Save as `net_write_reset.zig`:

   ```zig
   const std = @import("std");
   const net = std.Io.net;

   pub fn main(init: std.process.Init) !void {
       const io = init.io;
       const loopback: net.IpAddress = try .parseIp4("127.0.0.1", 0);
       var server = try loopback.listen(io, .{});
       defer server.deinit(io);
       const client = try server.socket.address.connect(io, .{ .mode = .stream });
       const conn = try server.accept(io);
       defer conn.close(io);

       // The client sends bytes the server never reads, then closes; the server's
       // writes after that meet a reset connection.
       var client_buffer: [64]u8 = undefined;
       var client_writer = client.writer(io, &client_buffer);
       try client_writer.interface.writeAll("unread");
       try client_writer.interface.flush();
       try io.sleep(.fromMilliseconds(100), .awake);
       client.close(io);
       try io.sleep(.fromMilliseconds(200), .awake);

       var buffer: [64]u8 = undefined;
       var writer = conn.writer(io, &buffer);
       for (0..3) |_| {
           writer.interface.writeAll("hello") catch {};
           writer.interface.flush() catch {};
           if (writer.err != null) break;
       }
       std.debug.print("write error: {any}\n", .{writer.err});
   }
   ```

2. Run it with `zig run net_write_reset.zig`.

### Expected behaviour

`write error: error.ConnectionResetByPeer`.

### Actual behaviour

```
error.Unexpected NTSTATUS=0xc000013b (LOCAL_DISCONNECT)
lib\std\Io\Threaded.zig:13528:57: in netWriteWindows
        else => |status| return windows.unexpectedStatus(status),
lib\std\Io\Threaded.zig:2593:32: in operate
lib\std\Io\net.zig:1444:38: in drain
...
write error: error.Unexpected
```

### Impact

Any server that writes to clients which disconnect abruptly (closed browser tabs, killed
SSH clients) gets `error.Unexpected` and a stack trace instead of an error it can handle.

### Suggested fix

In `netWriteWindows`, map `.LOCAL_DISCONNECT` to `error.ConnectionResetByPeer`, next to
`.CONNECTION_RESET` and `.REMOTE_DISCONNECT` (line 13526). The same mapping is already
proposed for reads in #31956.

**Possibly related:** `netAcceptWindows` and `netShutdownWindows` send every status except
`INSUFFICIENT_RESOURCES` to `unexpectedStatus`. Once, in termancy's tests, a
`CONNECTION_RESET` stack trace appeared from one of these paths. It could not be reproduced
on purpose, so it is only mentioned here.

---

## 4. `Stream.shutdown` does not wake a read blocked on the same socket on Windows

**Labels:** bug, lib/std, os-windows

### Description

One task is blocked reading a stream, and another task calls `shutdown(io, .both)` on that
stream. On Linux the blocked read returns end of stream at once. On Windows the read stays
blocked indefinitely.

### Steps to reproduce

1. Save as `net_read_shutdown.zig`:

   ```zig
   const std = @import("std");
   const net = std.Io.net;

   pub fn main(init: std.process.Init) !void {
       const io = init.io;
       const loopback: net.IpAddress = try .parseIp4("127.0.0.1", 0);
       var server = try loopback.listen(io, .{});
       defer server.deinit(io);
       const client = try server.socket.address.connect(io, .{ .mode = .stream });
       defer client.close(io);
       const conn = try server.accept(io);
       defer conn.close(io);

       // Block a read on `conn`, then shut `conn` down from this task.
       var reading = try io.concurrent(read, .{ io, conn });
       try io.sleep(.fromMilliseconds(200), .awake);
       try conn.shutdown(io, .both);
       std.debug.print("read error: {any}\n", .{reading.await(io)});
   }

   fn read(io: std.Io, stream: net.Stream) ?net.Stream.Reader.Error {
       var buffer: [64]u8 = undefined;
       var reader = stream.reader(io, &buffer);
       _ = reader.interface.takeByte() catch {};
       return reader.err;
   }
   ```

2. Run it with `zig run net_read_shutdown.zig`.

### Expected behaviour

`read error: null`, printed right after the 200 ms sleep, as on Linux.

### Actual behaviour

Nothing is printed. The program does not finish (killed after 20 s).

### Cause (likely)

`netShutdownWindows` issues `IOCTL_AFD_PARTIAL_DISCONNECT`. AFD does not complete a receive
that is already pending when the receive side is disconnected locally. Only new receives
fail (see issue 2).

### Impact

`shutdown` is the usual way to stop a reader task portably: a server shutting down, or a
connection handler giving up on an unresponsive peer. On Windows that task never ends, and
whoever awaits it hangs. termancy's web server uses `shutdown` this way to stop a WebSocket
reader whose browser never answers the close frame, and on Windows that reader stays
blocked.

### Suggested fix

In `netShutdownWindows`, when the receive side is shut down, cancel receives pending on the
handle (`NtCancelIoFileEx`) and complete them as end of stream. Otherwise, document that on
Windows `shutdown` does not interrupt a pending read and callers must cancel it.

---

## 5. `Dir.setTimestamps` panics on Windows

**Labels:** bug, lib/std, os-windows

### Description

`Dir.setTimestamps` and `Dir.setTimestampsNow` hit `@panic("TODO implement dirSetTimestamps
windows")` (line 9307). `File.setTimestamps` works on Windows.

### Steps to reproduce

1. Save as `dir_set_timestamps.zig`:

   ```zig
   const std = @import("std");

   pub fn main(init: std.process.Init) !void {
       const io = init.io;
       const cwd = std.Io.Dir.cwd();
       try cwd.writeFile(io, .{ .sub_path = "stamped.txt", .data = "x" });
       defer cwd.deleteFile(io, "stamped.txt") catch {};
       try cwd.setTimestampsNow(io, "stamped.txt", .{});
       std.debug.print("ok\n", .{});
   }
   ```

2. Run it with `zig run dir_set_timestamps.zig`.

### Expected behaviour

`ok`.

### Actual behaviour

```
thread 6124 panic: TODO implement dirSetTimestamps windows
lib\std\Io\Threaded.zig:9307:9: in dirSetTimestamps
lib\std\Io\Dir.zig:2039:38: in setTimestampsNow
dir_set_timestamps.zig:9:29: in main
```

### Impact

Portable code (archive extraction, build tools, tests that age files) crashes on Windows,
and the panic cannot be caught. termancy's tests open the file and use `File.setTimestamps`
instead.

### Suggested fix

Open `sub_path` relative to `dir` with `FILE_WRITE_ATTRIBUTES`, using
`FILE_OPEN_REPARSE_POINT` when `follow_symlinks` is false. Then reuse the
`fileSetTimestamps` Windows path and close the handle.

---

## 6. `Dir.rename` cannot move a running executable on Windows

**Labels:** bug, lib/std, os-windows

### Description

Windows lets a program rename an executable while it runs (`MoveFileExW` does it), which
is how a self-updating program moves its old image aside. `Dir.rename` fails instead with
`error.FileBusy`, and only after about five seconds of retries.

### Steps to reproduce

1. Save as `rename_running.zig`:

   ```zig
   const std = @import("std");

   pub fn main(init: std.process.Init) !void {
       const io = init.io;
       var self_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
       const self = self_buffer[0..try std.process.executablePath(io, &self_buffer)];
       var old_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
       const old = try std.fmt.bufPrint(&old_buffer, "{s}.old", .{self});
       try std.Io.Dir.cwd().rename(self, .cwd(), old, io);
       std.debug.print("renamed the running executable\n", .{});
   }
   ```

2. Build it with `zig build-exe rename_running.zig`, then run `rename_running.exe`.

### Expected behaviour

`renamed the running executable`, and `rename_running.exe.old` beside it, as on Linux.

### Actual behaviour

After about 5.4 seconds:

```
error: FileBusy
lib\std\Io\Threaded.zig:19906:68: in OpenFile
                if (max_windows_kernel_bug_retries - attempt == 0) return error.FileBusy;
```

### Cause

`dirRenameWindowsInner` (line 7652) opens the source with `GENERIC_WRITE` as well as
`DELETE`. Windows never grants write access to a file mapped as a running image, so
`NtCreateFile` returns `SHARING_VIOLATION`. `OpenFile` then treats that as the kernel bug
its comment describes and retries with growing sleeps before giving up. The rename itself
(`FileRenameInformation`) needs only `DELETE` access, which a running image allows.

### Impact

A self-updater cannot replace its own executable on Windows through `std.Io`: the usual
approach, moving the running image aside and putting the new file in its place, fails at
the first step. termancy's `update` works around it by calling `MoveFileExW`.

### Suggested fix

Open the source with `DELETE | SYNCHRONIZE` only, as `MoveFileExW` does. If something else
needs `GENERIC_WRITE`, ask for it only when that operation does.

---

## 7. `parseCharLiteral` reads past a literal cut inside a UTF-8 sequence

**Labels:** bug, lib/std, zon

### Description

`std.zig.string_literal.parseCharLiteral` takes the length of a character from its first
byte and slices that many bytes without checking that the literal has them. `ZonGen` calls it
for ZON read at run time, so a damaged or hostile file stops the program. Reported as
[#38044](https://codeberg.org/ziglang/zig/issues/38044), open on 2026-12-25; Zig's `master`
had the same code that day.

### Steps to reproduce

```zig
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const tree = try std.zig.Ast.parse(arena, "'\xdf'", .{ .mode = .zon });
    _ = try std.zig.ZonGen.generate(arena, tree, .{});
}
```

### Expected behaviour

A compile error in the `Zoir`: an invalid Unicode codepoint.

### Actual behaviour

```
panic: index out of bounds: index 2, len 1
lib/std/zig/string_literal.zig:139:51: in parseCharLiteral
lib/std/zig/ZonGen.zig:729:37: in charLiteral
```

### Suggested fix

After computing `n`, fail with `.invalid_unicode_codepoint` when `inner.len < n`.

termancy refuses such a literal before the parser sees it (`src/cfg/zon.zig`,
`src/tui/state.zig`).

---

## 8. `std.http.Client` sends https requests to a proxy unencrypted

**Labels:** bug, lib/std, http, security

### Description

With `https_proxy` set (by hand, or by `initDefaultProxies` from `HTTPS_PROXY`),
`Client.connect` gets several things wrong, two of which send what the caller asked to be
encrypted in the clear:

1. `connectProxied` makes the connection with the proxy's own protocol and returns it as it
   is once the proxy has answered `CONNECT` with 200. For an `http://` proxy it is a plain
   connection, and the https request goes into the tunnel without TLS. Reported as
   [#35294](https://codeberg.org/ziglang/zig/issues/35294) (open on 2026-12-25; `master` had
   the same code that day).
2. When the proxy refuses `CONNECT`, `connect` falls back to forwarding: it sends
   `GET https://host/path` with every header to the proxy, in the clear.
3. `CONNECT` carries no `Proxy-Authorization`, so a proxy that wants credentials always
   refuses, which leads to 2.
4. A proxy without a scheme (`proxy.example.com:3128`, which curl accepts) or with one other
   than `http` and `https` (`socks5://`) is ignored without an error, and the request goes
   out directly; `127.0.0.1:3128` is `error.UriMissingHost`.
5. `NO_PROXY` is not read.

### Steps to reproduce

Run any server that prints what it reads and answers `HTTP/1.1 200 OK\r\n\r\n` to a
`CONNECT` (or 403, for the second case) as `HTTPS_PROXY=http://user:pw@127.0.0.1:<port>`, and:

```zig
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    var client: std.http.Client = .{ .allocator = init.gpa, .io = init.io };
    defer client.deinit();
    try client.initDefaultProxies(init.arena.allocator(), init.environ_map);
    _ = try client.fetch(.{
        .location = .{ .url = "https://a.test/secret" },
        .headers = .{ .authorization = .{ .override = "Bearer TOKEN" } },
    });
}
```

### Expected behaviour

A TLS handshake inside the tunnel, and an error when there is no tunnel.

### Actual behaviour

What the proxy reads after its 200:

```
GET /secret HTTP/1.1
host: a.test
authorization: Bearer TOKEN
```

and after a 403, on a second connection:

```
GET https://a.test/secret HTTP/1.1
host: a.test
authorization: Bearer TOKEN
```

### Suggested fix

Create the `Tls` connection over the tunnel's stream for the target's protocol, return an
error rather than fall back when that protocol is TLS, and send `Proxy-Authorization` with
`CONNECT`.

termancy never sets the client's proxies. `sys.Proxy` (`src/sys/distribution/Proxy.zig`) gives
the client an `Io` that connects through the proxy, over which it does its own TLS.

---

## 9. `std.http.Client` panics when redirected from http to https

**Labels:** bug, lib/std, http

### Description

`Client.request` loads the certificate bundle and sets `client.now` when the URL is https.
`Request.redirect` connects to the new location without doing so, so a client whose first
https request is a redirect from http reaches `Connection.Tls.create` with `now` null. A
server decides whether that happens. `master` had the same code on 2026-12-25.
[#37616](https://codeberg.org/ziglang/zig/issues/37616), another null value in `fetch`, is in
`getReadError`.

### Steps to reproduce

Fetch an `http://` URL whose server answers `301` with a `Location` that is https, with a new
client: `try client.fetch(.{ .location = .{ .url = "http://..." } })`.

### Expected behaviour

The redirect is followed.

### Actual behaviour

```
panic: attempt to use null value
lib/std/http/Client.zig:352:51: in create
lib/std/http/Client.zig:1466:45: in connectTcpOptions
lib/std/http/Client.zig:1267:52: in redirect
```

### Suggested fix

Move the loading of the bundle from `request` to `connectTcpOptions`, for the TLS protocol.

termancy loads the certificates before a plain http request (`src/sys/distribution/download.zig`),
or follows redirects itself (`src/cfg/http.zig`).

---

## 10. `std.http.Client` never sends `privileged_headers`

**Labels:** bug, lib/std, http

`Request.sendHead` writes `extra_headers` only. `privileged_headers`, which `redirect` is
careful to clear when it leads to another domain, are never written, on the first request
either. Reported as [#37024](https://codeberg.org/ziglang/zig/issues/37024), open on
2026-12-25; `master` had the same code that day.

termancy sends such headers as `extra_headers` and follows redirects itself
(`src/cfg/http.zig`).

## 11. `std.http.Client` waits for the body of a 204 or 304, which has none

**Labels:** bug, lib/std, http

Such an answer ends with its headers, whatever they say (RFC 9112, section 6.3), and servers
send it without a `Content-Length`. std takes that to mean a body up to the end of the
connection: reading it, or `Request.deinit`, which reads what is left of one, waits until the
server closes the connection. Python's `http.server` with `protocol_version = "HTTP/1.1"`,
asked with `If-None-Match`, held `deinit` for 24 seconds; the answer itself had come at once. A 204 from
Go held it until the server's idle timeout.

termancy sets `request.reader.state = .ready` after the head of such an answer
(`src/sys/http/Client.zig`, `src/sys/distribution/download.zig`, `src/cfg/http.zig`).

## 12. `std.http` panics on a head that ends in `\r\n\n\r\n`

**Labels:** bug, security, lib/std, http

`http.HeadParser` takes `\r\n\n\r\n` for the end of a head (or not: it depends on how the bytes
fall into its blocks of 16), and `Request.Head.parse` and `Response.Head.parse` accept the
line that is a lone line feed. `http.HeaderIterator` looks for the empty line that ends the
headers, which is not there, and takes `.?` of null: a panic, or worse in a build without
safety. Whoever can connect to a server that calls `iterateHeaders` can stop it so, before any
authentication, and a server can stop its client.

Found by `zig build fuzz` (`requests to an MCP server`). To reproduce, send
`"GET / HTTP/1.1\r\nHost: ab\r\n\n\r\n"` to a server that iterates over the headers.

termancy refuses a head that does not end in `\r\n\r\n` before it iterates (`receiveHead` in
`src/sys/web/Server.zig`; `src/sys/http/Client.zig`, `src/sys/distribution/download.zig`,
`src/sys/observability/otlp.zig`, `src/cfg/http.zig`).

## 13. `process.spawn` with `.stdout = .{ .file = f }` fails on Windows unless `f` is on a disk

**Labels:** bug, lib/std, os-windows

`processSpawnWindows` opens the file again, by an empty name relative to its handle
(`OpenFile(&.{}, .{ .dir = file.handle, ... })`), to get a handle that the child inherits. A
pipe or a console cannot be opened that way: spawning fails with `error.NoDevice` for a pipe.
The same goes for `.stdin` and `.stderr`. `NtDuplicateObject` with `OBJ_INHERIT` would do for
all of them.

To reproduce, run a program that does this with its standard error a pipe:

```zig
var child = try std.process.spawn(io, .{
    .argv = &.{ "cmd.exe", "/c", "echo hi" },
    .stdout = .{ .file = .stderr() },
});
```

termancy sets the standard output that `.inherit` passes on instead (`src/cmd/trace.zig`).

## 14. `IpAddress.listen` shares a port that is in use on Windows

**Labels:** bug, security, lib/std, os-windows

Two sockets listen on one address and port, in one program or two, with `reuse_address` or
without, and neither gets `error.AddressInUse`. `bindSocketIpAfd` passes
`AFD.BIND_INFO.MODE.Passive`, which is 1; what Winsock passes for a plain `bind` is 0, and 1
is what it passes with `SO_REUSEADDR`. (3 is `SO_EXCLUSIVEADDRUSE`.) Winsock itself does see
the port as taken.

To reproduce, listen twice:

```zig
const any: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
var first = try any.listen(io, .{});
defer first.deinit(io);
var second = try first.socket.address.listen(io, .{}); // should fail
defer second.deinit(io);
```

termancy asks Winsock whether the port is taken before it listens
(`src/sys/system/listen.zig`).

## 15. The TLS client loses its place when a handshake message goes on in another record

**Labels:** bug, lib/std

`crypto.tls.Client.init` keeps what it has decrypted from `cleartext_fragment_start` on, and
decodes a slice that begins there. After each whole message it sets `cleartext_fragment_start =
ctd.idx`, which counts from the start of the slice and not of the buffer. That is the same the
first time only: when a record that began in the middle of a message has the end of one and the
start of another, the client goes back to bytes that it has read, and then waits for a message
that has come, or refuses it. RFC 8446, section 5.1, lets a server cut its messages where it
likes.

To reproduce, connect to a TLS 1.3 server that sends EncryptedExtensions, Certificate,
CertificateVerify, and Finished as one stream cut into records of 200 bytes.

`cleartext_fragment_end - (ctd.buf.len - ctd.idx)` is the place. termancy's copy of the client
has that (`src/sys/tls/Client.zig`); `sys.http`, which is on `std.http.Client`, does not.
