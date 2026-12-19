require "./engine_support"

include JoobQPro::Workflows

module Wf
  class Sim
    # A deploy: the run carries on under new code.
    def migrate_to(definition : Definition) : self
      @definition = definition
      self
    end
  end
end

# Versioning, continue-as-new, updates and replay, on the pure decider (no Redis).
describe "workflow lifecycle (pure)" do
  swap = [Change.new("swap", 0, 1)]

  # The definition after the change: `old` is kept for runs that already took it, `fresh` is the new path.
  patched = ->(changes : Array(Change)) do
    Wf.define(
      Wf.activity("first"),
      Wf.activity("old", ["first"], gate: VersionGate.new("swap", max: 0)),
      Wf.activity("fresh", ["first"], gate: VersionGate.new("swap", min: 1)),
      Wf.activity("last", ["old", "fresh"]),
      changes: changes)
  end

  describe "versioning" do
    it "records the newest version for a run that reaches the change fresh, and takes the new path" do
      sim = Wf::Sim.new(patched.call(swap)).settle
      sim.complete("first").settle

      sim.state.versions["swap"].should eq(1)
      sim.types.should contain(EventType::VersionMarked)
      sim.state.step("old").status.should eq(StepStatus::Skipped)
      sim.dispatched.should contain("fresh")
      sim.dispatched.should_not contain("old")
    end

    it "keeps a run that already went past the change on the old path, without recording anything" do
      old = Wf.define(Wf.activity("first"), Wf.activity("old", ["first"]), Wf.activity("last", ["old"]))
      sim = Wf::Sim.new(old).settle
      sim.complete("first").settle # `old` is now scheduled, under the code before the change
      sim.state.step("old").status.should eq(StepStatus::Scheduled)

      sim.migrate_to(patched.call(swap)).settle # the deployed code now has the gates
      sim.state.step("fresh").status.should eq(StepStatus::Skipped)
      sim.complete("old").settle
      sim.dispatched.should eq(["first", "old", "last"])
      sim.complete("last").settle

      sim.state.status.should eq(WorkflowStatus::Completed)
      sim.state.versions.should be_empty
      sim.types.should_not contain(EventType::VersionMarked)
      sim.events.find { |e| e.step_id == "fresh" }.not_nil!.data["reason"].as_s.should eq("version")
      JoobQPro::Workflows.replay(sim.events, patched.call(swap)).ok?.should be_true # the old path replays as recorded
    end

    it "refuses a version the definition no longer supports" do
      history = Wf::Sim.new(Wf.define(Wf.activity("first"), Wf.activity("old", ["first"]))).settle.complete("first").settle.complete("old").settle.events
      dropped = Wf.define(Wf.activity("first"), Wf.activity("fresh", ["first"], gate: VersionGate.new("swap", min: 1)),
        changes: [Change.new("swap", 1, 2)])

      result = JoobQPro::Workflows.replay(history, dropped)
      result.ok?.should be_false
      result.divergence.not_nil!.kind.should eq(DivergenceKind::UnsupportedVersion)
    end

    it "validates changes and gates" do
      expect_raises(DefinitionError, /unknown change/) do
        Wf.define(Wf.activity("a", gate: VersionGate.new("nope", min: 1)))
      end
      expect_raises(DefinitionError, /min above max/) do
        Wf.define(Wf.activity("a"), changes: [Change.new("c", 3, 2)])
      end
    end

    it "leaves the hash of a definition without lifecycle features unchanged" do
      Wf.define(Wf.activity("a")).to_json.should_not contain("changes")
      Wf.define(Wf.activity("a")).to_json.should_not contain("updates")
      Wf.define(Wf.activity("a")).to_json.should_not contain("continue_as_new")
    end
  end

  describe "replay" do
    it "accepts the history of the same definition" do
      flow = Wf.define(Wf.activity("a"), Wf.activity("b", ["a"], retry: RetryPolicy.new(max_attempts: 2, initial_ms: 10_i64)),
        Step.signal("ok", "approve", ["b"]), Step.timer("t", 50_i64, ["ok"]))
      sim = Wf::Sim.new(flow).settle
      sim.complete("a", output: 1).settle
      sim.fail("b").settle
      sim.emit(EventType::TimerFired, timer_id: "retry:b:2").settle
      sim.complete("b", output: 2, attempt: 2).settle
      sim.emit(EventType::SignalReceived, name: "approve", payload: {by: "ops"}).settle
      sim.emit(EventType::TimerFired, timer_id: "t").settle
      sim.state.status.should eq(WorkflowStatus::Completed)

      result = JoobQPro::Workflows.replay(sim.events, flow)
      result.ok?.should be_true
      result.events.should eq(sim.events.size)
      result.status.should eq(WorkflowStatus::Completed)
    end

    it "replays a run that compensated" do
      flow = Wf.define(Wf.work("a", undo: true), Wf.work("b", ["a"]))
      sim = Wf::Sim.new(flow).settle.complete("a").settle.fail("b", retryable: false).settle
      sim.complete("compensate:a", attempt: 1).settle
      sim.state.status.should eq(WorkflowStatus::Failed)

      JoobQPro::Workflows.replay(sim.events, flow).ok?.should be_true
    end

    it "reports the first divergence with its event index and a reason when the code changed what it schedules" do
      recorded = Wf.define(Wf.activity("a"), Wf.activity("b", ["a"]))
      sim = Wf::Sim.new(recorded).settle.complete("a").settle.complete("b").settle

      changed = Wf.define(Wf.activity("a"), Wf.activity("c", ["a"]), Wf.activity("b", ["c"]))
      divergence = JoobQPro::Workflows.replay(sim.events, changed).divergence.not_nil!

      divergence.kind.should eq(DivergenceKind::Mismatch)
      divergence.index.should eq(sim.events.index { |e| e.type.step_scheduled? && e.step_id == "b" }) # b where c is now due
      divergence.seq.should eq(divergence.index + 1)
      divergence.reason.should contain("step b")
      divergence.reason.should contain("step c")
      divergence.reason.should contain("seq #{divergence.seq}")
      divergence.recorded.not_nil!.step_id.should eq("b")
      divergence.expected.not_nil!.step_id.should eq("c")
    end

    it "reports a changed input expression" do
      recorded = Wf.define(Wf.activity("a", input: JSON.parse(%({"x":"${input.x}"}))))
      sim = Wf::Sim.new(recorded, input: {x: 1}).settle
      changed = Wf.define(Wf.activity("a", input: JSON.parse(%({"x":"${input.y}"}))))

      JoobQPro::Workflows.replay(sim.events, changed).divergence.not_nil!.index.should eq(1)
    end

    it "reports a decision the code would no longer make" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a"), Wf.activity("b", ["a"]))).settle.complete("a").settle.complete("b").settle
      shorter = Wf.define(Wf.activity("a"))

      divergence = JoobQPro::Workflows.replay(sim.events, shorter).divergence.not_nil!
      divergence.index.should eq(sim.events.index { |e| e.type.step_scheduled? && e.step_id == "b" })
      [DivergenceKind::Unexpected, DivergenceKind::Mismatch].should contain(divergence.kind)
    end

    it "reports history that refers to a step the definition lost" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a"), Wf.activity("b"))).settle.complete("a").complete("b").settle
      result = JoobQPro::Workflows.replay(sim.events.reject { |e| e.type.step_scheduled? && e.step_id == "b" }, Wf.define(Wf.activity("a")))

      result.divergence.not_nil!.kind.should eq(DivergenceKind::UnknownStep)
    end

    it "reports a history of another workflow" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a"))).settle
      other = Definition.new("other", [Wf.activity("a")]).validate!

      JoobQPro::Workflows.replay(sim.events, other).divergence.not_nil!.kind.should eq(DivergenceKind::DefinitionMismatch)
    end

    it "accepts operator commands and late events" do
      flow = Wf.define(Wf.activity("a"))
      sim = Wf::Sim.new(flow).settle.fail("a", retryable: true)
      sim.emit(EventType::StepRetrying, "a", 1, next_attempt: 2, timer_id: "retry:a:2", delay_ms: 0) # Client#retry_step
      sim.emit(EventType::TimerFired, timer_id: "retry:a:2").settle
      sim.complete("a", attempt: 2).settle
      sim.state.status.should eq(WorkflowStatus::Completed)

      JoobQPro::Workflows.replay(sim.events, flow).ok?.should be_true
    end

    it "reports a step the definition dropped even when the history skipped it by version" do
      sim = Wf::Sim.new(patched.call(swap)).settle.complete("first").settle.complete("fresh").settle
      plain = Wf.define(Wf.activity("first"), Wf.activity("fresh", ["first"]), Wf.activity("last", ["fresh"]))
      # `old` was skipped in the history but no longer exists: that is a real divergence, markers aside.
      JoobQPro::Workflows.replay(sim.events, plain).ok?.should be_false
    end

    it "follows the definition each segment ran with when given a resolver" do
      v1 = Wf.define(Wf.activity("a"), Wf.activity("b", ["a"]))
      v2 = Wf.define(Wf.activity("a"), Wf.activity("b", ["a"]), Wf.activity("c", ["b"]))
      sim = Wf::Sim.new(v1).settle.complete("a").settle
      sim.emit(EventType::DefinitionChanged, def_hash: v2.hash_id, previous: v1.hash_id).migrate_to(v2)
      sim.settle.complete("b").settle.complete("c").settle
      sim.state.status.should eq(WorkflowStatus::Completed)

      JoobQPro::Workflows.replay(sim.events, v1) { |hash| hash == v2.hash_id ? v2 : v1 }.ok?.should be_true # each segment as it ran
      JoobQPro::Workflows.replay(sim.events, v2).ok?.should be_true                                         # the new code agrees with all of it
      JoobQPro::Workflows.replay(sim.events, v1).ok?.should be_false                                        # the old code does not know c
    end
  end

  describe "continue-as-new" do
    flow = ->(policy : ContinuePolicy) { Wf.define(Wf.activity("a"), continue_as_new: policy) }

    it "closes the run as continued_as_new with the carried input and unconsumed signals" do
      definition = flow.call(ContinuePolicy.new(JSON.parse(%({"n":"${steps.a.output}"})), max_runs: 5))
      sim = Wf::Sim.new(definition, input: {n: 0}, id: "loop")
      sim.emit(EventType::SignalReceived, name: "keep", payload: {k: 1})
      sim.settle.complete("a", output: 7).settle

      sim.state.status.should eq(WorkflowStatus::ContinuedAsNew)
      sim.state.continued_to.should eq("loop--r2")
      closing = sim.events.last
      closing.type.should eq(EventType::WorkflowContinuedAsNew)
      closing.data["input"].to_json.should eq(%({"n":7}))
      closing.data["signals"].to_json.should eq(%([{"name":"keep","payload":{"k":1}}]))
      closing.data["run"].as_i.should eq(2)
      JoobQPro::Workflows.replay(sim.events, definition).ok?.should be_true
    end

    it "ends the chain at max_runs and honours a condition" do
      definition = flow.call(ContinuePolicy.new(max_runs: 1))
      sim = Wf::Sim.new(definition).settle.complete("a").settle
      sim.state.status.should eq(WorkflowStatus::Completed)

      conditional = flow.call(ContinuePolicy.new(condition: "${input.again}"))
      Wf::Sim.new(conditional, input: {again: false}).settle.complete("a").settle.state.status.should eq(WorkflowStatus::Completed)
      Wf::Sim.new(conditional, input: {again: true}).settle.complete("a").settle.state.status.should eq(WorkflowStatus::ContinuedAsNew)
    end

    it "moves on early when the history outgrows max_events and nothing is in flight" do
      definition = Wf.define(Step.signal("s", "ping"), continue_as_new: ContinuePolicy.new(max_events: 6))
      sim = Wf::Sim.new(definition).settle
      4.times { |i| sim.emit(EventType::SignalReceived, name: "other", payload: i) }
      sim.settle

      sim.state.status.should eq(WorkflowStatus::ContinuedAsNew)
      sim.events.last.data["signals"].as_a.size.should eq(4)
    end

    it "does not close under activities in flight" do
      definition = Wf.define(Wf.activity("a"), continue_as_new: ContinuePolicy.new(max_events: 5))
      sim = Wf::Sim.new(definition).settle
      4.times { |i| sim.emit(EventType::SignalReceived, name: "other", payload: i) } # the history is past the limit
      sim.settle
      sim.state.status.should eq(WorkflowStatus::Running)
    end
  end

  describe "updates" do
    handler = UpdateHandler.new(validate: "${update.input.amount}", message: "amount required",
      result: JSON.parse(%({"echo":"${update.input}","seen":"${steps.a.status}"})))
    flow = Wf.define(Wf.activity("a"), Step.signal("s", "go", ["a"]), updates: {"adjust" => handler})

    it "rejects what validation refuses and answers what it accepts" do
      sim = Wf::Sim.new(flow).settle
      definition = flow

      Updates.rejection(definition, sim.state, "adjust", "u1", JSON.parse(%({"amount":5}))).should be_nil
      Updates.rejection(definition, sim.state, "adjust", "u1", JSON.parse(%({}))).should eq({"validation_failed", "amount required"})
      Updates.rejection(definition, sim.state, "nope", "u1", JSON.parse("null")).not_nil![0].should eq("unknown_update")

      sim.emit(EventType::UpdateAccepted, update_id: "u1", name: "adjust", input: {amount: 5}).settle
      update = sim.state.updates["u1"]
      update.status.should eq(UpdateStatus::Completed)
      update.result.to_json.should eq(%({"echo":{"amount":5},"seen":"scheduled"}))
      sim.types.last(2).should eq([EventType::UpdateAccepted, EventType::UpdateCompleted])
      sim.state.context["updates"]["adjust"]["echo"]["amount"].as_i.should eq(5) # visible to later steps

      JoobQPro::Workflows.replay(sim.events, flow).ok?.should be_true
    end

    it "replays a rejection, and notices when the validator now disagrees" do
      sim = Wf::Sim.new(flow).settle
      sim.emit(EventType::UpdateRejected, update_id: "u1", name: "adjust", input: {} of String => String, reason: "validation_failed", message: "amount required")
      JoobQPro::Workflows.replay(sim.events, flow).ok?.should be_true

      lenient = Wf.define(Wf.activity("a"), Step.signal("s", "go", ["a"]), updates: {"adjust" => UpdateHandler.new})
      JoobQPro::Workflows.replay(sim.events, lenient).divergence.not_nil!.kind.should eq(DivergenceKind::Mismatch)

      accepted = Wf::Sim.new(flow).settle
      accepted.emit(EventType::UpdateAccepted, update_id: "u2", name: "adjust", input: {amount: 1}).settle
      strict = Wf.define(Wf.activity("a"), Step.signal("s", "go", ["a"]),
        updates: {"adjust" => UpdateHandler.new(validate: "${update.input.never}")})
      JoobQPro::Workflows.replay(accepted.events, strict).divergence.not_nil!.reason.should contain("now rejects")
    end

    it "runs an activity for an update and answers with its output or its failure" do
      with_activity = Wf.define(Step.signal("s", "go"),
        updates: {"calc" => UpdateHandler.new(activity: "AddActivity", input: JSON.parse(%({"a":"${update.input.a}","b":2})), timeout_ms: 5_000_i64)})
      sim = Wf::Sim.new(with_activity).settle
      sim.emit(EventType::UpdateAccepted, update_id: "u1", name: "calc", input: {a: 1}).settle

      sid = "update:calc:u1"
      sim.dispatched.should eq([sid])
      sim.state.step(sid).status.should eq(StepStatus::Scheduled)
      sim.complete(sid, output: 3).settle
      sim.state.updates["u1"].result.should eq(JSON::Any.new(3_i64))

      sim.emit(EventType::UpdateAccepted, update_id: "u2", name: "calc", input: {a: 1}).settle
      sim.fail("update:calc:u2", type: "boom").settle
      sim.state.updates["u2"].status.should eq(UpdateStatus::Failed)
      JoobQPro::Workflows.replay(sim.events, with_activity).ok?.should be_true
    end

    it "settles open updates as failed when the run ends" do
      with_activity = Wf.define(Step.signal("s", "go"),
        updates: {"calc" => UpdateHandler.new(activity: "AddActivity", input: JSON.parse(%({"a":1,"b":2})))})
      sim = Wf::Sim.new(with_activity).settle
      sim.emit(EventType::UpdateAccepted, update_id: "u1", name: "calc", input: nil).settle
      sim.emit(EventType::WorkflowCancelRequested, reason: "stop").settle

      sim.state.status.should eq(WorkflowStatus::Cancelled)
      sim.state.updates["u1"].status.should eq(UpdateStatus::Failed)
      sim.state.updates["u1"].error.try(&.["type"].as_s).should eq("workflow_closed")
    end

    it "refuses updates once the run is unwinding or closed" do
      sim = Wf::Sim.new(flow).settle
      sim.emit(EventType::WorkflowCancelRequested, reason: "stop")
      Updates.rejection(flow, sim.state, "adjust", "u", JSON.parse(%({"amount":1}))).not_nil![0].should eq("workflow_unwinding")
      sim.settle
      Updates.rejection(flow, sim.state, "adjust", "u", JSON.parse(%({"amount":1}))).not_nil![0].should eq("workflow_closed")
    end

    it "uses registered validators" do
      Updates.validator("positive") { |input, _| input["n"]?.try(&.as_i?).try { |n| n > 0 } ? nil : "n must be positive" }
      definition = Wf.define(Step.signal("s", "go"), updates: {"u" => UpdateHandler.new(validator: "positive")})
      sim = Wf::Sim.new(definition).settle

      Updates.rejection(definition, sim.state, "u", "x", JSON.parse(%({"n":0}))).should eq({"validation_failed", "n must be positive"})
      Updates.rejection(definition, sim.state, "u", "x", JSON.parse(%({"n":2}))).should be_nil
    end
  end
end
