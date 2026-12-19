require "json"

module JoobQPro::Workflows
  # Minimal `${path}` expressions: a string that is exactly "${a.b.c}" is replaced
  # by the value at that path in the context. No code is evaluated, so workflow
  # definitions stay data and replays stay deterministic.
  module Expression
    PATTERN = /\A\$\{([\w.\-:\[\]]+)\}\z/

    def self.resolve(value : JSON::Any, context : JSON::Any) : JSON::Any
      case raw = value.raw
      when String
        (match = PATTERN.match(raw)) ? lookup(match[1], context) : value
      when Hash
        JSON::Any.new(raw.transform_values { |v| resolve(v, context) })
      when Array
        JSON::Any.new(raw.map { |v| resolve(v, context) })
      else
        value
      end
    end

    # Value at a dotted path; null when any segment is missing.
    def self.lookup(path : String, context : JSON::Any) : JSON::Any
      path.split('.').reduce(context) do |node, key|
        found = node.as_h?.try(&.[key]?) || node.as_a?.try { |a| key.to_i?.try { |i| a[i]? } }
        found || (return JSON::Any.new(nil))
      end
    end

    def self.truthy?(value : JSON::Any) : Bool
      case raw = value.raw
      when Nil    then false
      when Bool   then raw
      when String then !raw.empty?
      else             true
      end
    end
  end
end
