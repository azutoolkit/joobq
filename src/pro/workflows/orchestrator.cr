module JoobQPro::Workflows
  # Turns "this workflow needs a decision" into appended events. Many
  # orchestrators may run at once (in any process). A short lease keeps them from
  # duplicating work; correctness never depends on it, because every append is
  # conditional on the history it was decided from.
  class Orchestrator
    Log = ::Log.for("workflows.orchestrator")

    MAX_PASSES          = 50
    MAX_DECIDE_FAILURES =  5

    def initialize(@store : Store, @definitions : DefinitionCache, @owner : String = UUID.random.to_s)
      JoobQPro::Licensing.permit!("workflows")
      @children = ChildCoordinator.new(@store, @definitions)
      @failing = Set(String).new # workflows with a failure on record; guards the cheap clear
      @failing_lock = Sync::Mutex.new
    end

    # Decides every workflow that is due; returns how many it handled.
    def tick(limit : Int32 = 10) : Int32
      ids = @store.claim_ready(limit)
      ids.each { |id| process(id) }
      ids.size
    end

    def process(id : String) : Nil
      return unless @store.acquire(id, @owner)

      begin
        decide_until_quiet(id)
        @store.clear_decide_failures(id) if @failing_lock.synchronize { @failing.delete(id) }
      ensure
        @store.release(id, @owner)
      end
    rescue ex
      Log.error &.emit("Could not decide workflow", workflow: id, error: ex.message)
      count_failure(id, ex)
    end

    # Only failures that will repeat count towards quarantine: a Redis hiccup or a
    # write race says nothing about the workflow itself.
    private def count_failure(id : String, error : Exception) : Nil
      return if error.is_a?(Redis::Error) || error.is_a?(ConflictError)

      @failing_lock.synchronize { @failing << id }
      quarantine(id, error) if @store.note_decide_failure(id) >= MAX_DECIDE_FAILURES
    rescue ex
      Log.error &.emit("Could not record decide failure", workflow: id, error: ex.message)
    end

    private def decide_until_quiet(id : String) : Nil
      MAX_PASSES.times do
        mark = @store.wake_mark(id)
        started = Time.instant
        state, seq = @store.load(id) || return @store.drop_ready(id)
        if state.closed?
          Continuations.ensure_started(@store, @definitions, state) if state.status.continued_as_new?
          @children.notify(state)
          @children.stop(state)
          return @store.settle(id, seq, mark)
        end

        definition = @definitions.for(state) || raise "unknown definition #{state.name}:#{state.def_hash}"
        @children.stop(state, definition.steps.select { |step| Scopes.shielded?(definition, step) }.map(&.id).to_set) if state.cancel_requested
        @children.stop_cancelled(state)
        @children.heal(state, Decider.pending_effects(definition, state))
        decision = Decider.decide(definition, state, Time.utc.to_unix_ms)
        return @store.settle(id, seq, mark) if decision.empty? # nothing committed: not a decision pass

        change = Store::Change.new(decision.events, decision.effects)
        result = begin
          @store.commit(id, state, seq, change)
        rescue ex : EventTooLarge # a step input outgrew the limit: that step fails, the decision is kept
          change = @store.fail_oversized_steps(change, seq) || raise ex
          @store.commit(id, state, seq, change)
        end
        Prometheus::DECISION_SECONDS.observe(Time.instant - started)
        case result.code
        in .ok?
          retries = decision.events.count(&.type.step_retrying?)
          Prometheus::ACTIVITY_RETRIES.inc(retries.to_i64) if retries > 0
          @children.start(id, change.effects)
        in .seq_conflict?, .closed? then next # closed: ended while we decided; the next pass stops what it left behind
        in .missing?, .exists?      then return
        in .capped?                 then return # the store failed the run; nothing was committed to start
        end
      end
      @store.wake(id) # still busy after MAX_PASSES: come back later
    end

    # A workflow that cannot be decided (a bug, a missing definition) would otherwise
    # be retried forever; after repeated failures it is failed so operators can see it.
    private def quarantine(id : String, error : Exception) : Nil
      failure = {type: "engine_error", message: error.message || error.class.name, retryable: false}
      @store.modify(id) do |state, _|
        next if state.closed?

        Store::Change.new([HistoryEvent.build(EventType::WorkflowFailed, error: failure)], wake: false)
      end
    end
  end
end
