require "../spec_helper"

# Only compiles when jgaskins/redis is the active Redis dependency (see shard.yml).
if_defined?(Redis::VERSION) do
  if_version?(Redis, :>=, "0.3.1") do
    describe Redis::Client do
      # This writes to the Redis server on localhost:6379, so it runs only when
      # SPEC_ENABLE_REDIS is set.
      if ENV["SPEC_ENABLE_REDIS"]?
        it "traces commands with values masked" do
          exporter = OTelHarness.install
          redis = Redis::Client.new(URI.parse("redis:///3"))

          redis.set "otel:jgaskins", "secret value"
          redis.get("otel:jgaskins").should eq "secret value"
          redis.del "otel:jgaskins"
          expect_raises(Redis::Error) { redis.run({"AUTH", "secret password"}) }

          spans = exporter.finished_spans.select(&.kind.client?).index_by(&.name)
          attr(spans["SET"], "db.query.text").should eq "SET otel:jgaskins ?"
          attr(spans["GET"], "db.query.text").should eq "GET otel:jgaskins"
          attr(spans["GET"], "db.system.name").should eq "redis"
          attr(spans["GET"], "db.namespace").should eq "3"
          attr(spans["GET"], "server.address").should eq "localhost"
          attr(spans["GET"], "server.port").should eq 6379
          attr(spans["AUTH"], "db.query.text").should eq "AUTH ?"
          attr(spans["AUTH"], "error.type").should eq "Redis::Error"
        end
      else
        pending "SPEC_ENABLE_REDIS is not set: jgaskins Redis specs"
      end
    end
  end
end
