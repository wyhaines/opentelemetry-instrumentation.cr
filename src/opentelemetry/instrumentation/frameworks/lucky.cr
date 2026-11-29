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
# require "opentelemetry-sdk"
# require "opentelemetry-instrumentation"
# require "opentelemetry-instrumentation/src/opentelemetry/instrumentation/**"
# ```
#
# Add the SDK to your application and configure it to export the HTTP server spans.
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
OpenTelemetry::Instrumentation.unless_flag_enabled("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_FRAMEWORK_LUCKY") do
  if_defined?(Lucky::Renderable) do
    if_version?(Lucky, :>=, "0.29.0") do
      {% begin %}
      {%
        lucky = @top_level.constant(:Lucky)
        lucky_router = @top_level.constant(:LuckyRouter)
        router = lucky.constant(:Router)
        handler = lucky.constant(:RouteHandler)
        matcher = lucky_router.is_a?(TypeNode) ? lucky_router.constant(:Matcher) : nil
      %}
      {% if OpenTelemetry::Instrumentation.has_constant?(:CrystalHttpServer) && [router, handler, matcher].all?(&.is_a?(TypeNode)) %}
        {%
          registrations = router.methods.select { |method| method.name == "add" }
          registration = registrations.size == 1 && registrations.all? do |method|
            method.visibility == :public && !method.accepts_block? && !method.splat_index && method.double_splat.is_a?(Nop) &&
              method.args.map(&.name.stringify) == %w[method path action] &&
              method.body.stringify =~ /@matcher\.add\(/
          end
          calls = handler.methods.select { |method| method.name == "call" }
          dispatch = calls.size == 1 && calls.all? do |method|
            method.visibility == :public && !method.accepts_block? && !method.splat_index && method.double_splat.is_a?(Nop) &&
              method.args.map(&.name.stringify) == ["context"]
          end
          matching = matcher.methods.any? do |method|
            method.name == "match" && method.visibility == :public && !method.accepts_block? &&
              method.args.map(&.stringify) == ["method : String", "path_to_match : String"] &&
              method.return_type.stringify == "Match(T) | ::Nil"
          end
          add = matcher.methods.any? do |method|
            method.name == "add" && method.visibility == :public && !method.accepts_block? &&
              method.args.map(&.stringify) == ["method : String", "path : String", "payload : T"]
          end
        %}
        {% if registration && dispatch && matching && add %}
        class OpenTelemetry::Instrumentation::Framework::Lucky < OpenTelemetry::Instrumentation::Instrument
        end

        class Fiber
          property? otel_lucky_route_lookup = false
        end

        class Lucky::RouteHandler
          trace("call") do
            return previous_def if OpenTelemetry::Context.current.instrumentation_suppressed?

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
            begin
              templates = @matcher.otel_lucky_templates ||= LuckyRouter::Matcher(String).new
              templates.add(method.to_s, path, path)
            rescue ex
              OpenTelemetry.handle_error(ex, "Could not capture the Lucky route template")
            end
            result
          end
        end

        class LuckyRouter::Matcher(T)
          # Lucky's match returns the action and params. The same action can
          # serve multiple templates, so match the registered templates too.
          property otel_lucky_templates : LuckyRouter::Matcher(String)?

          def match(method : String, path_to_match : String) : LuckyRouter::Match(T)?
            result = previous_def
            return result if OpenTelemetry::Context.current.instrumentation_suppressed?

            fiber = Fiber.current
            if (templates = @otel_lucky_templates) && fiber.otel_lucky_route_lookup?
              fiber.otel_lucky_route_lookup = false
              begin
                if result && (template = templates.match(method, path_to_match))
                  OpenTelemetry::Instrumentation::CrystalHttpServer.route = template.payload
                end
              rescue ex
                OpenTelemetry.handle_error(ex, "Could not read the Lucky route template")
              end
            end
            result
          end
        end
        {% end %}
      {% end %}
      {% end %}
    end
  end
end
