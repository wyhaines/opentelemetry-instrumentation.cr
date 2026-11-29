require "tracer"
require "defined"
require "opentelemetry-api"
require "./version"
require "./configuration"

module OpenTelemetry
  module Instrumentation
    abstract class Instrument
      macro inherited
        TRACER = OpenTelemetry.tracer({{ @type.name.stringify }}, OpenTelemetry::Instrumentation::VERSION)

        def self.tracer : OpenTelemetry::Trace::Tracer
          TRACER
        end

        Registry.register(self)
      end

      def self.instrument_name
        name.gsub(/^OpenTelemetry::Instrumentation::/, "")
      end
    end
  end
end
