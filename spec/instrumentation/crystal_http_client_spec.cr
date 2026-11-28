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
      request = spans["HTTP::Client GET"]
      connect = spans["HTTP::Client Connect"]
      tls = spans["Negotiate SSL"]
      connect["parentSpanId"].should eq request["spanId"]
      tls["parentSpanId"].should eq connect["spanId"]
      request["attributes"]["http.scheme"].should eq "https"
      request["attributes"]["http.url"].should eq "https://127.0.0.1:#{address.port}/"
    end
  end
end
