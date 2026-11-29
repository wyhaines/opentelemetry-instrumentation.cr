require "../spec_helper"
require "./websocket_spec_helper"

describe "Kemal instrumentation" do
  it "records the registered HTTP template on the single server span" do
    handler = Kemal::RouteHandler.new
    handler.add_route("GET", "/items/:id") { "item" }
    processor = HTTP::Server::RequestProcessor.new { |context| handler.call(context) }
    spans = capture_http_server_spans(processor, "GET /items/42 HTTP/1.0\r\nHost: example.test\r\n\r\n")

    spans.size.should eq 1
    span = spans.first
    span.name.should eq "GET /items/:id"
    attr(span, "http.route").should eq "/items/:id"
    attr(span, "http.response.status_code").should eq 200
  end

  it "leaves a miss without a route even when middleware runs" do
    handler = Kemal::RouteHandler.new
    handler.add_route("GET", "/items/:id") { "item" }
    processor = HTTP::Server::RequestProcessor.new do |context|
      context.response.headers["Before"] = "filter"
      handler.call(context)
      context.response.headers["After"] = "filter"
    end
    spans = capture_http_server_spans(processor, "GET /missing/42 HTTP/1.0\r\nHost: example.test\r\n\r\n")

    spans.size.should eq 1
    span = spans.first
    span.name.should eq "GET"
    attr(span, "http.route").should be_nil
    attr(span, "http.response.status_code").should eq 404
  end

  it "records the registered WebSocket template before the server span closes" do
    socket_route = Kemal::WebSocket.new("/chat/:room") { |socket, _context| socket.close }
    processor = HTTP::Server::RequestProcessor.new { |context| socket_route.call(context) }
    request = "GET /chat/lobby HTTP/1.1\r\nHost: example.test\r\n" \
              "Connection: Upgrade\r\nUpgrade: websocket\r\n" \
              "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
    spans = capture_http_server_spans(processor, request)

    spans.size.should eq 1
    span = spans.first
    span.name.should eq "GET /chat/:room"
    attr(span, "http.route").should eq "/chat/:room"
    attr(span, "http.response.status_code").should eq 101
  end
end
