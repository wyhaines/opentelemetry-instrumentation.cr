require "../spec_helper"
require "../support/redis_fixture"

# Only compiles when jgaskins/redis is the active Redis dependency (see shard.yml).
if_defined?(Redis::VERSION) do
  if_version?(Redis, :>=, "0.3.1") do
    describe Redis::Client do
      it "records connect-time endpoints, tracks SELECT, and traces batches once" do
        exporter = OTelHarness.install
        replies = ["+OK\r\n", "+OK\r\n", "+OK\r\n", "-ERR marker-42\r\n", "$-1\r\n",
                   "+OK\r\n", "$-1\r\n", "+OK\r\n", "+QUEUED\r\n", "*1\r\n+OK\r\n"]
        with_redis_replies(replies) do |port|
          redis = Redis::Client.new(URI.parse("redis://:sample-value-1@127.0.0.1:#{port}/2?max_pool_size=1"))
          redis.run({"SELECT".to_slice, "3".to_slice}).should eq "OK"
          expect_raises(Redis::Error, /marker-42/) { redis.run({"SELECT", "4"}) }
          redis.get("item").should be_nil
          redis.pipeline do |pipeline|
            pipeline.set("item", "sample-value-2")
            pipeline.get("item")
          end.should eq ["OK", nil]
          redis.multi(&.set("item", "sample-value-3")).should eq ["OK"]

          spans = exporter.finished_spans.select { |span| span.instrumentation_scope.name.ends_with?("::JGaskinsRedis") }
          spans.map(&.name).should eq %w[PIPELINE SELECT SELECT GET PIPELINE MULTI]
          spans.all?(&.kind.client?).should be_true
          spans.each do |span|
            attr(span, "server.address").should eq "127.0.0.1"
            attr(span, "server.port").should eq port
          end
          attr(spans[3], "db.query.text").should eq "GET item"
          attr(spans[3], "db.namespace").should eq "3"
          attr(spans[0], "db.operation.batch.size").should eq 2
          attr(spans[4], "db.operation.batch.size").should eq 2
          attr(spans[5], "db.operation.batch.size").should eq 1
          spans.inspect.should_not contain "sample-value-1"
          spans.inspect.should_not contain "sample-value-2"
          spans.inspect.should_not contain "sample-value-3"
        end
      end
    end
  end
end
