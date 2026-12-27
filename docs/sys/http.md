# `sys`: Web APIs

```zig
var api: sys.http.Client = .{ .client = &http, .base_url = "https://api.example.com/v1" };
const Shop = struct { name: []const u8 };
const shop = try api.json(Shop, arena, .{
    .path = try sys.http.path(arena, "/shops/{shop}", .{ .shop = id }),
    .query = try sys.http.query(arena, .{ .page = 2 }),
});
```

`sys.http` is for programs that are front ends to a web API
([cookbook](../cookbook.md#calling-a-web-api)); of it, only the calls of `Client` touch the
network.

- **`http.Client`**:
  - on your `std.http.Client`, which may go through a `sys.Proxy`: `json` (the answer as a Zig
    type), `send` (any 2xx answer), `fetch` (any answer), `pages` (`Link: rel="next"`), `open` (the
    body as it arrives, any bytes), `events` (server-sent events). Bearer tokens, renewed once on a
    401, basic, and keys in a header or the query
  - they stay with the scheme, host, and port of `base_url`, whatever it redirects to, and never go
    over plain http except to this machine. Retries of what is safe to repeat, honoring
    `Retry-After` and rate limit headers
  - a timeout per attempt, which a body or an answer that moves does not use up
  - `failure` says what went wrong, in the server's words and without a secret
- **`http.path`**, **`query`**, **`joined`**: `path(arena, "/shops/{shop}", .{ .shop = s })` and
  `query(arena, .{ .page = 2, .tag = tags })`, escaped; a value that would be another path (empty,
  `.`, `..`) is refused, and a field that is null is left out
- **`http.expand`**: a path template known only at run time: `expand(arena, "/v1/{+name}",
  params)`, where `{+name}` may hold several segments; escaped and refused as by `path`
- **`http.Body`**: `.json`, `.form`, `.multipart`, or any bytes with their type; `.file` and
  `.stream`, and parts of a form made with `Body.Piece`, are read as they are sent
  ([below](#large-bodies))
- **`http.Response`**: status, headers, body; `json`, `link`, `rateLimit` (`RateLimit`,
  `X-RateLimit-*`). `Failure` reads problem+json (RFC 9457), OAuth's errors, and the common shapes
  of `message`, `error`, and `errors`
- **`http.Revalidation`**: `.cache = .in(cache)`: answers with an `ETag` or `Last-Modified` kept in
  a `sys.Cache` and asked for again conditionally, apart for each user
- **`http.Trace`**: `.trace = .to(ctx.err)`: requests and answers as they go, for a `--debug-http`,
  with credentials and what is named like one redacted
- **`http.sse`**: the parser of server-sent events alone, as the WHATWG has it: pieces of any size
  in, events out

## Large bodies

```zig
const file = try dir.openFile(io, "disk.img", .{});
defer file.close(io);
_ = try api.send(arena, .{
    .method = .PUT,
    .path = "/images/7",
    .body = try .file(arena, io, file, "application/octet-stream"),
    .progress = .{ .report = report }, // (context, done, total)
});
// Any reader: of a known length, or null for one sent in chunks.
const body: sys.http.Body = try .stream(arena, &reader, null, "text/plain");
// A file within a form.
const form: sys.http.Body = try .multipart(arena, io, &.{
    .{ .name = "f", .filename = "disk.img", .piece = try .from(arena, io, file) },
});
```

- A body takes 64 KiB of memory, however long it is.
- A file is read from its start, and again for a retry, a renewed token, or a
  307 or 308. A stream that was read from cannot be: the failure is reported, and a redirect is
  `error.BodyFailed`. So is a file that got shorter or a stream that ends too soon, and the
  request with it; of a file that grew, the length announced is sent.
- From 1 MiB on, or without a length, the server is asked first (`Expect: 100-continue`) and
  has a second to refuse, or to want another token, before anything is read. An `expect` header
  of your own turns that off.
- An answer that comes before the body is through is heard at once: the rest is not sent if it
  is a refusal, and goes on beside the answer if it is not.
