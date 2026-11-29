# Just enough of action-controller 9.4 for the instrumentation's route hooks.
class ActionController
  VERSION = "9.4.3"

  module Router
    alias Action = HTTP::Server::Context, Bool -> HTTP::Server::Context

    class RouteHandler
      @actions = {} of Tuple(String, String) => Tuple(Action, Bool)

      {% if flag?(:otel_compile_mismatched_target) %}
        def add_route(method : String, path : String, handler : Tuple(Action, Bool))
          @actions[{method, path}] = handler
        end
      {% else %}
        def add_route(method : String, path : String, action : Tuple(Action, Bool))
          @actions[{method, path}] = action
        end
      {% end %}

      def call(context)
        method = context.request.method
        path = context.request.path
        if action = @actions[{method, path.sub(/\/\d+$/, "/:id")}]?
          process_request(method, path, context, action[0], action[1])
        end
      end

      def process_request(method, req_path, context, controller_dispatch, head_request)
        controller_dispatch.call(context, head_request)
      end
    end
  end
end
