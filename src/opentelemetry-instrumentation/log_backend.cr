require "opentelemetry-api"
require "log"
require "log/backend"
require "../opentelemetry/instrumentation/configuration"

class Fiber
  # :nodoc:
  property otel_recorded_log_entry : ::Log::Entry?
end

# # OpenTelemetry::Instrumentation::LogBackend
#
# Provides a simple implementation of `Log::Backend`.
#
# If a `Log` call takes place within a span, the log is added as an event. Metadata and context require opt-in.
#
# ```
# require "opentelemetry-instrumentation/log_backend"
# Log.builder.bind("*", Log::Severity::Warn, OpenTelemetry::Instrumentation::LogBackend.new)
# ```
class OpenTelemetry::Instrumentation::LogBackend < ::Log::Backend
  def initialize(dispatch_mode = nil)
    @dispatcher = ::Log::Dispatcher.for(:sync) # There is no reason for it to ever be anything but sync.
  end

  def self.apply_log_entry(entry, event)
    if OpenTelemetry::Instrumentation.flag_enabled?(ENV["OTEL_CRYSTAL_LOG_CAPTURE_METADATA"]?)
      entry.context.each { |key, value| event[key.to_s] = metadata_value(value) }
      entry.data.each { |key, value| event[key.to_s] = metadata_value(value) }
    end
    event["severity"] = entry.severity.label
    event["source"] = entry.source
    event["message"] = entry.message
    if exception = entry.exception
      event["exception.type"] = exception.class.name
    end
  end

  private def self.metadata_value(value : ::Log::Metadata::Value) : OpenTelemetry::AnyValue
    case raw = value.raw
    when Array
      OpenTelemetry::AnyValue.new(raw.map { |element| metadata_value(element) })
    when Hash
      OpenTelemetry::AnyValue.new(raw.transform_values { |element| metadata_value(element) })
    when Time
      OpenTelemetry::AnyValue.new(raw.to_rfc3339)
    else
      OpenTelemetry::AnyValue.new(raw)
    end
  end

  def self.recording_span : OpenTelemetry::Trace::Span?
    context = OpenTelemetry::Context.current
    return if context.instrumentation_suppressed?

    span = OpenTelemetry::Trace.span(context)
    span if span.recording?
  rescue ex
    report_error(ex)
    nil
  end

  def self.record_entry(span, entry) : Nil
    OpenTelemetry::Context.suppress_instrumentation do
      span.add_event("Log.#{entry.severity.label}#{" - #{entry.source}" unless entry.source.empty?}", timestamp: entry.timestamp) do |event|
        apply_log_entry(entry, event)
      end
    end
  rescue ex
    report_error(ex)
  end

  private def self.report_error(ex)
    OpenTelemetry::Context.suppress_instrumentation do
      OpenTelemetry.handle_error(ex, "Could not record a log event")
    end
  end

  def write(entry : ::Log::Entry) : Nil
    return if Fiber.current.otel_recorded_log_entry == entry

    if span = self.class.recording_span
      self.class.record_entry(span, entry)
    end
  end
end
