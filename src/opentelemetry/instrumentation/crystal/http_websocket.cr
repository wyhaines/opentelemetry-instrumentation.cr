require "../instrument"

# # OpenTelemetry::Instrumentation::CrystalHttpWebSocket
#
# ### Instruments
#
#   * HTTP::WebSocket
#
# ### Reference: [https://crystal-lang.org/api/1.4.0/HTTP/WebSocket.html](https://crystal-lang.org/api/1.4.0/HTTP/WebSocket.html)
#
# Traces WebSocket sends and frame handling while the standard library
# manages message assembly, callbacks, and protocol validation.
#
# ## Configuration
#
# - `OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_HTTP_WEBSOCKET`
#
#   If set, this will **disable** the `HTTP::WebSocket` instrumentation.
#
# - `OTEL_CRYSTAL_HTTP_WEBSOCKET_CAPTURE_MESSAGES`
#
#   If set, text message payloads are recorded in the `message` attribute. By default only
#   `message.size` is recorded, since payloads can carry credentials or personal data.
#
# ## Version Restrictions
#
# * Crystal >= 1.0.0
#
# ## Methods Affected
#
# - `HTTP::WebSocket#run` or `HTTP::WebSocket#receive?`, depending on Crystal version
# - `HTTP::WebSocket::Protocol#receive` during those operations
# - `HTTP::WebSocket#send`, `#ping`, `#pong`, `#stream`, and `#close`
#
struct OpenTelemetry::InstrumentationDocumentation::CrystalHttpWebSocket
end

unless_disabled?("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_HTTP_WEBSOCKET") do
  if_defined?(::HTTP::WebSocket) do
    # This exists to record the instrumentation in the OpenTelemetry::Instrumentation::Registry,
    # which may be used by other code/tools to introspect the installed instrumentation.
    # :nodoc:
    module OpenTelemetry::Instrumentation
      class CrystalHttpWebSocket < OpenTelemetry::Instrumentation::Instrument
        # Message payloads can hold anything, so they are recorded only when
        # `OTEL_CRYSTAL_HTTP_WEBSOCKET_CAPTURE_MESSAGES` is set. Their size is
        # always recorded.
        def self.capture_messages? : Bool
          !ENV["OTEL_CRYSTAL_HTTP_WEBSOCKET_CAPTURE_MESSAGES"]?.nil?
        end

        def self.record_message(span, message, binary : Bool = false) : Nil
          case message
          when Nil
          when Bytes
            span["message.size"] = message.size
            span["message"] = binary ? "[BINARY DATA]" : String.new(message) if capture_messages?
          else
            text = message.to_s
            span["message.size"] = text.bytesize
            span["message"] = binary ? "[BINARY DATA]" : text if capture_messages?
          end
        end
      end
    end

    if_version?(Crystal, :>=, "1.0.0") do
      class Fiber
        property otel_websocket_receiver : OpenTelemetry::Instrumentation::CrystalHttpWebSocket::Receiver?
      end

      class OpenTelemetry::Instrumentation::CrystalHttpWebSocket::Receiver
        getter protocol : HTTP::WebSocket::Protocol
        @span : OpenTelemetry::Span?
        @trace : OpenTelemetry::Trace?

        def initialize(@protocol)
        end

        def trace_frame(info, buffer)
          span = OpenTelemetry.in_span("HTTP::WebSocket handle #{info.opcode.to_s.downcase}")
          @span = span
          @trace = OpenTelemetry::Trace.current_trace
          span.server!
          unless info.opcode.continuation?
            OpenTelemetry::Instrumentation::CrystalHttpWebSocket.record_message(span, buffer[0, info.size], binary: info.opcode.binary?)
          end
        end

        def finish_frame(error : Exception? = nil)
          return unless (trace = @trace) && (span = @span)

          @span = @trace = nil
          if error && !error.span_status_message_set?
            span.status.error!(error.message)
            span.add_event("exception") do |event|
              event["exception.type"] = error.class.name
              event["exception.message"] = error.message.to_s
              event["exception.backtrace"] = error.backtrace.join("\n")
            end
          end
          trace.close_span(span)
        end
      end

      class HTTP::WebSocket::Protocol
        trace("receive") do
          receiver = Fiber.current.otel_websocket_receiver
          if receiver && receiver.protocol.same?(self)
            # The previous frame's callbacks have returned before the next read.
            receiver.finish_frame
            info = previous_def
            receiver.trace_frame(info, buffer)
            info
          else
            previous_def
          end
        end
      end

      class HTTP::WebSocket
        # Newer Crystal implements #run in terms of #receive?.
        {% if @type.methods.any? { |method| method.name == "receive?" } %}
          trace("receive?") do
            trace_received_frames { previous_def }
          end
        {% else %}
          trace("run") do
            trace_received_frames { previous_def }
          end
        {% end %}

        private def trace_received_frames(&)
          fiber = Fiber.current
          previous_receiver = fiber.otel_websocket_receiver
          receiver = OpenTelemetry::Instrumentation::CrystalHttpWebSocket::Receiver.new(@ws)
          fiber.otel_websocket_receiver = receiver
          error = nil
          begin
            yield
          rescue ex
            error = ex
            raise ex
          ensure
            fiber.otel_websocket_receiver = previous_receiver
            receiver.finish_frame(error)
          end
        end

        trace("send") do
          OpenTelemetry.in_span("HTTP::WebSocket do send") do |span|
            span.client!
            OpenTelemetry::Instrumentation::CrystalHttpWebSocket.record_message(span, message, binary: message.is_a?(Bytes))
            previous_def
          end
        end

        trace("ping") do
          OpenTelemetry.in_span("HTTP::WebSocket do ping") do |span|
            span.client!
            OpenTelemetry::Instrumentation::CrystalHttpWebSocket.record_message(span, message, binary: message.is_a?(Bytes))
            previous_def
          end
        end

        trace("pong") do
          OpenTelemetry.in_span("HTTP::WebSocket do pong") do |span|
            span.client!
            OpenTelemetry::Instrumentation::CrystalHttpWebSocket.record_message(span, message, binary: message.is_a?(Bytes))
            previous_def
          end
        end

        trace("stream") do
          OpenTelemetry.in_span("HTTP::WebSocket do stream") do |span|
            span.client!
            span["message.binary"] = binary
            previous_def
          end
        end

        trace("close") do
          OpenTelemetry.in_span("HTTP::WebSocket do close") do |span|
            span.client!
            span["close_code"] = code.to_s
            OpenTelemetry::Instrumentation::CrystalHttpWebSocket.record_message(span, message)
            previous_def
          end
        end
      end
    end
  end
end
