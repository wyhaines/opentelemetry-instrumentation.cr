# Upgrading instrumentation from 0.x to 1.0

## Application setup

The instrumentation shard now depends on the API. Applications that export traces need to add `opentelemetry-sdk ~> 1.0` alongside the instrumentation shard and call `OpenTelemetry.configure`. Keep requiring the instruments after their targets. An instrument with an absent or incompatible target is skipped. The registry reports the installed instruments.

0.x

```crystal
# readme: skip
require "http/client"
require "opentelemetry-instrumentation"

at_exit { OpenTelemetry.provider.shutdown }
```

1.0

```crystal
require "http/client"
require "opentelemetry-sdk"
require "opentelemetry-instrumentation"

OpenTelemetry.configure
```

The installed SDK shuts down at exit by default. For an explicit shutdown, call `OpenTelemetry::SDK.shutdown`. See the [SDK migration guide](https://github.com/wyhaines/opentelemetry-sdk.cr/blob/main/UPGRADING.md) for exporter and environment changes.

## Custom instruments

Define custom `Instrument` subclasses in `OpenTelemetry::Instrumentation`. Each subclass now has `TRACER` and `.tracer` with a scope named for the subclass. Use the instrument's tracer in hooks and pass it to shared helpers. Qualify the owning class when reopening a target type, such as `OpenTelemetry::Instrumentation::CrystalHttpServer::TRACER`.

0.x hook

```crystal
# readme: skip
OpenTelemetry.in_span("refresh cache") do |span|
  span.client!
  span["cache.system"] = "example"
  span.status.error!("unavailable") unless refresh_cache
end
```

1.0

```crystal
require "opentelemetry-instrumentation"

module OpenTelemetry::Instrumentation
  class CacheInstrument < Instrument
    def self.refresh(&operation : -> Bool) : Bool
      context = OpenTelemetry::Context.current
      return operation.call if context.instrumentation_suppressed?

      TRACER.in_span("refresh cache", context: context, kind: :client, attributes: {"cache.system" => "example"}) do |span|
        result = operation.call
        span.error!("unavailable") unless result
        result
      end
    end
  end
end

OpenTelemetry::Instrumentation::CacheInstrument.refresh { true }
```

Check suppression before computing attributes or injecting headers. When suppressed, delegate to the original operation with its original arguments and block. Use fully qualified `OpenTelemetry::Context` inside reopenings with their own `Context` type.

Replace `OpenTelemetry::Span` annotations with `OpenTelemetry::Trace::Span`, `span.context` with `span.span_context`, and a current-span nil check with `recording?`. Set kind and known attributes when the span starts. `add_event("name") { |attrs| ... }` still accepts writes to a builder, and `span.record_exception(ex)` creates an exception event. Where exception details may contain sensitive data, use `record_exception: false` and record the permitted error fields yourself. Replace non-block `in_span` and `close_span` with `start_span`, `Context.attach`, and `span.end` and `Context.detach` in `ensure`.

For inbound requests, extract from `OpenTelemetry::Context.root` using the configured `OpenTelemetry.propagator`, and pass the returned context as the parent. For outgoing requests, inject with that propagator. HTTP client and WebSocket hooks preserve application-supplied propagation headers for fields that the propagator leaves unwritten. A reused request drops stale fields the instrument previously added when the application has left them unchanged.

0.x

```crystal
# readme: skip
OpenTelemetry::Propagation::TraceContext.new.inject(request.headers)
```

1.0

```crystal
require "http/client"
require "opentelemetry-instrumentation"

request = HTTP::Request.new("GET", "/inventory")
context = OpenTelemetry::Context.current
unless context.instrumentation_suppressed?
  propagator = OpenTelemetry.propagator
  propagator.inject(request.headers, context)
end
```

Registry accessors return snapshots. Mutating a returned collection no longer changes the registry. Remove uses of the old `TCPSocket#hostname` and `String#compact` patches.

## Routes and exported attributes

Use the always-available `OpenTelemetry::Instrumentation.http_route=` helper during dispatch. It delegates to the HTTP server instrument when installed. Pass the route template so spans group by route instead of request path.

0.x framework hook

```crystal
# readme: skip
OpenTelemetry::Instrumentation::CrystalHttpServer.route = "/inventory/:id"
```

1.0

```crystal
require "http/server"
require "opentelemetry-instrumentation"

OpenTelemetry::Instrumentation.http_route = "/inventory/:id"
```

Update dashboards and queries for the stable HTTP and DB attributes. For example, `http.method` becomes `http.request.method` and `http.status_code` becomes `http.response.status_code`. Use `url.full` for HTTP client URLs, and `url.path` and `url.query` for server requests. Database attributes include `db.system.name`, `db.namespace`, and `db.query.text` where applicable. WebSocket attributes move from `websocket.*` to `crystal.websocket.*`. Redis pipelines and transactions now record one CLIENT span per batch.

Review the [data recorded by each instrument](README.md#what-each-instrument-records). Database errors omit exception messages, backtraces, and exception events. SQL text is sanitized even for parameterized statements. Log metadata and WebSocket payloads require explicit opt-in. Values of `0`, empty strings and case-insensitive `false` now leave the shard's Boolean switches off.
