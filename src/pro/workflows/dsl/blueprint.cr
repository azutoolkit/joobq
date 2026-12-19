module JoobQPro::Workflows
  class Blueprint
    @json : String
    @bindings : Array(ActivityBinding)

    def initialize(definition : Definition, bindings : Array(ActivityBinding))
      DSLValidation.validate!(definition, bindings)
      @json = definition.to_json
      @bindings = bindings.dup
    end

    # Detached copy: callers cannot mutate a validated blueprint after review.
    def definition : Definition
      Definition.from_json(@json)
    end

    def bindings : Array(ActivityBinding)
      @bindings.dup
    end
  end

  class Catalog
    @blueprints : Array(Blueprint)

    def blueprints : Array(Blueprint)
      @blueprints.dup
    end

    def initialize(blueprints : Array(Blueprint))
      @blueprints = blueprints.dup
      names = @blueprints.map(&.definition.name)
      raise DefinitionError.new("catalog: duplicate workflow names") unless names.uniq.size == names.size
      DSLValidation.bindings!(@blueprints.flat_map(&.bindings))
    end
  end

  class Worker
    def register(blueprint : Blueprint) : self
      register(Catalog.new([blueprint]))
    end

    def register(catalog : Catalog) : self
      definitions = catalog.blueprints.map(&.definition)
      definitions.each(&.validate!)
      Activities.install(catalog.blueprints.flat_map(&.bindings))
      definitions.each { |definition| register(definition) }
      self
    end
  end

  class Client
    def register(blueprint : Blueprint) : Definition
      register(blueprint.definition)
    end

    def register(catalog : Catalog) : Array(Definition)
      definitions = catalog.blueprints.map(&.definition)
      definitions.each(&.validate!)
      definitions.map { |definition| register(definition) }
    end
  end
end
