require "../spec_helper"

# The OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_* variables are read at compile time,
# so each case compiles a small program with the variable set.
private def http_client_installed?(value : String) : Bool
  root = File.expand_path("../..", __DIR__)
  source = <<-CRYSTAL
    require "http/client"
    require "./src/opentelemetry-instrumentation"
    print OpenTelemetry::Instrumentation::Registry.instrument_names.includes?("crystalhttpclient")
    CRYSTAL
  output = IO::Memory.new
  error = IO::Memory.new
  status = Process.run(
    ENV["CRYSTAL"]? || "crystal", ["eval", "--threads", "2", source],
    env: {"OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_HTTP_CLIENT" => value},
    chdir: root, output: output, error: error)
  fail "crystal eval failed: #{error}" unless status.success?
  output.to_s.strip == "true"
end

describe "OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_*" do
  it "leaves the instrument out when set" do
    http_client_installed?("1").should be_false
    http_client_installed?("true").should be_false
  end

  it "keeps the instrument with empty, zero, or case-insensitive false values" do
    ["", "0", "false", "FALSE"].each { |value| http_client_installed?(value).should be_true }
  end
end
