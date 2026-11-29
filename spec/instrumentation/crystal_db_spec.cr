require "../spec_helper"
require "sqlite3"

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

private def install_db_exporter
  OTelHarness.install(OpenTelemetry::SDK::Resources::Resource.create({"service.name" => "Crystal OTel Instrumentation - DB::Statement"}))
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
    exporter = install_db_exporter
    SetupDB.call
    spans = exporter.finished_spans.select(&.kind.client?)

    spans.size.should eq 5
    spans.map(&.trace_id).uniq!.size.should eq 5
    create = spans.find! { |span| span.name == "CREATE ./data.db" }
    create.resource.attributes["service.name"]?.try(&.unwrap).should eq "Crystal OTel Instrumentation - DB::Statement"
    attr(create, "db.namespace").should eq "./data.db"
    spans.map { |span| attr(span, "db.query.text") }.should contain("select name, age, timestamp from contacts order by age desc")
  end

  it "will create multiple spans for db activity under an existing trace" do
    exporter = install_db_exporter

    OTelHarness::TRACER.in_span("Do a bunch of DB Queries") { SetupDB.call }

    spans = exporter.finished_spans
    parent = spans.find! { |span| span.name == "Do a bunch of DB Queries" }
    parent.kind.internal?.should be_true
    children = spans.select(&.kind.client?)
    children.size.should eq 5
    children.each do |child|
      child.trace_id.should eq parent.trace_id
      child.parent_span_context.span_id.should eq parent.span_id
      attr(child, "db.namespace").should eq "./data.db"
    end
    create = children.find! { |span| span.name == "CREATE ./data.db" }
    attr(create, "db.query.text").should eq "create table contacts (name text, age integer, timestamp time)"
  end

  it "will create traces and spans for the DB.connect (single-connection) path" do
    exporter = install_db_exporter

    DB.connect "sqlite3://./data.db" do |connection|
      connection.exec "create table contacts (name text, age integer, timestamp time)"
      connection.exec "insert into contacts values (?, ?, ?)", "John Doe", 30, Time.local
      connection.scalar "select max(age) from contacts"
    end

    spans = exporter.finished_spans.select(&.kind.client?)
    spans.size.should eq 3
    create = spans.find! { |span| span.name == "CREATE ./data.db" }
    attr(create, "db.namespace").should eq "./data.db"
    attr(create, "db.system.name").should eq "sqlite"
    attr(create, "db.query.text").should eq "create table contacts (name text, age integer, timestamp time)"
  end

  it "records sanitized query text, and never bound values or credentials" do
    exporter = install_db_exporter

    DB.open "sqlite3://./data.db" do |database|
      database.exec "create table contacts (name text, age integer)"
      database.exec "insert into contacts values (?, ?)", "Bound Secret", 30
      database.exec "insert into contacts values ('Literal Secret', 31)"
      database.query("select name from contacts where age > 30") { |result_set| result_set.each { result_set.read(String) } }
    end

    spans = exporter.finished_spans
    texts = spans.compact_map { |span| attr(span, "db.query.text").as?(String) }
    texts.join.should_not contain "Bound Secret"
    texts.join.should_not contain "Literal Secret"
    texts.should contain "insert into contacts values (?, ?)"
    texts.should contain "select name from contacts where age > ?"
    spans.each do |span|
      attr(span, "db.query_args").should be_nil
      attr(span, "db.connection_string").should be_nil
    end
  end

  it "marks a failed statement with error.type" do
    exporter = install_db_exporter

    DB.open "sqlite3://./data.db" do |database|
      database.exec "create table contacts (name text primary key)"
      database.exec "insert into contacts values (?)", "one"
      expect_raises(SQLite3::Exception) { database.exec "insert into contacts values (?)", "one" }
    end

    failed = exporter.finished_spans.select { |span| attr(span, "error.type") }
    failed.size.should eq 1
    failed[0].name.should eq "INSERT ./data.db"
    attr(failed[0], "error.type").should eq "SQLite3::Exception"
    failed[0].status.code.error?.should be_true
  end

  it "creates a span for a statement that fails to prepare" do
    exporter = install_db_exporter

    DB.open "sqlite3://./data.db" do |database|
      expect_raises(SQLite3::Exception, /no such table/) { database.query_all "select * from missing_table", as: String }
    end

    span = exporter.finished_spans.find! { |candidate| candidate.name == "SELECT ./data.db" }
    span.kind.client?.should be_true
    attr(span, "error.type").should eq "SQLite3::Exception"
    attr(span, "db.operation.name").should eq "SELECT"
    attr(span, "db.query.text").should eq "select * from missing_table"
    span.events.map(&.name).should eq ["exception"]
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
