require "json"

module JoobQPro::Workflows
  class WorkflowNotFound < Exception
    include JoobQPro::Coded
    joobq_pro_error_code "JQ-701"

    getter id : String

    def initialize(@id : String)
      super("workflow #{id} not found")
    end
  end

  class WorkflowFailed < Exception
    include JoobQPro::Coded
    joobq_pro_error_code "JQ-702"

    # Not named `status`: Azu's error logger treats any exception with a `status` as an HTTP error.
    getter outcome : WorkflowStatus
    getter failure : JSON::Any?

    def initialize(@outcome, @failure)
      super("workflow #{outcome.to_s.underscore}")
    end
  end

  # Read-only questions about a run, answered from its folded state (no replay).
  module Query
    def self.run(definition : Definition?, state : State, name : String) : JSON::Any
      case name
      when "state" then JSON.parse(state.to_json)
      when "steps" then JSON.parse(state.steps.transform_values { |s| s.status.to_s.underscore }.to_json)
      else
        expression = definition.try(&.queries[name]?) || raise KeyError.new("unknown query #{name}")
        Expression.resolve(JSON::Any.new(expression), state.context)
      end
    end
  end

  # What applications use to start and talk to workflows.
  class Client
    POLL = 50.milliseconds
    # How often an operator command follows a chain that keeps moving on under it.
    CHAIN_RETRIES = 5

    getter store : Store

    # The client works in its store's namespace (`Store.new(redis, namespace: "acme")`): it has no option of its
    # own, so runs, ids, indexes, schedules and builds of another namespace are never seen.
    #
    # With an `archive`, runs are exported to it before `retire`, `retire_chain` and `prune` delete them, and
    # `archived` / `replay` can read them back (see `Archive`).
    def initialize(@store : Store = Store.new, definitions : DefinitionCache? = nil, @archive : Archive? = nil)
      JoobQPro::Licensing.permit!("workflows")
      @definitions = definitions || DefinitionCache.new(@store)
      @retention_lock = Sync::Mutex.new
      @warned_unarchived = false
    end

    def register(definition : Definition) : Definition
      @definitions.register(definition)
    end

    # Starts a run and returns its id. Starting an existing id is a no-op, so
    # callers can pass their own id to make starts idempotent.
    #
    # `search_attributes` are typed values to find the run by later (see `Workflows.register_attribute`).
    # `schedule` is for the scheduler: the origin recorded in the run's history (and as attributes).
    # `build` pins the run to that registered build's set instead of the workflow's default (see `BuildIds`).
    # A WorkflowStarted event (input, attributes, schedule) over the store's `max_event_bytes` raises
    # `EventTooLarge` before anything is written.
    def start(name : String, input = nil, id : String = UUID.random.to_s, search_attributes = nil,
              schedule : JSON::Any? = nil, now : Int64 = Time.utc.to_unix_ms, build : String? = nil) : String
      try_start(name, input, id, search_attributes, schedule, now, build)[0]
    end

    # Like `start`, and says whether this call created the run (false: it existed already, a no-op).
    def try_start(name : String, input = nil, id : String = UUID.random.to_s, search_attributes = nil,
                  schedule : JSON::Any? = nil, now : Int64 = Time.utc.to_unix_ms, build : String? = nil) : {String, Bool}
      # Starting a run is new work: refused once the license has lapsed (the constructor only needs `permit!`).
      JoobQPro::Licensing.require!("workflows")
      raise ArgumentError.new("invalid workflow id #{id.inspect}") unless Definition.valid_id?(id)

      definition = @definitions.latest(name) || raise KeyError.new("workflow #{name} is not registered")
      attributes = search_attributes.nil? ? {} of String => JSON::Any : visibility.normalize(attribute_hash(search_attributes))
      attributes = attributes.merge({"schedule_id" => schedule["schedule_id"], "scheduled_at" => schedule["scheduled_at"]}) if schedule
      Visibility.apply({} of String => JSON::Any, attributes, [] of String)
      # A run's build is fixed here, once. A definition with its own task queue is not run by Crystal workers of a
      # build: no default build pins it, and asking for one is an error.
      if definition.task_queue && build
        raise BuildError.new("workflow #{name} runs its activities on task queue #{definition.task_queue}; builds do not apply")
      end
      pin = build ? builds.pin_for(build) : (definition.task_queue ? nil : builds.resolve(name))
      payload = JSON.parse(input.to_json)
      visibility.mark(id) unless attributes.empty?
      created = begin
        @store.start(definition, id, payload, now: now, search_attributes: attributes,
          schedule: schedule, build: pin, capped: true)
      rescue ex : EventTooLarge # nothing was written: the mark guards no write
        visibility.reindex(id) || visibility.remove(id) unless attributes.empty?
        raise ex
      end
      if created
        visibility.sync(id, attributes, 1_i64) unless attributes.empty?
      else
        # A retry of a start that already happened: what the caller passed says nothing about the run any more
        # (it may have been upserted since, or superseded), so the indexes are re-derived from its state.
        visibility.reindex(id) unless attributes.empty?
      end
      {id, created}
    end

    def describe(id : String) : State
      @store.load(id).try(&.first) || raise WorkflowNotFound.new(id)
    end

    def history(id : String, after_seq : Int64 = 0, limit : Int32 = 200) : Array(HistoryEvent)
      @store.events(id, after_seq, limit)
    end

    # False when the workflow has already finished.
    # A run that continued as new passes the signal on to its successor, so none is lost.
    def signal(id : String, name : String, payload = nil) : Bool
      MAX_CHAIN.times do
        result = @store.append_blind(id, [HistoryEvent.build(EventType::SignalReceived, name: name, payload: payload)])
        raise WorkflowNotFound.new(id) if result.code.missing?
        return true if result.ok?

        closed = describe(id)
        id = (closed.status.continued_as_new? ? Continuations.ensure_started(@store, @definitions, closed) : nil) || return false
      end
      false
    end

    # `build` (unless the definition has a query of that name) answers where the run is pinned and whether it is waiting for a worker of that build
    # ({pinned, set, build, workers, backlog, waiting}).
    def query(id : String, name : String) : JSON::Any
      state = describe(id)
      definition = @definitions.for(state)
      # a definition's own query named `build` wins over the built-in one
      return builds.status(state) if name == "build" && !definition.try(&.queries.has_key?("build"))

      Query.run(definition, state, name)
    end

    # Stops the workflow immediately; completed steps are not undone. A continue-as-new chain is followed: it is
    # the chain's open run that ends. False only when the whole chain has already closed.
    def terminate(id : String, reason : String = "terminated") : Bool
      change_open_run(id, [HistoryEvent.build(EventType::WorkflowTerminated, reason: reason)], wake: false)
    end

    # Stops scheduling, undoes completed steps that can be undone, then ends cancelled. Follows a
    # continue-as-new chain like `terminate`.
    def cancel(id : String, reason : String = "cancelled") : Bool
      change_open_run(id, [HistoryEvent.build(EventType::WorkflowCancelRequested, reason: reason)])
    end

    # Runs a failed step again (only while the workflow is still open).
    def retry_step(id : String, step_id : String) : Bool
      raise WorkflowNotFound.new(id) unless @store.exists?(id)

      @store.modify(id) do |state, _|
        step = state.step(step_id)
        next if state.closed? || state.compensating || step_id.starts_with?(State::COMPENSATION_PREFIX) || !step.status.failed? || step.kind != "activity"

        Store::Change.new([HistoryEvent.build(EventType::StepRetrying, step_id: step_id, attempt: step.attempt,
          next_attempt: step.attempt + 1, timer_id: "retry:#{step_id}:#{step.attempt + 1}", delay_ms: 0)],
          [Effect::Timer.new("retry:#{step_id}:#{step.attempt + 1}", Time.utc.to_unix_ms)] of Effect::Any)
      end.try(&.ok?) || false
    end

    # Waits for the workflow to finish and returns its output; raises WorkflowFailed
    # for any other ending.
    def result(id : String, timeout : Time::Span = 30.seconds) : JSON::Any
      deadline = Time.instant + timeout
      loop do
        state = describe(id)
        if state.status.continued_as_new? # the answer is the last run's
          following = Continuations.ensure_started(@store, @definitions, state)
          if following && following != id
            id = following
            next
          end
          raise JoobQ::Timeout::TimeoutError.new("workflow #{id} still running after #{timeout}") if Time.instant >= deadline

          sleep POLL
          next
        end
        if state.closed?
          return state.output || JSON::Any.new(nil) if state.status.completed?
          raise WorkflowFailed.new(state.status, state.failure)
        end
        raise JoobQ::Timeout::TimeoutError.new("workflow #{id} still running after #{timeout}") if Time.instant >= deadline

        sleep POLL
      end
    end

    # Newest first.
    def list(status : WorkflowStatus? = nil, offset : Int32 = 0, limit : Int32 = 50) : Array(State)
      @store.ids(status, offset, limit).compact_map { |id| @store.load(id).try(&.first) }
    end

    # Sets (and removes) search attributes on an open run, recorded as one event in its history. Returns false
    # when the run has already finished. Raises AttributeError for an unregistered name, a value of the wrong
    # type, or more than `SearchAttributes::MAX_PER_WORKFLOW` attributes.
    def upsert_search_attributes(id : String, set = nil, remove : Array(String) = [] of String) : Bool
      visibility.upsert(current_run(id), set.nil? ? {} of String => JSON::Any : attribute_hash(set), remove)
    end

    # Runs matching `filter`, newest first, with their state.
    def list(filter : Filter, offset : Int32 = 0, limit : Int32 = 50) : Array(State)
      search(filter, offset, limit).states
    end

    # Like `list`, and says how many matched and whether the scan was cut short.
    def search(filter : Filter, offset : Int32 = 0, limit : Int32 = 50) : Found
      page = visibility.search(filter, offset, limit)
      Found.new(page.ids.compact_map { |id| @store.load(id).try(&.first) }, page.matched, page.truncated)
    end

    def visibility : Visibility
      @visibility ||= Visibility.new(@store)
    end

    # The registry of worker build ids: which build new runs start on, and which runs are pinned to which.
    def builds : BuildIds
      @builds ||= BuildIds.new(@store)
    end

    # `BuildIds#build_ids`: the build sets, the one `workflow` starts new runs on first.
    def build_ids(workflow : String? = nil) : Array(BuildInfo)
      builds.build_ids(workflow)
    end

    # `BuildIds#promote`: new runs of `workflow` start on the build's set.
    def promote_build(workflow : String, build : String) : String
      builds.promote(workflow, build)
    end

    # `BuildIds#retire`.
    def retire_build(build : String, force : Bool = false) : Nil
      builds.retire(build, force)
    end

    # `BuildIds#pinned_counts`: open runs per build set.
    def pinned_counts : Hash(String, Int64)
      builds.pinned_counts
    end

    private def attribute_hash(values) : Hash(String, JSON::Any)
      JSON.parse(values.to_json).as_h? || raise AttributeError.new("search attributes must be an object of name => value")
    end

    # `change` on the run that is open at the end of the chain `id` belongs to (as `current_run`, it starts a
    # successor that a crash left unstarted). A run that continued as new between looking and acting is followed
    # again, `CHAIN_RETRIES` times; a chain that still moves on then raises ConflictError.
    private def change_open_run(id : String, events : Array(HistoryEvent), wake : Bool = true) : Bool
      CHAIN_RETRIES.times do
        run = current_run(id)
        return true if change(run, events, wake)
        return false unless describe(run).status.continued_as_new?

        id = run
      end
      raise ConflictError.new("workflow #{id}: the chain kept continuing; try again")
    end

    private def change(id : String, events : Array(HistoryEvent), wake : Bool = true) : Bool
      result = @store.modify(id) { |state, _| state.closed? ? nil : Store::Change.new(events, wake: wake) }
      raise WorkflowNotFound.new(id) if result.nil? && !@store.exists?(id)

      result.try(&.ok?) || false
    end
  end
end
