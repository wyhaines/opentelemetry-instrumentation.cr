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
# - `DB::Statement#around_query_or_exec`: a span covers executing the statement.
#   For SQLite queries this includes the first result step, when SQLite first executes the query.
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
# - `db.query.text`: the query with string, numeric and Boolean literals replaced by `?`.
#   Parameterized text is also sanitized as a deliberate deviation from the semantic conventions.
# - `error.type`: the exception class, when the statement fails.
#
# Bound parameter values are never recorded. Query and prepare failures set Error status
# and the exception type. The span omits the exception message, backtrace and event.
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

OpenTelemetry::Instrumentation.unless_flag_enabled("OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_DB") do
  if_defined?(::DB::Statement) do
    {% begin %}
      {%
        db = @top_level.constant(:DB)
        database = db.constant(:Database)
        connection = db.constant(:Connection)
        session = db.constant(:SessionMethods)
        prepared = session.is_a?(TypeNode) ? session.constant(:PreparedQuery) : nil
        statement = db.constant(:Statement)
      %}
      {% if [database, connection, session, prepared, statement].all?(&.is_a?(TypeNode)) %}
        {%
          builders = %w[build_database build_connection].all? do |name|
            ::DB.class.methods.any? do |method|
              method.name == name && method.visibility == :private && !method.accepts_block? &&
                method.args.map(&.stringify) == ["uri : URI"]
            end
          end
          sessions = [session, prepared].all? do |type|
            type.methods.any? do |method|
              method.name == "build" && method.visibility == :public && !method.accepts_block? &&
                method.args.map(&.stringify) == ["query"] && method.return_type.stringify == "Stmt"
            end
          end
          prepared_session = prepared.methods.any? do |method|
            method.name == "initialize" && method.args.map(&.stringify) == ["session : Session"] &&
              method.body.stringify =~ /@session = session/
          end
          around = statement.methods.any? do |method|
            method.name == "around_query_or_exec" && method.visibility == :protected && method.accepts_block? &&
              method.block_arg.is_a?(Nop) && method.return_type.is_a?(Nop) &&
              method.args.size == 1 && method.args.first.name =~ /\A(args|__temp_[0-9]+)\z/ &&
              method.args.first.restriction.stringify == "Enumerable"
          end
          accessors = %w[connection command].all? do |name|
            statement.methods.any? { |method| method.name == name && method.args.empty? && !method.accepts_block? }
          end && connection.methods.any? { |method| method.name == "context" && method.args.empty? && !method.accepts_block? }
        %}
        {% if builders && sessions && prepared_session && around && accessors %}
      require "db/version" # crystal-db doesn't load VERSION by default.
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
          rescue ex
            OpenTelemetry.handle_error(ex, "Could not read the database operation")
            nil
          end

          # Returns *sql* with string and numeric literals replaced by `?`, and
          # comments removed, so that the values in a query are not recorded.
          # Placeholders such as `?`, `$1`, and `:name` are kept. It scans bytes:
          # every delimiter is ASCII, and UTF-8 never uses ASCII bytes to encode
          # other characters.
          def self.sanitize(sql : String, system : String? = nil) : String
            bytes = sql.to_slice
            mysql = system.in?("mysql", "mariadb")
            postgres = system == "postgresql"
            backslash_escapes = mysql || !system.in?("postgresql", "sqlite", "sqlite3")
            String.build(bytes.size) do |io|
              index = 0
              previous = ' '
              while index < bytes.size
                char = bytes[index].unsafe_chr
                peek = index + 1 < bytes.size ? bytes[index + 1].unsafe_chr : '\0'
                boundary = !identifier_char?(previous)
                escape_string = postgres && boundary && char.in?('E', 'e') && peek == '\''
                if char.in?('\'', '"', '`') || escape_string
                  start = index
                  finish = skip_quoted(bytes, index + (escape_string ? 1 : 0),
                    escape_string || (char == '\'' && backslash_escapes) || (char == '"' && mysql))
                  index = finish || bytes.size
                  if finish && !escape_string && (char == '`' || (char == '"' && !system.in?("sqlite", "sqlite3")))
                    io.write(bytes[start...index])
                  else
                    io << '?'
                  end
                  previous = '?'
                elsif (char == '-' && peek == '-') || (char == '#' && mysql)
                  index = bytes.index('\n'.ord.to_u8, index) || bytes.size
                  previous = ' '
                elsif char == '/' && peek == '*'
                  index = skip_block_comment(bytes, index, nested: postgres)
                  io << ' '
                  previous = ' '
                elsif char == '$' && boundary && peek.ascii_number?
                  start = index
                  index += 1
                  while index < bytes.size && bytes[index].unsafe_chr.ascii_number?
                    index += 1
                  end
                  io.write(bytes[start...index])
                  previous = '0'
                elsif char == '$' && boundary && (finish = dollar_quoted_end(bytes, index))
                  index = finish
                  io << '?'
                  previous = '?'
                elsif boundary && (char.ascii_number? || (char == '.' && peek.ascii_number?))
                  index = skip_number(bytes, index)
                  io << '?'
                  previous = '?'
                elsif char.ascii_letter? && boundary
                  start = index
                  index += 1
                  while index < bytes.size && identifier_char?(bytes[index].unsafe_chr)
                    index += 1
                  end
                  word = bytes[start...index]
                  if previous != ':' && (word.size.in?(4, 5) && String.new(word).downcase.in?("true", "false"))
                    io << '?'
                  else
                    io.write(word)
                  end
                  previous = bytes[index - 1].unsafe_chr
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

          private def self.skip_quoted(bytes : Bytes, index : Int32, backslash_escapes : Bool) : Int32?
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
            nil
          end

          private def self.skip_block_comment(bytes : Bytes, index : Int32, *, nested : Bool) : Int32
            depth = 1
            index += 2
            while index + 1 < bytes.size
              if bytes[index] == '*'.ord && bytes[index + 1] == '/'.ord
                depth -= 1
                return index + 2 if depth == 0

                index += 2
              elsif nested && bytes[index] == '/'.ord && bytes[index + 1] == '*'.ord
                depth += 1
                index += 2
              else
                index += 1
              end
            end
            bytes.size
          end

          # A PostgreSQL dollar-quoted string, `$$...$$` or `$tag$...$tag$`.
          # Returns nil if *index* doesn't start one.

          private def self.dollar_quoted_end(bytes : Bytes, index : Int32) : Int32?
            close = index + 1
            while close < bytes.size && (bytes[close].unsafe_chr.ascii_alphanumeric? || bytes[close] == '_'.ord || bytes[close] >= 0x80)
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
            operation || endpoint.try(&.system) || "DB"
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
          rescue ex
            OpenTelemetry.handle_error(ex, "Could not compute database statement attributes")
            {} of String => String | Int32
          end

          def self.trace_build_failure(session, sql : String, &)
            context = OpenTelemetry::Context.current
            return yield if context.instrumentation_suppressed?

            wall_start = Time.utc
            begin
              yield
            rescue error
              record_failure(session.otel_resolved_endpoint, sql, error, wall_start, context)
              raise error
            end
          end

          # Records a statement that failed before it could run.
          def self.record_failure(endpoint : Endpoint?, sql : String, error : Exception, wall_start : Time, context : OpenTelemetry::Context) : Nil
            operation = operation(sql)
            attrs = attributes(endpoint, sql, operation)
            attrs["error.type"] = error.class.name
            TRACER.in_span(span_name(endpoint, operation), kind: :client, context: context, start_time: wall_start, attributes: attrs) do |span|
              span.error!
            end
          end

          def self.record_error(span, error) : Nil
            span["error.type"] = error.class.name
            span.error!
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

      {%
        driver = @top_level.constant(:SQLite3)
        sqlite = driver.is_a?(TypeNode) ? driver.constant(:ResultSet) : nil
        sqlite_step = sqlite.is_a?(TypeNode) && sqlite.methods.any? do |method|
          method.name == "move_next" && method.visibility == :public && method.args.empty? &&
            !method.accepts_block? && method.return_type.stringify == "Bool"
        end && sqlite.methods.any? do |method|
          method.name == "do_close" && method.visibility == :protected && method.args.empty? &&
            !method.accepts_block? && method.return_type.is_a?(Nop)
        end
      %}
      {% if sqlite_step %}
        class SQLite3::ResultSet
          # :nodoc:
          setter otel_query_span : OpenTelemetry::Trace::Span?

          def move_next : Bool
            span = @otel_query_span
            @otel_query_span = nil
            previous_def
          rescue error
            span.try { |current| OpenTelemetry::Instrumentation::CrystalDB.record_error(current, error) }
            raise error
          ensure
            span.try &.end
          end

          protected def do_close
            span = @otel_query_span
            @otel_query_span = nil
            previous_def
          ensure
            span.try &.end
          end
        end
      {% end %}

      class DB::Statement
        protected def around_query_or_exec(args : Enumerable, &)
          context = OpenTelemetry::Context.current
          return previous_def(args) { yield } if context.instrumentation_suppressed?

          db = OpenTelemetry::Instrumentation::CrystalDB
          endpoint = connection.otel_resolved_endpoint
          operation = db.operation(command)
          attrs = db.attributes(endpoint, command, operation)
          span = db.tracer.start_span(db.span_name(endpoint, operation), kind: :client, context: context, attributes: attrs)
          {% if sqlite_step %}
            deferred = false
          {% end %}
          begin
            result = OpenTelemetry::Context.with(OpenTelemetry::Trace.with_span(span, context)) do
              previous_def(args) { yield }
            end
            {% if sqlite_step %}
              if result.is_a?(::SQLite3::ResultSet)
                result.otel_query_span = span
                deferred = true
              end
            {% end %}
            result
          rescue error
            db.record_error(span, error)
            raise error
          ensure
            {% if sqlite_step %}
              span.end unless deferred
            {% else %}
              span.end
            {% end %}
          end
        end
      end
      end
        {% end %}
      {% end %}
      {% end %}
  end
end
