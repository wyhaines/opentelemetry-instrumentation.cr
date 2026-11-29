require "../spec_helper"

describe RethinkDB::Connection do
  it "records stable endpoint and error attributes without login or error messages" do
    spans = OTelHarness.capture do
      stream = RethinkDB::Connection::ResponseStream.new(RethinkDB::Connection.new)
      stream.query_term("ok").should eq "ok"
      expect_raises(ArgumentError, /marker-42/) { stream.query_term("fail") }
      stream.query_continue
    end.select { |span| span.instrumentation_scope.name.ends_with?("::RethinkDB") }

    spans.map(&.name).should eq ["RethinkDB Connect", "RethinkDB Authorise", "RethinkDB Query", "RethinkDB Query", "RethinkDB Query Continue"]
    spans.each do |span|
      attr(span, "db.system.name").should eq "rethinkdb"
      attr(span, "db.namespace").should eq "spec"
      attr(span, "server.address").should eq "example.test"
      attr(span, "server.port").should eq 28015
      span.inspect.should_not contain "sample-value-1"
      span.inspect.should_not contain "marker-42"
    end
    failed = spans.find!(&.status.code.error?)
    attr(failed, "error.type").should eq "ArgumentError"
  end
end
