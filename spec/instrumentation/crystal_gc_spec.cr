require "../spec_helper"

describe OpenTelemetry::Instrumentation::GC do
  it "records full and simple GC statistics in root spans" do
    spans = OTelHarness.capture do
      OTelHarness::TRACER.in_span("caller") do
        with_env { OpenTelemetry::Instrumentation::GC.record_stats }
        ["", "0", "FALSE"].each do |value|
          with_env({"OTEL_CRYSTAL_GC_SIMPLE_STATS" => value}) { OpenTelemetry::Instrumentation::GC.record_stats }
        end
        with_env({"OTEL_CRYSTAL_GC_SIMPLE_STATS" => "1"}) { OpenTelemetry::Instrumentation::GC.record_stats }
      end
    end.select { |span| span.name == "GC Stats" }

    spans.size.should eq 5
    spans.each { |span| span.parent_span_context.valid?.should be_false }
    spans.first(4).each { |span| attr(span, "gc.gc_no").should_not be_nil }
    attr(spans.last, "gc.heap_size").as(Int64).should be > 0
    attr(spans.last, "gc.gc_no").should be_nil
  end

  it "reads the recording interval from the environment" do
    with_env do
      OpenTelemetry::Instrumentation::GC.interval.should eq 300.seconds
      ENV["OTEL_CRYSTAL_GC_SPAN_RECORDING_INTERVAL"] = "7"
      OpenTelemetry::Instrumentation::GC.interval.should eq 7.seconds
      ENV["OTEL_CRYSTAL_GC_SPAN_RECORDING_INTERVAL"] = "junk"
      OpenTelemetry::Instrumentation::GC.interval.should eq 300.seconds
    end
  end
end
