require "./support/instrumentation_targets"
require "./support/rethinkdb_compile_fixture"
require "spec"
require "sqlite3"
# Every instrumentation target must be loaded before the instrumentation, and
# every spec file must require this helper first: `crystal spec` loads spec
# files in directory order, and an instrument whose target isn't defined yet is
# skipped for good.
require "../src/opentelemetry-instrumentation"

require "opentelemetry-sdk"
require "./support/otel_harness"

def datapath(*components)
  File.join("spec", "data", *components)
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
