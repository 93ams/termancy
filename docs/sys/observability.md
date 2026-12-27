# `sys`: Observability

What a program says about itself: its log, its crashes, and where its time goes.

```zig
var logger: sys.log.Logger = .{ .writer = ctx.err, .level = try sys.log.parseLevel("debug") };
logger.info("listening", .{ .port = 8080, .token = "abc" });
// INFO listening port=8080 token=[REDACTED]
```

- **`log`**: text, logfmt, or JSON lines; styled levels, fields, prefixes, callers; redaction by
  key and of known secret values; a `std.log` adapter
- **`RotatingFile`**: an `Io.Writer` for a log file that starts anew by size (`max_bytes`) or by
  time (`every`), keeping `keep` old ones as `app.log.1` and so on
  ([cookbook](../cookbook.md#a-log-that-does-not-grow-forever)); whole lines, shared by processes, and
  never open while renamed, as Windows wants
- **`crash`**: panic banner, JSON report without argv or environment
- **`profiler`**: named, nested phases timed, as a table or JSON; it is compiled out of a build
  that does not want it
- **`trace`**: W3C `traceparent`
- **`otlp`**: spans, metrics (`Metrics`), and logs (`LogSink`) to an OpenTelemetry collector
  (OTLP/HTTP, JSON), from `OTEL_EXPORTER_OTLP_ENDPOINT` and `OTEL_EXPORTER_OTLP_HEADERS` (or those
  of one signal, such as `OTEL_EXPORTER_OTLP_METRICS_ENDPOINT`), `OTEL_SERVICE_NAME`, and
  `OTEL_RESOURCE_ATTRIBUTES`; a bounded batch, sent only by `flush`, which tries a busy or
  unreachable collector again and keeps what it could not send
  ([cookbook](../cookbook.md#traces-metrics-and-logs-in-an-opentelemetry-collector))
- **`telemetry`**: off unless the user consents; honors `DO_NOT_TRACK` and CI
