require "../spec_helper"

describe OpenTelemetry::Instrumentation::GC do
  it "records GC statistics in a span" do
    checkout_config do
      memory = IO::Memory.new
      OpenTelemetry.configure do |config|
        config.exporter = OpenTelemetry::Exporter.new(variant: :io, io: memory)
      end

      OpenTelemetry::Instrumentation::GC.record_stats
      ENV["OTEL_CRYSTAL_GC_SIMPLE_STATS"] = "1"
      OpenTelemetry::Instrumentation::GC.record_stats
      ENV.delete("OTEL_CRYSTAL_GC_SIMPLE_STATS")
      OpenTelemetry.provider.shutdown.should be_true

      _, traces = FindJson.from_io(memory)
      spans = traces.map(&.["spans"][0]).select(&.["name"].==("GC Stats"))
      spans.size.should eq 2
      spans[0]["attributes"]["gc.gc_no"]?.should_not be_nil
      spans[1]["attributes"]["gc.heap_size"].as_i64.should be > 0
      spans[1]["attributes"]["gc.gc_no"]?.should be_nil
    end
  end

  it "reads the recording interval from the environment" do
    checkout_config do
      OpenTelemetry::Instrumentation::GC.interval.should eq 300.seconds
      ENV["OTEL_CRYSTAL_GC_SPAN_RECORDING_INTERVAL"] = "7"
      OpenTelemetry::Instrumentation::GC.interval.should eq 7.seconds
      ENV["OTEL_CRYSTAL_GC_SPAN_RECORDING_INTERVAL"] = "junk"
      OpenTelemetry::Instrumentation::GC.interval.should eq 300.seconds
    end
  end
end
