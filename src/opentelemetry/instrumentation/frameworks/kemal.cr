require "../instrument"
require "../crystal/http_server"

# Adds the registered HTTP or WebSocket route template to the existing HTTP
# server span during dispatch. Require Kemal before opentelemetry-instrumentation.
# Add and configure the OpenTelemetry SDK in the application to export those spans.
#
# ## Configuration
#
# - `OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_FRAMEWORK_KEMAL` disables the
#   instrument at compile time when set to a value other than "0" or "false".
#
# ## Version Restrictions
#
# * Kemal >= 1.9.0. Later releases are covered as long as the hooked
#   signatures below are unchanged; if they change, the instrument is omitted.
#
# ## Methods Affected
#
# * `Kemal::RouteHandler#add_route`
# * `Kemal::WebSocket#call`
struct OpenTelemetry::InstrumentationDocumentation::Framework::Kemal
end

unless_enabled?("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_FRAMEWORK_KEMAL") do
  if_defined?(::Kemal::RouteHandler) do
    if_version?(::Kemal, :>=, "1.9.0") do
      {% if OpenTelemetry::Instrumentation.has_constant?(:CrystalHttpServer) && Kemal.has_constant?(:WebSocket) %}
        {%
          http_args = ["method : String", "path : String"]
          scoped_filters = "filters : FilterHandler::ScopedFilters | ::Nil = nil"
          registration = ::Kemal::RouteHandler.methods.find do |method|
            args = method.args.map(&.stringify)
            method.name == "add_route" && method.visibility == :public &&
              !method.splat_index && method.double_splat.is_a?(Nop) && method.return_type.is_a?(Nop) &&
              method.block_arg.stringify == "handler : (HTTP::Server::Context -> _)" &&
              (args == http_args || args == http_args + [scoped_filters])
          end
          websocket_call = ::Kemal::WebSocket.methods.any? do |method|
            method.name == "call" && method.visibility == :public &&
              !method.splat_index && method.double_splat.is_a?(Nop) && method.return_type.is_a?(Nop) &&
              !method.accepts_block? && method.args.map(&.stringify) == ["context : HTTP::Server::Context"]
          end
          websocket_path = ::Kemal::WebSocket.methods.any? do |method|
            method.name == "initialize" && !method.args.empty? && method.args.first.stringify == "path : String" &&
              method.body.is_a?(Expressions) && method.body.expressions.first.stringify == "@path = path"
          end
        %}
        {% if registration && websocket_call && websocket_path %}
          class OpenTelemetry::Instrumentation::Framework::Kemal < OpenTelemetry::Instrumentation::Instrument
          end

          class Kemal::RouteHandler
            def add_route({{ registration.args.splat }}, &handler : HTTP::Server::Context -> _)
              instrumented = ->(context : HTTP::Server::Context) do
                OpenTelemetry::Instrumentation::CrystalHttpServer.route = path
                handler.call(context)
              end
              previous_def({{ registration.args.map(&.name).splat }}, &instrumented)
            end
          end

          class Kemal::WebSocket
            def call(context : HTTP::Server::Context)
              # The server span finishes as soon as the upgrade is sent.
              OpenTelemetry::Instrumentation::CrystalHttpServer.route = @path
              previous_def
            end
          end
        {% end %}
      {% end %}
    end
  end
end
