require "../spec_helper"
require "../support/ssl"

describe HTTP::Client, tags: ["HTTP::Client"] do
  it "traces a request, its connection, and TLS negotiation" do
    checkout_config do
      memory = IO::Memory.new
      OpenTelemetry.configure do |config|
        config.exporter = OpenTelemetry::Exporter.new(variant: :io, io: memory)
      end
      server_context, client_context = ssl_context_pair
      server = HTTP::Server.new(&.response.print("hello"))
      address = server.bind_tls("127.0.0.1", 0, server_context)
      spawn { server.listen }

      begin
        client = HTTP::Client.new(address.address, address.port, tls: client_context)
        client.get("/").body.should eq "hello"
        client.close
      ensure
        server.close
      end
      OpenTelemetry.provider.shutdown.should be_true

      client_traces, _ = FindJson.from_io(memory)
      spans = client_traces.flat_map(&.["spans"].as_a).index_by(&.["name"].as_s)
      request = spans["GET"]
      connect = spans["HTTP::Client Connect"]
      tls = spans["Negotiate SSL"]
      connect["parentSpanId"].should eq request["spanId"]
      tls["parentSpanId"].should eq connect["spanId"]
      request["attributes"]["url.scheme"]?.should be_nil
      request["attributes"]["url.full"].should eq "https://127.0.0.1:#{address.port}/"
    end
  end
  it "records a streamed 503 before yielding and preserves the block result" do
    spans = capture_http_client_spans do
      client = memory_http_client("503 Service Unavailable", "no")
      result = client.get("/") do |response|
        span = OpenTelemetry.current_span.not_nil!
        span.attributes["http.response.status_code"]?.try(&.value).should eq 503
        span.status.code.error?.should be_true
        span.attributes["error.type"]?.try(&.value).should eq "503"
        response.body_io.gets_to_end.upcase
      end
      result.should eq "NO"
    end

    span = spans.first
    span["name"].should eq "GET"
    span["attributes"]["http.response.status_code"].should eq 503
    span["attributes"]["error.type"].should eq "503"
  end

  it "records a body read exception after receiving the streamed response status" do
    spans = capture_http_client_spans do
      client = memory_http_client("200 OK", "truncated", length: 30)
      expect_raises(IO::EOFError) do
        client.get("/", &.body_io.read_fully(Bytes.new(30)))
      end
    end

    span = spans.first
    span["attributes"]["http.response.status_code"]?.should eq 200
    span["attributes"]["error.type"]?.should eq "IO::EOFError"
    span["status"].as_s.should contain %("code":2)
  end

  it "records client 4xx as an error and leaves redirects unset" do
    spans = capture_http_client_spans do
      memory_http_client("404 Not Found").get("/").status_code.should eq 404
      memory_http_client("302 Found").get("/").status_code.should eq 302
    end

    error, redirect = spans
    error["attributes"]["http.response.status_code"]?.should eq 404
    error["attributes"]["error.type"]?.should eq "404"
    error["status"].as_s.should eq %({"code":2,"message":""})
    redirect["attributes"]["http.response.status_code"]?.should eq 302
    redirect["attributes"]["error.type"]?.should be_nil
    redirect["status"].as_s.should contain %("code":0)
  end

  it "records the original unknown method and supports a full known-method override" do
    spans = capture_http_client_spans do
      memory_http_client("200 OK").exec("get", "/")
      ENV["OTEL_INSTRUMENTATION_HTTP_KNOWN_METHODS"] = "CUSTOM,OTHER"
      memory_http_client("200 OK").exec("CUSTOM", "/")
      memory_http_client("200 OK").get("/")
    end

    spans.map(&.["name"]).should eq ["HTTP", "CUSTOM", "HTTP"]
    attributes = spans.map(&.["attributes"])
    attributes.map(&.["http.request.method"]).should eq ["_OTHER", "CUSTOM", "_OTHER"]
    attributes.map(&.["http.request.method_original"]?).should eq ["get", nil, "GET"]
  end

  it "redacts credentials and signed query values and records the actual HTTP version" do
    resource = "http://username:password@example.test:8080/items?q=blue&X-Amz-Signature=one&X-Amz-Credential=two&X-Amz-Security-Token=three&AWSAccessKeyId=four&Signature=five&sig=six&X-Goog-Signature=seven&%73ig=eight&SIG=keep#anchor"
    spans = capture_http_client_spans do
      client = memory_http_client("200 OK", version: "HTTP/1.0")
      client.get(resource, HTTP::Headers{"Authorization" => "secret", "User-Agent" => "spec-agent"})
    end

    attrs = spans.first["attributes"]
    attrs["url.full"]?.should eq "http://REDACTED:REDACTED@example.test:8080/items?q=blue&X-Amz-Signature=REDACTED&X-Amz-Credential=REDACTED&X-Amz-Security-Token=REDACTED&AWSAccessKeyId=REDACTED&Signature=REDACTED&sig=REDACTED&X-Goog-Signature=REDACTED&%73ig=REDACTED&SIG=keep#anchor"
    attrs["server.address"].should eq "example.test"
    attrs["server.port"].should eq 8080
    attrs["network.protocol.version"].should eq "1.0"
    attrs["http.request.method"].should eq "GET"
    attrs["http.request.method_original"]?.should be_nil
    attrs["user_agent.original"]?.should be_nil
    attrs["http.request.header.authorization"]?.should be_nil
    attrs["http.response_content_length"]?.should be_nil
    attrs["guid"]?.should be_nil
  end
end

private def memory_http_client(status : String, body = "", *, length = body.bytesize, version = "HTTP/1.1")
  response = IO::Memory.new("#{version} #{status}\r\nContent-Length: #{length}\r\nConnection: close\r\n\r\n#{body}")
  HTTP::Client.new(IO::Stapled.new(response, IO::Memory.new), "example.test", 8080)
end

private def capture_http_client_spans(&)
  memory = IO::Memory.new
  checkout_config do
    exporter = OpenTelemetry::Exporter.new(variant: :io, io: memory)
    OpenTelemetry.configure(&.exporter = exporter)
    begin
      yield
    ensure
      exporter.shutdown.should be_true
    end
  end
  FindJson.from_io(memory)[0].flat_map(&.["spans"].as_a)
end
