require "../instrument"

# # OpenTelemetry::Instrumentation::CrystalDB
#
# ### Instruments
#
#   * DB::Statement
#   * DB::SessionMethods
#
# ### Reference: [http://crystal-lang.github.io/crystal-db/api/latest/DB.html](http://crystal-lang.github.io/crystal-db/api/latest/DB.html)
#
# This instrumentation traces every query and exec made through the `DB` shard, with any driver.
#
# ## Methods Affected
#
# - `DB::Statement`: wrapped with `DB::Statement#def_around_query_or_exec`, crystal-db's own hook for this.
#   A span covers executing the statement. Reading the rows of a result set happens after the span ends.
# - `DB::SessionMethods#build` and `DB::SessionMethods::PreparedQuery#build`: a statement that fails to
#   prepare gets a span with the error.
# - `DB.build_database` and `DB.build_connection`: these record where a database or connection points.
#   The URI itself is not kept, since it can carry credentials.
#
# ## Span Attributes
#
# Spans follow the OpenTelemetry database semantic conventions:
#
# - `db.system.name`: `postgresql`, `mysql`, `sqlite`, or the URI scheme for other drivers.
# - `db.namespace`: the database name, or the file for SQLite.
# - `server.address` and `server.port`, when the URI names them.
# - `db.operation.name`: the leading SQL keyword, such as `SELECT`, when it is unambiguous.
# - `db.query.text`: the query with string and numeric literals replaced by `?`.
# - `error.type`: the exception class, when the statement fails.
#
# Bound parameter values are never recorded.
#
# ## Configuration
#
# - `OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_DB`
#
#   If set, this will **disable** the `DB` instrumentation.
#
# ## Version Restrictions
#
# * DB >= 0.15.0
#
struct OpenTelemetry::InstrumentationDocumentation::CrystalDB
end

unless_enabled?("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_DB") do
  if_defined?(::DB::Statement) do
    require "db/version" # The VERSION doesn't appear to be required by default.
  end

  if_defined?(::DB::Statement) do
    if_version?(DB, :>=, "0.15.0") do
      # :nodoc:
      module OpenTelemetry::Instrumentation
        class CrystalDB < OpenTelemetry::Instrumentation::Instrument
          # Where a database or connection points, taken from its URI.
          record Endpoint, system : String, namespace : String? = nil, address : String? = nil, port : Int32? = nil

          OPERATIONS = %w[SELECT INSERT UPDATE DELETE MERGE UPSERT REPLACE CREATE ALTER DROP TRUNCATE
            BEGIN START COMMIT ROLLBACK SAVEPOINT RELEASE SET SHOW USE PRAGMA EXPLAIN ANALYZE VACUUM
            GRANT REVOKE CALL EXEC EXECUTE COPY LOCK]

          # Reads the endpoint the same way the drivers read their URIs.
          def self.endpoint(uri : URI) : Endpoint
            params = uri.query_params
            path = uri.path.lchop('/').presence
            case scheme = uri.scheme.to_s.downcase
            when "sqlite3", "sqlite"
              Endpoint.new("sqlite", URI.decode_www_form((uri.hostname || "") + uri.path).presence)
            when "postgres", "postgresql"
              Endpoint.new(
                "postgresql",
                path,
                uri.hostname.presence || params["host"]?.presence,
                uri.port || params["port"]?.try(&.to_i?))
            when "mysql", "mariadb"
              namespace = params["database"]?.presence
              if host = uri.hostname.presence
                Endpoint.new(scheme, namespace || path, host, uri.port)
              else
                # Without a host, the path is the Unix socket.
                Endpoint.new(scheme, namespace, uri.path.presence)
              end
            else
              Endpoint.new(scheme, path, uri.hostname.presence, uri.port)
            end
          end

          # The leading SQL keyword, skipping whitespace and comments, if it is
          # one that names the operation on its own.
          def self.operation(sql : String) : String?
            keyword = /\A(?:\s|--[^\r\n]*(?:\r?\n|\z)|\/\*.*?\*\/|\()*([A-Za-z]+)\b/m.match(sql).try(&.[1].upcase)
            keyword if keyword && OPERATIONS.includes?(keyword)
          end

          # Returns *sql* with string and numeric literals replaced by `?`, and
          # comments removed, so that the values in a query are not recorded.
          # Placeholders such as `?`, `$1`, and `:name` are kept. It scans bytes:
          # every delimiter is ASCII, and UTF-8 never uses ASCII bytes to encode
          # other characters.
          # ameba:disable Metrics/CyclomaticComplexity
          def self.sanitize(sql : String, system : String? = nil) : String
            bytes = sql.to_slice
            backslash_escapes = system == "mysql" || system == "mariadb"
            String.build(bytes.size) do |io|
              index = 0
              previous = ' '
              while index < bytes.size
                char = bytes[index].unsafe_chr
                peek = index + 1 < bytes.size ? bytes[index + 1].unsafe_chr : '\0'
                if char == '\'' || (char == '"' && backslash_escapes)
                  index = skip_quoted(bytes, index, backslash_escapes)
                  io << '?'
                  previous = '?'
                elsif char == '-' && peek == '-'
                  index = bytes.index('\n'.ord.to_u8, index) || bytes.size
                  previous = ' '
                elsif char == '/' && peek == '*'
                  index = skip_block_comment(bytes, index)
                  io << ' '
                  previous = ' '
                elsif char == '$' && peek.ascii_number?
                  io << '$'
                  index += 1
                  while index < bytes.size && bytes[index].unsafe_chr.ascii_number?
                    io.write_byte(bytes[index])
                    index += 1
                  end
                  previous = '0'
                elsif char == '$' && (finish = dollar_quoted_end(bytes, index))
                  index = finish
                  io << '?'
                  previous = '?'
                elsif (char.ascii_number? || (char == '.' && peek.ascii_number?)) && !identifier_char?(previous)
                  index = skip_number(bytes, index)
                  io << '?'
                  previous = '?'
                else
                  io.write_byte(bytes[index])
                  previous = char
                  index += 1
                end
              end
            end
          end

          private def self.identifier_char?(char : Char) : Bool
            char.ascii_alphanumeric? || char.in?('_', '$', '@', '#') || char.ord >= 0x80
          end

          # The skip methods take the index where a token starts and return the
          # index just past it. These comments sit apart from the defs: `crystal docs`
          # attaches a comment to a following `private def` inside this macro block,
          # and the re-parsed expansion then fails.

          private def self.skip_quoted(bytes : Bytes, index : Int32, backslash_escapes : Bool) : Int32
            quote = bytes[index]
            index += 1
            while index < bytes.size
              byte = bytes[index]
              index += 1
              if byte == '\\'.ord && backslash_escapes
                index += 1
              elsif byte == quote
                return index unless index < bytes.size && bytes[index] == quote

                index += 1 # A doubled quote is an escaped quote.
              end
            end
            Math.min(index, bytes.size)
          end

          private def self.skip_block_comment(bytes : Bytes, index : Int32) : Int32
            index += 2
            while index + 1 < bytes.size
              return index + 2 if bytes[index] == '*'.ord && bytes[index + 1] == '/'.ord

              index += 1
            end
            bytes.size
          end

          # A PostgreSQL dollar-quoted string, `$$...$$` or `$tag$...$tag$`.
          # Returns nil if *index* doesn't start one.

          private def self.dollar_quoted_end(bytes : Bytes, index : Int32) : Int32?
            close = index + 1
            while close < bytes.size && (bytes[close].unsafe_chr.ascii_alphanumeric? || bytes[close] == '_'.ord)
              close += 1
            end
            return unless close < bytes.size && bytes[close] == '$'.ord

            tag = bytes[index..close]
            body = close + 1
            found = (body..(bytes.size - tag.size)).find { |start| bytes[start, tag.size] == tag }
            found ? found + tag.size : bytes.size
          end

          private def self.skip_number(bytes : Bytes, index : Int32) : Int32
            if bytes[index] == '0'.ord && index + 1 < bytes.size && bytes[index + 1].unsafe_chr.in?('x', 'X')
              return skip_hex_digits(bytes, index + 2)
            end

            while index < bytes.size
              char = bytes[index].unsafe_chr
              if char.ascii_number? || char == '.'
                index += 1
              elsif char.in?('e', 'E') && index + 1 < bytes.size &&
                    (bytes[index + 1].unsafe_chr.ascii_number? || bytes[index + 1].unsafe_chr.in?('+', '-'))
                index += 2
              else
                break
              end
            end
            index
          end

          private def self.skip_hex_digits(bytes : Bytes, index : Int32) : Int32
            while index < bytes.size && bytes[index].unsafe_chr.hex?
              index += 1
            end
            index
          end

          def self.span_name(endpoint : Endpoint?, operation : String?) : String
            target = endpoint.try(&.namespace)
            if operation && target
              "#{operation} #{target}"
            else
              operation || target || endpoint.try(&.system) || "DB"
            end
          end

          def self.attributes(endpoint : Endpoint?, sql : String, operation : String?)
            attributes = {"db.query.text" => sanitize(sql, endpoint.try(&.system))} of String => String | Int32
            attributes["db.operation.name"] = operation if operation
            if endpoint
              attributes["db.system.name"] = endpoint.system
              endpoint.namespace.try { |namespace| attributes["db.namespace"] = namespace }
              endpoint.address.try { |address| attributes["server.address"] = address }
              endpoint.port.try { |port| attributes["server.port"] = port }
            end
            attributes
          end

          def self.trace_build_failure(session, sql : String, &)
            context = OpenTelemetry::Context.current
            return yield if context.instrumentation_suppressed?

            wall_start = Time.utc
            begin
              yield
            rescue error
              record_failure(session.otel_resolved_endpoint, sql, error, wall_start, context)
            end
          end

          # Records a statement that failed before it could run, then re-raises it.
          def self.record_failure(endpoint : Endpoint?, sql : String, error : Exception, wall_start : Time, context : OpenTelemetry::Context) : NoReturn
            operation = operation(sql)
            attrs = attributes(endpoint, sql, operation)
            attrs["error.type"] = error.class.name
            TRACER.in_span(span_name(endpoint, operation), kind: :client, context: context, start_time: wall_start, attributes: attrs) do |span|
              span.record_exception(error)
              span.error!(error.message)
            end
            raise error
          end
        end
      end

      class DB::Database
        # :nodoc:
        property otel_endpoint : OpenTelemetry::Instrumentation::CrystalDB::Endpoint? = nil

        # :nodoc:
        def otel_resolved_endpoint : OpenTelemetry::Instrumentation::CrystalDB::Endpoint?
          @otel_endpoint
        end
      end

      abstract class DB::Connection
        # :nodoc:
        property otel_endpoint : OpenTelemetry::Instrumentation::CrystalDB::Endpoint? = nil

        # :nodoc:
        def otel_resolved_endpoint : OpenTelemetry::Instrumentation::CrystalDB::Endpoint?
          @otel_endpoint || context.as?(DB::Database).try(&.otel_endpoint)
        end
      end

      # Statements are built, and prepared statements prepared, before they
      # run. Pooled queries prepare through `PreparedQuery#build`; the others
      # through `SessionMethods#build`.
      module DB::SessionMethods(Session, Stmt)
        def build(query) : Stmt
          OpenTelemetry::Instrumentation::CrystalDB.trace_build_failure(self, query) { previous_def }
        end

        struct PreparedQuery(Session, Stmt)
          def build(query) : Stmt
            OpenTelemetry::Instrumentation::CrystalDB.trace_build_failure(@session, query) { previous_def }
          end
        end
      end

      # Every `DB.open` and `DB.connect` overload ends up in one of these.
      # crystal-db 0.12 removed the URI getters, so the endpoint is recorded here.
      module DB
        private def self.build_database(uri : URI)
          database = previous_def
          begin
            database.otel_endpoint = OpenTelemetry::Instrumentation::CrystalDB.endpoint(uri)
          rescue ex
            OpenTelemetry.handle_error(ex, "Could not read the database endpoint")
          end
          database
        end

        private def self.build_connection(uri : URI)
          connection = previous_def
          begin
            connection.otel_endpoint = OpenTelemetry::Instrumentation::CrystalDB.endpoint(uri)
          rescue ex
            OpenTelemetry.handle_error(ex, "Could not read the database endpoint")
          end
          connection
        end
      end

      class DB::Statement
        def_around_query_or_exec do |_args|
          context = OpenTelemetry::Context.current
          next yield if context.instrumentation_suppressed?

          db = OpenTelemetry::Instrumentation::CrystalDB
          endpoint = connection.otel_resolved_endpoint
          operation = db.operation(command)
          attrs = db.attributes(endpoint, command, operation)
          db.tracer.in_span(db.span_name(endpoint, operation), kind: :client, context: context, attributes: attrs) do |span|
            yield
          rescue error
            span["error.type"] = error.class.name
            raise error
          end
        end
      end
    end
  end
end
