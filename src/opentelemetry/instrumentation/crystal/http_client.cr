require "../instrument"

# # OpenTelemetry::Instrumentation::CrystalHttpClient
#
# ### Instruments
#
#   * HTTP::Client
#
# ### Reference: [https://crystal-lang.org/api/1.4.1/HTTP/Client.html](https://crystal-lang.org/api/1.4.1/HTTP/Client.html)
#
# Traces HTTP requests, new connections, and TLS negotiation.
#
# ## Configuration
#
# - `OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_HTTP_CLIENT`
#
#   If set, this will **disable** the instrumentation.
#
# ## Version Restrictions
#
# * Crystal >= 1.0.0
#
# ## Methods Affected
#
# - `HTTP::Client#around_exec`
# - `HTTP::Client#io`
# - `HTTP::Client::Response.from_io?` during instrumented exchanges
# - `OpenSSL::SSL::Socket::Client#initialize` during HTTP client connections
#
struct OpenTelemetry::InstrumentationDocumentation::CrystalHttpClient
end

# :nodoc:
module OpenTelemetry::Instrumentation::HttpSemantics
  KNOWN_METHODS        = %w[CONNECT DELETE GET HEAD OPTIONS PATCH POST PUT QUERY TRACE]
  SENSITIVE_QUERY_KEYS = %w[X-Amz-Signature X-Amz-Credential X-Amz-Security-Token AWSAccessKeyId Signature sig X-Goog-Signature]

  def self.request_method(method)
    known = ENV["OTEL_INSTRUMENTATION_HTTP_KNOWN_METHODS"]?.try(&.split(','))
    (known || KNOWN_METHODS).includes?(method) ? method : "_OTHER"
  end

  def self.method_name(method)
    method == "_OTHER" ? "HTTP" : method
  end

  def self.record_method(span, method, original)
    span["http.request.method"] = method
    span["http.request.method_original"] = original if method == "_OTHER"
  end

  def self.parse_url(value)
    URI.parse(value)
  rescue URI::Error | ArgumentError
    nil
  end

  def self.authority(value)
    return unless value && (uri = parse_url("//#{value}"))
    return if uri.user || uri.password || uri.query || uri.fragment || !uri.path.empty?
    return unless uri.hostname.presence

    uri
  end

  def self.redact_query(query)
    query.split('&').map do |parameter|
      key, separator, _ = parameter.partition('=')
      if !separator.empty? && SENSITIVE_QUERY_KEYS.includes?(URI.decode_www_form(key))
        "#{key}=REDACTED"
      else
        parameter
      end
    end.join('&')
  end

  def self.redact_url(uri)
    clean = uri.dup
    clean.user = "REDACTED" if clean.user
    clean.password = "REDACTED" if clean.password
    if query = clean.query
      clean.query = redact_query(query)
    end
    clean.to_s
  end

  def self.record_protocol(span, version)
    protocol, _, number = version.partition('/')
    return if number.empty?

    span["network.protocol.version"] = number
    span["network.protocol.name"] = protocol.downcase unless protocol == "HTTP"
  end

  def self.record_exception(span, exception)
    span["error.type"] = exception.class.name
    span.record_exception(exception)
    span.error!(exception.message)
  end

  def self.inject(headers, context)
    prop = OpenTelemetry.propagator
    prop.fields.each { |field| headers.delete(field) }
    prop.inject(headers, context)
  rescue ex
    OpenTelemetry.handle_error(ex, "Could not inject HTTP propagation headers")
  end

  def self.extract(headers)
    OpenTelemetry.propagator.extract(headers, OpenTelemetry::Context.root)
  rescue ex
    OpenTelemetry.handle_error(ex, "Could not extract HTTP propagation headers")
    OpenTelemetry::Context.root
  end

  def self.record_peer(span, address)
    case address
    when Socket::IPAddress
      span["network.peer.address"] = address.address
      span["network.peer.port"] = address.port
    when Socket::UNIXAddress
      span["network.peer.address"] = address.path
    end
  end

  class ClientExchange
    @span : OpenTelemetry::Trace::Span
    property input : IO?
    property client_id : UInt64?
    property? reading_response = false
    @status_code : Int32?

    def initialize(@span)
    end

    def self.trace(tracer, original_method, address, port, uri, context, &)
      method = HttpSemantics.request_method(original_method)
      attrs = OpenTelemetry::Attributes.build do |attributes|
        HttpSemantics.record_method(attributes, method, original_method)
        attributes["server.address"] = address if address
        attributes["server.port"] = port
        attributes["url.full"] = HttpSemantics.redact_url(uri) if uri
      end
      tracer.in_span(HttpSemantics.method_name(method), kind: :client, context: context, attributes: attrs, record_exception: false) do |span|
        fiber = Fiber.current
        previous_exchange = fiber.otel_http_client_exchange
        exchange = new(span)
        fiber.otel_http_client_exchange = exchange
        begin
          result = yield exchange
          exchange.finish_response
          result
        rescue ex
          exchange.finish_response(failed: true)
          HttpSemantics.record_exception(span, ex)
          raise ex
        ensure
          fiber.otel_http_client_exchange = previous_exchange
        end
      end
    end

    def attach_input(io)
      return if @input.same?(io)

      @input = io
      if io.responds_to?(:remote_address)
        HttpSemantics.record_peer(@span, io.remote_address)
      end
    rescue IO::Error
      # The exchange itself still owns the socket error.
    end

    def record_response(response)
      @status_code = response.status_code
      HttpSemantics.record_protocol(@span, response.version)
    end

    def finish_response(*, failed = false)
      if code = @status_code
        @span["http.response.status_code"] = code
        if !failed && 400 <= code < 600
          @span["error.type"] = code.to_s
          @span.error!
        end
      end
    end
  end
end

class Fiber
  property otel_http_client_exchange : OpenTelemetry::Instrumentation::HttpSemantics::ClientExchange?
end

module OpenTelemetry::Instrumentation::HttpSemantics
  macro install_response_hook
    # The buffered and streaming parsers both delegate here. The scope is also used
    # by the stdlib WebSocket handshake, which parses HTTP without an HTTP::Client.
    class HTTP::Client::Response
      def self.from_io?(io, ignore_body = false, decompress = true, &block)
        exchange = Fiber.current.otel_http_client_exchange
        if !OpenTelemetry::Context.current.instrumentation_suppressed? && exchange && exchange.input.same?(io) && !exchange.reading_response?
          exchange.reading_response = true
          begin
            previous_def(io, ignore_body, decompress) do |response|
              exchange.record_response(response) if response
              yield response
            end
          ensure
            exchange.reading_response = false
          end
        else
          previous_def(io, ignore_body, decompress) { |response| yield response }
        end
      end
    end
  end
end

# This allows opt-out of specific instrumentation at compile time, via environment variables.
# Refer to https://wyhaines.github.io/defined.cr/ for details about all supported check types.
unless_enabled?("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_HTTP_CLIENT") do
  if_defined?(::HTTP::Client) do
    # This exists to record the instrumentation in the OpenTelemetry::Instrumentation::Registry,
    # which may be used by other code/tools to introspect the installed instrumentation.
    # :nodoc:
    module OpenTelemetry::Instrumentation
      class CrystalHttpClient < OpenTelemetry::Instrumentation::Instrument
      end
    end

    if_version?(Crystal, :>=, "1.0.0") do
      OpenTelemetry::Instrumentation::HttpSemantics.install_response_hook

      {% unless flag?(:without_openssl) %}
        class Fiber
          property otel_http_client_connecting = false
        end

        class OpenSSL::SSL::Socket::Client
          trace("initialize") do
            otel_context = OpenTelemetry::Context.current
            if !otel_context.instrumentation_suppressed? && Fiber.current.otel_http_client_connecting
              span = OpenTelemetry::Instrumentation::CrystalHttpClient::TRACER.start_span("Negotiate SSL", context: otel_context)
            end
            previous_def
          rescue ex
            if span
              span.record_exception(ex)
              span.error!(ex.message)
            end
            raise ex
          ensure
            span.try &.end
          end
        end
      {% end %}

      class HTTP::Client
        @otel_http_original_uri : URI?

        protected setter otel_http_original_uri

        private def self.exec(uri : URI, tls : TLSContext = nil, &)
          previous_def(uri, tls) do |client, path|
            client.otel_http_original_uri = uri unless OpenTelemetry::Context.current.instrumentation_suppressed?
            yield client, path
          end
        end

        trace("io") do
          context = OpenTelemetry::Context.current
          return previous_def if context.instrumentation_suppressed?

          input = if @io || !@reconnect
                    previous_def
                  else
                    attrs = {"server.address" => URI.unwrap_ipv6(@host), "server.port" => @port}
                    OpenTelemetry::Instrumentation::CrystalHttpClient::TRACER.in_span("HTTP::Client Connect", kind: :client, context: context, attributes: attrs) do
                      {% unless flag?(:without_openssl) %}
                        fiber = Fiber.current
                        was_connecting = fiber.otel_http_client_connecting
                        fiber.otel_http_client_connecting = true
                        begin
                          previous_def
                        ensure
                          fiber.otel_http_client_connecting = was_connecting
                        end
                      {% else %}
                        previous_def
                      {% end %}
                    end
                  end
          exchange = Fiber.current.otel_http_client_exchange
          exchange.attach_input(input) if exchange && exchange.client_id == object_id
          input
        end

        def_around_exec do |request|
          context = OpenTelemetry::Context.current
          next yield request if context.instrumentation_suppressed?

          semantics = OpenTelemetry::Instrumentation::HttpSemantics
          scheme = @tls ? "https" : "http"
          target = semantics.parse_url(request.resource)
          authority = semantics.authority(request.headers["Host"]?)
          uri = @otel_http_original_uri || (target if target.try(&.host).presence && target.try(&.scheme).presence)
          address = uri.try(&.hostname).presence || authority.try(&.hostname) || URI.unwrap_ipv6(@host).presence
          port = uri.try(&.port) || authority.try(&.port) || (uri ? (uri.scheme == "https" ? 443 : 80) : @port)
          if !uri && address && target
            uri = URI.new(scheme: scheme, host: address, port: port == (scheme == "https" ? 443 : 80) ? nil : port,
              path: target.path, query: target.query, fragment: target.fragment)
          end

          tracer = OpenTelemetry::Instrumentation::CrystalHttpClient::TRACER
          OpenTelemetry::Instrumentation::HttpSemantics::ClientExchange.trace(tracer, request.method, address, port, uri, context) do |exchange|
            exchange.client_id = object_id
            semantics.inject(request.headers, OpenTelemetry::Context.current)
            yield request
          end
        end
      end
    end
  end
end
