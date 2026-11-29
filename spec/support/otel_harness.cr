module OTelHarness
  TRACER = OpenTelemetry.tracer("spec")

  alias SDK = OpenTelemetry::SDK
  alias SpanData = SDK::Trace::SpanData

  @@previous : OpenTelemetry::Registration?
  @@provider : SDK::Trace::TracerProvider?

  def self.install(resource = SDK::Resources::Resource.default, *, exporter : OpenTelemetry::Exporter::InMemory = OpenTelemetry::Exporter::InMemory.new) : OpenTelemetry::Exporter::InMemory
    provider = SDK::Trace::TracerProvider.new(
      resource: resource,
      sampler: SDK::Trace::AlwaysOnSampler.new,
      span_processors: [SDK::Trace::SimpleSpanProcessor.new(exporter)],
      shutdown_on_exit: false)
    register(provider)
    @@provider = provider
    exporter
  end

  def self.install_disabled : Nil
    provider = SDK::Trace::TracerProvider.disabled
    register(provider)
    @@provider = provider
  end

  def self.install_api_only : Nil
    register(OpenTelemetry::Trace::NoopTracerProvider.new)
  end

  def self.capture(&) : Array(SpanData)
    exporter = install
    yield
    @@provider.not_nil!.force_flush.success?.should be_true
    exporter.finished_spans
  end

  def self.shutdown : SDK::Result
    provider = @@provider.not_nil!
    @@provider = nil
    provider.shutdown
  end

  def self.restore : Nil
    if previous = @@previous
      OpenTelemetry.register(tracer_provider: previous.tracer_provider, propagator: previous.propagator, owner: previous.owner)
      @@previous = nil
    end
    shutdown if @@provider
  end

  private def self.register(provider)
    restore
    propagator = OpenTelemetry::Propagation::Composite.new(
      OpenTelemetry::Propagation::TraceContext.new,
      OpenTelemetry::Propagation::W3CBaggage.new)
    @@previous = OpenTelemetry.register(tracer_provider: provider, propagator: propagator)
  end

  def self.remote_parent
    trace = OpenTelemetry::Trace
    identity = OpenTelemetry::Trace::SpanContext.new(
      trace_id: OpenTelemetry::Trace::TraceId.from_hex("4bf92f3577b34da6a3ce929d0e0e4736").not_nil!,
      span_id: OpenTelemetry::Trace::SpanId.from_hex("00f067aa0ba902b7").not_nil!,
      trace_flags: :sampled,
      trace_state: OpenTelemetry::Trace::TraceState.parse("vendor=value"),
      remote: true)
    trace.with_span(trace.non_recording_span(identity), OpenTelemetry::Context.root)
  end
end

Spec.after_each { OTelHarness.restore }

def with_env(vars = {} of String => String?, &)
  previous = ENV.to_h.select { |key, _| key.starts_with?("OTEL") || vars.has_key?(key) }
  ENV.keys.each { |key| ENV.delete(key) if key.starts_with?("OTEL") }
  vars.each { |key, value| ENV[key] = value }
  yield
ensure
  ENV.keys.each { |key| ENV.delete(key) if key.starts_with?("OTEL") || vars.has_key?(key) }
  previous.try &.each { |key, value| ENV[key] = value }
end

def attr(span : OTelHarness::SpanData, key : String)
  span.attributes[key]?.try &.unwrap
end
