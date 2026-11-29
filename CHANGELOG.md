# Changelog

## 1.0.0 (unreleased)

The instrumentation uses the API for OpenTelemetry Specification v1.63.0 and applies Semantic Conventions v1.45.0 where applicable. For OTLP/HTTP export using OTLP proto v1.11.1, use SDK 1.0.0 with API `~> 1.0`. Traces are stable. Logs and metrics are unimplemented in 1.0.

- **Installation and custom instruments.** Instrumentation depends on the API. Applications install and configure the SDK separately. Instruments have named tracers, honor context suppression, and skip targets with incompatible signatures. Registry accessors return snapshots.
- **HTTP and frameworks.** HTTP spans use stable semantic conventions. Kemal route instrumentation joins Lucky and Spider-Gazelle. Applications can set a route template through `OpenTelemetry::Instrumentation.http_route=`. HTTP and WebSocket propagation preserves headers set by the application when the propagator leaves those fields unwritten.
- **Databases.** DB sanitizes SQL, including parameterized text, and omits sensitive exception details. Both Redis clients track the selected database, mask command arguments, and represent pipelines and transactions with one CLIENT span per batch. RethinkDB uses the stable database attribute names.
- **Capture controls.** WebSocket span attributes use the `crystal.websocket.*` namespace. WebSocket payloads and Log metadata are opt-in. Log records one event per entry on the current recording span. Crystal-specific Boolean switches share the same truthiness rule.
- **Garbage collection.** The gcry instrument emits periodic root spans with collection pause and mapped-memory statistics.

See [Upgrading from 0.x](UPGRADING.md).
