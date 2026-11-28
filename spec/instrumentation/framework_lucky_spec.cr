require "../spec_helper"
require "./websocket_spec_helper"
require "../../src/opentelemetry/instrumentation/frameworks/lucky"

describe Lucky::RouteHandler do
  it "should have installed the Lucky instrumentation" do
    OpenTelemetry::Instrumentation::Registry.instruments.includes?(OpenTelemetry::Instrumentation::Framework::Lucky).should be_true
  end

  it "names the server span using the matched route template" do
    handler = Lucky::RouteHandler.new
    processor = HTTP::Server::RequestProcessor.new { |context| handler.call(context) }
    {"/items/42.json" => "/items/:id", "/articles/43" => "/articles/:id"}.each do |path, template|
      span = capture_http_server_spans(processor, "GET #{path} HTTP/1.0\r\nHost: example.test\r\n\r\n").first

      span["attributes"]["http.route"]?.should eq template
      span["name"].should eq "GET #{template}"
    end
    miss = capture_http_server_spans(processor, "GET /missing HTTP/1.0\r\n\r\n").first
    miss["attributes"]["http.route"]?.should be_nil
    miss["name"].should eq "GET"
  end
end
