require "../spec_helper"
require "../support/redis_fixture"

describe OpenTelemetry::Instrumentation::RedisCommand do
  it "masks first arguments that can contain values or scripts" do
    %w[ECHO PING EVAL EVAL_RO].each do |command|
      OpenTelemetry::Instrumentation::RedisCommand.query_text({command, "sample-value-1"})
        .should eq "#{command} ?"
      OpenTelemetry::Instrumentation::RedisCommand.query_text({command.to_slice, "sample-value-1".to_slice})
        .should eq "#{command} ?"
    end
  end
end

if_defined?(Redis::Strategy::SingleStatement) do
  describe Redis do
    it "records connect-time endpoints, tracks SELECT, and traces batches once" do
      exporter = OTelHarness.install
      replies = ["+OK\r\n", "+OK\r\n", "+OK\r\n", "-ERR marker-42\r\n", "$-1\r\n",
                 "+OK\r\n", "$-1\r\n", "+OK\r\n", "+QUEUED\r\n", "*1\r\n+OK\r\n"]
      with_redis_replies(replies) do |port|
        Redis.open(host: "127.0.0.1", port: port, password: "sample-value-1", database: 2,
          command_timeout: 2.seconds) do |redis|
          redis.select(3).should eq "OK"
          expect_raises(Redis::Error, /marker-42/) { redis.select(4) }
          redis.get("item").should be_nil
          redis.pipelined do |pipeline|
            pipeline.set("item", "sample-value-2")
            pipeline.get("item")
          end.should eq ["OK", nil]
          redis.multi(&.set("item", "sample-value-3")).should eq ["OK"]
        end

        spans = exporter.finished_spans.select { |span| span.instrumentation_scope.name.ends_with?("::StefanWilleRedis") }
        spans.map(&.name).should eq %w[AUTH SELECT SELECT SELECT GET PIPELINE MULTI]
        spans.all?(&.kind.client?).should be_true
        spans.each do |span|
          attr(span, "server.address").should eq "127.0.0.1"
          attr(span, "server.port").should eq port
        end
        attr(spans[0], "db.query.text").should eq "AUTH ?"
        attr(spans[4], "db.namespace").should eq "3"
        attr(spans[5], "db.operation.batch.size").should eq 2
        attr(spans[6], "db.operation.batch.size").should eq 1
        spans.inspect.should_not contain "sample-value-1"
        spans.inspect.should_not contain "sample-value-2"
        spans.inspect.should_not contain "sample-value-3"
      end
    end
  end
end
