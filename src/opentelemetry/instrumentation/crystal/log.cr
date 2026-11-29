require "../instrument"

# # OpenTelemetry::Instrumentation::CrystalLog
#
# ### Instruments
#
#   * Log
#
# ### Reference: [https://crystal-lang.org/api/1.4.0/Log.html](https://crystal-lang.org/api/1.4.0/Log.html)
#
# This instrument will record logs generated with `Log` as events in the current span. If there
# is no current span, the instrument is a NOP. In either case, configured logging then procedes
# as expected.
#
# ## Configuration
#
# - `OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_LOG`
#
#   If set, this will **disable** the `Log` instrumentation.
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
