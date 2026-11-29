# Just enough of Lucky 1.5 for the instrumentation's route hooks.
module LuckyRouter
  record Match(T), payload : T

  class Matcher(T)
    @routes = {} of Tuple(String, String) => T

    def add(method : String, path : String, payload : T)
      @routes[{method, path}] = payload
    end

    def match(method : String, path_to_match : String) : Match(T)?
      if payload = @routes[{method, path_to_match.sub(/\/\d+$/, "/:id")}]?
        Match(T).new(payload)
      end
    end
  end
end

module Lucky
  VERSION = "1.5.0"

  def self.router
    @@router ||= Router.new
  end

  class Router
    @matcher = LuckyRouter::Matcher(Action.class).new

    def add(method : Symbol, path : String, action : Action.class) : Nil
      @matcher.add(method.to_s, path, action)
    end

    def find_action(method : Symbol | String, path : String)
      @matcher.match(method.to_s.downcase, path)
    end
  end

  module Renderable
    def perform_action : Nil
    end
  end

  abstract class Action
    include Renderable
  end
end

module Home
  class Index < Lucky::Action
  end
end

Lucky.router.add(:get, "/items/:id", Home::Index)
Lucky.router.add(:get, "/articles/:id", Home::Index)

class Lucky::RouteHandler
  def call(context)
    path = context.request.path.sub(/\.json$/, "")
    Lucky.router.find_action(context.request.method, path).try &.payload.new.perform_action
  end
end
