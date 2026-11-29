{% if flag?(:spec_gcry) %}
  {% unless flag?(:gc_none) && compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}
    {% raise "The process gcry spec requires -Dgc_none and Crystal >= 1.21" %}
  {% end %}
  require "gcry"
{% else %}
  require "../instrumentation/gcry/mocks"
{% end %}
require "defined"
require "db"
require "../instrumentation/framework_kemal/mocks"
require "../instrumentation/framework_lucky/mocks"
require "../instrumentation/framework_spider_gazelle/mocks"
require "redis"
require "socket"
require "log"
require "http/client"
require "http/server"
require "http/web_socket"
