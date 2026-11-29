module OpenTelemetry
  module Instrumentation
    # :nodoc:
    # Span helpers shared by the Redis client instrumentations.
    module RedisCommand
      # Commands whose arguments can carry credentials, values, or scripts.
      MASK_ALL_ARGUMENTS = %w[AUTH ECHO EVAL EVAL_RO HELLO MIGRATE PING]

      def self.operation(command) : String
        part_text(command.first?).upcase
      end

      def self.span_name(command) : String
        operation(command).presence || "Redis"
      end

      def self.selected_database(command) : Int32?
        return unless operation(command) == "SELECT"

        command.each_with_index do |argument, index|
          return part_text(argument).to_i? if index == 1
        end
        nil
      end

      private def self.part_text(part) : String
        part.is_a?(Bytes) ? String.new(part) : part.to_s
      end

      def self.record_error(span, error) : Nil
        span["error.type"] = error.class.name
        span.error!
      end

      # The command and its first argument, usually the key, with every other
      # argument replaced by `?`, so that values are not recorded.
      def self.query_text(command) : String
        operation = operation(command)
        keep_key = !MASK_ALL_ARGUMENTS.includes?(operation)
        String.build do |io|
          io << operation
          command.each_with_index do |argument, index|
            next if index == 0

            io << ' '
            if index == 1 && keep_key
              io << part_text(argument).inspect_unquoted
            else
              io << '?'
            end
          end
        end
      end
    end
  end
end
