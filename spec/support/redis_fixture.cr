# Consume one RESP request per reply. Both Redis clients use array requests.
def with_redis_replies(replies : Array(String), &)
  server = TCPServer.new("127.0.0.1", 0)
  done = Channel(Exception?).new(1)
  spawn do
    error = nil
    begin
      server.accept do |socket|
        socket.read_timeout = 2.seconds
        socket.write_timeout = 2.seconds
        replies.each do |reply|
          count = socket.read_line.lchop('*').to_i
          count.times do
            size = socket.read_line.lchop('$').to_i
            socket.read_fully(Bytes.new(size + 2))
          end
          socket << reply
          socket.flush
        end
      end
    rescue ex
      error = ex
    ensure
      done.send(error)
    end
  end

  yield server.local_address.port
  select
  when error = done.receive
    raise error if error
  when timeout(3.seconds)
    fail "Redis fixture did not finish"
  end
ensure
  server.try &.close
end
