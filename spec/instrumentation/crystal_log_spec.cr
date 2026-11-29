require "../spec_helper"

describe Log, tags: "Log" do
  it "records each emitted entry once and excludes exception messages and metadata by default" do
    backend = Log::BroadcastBackend.new
    backend.append(Log::MemoryBackend.new, :info)
    backend.append(OpenTelemetry::Instrumentation::LogBackend.new, :info)
    logger = Log.new("spec.broadcast", backend, :info)
    backendless = Log.new("spec.backendless", nil, :info)
    spans = with_env do
      OTelHarness.capture do
        OTelHarness::TRACER.in_span("broadcast") do
          Log.with_context do
            Log.context.set(context: "sample-value-1")
            logger.info { |emitter| emitter.emit("message", argument: "sample-value-2") }
            logger.error(exception: ArgumentError.new("marker-42"))
            backendless.info { fail "backendless logger evaluated its block" }
            logger.debug { fail "filtered logger evaluated its block" }
          end
        end
      end
    end
    events = spans.find! { |span| span.name == "broadcast" }.events
    events.map(&.name).should eq ["Log.INFO - spec.broadcast", "Log.ERROR - spec.broadcast"]
    events.last.attributes["exception.type"]?.try(&.unwrap).should eq "ArgumentError"
    events.first.attributes["severity"]?.try(&.unwrap).should eq "INFO"
    events.first.attributes["source"]?.try(&.unwrap).should eq "spec.broadcast"
    events.first.attributes["message"]?.try(&.unwrap).should eq "message"
    ["sample-value-1", "sample-value-2", "marker-42"].each do |value|
      events.inspect.should_not contain value
    end
  end

  it "omits SQL and arguments from DB debug log events by default" do
    backend = Log::MemoryBackend.new
    Log.builder.bind(DB::Log.source, :debug, backend)
    spans = with_env do
      OTelHarness.capture do
        DB.open "sqlite3::memory:" do |database|
          database.exec "select 'sample-value-1', ?", "marker-42"
        end
      end
    end

    event = spans.flat_map(&.events.to_a).find!(&.name.starts_with?("Log.DEBUG"))
    event.attributes["message"]?.try(&.unwrap).should eq "Executing query"
    event.attributes["query"]?.should be_nil
    event.attributes["args"]?.should be_nil
    event.inspect.should_not contain "sample-value-1"
    event.inspect.should_not contain "marker-42"
  ensure
    Log.builder.unbind(DB::Log.source, :debug, backend) if backend
  end

  it "logs normally without an active span" do
    backend = Log::MemoryBackend.new
    message = "I am a message, and there is no span."
    logger = Log.new("", backend, :info)
    logger.info { message }

    backend.entries.first.message.should eq message
  end

  it "logs normally and attaches the log as an event to the current span" do
    backend = Log::MemoryBackend.new
    message = "I am a message, and there is an active span."
    logger = Log.new("", backend, :info)

    spans = OTelHarness.capture do
      OTelHarness::TRACER.in_span("logging test span") do
        logger.info { message }
        logger.info { nil }
        OpenTelemetry::Context.suppress_instrumentation { logger.info { "suppressed" } }
      end
    end

    backend.entries.map(&.message).should eq [message, "suppressed"]
    span = spans.find! { |entry| entry.name == "logging test span" }
    span.events.map(&.name).should eq ["Log.INFO"]
    span.events.first.attributes["message"]?.try(&.unwrap).as(String).should contain(message)
  end
end
