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
# - `OpenSSL::SSL::Socket::Client#initialize` during HTTP client connections
#
struct OpenTelemetry::InstrumentationDocumentation::CrystalHttpClient
end

# This allows opt-out of specific instrumentation at compile time, via environment variables.
# Refer to https://wyhaines.github.io/defined.cr/ for details about all supported check types.
unless_disabled?("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_HTTP_CLIENT") do
  if_defined?(::HTTP::Client) do
    # This exists to record the instrumentation in the OpenTelemetry::Instrumentation::Registry,
    # which may be used by other code/tools to introspect the installed instrumentation.
    # :nodoc:
    module OpenTelemetry::Instrumentation
      class CrystalHttpClient < OpenTelemetry::Instrumentation::Instrument
      end
    end

    if_version?(Crystal, :>=, "1.0.0") do
      class HTTP::Request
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
        trace("io") do
          if @io || !@reconnect
            previous_def
          else
            OpenTelemetry.in_span("HTTP::Client Connect") do |span|
              span.client!
              span["net.peer.name"] = @host
              span["net.peer.port"] = @port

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
        end

        def_around_exec do |request|
          OpenTelemetry.in_span("HTTP::Client #{request.method}") do |span|
            span.client!
            span["http.host"] = host
            span["http.port"] = port
            span["http.method"] = request.method
            span["http.flavor"] = request.version.split("/").last
            scheme = @tls ? "https" : "http"
            span["http.scheme"] = scheme
            if content_length = request.content_length
              span["http.response_content_length"] = content_length
            end
            span["http.url"] = "#{scheme}://#{host}:#{port}#{request.resource}"
            span["guid"] = span.span_id.hexstring

            OpenTelemetry::Propagation::TraceContext.new(span.context).inject(request.headers).not_nil!

            response = yield request

            if response.is_a?(HTTP::Client::Response)
              span["http.status_code"] = response.status_code
              if response.success?
                # span.status.ok!
              else
                span.status.error!
                span["http.status_message"] = response.status_message.to_s
              end
            end

            response
          end
        end
      end
    end
  end
end
