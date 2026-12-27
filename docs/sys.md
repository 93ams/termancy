# `sys`

The operating system as a CLI needs it. Grouped by concern, every file also reachable by a
flat name (`sys.dirs`).

Nothing starts a thread or touches the network unless the function called says so.

| | |
|---|---|
| [System](sys/system.md) | directories, processes, signals, files, caches, services, schedules, `.gitignore` |
| [Security](sys/security.md) | memory for secrets, a sandbox for paths, OAuth logins, passkeys, security keys |
| [Observability](sys/observability.md) | logs, crash reports, a profiler, traces, OpenTelemetry |
| [SSH](sys/ssh.md) | a client, a server, SFTP, keys, certificates, `known_hosts`, `~/.ssh/config` |
| [Web and TLS](sys/web.md) | a terminal program in a browser; certificates and HTTPS for the servers here |
| [Web APIs](sys/http.md) | a client for web APIs: JSON, pages, retries, caching, uploads, server-sent events |
| [gRPC](sys/grpc.md) | gRPC, Connect, and gRPC-Web clients; Protocol Buffers |
| [MCP](sys/mcp.md) | the Model Context Protocol, as a server over HTTP and as a client |
| [Distribution](sys/distribution.md) | self-update, signatures, `.deb` and `.rpm` packages, a bill of materials |
