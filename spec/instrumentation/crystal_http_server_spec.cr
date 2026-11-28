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

    trace_state = nil
    forwarded_state = nil
    server = HTTPServerSpecServer.new do |context|
      trace_state = OpenTelemetry.current_span.try &.context.trace_state
      forwarded_state = context.request.headers["tracestate"]?

      context.response.content_type = "text/plain"
      context.response.print "Hello world!"
    end
    address = server.bind_unused_port("127.0.0.1")
    url = "http://#{address}/"

    run_server(server) do
      OpenTelemetry.in_span("caller") do |_span|
        OpenTelemetry::Trace.current_trace.not_nil!.span_context.trace_state = {"vendor" => "value"}
        HTTP::Client.get(url).body.should eq "Hello world!"
      end
      trace_state.should eq({"vendor" => "value"})
      forwarded_state.should eq "vendor=value"
      select
      when server.connection_finished.receive
      when timeout(5.seconds)
        raise "HTTP connection did not finish"
      end
    end
    exporter.shutdown.should be_true

    client_traces, server_traces = FindJson.from_io(memory)
    client_spans = (client_traces + server_traces).flat_map(&.["spans"].as_a)
    client = client_spans.find! { |span| span["name"] == "GET" && span["kind"] == 3 }
    client["kind"].should eq 3
    client["attributes"]["url.full"].should eq url

    connection_trace = server_traces.find! do |trace|
      trace["spans"].as_a.any? { |span| span["name"] == "HTTP::Server connection" }
    end
    connection = connection_trace["spans"].as_a.find! { |span| span["name"] == "HTTP::Server connection" }
    connection_trace["resource"]["service.name"].should eq "Crystal OTel Instrumentation - HTTP::Server"
    connection_trace["resource"]["service.version"].should eq "1.0.0"
    connection["kind"].should eq 1
    connection["attributes"]["network.peer.address"].should eq "127.0.0.1"
    connection["attributes"]["network.peer.port"].should_not eq address.port

    server_spans = server_traces.flat_map(&.["spans"].as_a)
    request = server_spans.find! { |span| span["name"] == "GET" }
    request["attributes"]["http.request.method"].should eq "GET"
    request["attributes"]["url.scheme"].should eq "http"
    request["attributes"]["http.response.status_code"].should eq 200
    request["attributes"]["client.address"].should eq "127.0.0.1"
    request["attributes"]["network.peer.address"].should eq "127.0.0.1"
    request["attributes"]["user_agent.original"].should eq "Crystal"
    request["attributes"]["guid"]?.should be_nil
    request["attributes"]["parent.id"]?.should be_nil
    request["attributes"]["parentId"]?.should be_nil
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

  it "records a handler's 404 with unset span status and stable request attributes" do
    processor = HTTP::Server::RequestProcessor.new(&.response.status = :not_found)
    span = capture_http_server_spans(processor, "GET /items/42?q=blue&sig=secret HTTP/1.0\r\nHost: example.test:8080\r\nUser-Agent: spec-agent\r\nAuthorization: secret\r\n\r\n").first

    attrs = span["attributes"]
    attrs["http.response.status_code"]?.should eq 404
    attrs["error.type"]?.should be_nil
    span["status"].as_s.should contain %("code":0)
    span["name"].should eq "GET"
    attrs["http.request.method"].should eq "GET"
    attrs["http.request.method_original"]?.should be_nil
    attrs["http.route"]?.should be_nil
    attrs["url.path"].should eq "/items/42"
    attrs["url.query"].should eq "q=blue&sig=REDACTED"
    attrs["url.scheme"].should eq "http"
    attrs["server.address"].should eq "example.test"
    attrs["server.port"].should eq 8080
    attrs["network.protocol.version"].should eq "1.0"
    attrs["user_agent.original"].should eq "spec-agent"
    attrs["http.request.header.authorization"]?.should be_nil
  end

  it "uses forwarded endpoint metadata and prefers the absolute request authority" do
    processor = HTTP::Server::RequestProcessor.new { }
    origin = "GET / HTTP/1.0\r\nHost: proxy.test:8080\r\nForwarded: for=\"[2001:db8::1]:2345\";host=\"public.test:443\";proto=https\r\n\r\n"
    absolute = "GET http://target.test:8081/path HTTP/1.0\r\nHost: proxy.test:8080\r\n\r\n"
    forwarded = capture_http_server_spans(processor, origin).first["attributes"]
    target = capture_http_server_spans(processor, absolute).first["attributes"]

    forwarded["client.address"]?.should eq "2001:db8::1"
    forwarded["server.address"]?.should eq "public.test"
    forwarded["server.port"]?.should eq 443
    forwarded["url.scheme"]?.should eq "https"
    forwarded["url.query"]?.should be_nil
    target["server.address"]?.should eq "target.test"
    target["server.port"]?.should eq 8081
    target["url.path"]?.should eq "/path"
  end

  it "records the response when StaticFileHandler ends the chain" do
    static = HTTP::StaticFileHandler.new("spec/data")
    processor = HTTP::Server::RequestProcessor.new(static)
    span = capture_http_server_spans(processor, "GET /websocket_longpacket.bin HTTP/1.0\r\nHost: example.test\r\nRange: bytes=0-2\r\n\r\n").first

    span["attributes"]["http.response.status_code"]?.should eq 206
    span["attributes"]["http.route"]?.should be_nil
    span["attributes"]["url.query"]?.should be_nil
    span["attributes"]["user_agent.original"]?.should be_nil
    span["name"].should eq "GET"
  end

  it "records a parser rejection with the sent 400 and unset span status" do
    processor = HTTP::Server::RequestProcessor.new { raise "handler should not run" }
    span = capture_http_server_spans(processor, "Invalid request\r\n\r\n").first

    span["attributes"]["http.response.status_code"]?.should eq 400
    span["attributes"]["error.type"]?.should be_nil
    span["status"].as_s.should contain %("code":0)
    span["name"].should eq "HTTP"
  end

  it "records a server 5xx and gives an exception precedence over the status code" do
    processor = HTTP::Server::RequestProcessor.new do |context|
      if context.request.path == "/exception"
        raise ArgumentError.new("handler failed")
      else
        context.response.status = :service_unavailable
      end
    end
    unavailable = capture_http_server_spans(processor, "GET /unavailable HTTP/1.0\r\n\r\n").first
    failed = capture_http_server_spans(processor, "GET /exception HTTP/1.0\r\n\r\n").first

    unavailable["attributes"]["http.response.status_code"]?.should eq 503
    unavailable["attributes"]["error.type"]?.should eq "503"
    unavailable["status"].as_s.should eq %({"code":2,"message":""})
    failed["attributes"]["http.response.status_code"]?.should eq 500
    failed["attributes"]["error.type"]?.should eq "ArgumentError"
    failed["status"].as_s.should contain %("code":2)
  end

  it "uses HTTP for an unknown request method and ignores request content length" do
    processor = HTTP::Server::RequestProcessor.new { |context| context.request.body.try &.gets_to_end }
    span = capture_http_server_spans(processor, "CUSTOM /items HTTP/1.0\r\nContent-Length: 1\r\n\r\nx").first

    span["name"].should eq "HTTP"
    span["attributes"]["http.request.method"].should eq "_OTHER"
    span["attributes"]["http.request.method_original"].should eq "CUSTOM"
    span["attributes"]["http.response_content_length"]?.should be_nil
    span["attributes"]["http.response.body.size"]?.should be_nil
  end

  it "exports the upgrade handshake before running the upgraded session" do
    during_upgrade = nil
    processor = HTTP::Server::RequestProcessor.new do |context|
      context.response.status = :switching_protocols
      context.response.upgrade do |_io|
        during_upgrade = OpenTelemetry.current_span
        OpenTelemetry.in_span("upgraded work") { |_span| }
      end
    end
    span = capture_http_server_spans(processor, "GET /socket HTTP/1.1\r\nHost: example.test\r\n\r\n").first

    during_upgrade.should be_nil
    span["name"].should eq "GET"
    span["attributes"]["http.response.status_code"].should eq 101
    span["attributes"]["error.type"]?.should be_nil
    span["status"].as_s.should contain %("code":0)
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
