module JoobQPro::Workflows
  # Shared construction state; never shared with a running engine.
  private class DefinitionDraft
    getter name : String
    getter version : Int32
    getter timeout_ms : Int64?
    getter steps = [] of Step
    getter bindings = [] of ActivityBinding
    getter queries = {} of String => String
    getter changes = [] of Change
    getter updates = {} of String => UpdateHandler
    getter scopes = [] of Scope
    property continuation : ContinuePolicy?
    getter task_queue : String?

    def initialize(@name, @version, @timeout_ms, @task_queue = nil)
    end

    def bind(binding : ActivityBinding) : String
      if previous = bindings.find { |entry| entry.name == binding.name }
        raise DefinitionError.new("#{name}: conflicting activity alias #{binding.name}") unless previous.type_name == binding.type_name
      else
        bindings << binding
      end
      binding.name
    end

    def finish : Blueprint
      definition = Definition.new(name, steps, version, timeout_ms, queries, changes, updates, continuation, scopes, task_queue)
      Blueprint.new(definition, bindings)
    end
  end

  abstract class FlowBuilder
    include DSLValues
    getter terminals = [] of String
    @scope : String?

    protected def initialize(@draft : DefinitionDraft, @frontier = [] of String, @scope : String? = nil)
    end

    protected abstract def advance(ids : Array(String)) : Nil

    def activity(name : String | Symbol, type : T.class) : Nil forall T
      @draft.bind(ActivityBinding.build(type, name.to_s))
      nil
    end

    private def activity_name(type : T.class) : String forall T
      @draft.bind(ActivityBinding.build(type))
    end

    private def activity_name(name : String | Symbol) : String
      name.to_s
    end

    private def activity_name(name : Nil) : Nil
      nil
    end

    def compensation(target, input = self.input) : Compensation
      Compensation.new(activity_name(target), DSLValues.json(input))
    end

    def step(id : String | Symbol, target, input = self.input, after = [] of String,
             retry : RetryPolicy = RetryPolicy.new, compensate : Compensation? = nil,
             only_if : Reference | String | Nil = nil, timeout : Time::Span? = nil,
             heartbeat : Time::Span? = nil, schedule_to_start : Time::Span? = nil,
             gate : VersionGate? = nil) : Nil
      append(Step.activity(id.to_s, activity_name(target), dependencies(after),
        input: DSLValues.json(input), retry: retry, compensate: compensate,
        condition: DSLValues.condition(only_if), timeout_ms: duration(timeout, id),
        heartbeat_ms: duration(heartbeat, id), schedule_to_start_ms: duration(schedule_to_start, id),
        gate: gate, scope: @scope))
    end

    def wait_for(id : String | Symbol, signal : String | Symbol, after = [] of String,
                 timeout : Time::Span? = nil, input = nil, only_if : Reference | String | Nil = nil,
                 gate : VersionGate? = nil, compensate : Compensation? = nil) : Nil
      append(Step.signal(id.to_s, signal.to_s, dependencies(after), input: DSLValues.json(input),
        timeout_ms: duration(timeout, id), condition: DSLValues.condition(only_if), gate: gate, scope: @scope, compensate: compensate))
    end

    def timer(id : String | Symbol, for duration : Time::Span, after = [] of String,
              only_if : Reference | String | Nil = nil, gate : VersionGate? = nil, compensate : Compensation? = nil) : Nil
      append(Step.timer(id.to_s, DSLValues.milliseconds(duration, "#{@draft.name}/#{id} timer"), dependencies(after),
        condition: DSLValues.condition(only_if), gate: gate, scope: @scope, compensate: compensate))
    end

    def child(id : String | Symbol, workflow : String | Symbol, input = self.input, after = [] of String,
              retry : RetryPolicy = RetryPolicy.new, compensate : Compensation? = nil,
              timeout : Time::Span? = nil, only_if : Reference | String | Nil = nil, gate : VersionGate? = nil) : Nil
      append(Step.child(id.to_s, workflow.to_s, dependencies(after), input: DSLValues.json(input),
        retry: retry, compensate: compensate, timeout_ms: duration(timeout, id),
        condition: DSLValues.condition(only_if), gate: gate, scope: @scope))
    end

    def sequence(&) : Nil
      builder = SequenceBuilder.new(@draft, @frontier.dup, @scope)
      with builder yield
      finish_group(builder, "sequence")
    end

    def parallel(&) : Nil
      builder = ParallelBuilder.new(@draft, @frontier.dup, @scope)
      with builder yield
      finish_group(builder, "parallel")
    end

    def scope(id : String | Symbol, timeout : Time::Span? = nil, non_cancellable : Bool = false, &) : Nil
      raise DefinitionError.new("#{@draft.name}/#{id}: nested scopes are unsupported; each step belongs to one scope") if @scope
      @draft.scopes << Scope.new(id.to_s, duration(timeout, id), non_cancellable)
      @scope = id.to_s
      begin
        yield
      ensure
        @scope = nil
      end
    end

    private def finish_group(builder : FlowBuilder, kind : String) : Nil
      raise DefinitionError.new("#{@draft.name}: empty #{kind}; add at least one executable step") if builder.terminals.empty?
      advance(builder.terminals)
    end

    private def duration(value, id)
      DSLValues.milliseconds(value, "#{@draft.name}/#{id} deadline")
    end

    private def dependencies(after) : Array(String)
      (@frontier + after.map(&.to_s).to_a).uniq
    end

    private def append(step : Step) : Nil
      if @draft.steps.any? { |entry| entry.id == step.id }
        raise DefinitionError.new("#{@draft.name}/#{step.id}: duplicate step id; choose a unique name")
      end
      @draft.steps << step
      advance([step.id])
    end
  end

  class SequenceBuilder < FlowBuilder
    def initialize(draft : DefinitionDraft, frontier = [] of String, scope : String? = nil)
      super(draft, frontier, scope)
    end

    protected def advance(ids : Array(String)) : Nil
      @terminals = ids.dup
      @frontier = ids.dup
    end
  end

  class ParallelBuilder < FlowBuilder
    def initialize(draft : DefinitionDraft, frontier = [] of String, scope : String? = nil)
      super(draft, frontier, scope)
    end

    protected def advance(ids : Array(String)) : Nil
      @terminals.concat(ids).uniq!
      nil
    end
  end

  class WorkflowBuilder < SequenceBuilder
    def initialize(name : String, version : Int32 = 1, timeout : Time::Span? = nil, task_queue : String? = nil)
      super(DefinitionDraft.new(name, version, DSLValues.milliseconds(timeout, "#{name} timeout"), task_queue))
    end

    def change(id : String | Symbol, min : Int32 = DEFAULT_VERSION, max : Int32 = 1) : Nil
      @draft.changes << Change.new(id.to_s, min, max)
      nil
    end

    def query(name : String | Symbol, value : Reference | String) : Nil
      key = name.to_s
      raise DefinitionError.new("#{@draft.name}: duplicate query #{key}") if @draft.queries.has_key?(key)
      @draft.queries[key] = value.is_a?(Reference) ? value.expression : value
      nil
    end

    def update(name : String | Symbol, activity = nil, input = ref("update.input"),
               result = ref("update.input"), validate : Reference | String | Nil = nil,
               validator : String? = nil, message : String? = nil, timeout : Time::Span = 30.seconds) : Nil
      key = name.to_s
      raise DefinitionError.new("#{@draft.name}: duplicate update #{key}") if @draft.updates.has_key?(key)
      @draft.updates[key] = UpdateHandler.new(DSLValues.condition(validate), validator, message,
        activity_name(activity), DSLValues.json(input), DSLValues.json(result), DSLValues.milliseconds(timeout, "#{@draft.name}/#{key} update"))
      nil
    end

    def continue_as_new(input = self.input, only_if : Reference | String | Nil = nil,
                        max_events : Int32? = nil, max_runs : Int32? = nil, build : BuildPolicy = BuildPolicy::Pinned) : Nil
      raise DefinitionError.new("#{@draft.name}: continue_as_new already declared") if @draft.continuation
      @draft.continuation = ContinuePolicy.new(DSLValues.json(input), DSLValues.condition(only_if), max_events, max_runs, build)
      nil
    end

    def finish : Blueprint
      @draft.finish
    end
  end

  class CatalogBuilder
    @blueprints = [] of Blueprint

    # `task_queue` sends the workflow's activities to workers outside this process (see `Definition#task_queue`).
    def workflow(name : String, version : Int32 = 1, timeout : Time::Span? = nil, task_queue : String? = nil, &) : Blueprint
      builder = WorkflowBuilder.new(name, version, timeout, task_queue)
      with builder yield
      builder.finish.tap { |blueprint| @blueprints << blueprint }
    end

    def finish : Catalog
      raise DefinitionError.new("catalog: declare at least one workflow") if @blueprints.empty?
      Catalog.new(@blueprints)
    end
  end

  module DSL
    # `task_queue` sends the workflow's activities to workers outside this process (see `Definition#task_queue`).
    def workflow(name : String, version : Int32 = 1, timeout : Time::Span? = nil, task_queue : String? = nil, &) : Blueprint
      builder = WorkflowBuilder.new(name, version, timeout, task_queue)
      with builder yield
      builder.finish
    end

    def workflows(&) : Catalog
      builder = CatalogBuilder.new
      with builder yield
      builder.finish
    end
  end
end
