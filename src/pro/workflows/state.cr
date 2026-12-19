require "json"

module JoobQPro::Workflows
  enum StepStatus
    Pending
    Scheduled
    Running
    Waiting   # a signal step waiting for its signal
    RetryWait # failed, waiting for its retry timer
    Completed
    Failed
    Skipped
    Cancelled # its cancellation scope was cancelled before it finished (see `Scope`)
  end

  enum WorkflowStatus
    Pending
    Running
    Completed
    Failed
    Terminated
    Cancelled
    TimedOut
    ContinuedAsNew # closed by moving on to a fresh run (see `State#continued_to`)
  end

  # Everything known about one step (or one compensation) of a workflow run.
  class StepState
    include JSON::Serializable

    property status = StepStatus::Pending
    property attempt = 0
    property kind : String?
    property activity : String?
    property signal : String?
    property child_id : String?
    property input : JSON::Any = JSON::Any.new(nil)
    property output : JSON::Any = JSON::Any.new(nil)
    property error : JSON::Any?
    property retry_timer : String?
    property scheduled_at : Int64? # the ts of the attempt's StepScheduled
    property started_at : Int64?
    property closed_at : Int64?
    property heartbeat_at : Int64?
    property completion_seq = 0_i64
    property scope : String?  # the cancellation scope the attempt was scheduled in
    property shielded = false # ... and whether that scope is non_cancellable

    def initialize
    end

    def terminal? : Bool
      status.completed? || status.skipped? || status.cancelled?
    end

    def error_type : String?
      error.try(&.["type"]?).try(&.as_s?)
    end

    # Failures are retryable unless the error says otherwise.
    def retryable? : Bool
      error.try(&.["retryable"]?).try(&.as_bool?) != false
    end
  end

  enum ScopeStatus
    Running    # started, its steps are going
    Completed  # every step finished
    Cancelling # cancellation requested: steps are being stopped and completed ones compensated
    Cancelled  # cancelled for good
  end

  # Everything known about one cancellation scope of a run (created when it starts or when its cancel is requested).
  class ScopeState
    include JSON::Serializable

    property status = ScopeStatus::Running
    property started_at : Int64?
    property closed_at : Int64?
    property cancel_reason : String?
    property cancel_trigger = "cancel" # "cancel" (an operator) or "timeout" (the scope's own limit)
    property compensation_incomplete = false
    property failed_compensation : String? # the compensation step ("compensate:<id>") whose failure ended the scope

    def initialize
    end

    def cancelled_or_cancelling? : Bool
      status.cancelling? || status.cancelled?
    end
  end

  # The state of a workflow run: a pure fold of its history. Nothing here is
  # stored authoritatively; replaying the events always reproduces it.
  class State
    include JSON::Serializable

    COMPENSATION_PREFIX = "compensate:"
    UPDATE_PREFIX       = "update:"

    property workflow_id = ""
    property name = ""
    property def_hash = ""
    property parent_id : String?
    property status = WorkflowStatus::Pending
    property input : JSON::Any = JSON::Any.new(nil)
    property output : JSON::Any?
    property failure : JSON::Any?
    property steps = {} of String => StepState
    property compensations = {} of String => StepState
    property update_steps = {} of String => StepState # activities run for updates ("update:<name>:<id>")
    property updates = {} of String => UpdateState
    property scopes = {} of String => ScopeState # cancellation scopes that started or were asked to cancel
    property versions = {} of String => Int32    # change id => version recorded by VersionMarked
    property root_id = ""                        # id of the first run of a continue-as-new chain (this run's, if none)
    property run = 1
    property continued_from : String?
    property continued_to : String?
    property continuation : JSON::Any? # data of the WorkflowContinuedAsNew event: input and carried signals
    # Outcomes of the previous runs' updates (a continue-as-new chain carries the most recent ones), so a reused
    # update id is answered, not applied again. Not part of `updates`: they do not show in `${updates.<name>}`.
    property carried_updates = {} of String => UpdateState
    property signals = {} of String => Array(JSON::Any)
    property fired_timers = Set(String).new
    property cancel_requested = false
    property cancel_trigger = "cancel" # what asked the workflow to stop: "cancel" (an operator) or "timeout"
    property compensating = false
    property compensation_incomplete = false
    property unwind_trigger : String?
    property seq = 0_i64
    property started_at : Int64?
    property closed_at : Int64?
    # Typed, searchable values attached to the run (see SearchAttributes); folded from WorkflowStarted and
    # SearchAttributesUpserted events.
    property search_attributes = {} of String => JSON::Any
    # Set when a schedule (or a manual trigger or backfill of one) started this run: {schedule_id, scheduled_at, trigger}.
    property schedule : JSON::Any?
    # The build set (and the build that was current then) whose workers may run this run's activities; nil =
    # not pinned, any build. Folded from WorkflowStarted and BuildPinned events.
    property build_set : String?
    property build_id : String?

    def initialize
    end

    def self.fold(events : Enumerable(HistoryEvent)) : State
      events.reduce(new) { |state, event| state.apply(event) }
    end

    # Reading a step never changes the state: an unknown id yields a detached Pending step.
    def step(id : String) : StepState
      steps_for(id)[id]? || StepState.new
    end

    # The step as recorded in this state, created on first use (only `apply` writes).
    def step!(id : String) : StepState
      steps_for(id)[id] ||= StepState.new
    end

    private def steps_for(id : String) : Hash(String, StepState)
      if id.starts_with?(COMPENSATION_PREFIX)
        compensations
      elsif id.starts_with?(UPDATE_PREFIX)
        update_steps
      else
        steps
      end
    end

    def closed? : Bool
      !(status.pending? || status.running?)
    end

    # Values `${...}` expressions can read.
    def context : JSON::Any
      steps_view = steps.transform_values do |s|
        {"status" => JSON::Any.new(s.status.to_s.underscore), "attempt" => JSON::Any.new(s.attempt.to_i64),
         "output" => s.output, "error" => s.error || JSON::Any.new(nil)}
      end
      latest = {} of String => UpdateState # the latest completed update of each name (by completion, then acceptance)
      updates.each_value do |u|
        next unless u.status.completed?

        current = latest[u.name]?
        latest[u.name] = u if current.nil? || (u.closed_at || 0_i64) >= (current.closed_at || 0_i64)
      end
      updates_view = latest.transform_values(&.result)
      JSON.parse({"input" => input, "steps" => steps_view, "signals" => signals, "updates" => updates_view}.to_json)
    end

    def apply(event : HistoryEvent) : self
      @seq = event.seq
      data = event.data.as_h? || {} of String => JSON::Any

      case event.type
      in .workflow_started?
        @workflow_id = data["workflow_id"]?.try(&.as_s?) || @workflow_id
        @name = data["name"].as_s
        @def_hash = data["def_hash"].as_s
        @parent_id = data["parent_id"]?.try(&.as_s?)
        @input = data["input"]? || JSON::Any.new(nil)
        @status = WorkflowStatus::Running
        @started_at = event.ts
        data["search_attributes"]?.try(&.as_h?).try { |attributes| @search_attributes = attributes.dup }
        @schedule = data["schedule"]?.try { |origin| origin.raw.nil? ? nil : origin }
        @root_id = data["root_id"]?.try(&.as_s?).try { |root| root.empty? ? nil : root } || @workflow_id
        data["carried_updates"]?.try(&.as_a?).try do |carried|
          carried.each { |entry| UpdateState.carried(entry.as_h).try { |update| @carried_updates[update.id] = update } }
        end
        @run = data["run"]?.try(&.as_i?) || 1
        @continued_from = data["continued_from"]?.try(&.as_s?)
        @build_set = data["build_set"]?.try(&.as_s?)
        @build_id = data["build_id"]?.try(&.as_s?)
      in .build_pinned?
        @build_set = data["build_set"]?.try(&.as_s?)
        @build_id = data["build_id"]?.try(&.as_s?)
      in .search_attributes_upserted?
        data["remove"]?.try(&.as_a?).try { |names| names.each { |name| @search_attributes.delete(name.as_s) } } # as Visibility.apply: remove, then set
        data["set"]?.try(&.as_h?).try { |values| values.each { |name, value| @search_attributes[name] = value } }
      in .step_scheduled?
        scheduled(step!(event.step_id.not_nil!), event, data)
      in .step_started?
        step!(event.step_id.not_nil!).tap { |s| s.status = StepStatus::Running; s.started_at = event.ts }
      in .step_heartbeat?
        step!(event.step_id.not_nil!).heartbeat_at = event.ts
      in .step_completed?
        completed(event.step_id.not_nil!, event, data["output"]?)
      in .step_failed?
        step = step!(event.step_id.not_nil!)
        if original = data[EventTooLarge::IN_PLACE_OF]?.try(&.as_h?) # it replaced the scheduling of this attempt
          scheduled(step, event, original)
          failed(step, event, JSON::Any.new(data.reject(EventTooLarge::IN_PLACE_OF)))
        else
          failed(step, event, event.data)
        end
      in .step_timed_out?
        error = JSON.parse({type: "timeout", message: data["kind"]?.try(&.as_s?) || "deadline", retryable: true}.to_json)
        failed(step!(event.step_id.not_nil!), event, error)
      in .step_retrying?
        step!(event.step_id.not_nil!).tap { |s| s.status = StepStatus::RetryWait; s.retry_timer = data["timer_id"].as_s }
      in .step_skipped?
        step!(event.step_id.not_nil!).tap { |s| s.status = StepStatus::Skipped; s.closed_at = event.ts }
      in .timer_started?
        step!(event.step_id.not_nil!).tap { |s| s.status = StepStatus::Running; s.kind = "timer"; s.attempt = 1 }
      in .timer_fired?
        timer_fired(data["timer_id"].as_s, event)
      in .signal_received?
        (@signals[data["name"].as_s] ||= [] of JSON::Any) << (data["payload"]? || JSON::Any.new(nil))
      in .child_workflow_started?
        child_started(step!(event.step_id.not_nil!), event, data)
      in .child_workflow_completed?
        child_completed(step!(event.step_id.not_nil!), event, data)
      in .compensation_started?
        @compensating = true
        @unwind_trigger = data["trigger"].as_s
        @failure = data["error"]?
      in .compensation_failed?
        @compensation_incomplete = true
      in .version_marked?
        @versions[data["change_id"].as_s] = data["version"].as_i
      in .definition_changed?
        @def_hash = data["def_hash"].as_s
      in .workflow_continued_as_new?
        close(WorkflowStatus::ContinuedAsNew, event)
        @continued_to = data["new_run_id"].as_s
        @continuation = event.data
      in .update_accepted?
        @updates[data["update_id"].as_s] = UpdateState.accepted(data, event)
      in .update_rejected?
        @updates[data["update_id"].as_s] = UpdateState.rejected(data, event)
      in .update_completed?
        @updates[data["update_id"].as_s]?.try(&.complete(data, event))
      in .scope_started?
        (@scopes[data["scope_id"].as_s] ||= ScopeState.new).tap { |scope| scope.started_at = event.ts }
      in .scope_completed?
        (@scopes[data["scope_id"].as_s] ||= ScopeState.new).tap { |scope| scope.status = ScopeStatus::Completed; scope.closed_at = event.ts }
      in .scope_cancel_requested?
        scope = (@scopes[data["scope_id"].as_s] ||= ScopeState.new)
        if scope.status.running? # the first request decides; a finished scope has nothing left to cancel
          scope.status = ScopeStatus::Cancelling
          scope.cancel_reason = data["reason"]?.try(&.as_s?)
          scope.cancel_trigger = data["trigger"]?.try(&.as_s?) || "cancel"
        end
      in .scope_cancelled?
        (@scopes[data["scope_id"].as_s] ||= ScopeState.new).tap do |scope|
          scope.status = ScopeStatus::Cancelled
          scope.closed_at = event.ts
          scope.compensation_incomplete = data["compensation_incomplete"]?.try(&.as_bool?) || false
          scope.failed_compensation = data["failed_compensation"]?.try(&.as_s?)
        end
      in .step_cancelled?
        step!(event.step_id.not_nil!).tap { |s| s.status = StepStatus::Cancelled; s.closed_at = event.ts }
      in .workflow_cancel_requested?
        @cancel_trigger = data["trigger"]?.try(&.as_s?) || @cancel_trigger unless @cancel_requested # the first request decides how it ends
        @cancel_requested = true
      in .workflow_completed?
        close(WorkflowStatus::Completed, event)
        @output = data["output"]?
      in .workflow_failed?
        close(WorkflowStatus::Failed, event)
        @failure = data["error"]? || @failure
      in .workflow_terminated?
        close(WorkflowStatus::Terminated, event)
      in .workflow_cancelled?
        close(WorkflowStatus::Cancelled, event)
      in .workflow_timed_out?
        close(WorkflowStatus::TimedOut, event)
      end
      self
    end

    private def close(status : WorkflowStatus, event : HistoryEvent) : Nil
      @status = status
      @closed_at = event.ts
      # A scope still being cancelled when the run ends is over with it.
      @scopes.each_value { |scope| (scope.status = ScopeStatus::Cancelled; scope.closed_at = event.ts) if scope.status.cancelling? }
      # Whatever ends the run (an operator's terminate or continue-as-new included) settles its open updates.
      @updates.each_value { |update| update.fail_closed(event.ts) if update.status.accepted? }
    end

    private def scheduled(step : StepState, event : HistoryEvent, data : Hash(String, JSON::Any)) : Nil
      step.attempt = event.attempt || 1
      step.scheduled_at = event.ts
      step.kind = data["kind"]?.try(&.as_s?)
      step.activity = data["activity"]?.try(&.as_s?)
      step.signal = data["signal"]?.try(&.as_s?)
      step.scope = data["scope"]?.try(&.as_s?)
      step.shielded = data["shielded"]?.try(&.as_bool?) || false
      step.input = data["input"]? || JSON::Any.new(nil)
      step.error = nil
      step.status = step.kind == "signal" ? StepStatus::Waiting : StepStatus::Scheduled
    end

    private def completed(id : String, event : HistoryEvent, output : JSON::Any?) : Nil
      step = step!(id)
      step.status = StepStatus::Completed
      step.output = output || JSON::Any.new(nil)
      step.closed_at = event.ts
      step.completion_seq = event.seq
      # A signal step consumes the payload it was completed with.
      step.signal.try { |name| @signals[name]?.try(&.shift?) }
    end

    private def failed(step : StepState, event : HistoryEvent, error : JSON::Any) : Nil
      step.status = StepStatus::Failed
      step.error = error
      step.closed_at = event.ts
    end

    private def timer_fired(timer_id : String, event : HistoryEvent) : Nil
      @fired_timers << timer_id
      return unless (step = @steps[timer_id]?) && step.kind == "timer" && step.status.running?

      completed(timer_id, event, nil)
    end

    private def child_started(step : StepState, event : HistoryEvent, data : Hash(String, JSON::Any)) : Nil
      step.status = StepStatus::Running
      step.kind = "child_workflow"
      step.attempt = event.attempt || 1
      step.child_id = data["child_id"].as_s
      step.input = data["input"]? || JSON::Any.new(nil)
      step.started_at = event.ts
    end

    private def child_completed(step : StepState, event : HistoryEvent, data : Hash(String, JSON::Any)) : Nil
      if error = data["error"]? # the outcome could not be recorded (EventTooLarge)
        failed(step, event, error)
      elsif data["status"].as_s == "completed"
        completed(event.step_id.not_nil!, event, data["output"]?)
      else
        error = {type: "child_#{data["status"].as_s}", message: "child workflow #{step.child_id} #{data["status"].as_s}", retryable: false}
        failed(step, event, JSON.parse(error.to_json))
      end
    end
  end
end
