require "../spec_helper"

describe "gcry instrumentation" do
  {% if flag?(:spec_gcry) %}
    it "reports process-heap pauses in a root span" do
      names = OpenTelemetry::Instrumentation::Registry.instrument_names
      names.should contain("gc")
      names.should contain("gcry")
      spans = OTelHarness.capture do
        GC.collect
        OpenTelemetry::Instrumentation::Gcry.record_stats
      end
      span = spans.find! { |entry| entry.name == "gcry.stats" }
      span.parent_span_context.valid?.should be_false
      attr(span, "gcry.pause.count").as(Int64).should be > 0
      attr(span, "gcry.pause.total_ns").as(Int64).should be >= attr(span, "gcry.pause.max_ns").as(Int64)
      attr(span, "gcry.pause.max_ns").as(Int64).should be > 0
      attr(span, "gcry.os_mapped_bytes").as(Int64).should be > 0
    end
  {% else %}
    it "keeps the standard GC instrument when gcry is loaded only as a library" do
      names = OpenTelemetry::Instrumentation::Registry.instrument_names
      names.should contain("gc")
      names.should_not contain("gcry")
    end
  {% end %}
end
