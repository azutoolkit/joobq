require "../spec_helper"

module Wf
  include JoobQPro::Workflows

  # In-memory stand-in for the engine: applies decisions to a history so specs
  # can drive a workflow event by event and inspect what it asks for.
  class Sim
    getter events = [] of HistoryEvent
    getter state = State.new
    getter effects = [] of Effect::Any
    getter now = 1_000_000_i64

    def initialize(@definition : Definition, input = nil, id = "wf-1")
      append HistoryEvent.build(EventType::WorkflowStarted, workflow_id: id, name: @definition.name,
        def_hash: @definition.hash_id, input: input)
    end

    def append(event : HistoryEvent) : self
      event = event.with_seq(events.size.to_i64 + 1)
      events << event
      state.apply(event)
      self
    end

    def emit(event_type : EventType, step_id : String? = nil, attempt : Int32? = nil, **data) : self
      append HistoryEvent.build(event_type, **{step_id: step_id, attempt: attempt, ts: now}.merge(data))
    end

    # One decision: appended to the history; its effects are remembered.
    def decide : Decision
      Decider.decide(@definition, state, now).tap do |decision|
        decision.events.each { |event| append event }
        effects.concat decision.effects
      end
    end

    # Decides until nothing changes any more.
    def settle(limit = 50) : self
      limit.times { break if decide.empty? }
      self
    end

    def complete(step : String, output = nil, attempt : Int32 = 1) : self
      emit EventType::StepStarted, step, attempt
      emit EventType::StepCompleted, step, attempt, output: output
    end

    def fail(step : String, type = "boom", retryable = true, attempt : Int32 = 1) : self
      emit EventType::StepStarted, step, attempt
      emit EventType::StepFailed, step, attempt, type: type, message: type, retryable: retryable
    end

    def advance(ms : Int64) : self
      @now += ms
      self
    end

    def types : Array(EventType)
      events.map(&.type)
    end

    def dispatched : Array(String)
      effects.compact_map { |e| e.as?(Effect::Dispatch).try(&.step_id) }
    end
  end

  def self.activity(id, deps = [] of String, **options) : Step
    Step.new(id, StepKind::Activity, deps, **{activity: "Do#{id.capitalize}"}.merge(options))
  end

  def self.define(*steps : Step, **options) : Definition
    Definition.new("flow", steps.to_a, **options).validate!
  end
end
