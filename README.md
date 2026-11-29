![OpenTelemetry CI](https://img.shields.io/github/actions/workflow/status/wyhaines/opentelemetry-instrumentation.cr/ci.yml?branch=main&style=for-the-badge&logo=GitHub)
[![GitHub release](https://img.shields.io/github/release/wyhaines/opentelemetry-instrumentation.cr.svg?style=for-the-badge)](https://github.com/wyhaines/opentelemetry-instrumentation.cr/releases)
![GitHub commits since latest release (by SemVer)](https://img.shields.io/github/commits-since/wyhaines/opentelemetry-instrumentation.cr/latest?style=for-the-badge)

# opentelemetry-instrumentation

This shard provides tracing for Crystal's standard library and supported shards and frameworks. It also provides the base class and registry for custom instruments.

The instruments use the Trace API from OpenTelemetry Specification v1.63.0 and apply Semantic Conventions v1.45.0 where applicable. The companion SDK exports over OTLP/HTTP using OTLP proto v1.11.1. The API and SDK are versioned independently. SDK 1.0.0 pairs with API `~> 1.0`.

Traces are stable. Logs and metrics are unimplemented in 1.0. See [Upgrading from 0.x](UPGRADING.md).

## Installation

Add the instrumentation shard and the SDK to your application's `shard.yml` and run `shards install`. The instrumentation shard itself depends on the API, so a library can use it without adding the SDK.

```yaml
dependencies:
  opentelemetry-instrumentation:
    github: wyhaines/opentelemetry-instrumentation.cr
    version: ~> 1.0
  opentelemetry-sdk:
    github: wyhaines/opentelemetry-sdk.cr
    version: ~> 1.0
```

## Usage

Require the libraries you want to instrument first, then require the instrumentation shard. Load the full `http/client` entry point before instrumentation when using the HTTP client hooks. Instrument registration checks for loaded targets and compatible method signatures. Use `OpenTelemetry::Instrumentation::Registry.instruments` to see which instruments loaded. If load order prevents a target from being detected, require its individual instrument after loading it. For example, after `require "db"`, load `opentelemetry-instrumentation/src/opentelemetry/instrumentation/crystal/db`.

```crystal
require "http/client"
require "opentelemetry-sdk"
require "opentelemetry-instrumentation"

OpenTelemetry.configure do |config|
  config.service_name = "catalog"
end

puts OpenTelemetry::Instrumentation::Registry.instruments
response = HTTP::Client.get("https://example.com")
puts response.status_code
```

The installed SDK shuts down at exit by default. Call `OpenTelemetry::SDK.shutdown` for explicit shutdown. The SDK suppresses instrumentation during export, so its OTLP requests create no spans or propagation headers.

## What each instrument records

| Instrument | Default data |
| --- | --- |
| HTTP server | Method, route template when set, URL scheme, path and query, available client and server addresses and server port, protocol, user agent, response status, and error details. Request spans start from a root context with any incoming propagation headers extracted. The server also traces connections and handler calls. |
| HTTP client | Method, absolute URL, available server and peer addresses and ports, protocol, response status, and error details. Connection and TLS negotiation can produce child spans. The request span covers synchronous streamed response handling until the call returns or raises. |
| WebSocket | The handshake uses HTTP client semantics. Message callbacks, send, ping, pong, stream and close operations use internal spans with `crystal.websocket.*` metadata such as byte size, binary flag, close code, and error details where applicable. Payload capture is off by default. |
| DB | The operation names the span, falling back to the database system or `DB`. SQL query text is sanitized. The instrument also records the database system, namespace and server address/port when available. Bound values and connection URIs are excluded. Query and prepare failures set Error status without a description and set `error.type` to the exception class. The application still receives the exception. DB spans omit exception events, messages and backtraces. |
| Redis (stefanwille and jgaskins) | Command, selected database, and available endpoint information. Query text preserves the first argument, often a key, and masks subsequent arguments. All arguments to `AUTH`, `ECHO`, `EVAL`, `EVAL_RO`, `HELLO`, `MIGRATE`, and `PING` are masked. Pipelines and transactions get one CLIENT span with `db.operation.batch.size`. Failures report status and exception type. |
| RethinkDB | Operation, `db.system.name`, database namespace, available server address and port, and exception type on failure. Query data, usernames and exception messages are excluded. |
| Log | An event on the current recording span with severity, source, the emitted message, and exception type when present. Message text is kept as supplied. Entry metadata and fiber-local log context are off by default. |
| Kemal, Lucky and Spider-Gazelle | Matched route templates enrich HTTP server spans. Kemal also supplies the matched WebSocket route if available. |
| Crystal GC | A periodic root `GC Stats` span with heap, allocation, and collection statistics. |
| gcry | With gcry ≥ 0.40.0 on Crystal ≥ 1.21 built with `-Dgc_none`, a periodic root `gcry.stats` span records pause count, total and maximum pause durations in nanoseconds, and bytes mapped from the OS. Require `gcry` early, before the instrumentation. |

HTTP capture excludes bodies and general-purpose request and response headers. The instruments redact client URL user information and the values of `X-Amz-Signature`, `X-Amz-Credential`, `X-Amz-Security-Token`, `AWSAccessKeyId`, `Signature`, `sig`, and `X-Goog-Signature`. Other query values, path segments, user agents, route templates, and HTTP exception messages and backtraces can appear in spans. Use `OpenTelemetry::Instrumentation.http_route = "/products/:id"` during dispatch to supply a template. The setter is available even when the server instrument is disabled.

SQL sanitization masks string, numeric and Boolean literals, retains `NULL`, and strips comments. It handles SQL strings, PostgreSQL escape and dollar quotes, MySQL/MariaDB backslash escapes and backtick identifiers, and SQLite's double-quoted literals. Quoted identifiers may remain. An unterminated quoted token masks the rest of the statement. The instrument sanitizes parameterized SQL as well, a deliberate deviation from the semantic conventions' recommendation to capture parameterized text as-is.

## Capture and configuration switches

- `OTEL_CRYSTAL_LOG_CAPTURE_METADATA` includes Log entry metadata and fiber-local context. These can contain application data, including SQL and arguments from crystal-db debug logging.
- `OTEL_CRYSTAL_HTTP_WEBSOCKET_CAPTURE_MESSAGES` includes text payloads, including close reasons. Binary messages use a placeholder in place of the bytes. Streamed message content is excluded.
- `OTEL_CRYSTAL_GC_SIMPLE_STATS` selects a smaller set of Crystal GC allocation and heap counters. `OTEL_CRYSTAL_GC_SPAN_RECORDING_INTERVAL` sets the positive interval in seconds for Crystal GC and gcry (default 300).
- `OTEL_INSTRUMENTATION_HTTP_KNOWN_METHODS` overrides the list of known methods with a comma-separated, case-sensitive list. Entries are trimmed. An empty list uses the defaults. Methods outside the list record `_OTHER` and the original method.
- `OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_*` switches are read at compile time. The suffixes are `DB`, `GC`, `GCRY`, `HTTP_CLIENT`, `HTTP_SERVER`, `HTTP_WEBSOCKET`, `LOG`, `FRAMEWORK_KEMAL`, `FRAMEWORK_LUCKY`, `FRAMEWORK_SPIDER_GAZELLE`, `JGASKINS_REDIS`, `STEFANWILLE_REDIS`, and `RETHINKDB`.

The Crystal-specific Boolean switches are enabled by any value except an empty string, `0`, or `false` in any letter case. Unset switches are off. Capture and GC settings are read at runtime.

## SDK runtime considerations

- Console writes synchronously and can exceed deadlines. Process STDOUT inherits Crystal's broken-pipe behavior. For production Console output, supply a caller-owned IO, such as a `File`. SDK diagnostics go to STDERR by default.
- On Crystal 1.19 and 1.20 without execution contexts, an OTLP hostname lookup can block past the export deadline. For strict deadlines, use an IP-literal endpoint, build with `-Dpreview_mt -Dexecution_context`, or use Crystal 1.21 or later with its default runtime.
- On Crystal 1.19 and 1.20 with `-Dpreview_mt -Dexecution_context`, an `Isolated` execution context starts at root. Capture the current context and invoke a block through `ctx.wrap { ... }` to carry it across explicitly.
- Provider shutdown from its own sampler or processor callback waits for the invoking callback until its deadline. A Simple processor's reentrant `force_flush` from inside its own export excludes that export and returns `Timeout` immediately if other admitted ends are waiting behind it.

See the [generated instrumentation reference](https://wyhaines.github.io/opentelemetry-instrumentation.cr/) and the [SDK documentation](https://github.com/wyhaines/opentelemetry-sdk.cr#runtime-and-exporter-behavior).

## Development

```sh
shards install
crystal spec
```

The Redis instrumentation specs use a loopback fixture on an ephemeral port. The stefanwille upstream suite runs when `SPEC_ENABLE_REDIS` is set and flushes the Redis server on `localhost:6379`. Use a throwaway server in an isolated environment for that suite.

## Contributing

1. Fork it (<https://github.com/wyhaines/opentelemetry-instrumentation.cr/fork>)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Pull Request

## Contributors

- [Kirk Haines](https://github.com/wyhaines) - creator and maintainer

![GitHub code size in bytes](https://img.shields.io/github/languages/code-size/wyhaines/opentelemetry-instrumentation.cr?style=for-the-badge)
![GitHub issues](https://img.shields.io/github/issues/wyhaines/opentelemetry-instrumentation.cr?style=for-the-badge)
