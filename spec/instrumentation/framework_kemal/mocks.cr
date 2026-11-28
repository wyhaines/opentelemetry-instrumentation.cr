require "http/server"
require "http/web_socket"

# The parts of Kemal 1.15 used by the route hooks.
module Kemal
  VERSION = "1.15.0"

  class FilterHandler
    alias ScopedFilters = Hash(String, Array(HTTP::Server::Context -> Nil))
  end

  class RouteHandler
    @routes = {} of {String, String} => (HTTP::Server::Context -> String)

    def add_route(method : String, path : String, filters : FilterHandler::ScopedFilters? = nil, &handler : HTTP::Server::Context -> _)
      @routes[{method, path}] = ->(context : HTTP::Server::Context) { handler.call(context).to_s }
    end

    def call(context : HTTP::Server::Context)
      path = context.request.path.sub(%r{/\d+$}, "/:id")
      if handler = @routes[{context.request.method, path}]?
        context.response.print(handler.call(context))
      else
        context.response.status = :not_found
      end
    end
  end

  class WebSocket < HTTP::WebSocketHandler
    getter proc

    def initialize(@path : String, @filters : FilterHandler::ScopedFilters? = nil, &@proc : HTTP::WebSocket, HTTP::Server::Context ->)
    end

    def call(context : HTTP::Server::Context)
      super
    end
  end
end
