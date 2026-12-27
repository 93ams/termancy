# `sys`: gRPC

`sys.grpc` calls servers that speak native gRPC, and `sys.protobuf` reads and writes their
messages. [`termancy cli generate --protocol grpc`](../termancy.md#a-program-from-a-web-api) writes
the commands and the schema from `.proto` files; by hand:

```zig
var channel: sys.grpc.Channel = .{
    .gpa = ctx.gpa,
    .io = ctx.io,
    .url = "https://api.example.com",
    .tls = &sys.grpc.tls, // leave it out for http://127.0.0.1:50051
};
defer channel.deinit();
var client: sys.grpc.Client = .{ .channel = &channel, .auth = &.{.{ .token = token }} };
const answer = client.unary(ctx.arena, .{ .path = "/shop.v1.Shop/GetItem" }, message) catch |err|
    return if (client.failure) |failure| ctx.fail("{f}", .{failure}) else err;
```

- **`grpc.Client`**:
  - `unary`, and `open` for a stream either way: `Call.send`, `receive`, `finish`, `close`, which
    cancels. Metadata, `-bin` included
  - deadlines, which the server is told
  - `failure` with the status, its message, and its details. Credentials as `http.Client` has them:
    never over plain http except to this machine, and never in `trace`. Retries what the server
    says it did not process, and `UNAVAILABLE` of a request that is `.repeatable`. Messages of 4
    MiB at most (`max_message`)
  - `.compression = &sys.grpc.gzip` for gzip. One task at a time, each with its own copy of the
    client: they share the channel. Of a call, one task may send while another receives
- **`grpc.Channel`**: the connection, which is made when needed, shared by all calls, and replaced
  when lost; `io` may be a `sys.Proxy`'s, `ca_file` has other authorities than the system's, and
  `cert_file` and `key_file` the certificate that a server may ask for (mutual TLS, over TLS 1.3)
- **`grpc.tls`**: HTTP/2 over TLS: Zig's TLS client, and its checks of certificates, taught to ask
  for HTTP/2, to refuse a server that does not agree, and to go on when a server asks for new keys,
  as some do of long connections. Zig's limits are its limits: servers are known by name and not by
  address, and TLS 1.2 only with RSA certificates
- **`protobuf.Codec`**: `decode` and `encode` between a message's bytes and its JSON (as
  `std.json.Value`), by a `Schema`, which is data: proto2, proto3, and editions, with the
  well-known types. Fields that the schema does not have are left out; extensions are not supported
- **`http2`**: what `grpc` stands on: a client's side of a connection, without server push and
  priorities, and with limits on all that a server can send

Not there: server reflection, load balancing and service configuration, and gRPC-Web. An app
that names none of these has no byte of them; one that calls a method has about 100 KB of
gRPC, 85 KB of `protobuf`, and 300 KB of TLS (`ReleaseSmall`, x86-64 Linux).
