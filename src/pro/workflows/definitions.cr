module JoobQPro::Workflows
  # Definitions known to this process, plus the store as a fallback so a
  # workflow can be decided by any process, even one that never registered it.
  class DefinitionCache
    def initialize(@store : Store)
      @by_hash = {} of String => Definition
      @latest = {} of String => Definition
      @lock = Sync::Mutex.new
    end

    # Makes a definition startable by name from this process.
    def register(definition : Definition) : Definition
      definition.validate!
      @store.publish_definition(definition)
      @lock.synchronize do
        @by_hash["#{definition.name}:#{definition.hash_id}"] = definition
        @latest[definition.name] = definition
      end
      definition
    end

    # The exact definition a run was started with.
    def for(state : State) : Definition?
      fetch(state.name, state.def_hash)
    end

    # The newest definition under `name`: registered here, or by any other process.
    def latest(name : String) : Definition?
      @lock.synchronize { @latest[name]? } || @store.latest_definition(name).try do |definition|
        @lock.synchronize { @by_hash["#{definition.name}:#{definition.hash_id}"] = definition }
      end
    end

    private def fetch(name : String, hash : String) : Definition?
      @lock.synchronize { @by_hash["#{name}:#{hash}"]? } || @store.definition(name, hash).try do |definition|
        @lock.synchronize { @by_hash["#{name}:#{hash}"] = definition }
      end
    end
  end
end
