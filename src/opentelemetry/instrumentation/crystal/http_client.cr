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
    span.status.error!(exception.message)
  end

  def self.inject(span, headers)
    propagator = OpenTelemetry::Propagation::TraceContext.new
    propagator.inject(headers)
    if span.context.trace_state.empty?
      headers.delete("tracestate")
    else
      headers["tracestate"] = propagator.tracestate(span.context)
    end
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
    getter span : OpenTelemetry::Span
    property input : IO?
    property client : HTTP::Client?
    property? reading_response = false
    @status_error = false

    def initialize(@span)
    end

    def self.trace(original_method, address, port, uri, &)
      method = HttpSemantics.request_method(original_method)
      OpenTelemetry.in_span(HttpSemantics.method_name(method)) do |span|
        span.client!
        HttpSemantics.record_method(span, method, original_method)
        span["server.address"] = address if address
        span["server.port"] = port
        span["url.full"] = HttpSemantics.redact_url(uri) if uri
        fiber = Fiber.current
        previous_exchange = fiber.otel_http_client_exchange
        exchange = new(span)
        fiber.otel_http_client_exchange = exchange
        begin
          yield exchange
        rescue ex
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
      code = response.status_code
      @span["http.response.status_code"] = code
      HttpSemantics.record_protocol(@span, response.version)
      if 400 <= code < 600
        @span["error.type"] = code.to_s
        @span.status.error!
        @status_error = true
      elsif @status_error
        @span.attributes.delete("error.type")
        @span.status.unset!
        @status_error = false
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
        if exchange && exchange.input.same?(io) && !exchange.reading_response?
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
            if Fiber.current.otel_http_client_connecting
              span = OpenTelemetry.in_span("Negotiate SSL")
            end
            previous_def
          rescue ex
            span.try &.status.error!(ex.message)
            raise ex
          ensure
            OpenTelemetry.close_span if span
          end
        end
      {% end %}

      class HTTP::Client
        @otel_http_original_uri : URI?

        protected setter otel_http_original_uri

        private def self.exec(uri : URI, tls : TLSContext = nil, &)
          previous_def(uri, tls) do |client, path|
            client.otel_http_original_uri = uri
            yield client, path
          end
        end

        trace("io") do
          input = if @io || !@reconnect
                    previous_def
                  else
                    OpenTelemetry.in_span("HTTP::Client Connect") do |span|
                      span["server.address"] = URI.unwrap_ipv6(@host)
                      span["server.port"] = @port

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
          exchange.attach_input(input) if exchange && exchange.client.same?(self)
          input
        end

        def_around_exec do |request|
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

          OpenTelemetry::Instrumentation::HttpSemantics::ClientExchange.trace(request.method, address, port, uri) do |exchange|
            exchange.client = self
            semantics.inject(exchange.span, request.headers)
            yield request
          end
        end
      end
    end
  end
end
