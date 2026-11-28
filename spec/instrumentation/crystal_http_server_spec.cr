require "../spec_helper"
require "./websocket_spec_helper"

private class HTTPServerSpecServer < HTTP::Server
  getter connection_finished = Channel(Nil).new(1)

  protected def dispatch(io)
    spawn do
      handle_client(io)
    ensure
      connection_finished.send(nil)
    end
  end
end

describe HTTP::Server, tags: ["HTTP::Server"] do
  it_may_focus_and_it "should have instrumented HTTP::Server" do
    Tracer::TRACED_METHODS_BY_RECEIVER[HTTP::Server]?.should be_truthy
  end

  it "should generate otel traces" do
    memory = IO::Memory.new
    exporter = OpenTelemetry::Exporter.new(variant: :io, io: memory)
    previous_provider = OpenTelemetry.provider
    OpenTelemetry.trace_provider do |config|
      config.service_name = "Crystal OTel Instrumentation - HTTP::Server"
      config.service_version = "1.0.0"
      config.exporter = exporter
    end

    server = HTTPServerSpecServer.new do |context|
      context.response.content_type = "text/plain"
      context.response.print "Hello world!"
    end
    address = server.bind_unused_port("127.0.0.1")
    url = "http://#{address}/"

    run_server(server) do
      HTTP::Client.get(url).body.should eq "Hello world!"
      select
      when server.connection_finished.receive
      when timeout(5.seconds)
        raise "HTTP connection did not finish"
      end
    end
    exporter.shutdown.should be_true

    client_traces, server_traces = FindJson.from_io(memory)
    client_spans = client_traces.flat_map(&.["spans"].as_a)
    client = client_spans.find! { |span| span["name"] == "HTTP::Client GET" }
    client["kind"].should eq 3
    client["attributes"]["http.url"].should eq url

    connection_trace = server_traces.find! do |trace|
      trace["spans"].as_a.any? { |span| span["name"] == "HTTP::Server connection" }
    end
    connection = connection_trace["spans"].as_a.find! { |span| span["name"] == "HTTP::Server connection" }
    connection_trace["resource"]["service.name"].should eq "Crystal OTel Instrumentation - HTTP::Server"
    connection_trace["resource"]["service.version"].should eq "1.0.0"
    connection["kind"].should eq 2
    connection["attributes"]["net.peer.ip"].should eq "127.0.0.1"
    connection["attributes"]["net.peer.port"].should_not eq address.port

    server_spans = server_traces.flat_map(&.["spans"].as_a)
    request = server_spans.find! { |span| span["name"] == "GET /" }
    request["attributes"]["http.method"].should eq "GET"
    request["attributes"]["http.scheme"].should eq "http"
    request["traceId"].should eq client["traceId"]
    request["parentSpanId"].should eq client["spanId"]
    connection["startTime"].as_i64.should be <= request["startTime"].as_i64
    connection["endTime"].as_i64.should be >= request["endTime"].as_i64

    handler = server_spans.find! { |span| span["name"] == "Invoke handler Proc(HTTP::Server::Context, Nil)" }
    handler["kind"].should eq 1
    handler["parentSpanId"].should eq request["spanId"]
  ensure
    exporter.try &.shutdown
    OpenTelemetry.provider = previous_provider if previous_provider
  end
  {% if HTTP::Server::RequestProcessor.methods.any? { |method| method.name == "process" && method.args.size == 1 } %}
    it "hands the upgrade the stream after consuming the original request body" do
      input = IO::Memory.new("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\n\r\nbodyafter")
      output = IO::Memory.new
      upgraded_data = nil
      processor = HTTP::Server::RequestProcessor.new do |context|
        context.request.body = "replacement"
        context.response.status = :switching_protocols
        context.response.upgrade do |io|
          upgraded_data = io.gets_to_end
        end
      end

      processor.process(input, output)

      output.to_s.should contain("101 Switching Protocols")
      upgraded_data.should eq "after"
    end
  {% end %}
end
