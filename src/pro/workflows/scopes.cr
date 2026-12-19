require "json"

module JoobQPro::Workflows
  # Raised for an unknown scope id, or an attempt to cancel a `non_cancellable` scope.
  class ScopeError < Exception
    include JoobQPro::Coded
    joobq_pro_error_code "JQ-740"
  end

  # Cancellation scopes: a group of steps (`Step#scope`, declared in `Definition#scopes`) that is cancelled as a unit
  # while the rest of the workflow goes on.
  #
  # **Cancelling a scope** (`Client#cancel_scope`, or the scope's own `timeout_ms`) appends `ScopeCancelRequested`. The
  # decider then, in this order and one step of it per decision:
  #
  # 1. stops what has not started: pending, scheduled, retrying and signal-waiting steps and running timers and child
  #    workflows are marked `StepCancelled` (a child is asked to cancel, see `Effect::CancelChild`); a failure of a step of
  #    the scope no longer fails the workflow;
  # 2. waits for activities of the scope that are already executing (the same rule as a cancelled workflow: their work
  #    must be undoable; `ActivityContext#cancel_requested?` tells them to stop early);
  # 3. compensates the scope's completed steps that have a `compensate`, newest first, one at a time (the saga rules of a
  #    cancelled workflow; a compensation that fails ends the scope `compensation_incomplete`);
  # 4. appends `ScopeCancelled`. Steps that depend on the scope's steps wait for that moment, then go on: a
  #    cancelled step counts as finished (its output is null, its status reads `cancelled`).
  #
  # A scope that has not started yet can be cancelled too: its steps are cancelled without running.
  #
  # **Shielded scopes** (`Scope#non_cancellable`) hold cleanup that must happen. When the workflow is cancelled, times out
  # or fails, its steps that have not run are still scheduled (once the activities of the workflow that are still executing
  # have stopped, and the shielded steps they depend on are finished; other dependencies are abandoned and do not hold them
  # back) and finish before the completed steps are compensated. A failed shielded step does not change how the run ends.
  module Scopes
    # Whether `step` belongs to a scope that is being cancelled or was cancelled.
    def self.stopped?(state : State, step : Step) : Bool
      id = step.scope || return false
      state.scopes[id]?.try(&.cancelled_or_cancelling?) || false
    end

    # Whether `step` is in a `non_cancellable` scope.
    def self.shielded?(definition : Definition, step : Step) : Bool
      id = step.scope || return false
      definition.scopes.find { |scope| scope.id == id }.try(&.non_cancellable) || false
    end

    # The decision that runs the cleanup of shielded scopes while the workflow unwinds; nil when there is none left
    # (nothing shielded, or all of it finished), so the unwinding goes on to compensation. An empty decision means
    # shielded work is still in flight.
    def self.shielded(definition : Definition, state : State, now : Int64, replaying : Bool = false) : Decision?
      steps = definition.steps.select { |step| shielded?(definition, step) }
      return if steps.empty?

      Decider::Pass.new(definition, state, now, replaying).run_shielded(steps)
    end

    # The failed compensation that ended its step's scope (only that one; older steps of the scope that the scope never got
    # to are the workflow saga's): the scope took the failure
    # (`compensation_incomplete`), so a later unwinding of the workflow does not abort on it.
    def self.absorbed?(state : State, step : Step) : Bool
      id = step.scope || return false
      state.scopes[id]?.try(&.failed_compensation) == State::COMPENSATION_PREFIX + step.id
    end
  end

  module Decider
    struct Pass
      # Steps of a scope being cancelled are left to `cancel_scopes`.
      private def frozen?(step : Step) : Bool
        Scopes.stopped?(@state, step)
      end

      # A dependency is done when it finished, and, if it belongs to a scope that is being cancelled, once that scope
      # has finished compensating.
      private def dependency_done?(id : String) : Bool
        return false unless @state.step(id).terminal?

        scope = @definition.step(id).scope || return true
        !@state.scopes[scope]?.try(&.status.cancelling?)
      end

      private def scopes_open? : Bool
        @state.scopes.each_value.any?(&.status.cancelling?)
      end

      private def scheduled_event(step : Step, attempt : Int32, input : JSON::Any) : HistoryEvent
        if scope = step.scope
          HistoryEvent.build(EventType::StepScheduled, step_id: step.id, attempt: attempt, kind: "activity",
            activity: step.activity, input: input, scope: scope, shielded: Scopes.shielded?(@definition, step))
        else
          HistoryEvent.build(EventType::StepScheduled, step_id: step.id, attempt: attempt, kind: "activity",
            activity: step.activity, input: input)
        end
      end

      # The scope of `step` starts with its first step that really runs (a step skipped by a condition or a gate does not
      # start it); its time limit counts from there.
      private def open_scope(step : Step) : Nil
        id = step.scope || return
        return if @state.scopes.has_key?(id) || @opened.includes?(id)

        @opened << id
        events << HistoryEvent.build(EventType::ScopeStarted, scope_id: id)
        @definition.scope(id).timeout_ms.try { |ms| effects << Effect::Deadline.new(id, 0, DeadlineKind::ScopeTimeout, @now + ms) }
      end

      # Scopes whose steps all finished are closed.
      private def complete_scopes : Nil
        @state.scopes.each do |id, scope|
          next unless scope.status.running? && scope.started_at

          members = @definition.steps.select { |step| step.scope == id }
          events << HistoryEvent.build(EventType::ScopeCompleted, scope_id: id) if members.all? { |step| @state.step(step.id).terminal? }
        end
      end

      private def cancel_scopes : Nil
        @state.scopes.each do |id, scope|
          cancel_scope(id) if scope.status.cancelling?
        end
      end

      # One round of cancelling scope `id` (see `Scopes`): stop, wait, compensate, close.
      private def cancel_scope(id : String) : Nil
        members = @definition.steps.select { |step| step.scope == id }
        executing = false
        changed = false
        members.each do |step|
          current = @state.step(step.id)
          case current.status
          in .pending?, .scheduled?, .retry_wait?, .waiting?, .failed?
            events << cancelled(step, current, id)
            changed = true
          in .running?
            if current.kind == "activity"
              executing = true
            else # a timer or a child workflow: nothing to undo
              events << cancelled(step, current, id)
              effects << Effect::CancelChild.new(current.child_id.not_nil!) if current.kind == "child_workflow"
              changed = true
            end
          in .completed?, .skipped?, .cancelled?
          end
        end
        return if executing || changed # their completion (or the next decision) moves the scope on

        compensate_scope(id, members)
      end

      private def cancelled(step : Step, current : StepState, scope_id : String) : HistoryEvent
        HistoryEvent.build(EventType::StepCancelled, step_id: step.id, attempt: current.attempt > 0 ? current.attempt : nil,
          scope_id: scope_id, reason: "scope_cancelled")
      end

      private def compensate_scope(id : String, members : Array(Step)) : Nil
        compensable = members.select { |step| step.compensate && @state.step(step.id).status.completed? }
          .sort_by { |step| -@state.step(step.id).completion_seq }
        compensable.each do |step|
          compensation_id = State::COMPENSATION_PREFIX + step.id
          case @state.compensations[compensation_id]?.try(&.status)
          when nil, StepStatus::Pending
            decision = Decider.schedule_compensation(step, compensation_id, @state, @now, @definition.task_queue)
            events.concat(decision.events)
            effects.concat(decision.effects)
            return
          when StepStatus::Failed
            events << HistoryEvent.build(EventType::ScopeCancelled, scope_id: id, compensated: true, compensation_incomplete: true,
              failed_compensation: compensation_id)
            return
          when StepStatus::Scheduled, StepStatus::Running
            return
          end
        end
        events << HistoryEvent.build(EventType::ScopeCancelled, scope_id: id, compensated: !compensable.empty?, compensation_incomplete: false)
      end

      # One round of the cleanup of shielded scopes (see `Scopes`); nil when none is left.
      def run_shielded(steps : Array(Step)) : Decision?
        waiting = false
        executing = executing_outside?
        steps.each do |step|
          current = @state.step(step.id)
          case current.status
          in .pending?
            if !executing && step.depends_on.none? { |id| blocked_by?(id) }
              start(step)
            else
              waiting = true
            end
          in .failed?
            if Pass.retryable?(step, current)
              retry(step, current)
              waiting = true
            end
          in .retry_wait?
            reschedule(step, current)
            waiting = true
          in .waiting?
            deliver_signal(step, current)
            waiting = true
          in .scheduled?, .running?
            waiting = true
          in .completed?, .skipped?, .cancelled?
          end
        end
        return if events.empty? && !waiting

        Decision.new(events, effects)
      end

      # Cleanup starts once the work it follows has stopped: an activity of the unwinding workflow that is still
      # executing holds every pending shielded step back.
      private def executing_outside? : Bool
        @definition.steps.any? do |step|
          current = @state.step(step.id)
          current.status.running? && current.kind == "activity" && !Scopes.shielded?(@definition, step)
        end
      end

      # A shielded dependency must be finished (or have failed for good); anything else a step depends on while
      # unwinding (pending, scheduled, retrying, waiting) is abandoned and does not hold it back.
      private def blocked_by?(id : String) : Bool
        dependency = @definition.step(id)
        current = @state.step(id)
        return false if current.terminal? || !Scopes.shielded?(@definition, dependency)

        !(current.status.failed? && !Pass.retryable?(dependency, current))
      end
    end
  end

  class Client
    # Cancels the scope `scope_id` of workflow `id` (the open run of its continue-as-new chain) while the rest of the
    # workflow goes on: see `Scopes` for what that does. Returns false when there is nothing to cancel: the workflow is
    # closed or already being cancelled, or the scope is already finished or being cancelled. Raises `ScopeError` for a
    # scope the workflow's definition does not have, or one that is `non_cancellable`, and `WorkflowNotFound` for an
    # unknown id.
    def cancel_scope(id : String, scope_id : String, reason : String = "scope cancelled") : Bool
      CHAIN_RETRIES.times do
        run = current_run(id)
        result = @store.modify(run) do |state, _|
          definition = @definitions.for(state) || raise "unknown definition #{state.name}:#{state.def_hash}"
          scope = definition.scopes.find { |candidate| candidate.id == scope_id } ||
                  raise ScopeError.new("workflow #{state.name} has no scope #{scope_id}")
          raise ScopeError.new("scope #{scope_id} is non_cancellable") if scope.non_cancellable
          next if state.closed? || state.cancel_requested || state.compensating
          current = state.scopes[scope_id]?
          next if current && !current.status.running? # already finished or being cancelled

          Store::Change.new([HistoryEvent.build(EventType::ScopeCancelRequested, scope_id: scope_id, reason: reason, trigger: "cancel")])
        end
        raise WorkflowNotFound.new(run) if result.nil? && !@store.exists?(run)
        return true if result.try(&.ok?)
        return false unless describe(run).status.continued_as_new?

        id = run # the chain moved on under us: follow it
      end
      raise ConflictError.new("workflow #{id}: the chain kept continuing; try again")
    end
  end
end
