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
    known = ENV["OTEL_INSTRUMENTATION_HTTP_KNOWN_METHODS"]?.try(&.split(',').map(&.strip).reject(&.empty?))
    known = KNOWN_METHODS if !known || known.empty?
    known.includes?(method) ? method : "_OTHER"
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
  rescue URI::Error | ArgumentError | OverflowError
    nil
  end

  def self.authority(value)
    return unless value && (uri = parse_url("//#{value}"))
    return if uri.user || uri.password || uri.query || uri.fragment || !uri.path.empty?
    return unless server_address(uri.hostname)

    uri
  end

  def self.server_address(address : String?) : String?
    return unless address && address.ascii_only?
    return address if Socket::IPAddress.valid?(address)

    name = address.rchop('.')
    return if name.empty? || name.bytesize > 253
    return if name.includes?('.') && name.matches?(/\A[0-9.]+\z/)

    address if name.split('.').all? { |label| label.matches?(/\A[a-z0-9_](?:[a-z0-9_-]{0,61}[a-z0-9_])?\z/i) }
  end

  def self.forwarded_ip(value : String?) : String?
    return unless value
    return value if Socket::IPAddress.valid?(value)

    host = authority(value).try(&.hostname)
    host if host && Socket::IPAddress.valid?(host)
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

  def self.inject(request : HTTP::Request, context : OpenTelemetry::Context?)
    return unless context || request.otel_injected_headers

    scratch = HTTP::Headers.new
    if context
      begin
        OpenTelemetry.propagator.inject(scratch, context)
      rescue ex
        OpenTelemetry.handle_error(ex, "Could not inject HTTP propagation headers")
      end
    end
    headers = request.headers
    request.otel_injected_headers.try &.each do |field, values|
      if !scratch.has_key?(field) && headers.get?(field) == values
        headers.delete(field)
      end
    end
    scratch.each { |field, values| headers[field] = values.dup }
    request.otel_injected_headers = scratch.empty? ? nil : scratch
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
      method, attrs = request_attributes(original_method, address, port, uri)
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

    private def self.request_attributes(original_method, address, port, uri)
      method = HttpSemantics.request_method(original_method)
      attrs = OpenTelemetry::Attributes.build do |attributes|
        HttpSemantics.record_method(attributes, method, original_method)
        if name = HttpSemantics.server_address(address)
          attributes["server.address"] = name
        end
        attributes["server.port"] = port if port
        attributes["url.full"] = HttpSemantics.redact_url(uri) if uri
      end
      {method, attrs}
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not compute HTTP client request attributes")
      {"_OTHER", OpenTelemetry::Attributes::EMPTY}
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

if_defined?(::HTTP::Request) do
  class HTTP::Request
    # :nodoc:
    property otel_injected_headers : HTTP::Headers?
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
OpenTelemetry::Instrumentation.unless_flag_enabled("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_HTTP_CLIENT") do
  if_defined?(::HTTP::Client) do
    # `http/request` defines an HTTP::Client namespace without the client. Install
    # only when the client and its exec hook are present.
    {% if ::HTTP::Client.has_method?("exec") %}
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
                    attrs = OpenTelemetry::Attributes.build do |attributes|
                      if address = OpenTelemetry::Instrumentation::HttpSemantics.server_address(URI.unwrap_ipv6(@host))
                        attributes["server.address"] = address
                      end
                      attributes["server.port"] = @port
                    end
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
          semantics = OpenTelemetry::Instrumentation::HttpSemantics
          if context.instrumentation_suppressed?
            semantics.inject(request, nil)
            next yield request
          end

          address, port, uri = otel_request_endpoint(request, semantics)

          tracer = OpenTelemetry::Instrumentation::CrystalHttpClient::TRACER
          OpenTelemetry::Instrumentation::HttpSemantics::ClientExchange.trace(tracer, request.method, address, port, uri, context) do |exchange|
            exchange.client_id = object_id
            semantics.inject(request, OpenTelemetry::Context.current)
            yield request
          end
        end

        private def otel_request_endpoint(request, semantics)
          target = semantics.parse_url(request.resource)
          if uri = @otel_http_original_uri || (target if target.try(&.host).presence && target.try(&.scheme).presence)
            address = semantics.server_address(uri.hostname)
            port = uri.port || URI.default_port(uri.scheme.to_s)
            return {address, port, uri}
          end

          address, port = otel_request_origin(request, semantics)
          if address && target
            scheme = @tls ? "https" : "http"
            uri = URI.new(scheme: scheme, host: address, port: port == URI.default_port(scheme) ? nil : port,
              path: target.path, query: target.query, fragment: target.fragment)
          end
          {address, port, uri}
        rescue ex
          OpenTelemetry.handle_error(ex, "Could not read the HTTP client request target")
          {nil, nil, nil}
        end

        private def otel_request_origin(request, semantics)
          authority = semantics.authority(request.headers["Host"]?)
          address = authority.try(&.hostname) || semantics.server_address(URI.unwrap_ipv6(@host))
          {address, authority.try(&.port) || @port}
        end
      end
    end
    {% end %}
  end
end
