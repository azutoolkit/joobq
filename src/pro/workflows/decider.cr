require "json"

module JoobQPro::Workflows
  # When a step is checked for lack of progress.
  enum DeadlineKind
    ScheduleToStart # the job was never picked up (lost or backlogged): send it again
    StartToClose    # the activity ran too long
    Heartbeat       # the activity stopped reporting
    SignalWait      # the awaited signal never came
    WorkflowTimeout
    ScopeTimeout # a cancellation scope ran past its `timeout_ms` (step id: the scope id, attempt 0)

    def self.from_wire(text : String) : DeadlineKind
      parse(text.camelcase)
    end

    def wire : String
      to_s.underscore
    end
  end

  # Side effects a decision asks the engine to perform after appending its
  # events. They are plain data, so the decider stays pure and testable.
  module Effect
    # Run an activity (or a compensation) as a joobq job.
    record Dispatch, step_id : String, attempt : Int32, kind : String, activity : String,
      input : JSON::Any, timeout_ms : Int64?, heartbeat_ms : Int64?, task_queue : String? = nil

    # Wake the workflow at `fire_at` (a timer step or a retry delay).
    record Timer, timer_id : String, fire_at : Int64

    # Check the step at `at`; if it has not progressed, fail or re-dispatch it.
    record Deadline, step_id : String, attempt : Int32, kind : DeadlineKind, at : Int64

    # Start a child workflow (idempotent on `child_id`).
    record Child, child_id : String, workflow : String, input : JSON::Any

    # Ask a child workflow to cancel (its step's scope was cancelled); idempotent.
    record CancelChild, child_id : String

    alias Any = Dispatch | Timer | Deadline | Child | CancelChild
  end

  struct Decision
    getter events : Array(HistoryEvent)
    getter effects : Array(Effect::Any)

    def initialize(@events = [] of HistoryEvent, @effects = [] of Effect::Any)
    end

    def empty? : Bool
      events.empty?
    end

    # Events carry the time of the decision, not the wall clock of whoever builds them.
    def stamped(now : Int64) : Decision
      Decision.new(events.map(&.with_ts(now)), effects)
    end
  end

  # Given a definition and the state folded from history, decides what happens
  # next. Pure: the same inputs always produce the same decision.
  module Decider
    DEFAULT_SCHEDULE_TO_START_MS = 300_000_i64
    DEFAULT_START_TO_CLOSE_MS    = 600_000_i64

    # `replaying` is for replay (see replay.cr): a change the history has no version for yet resolves to the old
    # path instead of being recorded, because the history being replayed predates it.
    def self.decide(definition : Definition, state : State, now : Int64, replaying : Bool = false) : Decision
      return Decision.new if state.closed?

      decision = if state.compensating
                   compensate(definition, state, now)
                 elsif state.cancel_requested
                   unwind(definition, state, state.cancel_trigger, state.failure, now, replaying)
                 elsif failed = terminal_failure(definition, state)
                   unwind(definition, state, "failure", failed.error, now, replaying)
                 elsif continue_now?(definition, state)
                   Decision.new([Continuations.event(state, continued_input(definition, state))])
                 else
                   Pass.new(definition, state, now, replaying).run
                 end
      with_updates(definition, state, decision, now).stamped(now)
    end

    # Answers to updates come first; a decision that ends the run also settles the updates still open.
    private def self.with_updates(definition : Definition, state : State, decision : Decision, now : Int64) : Decision
      updates = Updates.decide(definition, state, now)
      closing = decision.events.any? { |e| e.type.workflow_completed? || e.type.workflow_failed? || e.type.workflow_cancelled? || e.type.workflow_timed_out? || e.type.workflow_continued_as_new? }
      abandoned = closing ? Updates.abandon(state, updates.events) : [] of HistoryEvent
      return decision if updates.events.empty? && updates.effects.empty? && abandoned.empty?

      if closing # activities of updates are pointless now; only settle them
        Decision.new(updates.events.reject(&.type.step_scheduled?) + abandoned + decision.events, decision.effects)
      else
        Decision.new(updates.events + decision.events, updates.effects + decision.effects)
      end
    end

    # A run that has outgrown `max_events` moves on when nothing is in flight.
    private def self.continue_now?(definition : Definition, state : State) : Bool
      policy = definition.continue_as_new || return false
      limit = policy.max_events || return false
      state.seq >= limit && more_runs?(policy, state) && Continuations.quiescent?(state)
    end

    def self.more_runs?(policy : ContinuePolicy, state : State) : Bool
      state.parent_id.nil? && (policy.max_runs.nil? || state.run < policy.max_runs.not_nil!) # children report to a parent: they end
    end

    def self.continued_input(definition : Definition, state : State) : JSON::Any
      Expression.resolve(definition.continue_as_new.not_nil!.input, state.context)
    end

    # How long a step may run before it is considered lost. Activities without an
    # explicit timeout get a default, so a crashed worker can never stall a workflow.
    def self.timeouts(definition : Definition, step_id : String) : {Int64, Int64?}
      if (name = Updates.name_of(step_id)) && (handler = definition.updates[name]?)
        return {handler.timeout_ms, nil}
      end
      step = definition.steps.find { |s| s.id == step_id }
      {step.try(&.timeout_ms) || DEFAULT_START_TO_CLOSE_MS, step.try(&.heartbeat_ms)}
    end

    # How long a scheduled job may wait to be picked up before it is sent again.
    def self.schedule_to_start_ms(definition : Definition, step_id : String) : Int64
      definition.steps.find { |s| s.id == step_id }.try(&.schedule_to_start_ms) || DEFAULT_SCHEDULE_TO_START_MS
    end

    # Effects that should already be running for the current state; used to
    # heal a crash between appending an event and performing its effect.
    def self.pending_effects(definition : Definition, state : State) : Array(Effect::Any)
      effects = [] of Effect::Any
      (state.steps.to_a + state.compensations.to_a + state.update_steps.to_a).each do |id, s|
        next unless s.status.scheduled?

        timeout, heartbeat = timeouts(definition, id)
        effects << Effect::Dispatch.new(id, s.attempt, s.kind || "activity", s.activity.not_nil!, s.input, timeout, heartbeat, definition.task_queue)
      end
      state.steps.each do |id, s|
        next unless s.status.running? && s.kind == "child_workflow"

        effects << Effect::Child.new(s.child_id.not_nil!, definition.step(id).workflow.not_nil!, s.input)
      end
      effects
    end

    # ---- failing, cancelling, compensating ---------------------------------

    # The step that fails the workflow. A step of a scope that is being cancelled does not (its failure is moot), and a
    # failure in a shielded scope is only chosen when nothing else failed, so the cause of an unwinding stays the first.
    private def self.terminal_failure(definition : Definition, state : State) : StepState?
      fallback = nil
      definition.steps.each do |step|
        current = state.step(step.id)
        next unless current.status.failed? && !Pass.retryable?(step, current)
        next if Scopes.stopped?(state, step)
        return current unless Scopes.shielded?(definition, step)

        fallback ||= current
      end
      fallback
    end

    private def self.compensable(definition : Definition, state : State) : Array(Step)
      definition.steps
        .select { |s| s.compensate && state.step(s.id).status.completed? }
        .sort_by { |s| -state.step(s.id).completion_seq }
    end

    # Activities already executing may yet complete; workflows must not close under them,
    # or their work could never be undone. Scheduled ones are abandoned: they refuse to
    # start once the workflow is unwinding.
    private def self.in_flight?(state : State) : Bool
      state.steps.values.any? { |s| s.kind == "activity" && s.status.running? }
    end

    private def self.unwind(definition, state, trigger : String, error : JSON::Any?, now : Int64, replaying : Bool = false) : Decision
      if shield = Scopes.shielded(definition, state, now, replaying) # cleanup in non_cancellable scopes goes first
        return shield
      end
      if !compensable(definition, state).empty?
        Decision.new([HistoryEvent.build(EventType::CompensationStarted, trigger: trigger, error: error)])
      elsif in_flight?(state)
        Decision.new # their completion wakes us again
      else
        Decision.new([finish(trigger, error)])
      end
    end

    private def self.finish(trigger : String, error : JSON::Any?, **extra) : HistoryEvent
      case trigger
      when "cancel"  then HistoryEvent.build(EventType::WorkflowCancelled, **extra)
      when "timeout" then HistoryEvent.build(EventType::WorkflowTimedOut, **extra)
      else                HistoryEvent.build(EventType::WorkflowFailed, **extra.merge(error: error))
      end
    end

    # Undoes completed steps one at a time, most recently completed first. Steps that
    # were still running when the workflow failed are undone too once they complete.
    private def self.compensate(definition : Definition, state : State, now : Int64) : Decision
      trigger = state.unwind_trigger || "failure"
      # One compensation at a time, also across a scope that was compensating when the workflow began to unwind.
      return Decision.new if state.compensations.values.any? { |c| c.status.scheduled? || c.status.running? }

      compensable(definition, state).each do |step|
        id = State::COMPENSATION_PREFIX + step.id
        current = state.compensations[id]?

        case current.try(&.status)
        when nil, StepStatus::Pending
          return schedule_compensation(step, id, state, now, definition.task_queue)
        when StepStatus::Failed
          next if Scopes.absorbed?(state, step) # its scope ended compensation_incomplete: already reported there
          return Decision.new([
            HistoryEvent.build(EventType::CompensationFailed, step_id: id),
            finish(trigger, state.failure, compensation_incomplete: true),
          ])
        when StepStatus::Scheduled, StepStatus::Running
          return Decision.new
        end
      end
      in_flight?(state) ? Decision.new : Decision.new([finish(trigger, state.failure, compensated: true)])
    end

    def self.schedule_compensation(step : Step, id : String, state : State, now : Int64, task_queue : String? = nil) : Decision
      compensation = step.compensate.not_nil!
      input = Expression.resolve(compensation.input, state.context)
      event = HistoryEvent.build(EventType::StepScheduled, step_id: id, attempt: 1,
        kind: "compensation", activity: compensation.activity, input: input)
      effects = [
        Effect::Dispatch.new(id, 1, "compensation", compensation.activity, input, DEFAULT_START_TO_CLOSE_MS, nil, task_queue),
        Effect::Deadline.new(id, 1, DeadlineKind::ScheduleToStart, now + DEFAULT_SCHEDULE_TO_START_MS),
      ] of Effect::Any
      Decision.new([event], effects)
    end

    # One pass over the steps of a running workflow: collects what to schedule next.
    struct Pass
      getter events = [] of HistoryEvent
      getter effects = [] of Effect::Any

      def initialize(@definition : Definition, @state : State, @now : Int64, @replaying : Bool = false)
        @opened = Set(String).new # scopes this pass starts (see scopes.cr)
        @context = @state.context
        @signals_taken = Hash(String, Int32).new(0)
        @resolved = {} of String => Int32
      end

      def self.retryable?(step : Step, current : StepState) : Bool
        step.kind.activity? && current.retryable? && step.retry.retry?(current.attempt, current.error_type)
      end

      def run : Decision
        cancel_scopes
        @definition.steps.each { |step| visit(step, @state.step(step.id)) unless frozen?(step) }
        complete_scopes

        if events.empty? && @definition.steps.all? { |s| @state.step(s.id).terminal? } && !scopes_open?
          events << finish
        end
        Decision.new(events, effects)
      end

      # Completing, or moving on to a fresh run when the definition loops (`continue_as_new`).
      private def finish : HistoryEvent
        policy = @definition.continue_as_new
        if policy && Decider.more_runs?(policy, @state) &&
           ((condition = policy.condition).nil? || Expression.truthy?(Expression.resolve(JSON::Any.new(condition), @context)))
          Continuations.event(@state, Expression.resolve(policy.input, @context))
        else
          HistoryEvent.build(EventType::WorkflowCompleted, output: outputs)
        end
      end

      # The run's version of a change (`get_version`): recorded, else the old path when the run already went past the
      # point or is being replayed, else the newest (recorded now, ahead of the step that needed it).
      private def version_of(change_id : String) : Int32
        @resolved[change_id]? || begin
          change = @definition.change(change_id)
          passed = @replaying || @definition.steps.any? { |s| s.gate.try(&.change) == change_id && !@state.step(s.id).status.pending? }
          version, record = Versioning.get_version(@state, change_id, change.min, change.max, passed)
          events << HistoryEvent.build(EventType::VersionMarked, change_id: change_id, version: version) if record
          @resolved[change_id] = version
        end
      end

      private def visit(step : Step, current : StepState) : Nil
        case current.status
        in .pending?    then start(step) if ready?(step)
        in .failed?     then retry(step, current) if Pass.retryable?(step, current)
        in .retry_wait? then reschedule(step, current)
        in .waiting?    then deliver_signal(step, current)
        in .scheduled?, .running?, .completed?, .skipped?, .cancelled?
        end
      end

      private def ready?(step : Step) : Bool
        step.depends_on.all? { |id| dependency_done?(id) }
      end

      private def start(step : Step) : Nil
        if (gate = step.gate) && !gate.allows?(version_of(gate.change))
          events << HistoryEvent.build(EventType::StepSkipped, step_id: step.id, reason: "version")
          return
        end
        if (condition = step.condition) && !Expression.truthy?(Expression.resolve(JSON::Any.new(condition), @context))
          events << HistoryEvent.build(EventType::StepSkipped, step_id: step.id, reason: "condition")
          return
        end
        open_scope(step)

        case step.kind
        in .activity?
          schedule(step, 1)
        in .signal?
          events << HistoryEvent.build(EventType::StepScheduled, step_id: step.id, attempt: 1, kind: "signal", signal: step.signal)
          step.timeout_ms.try { |ms| effects << Effect::Deadline.new(step.id, 1, DeadlineKind::SignalWait, @now + ms) }
        in .timer?
          fire_at = @now + step.duration_ms.not_nil!
          events << HistoryEvent.build(EventType::TimerStarted, step_id: step.id, timer_id: step.id, fire_at: fire_at)
          effects << Effect::Timer.new(step.id, fire_at)
        in .child_workflow?
          child_id = "#{@state.workflow_id}/#{step.id}/1"
          input = Expression.resolve(step.input, @context)
          events << HistoryEvent.build(EventType::ChildWorkflowStarted, step_id: step.id, attempt: 1,
            child_id: child_id, workflow: step.workflow, input: input)
          effects << Effect::Child.new(child_id, step.workflow.not_nil!, input)
        end
      end

      private def schedule(step : Step, attempt : Int32) : Nil
        input = Expression.resolve(step.input, @context)
        timeout, heartbeat = Decider.timeouts(@definition, step.id)
        events << scheduled_event(step, attempt, input)
        effects << Effect::Dispatch.new(step.id, attempt, "activity", step.activity.not_nil!, input, timeout, heartbeat, @definition.task_queue)
        effects << Effect::Deadline.new(step.id, attempt, DeadlineKind::ScheduleToStart,
          @now + Decider.schedule_to_start_ms(@definition, step.id))
      end

      private def retry(step : Step, current : StepState) : Nil
        next_attempt = current.attempt + 1
        delay = step.retry.delay_ms(current.attempt)
        timer_id = "retry:#{step.id}:#{next_attempt}"
        events << HistoryEvent.build(EventType::StepRetrying, step_id: step.id, attempt: current.attempt,
          next_attempt: next_attempt, timer_id: timer_id, delay_ms: delay)
        effects << Effect::Timer.new(timer_id, @now + delay)
      end

      # The retry timer has fired: run the next attempt.
      private def reschedule(step : Step, current : StepState) : Nil
        return unless current.retry_timer.try { |id| @state.fired_timers.includes?(id) }

        schedule(step, current.attempt + 1)
      end

      # A signal step completes with the oldest unconsumed payload of its signal;
      # several steps waiting on one name each take a different payload.
      private def deliver_signal(step : Step, current : StepState) : Nil
        name = current.signal.not_nil!
        payload = @state.signals[name]?.try(&.[@signals_taken[name]]?)
        return unless payload

        @signals_taken[name] += 1
        events << HistoryEvent.build(EventType::StepCompleted, step_id: step.id, attempt: current.attempt, output: payload)
      end

      private def outputs : Hash(String, JSON::Any)
        @definition.steps.each_with_object({} of String => JSON::Any) do |step, result|
          current = @state.step(step.id)
          result[step.id] = current.output if current.status.completed?
        end
      end
    end
  end
end
