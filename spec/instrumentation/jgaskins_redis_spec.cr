require "../spec_helper"

# Only compiles when jgaskins/redis is the active Redis dependency (see shard.yml).
if_defined?(Redis::VERSION) do
  if_version?(Redis, :>=, "0.3.1") do
    describe Redis::Client do
      # This writes to the Redis server on localhost:6379, so it runs only when
      # SPEC_ENABLE_REDIS is set.
      if ENV["SPEC_ENABLE_REDIS"]?
        it "traces commands with values masked" do
          checkout_config do
            memory = IO::Memory.new
            OpenTelemetry.configure do |config|
              config.exporter = OpenTelemetry::Exporter.new(variant: :io, io: memory)
            end
            redis = Redis::Client.new(URI.parse("redis:///3"))

            redis.set "otel:jgaskins", "secret value"
            redis.get("otel:jgaskins").should eq "secret value"
            redis.del "otel:jgaskins"
            expect_raises(Redis::Error) { redis.run({"AUTH", "secret password"}) }
            OpenTelemetry.provider.shutdown.should be_true

            output = memory.to_s
            output.should_not contain "secret value"
            output.should_not contain "secret password"
            spans = FindJson.from_io(memory)[0].map(&.["spans"][0]).index_by(&.["name"].as_s)
            spans["SET"]["attributes"]["db.query.text"].should eq "SET otel:jgaskins ?"
            spans["GET"]["attributes"]["db.query.text"].should eq "GET otel:jgaskins"
            spans["GET"]["attributes"]["db.system.name"].should eq "redis"
            spans["GET"]["attributes"]["db.namespace"].should eq "3"
            spans["GET"]["attributes"]["server.address"].should eq "localhost"
            spans["GET"]["attributes"]["server.port"].should eq 6379
            spans["AUTH"]["attributes"]["db.query.text"].should eq "AUTH ?"
            spans["AUTH"]["attributes"]["error.type"].should eq "Redis::Error"
          end
        end
      else
        pending "SPEC_ENABLE_REDIS is not set: jgaskins Redis specs"
      end
    end
  end
end
