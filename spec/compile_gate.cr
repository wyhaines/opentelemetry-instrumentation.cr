# Compile via spec/compile_gate.sh. Load the targets ahead of the instruments.
require "./support/instrumentation_targets"
require "./support/rethinkdb_compile_fixture"
require "sqlite3"

{% if flag?(:otel_compile_with_sdk) %}
  # The start_server.cr requires from the Lucky instrument's usage example.
  require "opentelemetry-sdk"
  require "opentelemetry-instrumentation"
  require "opentelemetry-instrumentation/src/opentelemetry/instrumentation/**"

  OpenTelemetry.configure do |config|
    config.exporter = OpenTelemetry::Exporter::Null.new
    config.shutdown_on_exit = false
  end
{% else %}
  require "../src/opentelemetry-instrumentation"
{% end %}

{% if !flag?(:otel_compile_with_sdk) && OpenTelemetry.has_constant?(:SDK) %}
  {% raise "Instrumentation must load without the SDK" %}
{% end %}

# Crystal specializes bodies at call sites. Exercise the normal entry points
# without relying on optimizer reachability or a running server.
DB.open("sqlite3::memory:", &.scalar("select 1"))
server = HTTP::Server::RequestProcessor.new(&.response.print("OK"))
server.process(IO::Memory.new("GET / HTTP/1.0\r\n\r\n"), IO::Memory.new)
response = IO::Memory.new("HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nOK")
HTTP::Client.new(IO::Stapled.new(response, IO::Memory.new), "example.test").get("/")
HTTP::WebSocket.new(IO::Memory.new).send("hello")
Log.info { "hello" }
OpenTelemetry::Instrumentation.http_route = "/items/:id"
Log.builder.bind("*", :warn, OpenTelemetry::Instrumentation::LogBackend.new)
OpenTelemetry::Instrumentation::GC.record_stats

lucky = Lucky::RouteHandler.new
{% if flag?(:otel_compile_mismatched_target) %}
  if OpenTelemetry::Instrumentation::Registry.instruments.any? { |instrument| instrument.instrument_name == "Framework::SpiderGazelle" }
    raise "A mismatched Spider-Gazelle target was registered"
  end
  {% framework = OpenTelemetry::Instrumentation.constant(:Framework) %}
  {% if framework.is_a?(TypeNode) && framework.has_constant?(:SpiderGazelle) %}
    {% raise "A mismatched Spider-Gazelle target was installed" %}
  {% end %}
{% end %}
spider = ActionController::Router::RouteHandler.new
spider.add_route("GET", "/", {->(ctx : HTTP::Server::Context, _head : Bool) { ctx }, false})
kemal = Kemal::RouteHandler.new
kemal.add_route("GET", "/") { "OK" }
server = HTTP::Server::RequestProcessor.new do |ctx|
  lucky.call(ctx)
  spider.call(ctx)
  kemal.call(ctx)
end
server.process(IO::Memory.new, IO::Memory.new)

stream = RethinkDB::Connection::ResponseStream.new(RethinkDB::Connection.new)
stream.query_term("query")
stream.query_continue

{% if flag?(:spec_gcry) %}
  OpenTelemetry::Instrumentation::Gcry.record_stats
{% end %}

{% if Redis.has_constant?(:VERSION) %}
  # This branch is compiled with the alternate Redis dependency.
  if ENV["OTEL_COMPILE_CONNECT"]?
    Redis::Client.new(URI.parse("redis://127.0.0.1:1/0")).get("key")
  end
{% else %}
  Redis::Future.new.value = "value"
  if ENV["OTEL_COMPILE_CONNECT"]?
    Redis.open(host: "127.0.0.1", port: 1) do |redis|
      redis.get("key")
      redis.pipelined(&.get("key"))
    end
  end
{% end %}
