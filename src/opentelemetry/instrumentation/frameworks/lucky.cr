require "../instrument"
require "../crystal/http_server"

# # OpenTelemetry::Instrumentation::FrameWork::Lucky
#
# ### Instruments
#   * Lucky::RouteHandler
#
# ### Reference: [https://luckyframework.github.io/lucky/Lucky/RouteHandler.html](https://luckyframework.github.io/lucky/Lucky/RouteHandler.html)
#
# Adds the registered Lucky route template to the HTTP server request span.
#
# To instrument a Lucky application, add the following requires to your *src/start_server.cr* file:
#
# ```
# require "opentelemetry-instrumentation"
# require "opentelemetry-instrumentation/src/opentelemetry/instrumentation/**"
# ```
#
# After adding that, add a stanza to do some basic configuration of the OpenTelemetry framework:
#
# ```
# OpenTelemetry.configure do |config|
#   config.service_name = "My Lucky App"
#   config.service_version = "1.0.0"
#   config.exporter = OpenTelemetry::Exporter.new(variant: :http) do |exporter|
#     exporter = exporter.as(OpenTelemetry::Exporter::Http)
#     exporter.endpoint = "https://otlp.nr-data.net:4318/v1/traces"
#     headers = HTTP::Headers.new
#     headers["api-key"] = ENV["NEW_RELIC_LICENSE_KEY"]?.to_s
#     exporter.headers = headers
#   end
# end
# ```
#
# That is all that you should need to do. If your environment has an appropriate license key
# in the *NEW_RELIC_LICENSE_KEY* environment variable, the OpenTelemetry exporter will send
# the traces to New Relic. A similar setup should work with any provider that supports OTLP/HTTP
# ingest of OpenTelemetry.
#
# ## Methods Affected
#
# * Lucky::Router#add
# * Lucky::RouteHandler#call
# * `LuckyRouter::Matcher#match` during Lucky route dispatch
#
struct OpenTelemetry::InstrumentationDocumentation::Framework::Lucky
end

# This allows opt-out of specific instrumentation at compile time, via environment variables.
# Refer to https://wyhaines.github.io/defined.cr/ for details about all supported check types.
unless_enabled?("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_FRAMEWORK_LUCKY") do
  if_defined?(Lucky::Renderable) do
    if_version?(Lucky, :>=, "0.29.0") do
      module OpenTelemetry::Instrumentation::Framework
        class Lucky < OpenTelemetry::Instrumentation::Instrument
        end
      end

      {% if OpenTelemetry::Instrumentation.has_constant?(:CrystalHttpServer) && Lucky.has_constant?(:Router) && Lucky.has_constant?(:RouteHandler) %}
        class Fiber
          property? otel_lucky_route_lookup = false
        end

        class Lucky::RouteHandler
          trace("call") do
            fiber = Fiber.current
            previous_lookup = fiber.otel_lucky_route_lookup?
            fiber.otel_lucky_route_lookup = true
            begin
              previous_def
            ensure
              fiber.otel_lucky_route_lookup = previous_lookup
            end
          end
        end

        class Lucky::Router
          trace("add") do
            result = previous_def
            templates = @matcher.otel_lucky_templates ||= LuckyRouter::Matcher(String).new
            templates.add(method.to_s, path, path)
            result
          end
        end

        class LuckyRouter::Matcher(T)
          # Lucky's match returns the action and params. The same action can
          # serve multiple templates, so match the registered templates too.
          property otel_lucky_templates : LuckyRouter::Matcher(String)?

          def match(method : String, path_to_match : String) : LuckyRouter::Match(T)?
            result = previous_def
            fiber = Fiber.current
            if (templates = @otel_lucky_templates) && fiber.otel_lucky_route_lookup?
              fiber.otel_lucky_route_lookup = false
              if result && (template = templates.match(method, path_to_match))
                OpenTelemetry::Instrumentation::CrystalHttpServer.route = template.payload
              end
            end
            result
          end
        end
      {% end %}
    end
  end
end
