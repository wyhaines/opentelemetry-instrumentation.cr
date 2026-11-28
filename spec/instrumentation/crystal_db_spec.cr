require "../spec_helper"
require "sqlite3"

SetupIOAndOtel = -> do
  memory = IO::Memory.new
  OpenTelemetry.configure do |config|
    config.service_name = "Crystal OTel Instrumentation - DB::Statement"
    config.service_version = "1.0.0"
    config.exporter = OpenTelemetry::Exporter.new(variant: :io, io: memory)
  end

  memory
end

SetupDB = -> do
  DB.open "sqlite3://./data.db" do |database|
    database.exec "create table contacts (name text, age integer, timestamp time)"
    database.exec "insert into contacts values (?, ?, ?)", "John Doe", 30, Time.local

    args = [] of DB::Any
    args << "Sarah"
    args << 33
    args << Time.utc
    database.exec "insert into contacts values (?, ?, ?)", args: args
    database.scalar "select max(age) from contacts" # => 33
    database.query "select name, age, timestamp from contacts order by age desc" do |result_set|
      result_set.each do
        "#{result_set.read(String)} (#{result_set.read(Int32)})"
      end
    end
  end
end

ExtractTraces = ->(memory : IO::Memory) do
  memory.rewind
  strings = memory.gets_to_end
  json_finder = FindJson.new(strings)

  traces = [] of JSON::Any
  while json = json_finder.pull_json
    traces << JSON.parse(json)
  end

  traces
end

describe DB::Statement, tags: "DB::Statement" do
  before_each do
    if File.exists?("data.db")
      File.delete("data.db")
    end
  end

  after_each do
    if File.exists?("data.db")
      File.delete("data.db")
    end
  end

  it "will create traces and spans for db activity even if there is no top level span" do
    memory = SetupIOAndOtel.call
    SetupDB.call
    traces = ExtractTraces.call(memory)

    traces.size.should eq 5
    traces[0]["resource"]["service.name"].should eq "Crystal OTel Instrumentation - DB::Statement"
    traces[0]["spans"][0]["kind"].should eq 3
    traces[0]["spans"][0]["name"].should eq "CREATE ./data.db"
    traces[0]["spans"][0]["attributes"]["db.namespace"].should eq "./data.db"
    traces[4]["spans"][0]["attributes"]["db.query.text"].should eq "select name, age, timestamp from contacts order by age desc"
  end

  it "will create multiple spans for db activity under an existing trace" do
    memory = SetupIOAndOtel.call

    OpenTelemetry.trace.in_span("Do a bunch of DB Queries") do
      SetupDB.call
    end

    traces = ExtractTraces.call(memory)
    traces.size.should eq 1
    traces[0]["resource"]["service.name"].should eq "Crystal OTel Instrumentation - DB::Statement"
    traces[0]["spans"][0]["kind"].should eq 1
    traces[0]["spans"][0]["name"].should eq "Do a bunch of DB Queries"
    parent_span_id = traces[0]["spans"][0]["spanId"]
    traces[0]["spans"][1]["kind"].should eq 3
    traces[0]["spans"][1]["name"].should eq "SELECT ./data.db"
    traces[0]["spans"][1]["attributes"]["db.namespace"].should eq "./data.db"
    traces[0]["spans"][1]["parentSpanId"].should eq parent_span_id
    traces[0]["spans"][5]["attributes"]["db.query.text"].should eq "create table contacts (name text, age integer, timestamp time)"
  end

  it "will create traces and spans for the DB.connect (single-connection) path" do
    memory = SetupIOAndOtel.call

    # Mirror SetupDB's multi-query shape so the async IO exporter fiber has
    # natural yield points to drain before we read the memory buffer. Without
    # the QUERY-with-iteration tail, the last span(s) can race with block exit
    # and end up unflushed.
    DB.connect "sqlite3://./data.db" do |connection|
      connection.exec "create table contacts (name text, age integer, timestamp time)"
      connection.exec "insert into contacts values (?, ?, ?)", "John Doe", 30, Time.local
      connection.scalar "select max(age) from contacts"
      connection.query "select name, age from contacts" do |result_set|
        result_set.each do
          "#{result_set.read(String)} (#{result_set.read(Int32)})"
        end
      end
    end

    traces = ExtractTraces.call(memory)
    db_traces = traces.select { |trace| trace["spans"][0]["kind"] == 3 }

    # Sanity: at least the CREATE span must have made it through.
    db_traces.size.should be >= 1
    create_trace = db_traces.find! { |trace| trace["spans"][0]["name"] == "CREATE ./data.db" }
    create_trace["spans"][0]["attributes"]["db.namespace"].should eq "./data.db"
    create_trace["spans"][0]["attributes"]["db.system.name"].should eq "sqlite"
    create_trace["spans"][0]["attributes"]["db.query.text"].should eq "create table contacts (name text, age integer, timestamp time)"
  end

  it "records sanitized query text, and never bound values or credentials" do
    memory = SetupIOAndOtel.call

    DB.open "sqlite3://./data.db" do |database|
      database.exec "create table contacts (name text, age integer)"
      database.exec "insert into contacts values (?, ?)", "Bound Secret", 30
      database.exec "insert into contacts values ('Literal Secret', 31)"
      database.query("select name from contacts where age > 30") { |result_set| result_set.each { result_set.read(String) } }
    end
    OpenTelemetry.provider.shutdown.should be_true

    output = memory.to_s
    output.should_not contain "Bound Secret"
    output.should_not contain "Literal Secret"
    spans = ExtractTraces.call(memory).flat_map(&.["spans"].as_a)
    texts = spans.compact_map(&.["attributes"]["db.query.text"]?.try(&.as_s))
    texts.should contain "insert into contacts values (?, ?)"
    texts.should contain "select name from contacts where age > ?"
    spans.each do |span|
      span["attributes"]["db.query_args"]?.should be_nil
      span["attributes"]["db.connection_string"]?.should be_nil
    end
  end

  it "marks a failed statement with error.type" do
    memory = SetupIOAndOtel.call

    DB.open "sqlite3://./data.db" do |database|
      database.exec "create table contacts (name text primary key)"
      database.exec "insert into contacts values (?)", "one"
      expect_raises(SQLite3::Exception) { database.exec "insert into contacts values (?)", "one" }
    end
    OpenTelemetry.provider.shutdown.should be_true

    failed = ExtractTraces.call(memory).map(&.["spans"][0]).select(&.["attributes"]["error.type"]?)
    failed.size.should eq 1
    failed[0]["name"].should eq "INSERT ./data.db"
    failed[0]["attributes"]["error.type"].should eq "SQLite3::Exception"
    failed[0]["status"].as_s.should contain %("code":2)
  end

  it "creates a span for a statement that fails to prepare" do
    memory = SetupIOAndOtel.call

    DB.open "sqlite3://./data.db" do |database|
      expect_raises(SQLite3::Exception, /no such table/) { database.query_all "select * from missing_table", as: String }
    end
    OpenTelemetry.provider.shutdown.should be_true

    span = ExtractTraces.call(memory).map(&.["spans"][0]).find! { |candidate| candidate["name"] == "SELECT ./data.db" }
    span["kind"].should eq 3
    span["attributes"]["error.type"].should eq "SQLite3::Exception"
    span["attributes"]["db.operation.name"].should eq "SELECT"
    span["attributes"]["db.query.text"].should eq "select * from missing_table"
  end
end

describe OpenTelemetry::Instrumentation::CrystalDB do
  it "replaces literals in query text, and keeps placeholders and identifiers" do
    sanitize = ->(sql : String, system : String?) { OpenTelemetry::Instrumentation::CrystalDB.sanitize(sql, system) }

    sanitize.call("SELECT * FROM users WHERE email = 'a@b.com' AND id = 42 LIMIT 10", nil)
      .should eq "SELECT * FROM users WHERE email = ? AND id = ? LIMIT ?"
    sanitize.call("insert into t2 values ('it''s', -3.5e10, 0xFF, $1, ?, :name)", nil)
      .should eq "insert into t2 values (?, -?, ?, $1, ?, :name)"
    sanitize.call(%(SELECT "a" FROM t WHERE x = "secret" AND y = 'it\\'s'), "mysql")
      .should eq "SELECT ? FROM t WHERE x = ? AND y = ?"
    sanitize.call(%(SELECT "a" FROM t WHERE x = 'C:\\' AND y = 1), "postgresql")
      .should eq %(SELECT "a" FROM t WHERE x = ? AND y = ?)
    sanitize.call("SELECT $$body$$, $tag$more$tag$ FROM t -- note 123\nWHERE a = /* 99 */ 1", "postgresql")
      .should eq "SELECT ?, ? FROM t \nWHERE a =   ?"
    sanitize.call("update t set a = 'é' where b = 'unterminated", nil).should eq "update t set a = ? where b = ?"
  end

  it "names the operation only when the leading keyword is unambiguous" do
    operation = ->(sql : String) { OpenTelemetry::Instrumentation::CrystalDB.operation(sql) }

    operation.call("  select 1").should eq "SELECT"
    operation.call("/* lead */ -- line\n(SELECT 1)").should eq "SELECT"
    operation.call("WITH x AS (SELECT 1) SELECT * FROM x").should be_nil
    operation.call("").should be_nil
  end

  it "reads the endpoint from a URI the way the drivers do, without credentials" do
    endpoint = ->(uri : String) { OpenTelemetry::Instrumentation::CrystalDB.endpoint(URI.parse(uri)) }
    endpoint_type = OpenTelemetry::Instrumentation::CrystalDB::Endpoint

    endpoint.call("postgres://user:pw@db.example:6543/app?sslpassword=x")
      .should eq endpoint_type.new("postgresql", "app", "db.example", 6543)
    endpoint.call("postgres:///app?host=/var/run/postgresql&port=5433")
      .should eq endpoint_type.new("postgresql", "app", "/var/run/postgresql", 5433)
    endpoint.call("mysql://root:pw@127.0.0.1/ignored?database=real")
      .should eq endpoint_type.new("mysql", "real", "127.0.0.1", nil)
    endpoint.call("mysql:///var/run/mysqld.sock?database=app")
      .should eq endpoint_type.new("mysql", "app", "/var/run/mysqld.sock", nil)
    endpoint.call("sqlite3://./data%20base.db").should eq endpoint_type.new("sqlite", "./data base.db")
  end
end
