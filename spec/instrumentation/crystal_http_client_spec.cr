require "../spec_helper"
require "../support/ssl"
require "./websocket_spec_helper"

private class HttpTransportExporter < OpenTelemetry::Exporter::InMemory
  getter request = IO::Memory.new

  def export(spans : Array(OTelHarness::SpanData), deadline : OpenTelemetry::SDK::Deadline) : OpenTelemetry::SDK::Trace::ExportResult
    if spans.any? { |span| span.name == "export trigger" }
      response = IO::Memory.new("HTTP/1.0 200 OK\r\nContent-Length: 0\r\n\r\n")
      client = HTTP::Client.new(IO::Stapled.new(response, request), "example.test")
      client.get("/", HTTP::Headers{"tracestate" => "export=unchanged"})
    end
    super
  end
end

describe HTTP::Client, tags: ["HTTP::Client"] do
  it "traces a request, its connection, and TLS negotiation" do
    exporter = OTelHarness.install
    server_context, client_context = ssl_context_pair
    server = HTTP::Server.new(&.response.print("hello"))
    address = server.bind_tls("127.0.0.1", 0, server_context)
    run_server(server) do
      client = HTTP::Client.new(address.address, address.port, tls: client_context)
      begin
        client.get("/").body.should eq "hello"
      ensure
        client.close
      end
    end
    OTelHarness.shutdown.success?.should be_true

    spans = exporter.finished_spans.index_by(&.name)
    request = spans["GET"]
    connect = spans["HTTP::Client Connect"]
    tls = spans["Negotiate SSL"]
    connect.parent_span_context.span_id.should eq request.span_id
    tls.parent_span_context.span_id.should eq connect.span_id
    attr(request, "url.scheme").should be_nil
    attr(request, "url.full").should eq "https://127.0.0.1:#{address.port}/"
  end

  it "records a streamed 503 and preserves the block result" do
    spans = capture_http_client_spans do
      client = memory_http_client("503 Service Unavailable", "no")
      result = client.get("/") do |response|
        OpenTelemetry.current_span.recording?.should be_true
        response.status_code.should eq 503
        response.body_io.gets_to_end.upcase
      end
      result.should eq "NO"
    end

    span = spans.first
    span.name.should eq "GET"
    attr(span, "http.response.status_code").should eq 503
    attr(span, "error.type").should eq "503"
  end

  it "records a body read exception after receiving the streamed response status" do
    spans = capture_http_client_spans do
      client = memory_http_client("200 OK", "truncated", length: 30)
      expect_raises(IO::EOFError) do
        client.get("/", &.body_io.read_fully(Bytes.new(30)))
      end
    end

    span = spans.first
    attr(span, "http.response.status_code").should eq 200
    attr(span, "error.type").should eq "IO::EOFError"
    span.status.code.error?.should be_true
  end

  it "records client 4xx as an error and leaves redirects unset" do
    spans = capture_http_client_spans do
      memory_http_client("404 Not Found").get("/").status_code.should eq 404
      memory_http_client("302 Found").get("/").status_code.should eq 302
    end

    error, redirect = spans
    attr(error, "http.response.status_code").should eq 404
    attr(error, "error.type").should eq "404"
    error.status.code.error?.should be_true
    error.status.description.should be_empty
    attr(redirect, "http.response.status_code").should eq 302
    attr(redirect, "error.type").should be_nil
    redirect.status.code.unset?.should be_true
  end

  it "records the original unknown method and supports a full known-method override" do
    spans = with_env do
      capture_http_client_spans do
        memory_http_client("200 OK").exec("get", "/")
        ENV["OTEL_INSTRUMENTATION_HTTP_KNOWN_METHODS"] = "CUSTOM,OTHER"
        memory_http_client("200 OK").exec("CUSTOM", "/")
        memory_http_client("200 OK").get("/")
      end
    end

    spans.map(&.name).should eq ["HTTP", "CUSTOM", "HTTP"]
    spans.map { |span| attr(span, "http.request.method") }.should eq ["_OTHER", "CUSTOM", "_OTHER"]
    spans.map { |span| attr(span, "http.request.method_original") }.should eq ["get", nil, "GET"]
  end

  it "uses default methods when the override has no entries" do
    ["", " ", " , ,"].each do |value|
      with_env({"OTEL_INSTRUMENTATION_HTTP_KNOWN_METHODS" => value}) do
        memory_http_client("200 OK").get("/").status_code.should eq 200
        OpenTelemetry::Instrumentation::HttpSemantics.request_method("GET").should eq "GET"
        OpenTelemetry::Instrumentation::HttpSemantics.request_method("CUSTOM").should eq "_OTHER"
      end
    end
  end

  it "trims space around known-method override entries" do
    with_env({"OTEL_INSTRUMENTATION_HTTP_KNOWN_METHODS" => " CUSTOM , OTHER"}) do
      OpenTelemetry::Instrumentation::HttpSemantics.request_method("CUSTOM").should eq "CUSTOM"
      OpenTelemetry::Instrumentation::HttpSemantics.request_method("OTHER").should eq "OTHER"
      OpenTelemetry::Instrumentation::HttpSemantics.request_method("GET").should eq "_OTHER"
    end
  end

  it "accepts underscores in server host names" do
    OpenTelemetry::Instrumentation::HttpSemantics.server_address("orders_api").should eq "orders_api"
    OpenTelemetry::Instrumentation::HttpSemantics.server_address("web_1.internal").should eq "web_1.internal"
    OpenTelemetry::Instrumentation::HttpSemantics.server_address("bad host").should be_nil
  end

  it "redacts credentials and signed query values and records the actual HTTP version" do
    resource = "http://username:password@example.test:8080/items?q=blue&X-Amz-Signature=one&X-Amz-Credential=two&X-Amz-Security-Token=three&AWSAccessKeyId=four&Signature=five&sig=six&X-Goog-Signature=seven&%73ig=eight&SIG=keep#anchor"
    spans = capture_http_client_spans do
      client = memory_http_client("200 OK", version: "HTTP/1.0")
      client.get(resource, HTTP::Headers{"Authorization" => "secret", "User-Agent" => "spec-agent"})
    end

    span = spans.first
    attr(span, "url.full").should eq "http://REDACTED:REDACTED@example.test:8080/items?q=blue&X-Amz-Signature=REDACTED&X-Amz-Credential=REDACTED&X-Amz-Security-Token=REDACTED&AWSAccessKeyId=REDACTED&Signature=REDACTED&sig=REDACTED&X-Goog-Signature=REDACTED&%73ig=REDACTED&SIG=keep#anchor"
    attr(span, "server.address").should eq "example.test"
    attr(span, "server.port").should eq 8080
    attr(span, "network.protocol.version").should eq "1.0"
    attr(span, "http.request.method").should eq "GET"
    attr(span, "http.request.method_original").should be_nil
    attr(span, "user_agent.original").should be_nil
    attr(span, "http.request.header.authorization").should be_nil
    attr(span, "http.response_content_length").should be_nil
    attr(span, "guid").should be_nil
  end

  it "preserves app propagation headers and removes only stale injected fields on reuse" do
    request = HTTP::Request.new("GET", "/", HTTP::Headers{"traceparent" => "app-trace", "baggage" => "app=value"})
    OTelHarness.install_api_only
    memory_http_client("200 OK").exec(request)
    request.headers["traceparent"].should eq "app-trace"
    request.headers["baggage"].should eq "app=value"

    OpenTelemetry::Context.with(OTelHarness.remote_parent) do
      memory_http_client("200 OK").exec(request)
      request.headers["traceparent"].should_not eq "app-trace"
      request.headers["baggage"].should eq "app=value"
    end
    memory_http_client("200 OK").exec(request)
    request.headers.has_key?("traceparent").should be_false
    request.headers["baggage"].should eq "app=value"

    OpenTelemetry::Context.with(OTelHarness.remote_parent) { memory_http_client("200 OK").exec(request) }
    request.headers["traceparent"] = "app-updated"
    memory_http_client("200 OK").exec(request)
    request.headers["traceparent"].should eq "app-updated"

    OpenTelemetry::Context.with(OTelHarness.remote_parent) { memory_http_client("200 OK").exec(request) }
    OpenTelemetry::Context.suppress_instrumentation { memory_http_client("200 OK").exec(request) }
    request.headers.has_key?("traceparent").should be_false
    request.headers["baggage"].should eq "app=value"
  end

  it "bypasses span creation and header injection under suppression" do
    output = IO::Memory.new
    spans = OTelHarness.capture do
      OpenTelemetry::Context.with(OTelHarness.remote_parent) do
        OpenTelemetry::Context.suppress_instrumentation do
          memory_http_client("200 OK", "hello", output: output).get("/").body.should eq "hello"
        end
      end
    end

    spans.select(&.kind.client?).should be_empty
    output.to_s.downcase.should_not contain("traceparent")
  end

  it "lets an SDK exporter use instrumented HTTP without changing its headers or producing spans" do
    exporter = HttpTransportExporter.new
    OTelHarness.install(exporter: exporter)
    OTelHarness::TRACER.in_span("export trigger", context: OTelHarness.remote_parent) { }

    exporter.finished_spans.reject { |span| span.name == "GC Stats" }.map(&.name).should eq ["export trigger"]
    request = exporter.request.to_s.downcase
    request.should contain("tracestate: export=unchanged")
    request.should_not contain("traceparent")
  end
end

private def memory_http_client(status : String, body = "", *, length = body.bytesize, version = "HTTP/1.1", output = IO::Memory.new)
  response = IO::Memory.new("#{version} #{status}\r\nContent-Length: #{length}\r\nConnection: close\r\n\r\n#{body}")
  HTTP::Client.new(IO::Stapled.new(response, output), "example.test", 8080)
end

private def capture_http_client_spans(&)
  OTelHarness.capture { yield }.select(&.kind.client?)
end

describe OpenTelemetry::Instrumentation::HttpSemantics do
  it "rejects invalid ports in URLs and authorities" do
    semantics = OpenTelemetry::Instrumentation::HttpSemantics
    ["2147483648", "99999999999999999999", "invalid"].each do |port|
      semantics.parse_url("http://example.test:#{port}/").should be_nil
      semantics.authority("example.test:#{port}").should be_nil
      semantics.forwarded_ip("192.0.2.1:#{port}").should be_nil
      semantics.forwarded_ip("[2001:db8::1]:#{port}").should be_nil
    end
  end
end
