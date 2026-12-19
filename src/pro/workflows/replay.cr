require "json"

module JoobQPro::Workflows
  enum DivergenceKind
    Mismatch           # the code decides something other than what the history recorded
    Unexpected         # the history records a decision the code would not make at all
    UnknownStep        # the history refers to a step (or update) the definition does not have
    UnsupportedVersion # the run is on a version of a change the definition no longer supports
    DefinitionMismatch # the history is of another workflow
    InvalidEvent       # an event that cannot be applied
  end

  # The first place where a recorded history and the current definition disagree: replaying would take a
  # different path than the run did, so the definition may not be safely applied to that run.
  struct Divergence
    include JSON::Serializable

    getter index : Int32 # position in the history, from 0
    getter seq : Int64   # the event's sequence number (index + 1)
    getter kind : DivergenceKind
    getter reason : String
    getter recorded : HistoryEvent? # what the history has there
    getter expected : HistoryEvent? # what the code decides there, when it decides something

    def initialize(@index, @kind, @reason, @recorded = nil, @expected = nil)
      @seq = index.to_i64 + 1
    end

    # A copy whose events keep their type, step, attempt, time and position but carry no data (payloads may hold
    # secrets). Use it before serializing a divergence for anyone who should not see the run's data.
    def redacted : Divergence
      Divergence.new(index, kind, reason, recorded.try { |e| Replay.redact(e) }, expected.try { |e| Replay.redact(e) })
    end
  end

  struct ReplayResult
    include JSON::Serializable

    getter events : Int32 # events checked before the divergence (all of them when ok)
    getter status : WorkflowStatus
    getter divergence : Divergence?

    def initialize(@events, @status, @divergence = nil)
    end

    def ok? : Bool
      divergence.nil?
    end

    # The same result with its divergence redacted (see `Divergence#redacted`).
    def redacted : ReplayResult
      ReplayResult.new(events, status, divergence.try(&.redacted))
    end
  end

  # Re-executes a recorded history against a definition. Events the engine makes by itself (scheduling a
  # step, starting a timer, completing the run, ...) are decided again by the real `Decider` from the state the
  # history had reached and must come out identical; events that come from outside (signals, activity
  # results, timer firings, operator commands) are applied as recorded and checked to still make sense. The
  # first difference is reported with its event index and a reason.
  module Replay
    # An event without its data.
    def self.redact(event : HistoryEvent) : HistoryEvent
      HistoryEvent.new(event.type, JSON::Any.new(nil), event.step_id, event.attempt, event.ts, event.seq)
    end

    class Diverged < Exception
      getter divergence : Divergence

      def initialize(@divergence)
        super(@divergence.reason)
      end
    end

    # `resolver` (hash => definition) switches to the definition each segment of the history ran with, following
    # its DefinitionChanged events; without it `definition` is applied throughout (what a new deploy would do).
    def self.run(history : Array(HistoryEvent), definition : Definition,
                 resolver : Proc(String, Definition?)? = nil) : ReplayResult
      events = history.map_with_index { |e, i| e.seq == i + 1 ? e : e.with_seq(i.to_i64 + 1) }
      state = State.new
      current = definition
      index = 0
      while index < events.size
        event = events[index]
        begin
          check_start(current, event) if index == 0
          if decided?(current, state, event)
            count, implied = check_decision(current, state, events, index)
            events[index, count].each { |e| state.apply(e) }
            implied.each { |e| state.apply(e.with_seq(state.seq)) } # not in the history: no position of their own
            index += count
          else
            check_external(current, state, event, index)
            state.apply(event)
            if resolver && event.type.definition_changed?
              current = resolver.call(event.data["def_hash"].as_s) ||
                        raise Diverged.new(Divergence.new(index, DivergenceKind::DefinitionMismatch, "definition #{event.data["def_hash"]} is not available", event))
            end
            index += 1
          end
        rescue ex : Diverged
          return ReplayResult.new(ex.divergence.index, state.status, ex.divergence)
        rescue ex : UnsupportedVersion
          return fail(index, state, DivergenceKind::UnsupportedVersion, ex.message.to_s, event)
        rescue ex : DefinitionError | KeyError | TypeCastError | JSON::Error | IndexError
          return fail(index, state, DivergenceKind::InvalidEvent, "#{event.type} cannot be replayed (#{code_for(ex)}, seq #{index + 1}, index #{index})", event)
        end
      end
      ReplayResult.new(events.size, state.status)
    end

    private def self.fail(index : Int32, state : State, kind : DivergenceKind, reason : String, event : HistoryEvent) : ReplayResult
      ReplayResult.new(index, state.status, Divergence.new(index, kind, reason, event))
    end

    private def self.check_start(definition : Definition, event : HistoryEvent) : Nil
      unless event.type.workflow_started?
        raise Diverged.new(Divergence.new(0, DivergenceKind::InvalidEvent, "a history begins with WorkflowStarted, not #{event.type}", event))
      end
      name = event.data["name"]?.try(&.as_s?)
      return if name == definition.name

      raise Diverged.new(Divergence.new(0, DivergenceKind::DefinitionMismatch,
        "the history is of workflow #{name.inspect}, not #{definition.name.inspect}", event))
    end

    # Whether the engine, not the outside world, appends this event.
    private def self.decided?(definition : Definition, state : State, event : HistoryEvent) : Bool
      case event.type
      in .step_failed? # an activity reports its own; the engine writes a stand-in for an oversized scheduling
        EventTooLarge.stand_in?(event)
      in .workflow_started?, .step_started?, .step_heartbeat?, .step_timed_out?, .timer_fired?,
         .signal_received?, .child_workflow_completed?, .workflow_cancel_requested?, .workflow_terminated?,
         .definition_changed?, .update_accepted?, .update_rejected?, .search_attributes_upserted?,
         .build_pinned?, .scope_cancel_requested?
        false
      in .step_completed? # an activity reports its own; the engine completes signal steps
        state.step(event.step_id.to_s).kind == "signal"
      in .step_retrying? # the engine retries by policy; an operator retries a failed step now
        !operator_retry?(state, event) || engine_retry?(definition, state, event)
      in .workflow_failed? # the engine fails a run it cannot decide, from outside
        event.data["error"]?.try(&.["type"]?).try(&.as_s?) != "engine_error"
      in .version_marked? # recorded as it was (the range may have grown since); checked in check_external
        false
      in .step_skipped? # a version skip the replay already implied is a recorded repeat of it
        !(event.data["reason"]?.try(&.as_s?) == "version" && state.step(event.step_id.to_s).status.skipped?)
      in .step_scheduled?, .timer_started?, .child_workflow_started?, .workflow_completed?,
         .workflow_cancelled?, .workflow_timed_out?, .compensation_started?, .compensation_failed?,
         .workflow_continued_as_new?, .update_completed?, .scope_started?, .scope_completed?, .scope_cancelled?,
         .step_cancelled?
        true
      end
    end

    private def self.operator_retry?(state : State, event : HistoryEvent) : Bool
      step = state.step(event.step_id.to_s)
      step.status.failed? && step.kind == "activity" && event.attempt == step.attempt &&
        event.data["next_attempt"]?.try(&.as_i?) == step.attempt + 1
    end

    private def self.engine_retry?(definition : Definition, state : State, event : HistoryEvent) : Bool
      Decider.decide(definition, state, event.ts, true).events.first?.try { |e| same?(e, event) } || false
    end

    # Decides again from `state` and compares with the history from `index`. Returns the events of the history
    # that matched, plus decisions the history lacks that are only bookkeeping (see `optional?`).
    private def self.check_decision(definition : Definition, state : State, events : Array(HistoryEvent),
                                    index : Int32) : {Int32, Array(HistoryEvent)}
      recorded = events[index]
      decision = Decider.decide(definition, state, recorded.ts, true)
      if decision.empty?
        raise Diverged.new(Divergence.new(index, DivergenceKind::Unexpected,
          "history has #{describe(recorded, index)} but the code decides nothing at this point", recorded))
      end

      position = index
      implied = [] of HistoryEvent
      decision.events.each do |expected|
        actual = events[position]?
        if actual && (same?(expected, actual) || EventTooLarge.stand_in?(actual, expected))
          position += 1
        elsif optional?(expected)
          implied << expected
        elsif actual
          raise Diverged.new(Divergence.new(position, DivergenceKind::Mismatch,
            "history has #{describe(actual, position)} but the code decides #{describe(expected, position)}", actual, expected))
        else
          break
        end
      end
      if position == index
        raise Diverged.new(Divergence.new(index, DivergenceKind::Unexpected,
          "history has #{describe(recorded, index)} but the code decides #{decision.events.map { |e| describe(e, index) }.join(", ")}", recorded, decision.events.first?))
      end
      {position - index, implied}
    end

    # A step that new code gates out is skipped by an event old histories never had; that alone is no divergence.
    private def self.optional?(event : HistoryEvent) : Bool
      event.type.step_skipped? && event.data["reason"]?.try(&.as_s?) == "version"
    end

    private def self.check_external(definition : Definition, state : State, event : HistoryEvent, index : Int32) : Nil
      if step_id = event.step_id
        unless known_step?(definition, step_id)
          raise Diverged.new(Divergence.new(index, DivergenceKind::UnknownStep,
            "history refers to step #{step_id}, which #{definition.name} does not define", event))
        end
      end
      check_scope(definition, event, index) if event.type.scope_cancel_requested?
      check_update(definition, state, event, index) if event.type.update_accepted? || event.type.update_rejected?
      check_version(definition, event) if event.type.version_marked?
    end

    # An operator's (or a timeout's) request to cancel a scope must name a scope the definition has.
    private def self.check_scope(definition : Definition, event : HistoryEvent, index : Int32) : Nil
      id = event.data["scope_id"]?.try(&.as_s?)
      return if id && definition.scopes.any? { |scope| scope.id == id }

      raise Diverged.new(Divergence.new(index, DivergenceKind::UnknownStep,
        "history refers to scope #{id.inspect}, which #{definition.name} does not define", event))
    end

    # A recorded version stays valid while the definition still supports it: raising a change's `max` does not
    # make old runs diverge, dropping support (`min` above the version) does. A change the definition no longer
    # has is history only.
    private def self.check_version(definition : Definition, event : HistoryEvent) : Nil
      change = definition.changes.find { |c| c.id == event.data["change_id"]?.try(&.as_s?) } || return
      version = event.data["version"].as_i
      return if change.supports?(version)

      raise UnsupportedVersion.new("change #{change.id}: version #{version} is outside the supported range #{change.min}..#{change.max}")
    end

    private def self.known_step?(definition : Definition, step_id : String) : Bool
      if step_id.starts_with?(State::COMPENSATION_PREFIX)
        known_step?(definition, step_id.lchop(State::COMPENSATION_PREFIX))
      elsif name = Updates.name_of(step_id)
        definition.updates.has_key?(name)
      else
        definition.steps.any? { |s| s.id == step_id }
      end
    end

    # The validation outcome recorded for an update must be what the current handler would decide.
    private def self.check_update(definition : Definition, state : State, event : HistoryEvent, index : Int32) : Nil
      data = event.data.as_h
      name = data["name"].as_s
      rejection = Updates.rejection(definition, state, name, data["update_id"].as_s, data["input"]? || JSON::Any.new(nil))
      return if rejection && rejection[0] == "unknown_validator" # cannot be judged in this process

      if event.type.update_accepted? && rejection
        raise Diverged.new(Divergence.new(index, DivergenceKind::Mismatch,
          "update #{name} was accepted, but the code now rejects it (#{rejection[0]})", event))
      elsif event.type.update_rejected? && (rejection.nil? || rejection[0] != data["reason"]?.try(&.as_s?))
        raise Diverged.new(Divergence.new(index, DivergenceKind::Mismatch,
          "update #{name} was rejected (#{data["reason"]?}), but the code now #{rejection ? "rejects it as #{rejection[0]}" : "accepts it"}", event))
      end
    end

    private def self.same?(a : HistoryEvent, b : HistoryEvent) : Bool
      a.type == b.type && a.step_id == b.step_id && a.attempt == b.attempt && a.data == b.data
    end

    # Only the event type and its place: payloads (which may hold secrets) stay in the structured `recorded` and
    # `expected` fields of the Divergence, where the caller decides what to show.
    private def self.describe(event : HistoryEvent, index : Int32) : String
      parts = ["seq #{index + 1}", "index #{index}"]
      parts << "step #{event.step_id}" if event.step_id
      parts << "attempt #{event.attempt}" if event.attempt
      if event.type.update_accepted? || event.type.update_rejected? || event.type.update_completed?
        # identifiers only; the update's input and result stay in the event
        event.data["name"]?.try(&.as_s?).try { |name| parts << "update #{name}" }
        event.data["update_id"]?.try(&.as_s?).try { |uid| parts << "update_id #{uid}" }
      end
      "#{event.type} (#{parts.join(", ")})"
    end

    # A fixed code for a failure to apply an event, never the exception's own message.
    private def self.code_for(ex : Exception) : String
      case ex
      when KeyError        then "missing_field"
      when TypeCastError   then "wrong_type"
      when JSON::Error     then "malformed_json"
      when IndexError      then "out_of_range"
      when DefinitionError then "definition_error"
      else                      "invalid"
      end
    end
  end

  # Replays a recorded history against `definition` (the code as it is now): ok, or the first divergence.
  #
  #     result = JoobQPro::Workflows.replay(client.history(id, 0, 10_000), definition)
  #     result.ok?   # => true
  #     result.divergence.try(&.reason)
  def self.replay(history : Array(HistoryEvent), definition : Definition) : ReplayResult
    Replay.run(history, definition)
  end

  # Replays each segment of the history under the definition it ran with (the resolver maps a definition hash
  # to the definition), which holds for any history the engine itself recorded.
  def self.replay(history : Array(HistoryEvent), definition : Definition, &resolver : String -> Definition?) : ReplayResult
    Replay.run(history, definition, resolver)
  end
end
