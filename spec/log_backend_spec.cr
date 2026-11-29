require "./spec_helper"

describe OpenTelemetry::Instrumentation::LogBackend, tags: ["LogBackend"] do
  it "records scalar and nested log metadata on the current span" do
    span_id = nil
    logger = Log.new("spec.backend", OpenTelemetry::Instrumentation::LogBackend.new, :warn)
    spans = with_env({"OTEL_CRYSTAL_LOG_CAPTURE_METADATA" => "true"}) do
      OTelHarness.capture do
        OTelHarness::TRACER.in_span("Fake Span") do
          span_id = OpenTelemetry.current_span.span_context.hex_span_id
          ::Log.with_context do
            ::Log.context.set(context: 42, span_id: span_id)
            logger.warn(exception: Exception.new("Oh no!")) do |emitter|
              emitter.emit("Oh no!", data: "stuff", nested: {items: [Time.utc(2024, 1, 2)]})
            end
            OpenTelemetry::Context.suppress_instrumentation { logger.warn { "skipped" } }
          end
        end
      end
    end

    span = spans.find! { |entry| entry.name == "Fake Span" }
    span.kind.internal?.should be_true
    span.events.map(&.name).should eq ["Log.WARN - spec.backend"]
    attrs = span.events.first.attributes
    attrs["data"]?.try(&.unwrap).should eq "stuff"
    attrs["context"]?.try(&.unwrap).should eq 42
    attrs["span_id"]?.try(&.unwrap).should eq span_id
    nested = attrs["nested"]?.try(&.unwrap).as(Hash(String, OpenTelemetry::AnyValue))
    nested["items"].unwrap.as(Array(OpenTelemetry::AnyValue)).map(&.unwrap).should eq ["2024-01-02T00:00:00Z"]
  end
end
