require "./instrument"
require "sync/mutex"

module OpenTelemetry
  module Instrumentation
    class Registry
      @@name_to_class_map = {} of String => OpenTelemetry::Instrumentation::Instrument.class
      @@lock = Sync::Mutex.new

      def self.[]=(name, klass)
        @@lock.synchronize do
          @@name_to_class_map[name] = klass
        end
      end

      def self.set(name, klass)
        self[name] = klass
      end

      def self.register(klass)
        self[klass.instrument_name.downcase] = klass
      end

      def self.registry
        @@lock.synchronize { @@name_to_class_map.dup }
      end

      def self.[](key)
        get(key)
      end

      def self.get(key)
        @@lock.synchronize { @@name_to_class_map[key] }
      end

      def self.instrument_names
        @@lock.synchronize { @@name_to_class_map.keys }
      end

      def self.instruments
        @@lock.synchronize { @@name_to_class_map.values }
      end
    end
  end
end
