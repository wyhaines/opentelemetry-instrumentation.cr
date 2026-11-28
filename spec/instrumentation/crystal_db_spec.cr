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
    traces[0]["spans"][0]["name"].should eq "data.db->CREATE"
    traces[0]["spans"][0]["attributes"]["db.name"].should eq "data.db"
    traces[4]["spans"][0]["attributes"]["db.statement"].should eq "select name, age, timestamp from contacts order by age desc"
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
    traces[0]["spans"][1]["name"].should eq "data.db->SELECT"
    traces[0]["spans"][1]["attributes"]["db.name"].should eq "data.db"
    traces[0]["spans"][1]["parentSpanId"].should eq parent_span_id
    traces[0]["spans"][5]["attributes"]["db.statement"].should eq "create table contacts (name text, age integer, timestamp time)"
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
    create_trace = db_traces.find! { |trace| trace["spans"][0]["name"] == "data.db->CREATE" }
    create_trace["spans"][0]["attributes"]["db.name"].should eq "data.db"
    create_trace["spans"][0]["attributes"]["db.system"].should eq "sqlite3"
    create_trace["spans"][0]["attributes"]["db.statement"].should eq "create table contacts (name text, age integer, timestamp time)"
  end
end
