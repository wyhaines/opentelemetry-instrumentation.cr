require "../instrument"
require "../redis_command"

# # OpenTelemetry::Instrumentation::JGaskinsRedis
#
# ### Instruments
#   * Redis::Connection
#
# ### Reference: [https://github.com/jgaskins/redis](https://github.com/jgaskins/redis)
#
# This instruments the jgaskins Redis shard, which is a simple, pure Crystal shard for
# interacting with a Redis server. Instrumentation of this shard is accomplished by wrapping
# just a single method.
#
# ## Methods Affected
#
# * Redis::Connection#run
#
struct OpenTelemetry::InstrumentationDocumentation::JGaskinsRedis
end

unless_enabled?("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_JGASKINS_REDIS") do
  # The stefanwille shard doesn't define this constant. This is unfortunate, but it does (currently)
  # make it convenient to help differentiate between the two shards.
  if_defined?(Redis::VERSION) do
    # :nodoc:
    module OpenTelemetry::Instrumentation
      class JGaskinsRedis < OpenTelemetry::Instrumentation::Instrument
      end
    end

    if_version?(Redis, :>=, "0.3.1") do
      class Redis::Connection
        trace("run") do
          context = OpenTelemetry::Context.current
          return previous_def if context.instrumentation_suppressed?

          command_info = OpenTelemetry::Instrumentation::RedisCommand
          attrs = {
            "db.system.name"    => "redis",
            "db.operation.name" => command_info.operation(command),
            "db.query.text"     => command_info.query_text(command),
            "db.namespace"      => (@uri.path.presence || "/")[1..].presence || "0",
            "server.address"    => @uri.host.presence || "localhost",
            "server.port"       => @uri.port || 6379,
            "network.transport" => "tcp",
          }
          OpenTelemetry::Instrumentation::JGaskinsRedis::TRACER.in_span(command_info.span_name(command), kind: :client, context: context, attributes: attrs) do |span|
            previous_def
          rescue error
            span["error.type"] = error.class.name
            raise error
          end
        end
      end
    end
  end
end
