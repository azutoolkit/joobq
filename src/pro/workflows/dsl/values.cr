module JoobQPro::Workflows
  # A persisted expression, not a value fetched while constructing a definition.
  record Reference, path : String do
    def initialize(@path)
      unless Expression::PATTERN.matches?("${#{path}}")
        raise DefinitionError.new("invalid reference #{path.inspect}; use a dotted workflow context path")
      end
    end

    def to_json(json : JSON::Builder)
      json.string("${#{path}}")
    end

    def expression : String
      "${#{path}}"
    end
  end

  module DSLValues
    def input : Reference
      Reference.new("input")
    end

    def input(field : String | Symbol) : Reference
      Reference.new("input.#{field}")
    end

    def output(step : String | Symbol) : Reference
      Reference.new("steps.#{step}.output")
    end

    def output(step : String | Symbol, field : String | Symbol) : Reference
      Reference.new("steps.#{step}.output.#{field}")
    end

    def ref(path : String) : Reference
      Reference.new(path)
    end

    def retry_policy(attempts : Int32 = 1, initial : Time::Span = 1.second,
                     backoff : Float64 = 2.0, maximum : Time::Span = 1.minute,
                     non_retryable : Array(String) = [] of String) : RetryPolicy
      raise DefinitionError.new("retry_policy: attempts must be positive") unless attempts > 0
      raise DefinitionError.new("retry_policy: backoff must be finite and at least 1") unless backoff.finite? && backoff >= 1
      RetryPolicy.new(attempts, DSLValues.milliseconds(initial, "retry initial"), backoff,
        DSLValues.milliseconds(maximum, "retry maximum"), non_retryable.dup)
    end

    def version_gate(change : String | Symbol, min : Int32? = nil, max : Int32? = nil) : VersionGate
      raise DefinitionError.new("version_gate #{change}: min must not exceed max") if min && max && min > max
      VersionGate.new(change.to_s, min, max)
    end

    def self.milliseconds(duration : Time::Span, label : String) : Int64
      nanoseconds = duration.total_nanoseconds
      unless nanoseconds >= 1_000_000 && nanoseconds // 1_000_000 <= Int64::MAX && nanoseconds % 1_000_000 == 0
        raise DefinitionError.new("#{label}: use a positive whole-millisecond duration within Int64 range")
      end
      (nanoseconds // 1_000_000).to_i64
    end

    def self.milliseconds(duration : Nil, label : String) : Nil
      nil
    end

    def self.json(value) : JSON::Any
      JSON.parse(value.to_json)
    end

    def self.condition(value : Reference | String | Nil) : String?
      value.is_a?(Reference) ? value.expression : value
    end
  end
end
