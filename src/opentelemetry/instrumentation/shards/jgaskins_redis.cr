require "../instrument"
require "../redis_command"

# OpenTelemetry instrumentation for jgaskins/redis.
#
# Single commands, pipelines, and transactions create client spans.
struct OpenTelemetry::InstrumentationDocumentation::JGaskinsRedis
end

OpenTelemetry::Instrumentation.unless_flag_enabled("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_JGASKINS_REDIS") do
  # The stefanwille shard doesn't define this constant.
  if_defined?(Redis::VERSION) do
    if_version?(Redis, :>=, "0.3.1") do
      {% begin %}
        {%
          connection = ::Redis.constant(:Connection)
          pipeline = ::Redis.constant(:Pipeline)
          transaction = ::Redis.constant(:Transaction)
        %}
        {% if [connection, pipeline, transaction].all?(&.is_a?(TypeNode)) %}
          {%
            run = connection.methods.any? do |method|
              method.name == "run" && method.visibility == :public && !method.accepts_block? &&
                method.args.map(&.stringify) == ["command", "retries = 5"] && method.return_type.stringify == "Value"
            end
            endpoint = connection.methods.any? do |method|
              method.name == "initialize" && !method.accepts_block? &&
                method.args.map(&.stringify) == [%q(uri = URI.parse(ENV.fetch("REDIS_URL", "redis:///"))), "log = Log"] &&
                method.body.stringify =~ /@uri = uri/
            end
            pipeline_hook = connection.methods.any? do |method|
              method.name == "pipeline" && method.visibility == :public && method.args.empty? &&
                method.accepts_block? && method.block_arg.is_a?(Nop) && method.return_type.is_a?(Nop)
            end
            pipeline_storage = pipeline.methods.any? do |method|
              method.name == "run" && method.args.map(&.stringify) == ["command"] && method.body.stringify.includes?("@futures")
            end
            multi = connection.methods.any? do |method|
              method.name == "multi" && method.visibility == :public && method.accepts_block? &&
                method.args.map(&.stringify) == ["retries = 5"]
            end
            finish = transaction.methods.any? do |method|
              method.name == "finish" && method.visibility == :private && !method.accepts_block? &&
                method.return_type.is_a?(Nop) && method.args.map(&.stringify) == ["command"] &&
                method.body.stringify.includes?("@connection") && method.body.stringify.includes?("@command_count")
            end
          %}
          {% if run && endpoint && pipeline_hook && pipeline_storage && multi && finish %}
            class OpenTelemetry::Instrumentation::JGaskinsRedis < OpenTelemetry::Instrumentation::Instrument
            end

            class Redis::Connection
              @otel_database = 0

              def initialize(@uri = URI.parse(ENV.fetch("REDIS_URL", "redis:///")), @log = Log)
                # This also runs when the driver reconnects and selects the URI's database.
                @otel_database = 0
                previous_def
                @otel_database = @uri.path.lchop('/').to_i? || 0
              end

              # :nodoc:
              def otel_span_attributes(operation)
                {
                  "db.system.name"    => "redis",
                  "db.operation.name" => operation,
                  "db.namespace"      => @otel_database.to_s,
                  "server.address"    => @uri.hostname.presence || "localhost",
                  "server.port"       => @uri.port || 6379,
                  "network.transport" => "tcp",
                } of String => String | Int32
              end

              def run(command, retries = 5) : Value
                context = OpenTelemetry::Context.current
                semantics = OpenTelemetry::Instrumentation::RedisCommand
                if context.instrumentation_suppressed?
                  response = previous_def
                else
                  attributes = otel_span_attributes(semantics.operation(command))
                  attributes["db.query.text"] = semantics.query_text(command)
                  response = OpenTelemetry::Instrumentation::JGaskinsRedis::TRACER.in_span(
                    semantics.span_name(command), kind: :client, context: context, attributes: attributes, record_exception: false
                  ) do |span|
                    previous_def
                  rescue error
                    semantics.record_error(span, error)
                    raise error
                  end
                end
                # This client issues SELECT through run rather than a named method.
                if response == "OK" && (database = semantics.selected_database(command))
                  @otel_database = database
                end
                response
              end

              def pipeline(&)
                context = OpenTelemetry::Context.current
                return previous_def { |pipeline| yield pipeline } if context.instrumentation_suppressed?

                span : OpenTelemetry::Trace::Span? = nil
                previous_def do |pipeline|
                  begin
                    yield pipeline
                  ensure
                    # The driver flushes and reads after the caller has queued the batch.
                    if (size = pipeline.otel_batch_size) > 0
                      attributes = otel_span_attributes("PIPELINE")
                      attributes["db.operation.batch.size"] = size
                      span = OpenTelemetry::Instrumentation::JGaskinsRedis::TRACER.start_span(
                        "PIPELINE", kind: :client, context: context, attributes: attributes)
                    end
                  end
                end
              rescue error
                span.try { |current| OpenTelemetry::Instrumentation::RedisCommand.record_error(current, error) }
                raise error
              ensure
                span.try &.end
              end
            end

            class Redis::Pipeline
              # :nodoc:
              def otel_batch_size : Int32
                @futures.size
              end
            end

            class Redis::Transaction
              private def finish(command)
                context = OpenTelemetry::Context.current
                return previous_def if context.instrumentation_suppressed?

                attributes = @connection.otel_span_attributes("MULTI")
                attributes["db.operation.batch.size"] = @command_count
                OpenTelemetry::Instrumentation::JGaskinsRedis::TRACER.in_span(
                  "MULTI", kind: :client, context: context, attributes: attributes, record_exception: false
                ) do |span|
                  previous_def
                rescue error
                  OpenTelemetry::Instrumentation::RedisCommand.record_error(span, error)
                  raise error
                end
              end
            end
          {% end %}
        {% end %}
      {% end %}
    end
  end
end
