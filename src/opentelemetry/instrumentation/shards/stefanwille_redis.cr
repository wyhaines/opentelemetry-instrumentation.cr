require "../instrument"
require "../redis_command"

# OpenTelemetry instrumentation for stefanwille/crystal-redis.
#
# Single commands, pipelines, and transactions create client spans. A pipeline
# or transaction span represents the batch that is sent to Redis.
struct OpenTelemetry::InstrumentationDocumentation::StefanWilleRedis
end

OpenTelemetry::Instrumentation.unless_flag_enabled("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_STEFANWILLE_REDIS") do
  if_defined?(Redis::Strategy::Transaction) do
    {% begin %}
      {%
        connection = ::Redis.constant(:Connection)
        single = ::Redis::Strategy.constant(:SingleStatement)
        pipeline = ::Redis::Strategy.constant(:Pipeline)
        transaction = ::Redis::Strategy::Transaction
      %}
      {% if [connection, single, pipeline, transaction].all?(&.is_a?(TypeNode)) %}
        {%
          redis_initializer = ::Redis.methods.any? do |method|
            method.name == "initialize" && !method.accepts_block? && method.args.map(&.stringify) == [
              "host = \"localhost\"", "port = 6379", "unixsocket : String | ::Nil = nil", "password : String | ::Nil = nil",
              "database : Int32 | ::Nil = nil", "url = nil", "ssl = false", "ssl_context : OpenSSL::SSL::Context::Client | ::Nil = nil",
              "dns_timeout : Time::Span | ::Nil = nil", "connect_timeout : Time::Span | ::Nil = nil", "reconnect = true",
              "command_timeout : Time::Span | ::Nil = nil", "namespace : String = \"\"",
            ] && method.body.stringify =~ /@database = database/
          end
          connect = ::Redis.methods.any? do |method|
            method.name == "connect" && method.visibility == :private && method.args.empty? && !method.accepts_block? &&
              method.return_type.is_a?(Nop) && method.body.stringify =~ /@connection =/
          end
          connection_initializer = connection.methods.any? do |method|
            method.name == "initialize" && !method.accepts_block? && method.args.map(&.stringify) == [
              "host", "port", "unixsocket", "ssl_context", "dns_timeout = nil", "connect_timeout = nil", "command_timeout = nil",
            ]
          end
          single_command = single.methods.any? do |method|
            method.name == "command" && method.visibility == :public && !method.accepts_block? &&
              method.return_type.is_a?(Nop) && method.args.map(&.stringify) == ["request : Request"]
          end
          strategy_connections = [single, pipeline, transaction].all? do |type|
            type.methods.any? do |method|
              method.name == "initialize" && method.args.map(&.stringify) == ["connection : Connection"] &&
                method.body.stringify =~ /@connection = connection/
            end
          end
          pipeline_commit = pipeline.methods.any? do |method|
            method.name == "commit" && method.visibility == :public && method.args.empty? && !method.accepts_block? &&
              method.return_type.is_a?(Nop) && method.body.stringify.includes?("@futures")
          end
          transaction_hooks = %w[commit discard].all? do |name|
            transaction.methods.any? do |method|
              method.name == name && method.visibility == :public && method.args.empty? && !method.accepts_block? &&
                (method.return_type.is_a?(Nop) || method.return_type.stringify == "Nil") &&
                method.body.stringify.includes?("@futures") && method.body.stringify.includes?("@discarded")
            end
          end
        %}
        {% if redis_initializer && connect && connection_initializer && single_command && strategy_connections && pipeline_commit && transaction_hooks %}
          class OpenTelemetry::Instrumentation::StefanWilleRedis < OpenTelemetry::Instrumentation::Instrument
          end

          class Redis
            getter database : Int32? = nil
            getter uri : URI? = nil

            def initialize(@host = "localhost", @port = 6379, @unixsocket : String? = nil, @password : String? = nil,
                           @database : Int32? = nil, url = nil, @ssl = false, @ssl_context : OpenSSL::SSL::Context::Client? = nil,
                           @dns_timeout : Time::Span? = nil, @connect_timeout : Time::Span? = nil, @reconnect = true, @command_timeout : Time::Span? = nil,
                           @namespace : String = "")
              if url
                begin
                  @uri = URI.parse(url)
                rescue ex
                  OpenTelemetry.handle_error(ex, "Could not read the Redis endpoint")
                end
              end

              previous_def
            end

            private def connect
              result = previous_def
              @connection.try &.uri = @uri
              result
            end
          end

          class Redis::Connection
            property database : Int32? = nil
            property uri : URI? = nil
            property otel_address : String? = nil
            property otel_port : Int32? = nil
            property otel_transport : String? = nil

            def initialize(host, port, unixsocket, ssl_context, dns_timeout = nil, connect_timeout = nil, command_timeout = nil)
              previous_def
              @otel_address = unixsocket || host
              @otel_port = unixsocket ? nil : port
              @otel_transport = unixsocket ? "unix" : "tcp"
            end

            # :nodoc:
            def otel_span_attributes(operation)
              attributes = {
                "db.system.name"    => "redis",
                "db.operation.name" => operation,
                "db.namespace"      => (@database || 0).to_s,
              } of String => String | Int32
              @otel_address.try { |address| attributes["server.address"] = address }
              @otel_port.try { |port| attributes["server.port"] = port }
              @otel_transport.try { |transport| attributes["network.transport"] = transport }
              attributes
            end

            # :nodoc:
            def otel_trace_batch(operation, size, &)
              context = OpenTelemetry::Context.current
              return yield if context.instrumentation_suppressed?

              attributes = otel_span_attributes(operation)
              attributes["db.operation.batch.size"] = size
              OpenTelemetry::Instrumentation::StefanWilleRedis::TRACER.in_span(
                operation, kind: :client, context: context, attributes: attributes, record_exception: false
              ) do |span|
                yield
              rescue error
                OpenTelemetry::Instrumentation::RedisCommand.record_error(span, error)
                raise error
              end
            end
          end

          class Redis::Strategy::SingleStatement
            def command(request : Request)
              context = OpenTelemetry::Context.current
              semantics = OpenTelemetry::Instrumentation::RedisCommand
              if context.instrumentation_suppressed?
                response = previous_def
              else
                attributes = @connection.otel_span_attributes(semantics.operation(request))
                attributes["db.query.text"] = semantics.query_text(request)
                response = OpenTelemetry::Instrumentation::StefanWilleRedis::TRACER.in_span(
                  semantics.span_name(request), kind: :client, context: context, attributes: attributes, record_exception: false
                ) do |span|
                  previous_def
                rescue error
                  semantics.record_error(span, error)
                  raise error
                end
              end
              # Both Redis#select and the connect-time SELECT come through here.
              if response == "OK" && (database = semantics.selected_database(request))
                @connection.database = database
              end
              response
            end
          end

          class Redis::Strategy::Pipeline
            def commit
              @connection.otel_trace_batch("PIPELINE", @futures.size) { previous_def }
            end
          end

          class Redis::Strategy::Transaction
            {% for hook in %w[commit discard] %}
              def {{ hook.id }}
                return previous_def if @discarded

                # The first future is for Redis's MULTI command.
                @connection.otel_trace_batch("MULTI", @futures.size - 1) { previous_def }
              end
            {% end %}
          end
        {% end %}
      {% end %}
    {% end %}
  end
end
