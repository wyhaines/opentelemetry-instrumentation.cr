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
# `OpenTelemetry::Instrumentation.http_route = template`
# during request dispatch with the matched route template.
struct OpenTelemetry::InstrumentationDocumentation::CrystalHttpServer
end

OpenTelemetry::Instrumentation.unless_flag_enabled("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_HTTP_SERVER") do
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
          return if OpenTelemetry::Context.current.instrumentation_suppressed?

          Fiber.current.otel_http_server_request.try &.route = template
        end
      end

      module HTTP::Handler
        trace("call_next") do
          otel_context = OpenTelemetry::Context.current
          return previous_def if otel_context.instrumentation_suppressed?

          if next_handler = @next
            OpenTelemetry::Instrumentation::CrystalHttpServer::TRACER.in_span("Invoke handler #{next_handler.class.name}", context: otel_context) do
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
        alias Semantics = OpenTelemetry::Instrumentation::HttpSemantics

        @input : IO
        @output : IO
        @span : OpenTelemetry::Trace::Span?
        @token : OpenTelemetry::Context::Token?
        @handling = false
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

        def reading_next_request?(io)
          !@upgraded && !@handling && @input.same?(io)
        end

        def dispatch(&)
          @handling = true
          yield
        rescue ex
          record_exception(ex)
          raise ex
        ensure
          @handling = false
        end

        def writing?(io)
          !@span.nil? && @output.same?(io)
        end

        def start(request : HTTP::Request | HTTP::Status)
          return if OpenTelemetry::Context.current.instrumentation_suppressed?

          if request.is_a?(HTTP::Request)
            @span_method, attrs = request_attributes(request)
            parent = Semantics.extract(request.headers)
          else
            # A parser rejection has no request headers to extract.
            @span_method = "HTTP"
            attrs = OpenTelemetry::Attributes.build { |attributes| attributes["http.request.method"] = "_OTHER" }
            parent = OpenTelemetry::Context.root
          end
          @span = span = CrystalHttpServer::TRACER.start_span(@span_method, context: parent, kind: :server, attributes: attrs)
          @token = OpenTelemetry::Context.attach(OpenTelemetry::Trace.with_span(span, parent))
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
            span.error!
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
          if span = @span
            if ex = @exception
              Semantics.record_exception(span, ex)
            end
            span.end
          end
        ensure
          if token = @token
            OpenTelemetry::Context.detach(token)
          end
          @span = @token = @exception = nil
        end

        private def request_attributes(request)
          method = Semantics.request_method(request.method)
          attrs = OpenTelemetry::Attributes.build do |attributes|
            Semantics.record_method(attributes, method, request.method)
            Semantics.record_protocol(attributes, request.version)
            if user_agent = request.headers["User-Agent"]?
              attributes["user_agent.original"] = user_agent
            end
            if peer = @peer
              Semantics.record_peer(attributes, peer)
            end
            record_target(attributes, request)
          end
          {Semantics.method_name(method), attrs}
        rescue ex
          OpenTelemetry.handle_error(ex, "Could not compute HTTP server request attributes")
          {"HTTP", OpenTelemetry::Attributes::EMPTY}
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
          authority = target if Semantics.server_address(target.try(&.hostname))
          authority ||= Semantics.authority(forwarded["host"]?) ||
                        Semantics.authority(first_forwarded(headers["X-Forwarded-Host"]?)) ||
                        Semantics.authority(headers["Host"]?)
          if authority && (name = authority.hostname)
            span["server.address"] = name
            if port = authority.port
              span["server.port"] = port
            end
          elsif (local = @local).is_a?(Socket::IPAddress)
            span["server.address"] = local.address
            span["server.port"] = local.port
          end
        end

        private def record_client_address(span, forwarded, headers)
          for_value = forwarded["for"]? || first_forwarded(headers["X-Forwarded-For"]?)
          if address = Semantics.forwarded_ip(for_value) || socket_name(@peer)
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
        rescue URI::Error | ArgumentError | OverflowError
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
      end

      class HTTP::Request
        def self.from_io(io : IO, *, max_request_line_size : Int32 = HTTP::MAX_REQUEST_LINE_SIZE, max_headers_size : Int32 = HTTP::MAX_HEADERS_SIZE) : (HTTP::Request | HTTP::Status)?
          scope = Fiber.current.otel_http_server_request
          if !OpenTelemetry::Context.current.instrumentation_suppressed? && scope && scope.reading_next_request?(io)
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
          otel_context = OpenTelemetry::Context.current
          return previous_def if otel_context.instrumentation_suppressed?

          OpenTelemetry::Instrumentation::CrystalHttpServer::TRACER.in_span("HTTP::Server connection", context: otel_context) do |span|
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
            recording = !OpenTelemetry::Context.current.instrumentation_suppressed? && scope && scope.writing?(@io)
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
            if !OpenTelemetry::Context.current.instrumentation_suppressed? && scope && scope.writing?(@io)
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
            return yield if OpenTelemetry::Context.current.instrumentation_suppressed?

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
              parent = OpenTelemetry::Context.current
              scope = Fiber.current.otel_http_server_request
              if parent.instrumentation_suppressed? || !scope
                handler.call(context)
              else
                # Keep the request active through the stdlib's response and error handling.
                scope.dispatch do
                  OpenTelemetry::Instrumentation::CrystalHttpServer::TRACER.in_span("Invoke handler #{handler.class.name}", context: parent) do
                    handler.call(context)
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end

module OpenTelemetry::Instrumentation
  # Sets the matched route template on the active HTTP server span.
  def self.http_route=(route : String) : Nil
    {% if @type.has_constant?(:CrystalHttpServer) %}
      CrystalHttpServer.route = route
    {% end %}
  end
end
