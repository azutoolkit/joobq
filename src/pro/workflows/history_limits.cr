module JoobQPro::Workflows
  # Raised before a write when one of its events is larger than the store's `max_event_bytes`: nothing is written.
  class EventTooLarge < Exception
    include JoobQPro::Coded
    joobq_pro_error_code "JQ-710"

    getter bytes : Int32
    getter limit : Int32

    def initialize(@bytes, @limit, writer : String? = nil)
      super("#{writer.try { |name| "#{name}: " }}event of #{bytes} bytes is over the limit of #{limit} bytes")
    end

    # The same refusal, its message naming the `writer` that made it (`"search attributes upsert"`, say).
    def naming(writer : String) : EventTooLarge
      EventTooLarge.new(bytes, limit, writer)
    end

    # The key of a stand-in's data that holds what the event it replaces scheduled (all of it but the input).
    IN_PLACE_OF = "in_place_of"

    # Whether `event` schedules a step attempt that a stand-in can replace.
    def self.stands_for?(event : HistoryEvent) : Bool
      event.type.step_scheduled? || event.type.child_workflow_started?
    end

    # The non-retryable StepFailed of type `EventTooLarge` written instead of `event` (an oversized StepScheduled
    # or ChildWorkflowStarted): it carries what `event` scheduled but its input, so `State#apply` makes the step
    # look like that attempt, failed, and `Replay` takes it for the decision it replaces.
    def self.stand_in(event : HistoryEvent, error : EventTooLarge) : HistoryEvent
      HistoryEvent.build(EventType::StepFailed, step_id: event.step_id, attempt: event.attempt,
        type: name, message: error.message, retryable: false, in_place_of: in_place_of(event))
    end

    # What a stand-in for `event` records of it.
    def self.in_place_of(event : HistoryEvent) : JSON::Any
      fields = (event.data.as_h? || {} of String => JSON::Any).reject("input")
      fields["kind"] ||= JSON::Any.new("child_workflow") if event.type.child_workflow_started?
      JSON::Any.new(fields)
    end

    # Whether the recorded `actual` is the stand-in for the decided `expected`.
    def self.stand_in?(actual : HistoryEvent, expected : HistoryEvent) : Bool
      actual.type.step_failed? && stands_for?(expected) && actual.step_id == expected.step_id &&
        actual.attempt == expected.attempt && stand_in?(actual) && actual.data[IN_PLACE_OF] == in_place_of(expected)
    end

    # Whether `event` is a stand-in at all (a StepFailed the engine decided, not an activity's outcome).
    def self.stand_in?(event : HistoryEvent) : Bool
      event.type.step_failed? && event.data[IN_PLACE_OF]?.try(&.as_h?) != nil &&
        event.data["type"]?.try(&.as_s?) == name && event.data["retryable"]?.try(&.as_bool?) == false
    end
  end

  class Store
    # The default `max_history_events`, equal to `Client::REPLAY_MAX_EVENTS`. A capped run holds the cap plus its
    # closing event, so a default `Client#replay` of it raises `HistoryTooLarge`.
    MAX_HISTORY_EVENTS = 50_000_i64

    # Events a run may hold before a write that neither starts nor closes it fails the run (nil: no limit). Each
    # `Store` applies its own value to the writes it makes, so the effective cap is the smallest among all writers:
    # give every process the same value.
    getter max_history_events : Int64?

    # The default `max_event_bytes` (2 MiB).
    MAX_EVENT_BYTES = 2 * 1024 * 1024

    # The smallest `max_event_bytes` (`Store.new` raises ArgumentError below it).
    MIN_EVENT_BYTES = 1024

    # Serialised bytes one event may hold before a write that neither starts nor closes the run is refused with
    # `EventTooLarge` (nil: no limit; else at least `MIN_EVENT_BYTES`). `Client#start` refuses a run whose
    # WorkflowStarted event is over it, since the steps that copy its input could never be scheduled.
    getter max_event_bytes : Int32?

    # Raises `EventTooLarge` for the first oversized event of `command`, before anything is written.
    private def refuse_oversized(command : Command) : Nil
      return if command.init || command.closed

      command.events.each { |json| refuse_oversized(json) }
    end

    # Raises `EventTooLarge` when one stored event (`HistoryEvent#to_json`, as `commit` writes it) is over the limit.
    private def refuse_oversized(json : String) : Nil
      limit = @max_event_bytes || return
      raise EventTooLarge.new(json.bytesize, limit) if json.bytesize > limit
    end

    # `change` (a decision to commit after `seq`) with each StepScheduled or ChildWorkflowStarted event over
    # `max_event_bytes` replaced by its stand-in (`EventTooLarge.stand_in`), and that attempt's dispatch, deadlines
    # and child start dropped: a step input assembled from run data that outgrew the limit fails its step, not the
    # run's decisions. Nil when no such event is over the limit (the refusal is someone else's).
    def fail_oversized_steps(change : Change, seq : Int64) : Change?
      failed = Set(String).new
      children = Set(String).new
      events = change.events.map_with_index do |event, i|
        next event unless EventTooLarge.stands_for?(event)

        refuse_oversized(event.with_seq(seq + 1 + i).to_json)
        event
      rescue ex : EventTooLarge
        failed << event.step_id.to_s
        event.data["child_id"]?.try(&.as_s?).try { |child| children << child }
        EventTooLarge.stand_in(event, ex)
      end
      return if failed.empty?

      effects = change.effects.reject do |effect|
        case effect
        when Effect::Dispatch, Effect::Deadline then failed.includes?(effect.step_id)
        when Effect::Child                      then children.includes?(effect.child_id)
        else                                         false
        end
      end
      Change.new(events, effects, wake: change.wake, count: change.count)
    end

    # The stats hash field counting runs failed by the cap.
    private CAP_FAILURES = "history_limit_exceeded"

    # A write was refused at the cap: the run is failed with `history_limit_exceeded` (the closing write is exempt).
    private def fail_capped(id : String, seq : Int64) : Nil
      failure = {type: "history_limit_exceeded", message: "history reached #{seq} events (limit #{@max_history_events})", retryable: false}
      modify(id) do |state, _|
        next if state.closed?

        Change.new([HistoryEvent.build(EventType::WorkflowFailed, error: failure)], wake: false, count: CAP_FAILURES)
      end
    end

    # Runs failed by `max_history_events`, across every process sharing this Redis.
    def history_limit_failures : Int64
      @redis.hget(key("stats"), CAP_FAILURES).try(&.to_i64) || 0_i64
    end
  end

  class Client
    # Runs failed by `max_history_events` (`history_limit_exceeded`), each counted once, in the same step that
    # failed it: 0 on a fresh Redis.
    def history_limit_failures : Int64
      @store.history_limit_failures
    end
  end
end
