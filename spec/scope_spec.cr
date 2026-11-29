require "./spec_helper"

describe OpenTelemetry::Instrumentation::Instrument do
  it "gives every registered instrument its own versioned scope across provider changes" do
    instruments = OpenTelemetry::Instrumentation::Registry.instruments.uniq
    tracers = instruments.map(&.tracer)
    tracers.uniq.size.should eq instruments.size

    2.times do
      spans = OTelHarness.capture do
        tracers.each do |tracer|
          tracer.in_span("scope check", context: OpenTelemetry::Context.root) { }
        end
      end.select { |span| span.name == "scope check" }

      spans.map(&.instrumentation_scope.name).should eq instruments.map(&.name)
      spans.map(&.instrumentation_scope.version).uniq!.should eq [OpenTelemetry::Instrumentation::VERSION]
    end
  end
end
