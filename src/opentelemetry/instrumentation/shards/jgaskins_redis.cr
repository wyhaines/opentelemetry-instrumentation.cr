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

unless_disabled?("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_JGASKINS_REDIS") do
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
          OpenTelemetry.in_span(OpenTelemetry::Instrumentation::RedisCommand.span_name(command)) do |span|
            span.client!
            span["db.system.name"] = "redis"
            span["db.operation.name"] = OpenTelemetry::Instrumentation::RedisCommand.operation(command)
            span["db.query.text"] = OpenTelemetry::Instrumentation::RedisCommand.query_text(command)
            span["db.namespace"] = (@uri.path.presence || "/")[1..].presence || "0"
            # The same defaults the client connects with.
            span["server.address"] = @uri.host.presence || "localhost"
            span["server.port"] = @uri.port || 6379
            span["network.transport"] = "tcp"

            begin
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
end
