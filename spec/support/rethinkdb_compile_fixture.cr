# Minimal signatures exercised by the compile gate.
module RethinkDB
  class Connection
    getter user = "sample-value-1"
    getter db = "spec"
    getter host = "example.test"
    getter port = 28015

    def initialize
      connect
      authorise(@user, "")
    end

    private def connect : Nil
    end

    private def authorise(user : String, password : String) : Nil
    end

    struct ResponseStream
      def initialize(@conn : Connection)
      end

      def query_term(term)
        raise ArgumentError.new("marker-42") if term == "fail"
        term
      end

      def query_continue : Nil
      end
    end
  end
end
