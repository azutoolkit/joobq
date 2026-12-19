module JoobQPro::Workflows
  # How a workflow and its children affect each other: the parent starts them, learns how they ended, and
  # stops the ones it no longer wants. Every operation is idempotent, so a crashed pass can simply run again.
  class ChildCoordinator
    def initialize(@store : Store, @definitions : DefinitionCache)
      @stopped = Set(String).new # children already asked to stop because their step's scope was cancelled
      @stopped_lock = Sync::Mutex.new
    end

    def start(parent_id : String, effects : Array(Effect::Any)) : Nil
      effects.select(Effect::Child).each { |child| start_one(parent_id, child) }
      effects.select(Effect::CancelChild).each { |cancel| stop_one(cancel.child_id, hard: false) }
    end

    # Heals a crash between appending a child's start and creating it, or between its ending and the parent hearing.
    def heal(parent : State, pending : Array(Effect::Any)) : Nil
      pending.select(Effect::Child).each do |child|
        existing = @store.load(child.child_id)
        if existing.nil?
          start_one(parent.workflow_id, child)
        elsif existing[0].closed?
          notify(existing[0])
        end
      end
    end

    # A child that has ended tells its parent how, once. An outcome over the parent store's `max_event_bytes`
    # (a child's closing event is exempt, the parent's copy is not) fails the parent's step with `EventTooLarge`.
    def notify(child : State) : Nil
      tell(child, status: child.status.to_s.underscore, output: child.output)
    rescue ex : EventTooLarge
      tell(child, status: child.status.to_s.underscore, error: {type: ex.class.name, message: ex.message, retryable: false})
    end

    private def tell(child : State, **data) : Nil
      parent_id = child.parent_id || return
      step_id = child.workflow_id.split('/')[-2]
      @store.modify(parent_id) do |parent, _|
        step = parent.step(step_id)
        next unless step.status.running? && step.child_id == child.workflow_id

        Store::Change.new([HistoryEvent.build(EventType::ChildWorkflowCompleted, **{step_id: step_id}.merge(data))])
      end
    end

    # Children are not left running for a parent that no longer wants them: a terminated parent gives
    # no chance to clean up, while one that is cancelled, timed out or has ended lets them undo their own work.
    #
    # `shielded` are the ids of steps in non_cancellable scopes: while the parent is open their children are left alone, so
    # the cleanup they do can finish.
    def stop(parent : State, shielded : Set(String) = Set(String).new) : Nil
      parent.steps.each do |id, step|
        next unless step.kind == "child_workflow" && step.status.running?
        next if !parent.closed? && shielded.includes?(id)

        stop_one(step.child_id.not_nil!, hard: parent.status.terminated?)
      end
    end

    # Children of steps whose scope was cancelled: heals a crash between recording that and asking them to stop.
    # Once per child per process (another process repeats it at most once).
    def stop_cancelled(parent : State) : Nil
      parent.steps.each_value do |step|
        next unless step.kind == "child_workflow" && step.status.cancelled?

        child_id = step.child_id || next
        next if @stopped_lock.synchronize { @stopped.includes?(child_id) }

        stop_one(child_id, hard: false)
        @stopped_lock.synchronize do # remembered only once it worked: a failure is tried again on the next pass
          @stopped.clear if @stopped.size >= 10_000
          @stopped << child_id
        end
      end
    end

    private def start_one(parent_id : String, child : Effect::Child) : Nil
      definition = @definitions.latest(child.workflow) || raise "unknown child workflow #{child.workflow}"

      # A child runs on the build its parent is pinned to.
      pin = @store.load(parent_id).try { |parent, _| BuildPin.of(parent) }
      @store.start(definition, child.child_id, child.input, parent_id, build: pin)
    end

    private def stop_one(child_id : String, hard : Bool) : Nil
      @store.modify(child_id) do |state, _|
        next if state.closed? || (!hard && state.cancel_requested)

        event = hard ? HistoryEvent.build(EventType::WorkflowTerminated, reason: "parent terminated") : HistoryEvent.build(EventType::WorkflowCancelRequested, reason: "parent ended")
        Store::Change.new([event])
      end
    end
  end
end
