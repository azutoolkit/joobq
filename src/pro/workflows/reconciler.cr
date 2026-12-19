module JoobQPro::Workflows
  # Makes time and failures visible to workflows: fires timers, enforces
  # deadlines, and wakes workflows nobody is looking at. Every process may run
  # one; all of its work is idempotent, and claimed items are leased rather than
  # removed, so a crash never loses a timer or deadline.
  class Reconciler
    Log = ::Log.for("workflows.reconciler")

    BATCH             = 100
    SAFETY_SCAN_EVERY =  30
    SAFETY_PAGE       = 500

    def initialize(@store : Store, @definitions : DefinitionCache)
      JoobQPro::Licensing.permit!("workflows")
      @ticks = 0
    end

    # Handles everything due by `now`; returns whether it was busy (a full batch means more may wait).
    def tick(now : Int64 = Time.utc.to_unix_ms) : Bool
      busy = fire_timers(now) | enforce_deadlines(now)
      if (@ticks += 1) % SAFETY_SCAN_EVERY == 0
        wake_forgotten
        Visibility.new(@store).repair
      end
      busy
    end

    private def fire_timers(now : Int64) : Bool
      members = @store.claim_timers(BATCH, now)
      members.each do |member|
        id, timer_id = @store.parse_timer(member)
        @store.modify(id) do |state, _|
          next if state.closed? || state.fired_timers.includes?(timer_id)

          Store::Change.new([HistoryEvent.build(EventType::TimerFired, timer_id: timer_id)])
        end
        @store.drop_timer(member)
      rescue ex
        Log.error &.emit("Timer failed", member: member, error: ex.message)
      end
      members.size == BATCH
    end

    private def enforce_deadlines(now : Int64) : Bool
      members = @store.claim_deadlines(BATCH, now)
      members.each do |member|
        id, step_id, attempt, kind = @store.parse_deadline(member)
        # A deadline that handling re-armed keeps its member name: dropping it would lose it.
        @store.drop_deadline(member) unless expire(id, step_id, attempt, kind, now)
      rescue ex
        Log.error &.emit("Deadline failed", member: member, error: ex.message)
      end
      members.size == BATCH
    end

    # Returns true when the deadline was re-armed for another round.
    private def expire(id : String, step_id : String, attempt : Int32, kind : DeadlineKind, now : Int64) : Bool
      rearmed = false
      unserved : {String, String}? = nil
      @store.modify(id) do |state, _|
        rearmed = false
        unserved = nil
        next if state.closed?
        next time_out(state) if kind.workflow_timeout?
        next scope_timed_out(state, step_id) if kind.scope_timeout?

        step = state.step(step_id)
        next unless step.attempt == attempt

        case kind
        in .schedule_to_start?
          next unless step.status.scheduled?

          rearmed = true
          unserved = unserved_set(state, step_id)
          redispatch(state, step_id, attempt, now, resend: unserved.nil?)
        in .start_to_close?, .heartbeat?       then timed_out(step_id, attempt, kind) if step.status.running?
        in .signal_wait?                       then timed_out(step_id, attempt, kind) if step.status.waiting?
        in .workflow_timeout?, .scope_timeout? then nil
        end
      end
      unserved.try do |set, build|
        Log.warn &.emit("Run is waiting for a worker of its build", workflow: id, step: step_id, build_set: set, build: build)
      end
      rearmed
    end

    # Out of time: unwind like a cancellation (stop scheduling, undo completed steps), then end timed out.
    # A workflow that is already winding down finishes that first; its steps have timeouts of their own.
    private def time_out(state : State) : Store::Change?
      return if state.cancel_requested || state.compensating

      Store::Change.new([HistoryEvent.build(EventType::WorkflowCancelRequested, reason: "workflow timeout", trigger: "timeout")])
    end

    # A scope ran past its limit: cancel it like an operator would (unless the workflow is winding down anyway, or the
    # scope is finished or already being cancelled).
    private def scope_timed_out(state : State, scope_id : String) : Store::Change?
      return if state.cancel_requested || state.compensating
      return unless state.scopes[scope_id]?.try(&.status.running?)

      Store::Change.new([HistoryEvent.build(EventType::ScopeCancelRequested, scope_id: scope_id, reason: "scope timeout", trigger: "timeout")])
    end

    private def timed_out(step_id : String, attempt : Int32, kind : DeadlineKind) : Store::Change
      Store::Change.new([HistoryEvent.build(EventType::StepTimedOut, step_id: step_id, attempt: attempt, kind: kind.wire)])
    end

    # The joobq job may have been lost or never picked up: send it again and keep watching.
    # Duplicates are harmless because only the scheduled attempt may start. A run pinned to a build with no live
    # worker is not sent another copy (its job is waiting in that build's queue; copies would only pile up): the
    # deadline is re-armed, and the next round with a worker alive sends it.
    private def redispatch(state : State, step_id : String, attempt : Int32, now : Int64, resend : Bool = true) : Store::Change?
      definition = @definitions.for(state) || return
      effects = [] of Effect::Any
      if resend
        effects.concat Decider.pending_effects(definition, state).select { |e| e.as?(Effect::Dispatch).try(&.step_id) == step_id }
      end
      effects << Effect::Deadline.new(step_id, attempt, DeadlineKind::ScheduleToStart,
        now + Decider.schedule_to_start_ms(definition, step_id))
      Store::Change.new([] of HistoryEvent, effects, wake: false)
    end

    # {build set, build} when the step's run is pinned to a build none of whose workers is alive (a compensation
    # does not wait for one: it is sent to the shared queue); nil otherwise.
    private def unserved_set(state : State, step_id : String) : {String, String}?
      return if step_id.starts_with?(State::COMPENSATION_PREFIX)
      # its activities wait on the definition's own task queue, not on a build's: resend them like unpinned ones
      return if @definitions.for(state).try(&.task_queue)

      set = state.build_set || return
      return if BuildIds.new(@store).workers(set) > 0

      {set, state.build_id || set}
    rescue ex
      Log.error &.emit("Could not check the workers of a build", workflow: state.workflow_id, error: ex.message)
      nil
    end

    # Safety net: running workflows nobody scheduled for a decision get one. Pages through all of them.
    private def wake_forgotten : Nil
      offset = 0
      loop do
        ids = @store.ids(WorkflowStatus::Running, offset, SAFETY_PAGE)
        ids.each { |id| @store.wake_unless_waiting(id) }
        break if ids.size < SAFETY_PAGE

        offset += SAFETY_PAGE
      end
    end
  end
end
