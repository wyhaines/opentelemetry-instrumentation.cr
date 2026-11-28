{% if flag?(:spec_gcry) %}
  {% unless flag?(:gc_none) && compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}
    {% raise "The process gcry spec requires -Dgc_none and Crystal >= 1.21" %}
  {% end %}
  require "gcry"
{% else %}
  require "./instrumentation/gcry/mocks"
{% end %}
require "defined"
require "spec"
require "db"
require "./instrumentation/framework_kemal/mocks"
require "./instrumentation/framework_lucky/mocks"
require "./instrumentation/framework_spider_gazelle/mocks"
require "redis"
require "socket"
require "log"
require "http/client"
require "http/server"
require "http/web_socket"
# Every instrumentation target must be loaded before the instrumentation, and
# every spec file must require this helper first: `crystal spec` loads spec
# files in directory order, and an instrument whose target isn't defined yet is
# skipped for good.
require "../src/opentelemetry-instrumentation"

clear_env

# Ensure that no existing environment variables mess with spec operation,
# since environment variables supercede code/config settings.
def clear_env
  ENV.keys.select(&.starts_with?("OTEL")).each do |key|
    ENV.delete(key)
  end
end

def checkout_config(clear : Bool = true, &)
  config = OpenTelemetry.config
  clear_env if clear
  yield
  clear_env if clear
  OpenTelemetry.config = config
end

def datapath(*components)
  File.join("spec", "data", *components)
end

class FindJson
  @buffer : String = ""

  def self.from_io(io : IO::Memory)
    io.rewind

    json_finder = FindJson.new(io.gets_to_end)
    io.clear

    traces = [] of JSON::Any
    while json = json_finder.pull_json
      traces << JSON.parse(json)
    end

    client_traces = traces.reject { |trace| trace.size == 0 }.select { |trace| trace["spans"][0]["kind"] == 3 }
    server_traces = traces.reject { |trace| trace.size == 0 }.reject { |trace| trace["spans"][0]["kind"] == 3 }

    {client_traces, server_traces}
  end

  def initialize(@buffer)
  end

  def pull_json(buf)
    @buffer = @buffer + buf

    pull_json
  end

  def pull_json
    return if @buffer.empty?

    pos = 0
    start_pos = -1
    lefts = 0
    rights = 0
    while pos < @buffer.size
      if @buffer[pos] == '{'
        lefts = lefts + 1
        start_pos = pos if start_pos == -1
      end
      if @buffer[pos] == '}'
        rights = rights + 1
      end
      break if lefts > 0 && lefts == rights

      pos += 1
    end

    json = @buffer[start_pos..pos]
    @buffer = @buffer[pos + 1..-1]

    json
  end
end

module Spec
  # Make the CLI specified tags actually accessible.
  class_getter tags : Set(String)? = nil
end

# This helper macro can be used to selectively run only specific specs by turning on their
# focus in response to an environment variable.
macro it_may_focus_and_it(description, tags = "", &block)
{% if env("SPEC_ENABLE_FOCUS") %}
it {{ description.stringify }}, tags: {{ tags }}, focus: true do
  {{ block.body }}
end
{% else %}
it {{ description.stringify }}, tags: {{ tags }} do
  {{ block.body }}
end
{% end %}
end
