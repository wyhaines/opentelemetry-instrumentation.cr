require "tracer"
require "defined"

module OpenTelemetry
  module Instrumentation
    abstract class Instrument
      macro inherited
        Registry.register(self)
      end

      def self.instrument_name
        name.gsub(/^OpenTelemetry::Instrumentation::/, "")
      end
    end
  end
end
