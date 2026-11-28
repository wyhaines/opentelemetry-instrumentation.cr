module OpenTelemetry
  module Instrumentation
    # :nodoc:
    # Span helpers shared by the Redis client instrumentations.
    module RedisCommand
      # Commands whose arguments are all masked, because they carry credentials.
      MASK_ALL_ARGUMENTS = %w[AUTH HELLO MIGRATE]

      def self.operation(command) : String
        command.first?.to_s.upcase
      end

      def self.span_name(command) : String
        operation(command).presence || "Redis"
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
              io << argument.to_s.inspect_unquoted
            else
              io << '?'
            end
          end
        end
      end
    end
  end
end
