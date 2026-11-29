require "../spec_helper"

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
    create = spans.find! { |span| span.name == "CREATE" }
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
    create = children.find! { |span| span.name == "CREATE" }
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
    create = spans.find! { |span| span.name == "CREATE" }
    attr(create, "db.namespace").should eq "./data.db"
    attr(create, "db.system.name").should eq "sqlite"
    attr(create, "db.query.text").should eq "create table contacts (name text, age integer, timestamp time)"
  end

  it "records sanitized query text, and never bound values or credentials" do
    exporter = install_db_exporter

    uri = URI.parse("sqlite3://spec-user:marker-42@./data.db")
    uri.password.should eq "marker-42"
    DB.open uri do |database|
      database.exec "create table contacts (name text, age integer)"
      database.exec "insert into contacts values (?, ?)", "sample-value-1", 30
      database.exec "insert into contacts values ('sample-value-2', 31)"
      database.query("select name from contacts where age > 30") { |result_set| result_set.each { result_set.read(String) } }
    end

    spans = exporter.finished_spans
    texts = spans.compact_map { |span| attr(span, "db.query.text").as?(String) }
    texts.should contain "insert into contacts values (?, ?)"
    texts.should contain "select name from contacts where age > ?"
    spans.each do |span|
      span.attributes.each do |_, value|
        ["sample-value-1", "sample-value-2", "marker-42", "spec-user"].each do |sentinel|
          value.unwrap.inspect.should_not contain sentinel
        end
      end
    end
  end

  it "uses the operation name for a span and falls back to the database system" do
    exporter = install_db_exporter
    DB.open "sqlite3::memory:" do |database|
      database.scalar("select ?", 1).should eq 1
      database.scalar("WITH x AS (SELECT 2) SELECT * FROM x").should eq 2
    end
    spans = exporter.finished_spans.select(&.kind.client?)

    spans.map(&.name).should eq ["SELECT", "sqlite"]
    attr(spans.last, "db.namespace").should eq ":memory:"
  end

  it "marks a failed statement with error.type" do
    exporter = install_db_exporter

    DB.open "sqlite3://./data.db" do |database|
      database.exec "create table contacts (name text primary key)"
      database.exec "insert into contacts values (?)", "one"
      expect_raises(SQLite3::Exception, /sample-value-1/) do
        database.exec "select json_extract('{}', ?)", "sample-value-1"
      end
    end

    failed = exporter.finished_spans.select { |span| attr(span, "error.type") }
    failed.size.should eq 1
    failed[0].name.should eq "SELECT"
    failed[0].events.should be_empty
    failed[0].status.description.should be_empty
    failed[0].inspect.should_not contain "sample-value-1"
    attr(failed[0], "error.type").should eq "SQLite3::Exception"
    failed[0].status.code.error?.should be_true
  end

  it "records errors from the first SQLite query step without recording values" do
    exporter = install_db_exporter
    DB.open "sqlite3::memory:" do |database|
      expect_raises(SQLite3::Exception, /sample-value-2/) do
        database.scalar "select json_extract('{}', ?)", "sample-value-2"
      end
    end

    span = exporter.finished_spans.find!(&.kind.client?)
    attr(span, "error.type").should eq "SQLite3::Exception"
    span.status.code.error?.should be_true
    span.status.description.should be_empty
    span.events.should be_empty
    span.inspect.should_not contain "sample-value-2"
  end

  it "finishes the SQLite query span when a result is closed before stepping" do
    exporter = install_db_exporter
    DB.open "sqlite3::memory:" do |database|
      result = database.query("select 1")
      exporter.finished_spans.select(&.kind.client?).should be_empty
      result.close
    end

    exporter.finished_spans.select(&.kind.client?).map(&.name).should eq ["SELECT"]
  end

  it "creates a span for a statement that fails to prepare" do
    exporter = install_db_exporter

    DB.open "sqlite3://./data.db" do |database|
      expect_raises(SQLite3::Exception, /marker-42/) { database.query_all "select 1 'sample-value-3' 'marker-42'", as: String }
    end

    span = exporter.finished_spans.find! { |candidate| candidate.name == "SELECT" }
    span.kind.client?.should be_true
    attr(span, "error.type").should eq "SQLite3::Exception"
    attr(span, "db.operation.name").should eq "SELECT"
    attr(span, "db.query.text").should eq "select ? ? ?"
    span.events.should be_empty
    span.status.description.should be_empty
    span.inspect.should_not contain "sample-value-3"
    span.inspect.should_not contain "marker-42"
  end
end

describe OpenTelemetry::Instrumentation::CrystalDB do
  it "replaces literals in query text, and keeps placeholders and identifiers" do
    cases = [
      {nil, "SELECT 'a@b.com', 42, -3.5e10, 0xFF, $1, ?, :name, t2", "SELECT ?, ?, -?, ?, $1, ?, :name, t2"},
      {nil, "SELECT 'it''s', 'é', 'unterminated", "SELECT ?, ?, ?"},
      {nil, %q(SELECT 'it\'s sample-value-4'), "SELECT ?"},
      {"unknown", %q(SELECT 'it\'s sample-value-5'), "SELECT ?"},
      {"postgresql", %q(SELECT E'O\'Brien sample-value-6', E'a\'b', 'nextvalue'), "SELECT ?, ?, ?"},
      {"postgresql", %q(SELECT "it's", 'sample-value-7', 'C:\', 1), %q(SELECT "it's", ?, ?, ?)},
      {"postgresql", "SELECT TRUE, false, NULL, true_value, :false", "SELECT ?, ?, NULL, true_value, :false"},
      {"postgresql", "SELECT $$body$$, $tag$more$tag$ -- note 123\n/* outer /* inner */ marker-42 */1", "SELECT ?, ? \n ?"},
      {"postgresql", "SELECT $tag$unterminated", "SELECT ?"},
      {"postgresql", "SELECT $é$sample-value-9$é$", "SELECT ?"},
      {"postgresql", %q(SELECT "unterminated), "SELECT ?"},
      {"sqlite", %q(SELECT "sample-value-10", "a""b"), "SELECT ?, ?"},
      {"mysql", %q(SELECT "a", `o'clock`, 'it\'s sample-value-5' # sample-value-8), %q(SELECT "a", `o'clock`, ? )},
      {"mariadb", "SELECT 1 # marker-42\n", "SELECT ? \n"},
      {"mysql", "SELECT `unterminated", "SELECT ?"},
    ]
    cases.each do |system, sql, expected|
      OpenTelemetry::Instrumentation::CrystalDB.sanitize(sql, system).should eq expected
    end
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
