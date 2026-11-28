require "../spec_helper"
require "./websocket_spec_helper"
require "../../src/opentelemetry/instrumentation/frameworks/spider-gazelle"

describe ActionController::Router::RouteHandler do
  it "should have installed the Spider-Gazelle instrumentation" do
    OpenTelemetry::Instrumentation::Registry.instruments.includes?(OpenTelemetry::Instrumentation::Framework::SpiderGazelle).should be_true
  end

  it "names the server span using the matched route template" do
    handler = ActionController::Router::RouteHandler.new
    action = ->(context : HTTP::Server::Context, _head : Bool) { context }
    handler.add_route("HEAD", "/items/:id", {action, true})
    processor = HTTP::Server::RequestProcessor.new { |context| handler.call(context) }
    span = capture_http_server_spans(processor, "HEAD /items/42 HTTP/1.0\r\nHost: example.test\r\n\r\n").first

    span["attributes"]["http.route"]?.should eq "/items/:id"
    span["name"].should eq "HEAD /items/:id"
  end
end
