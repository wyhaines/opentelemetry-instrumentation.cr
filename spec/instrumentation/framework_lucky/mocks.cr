# Just enough of Lucky 1.5 for the instrumentation's guards and hook: the
# route handler dispatches by calling `perform_action` on the routed action.
module Lucky
  VERSION = "1.5.0"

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

class Lucky::RouteHandler
  def call(context)
    Home::Index.new.perform_action
    :called
  end
end
