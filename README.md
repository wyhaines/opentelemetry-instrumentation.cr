![OpenTelemetry CI](https://img.shields.io/github/actions/workflow/status/wyhaines/opentelemetry-instrumentation.cr/ci.yml?branch=main&style=for-the-badge&logo=GitHub)
[![GitHub release](https://img.shields.io/github/release/wyhaines/opentelemetry-instrumentation.cr.svg?style=for-the-badge)](https://github.com/wyhaines/opentelemetry-instrumentation.cr/releases)
![GitHub commits since latest release (by SemVer)](https://img.shields.io/github/commits-since/wyhaines/opentelemetry-instrumentation.cr/latest?style=for-the-badge)

# opentelemetry-instrumentation

This package provides both the base functionality needed to build instrumentation for arbitrary classes/libraries, but also ready-made instrumentation for commonly used Crystal libraries.

## Installation

1. Add the dependency to your `shard.yml`:

   ```yaml
   dependencies:
     opentelemetry-instrumentation:
       github: wyhaines/opentelemetry-instrumentation.cr
   ```

2. Run `shards install`

## Usage

```crystal
require "opentelemetry-instrumentation"
```

Requiring the library installs instruments whose targets are loaded and have compatible versions and method signatures.

**Require it after everything it should instrument.** An instrument whose target isn't defined yet when it loads is skipped, and is not revisited. Some frameworks (such as [Lucky](https://luckyframework.org/)) load code in an order that defeats this. To see which instruments were installed, check `OpenTelemetry::Instrumentation::Registry.instruments`:

```crystal
[OpenTelemetry::Instrumentation::CrystalDB,
 OpenTelemetry::Instrumentation::CrystalHttpServer,
 OpenTelemetry::Instrumentation::CrystalLog]
```

If an instrument is missing, require it directly once its target is loaded. For instance, for the DB instrumentation:

```crystal
require "db"
require "opentelemetry-instrumentation/src/opentelemetry/instrumentation/crystal/db"
```

The SDK shuts down at exit by default. Call `OpenTelemetry::SDK.shutdown` when the application needs to shut it down explicitly.

## What Is Recorded

Spans use the OpenTelemetry semantic conventions where they apply. The instrumentation avoids recording data values:

- **DB** spans use the operation name, such as `SELECT`, or the database system when the operation is unknown. The instrument masks literals in `db.query.text` even for parameterized SQL as a privacy precaution that departs from the semantic conventions' recommendation. Bound values and connection URIs are excluded. Errors set the span status and `error.type`, while exception messages and backtraces stay out of the span.
- **Redis** records the command and usually its first argument, which is typically a key. It masks all arguments of `AUTH`, `ECHO`, `EVAL`, `EVAL_RO`, `HELLO`, `MIGRATE`, and `PING`. Pipelines and transactions record one client span per batch with the operation count.
- **HTTP** server spans use the method and matched route template when available. Frameworks can set `OpenTelemetry::Instrumentation.http_route = template` during dispatch. The setter is safe to call with the server instrument disabled. Client spans use the method. Set `OTEL_INSTRUMENTATION_HTTP_KNOWN_METHODS` to a comma-separated, case-sensitive list to replace the default methods. Entries are trimmed, and a list with no entries uses the defaults.
- **HTTP** server spans record the path, query, and user agent when available. Client spans record the absolute URL with credentials redacted. Both scrub known sensitive query parameters. HTTP body data and generic request and response headers are excluded. Client spans include synchronous streamed response handling and end when the request call returns or raises.
- **WebSocket** upgrades produce HTTP spans. Message callbacks and send operations produce internal spans with `crystal.websocket.*` attributes. Text payloads require `OTEL_CRYSTAL_HTTP_WEBSOCKET_CAPTURE_MESSAGES`.
- **Log** events record severity, source, message, and the exception type when present. Entry metadata and fiber-local log context require `OTEL_CRYSTAL_LOG_CAPTURE_METADATA`.
- **Kemal** (1.9 and later) adds the matched HTTP or WebSocket route template to the HTTP server span during dispatch.

This shard's switches are enabled by any value except an empty string, `0`, or `false` in any letter case. Unset switches are off. The `OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_*` switches are read at compile time. The Log and WebSocket capture switches and `OTEL_CRYSTAL_GC_SIMPLE_STATS` are read at runtime.

### gcry process GC

On Crystal 1.21 or later, add `gcry` (≥ 0.40.0) to your shard dependencies, build with `-Dgc_none`, and require `"gcry"` early and `"opentelemetry-instrumentation"` last.

Alongside `GC Stats`, the `gcry.stats` span reports the pause count, total and maximum pause durations in nanoseconds, and bytes gcry currently has mapped from the OS. Set `OTEL_CRYSTAL_GC_SPAN_RECORDING_INTERVAL` to adjust the period in seconds (default 300).

With gcry on `CRYSTAL_PATH`, run its process-GC spec:

```sh
crystal spec -Dgc_none -Dspec_gcry spec/instrumentation/gcry_spec.cr
```

## Documentation

The generated docs can all be found here:

[https://wyhaines.github.io/opentelemetry-instrumentation.cr/](https://wyhaines.github.io/opentelemetry-instrumentation.cr/)

## Development

```sh
shards install
crystal spec
```

The Redis instrumentation specs use a loopback fixture on an ephemeral port. The stefanwille upstream suite runs when `SPEC_ENABLE_REDIS` is set and flushes the Redis server on `localhost:6379`. Run that suite in an isolated environment with a throwaway server.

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
