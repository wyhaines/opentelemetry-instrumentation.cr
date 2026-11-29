module OpenTelemetry::Instrumentation
  # :nodoc:
  macro unless_flag_enabled(name, &block)
    {% value = env(name) %}
    {% if !value || value.empty? || value == "0" || value.downcase == "false" %}
      {{ block.body }}
    {% end %}
  end

  # :nodoc:
  def self.flag_enabled?(value : String?) : Bool
    !!(value && !value.empty? && value != "0" && !value.compare("false", case_insensitive: true).zero?)
  end
end
