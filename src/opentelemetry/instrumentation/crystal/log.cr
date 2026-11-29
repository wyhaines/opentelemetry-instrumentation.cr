require "../instrument"

# # OpenTelemetry::Instrumentation::CrystalLog
#
# ### Instruments
#
#   * Log
#
# ### Reference: [https://crystal-lang.org/api/1.4.0/Log.html](https://crystal-lang.org/api/1.4.0/Log.html)
#
# Adds emitted `Log` entries as events on the current recording span. By default the event
# contains severity, source, message and exception type. Configured logging proceeds as usual.
#
# ## Configuration
#
# - `OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_LOG`
#
#   A truthy compile-time value disables the `Log` instrumentation.
#
# - `OTEL_CRYSTAL_LOG_CAPTURE_METADATA`
#
#   A truthy runtime value includes entry metadata and fiber-local log context.
#   Unset, empty, `0` and case-insensitive `false` are off for both switches.
#
# ## Version Restrictions
#
# * Crystal >= 1.0.0
#
# ## Methods Affected
#
# - `Log::Backend#dispatch` receives emitted entries from both logging overloads.
#
struct OpenTelemetry::InstrumentationDocumentation::CrystalLog
end

OpenTelemetry::Instrumentation.unless_flag_enabled("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_LOG") do
  if_defined?(::Log) do
    require "../../../opentelemetry-instrumentation/log_backend"

    # :nodoc:
    module OpenTelemetry::Instrumentation
      class CrystalLog < OpenTelemetry::Instrumentation::Instrument
      end
    end

    if_version?(Crystal, :>=, "1.0.0") do
      class Log::Backend
        def dispatch(entry : Log::Entry) : Nil
          backend = OpenTelemetry::Instrumentation::LogBackend
          fiber = Fiber.current
          previous_entry = fiber.otel_recorded_log_entry
          begin
            if previous_entry != entry && (span = backend.recording_span)
              backend.record_entry(span, entry)
              fiber.otel_recorded_log_entry = entry
            end
            previous_def
          ensure
            fiber.otel_recorded_log_entry = previous_entry
          end
        end
      end
    end
  end
end
