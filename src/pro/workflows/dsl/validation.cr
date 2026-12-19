module JoobQPro::Workflows
  module DSLValidation
    def self.bindings!(bindings : Array(ActivityBinding)) : Nil
      types = {} of String => String
      bindings.each do |binding|
        raise DefinitionError.new("activity alias must not be empty") if binding.name.empty?
        if previous = types[binding.name]?
          raise DefinitionError.new("activity #{binding.name}: conflicting implementations; choose distinct aliases") unless previous == binding.type_name
        end
        types[binding.name] = binding.type_name
      end
    end

    def self.validate!(definition : Definition, bindings : Array(ActivityBinding)) : Nil
      definition.validate!
      raise DefinitionError.new("#{definition.name}: workflow name must be a valid identifier") unless Definition.valid_id?(definition.name)
      raise DefinitionError.new("#{definition.name}: version must be positive") unless definition.version > 0
      bindings!(bindings)
      registered = bindings.map(&.name).to_set
      definition.steps.each do |step|
        targets = [step.activity, step.compensate.try(&.activity)].compact
        targets.each { |target| binding!(target, registered, "#{definition.name}/#{step.id}") }
        retry = step.retry
        unless retry.max_attempts > 0 && retry.initial_ms > 0 && retry.max_ms > 0 && retry.backoff.finite? && retry.backoff >= 1
          raise DefinitionError.new("#{definition.name}/#{step.id}: retry attempts/delays must be positive and backoff finite and >= 1")
        end
        if gate = step.gate
          if gate.min && gate.max && gate.min.not_nil! > gate.max.not_nil!
            raise DefinitionError.new("#{definition.name}/#{step.id}: gate min must not exceed max")
          end
        end
        ancestors = dependencies(definition, step)
        check_references(definition, step.input, step.id, ancestors)
        check_references(definition, JSON::Any.new(step.condition), step.id, ancestors)
        if undo = step.compensate
          check_references(definition, undo.input, "#{step.id} compensation", ancestors | Set{step.id})
        end
      end
      definition.queries.each do |name, expression|
        check_references(definition, JSON::Any.new(expression), "query #{name}")
      end
      definition.updates.each do |name, handler|
        handler.activity.try { |target| binding!(target, registered, "#{definition.name}/update #{name}") }
        {handler.input, handler.result, JSON::Any.new(handler.validate)}.each do |value|
          check_references(definition, value, "update #{name}", update: true)
        end
      end
      if continuation = definition.continue_as_new
        check_references(definition, continuation.input, "continue_as_new")
        check_references(definition, JSON::Any.new(continuation.condition), "continue_as_new")
      end
    end

    private def self.binding!(name : String, registered : Set(String), location : String) : Nil
      unless registered.includes?(name)
        raise DefinitionError.new("#{location}: unknown activity #{name}; declare activity :alias, ActivityClass or pass a typed class")
      end
    end

    private def self.dependencies(definition : Definition, step : Step) : Set(String)
      found = Set(String).new
      pending = step.depends_on.dup
      while id = pending.pop?
        next unless found.add?(id)
        pending.concat(definition.step(id).depends_on)
      end
      found
    end

    private def self.check_references(definition : Definition, value : JSON::Any, location : String,
                                      allowed : Set(String)? = nil, update : Bool = false) : Nil
      case raw = value.raw
      when Hash
        raw.each_value { |child| check_references(definition, child, location, allowed, update) }
      when Array
        raw.each { |child| check_references(definition, child, location, allowed, update) }
      when String
        return unless match = Expression::PATTERN.match(raw)
        path = match[1].split('.')
        root = path.first
        unless {"input", "steps", "signals", "updates"}.includes?(root) || (update && root == "update")
          raise DefinitionError.new("#{definition.name}/#{location}: unknown reference root #{root}")
        end
        return unless root == "steps"
        id = path[1]?
        # Queries and lifecycle expressions may inspect the whole steps view.
        # Executable steps must name dependencies so ordering can be checked.
        return if id.nil? && allowed.nil?
        unless id && definition.steps.any? { |step| step.id == id }
          raise DefinitionError.new("#{definition.name}/#{location}: unknown step reference #{raw}")
        end
        if allowed && !allowed.includes?(id)
          raise DefinitionError.new("#{definition.name}/#{location}: #{id} is not a completed dependency; add after: [:#{id}] or move the consumer after the parallel block")
        end
      end
    end
  end
end
