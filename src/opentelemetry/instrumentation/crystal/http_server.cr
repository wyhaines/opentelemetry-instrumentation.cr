require "../instrument"

# # OpenTelemetry::Instrumentation::CrystalHttpServer
#
# ### Instruments:
#
#   * HTTP::Server
#   * HTTP::Handler
#   * HTTP::RequestProcessor
#
# ### Reference: [https://crystal-lang.org/api/latest/HTTP/Server.html](https://crystal-lang.org/api/latest/HTTP/Server.html)
#
# The **HTTP::Server** implementation, provided in the Crystal standard library, is utilized by
# most Crystal web frameworks. It provides a simple HTTP 1.x compliant server that applications
# can use to receive requests and to issue responses.
#
# The OpenTelemetry instrumentation of **HTTP::Server** will generate traces for each request, from
# the start to the end of it's handling.
#
# ## Configuration
#
# - `OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_HTTP_SERVER`
#
#   If set, this will **disable** the `HTTP::WebServer` instrumentation.
#
# ## Version Restrictions
#
# * Crystal >= 1.0.0
#
# ## Methods Affected
#
# * HTTP::Server#handle_client
# * HTTP::Handler#call_next
# * HTTP::Server::RequestProcessor#process and #initialize
# * HTTP::Request.from_io during request processing
struct OpenTelemetry::InstrumentationDocumentation::CrystalHttpServer
end

unless_disabled?("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_HTTP_SERVER") do
  if_defined?(::HTTP::Server) do
    # :nodoc:
    module OpenTelemetry::Instrumentation
      class CrystalHttpServer < OpenTelemetry::Instrumentation::Instrument
      end
    end

    if_version?(Crystal, :>=, "1.0.0") do
      module HTTP::Handler
        trace("call_next") do
          if next_handler = @next
            OpenTelemetry.in_span("Invoke handler #{next_handler.class.name}") do |_handler_span|
              previous_def
            end
          else
            span = OpenTelemetry::Trace.current_span
            span["http.status_code"] = HTTP::Status::NOT_FOUND.value if span
            previous_def
          end
        end
      end

      class Fiber
        property otel_http_server_request : OpenTelemetry::Instrumentation::CrystalHttpServer::RequestScope?
      end

      class OpenTelemetry::Instrumentation::CrystalHttpServer::RequestScope
        alias TraceParent = OpenTelemetry::Propagation::TraceContext::TraceParent

        @input : IO
        property response : HTTP::Server::Response?
        @trace : OpenTelemetry::Trace?
        @span : OpenTelemetry::Span?
        @previous_trace : OpenTelemetry::Trace?
        @previous_span : OpenTelemetry::Span?

        def initialize(@input)
        end

        def parsing?(io)
          @input.same?(io) && !@response.try(&.upgrade_handler) &&
            (@span.nil? || @span == OpenTelemetry.current_span)
        end

        def start(request : HTTP::Request | HTTP::Status)
          trace = OpenTelemetry.trace_provider.trace
          fiber = Fiber.current
          @previous_trace = fiber.current_trace
          @previous_span = fiber.current_span
          # Each request has its own trace, even on a reused connection.
          @trace = fiber.current_trace = trace
          if request.is_a?(HTTP::Request)
            trace_request(trace, request)
          else
            @span = span = OpenTelemetry.in_span("ERROR #{request.code}")
            span.server!
            span["http.status_code"] = request.code
            span.add_event("Malformed Request or Error") { |event| event["http.status_code"] = request.code }
            span.status.error!("Malformed Request or Error: #{request.code} -> #{request.description}")
          end
        end

        def finish
          return unless trace = @trace

          @trace = nil
          return unless span = @span

          @span = nil
          if (response = @response) && response.status_code >= 400
            span.status.error!("HTTP Error: #{response.status.code} -> #{response.status.description}")
          end
          trace.close_span(span)
        ensure
          if trace
            Fiber.current.current_trace = @previous_trace
            Fiber.current.current_span = @previous_span
            @response = nil
          end
        end

        private def trace_request(trace, request)
          if parent = extract_parent(request.headers)
            trace.trace_id = parent.context.trace_id
            trace.span_context.trace_id = parent.context.trace_id
            trace.span_context.trace_state = parent.context.trace_state
            request.headers.delete("traceparent")
            request.headers.delete("tracestate")
          end

          path = request_path(request)
          @span = span = OpenTelemetry.in_span("#{request.method} #{path || request.resource}")
          span.server!
          if parent
            span.parent = parent
            span.context.parent_id = parent.span_id
            span["parentId"] = parent.span_id.hexstring
            span["parent.id"] = parent.span_id.hexstring
          end
          span["http.host"] = request.hostname.to_s
          span["http.method"] = request.method
          span["http.flavor"] = request.version.split("/").last
          if path
            span["http.scheme"] = request.scheme
            span["http.url"] = request.full_url
          end
          if length = content_length(request)
            span["http.response_content_length"] = length
          end
          span["guid"] = span.span_id.hexstring
        end

        private def request_path(request)
          request.path
        rescue URI::Error
        end

        private def content_length(request)
          request.content_length
        rescue ArgumentError | OverflowError
        end

        private def extract_parent(headers)
          header = headers["traceparent"]?
          return unless header && TraceParent.valid?(header)

          # The SDK extracts into the current span when no explicit context is given.
          parent = OpenTelemetry::Span.new("Phantom Parent")
          fiber = Fiber.current
          previous_span = fiber.current_span
          fiber.current_span = parent
          begin
            if (context = OpenTelemetry::Propagation::TraceContext.new.extract(headers)).is_a?(OpenTelemetry::SpanContext) && context.valid?
              parent.is_recording = false
              parent.context = context
              parent
            end
          rescue ArgumentError
            # A malformed tracing header does not affect HTTP request processing.
          ensure
            fiber.current_span = previous_span
          end
        end
      end

      class HTTP::Request
        def self.from_io(io : IO, *, max_request_line_size : Int32 = HTTP::MAX_REQUEST_LINE_SIZE, max_headers_size : Int32 = HTTP::MAX_HEADERS_SIZE) : (HTTP::Request | HTTP::Status)?
          scope = Fiber.current.otel_http_server_request
          if scope && scope.parsing?(io)
            # Finish the previous request before a keep-alive read can block.
            scope.finish
            request = previous_def
            scope.start(request) if request
            request
          else
            previous_def
          end
        end

        def full_url
          local_addr = local_address
          port = if local_addr && local_addr.is_a?(Socket::IPAddress)
                   ":#{local_addr.port}"
                 else
                   ""
                 end
          "#{scheme}://#{hostname}#{port}#{resource}"
        end

        def scheme
          if u = uri
            u.scheme.to_s.empty? ? version.split("/").first.downcase : u.scheme.to_s.downcase
          else
            ""
          end
        end
      end

      class HTTP::Server
        trace("handle_client") do
          OpenTelemetry.in_span("HTTP::Server connection") do |span|
            span.server!
            begin
              if io.responds_to?(:remote_address) && (remote_addr = io.remote_address).is_a?(Socket::IPAddress)
                span["net.peer.ip"] = remote_addr.address
                span["net.peer.port"] = remote_addr.port
              end
              if io.responds_to?(:local_address) && (local_addr = io.local_address).is_a?(Socket::IPAddress)
                span["http.host"] = local_addr.address
              end
            rescue IO::Error
              # Let the stdlib handle and close the connection.
            end
            previous_def
          end
        end

        class RequestProcessor
          def initialize(handler : HTTP::Handler | HTTP::Handler::HandlerProc)
            previous_def(instrument_handler(handler))
          end

          def initialize(&handler : HTTP::Handler::HandlerProc)
            previous_def(&instrument_handler(handler))
          end

          # Newer Crystal delegates the two-IO overload to the single-IO overload.
          {% if @type.methods.any? { |method| method.name == "process" && method.args.size == 1 } %}
            def process(io : IO) : Nil
              with_request_tracing(io) { previous_def }
            end
          {% else %}
            def process(input : IO, output : IO) : Nil
              with_request_tracing(input) { previous_def }
            end
          {% end %}

          private def with_request_tracing(input, &)
            fiber = Fiber.current
            previous_scope = fiber.otel_http_server_request
            scope = OpenTelemetry::Instrumentation::CrystalHttpServer::RequestScope.new(input)
            fiber.otel_http_server_request = scope
            begin
              yield
            ensure
              fiber.otel_http_server_request = previous_scope
              scope.finish
            end
          end

          private def instrument_handler(handler) : HTTP::Handler::HandlerProc
            ->(context : Context) do
              Fiber.current.otel_http_server_request.try &.response = context.response
              request_span = OpenTelemetry.current_span
              error = nil
              OpenTelemetry.in_span("Invoke handler #{handler.class.name}") do |span|
                handler.call(context)
              rescue ex
                error = ex
                span.add_event("exception") do |event|
                  event["exception.type"] = ex.class.name
                  event["exception.message"] = ex.message.to_s
                  event["exception.backtrace"] = ex.backtrace.join("\n")
                end
              end
              if ex = error
                if request_span && !ex.is_a?(ClientError)
                  request_span.status.error!(ex.message.to_s)
                  unless context.response.closed? || context.response.wrote_headers?
                    request_span["http.status_code"] = HTTP::Status::INTERNAL_SERVER_ERROR.value
                  end
                end
                raise ex
              end
            end
          end
        end
      end
    end
  end
end
