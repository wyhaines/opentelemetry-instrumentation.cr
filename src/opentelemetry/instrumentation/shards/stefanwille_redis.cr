require "../instrument"
require "../redis_command"

# # OpenTelemetry::Instrumentation::StefanWilleRedis
#
# ### Instruments
#
# * Redis
# * Redis::Connection
# * Redis::Future
# * Redis::Strategy::SingleStatement
# * Redis::Strategy::PauseDuringPipeline
# * Redis::Strategy::PauseDuringTransaction
# * Redis::Strategy::Pipeline
#
# ### Reference: [http://stefanwille.github.io/crystal-redis/](http://stefanwille.github.io/crystal-redis/)
#
# Description of the instrumentation provided, including any nuances, caveats, instructions, or warnings.
#
# ## Methods Affected
#
# * Redis#initialize
# * Redis#connect
# * Redis#Future.value=
# * Redis::Strategy::SingleStatement.command
# * Redis::Strategy::PauseDuringPipeline.command
# * Redis::Strategy::PauseDuringTransaction.command
# * Redis::Strategy::Pipeline.command
#
struct OpenTelemetry::InstrumentationDocumentation::StefanWilleRedis
end

unless_enabled?("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_STEFANWILLE_REDIS") do
  if_defined?(Redis::Strategy::Transaction) do
    module OpenTelemetry::Instrumentation
      class StefanWilleRedis < OpenTelemetry::Instrumentation::Instrument
      end
    end

    # Monkeypatch a few things so that useful information is available for the spans.
    # NOTE: See if the maintainers would like some version of these patches contributed back to the main project.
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
        previous_def

        if cnxn = @connection
          cnxn.uri = @uri
          cnxn.database = @database
          cnxn.otel_address = @unixsocket || @host
          cnxn.otel_port = @unixsocket ? nil : @port
          cnxn.otel_transport = @unixsocket ? "unix" : "tcp"
        end
      end

      # :nodoc:
      def self.span_name(request)
        OpenTelemetry::Instrumentation::RedisCommand.span_name(request)
      end

      # :nodoc:
      def self.span_attributes(connection : Redis::Connection?, request)
        attributes = {
          "db.system.name"    => "redis",
          "db.operation.name" => OpenTelemetry::Instrumentation::RedisCommand.operation(request),
          "db.query.text"     => OpenTelemetry::Instrumentation::RedisCommand.query_text(request),
        } of String => String | Int32
        if connection
          attributes["db.namespace"] = (connection.database || 0).to_s
          connection.otel_address.try { |address| attributes["server.address"] = address }
          connection.otel_port.try { |port| attributes["server.port"] = port }
          connection.otel_transport.try { |transport| attributes["network.transport"] = transport }
        end
        attributes
      end

      # :nodoc:
      def self.in_command_span(connection : Redis::Connection?, request, *, kind : OpenTelemetry::Trace::SpanKind, &)
        context = OpenTelemetry::Context.current
        return yield nil if context.instrumentation_suppressed?

        attrs = span_attributes(connection, request)
        OpenTelemetry::Instrumentation::StefanWilleRedis::TRACER.in_span(span_name(request), kind: kind, context: context, attributes: attrs) do |span|
          yield span
        rescue error
          span["error.type"] = error.class.name
          raise error
        end
      end
    end

    class Redis::Connection
      property database : Int32? = nil
      property uri : URI? = nil
      property otel_address : String? = nil
      property otel_port : Int32? = nil
      property otel_transport : String? = nil
    end

    class Redis::Future
      property otel_parent : OpenTelemetry::Trace::SpanContext? = nil

      trace("value=") do
        context = OpenTelemetry::Context.current
        return previous_def if context.instrumentation_suppressed?

        if parent = @otel_parent
          context = OpenTelemetry::Trace.with_span(OpenTelemetry::Trace.non_recording_span(parent), context)
        end
        OpenTelemetry::Instrumentation::StefanWilleRedis::TRACER.in_span("Redis::Future#value=", kind: :consumer, context: context) do
          previous_def
        end
      end
    end

    class Redis::Strategy::SingleStatement
      trace("command") do
        Redis.in_command_span(@connection, request, kind: :client) { previous_def }
      end
    end

    class Redis::Strategy::PauseDuringPipeline
      def command(request : Request)
        Redis.in_command_span(nil, request, kind: :internal) { previous_def }
      end
    end

    class Redis::Strategy::PauseDuringTransaction
      def command(request : Request)
        Redis.in_command_span(nil, request, kind: :internal) { previous_def }
      end
    end

    class Redis::Strategy::Pipeline
      trace("command") do
        Redis.in_command_span(@connection, request, kind: :producer) do |span|
          future = previous_def
          begin
            if (parent = span.try &.span_context) && parent.valid?
              future.otel_parent = parent
            end
          rescue ex
            OpenTelemetry.handle_error(ex, "Could not capture the Redis pipeline span context")
          end
          future
        end
      end
    end
  end
end
