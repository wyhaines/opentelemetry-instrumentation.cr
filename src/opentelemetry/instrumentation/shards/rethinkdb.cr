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
OpenTelemetry::Instrumentation.unless_flag_enabled("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_RETHINKDB") do
  if_defined?(RethinkDB::Connection::ResponseStream) do
    {% begin %}
    {%
      connection = ::RethinkDB::Connection
      stream = ::RethinkDB::Connection::ResponseStream
      connection_hooks = [
        {"connect", [] of String}, {"authorise", ["user : String", "password : String"]},
      ].all? do |hook|
        methods = connection.methods.select { |method| method.name == hook[0] }
        methods.size == 1 && methods.all? do |method|
          method.visibility == :private && !method.accepts_block? && !method.splat_index && method.double_splat.is_a?(Nop) &&
            method.args.map(&.stringify) == hook[1]
        end
      end
      endpoint = %w[db host port].all? do |name|
        connection.methods.any? { |method| method.name == name && method.visibility == :public && method.args.empty? && !method.accepts_block? }
      end
      stream_hooks = [{"query_term", ["term"]}, {"query_continue", [] of String}].all? do |hook|
        methods = stream.methods.select { |method| method.name == hook[0] }
        methods.size == 1 && methods.all? do |method|
          method.visibility == :public && !method.accepts_block? && !method.splat_index && method.double_splat.is_a?(Nop) &&
            method.args.map(&.stringify) == hook[1]
        end
      end
      stream_connection = stream.methods.any? do |method|
        method.name == "initialize" && method.args.first && method.args.first.stringify == "conn : Connection" &&
          method.body.stringify =~ /@conn = conn/
      end
    %}
    {% if connection_hooks && endpoint && stream_hooks && stream_connection %}
      class OpenTelemetry::Instrumentation::RethinkDB < OpenTelemetry::Instrumentation::Instrument
        # :nodoc:
        def self.trace_connection(connection, name, &)
          context = OpenTelemetry::Context.current
          return yield if context.instrumentation_suppressed?

          attributes = endpoint_attributes(connection)
          TRACER.in_span(name, kind: :client, context: context, attributes: attributes, record_exception: false) do |span|
            yield
          rescue error
            span["error.type"] = error.class.name
            span.error!
            raise error
          end
        end

        private def self.endpoint_attributes(connection)
          OpenTelemetry::Attributes.build do |attributes|
            attributes["db.system.name"] = "rethinkdb"
            connection.db.try { |value| attributes["db.namespace"] = value }
            connection.host.try { |value| attributes["server.address"] = value }
            connection.port.try { |value| attributes["server.port"] = value }
          end
        rescue ex
          OpenTelemetry.handle_error(ex, "Could not read the RethinkDB endpoint")
          OpenTelemetry::Attributes::EMPTY
        end
      end

      class RethinkDB::Connection
        trace("connect") do
          OpenTelemetry::Instrumentation::RethinkDB.trace_connection(self, "RethinkDB Connect") { previous_def }
        end

        trace("authorise") do
          OpenTelemetry::Instrumentation::RethinkDB.trace_connection(self, "RethinkDB Authorise") { previous_def }
        end

        struct ResponseStream
          trace("query_term") do
            OpenTelemetry::Instrumentation::RethinkDB.trace_connection(@conn, "RethinkDB Query") { previous_def }
          end

          trace("query_continue") do
            OpenTelemetry::Instrumentation::RethinkDB.trace_connection(@conn, "RethinkDB Query Continue") { previous_def }
          end
        end
      end
    {% end %}
    {% end %}
  end
end
