require "../instrument"

# Periodic process-heap samples for gcry >= 0.40.0 on Crystal >= 1.21.
# `gcry.stats` records the latest published pause count, total and maximum
# durations in nanoseconds, and the current bytes gcry holds mapped from the OS.
# The span duration is the time to report the sample.
#
# Set OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_GCRY to a truthy value at compile
# time to omit this instrument.
# OTEL_CRYSTAL_GC_SPAN_RECORDING_INTERVAL sets the period in seconds (default 300).
struct OpenTelemetry::InstrumentationDocumentation::Gcry
end

{% skip_file unless flag?(:gc_none) && compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}

OpenTelemetry::Instrumentation.unless_flag_enabled("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_GCRY") do
  if_defined?(::Gcry::Heap) do
    if_version?(::Gcry, :>=, "0.40.0") do
      # Check the private method before reopening the heap or registering the instrument.
      {% begin %}
        {%
          methods = ::Gcry::Heap.methods
          recorder = methods.any? do |method|
            method.name == "record_pause" && method.visibility == :private && !method.accepts_block? &&
              !method.splat_index && method.double_splat.is_a?(Nop) && method.args.size == 1 &&
              method.args.first.name == "started_ns" && method.args.first.restriction.is_a?(Path) &&
              method.args.first.restriction.resolve? == UInt64 && method.return_type.is_a?(Path) &&
              method.return_type.resolve? == Nil
          end
          counters = %w[pause_count total_pause_ns max_pause_ns].all? do |name|
            methods.any? do |method|
              method.name == name && method.visibility == :public && method.args.empty? && !method.accepts_block? &&
                method.return_type.is_a?(Path) && method.return_type.resolve? == UInt64
            end
          end
          heap = ::Gcry.class.methods.any? do |method|
            method.name == "default_heap" && method.visibility == :public && method.args.empty? &&
              !method.accepts_block? && %w[Heap Gcry::Heap ::Gcry::Heap].includes?(method.return_type.stringify)
          end
          mapped_bytes = ::Gcry.class.methods.any? do |method|
            method.name == "os_mapped_bytes" && method.visibility == :public && method.args.empty? &&
              !method.accepts_block? && method.return_type.is_a?(Path) && method.return_type.resolve? == UInt64
          end
        %}
        {% if recorder && counters && heap && mapped_bytes %}
          class Gcry::Heap
            @otel_pause_count = Atomic(UInt64).new(0_u64)
            @otel_pause_total_ns = Atomic(UInt64).new(0_u64)
            @otel_pause_max_ns = Atomic(UInt64).new(0_u64)

            # gcry serializes record_pause on the collecting thread. Publish
            # scalars here rather than walking the mutable ring from a fiber.
            private def record_pause(started_ns : UInt64) : Nil
              previous_def
              @otel_pause_count.set(pause_count, :relaxed)
              @otel_pause_total_ns.set(total_pause_ns, :relaxed)
              @otel_pause_max_ns.set(max_pause_ns, :relaxed)
            end

            # Independent observations. A pause can finish between these loads.
            def otel_pause_stats
              {
                count:    @otel_pause_count.get(:relaxed),
                total_ns: @otel_pause_total_ns.get(:relaxed),
                max_ns:   @otel_pause_max_ns.get(:relaxed),
              }
            end
          end

          class OpenTelemetry::Instrumentation::Gcry < OpenTelemetry::Instrumentation::Instrument
            def self.record_stats : Nil
              return if OpenTelemetry::Context.current.instrumentation_suppressed?

              pause = ::Gcry.default_heap.otel_pause_stats
              mapped = ::Gcry.os_mapped_bytes
              TRACER.in_span("gcry.stats", context: OpenTelemetry::Context.root) do |span|
                span["gcry.pause.count"] = pause[:count]
                span["gcry.pause.total_ns"] = pause[:total_ns]
                span["gcry.pause.max_ns"] = pause[:max_ns]
                span["gcry.os_mapped_bytes"] = mapped
              end
            end
          end

          spawn(name: "gcry stats") do
            seconds = ENV["OTEL_CRYSTAL_GC_SPAN_RECORDING_INTERVAL"]?.try(&.to_i?)
            interval = seconds && seconds > 0 ? seconds.seconds : 300.seconds
            loop do
              sleep interval
              OpenTelemetry::Instrumentation::Gcry.record_stats
            end
          end
        {% end %}
      {% end %}
    end
  end
end
