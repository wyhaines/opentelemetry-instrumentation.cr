require "../spec_helper"

describe Log, tags: "Log" do
  it "logs normally without an active span" do
    backend = Log::MemoryBackend.new
    message = "I am a message, and there is no span."
    Log.setup(:info, backend)
    Log.info { message }

    backend.entries.first.message.should eq message
  end

  it "logs normally and attaches the log as an event to the current span" do
    backend = Log::MemoryBackend.new
    message = "I am a message, and there is an active span."
    Log.setup(:info, backend)

    spans = OTelHarness.capture do
      OTelHarness::TRACER.in_span("logging test span") do
        Log.info { message }
        Log.info { nil }
        OpenTelemetry::Context.suppress_instrumentation { Log.info { "suppressed" } }
      end
    end

    backend.entries.map(&.message).should eq [message, "suppressed"]
    span = spans.find! { |entry| entry.name == "logging test span" }
    span.events.map(&.name).should eq ["Log.INFO"]
    span.events.first.attributes["message"]?.try(&.unwrap).as(String).should contain(message)
  end
end
