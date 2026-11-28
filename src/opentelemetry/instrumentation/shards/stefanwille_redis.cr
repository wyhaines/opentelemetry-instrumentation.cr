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

unless_disabled?("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_STEFANWILLE_REDIS") do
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
          uri = @uri = URI.parse(url)
          path = uri.path
          @database = path[1..-1].to_i if path && path.size > 1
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
      def self.span_attributes(span, connection : Redis::Connection?, request)
        span["db.system.name"] = "redis"
        span["db.operation.name"] = OpenTelemetry::Instrumentation::RedisCommand.operation(request)
        span["db.query.text"] = OpenTelemetry::Instrumentation::RedisCommand.query_text(request)
        return unless connection

        span["db.namespace"] = (connection.database || 0).to_s
        connection.otel_address.try { |address| span["server.address"] = address }
        connection.otel_port.try { |port| span["server.port"] = port }
        connection.otel_transport.try { |transport| span["network.transport"] = transport }
      end

      # :nodoc:
      def self.in_command_span(connection : Redis::Connection?, request, &)
        OpenTelemetry.in_span(span_name(request)) do |span|
          span_attributes(span, connection, request)
          begin
            yield span
          rescue error
            span["error.type"] = error.class.name
            raise error
          end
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
      property trace_parent : OpenTelemetry::Propagation::TraceContext::TraceParent? = nil

      trace("value=") do
        OpenTelemetry.in_span("Redis::Future#value=") do |span|
          span.consumer!
          parent = OpenTelemetry::Span.build do |pspan|
            pspan.is_recording = false

            if tptid = trace_parent.try &.trace_id
              pspan.context.trace_id = tptid
              span.context.trace_id = tptid
            end
            if tpsid = trace_parent.try &.span_id
              pspan.context.span_id = tpsid
            end
          end
          span.parent = parent

          previous_def
        end
      end
    end

    class Redis::Strategy::SingleStatement
      trace("command") do
        Redis.in_command_span(@connection, request) do |span|
          span.client!
          previous_def
        end
      end
    end

    class Redis::Strategy::PauseDuringPipeline
      # This always raises, so it can't use a span block.
      def command(request : Request)
        span = OpenTelemetry.in_span(Redis.span_name(request))
        Redis.span_attributes(span, nil, request)
        previous_def
      rescue exception
        if span
          span["error.type"] = exception.class.name
          span.status.error!(exception.message)
          exception.span_status_message_set = true
        end
        raise exception
      ensure
        if span
          OpenTelemetry.trace.close_span(span)
        end
      end
    end

    class Redis::Strategy::PauseDuringTransaction
      # This always raises, so it can't use a span block.
      def command(request : Request)
        span = OpenTelemetry.in_span(Redis.span_name(request))
        Redis.span_attributes(span, nil, request)
        previous_def
      rescue exception
        if span
          span["error.type"] = exception.class.name
          span.status.error!(exception.message)
          exception.span_status_message_set = true
        end
        raise exception
      ensure
        if span
          OpenTelemetry.trace.close_span(span)
        end
      end
    end

    class Redis::Strategy::Pipeline
      trace("command") do
        Redis.in_command_span(@connection, request) do |span|
          span.producer!
          future = previous_def

          future.trace_parent = OpenTelemetry::Propagation::TraceContext::TraceParent.from_span_context(span.context)

          future
        end
      end
    end
  end
end
