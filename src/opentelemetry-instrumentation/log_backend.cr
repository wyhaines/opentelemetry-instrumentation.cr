require "opentelemetry-api"
require "log"
require "log/backend"

# # OpenTelemetry::Instrumentation::LogBackend
#
# Provides a simple implementation of `Log::Backend`.
#
# If a `Log` call takes place within a span, the log and its context are added as an event.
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
    entry.context.each { |key, value| event[key.to_s] = metadata_value(value) }
    entry.data.each { |key, value| event[key.to_s] = metadata_value(value) }
    event["message"] = String.build { |io| ::Log::ShortFormat.format(entry, io) }
    if exception = entry.exception
      event["exception"] = exception.to_s
      if backtrace = exception.backtrace?.try(&.join('\n'))
        event["backtrace"] = backtrace
      end
    end
    event["source"] = entry.source if !entry.source.empty?
    event["timestamp"] = entry.timestamp.to_s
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

  def self.record_result(span, emitter, result, *, exception)
    return result if result.nil? && exception.nil?

    entry = result.is_a?(::Log::Entry) ? result : emitter.emit(result.to_s)
    record_entry(span, entry)
    entry
  end

  def self.record_entry(span, entry) : Nil
    OpenTelemetry::Context.suppress_instrumentation do
      span.add_event("Log.#{entry.severity.label}#{" - #{entry.source}" unless entry.source.empty?}") do |event|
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
    if span = self.class.recording_span
      self.class.record_entry(span, entry)
    end
  end
end
