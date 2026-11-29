require "../instrument"

# # OpenTelemetry::Instrumentation::RethinkDB
#
# ### Instruments
#   * RethinkDB::Connection
#   * RethinkDB::Connection::ResponseStream
#
# ### Reference: [https://github.com/kingsleyh/crystal-rethinkdb](https://github.com/kingsleyh/crystal-rethinkdb)
#
# ## Methods Affected
#
# - `RethinkDB::Connection#connect`
#
#   Trace the connection establishment to the database
#
# - `RethinkDB::Connection#authorise`
#
#   Trace authorisation with the database
#
# - `RethinkDB::Connection::ResponseStream#query_term`
#
#   `query_term` sends a ReQL query to the database and reads the response.
#
# - `RethinkDB::Connection::ResponseStream#query_continue`
#
#   `query_continue` follows a `query_term` and is primarily for lazily fetching
#   results from the query curso
#
struct OpenTelemetry::InstrumentationDocumentation::RethinkDB
end

# This allows opt-out of specific instrumentation at compile time, via environment variables.
# Refer to https://wyhaines.github.io/defined.cr/ for details about all supported check types.
unless_enabled?("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_RETHINKDB") do
  if_defined?(RethinkDB::Connection) do
    module OpenTelemetry::Instrumentation
      class RethinkDB < OpenTelemetry::Instrumentation::Instrument
      end
    end

    module RethinkDB
      class Connection
        trace("connect") do
          context = OpenTelemetry::Context.current
          return previous_def if context.instrumentation_suppressed?

          attrs = {"user" => user, "db" => db, "host" => host, "port" => port}
          OpenTelemetry::Instrumentation::RethinkDB::TRACER.in_span("RethinkDB Connect", kind: :client, context: context, attributes: attrs) do
            previous_def
          end
        end

        trace("authorise") do
          context = OpenTelemetry::Context.current
          return previous_def if context.instrumentation_suppressed?

          attrs = {"user" => user, "db" => db, "host" => host, "port" => port}
          OpenTelemetry::Instrumentation::RethinkDB::TRACER.in_span("RethinkDB Authorise", kind: :client, context: context, attributes: attrs) do
            previous_def
          end
        end

        struct ResponseStream
          trace("query_term") do
            context = OpenTelemetry::Context.current
            return previous_def if context.instrumentation_suppressed?

            attrs = {"user" => @conn.user, "db" => @conn.db, "host" => @conn.host, "port" => @conn.port}
            OpenTelemetry::Instrumentation::RethinkDB::TRACER.in_span("RethinkDB Query", kind: :client, context: context, attributes: attrs) do
              previous_def
            end
          end

          trace("query_continue") do
            context = OpenTelemetry::Context.current
            return previous_def if context.instrumentation_suppressed?

            attrs = {"user" => @conn.user, "db" => @conn.db, "host" => @conn.host, "port" => @conn.port}
            OpenTelemetry::Instrumentation::RethinkDB::TRACER.in_span("RethinkDB Query Continue", kind: :client, context: context, attributes: attrs) do
              previous_def
            end
          end
        end
      end
    end
  end
end
