require "../instrument"
require "../configuration"
require "./http_client"

# # OpenTelemetry::Instrumentation::CrystalHttpWebSocket
#
# ### Instruments
#
#   * HTTP::WebSocket
#
# ### Reference: [https://crystal-lang.org/api/1.4.0/HTTP/WebSocket.html](https://crystal-lang.org/api/1.4.0/HTTP/WebSocket.html)
#
# Traces WebSocket upgrades as HTTP client requests. After the upgrade,
# sends and receive callbacks produce internal spans. The standard library
# handles message assembly and protocol validation.
#
# ## Configuration
#
# - `OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_HTTP_WEBSOCKET`
#
#   If set, this will **disable** the `HTTP::WebSocket` instrumentation.
#
# - `OTEL_CRYSTAL_HTTP_WEBSOCKET_CAPTURE_MESSAGES`
#
#   If set, text message payloads are recorded in `websocket.message.payload`.
#   Message sizes are recorded in `websocket.message.size`.
#
# ## Version Restrictions
#
# * Crystal >= 1.0.0
#
# ## Methods Affected
#
# - `HTTP::WebSocket.new` during the client handshake
# - `HTTP::Request#to_io` during the client handshake
# - `HTTP::WebSocket#on_message`, `#on_binary`, `#on_ping`, `#on_pong`, and `#on_close`
# - `HTTP::WebSocket#send`, `#ping`, `#pong`, `#stream`, and `#close`
#
struct OpenTelemetry::InstrumentationDocumentation::CrystalHttpWebSocket
end

OpenTelemetry::Instrumentation.unless_flag_enabled("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_HTTP_WEBSOCKET") do
  if_defined?(::HTTP::WebSocket) do
    # :nodoc:
    module OpenTelemetry::Instrumentation
      class CrystalHttpWebSocket < OpenTelemetry::Instrumentation::Instrument
        alias Semantics = HttpSemantics

        def self.trace_handshake(host, path, port, tls, original_uri : URI? = nil, &)
          context = OpenTelemetry::Context.current
          return yield if context.instrumentation_suppressed?

          scheme = tls ? "https" : "http"
          default_port = tls ? 443 : 80
          address = URI.unwrap_ipv6(host)
          target = original_uri || Semantics.parse_url(path)
          uri = URI.new(scheme: scheme, host: address, port: port, path: target.try(&.path.presence) || "/",
            query: target.try(&.query), user: original_uri.try(&.user), password: original_uri.try(&.password),
            fragment: target.try(&.fragment))
          Semantics::ClientExchange.trace(TRACER, "GET", address, port || default_port, uri, context) do |exchange|
            fiber = Fiber.current
            previous_handshake = fiber.otel_websocket_handshake
            fiber.otel_websocket_handshake = exchange
            begin
              yield
            ensure
              fiber.otel_websocket_handshake = previous_handshake
            end
          end
        end

        def self.trace_operation(name, message = nil, *, binary : Bool = false, close_code = nil, is_binary : Bool? = nil, &)
          context = OpenTelemetry::Context.current
          return yield if context.instrumentation_suppressed?

          attrs = OpenTelemetry::Attributes.build do |attributes|
            if message
              attributes["crystal.websocket.message.size"] = message.is_a?(String) ? message.bytesize : message.size
              if OpenTelemetry::Instrumentation.flag_enabled?(ENV["OTEL_CRYSTAL_HTTP_WEBSOCKET_CAPTURE_MESSAGES"]?)
                attributes["crystal.websocket.message.payload"] = binary ? "[BINARY DATA]" : message.to_s
              end
            end
            if code = close_code
              attributes["crystal.websocket.close.code"] = code.to_i
            end
            attributes["crystal.websocket.message.binary"] = is_binary unless is_binary.nil?
          end
          TRACER.in_span(name, context: context, attributes: attrs, record_exception: false) do |span|
            yield
          rescue ex
            Semantics.record_exception(span, ex)
            raise ex
          end
        end
      end
    end

    if_version?(Crystal, :>=, "1.0.0") do
      {% unless OpenTelemetry::Instrumentation.has_constant?(:CrystalHttpClient) %}
        OpenTelemetry::Instrumentation::HttpSemantics.install_response_hook
      {% end %}

      class Fiber
        property otel_websocket_handshake : OpenTelemetry::Instrumentation::HttpSemantics::ClientExchange?
      end

      class HTTP::Request
        trace("to_io") do
          exchange = Fiber.current.otel_websocket_handshake
          if !OpenTelemetry::Context.current.instrumentation_suppressed? && exchange && exchange.input.nil? && method == "GET" && headers.has_key?("Sec-WebSocket-Key")
            exchange.attach_input(io)
            OpenTelemetry::Instrumentation::HttpSemantics.inject(self, OpenTelemetry::Context.current)
          end
          previous_def
        end
      end

      class HTTP::WebSocket
        def self.new(host : String, path : String, port : Int32? = nil, tls : HTTP::Client::TLSContext = nil, headers : HTTP::Headers = HTTP::Headers.new) : self
          OpenTelemetry::Instrumentation::CrystalHttpWebSocket.trace_handshake(host, path, port, tls) { previous_def }
        end

        def self.new(uri : URI | String, headers : HTTP::Headers = HTTP::Headers.new) : self
          return previous_def if OpenTelemetry::Context.current.instrumentation_suppressed?

          target = uri.is_a?(URI) ? uri : OpenTelemetry::Instrumentation::HttpSemantics.parse_url(uri)
          if target && (host = target.hostname.presence)
            tls = target.scheme.in?("wss", "https")
            OpenTelemetry::Instrumentation::CrystalHttpWebSocket.trace_handshake(host, target.request_target, target.port, tls, target) { previous_def }
          else
            previous_def
          end
        end

        {% for entry in [
                          {"on_message", "text", "String"},
                          {"on_binary", "binary", "Bytes"},
                          {"on_ping", "ping", "String"},
                          {"on_pong", "pong", "String"},
                        ] %}
          def {{ entry[0].id }}(&callback : {{ entry[2].id }} ->) : Proc({{ entry[2].id }}, Nil)
            previous_def do |message|
              OpenTelemetry::Instrumentation::CrystalHttpWebSocket.trace_operation(
                {{ "HTTP::WebSocket handle #{entry[1].id}" }}, message, binary: {{ entry[1] == "binary" }}
              ) { callback.call(message) }
            end
            callback
          end
        {% end %}

        def on_close(&callback : CloseCode, String ->) : Proc(CloseCode, String, Nil)
          previous_def do |code, message|
            OpenTelemetry::Instrumentation::CrystalHttpWebSocket.trace_operation(
              "HTTP::WebSocket handle close", message, close_code: code
            ) { callback.call(code, message) }
          end
          callback
        end

        trace("send") do
          OpenTelemetry::Instrumentation::CrystalHttpWebSocket.trace_operation(
            "HTTP::WebSocket do send", message, binary: message.is_a?(Bytes)
          ) { previous_def }
        end

        trace("ping") do
          OpenTelemetry::Instrumentation::CrystalHttpWebSocket.trace_operation(
            "HTTP::WebSocket do ping", message, binary: message.is_a?(Bytes)
          ) { previous_def }
        end

        trace("pong") do
          OpenTelemetry::Instrumentation::CrystalHttpWebSocket.trace_operation(
            "HTTP::WebSocket do pong", message, binary: message.is_a?(Bytes)
          ) { previous_def }
        end

        trace("stream") do
          OpenTelemetry::Instrumentation::CrystalHttpWebSocket.trace_operation("HTTP::WebSocket do stream", is_binary: binary) { previous_def }
        end

        trace("close") do
          return previous_def if OpenTelemetry::Context.current.instrumentation_suppressed?

          close_code = code || (CloseCode::NormalClosure if message)
          OpenTelemetry::Instrumentation::CrystalHttpWebSocket.trace_operation(
            "HTTP::WebSocket do close", message, close_code: close_code
          ) { previous_def }
        end
      end
    end
  end
end
