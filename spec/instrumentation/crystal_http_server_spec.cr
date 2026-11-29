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
    resource = OpenTelemetry::SDK::Resources::Resource.create({
      "service.name"    => "Crystal OTel Instrumentation - HTTP::Server",
      "service.version" => "1.0.0",
    })
    exporter = OTelHarness.install(resource)

    trace_state = nil
    forwarded_state = nil
    server = HTTPServerSpecServer.new do |context|
      trace_state = OpenTelemetry.current_span.span_context.trace_state.to_header
      forwarded_state = context.request.headers["tracestate"]?

      context.response.content_type = "text/plain"
      context.response.print "Hello world!"
    end
    address = server.bind_unused_port("127.0.0.1")
    url = "http://#{address}/"

    run_server(server) do
      OTelHarness::TRACER.in_span("caller", context: OTelHarness.remote_parent) do
        HTTP::Client.get(url).body.should eq "Hello world!"
      end
      select
      when server.connection_finished.receive
      when timeout(5.seconds)
        fail "HTTP connection did not finish"
      end
    end

    trace_state.should eq "vendor=value"
    forwarded_state.should eq "vendor=value"
    spans = exporter.wait_for_spans(6)
    client = spans.find! { |span| span.name == "GET" && span.kind.client? }
    attr(client, "url.full").should eq url

    connection = spans.find! { |span| span.name == "HTTP::Server connection" }
    connection.resource.attributes["service.name"]?.try(&.unwrap).should eq "Crystal OTel Instrumentation - HTTP::Server"
    connection.resource.attributes["service.version"]?.try(&.unwrap).should eq "1.0.0"
    connection.kind.internal?.should be_true
    attr(connection, "network.peer.address").should eq "127.0.0.1"
    attr(connection, "network.peer.port").should_not eq address.port

    request = spans.find!(&.kind.server?)
    request.name.should eq "GET"
    attr(request, "http.request.method").should eq "GET"
    attr(request, "url.scheme").should eq "http"
    attr(request, "http.response.status_code").should eq 200
    attr(request, "client.address").should eq "127.0.0.1"
    attr(request, "network.peer.address").should eq "127.0.0.1"
    attr(request, "user_agent.original").should eq "Crystal"
    attr(request, "guid").should be_nil
    attr(request, "parent.id").should be_nil
    attr(request, "parentId").should be_nil
    request.trace_id.should eq client.trace_id
    request.parent_span_context.span_id.should eq client.span_id
    request.parent_span_context.remote?.should be_true
    request.span_context.trace_state.to_header.should eq "vendor=value"
    connection.start_time.should be <= request.start_time
    connection.end_time.not_nil!.should be >= request.end_time.not_nil!

    handler = spans.find!(&.name.starts_with?("Invoke handler Proc("))
    handler.kind.internal?.should be_true
    handler.parent_span_context.span_id.should eq request.span_id
  end

  it "finishes each keep-alive request and extracts a fresh remote parent" do
    processor = HTTP::Server::RequestProcessor.new(&.response.print("OK"))
    traceparent = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"
    requests = "GET /first HTTP/1.1\r\nHost: example.test\r\nTraceparent: #{traceparent}\r\n\r\n" +
               "GET /second HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n"
    spans = capture_http_server_spans(processor, requests)
    spans.size.should eq 2
    first, second = spans
    attr(first, "url.path").should eq "/first"
    attr(second, "url.path").should eq "/second"
    parent = first.parent_span_context
    parent.remote?.should be_true
    parent.hex_trace_id.should eq "4bf92f3577b34da6a3ce929d0e0e4736"
    parent.hex_span_id.should eq "00f067aa0ba902b7"
    second.parent_span_context.valid?.should be_false
    first.end_time.not_nil!.should be <= second.start_time
  end

  {% for mode in [:install_api_only, :install_disabled] %}
    it "preserves trace context and baggage with {{ mode.id }}" do
      OTelHarness.{{ mode.id }}
      received_parent = nil
      received_baggage = nil
      sink_baggage = nil
      sink_traceparent = nil

      sink = HTTP::Server.new do |context|
        sink_baggage = context.request.headers["baggage"]?
        sink_traceparent = context.request.headers["traceparent"]?
        context.response.print "OK"
      end
      sink_address = sink.bind_unused_port("127.0.0.1")
      server = HTTP::Server.new do |context|
        received_parent = OpenTelemetry.current_span.span_context
        received_baggage = OpenTelemetry::Baggage.current["tenant"]?
        context.response.print HTTP::Client.get("http://#{sink_address}/").body
      end
      address = server.bind_unused_port("127.0.0.1")

      parent = OpenTelemetry::Baggage.with(OpenTelemetry::Baggage::EMPTY.set("tenant", "example"), OTelHarness.remote_parent)
      run_server(sink) do
        run_server(server) do
          OpenTelemetry::Context.with(parent) { HTTP::Client.get("http://#{address}/").body.should eq "OK" }
        end
      end

      identity = OpenTelemetry::Trace.span(parent).span_context
      received_parent.should eq identity
      received_baggage.should eq "example"
      sink_baggage.should eq "tenant=example"
      sink_traceparent.should eq "00-#{identity.hex_trace_id}-#{identity.hex_span_id}-01"
    end
  {% end %}

  it "records a handler's 404 with unset span status and stable request attributes" do
    processor = HTTP::Server::RequestProcessor.new(&.response.status = :not_found)
    span = capture_http_server_spans(processor, "GET /items/42?q=blue&sig=secret HTTP/1.0\r\nHost: example.test:8080\r\nUser-Agent: spec-agent\r\nAuthorization: secret\r\n\r\n").first

    attr(span, "http.response.status_code").should eq 404
    attr(span, "error.type").should be_nil
    span.status.code.unset?.should be_true
    span.name.should eq "GET"
    attr(span, "http.request.method").should eq "GET"
    attr(span, "http.request.method_original").should be_nil
    attr(span, "http.route").should be_nil
    attr(span, "url.path").should eq "/items/42"
    attr(span, "url.query").should eq "q=blue&sig=REDACTED"
    attr(span, "url.scheme").should eq "http"
    attr(span, "server.address").should eq "example.test"
    attr(span, "server.port").should eq 8080
    attr(span, "network.protocol.version").should eq "1.0"
    attr(span, "user_agent.original").should eq "spec-agent"
    attr(span, "http.request.header.authorization").should be_nil
  end

  it "uses forwarded endpoint metadata and prefers the absolute request authority" do
    processor = HTTP::Server::RequestProcessor.new { }
    origin = "GET / HTTP/1.0\r\nHost: proxy.test:8080\r\nForwarded: for=\"[2001:db8::1]:2345\";host=\"public.test:443\";proto=https\r\n\r\n"
    absolute = "GET http://target.test:8081/path HTTP/1.0\r\nHost: proxy.test:8080\r\n\r\n"
    forwarded = capture_http_server_spans(processor, origin).first
    target = capture_http_server_spans(processor, absolute).first

    attr(forwarded, "client.address").should eq "2001:db8::1"
    attr(forwarded, "server.address").should eq "public.test"
    attr(forwarded, "server.port").should eq 443
    attr(forwarded, "url.scheme").should eq "https"
    attr(forwarded, "url.query").should be_nil
    attr(target, "server.address").should eq "target.test"
    attr(target, "server.port").should eq 8081
    attr(target, "url.path").should eq "/path"
  end

  it "uses socket addresses when forwarded endpoints are invalid" do
    exporter = OTelHarness.install
    server = HTTPServerSpecServer.new(&.response.print("OK"))
    address = server.bind_unused_port("127.0.0.1")
    headers = HTTP::Headers{
      "Host"             => "-invalid.test",
      "X-Forwarded-Host" => "999.999.999.999",
      "X-Forwarded-For"  => "hostname.test",
    }
    run_server(server) do
      HTTP::Client.get("http://#{address}/", headers).status_code.should eq 200
      select
      when server.connection_finished.receive
      when timeout(5.seconds)
        fail "HTTP connection did not finish"
      end
    end

    span = exporter.finished_spans.find!(&.kind.server?)
    attr(span, "server.address").should eq "127.0.0.1"
    attr(span, "server.port").should eq address.port
    attr(span, "client.address").should eq "127.0.0.1"
  end

  it "serves a normal request with an out-of-range Host port" do
    processor = HTTP::Server::RequestProcessor.new(&.response.print("OK"))
    output = IO::Memory.new
    spans = OTelHarness.capture do
      processor.process(IO::Memory.new("GET / HTTP/1.0\r\nHost: example.test:2147483648\r\n\r\n"), output)
    end
    HTTP::Client::Response.from_io(output.rewind).status_code.should eq 200
    span = spans.find!(&.kind.server?)
    attr(span, "http.response.status_code").should eq 200
    attr(span, "server.port").should be_nil
  end

  it "records the response when StaticFileHandler ends the chain" do
    static = HTTP::StaticFileHandler.new("spec/data")
    processor = HTTP::Server::RequestProcessor.new(static)
    span = capture_http_server_spans(processor, "GET /websocket_longpacket.bin HTTP/1.0\r\nHost: example.test\r\nRange: bytes=0-2\r\n\r\n").first

    attr(span, "http.response.status_code").should eq 206
    attr(span, "http.route").should be_nil
    attr(span, "url.query").should be_nil
    attr(span, "user_agent.original").should be_nil
    span.name.should eq "GET"
  end

  it "records a parser rejection with the sent 400 and unset span status" do
    processor = HTTP::Server::RequestProcessor.new { raise "handler should not run" }
    span = capture_http_server_spans(processor, "Invalid request\r\n\r\n").first

    attr(span, "http.response.status_code").should eq 400
    attr(span, "error.type").should be_nil
    span.status.code.unset?.should be_true
    span.name.should eq "HTTP"
    attr(span, "http.request.method").should eq "_OTHER"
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

    attr(unavailable, "http.response.status_code").should eq 503
    attr(unavailable, "error.type").should eq "503"
    unavailable.status.code.error?.should be_true
    unavailable.status.description.should be_empty
    attr(failed, "http.response.status_code").should eq 500
    attr(failed, "error.type").should eq "ArgumentError"
    failed.status.code.error?.should be_true
    failed.events.map(&.name).should contain "exception"
  end

  it "uses HTTP for an unknown request method and ignores request content length" do
    processor = HTTP::Server::RequestProcessor.new { |context| context.request.body.try &.gets_to_end }
    span = capture_http_server_spans(processor, "CUSTOM /items HTTP/1.0\r\nContent-Length: 1\r\n\r\nx").first

    span.name.should eq "HTTP"
    attr(span, "http.request.method").should eq "_OTHER"
    attr(span, "http.request.method_original").should eq "CUSTOM"
    attr(span, "http.response_content_length").should be_nil
    attr(span, "http.response.body.size").should be_nil
  end

  it "exports the upgrade handshake before running the upgraded session" do
    during_upgrade = nil
    processor = HTTP::Server::RequestProcessor.new do |context|
      context.response.status = :switching_protocols
      context.response.upgrade do |_io|
        during_upgrade = OpenTelemetry.current_span.span_context.valid?
        OTelHarness::TRACER.in_span("upgraded work") { |_span| }
      end
    end
    span = capture_http_server_spans(processor, "GET /socket HTTP/1.1\r\nHost: example.test\r\n\r\n").first

    during_upgrade.should be_false
    span.name.should eq "GET"
    attr(span, "http.response.status_code").should eq 101
    attr(span, "error.type").should be_nil
    span.status.code.unset?.should be_true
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
