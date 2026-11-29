require "./spec_helper"
require "./instrumentation/websocket_spec_helper"
require "json"
require "sync/mutex"

private alias SDKTrace = OpenTelemetry::SDK::Trace
private alias Context = OpenTelemetry::Context

private class OTLPTestSampler < SDKTrace::AlwaysOnSampler
  def should_sample(parent_context : Context, trace_id : OpenTelemetry::Trace::TraceId, name : String,
                    kind : OpenTelemetry::Trace::SpanKind, attributes : OpenTelemetry::Attributes,
                    links : Indexable(OpenTelemetry::Trace::Link)) : SDKTrace::SamplingResult
    # The GC instrument's background fiber emits independently of the test workload.
    if name == "GC Stats"
      return SDKTrace::SamplingResult.new(:drop, OpenTelemetry::Trace::TraceState::EMPTY)
    end
    super
  end
end

describe "OTLP/HTTP with HTTP::Client instrumentation" do
  {% for processor in %w[Batch Simple] %}
    it "exports once without propagation headers or transport spans through {{ processor.id }}SpanProcessor" do
      OpenTelemetry::Instrumentation::Registry.instruments.includes?(
        OpenTelemetry::Instrumentation::CrystalHttpClient).should be_true

      requests = [] of {String, String, HTTP::Headers, String}
      requests_lock = Sync::Mutex.new
      server = HTTP::Server.new do |context|
        request = context.request
        body = request.body.not_nil!.gets_to_end
        requests_lock.synchronize { requests << {request.method, request.path, request.headers, body} }
        context.response.content_type = "application/json"
        context.response.print("{}")
      end
      address = server.bind_tcp("127.0.0.1", 0)

      otlp = OpenTelemetry::Exporter::OTLP.new(
        endpoint: "http://127.0.0.1:#{address.port}/v1/traces", protocol: :http_json,
        timeout: 5.seconds, env: {} of String => String)
      memory = OpenTelemetry::Exporter::InMemory.new
      {% if processor == "Batch" %}
        transport = SDKTrace::BatchSpanProcessor.new(otlp, schedule_delay: 1.minute)
      {% else %}
        transport = SDKTrace::SimpleSpanProcessor.new(otlp)
      {% end %}
      provider = SDKTrace::TracerProvider.new(
        sampler: OTLPTestSampler.new,
        span_processors: [transport, SDKTrace::SimpleSpanProcessor.new(memory)],
        shutdown_on_exit: false)
      propagator = OpenTelemetry::Propagation::Composite.new(
        OpenTelemetry::Propagation::TraceContext.new, OpenTelemetry::Propagation::W3CBaggage.new)
      previous = OpenTelemetry.register(tracer_provider: provider, propagator: propagator)
      baggage = OpenTelemetry::Baggage::EMPTY.set("tenant", "test")
      application_context = OpenTelemetry::Baggage.with(baggage, OTelHarness.remote_parent)

      # Run the fixture's server fibers suppressed independently of the exporter.
      Context.with(Context.root.suppress_instrumentation) do
        run_server(server) do
          Context.with(application_context) do
            OpenTelemetry.tracer("application").in_span("application span") do
              headers = HTTP::Headers.new
              propagator.inject(headers, Context.current)
              headers.has_key?("traceparent").should be_true
              headers["tracestate"].should eq("vendor=value")
              headers["baggage"].should eq("tenant=test")
            end
            provider.force_flush(5.seconds).success?.should be_true
            requests_lock.synchronize { requests.size }.should eq(1)
          end
          provider.shutdown(5.seconds).success?.should be_true
        end
      end

      memory.finished_spans.map(&.name).should eq(["application span"])
      requests.size.should eq(1)
      method, path, headers, body = requests.first
      method.should eq("POST")
      path.should eq("/v1/traces")
      headers["Content-Type"].should eq("application/json")
      %w[traceparent tracestate baggage].each { |key| headers.has_key?(key).should be_false }
      spans = JSON.parse(body)["resourceSpans"].as_a.flat_map do |resource|
        resource["scopeSpans"].as_a.flat_map { |scope| scope["spans"].as_a }
      end
      spans.map { |span| span["name"].as_s }.should eq(["application span"])
    ensure
      provider.shutdown(5.seconds) if provider && !provider.shutdown?
      server.close if server && !server.closed?
      if previous
        OpenTelemetry.register(tracer_provider: previous.tracer_provider, propagator: previous.propagator, owner: previous.owner)
      end
    end
  {% end %}
end
