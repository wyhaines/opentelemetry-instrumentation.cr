require "../spec_helper"

describe "gcry instrumentation" do
  {% if flag?(:spec_gcry) %}
    it "reports process-heap pauses through the IO exporter" do
      checkout_config do
        memory = IO::Memory.new
        OpenTelemetry.configure do |config|
          config.exporter = OpenTelemetry::Exporter.new(variant: :io, io: memory)
        end

        names = OpenTelemetry::Instrumentation::Registry.instrument_names
        names.should contain("gc")
        names.should contain("gcry")
        GC.collect
        OpenTelemetry::Instrumentation::Gcry.record_stats
        OpenTelemetry.provider.shutdown.should be_true
        _, traces = FindJson.from_io(memory)
        span = traces.flat_map(&.["spans"].as_a).find! { |entry| entry["name"] == "gcry.stats" }
        attrs = span["attributes"]
        attrs["gcry.pause.count"].as_i64.should be > 0
        attrs["gcry.pause.total_ns"].as_i64.should be >= attrs["gcry.pause.max_ns"].as_i64
        attrs["gcry.pause.max_ns"].as_i64.should be > 0
        attrs["gcry.os_mapped_bytes"].as_i64.should be > 0
      end
    end
  {% else %}
    it "keeps the standard GC instrument when gcry is loaded only as a library" do
      names = OpenTelemetry::Instrumentation::Registry.instrument_names
      names.should contain("gc")
      names.should_not contain("gcry")
    end
  {% end %}
end
