require "colorize"

# Just enough of action-controller 9.4 for the instrumentation's guards and hook.
class ActionController
  VERSION = "9.4.3"

  class Context
  end

  class Router::RouteHandler
    def call(context)
      process_request("GET", "/items/42", context, nil, false)
    end

    def process_request(method, req_path, context, controller_dispatch, head_request)
      :called
    end
  end
end
