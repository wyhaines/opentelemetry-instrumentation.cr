require "../instrument"
require "./http_client"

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
# * HTTP::Server::Response#write_headers and #upgrade
#
# Framework integrations can call
# `OpenTelemetry::Instrumentation::CrystalHttpServer.route = template`
# during request dispatch with the matched route template.
struct OpenTelemetry::InstrumentationDocumentation::CrystalHttpServer
end

unless_enabled?("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_HTTP_SERVER") do
  if_defined?(::HTTP::Server) do
    module OpenTelemetry::Instrumentation
      class CrystalHttpServer < OpenTelemetry::Instrumentation::Instrument
      end
    end

    if_version?(Crystal, :>=, "1.0.0") do
      class OpenTelemetry::Instrumentation::CrystalHttpServer
        # Updates the active server request span from inside a routing handler.
        # Pass the registered path template with parameter placeholders intact.
        def self.route=(template : String) : Nil
          Fiber.current.otel_http_server_request.try &.route = template
        end
      end

      module HTTP::Handler
        trace("call_next") do
          if next_handler = @next
            OpenTelemetry.in_span("Invoke handler #{next_handler.class.name}") do |_handler_span|
              previous_def
            end
          else
            previous_def
          end
        end
      end

      class Fiber
        property otel_http_server_request : OpenTelemetry::Instrumentation::CrystalHttpServer::RequestScope?
      end

      # :nodoc:
      class OpenTelemetry::Instrumentation::CrystalHttpServer::RequestScope
        alias TraceContext = OpenTelemetry::Propagation::TraceContext
        alias TraceParent = TraceContext::TraceParent
        alias Semantics = OpenTelemetry::Instrumentation::HttpSemantics

        @input : IO
        @output : IO
        @trace : OpenTelemetry::Trace?
        @span : OpenTelemetry::Span?
        @previous_trace : OpenTelemetry::Trace?
        @previous_span : OpenTelemetry::Span?
        @span_method = "HTTP"
        @upgraded = false
        @exception : Exception?

        getter peer : Socket::Address?
        getter local : Socket::Address?

        def initialize(@input, @output, @scheme : String)
          input = @input
          begin
            @peer = input.remote_address if input.responds_to?(:remote_address)
            @local = input.local_address if input.responds_to?(:local_address)
          rescue IO::Error
            # Address lookup is optional and the stdlib still owns the connection.
          end
        end

        def parsing?(io)
          !@upgraded && @input.same?(io) && (@span.nil? || @span == OpenTelemetry.current_span)
        end

        def writing?(io)
          !@span.nil? && @output.same?(io)
        end

        def start(request : HTTP::Request | HTTP::Status)
          trace = OpenTelemetry.trace_provider.trace
          fiber = Fiber.current
          @previous_trace = fiber.current_trace
          @previous_span = fiber.current_span
          @trace = fiber.current_trace = trace
          if request.is_a?(HTTP::Request)
            trace_request(trace, request)
          else
            @span = span = OpenTelemetry.in_span("HTTP")
            span.server!
            # The parser can reject a request before its method is known.
            span["http.request.method"] = "_OTHER"
          end
        end

        def route=(template)
          if (span = @span) && !template.empty?
            span["http.route"] = template
            span.name = "#{@span_method} #{template}"
          end
        end

        def record_status(code)
          return unless span = @span

          span["http.response.status_code"] = code
          if 500 <= code < 600 && !@exception
            span["error.type"] = code.to_s
            span.status.error!
          end
        end

        def record_exception(error)
          @exception ||= error if @span
        end

        def upgrade
          @upgraded = true
          finish
        end

        def finish
          return unless (trace = @trace) && (span = @span)

          @trace = @span = nil
          if ex = @exception
            Semantics.record_exception(span, ex)
            @exception = nil
          end
          trace.close_span(span)
        ensure
          if trace
            Fiber.current.current_trace = @previous_trace
            Fiber.current.current_span = @previous_span
          end
        end

        private def trace_request(trace, request)
          if parent = extract_parent(request.headers)
            trace.trace_id = parent.context.trace_id
            trace.span_context.trace_id = parent.context.trace_id
            trace.span_context.trace_state = parent.context.trace_state
          end

          method = Semantics.request_method(request.method)
          @span_method = Semantics.method_name(method)
          @span = span = OpenTelemetry.in_span(@span_method)
          span.server!
          if parent
            span.parent = parent
            span.context.parent_id = parent.span_id
          end
          Semantics.record_method(span, method, request.method)
          Semantics.record_protocol(span, request.version)
          headers = request.headers
          if user_agent = headers["User-Agent"]?
            span["user_agent.original"] = user_agent
          end

          if peer = @peer
            Semantics.record_peer(span, peer)
          end
          record_target(span, request)
        end

        private def record_target(span, request)
          headers = request.headers
          forwarded = forwarded_attributes(headers["Forwarded"]?)
          target = request_target(request)
          scheme = forwarded["proto"]? || first_forwarded(headers["X-Forwarded-Proto"]?)
          span["url.scheme"] = (scheme || target.try(&.scheme) || @scheme).downcase
          if target
            span["url.path"] = target.path
            if query = target.query
              span["url.query"] = Semantics.redact_query(query)
            end
          end

          record_server_address(span, target, forwarded, headers)
          record_client_address(span, forwarded, headers)
        end

        private def record_server_address(span, target, forwarded, headers)
          authority = target if target.try(&.hostname).presence
          authority ||= Semantics.authority(forwarded["host"]?) ||
                        Semantics.authority(first_forwarded(headers["X-Forwarded-Host"]?)) ||
                        Semantics.authority(headers["Host"]?)
          if authority && (name = authority.hostname)
            span["server.address"] = name
            if port = authority.port
              span["server.port"] = port
            end
          elsif (local = @local) && (address = socket_name(local))
            span["server.address"] = address
            span["server.port"] = local.port if local.is_a?(Socket::IPAddress)
          end
        end

        private def record_client_address(span, forwarded, headers)
          for_value = forwarded["for"]? || first_forwarded(headers["X-Forwarded-For"]?)
          client = if for_value && !for_value.compare("unknown", case_insensitive: true).zero? && !for_value.starts_with?('_')
                     Semantics.authority(for_value).try(&.hostname) ||
                       (for_value if Socket::IPAddress.valid?(for_value))
                   end
          if address = client || socket_name(@peer)
            span["client.address"] = address
          end
        end

        private def request_target(request)
          resource = request.resource
          if resource.matches?(/\A[a-z][a-z\d+.-]*:\/\//i)
            Semantics.parse_url(resource)
          else
            request.uri
          end
        rescue URI::Error | ArgumentError
          nil
        end

        private def socket_name(address)
          case address
          when Socket::IPAddress   then address.address
          when Socket::UNIXAddress then address.path
          end
        end

        private def first_forwarded(value)
          value.try(&.partition(',').first.strip.presence)
        end

        private def forwarded_attributes(value)
          attributes = {} of String => String
          if first = first_forwarded(value)
            first.split(';').each do |parameter|
              name, _, value = parameter.partition('=')
              if entry = value.strip.strip('"').presence
                attributes[name.strip.downcase] = entry
              end
            end
          end
          attributes
        end

        private def extract_parent(headers)
          header = headers["traceparent"]?
          return unless header && TraceParent.valid?(header)

          # The SDK extracts into the current span when no explicit context is given.
          parent = OpenTelemetry::Span.new("HTTP remote parent")
          fiber = Fiber.current
          previous_span = fiber.current_span
          fiber.current_span = parent
          begin
            if (context = TraceContext.new.extract(headers)).is_a?(OpenTelemetry::SpanContext) && context.valid?
              parent.is_recording = false
              context.remote = true
              context.trace_flags = TraceParent.from_string(header).trace_flags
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
      end

      class HTTP::Server
        trace("handle_client") do
          OpenTelemetry.in_span("HTTP::Server connection") do |span|
            begin
              if io.responds_to?(:remote_address)
                OpenTelemetry::Instrumentation::HttpSemantics.record_peer(span, io.remote_address)
              end
            rescue IO::Error
              # Let the stdlib handle and close the connection.
            end
            previous_def
          end
        end

        class Response
          trace("write_headers") do
            scope = Fiber.current.otel_http_server_request
            recording = scope && scope.writing?(@io)
            begin
              result = previous_def
              scope.try &.record_status(status_code) if recording
              result
            rescue ex
              scope.try &.record_exception(ex) if recording
              raise ex
            end
          end

          def upgrade(&block : IO ->) : Nil
            scope = Fiber.current.otel_http_server_request
            if scope && scope.writing?(@io)
              previous_def do |io|
                scope.upgrade
                block.call(io)
              end
            else
              previous_def(&block)
            end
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
              with_request_tracing(io, io) { previous_def }
            end
          {% else %}
            def process(input : IO, output : IO) : Nil
              with_request_tracing(input, output) { previous_def }
            end
          {% end %}

          private def with_request_tracing(input, output, &)
            fiber = Fiber.current
            previous_scope = fiber.otel_http_server_request
            scheme = "http"
            {% unless flag?(:without_openssl) %}
              scheme = "https" if input.is_a?(OpenSSL::SSL::Socket)
            {% end %}
            scope = OpenTelemetry::Instrumentation::CrystalHttpServer::RequestScope.new(input, output, scheme)
            fiber.otel_http_server_request = scope
            begin
              yield
            rescue ex
              scope.record_exception(ex)
              raise ex
            ensure
              fiber.otel_http_server_request = previous_scope
              scope.finish
            end
          end

          private def instrument_handler(handler) : HTTP::Handler::HandlerProc
            ->(context : Context) do
              # The stdlib catches this exception and may send a different status.
              # Hold it until the actual response status is available.
              error = nil
              OpenTelemetry.in_span("Invoke handler #{handler.class.name}") do |_span|
                handler.call(context)
              rescue ex
                error = ex
              end
              if ex = error
                Fiber.current.otel_http_server_request.try &.record_exception(ex)
                raise ex
              end
            end
          end
        end
      end
    end
  end
end
