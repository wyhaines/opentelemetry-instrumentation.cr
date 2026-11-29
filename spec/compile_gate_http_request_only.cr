# Loads HTTP::Request, which defines an HTTP::Client namespace without the
# client itself. The client instrument must leave itself out, not break the build.
require "http/request"
require "../src/opentelemetry-instrumentation"

# On some Crystal versions `http/request` loads the whole client; then installing is right.
{% if OpenTelemetry::Instrumentation.has_constant?("CrystalHttpClient") && !::HTTP::Client.has_method?("exec") %}
  {% raise "The HTTP client instrument installed without HTTP::Client#exec" %}
{% end %}
