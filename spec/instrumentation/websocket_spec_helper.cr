require "../spec_helper"
require "../support/fibers"

private def wait_for(timeout = 5.seconds, &)
  now = Time.instant

  until yield
    Fiber.yield

    if (Time.instant - now) > timeout
      raise "server failed to start within #{timeout}"
    end
  end
end

# Helper method which runs *server*
# 1. Spawns `server.listen` in a new fiber.
# 2. Waits until `server.listening?`.
# 3. Yields to the given block.
# 4. Ensures the server is closed.
# 5. After returning from the block, it waits for the server to gracefully
#    shut down before continuing execution in the current fiber.
# 6. If the listening fiber raises an exception, it is rescued and re-raised
#    in the current fiber.
def run_server(server, &)
  server_done = Channel(Exception?).new

  f = spawn do
    server.listen
  rescue ex
    server_done.send ex
  else
    server_done.send nil
  end

  begin
    wait_for { server.listening? }
    wait_until_blocked f

    yield server_done
  ensure
    server.close unless server.closed?

    if ex = server_done.receive
      raise ex
    end
  end
end

# Helper method which runs a *handler*
# Similar to `run_server` but doesn't go through the network stack.
def run_handler(handler, &)
  done = Channel(Exception?).new

  begin
    IO::Stapled.pipe do |server_io, client_io|
      processor = HTTP::Server::RequestProcessor.new(handler)
      f = spawn do
        processor.process(server_io, server_io)
      rescue ex
        done.send ex
      else
        done.send nil
      end

      client = HTTP::Client.new(client_io)

      begin
        wait_until_blocked f

        yield client
      ensure
        processor.close
        server_io.close
        if ex = done.receive
          raise ex
        end
      end
    end
  end
end

def capture_http_server_spans(processor, request)
  memory = IO::Memory.new
  checkout_config do
    exporter = OpenTelemetry::Exporter.new(variant: :io, io: memory)
    OpenTelemetry.configure(&.exporter = exporter)
    begin
      processor.process(IO::Memory.new(request), IO::Memory.new)
    ensure
      exporter.shutdown.should be_true
    end
  end
  FindJson.from_io(memory)[1].flat_map(&.["spans"].as_a).select { |span| span["kind"] == 2 }
end
