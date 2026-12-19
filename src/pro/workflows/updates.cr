require "json"

module JoobQPro::Workflows
  class UpdateTimeout < Exception
    include JoobQPro::Coded
    joobq_pro_error_code "JQ-714"
  end

  enum UpdateStatus
    Accepted  # validated and recorded; not finished yet
    Rejected  # refused by validation (no effect on the run)
    Completed # finished with a result
    Failed    # accepted, but its activity failed or timed out, or the run ended first
  end

  # How a run answers one kind of update (`Client#update`): a synchronous, validated request that is tracked in
  # the history as UpdateAccepted/UpdateRejected, then UpdateCompleted. Handlers are data, like steps:
  #
  # - `validate` is an expression over the run's context plus `update.name`, `update.id` and `update.input`;
  #   a falsy value rejects the update with `message`. `validator` names a Crystal check registered with
  #   `Updates.validator` (it returns an error message, or nil to accept) for rules expressions cannot state.
  # - `activity` (optional) runs as a step with `input`; its output is the response. Without one, the response is
  #   `result`, an expression over the same context (default: the update's own input).
  # - `timeout_ms` bounds the activity (no retries). The response, when completed, is also readable by later steps
  #   as `${updates.<name>}` (the latest completed update of that name), which is how an update steers a run.
  struct UpdateHandler
    include JSON::Serializable

    getter validate : String?
    getter validator : String?
    getter message : String?
    getter activity : String?
    getter input : JSON::Any = JSON::Any.new("${update.input}")
    getter result : JSON::Any = JSON::Any.new("${update.input}")
    getter timeout_ms : Int64 = 30_000

    def initialize(@validate = nil, @validator = nil, @message = nil, @activity = nil,
                   @input = JSON::Any.new("${update.input}"), @result = JSON::Any.new("${update.input}"),
                   @timeout_ms = 30_000_i64)
    end
  end

  # Everything known about one update of a run.
  class UpdateState
    include JSON::Serializable

    property id : String
    property name : String
    property status = UpdateStatus::Accepted
    property input : JSON::Any = JSON::Any.new(nil)
    property result : JSON::Any = JSON::Any.new(nil)
    property error : JSON::Any?
    property reason : String?
    property message : String?
    property accepted_at : Int64?
    property closed_at : Int64?

    def initialize(@id, @name)
    end

    def self.accepted(data : Hash(String, JSON::Any), event : HistoryEvent) : UpdateState
      new(data["update_id"].as_s, data["name"].as_s).tap do |u|
        u.input = data["input"]? || JSON::Any.new(nil)
        u.accepted_at = event.ts
      end
    end

    def self.rejected(data : Hash(String, JSON::Any), event : HistoryEvent) : UpdateState
      accepted(data, event).tap do |u|
        u.status = UpdateStatus::Rejected
        u.reason = data["reason"]?.try(&.as_s?)
        u.message = data["message"]?.try(&.as_s?)
        u.closed_at = event.ts
      end
    end

    def complete(data : Hash(String, JSON::Any), event : HistoryEvent) : Nil
      if data["status"]?.try(&.as_s?) == "completed"
        @status = UpdateStatus::Completed
        @result = data["result"]? || JSON::Any.new(nil)
      else
        @status = UpdateStatus::Failed
        @error = data["error"]?
      end
      @closed_at = event.ts
    end

    def closed? : Bool
      !status.accepted?
    end

    # The run closed before the update was answered.
    def fail_closed(at : Int64) : Nil
      @status = UpdateStatus::Failed
      @error = JSON.parse({type: "workflow_closed", message: "the workflow ended before the update finished", retryable: false}.to_json)
      @closed_at = at
    end

    # How an update is passed on to the next run of a chain (see Continuations.event): its settled outcome.
    def carry : Hash(String, JSON::Any)
      fields = {"update_id" => JSON::Any.new(id), "name" => JSON::Any.new(name), "status" => JSON::Any.new(status.to_s.underscore),
                "result" => result, "reason" => JSON::Any.new(reason), "message" => JSON::Any.new(message)}
      fields["error"] = error || JSON.parse({type: "workflow_closed", message: "the workflow ended before the update finished", retryable: false}.to_json) if status.accepted? || error
      fields["status"] = JSON::Any.new("failed") if status.accepted?
      fields
    end

    def self.carried(data : Hash(String, JSON::Any)) : UpdateState?
      id = data["update_id"]?.try(&.as_s?) || return
      new(id, data["name"]?.try(&.as_s?) || "").tap do |u|
        u.status = UpdateStatus.parse?(data["status"]?.try(&.as_s?).to_s.camelcase) || UpdateStatus::Failed
        u.result = data["result"]? || JSON::Any.new(nil)
        u.error = data["error"]?.try { |e| e.raw.nil? ? nil : e }
        u.reason = data["reason"]?.try(&.as_s?)
        u.message = data["message"]?.try(&.as_s?)
      end
    end
  end

  # What `Client#update` returns. A rejection or failure is an outcome, not an exception.
  struct UpdateOutcome
    include JSON::Serializable

    getter update_id : String
    getter name : String
    getter status : UpdateStatus
    getter result : JSON::Any?
    getter error : JSON::Any?
    getter reason : String?
    getter message : String?

    def initialize(@update_id, @name, @status, @result = nil, @error = nil, @reason = nil, @message = nil)
    end

    def self.of(update : UpdateState) : UpdateOutcome
      new(update.id, update.name, update.status, update.status.completed? ? update.result : nil, update.error,
        update.reason, update.message)
    end

    def completed? : Bool
      status.completed?
    end

    def rejected? : Bool
      status.rejected?
    end
  end

  module Updates
    alias Validator = Proc(JSON::Any, JSON::Any, String?)

    @@validators = {} of String => Validator
    @@lock = Sync::Mutex.new

    # Registers a named check for `UpdateHandler#validator`: gets the update's input and the run's context
    # and returns why it must be refused, or nil. It must be deterministic (replay runs it again).
    def self.validator(name : String, &block : Validator) : Nil
      @@lock.synchronize { @@validators[name] = block }
    end

    def self.step_id(name : String, update_id : String) : String
      "#{State::UPDATE_PREFIX}#{name}:#{update_id}"
    end

    # The handler name inside an update step id.
    def self.name_of(step_id : String) : String?
      step_id.starts_with?(State::UPDATE_PREFIX) ? step_id.split(':', 3)[1]? : nil
    end

    # The run's context plus the update being handled.
    def self.context(state : State, name : String, update_id : String, input : JSON::Any) : JSON::Any
      fields = state.context.as_h.dup
      fields["update"] = JSON::Any.new({"name" => JSON::Any.new(name), "id" => JSON::Any.new(update_id), "input" => input})
      JSON::Any.new(fields)
    end

    # Why an update must be refused right now: {reason, message}, or nil when it is acceptable. Pure in
    # (definition, state, update), so replay can run it again.
    def self.rejection(definition : Definition, state : State, name : String, update_id : String,
                       input : JSON::Any) : {String, String?}?
      return {"workflow_closed", nil} if state.closed?
      return {"workflow_unwinding", nil} if state.cancel_requested || state.compensating

      handler = definition.updates[name]? || return {"unknown_update", "#{definition.name} has no update #{name}"}
      ctx = context(state, name, update_id, input)
      if expression = handler.validate
        return {"validation_failed", handler.message} unless Expression.truthy?(Expression.resolve(JSON::Any.new(expression), ctx))
      end
      if validator_name = handler.validator
        check = @@lock.synchronize { @@validators[validator_name]? } || return {"unknown_validator", validator_name}
        if message = check.call(input, ctx)
          return {"validation_failed", message}
        end
      end
      nil
    end

    # UpdateCompleted for `state`'s accepted updates that are ready, and the work to run the others. Events come
    # first in the decision, in the order the updates were accepted.
    def self.decide(definition : Definition, state : State, now : Int64) : Decision
      events = [] of HistoryEvent
      effects = [] of Effect::Any
      state.updates.each_value do |update|
        next unless update.status.accepted?

        handler = definition.updates[update.name]?
        sid = step_id(update.name, update.id)
        step = state.step(sid)
        if handler.nil?
          events << completed(update, "failed", error: {type: "no_handler", message: "update #{update.name} is not defined", retryable: false})
        elsif handler.activity.nil?
          ctx = context(state, update.name, update.id, update.input)
          events << completed(update, "completed", result: Expression.resolve(handler.result, ctx))
        elsif step.status.pending?
          input = Expression.resolve(handler.input, context(state, update.name, update.id, update.input))
          activity = handler.activity.not_nil!
          events << HistoryEvent.build(EventType::StepScheduled, step_id: sid, attempt: 1, kind: "update",
            activity: activity, input: input)
          effects << Effect::Dispatch.new(sid, 1, "update", activity, input, handler.timeout_ms, nil, definition.task_queue)
          effects << Effect::Deadline.new(sid, 1, DeadlineKind::ScheduleToStart, now + Decider::DEFAULT_SCHEDULE_TO_START_MS)
        elsif step.status.completed?
          events << completed(update, "completed", result: step.output)
        elsif step.status.failed?
          events << completed(update, "failed", error: step.error)
        end
      end
      Decision.new(events, effects)
    end

    # UpdateCompleted(failed) for every update still open when the run closes (its decision ends the run).
    def self.abandon(state : State, closing : Array(HistoryEvent)) : Array(HistoryEvent)
      done = closing.select(&.type.update_completed?).map { |e| e.data["update_id"].as_s }
      state.updates.each_value.reject { |u| !u.status.accepted? || done.includes?(u.id) }.map do |update|
        completed(update, "failed", error: {type: "workflow_closed", message: "the workflow ended before the update finished", retryable: false})
      end.to_a
    end

    private def self.completed(update : UpdateState, status : String, **data) : HistoryEvent
      HistoryEvent.build(EventType::UpdateCompleted, **{update_id: update.id, name: update.name, status: status}.merge(data))
    end
  end
end
