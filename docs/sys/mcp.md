# `sys`: MCP

The Model Context Protocol, from both sides. The tools of a `cli` app are served over standard
input and output by [`cli.mcp`](../cli.md#mcp), without `sys`.

## Serving over HTTP

`mcp.Server` is the Streamable HTTP transport for `cli.mcp.serveOver` ([how to put them
together](../cli.md#over-http)): one path, a message per POST, the answer as JSON or, with
progress or when it takes a while, as server-sent events. Revisions 2026-07-28, 2025-11-25,
and 2025-06-18. By default it listens on `127.0.0.1` and wants a token made at the start.

What it serves starts processes. What each part of a request lets a caller do:

- **the connection**: nothing before its head is complete, within 30 seconds; the 65th at once gets
  503. One request per connection
- **`Host`**: must be an IP address, `localhost`, or one of `.hosts`, or 421: a name that a web
  page had point at this machine does not get in
- **`Origin`**: absent, or the same host and port as `Host`, or 403. There is no CORS: no other
  site's page can call
- **the address**: 600 requests at once and 600 more a minute from each (of IPv6, each /64),
  refused or not from here on, or 429 with `Retry-After`: `.rate`. Behind a proxy all count as one,
  so have the proxy limit its clients
- **`Authorization`**: `Bearer` and the token, compared in constant time, or 401. It is in no URL
  and no log. `.auth = .{ .custom = ... }` asks your own function, which sees the whole head,
  instead: to check an authorization server's tokens, say, their audience included; it answers
  `.allow`, `.allow_as` with who it is, for `.audit`, `.unauthorized` with a challenge, or
  `.forbidden`. It says who may call, not what: every caller has every tool
- **the path**, **method**, **`Content-Type`**, **`Accept`**, **`Content-Length`**: `.path`, POST,
  JSON, both forms of answer, and at most 4 MiB, or 404, 405, 415, 406, 413. A length beside
  `Transfer-Encoding`, or two lengths, is refused, as a proxy may read it another way
- **`MCP-Protocol-Version`**, **`Mcp-Method`**, **`Mcp-Name`**: since 2026-07-28 they repeat what
  the message says, and must say the same: a proxy may have decided by them
- **`Mcp-Session-Id`**: for clients of older revisions: a random name, and only that; it is no
  credential. It keeps one client's `notifications/cancelled` from another's calls
- **the message**: what [`cli.mcp`](../cli.md#mcp) takes: the arguments of the commands with `.mcp`,
  checked by the command's own parser, each passed as one argument of a process, never through a
  shell
- **hanging up**: cancels the call, for every revision
- **anything else**: nothing: `Mcp-Param-*` (no command's schema asks for one), `Last-Event-ID`,
  cookies, and what proxies say of the client (`X-Forwarded-For`) are not read

`listen` takes no address but a loopback one (`error.NotLoopback`) unless `.loopback_only` is
`false`, so that a flag or a variable does not open the tools to a network by itself.

`.audit` gives your own function a record of each request when it is over, the refused ones
included: from where, who (as `.allow_as` said), the method, the tool, the status, whether it was
canceled, and how long it took. Not the arguments, which may be secrets, nor the connections turned
away before a request was read. Names in it are the client's text: escape them before you log them.

Anywhere but on the loopback, the token crosses the network as it is, unless you set `.tls`
([TLS](web.md#tls)); the names of the certificate are then good in `Host` too. Or put a reverse proxy
that adds TLS in front, leave the server on the loopback, and name the public host in `.hosts`
when the proxy passes it on. The proxy must not buffer answers, or progress comes
late.

Not there: the GET stream and resuming one (405, as the protocol allows), subscriptions, and
OAuth's discovery documents, for which the proxy or `.custom` with its `WWW-Authenticate` is the
place.

## Calling a server

```zig
var environ = try sys.mcp.Client.environment(gpa, init.environ_map);
defer environ.deinit();
const argv = &.{ "mcp-server-git", "-r", "." };
const client = try sys.mcp.Client.start(gpa, io, argv, &environ, .{ .name = "app" });
defer client.close();
for (try client.tools(arena)) |tool| ...
const result = try client.call(arena, "git_log", .{ .max_count = 3 }, .{});
const log = try result.as(Log, arena); // or result.content, result.structured, "{f}"
```

- `start` runs a server and speaks to it over its standard input and output; `close` stops it
  with everything it started. `connect(gpa, .{ .client = &http, .base_url = url, .auth = ... },
  .{})` reaches one over HTTP by a [`sys.http.Client`](http.md), so with its rules: credentials
  stay with the scheme, host, and port of the URL whatever it redirects to, and never go over
  plain http except to this machine. The revision is agreed on: 2026-07-28, or back to 2024-11-05
  over standard input and output and 2025-03-26 over HTTP.
- `tools` lists all pages. `call` takes a struct or a `std.json.Value`; `callText`, JSON.
  `.timeout` (one minute unless you say) and canceling the task end a call and tell the server;
  `.progress` hears how far it is. `resources` and `read` do the same for resources, `prompts`
  and `prompt` for prompts.
- A tool that fails is a result with `is_error`. A server that answers with an error is
  `error.Refused`, with its code and message in `client.failure`, or in `.failure` of the call's
  options when several run.
- When `start` or `connect` fails there is no client to ask: `.why`, a writer, is told what the
  server said.
- Several tasks may call at once, over either transport. Each call has its own time, progress,
  and end: canceling one leaves the others be. `close` when none is under way.
- A stream over HTTP that breaks off is taken up again where it was, if the server gave an event
  ID (2025-03-26 to 2025-11-25), at most five times in a row without anything new. The request
  itself is never sent twice, but for one the server refused with 401 or 403.
- `.handler` answers what a server asks during a call: `elicitation/create`,
  `sampling/createMessage`, and `roots/list`, of those that you say you take. Parameters and
  results are the protocol's JSON. The words are the server's: show the user who asks. Without a
  handler, the server hears of no such ability, and such a call is `error.InputRequired`.
- A server from before 2026-07-28 is first asked something it does not know. Those made with the
  official SDKs take that well; one that ends over it cannot be used (`error.Closed`).
- **A server is not trusted.** A message, and a list with all its pages, is at most 16 MiB
  (`.max_message`); JSON is at most 128 deep; what is not an answer to the question is skipped.
  Texts are as the server sent them, so print them with `{f}` of a `Result`, a `Failure`, or
  `Client.shown(text)`, which leave out what a terminal would obey. A tool's description and its
  hints (`read_only`) are claims: ask before you run one. Give a server you start
  `Client.environment`, which has `PATH`, `HOME`, and the like, and the secrets it needs, not
  your whole environment: it is a program that runs as you.
- Not there: subscriptions, tasks, and resource templates.

### Logging in to a server

`sys.mcp.login` is OAuth for a server over HTTP, as the specification's chapter on authorization
has it:

```zig
var login: sys.mcp.login.Login(cfg.keychain.Keychain, Ui) = .{
    .gpa = gpa,
    .io = io,
    .environ = environ,
    .url = "https://mcp.example.com/mcp",
    .store = .{},
    .service = "app",
    .dir = state_dir,
    .client = .{ .name = "App" },
    .ui = ui, // null: go by the kept login, and never ask the user
};
defer login.deinit();
const client = try sys.mcp.Client.connect(gpa, .{ .client = &http, .base_url = login.url }, .{
    .auth = login.authorizer(),
});
```

- When the server answers 401, or 403 for want of a scope, `ui.confirm(request) !bool` is asked,
  with the server, who the user would log in to, and the scopes; then the browser opens, or
  `ui.showCode` has a code for another device, as with [`sys.login`](security.md). Calls refused at
  the same time wait for that one login, and a no holds for all of them. `login.login()` asks
  ahead of a call; `login.logout()` revokes and forgets.
- **The server chooses where the user logs in**, and is not trusted with that. Nothing opens before
  the yes. What it points to must be https at a public address, looked at when connecting, unless
  the server is on this machine or `.allow_private` is set; redirects are not followed. Behind a
  proxy, only the proxy sees what a name resolves to. A token is asked for this server
  (`resource`), kept under the server, the provider, and the client together, and goes to that
  server alone; a provider that the server swaps for another gets nothing of the old one's.
  Answers must name the issuer where it says that they do, and a provider without PKCE is refused.
- The provider knows this program by `.client`: an `.id` it was given (with `.secret` and the
  `.issuer` that it is for), the https URL of a metadata `.document` where it takes those, or else
  by registering, each time. The redirect URI is `http://127.0.0.1/callback`, with any port.
- Tokens and what goes with them are in the store, and nowhere else; without one, `login`
  is `error.NoKeychain`.
- An issuer may differ by a slash at its end from what the server calls it, as some SDKs add one.
  Not there: the endpoints that 2025-03-26 has a client guess, and logins without a user
  (client credentials, DPoP, and enterprise extensions).
