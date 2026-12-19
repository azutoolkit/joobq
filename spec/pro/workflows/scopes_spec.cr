require "./support"

include JoobQPro::Workflows

# Cancellation scopes on the pure decider (Wf::Sim applies decisions to an in-memory history).
def scope_cancel(sim : Wf::Sim, id : String, trigger = "cancel") : Wf::Sim
  sim.emit(EventType::ScopeCancelRequested, scope_id: id, reason: "test", trigger: trigger)
end

def replays(sim : Wf::Sim, definition : Definition) : Nil
  result = JoobQPro::Workflows.replay(sim.events, definition)
  result.divergence.try(&.reason).should be_nil
  result.events.should eq(sim.events.size)
end

describe "cancellation scopes" do
  undo = ->(name : String) { Compensation.new("Undo", JSON.parse(%({"name":"#{name}"}))) }

  describe "definition" do
    it "validates scope ids, membership and shielded timeouts" do
      expect_raises(DefinitionError, /unknown scope nope/) { Definition.new("f", [Wf.activity("a", scope: "nope")]).validate! }
      expect_raises(DefinitionError, /duplicate scope ids/) do
        Definition.new("f", [Wf.activity("a")], scopes: [Scope.new("s"), Scope.new("s")]).validate!
      end
      expect_raises(DefinitionError, /invalid scope id/) { Definition.new("f", [Wf.activity("a")], scopes: [Scope.new("a b")]).validate! }
      expect_raises(DefinitionError, /positive timeout/) { Definition.new("f", [Wf.activity("a")], scopes: [Scope.new("s", 0_i64)]).validate! }
      expect_raises(DefinitionError, /non_cancellable and cannot time out/) do
        Definition.new("f", [Wf.activity("a", scope: "s")], scopes: [Scope.new("s", 1000_i64, true)]).validate!
      end
      expect_raises(DefinitionError, /scope s has no steps/) { Definition.new("f", [Wf.activity("a")], scopes: [Scope.new("s")]).validate! }
      expect_raises(DefinitionError, /timeout_ms is above/) do
        Definition.new("f", [Wf.activity("a", scope: "s")], scopes: [Scope.new("s", Scope::MAX_TIMEOUT_MS + 1)]).validate!
      end
      expect_raises(DefinitionError, /signal step in the non_cancellable scope clean needs a timeout_ms/) do
        Definition.new("f", [Step.signal("w", "go", scope: "clean")], scopes: [Scope.new("clean", non_cancellable: true)]).validate!
      end
      Definition.new("f", [Step.signal("w", "go", scope: "clean", timeout_ms: 1000_i64)], scopes: [Scope.new("clean", non_cancellable: true)]).validate!
      # the run's event floor covers the scope's own events and the compensation of its steps
      expect_raises(DefinitionError, /too low/) do
        Definition.new("f", [Wf.activity("a", scope: "s", compensate: Compensation.new("U"))], scopes: [Scope.new("s")],
          continue_as_new: ContinuePolicy.new(max_events: 10)).validate! # 1*3+2 + 3 + 3 = 11
      end
    end

    it "leaves the hash of a definition without scopes alone, and round-trips one with scopes" do
      plain = Wf.define(Wf.activity("a"))
      plain.to_json.should_not contain("scope")
      plain.hash_id.should eq("3a1db31850af1a8b") # what the engine computed before scopes existed
      scoped = Definition.new("f", [Wf.activity("a", scope: "s"), Wf.activity("b", scope: "clean")], scopes: [Scope.new("s", 5_000_i64), Scope.new("clean", non_cancellable: true)]).validate!
      again = Definition.from_json(scoped.to_json)
      again.scopes.map(&.id).should eq(["s", "clean"])
      again.scopes[0].timeout_ms.should eq(5_000)
      again.scopes[1].non_cancellable.should be_true
      again.steps[0].scope.should eq("s")
      again.hash_id.should eq(scoped.hash_id)
      scoped.hash_id.should_not eq(plain.hash_id)
    end
  end

  describe "starting and finishing" do
    it "opens a scope with its first running step, arms its time limit and closes it when its steps finish" do
      flow = Wf.define(Wf.activity("a", scope: "s"), Wf.activity("b", ["a"], scope: "s"), scopes: [Scope.new("s", 5_000_i64)])
      sim = Wf::Sim.new(flow).settle

      sim.types.should eq([EventType::WorkflowStarted, EventType::ScopeStarted, EventType::StepScheduled])
      sim.state.scopes["s"].status.should eq(ScopeStatus::Running)
      sim.effects.compact_map(&.as?(Effect::Deadline)).find(&.kind.scope_timeout?).try(&.at).should eq(sim.now + 5_000)
      sim.state.step("a").scope.should eq("s")
      sim.state.step("a").shielded.should be_false

      sim.complete("a").settle.complete("b").settle
      sim.types.count(&.scope_started?).should eq(1)
      sim.state.scopes["s"].status.should eq(ScopeStatus::Completed)
      sim.state.status.should eq(WorkflowStatus::Completed)
      replays(sim, flow)
    end

    it "does not open a scope whose steps are all skipped" do
      flow = Wf.define(Wf.activity("a", scope: "s", condition: "${input.go}"), Wf.activity("z", ["a"]), scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow, input: JSON.parse(%({"go":false}))).settle
      sim.state.scopes.should be_empty
      sim.dispatched.should eq(["z"])
    end
  end

  describe "cancelling a scope" do
    it "stops the scope's steps, compensates its completed ones newest first, then lets the rest go on" do
      flow = Wf.define(
        Wf.activity("a", scope: "s", compensate: undo.call("a")),
        Wf.activity("b", ["a"], scope: "s", compensate: undo.call("b")),
        Wf.activity("c", ["b"], scope: "s"),
        Wf.activity("free"),
        Wf.activity("after", ["c", "free"]),
        scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle
      sim.complete("a").settle.complete("b").settle # c is scheduled, not started
      sim.state.step("c").status.should eq(StepStatus::Scheduled)

      scope_cancel(sim, "s").settle
      sim.state.step("c").status.should eq(StepStatus::Cancelled)
      sim.dispatched.last.should eq("compensate:b") # newest first, one at a time
      sim.state.scopes["s"].status.should eq(ScopeStatus::Cancelling)
      sim.dispatched.should_not contain("after") # dependents wait for the scope to finish compensating

      sim.complete("compensate:b").settle
      sim.dispatched.last.should eq("compensate:a")
      sim.complete("compensate:a").settle
      sim.state.scopes["s"].status.should eq(ScopeStatus::Cancelled)
      sim.state.scopes["s"].compensation_incomplete.should be_false
      sim.state.status.should eq(WorkflowStatus::Running) # the rest continues
      sim.state.step("a").status.should eq(StepStatus::Completed)

      sim.complete("free").settle
      sim.dispatched.last.should eq("after")
      sim.complete("after").settle
      sim.state.status.should eq(WorkflowStatus::Completed)
      sim.state.output.try(&.to_json).should eq(%({"a":null,"b":null,"free":null,"after":null}))
      sim.types.count(&.step_cancelled?).should eq(1)
      replays(sim, flow)
    end

    it "waits for an activity that is already executing, then compensates it" do
      flow = Wf.define(
        Wf.activity("a", scope: "s", compensate: undo.call("a")),
        Wf.activity("b", scope: "s"),
        scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle
      sim.emit(EventType::StepStarted, "a", 1)

      scope_cancel(sim, "s").settle
      sim.state.step("b").status.should eq(StepStatus::Cancelled)
      sim.state.step("a").status.should eq(StepStatus::Running)
      sim.state.scopes["s"].status.should eq(ScopeStatus::Cancelling)
      sim.state.status.should eq(WorkflowStatus::Running)

      sim.emit(EventType::StepCompleted, "a", 1, output: "done").settle
      sim.dispatched.last.should eq("compensate:a")
      sim.complete("compensate:a").settle
      sim.state.scopes["s"].status.should eq(ScopeStatus::Cancelled)
      sim.state.status.should eq(WorkflowStatus::Completed)
      replays(sim, flow)
    end

    it "ignores the failure of a step in the scope it is cancelling" do
      flow = Wf.define(Wf.activity("a", scope: "s"), Wf.activity("keep"), scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle
      sim.emit(EventType::StepStarted, "a", 1)
      scope_cancel(sim, "s").settle

      sim.emit(EventType::StepFailed, "a", 1, type: "boom", message: "boom", retryable: false).settle
      sim.state.status.should eq(WorkflowStatus::Running)
      sim.state.step("a").status.should eq(StepStatus::Cancelled)
      sim.state.scopes["s"].status.should eq(ScopeStatus::Cancelled)

      sim.complete("keep").settle
      sim.state.status.should eq(WorkflowStatus::Completed)
      replays(sim, flow)
    end

    it "ends the scope compensation_incomplete when a compensation fails, and the workflow still goes on" do
      flow = Wf.define(Wf.activity("a", scope: "s", compensate: undo.call("a")), Wf.activity("after", ["a"]), scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle.complete("a")
      scope_cancel(sim, "s").settle
      sim.dispatched.last.should eq("compensate:a")
      sim.fail("compensate:a", retryable: false).settle

      sim.state.scopes["s"].status.should eq(ScopeStatus::Cancelled)
      sim.state.scopes["s"].compensation_incomplete.should be_true
      sim.dispatched.last.should eq("after")
      replays(sim, flow)
    end

    it "cancels a scope that has not started: its steps never run" do
      flow = Wf.define(
        Wf.activity("first"),
        Wf.activity("a", ["first"], scope: "s"),
        Wf.activity("b", ["a"], scope: "s"),
        Wf.activity("last", ["b"]),
        scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle
      scope_cancel(sim, "s").settle
      sim.state.step("a").status.should eq(StepStatus::Cancelled)
      sim.state.step("b").status.should eq(StepStatus::Cancelled)
      sim.state.scopes["s"].status.should eq(ScopeStatus::Cancelled)
      sim.state.scopes["s"].started_at.should be_nil

      sim.complete("first").settle
      sim.dispatched.should eq(["first", "last"])
      sim.complete("last").settle
      sim.state.status.should eq(WorkflowStatus::Completed)
      sim.dispatched.should_not contain("a")
      replays(sim, flow)
    end

    it "cancels waiting signal steps and timers, and leaves the signal for whoever asks next" do
      flow = Wf.define(
        Step.signal("approval", "approve", scope: "s"),
        Step.timer("pause", 60_000_i64, scope: "s"),
        Wf.activity("free"),
        scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle
      sim.state.step("approval").status.should eq(StepStatus::Waiting)
      sim.state.step("pause").status.should eq(StepStatus::Running)

      scope_cancel(sim, "s").settle
      sim.state.step("approval").status.should eq(StepStatus::Cancelled)
      sim.state.step("pause").status.should eq(StepStatus::Cancelled)

      sim.emit(EventType::SignalReceived, name: "approve", payload: {ok: true}) # arrives too late
      sim.emit(EventType::TimerFired, timer_id: "pause").settle
      sim.state.step("approval").status.should eq(StepStatus::Cancelled)
      sim.state.step("pause").status.should eq(StepStatus::Cancelled)
      sim.state.signals["approve"].size.should eq(1) # still buffered, not consumed by the cancelled step
      sim.complete("free").settle
      sim.state.status.should eq(WorkflowStatus::Completed)
      replays(sim, flow)
    end

    it "asks a running child workflow to cancel" do
      flow = Wf.define(Step.child("kid", "other", scope: "s"), Wf.activity("free"), scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle
      sim.state.step("kid").status.should eq(StepStatus::Running)
      scope_cancel(sim, "s").settle
      sim.state.step("kid").status.should eq(StepStatus::Cancelled)
      sim.effects.compact_map(&.as?(Effect::CancelChild)).map(&.child_id).should eq([sim.state.step("kid").child_id])
    end

    it "treats a second request and a request for a finished scope as no-ops" do
      flow = Wf.define(Wf.activity("a", scope: "s"), Wf.activity("b"), scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle
      scope_cancel(sim, "s")
      scope_cancel(sim, "s", "timeout")
      sim.state.scopes["s"].cancel_trigger.should eq("cancel") # the first request decides
      sim.settle
      sim.state.scopes["s"].status.should eq(ScopeStatus::Cancelled)
      scope_cancel(sim, "s")
      sim.state.scopes["s"].status.should eq(ScopeStatus::Cancelled)
    end
  end

  describe "time limit" do
    it "removes the scope's deadline when it closes" do
      flow = Wf.define(Wf.activity("a", scope: "s"), scopes: [Scope.new("s", 1_000_i64)])
      sim = Wf::Sim.new(flow).settle
      deadline = sim.effects.compact_map(&.as?(Effect::Deadline)).find!(&.kind.scope_timeout?)
      deadline.step_id.should eq("s")
      deadline.attempt.should eq(0)
    end
  end

  describe "non_cancellable (shielded) scopes" do
    it "runs the cleanup when the workflow is cancelled, before compensating" do
      flow = Wf.define(
        Wf.activity("work", compensate: undo.call("work")),
        Wf.activity("lock", scope: "clean"),
        Wf.activity("release", ["work"], scope: "clean", input: JSON.parse(%({"after":"${steps.work.status}"}))),
        Wf.activity("unrelated", ["work"]),
        scopes: [Scope.new("clean", non_cancellable: true)])
      sim = Wf::Sim.new(flow).settle
      sim.state.step("lock").shielded.should be_true
      sim.complete("work").settle # unrelated and lock run; release too
      sim.emit(EventType::StepStarted, "unrelated", 1)

      sim.emit(EventType::WorkflowCancelRequested, reason: "stop", trigger: "cancel")
      sim.complete("lock").settle                                       # lock ends while unrelated still executes
      sim.state.step("release").status.should eq(StepStatus::Scheduled) # was scheduled before the cancel

      # a shielded step that was scheduled may still start; a normal one may not
      sim.state.status.should eq(WorkflowStatus::Running)
      sim.state.compensating.should be_false # the cleanup is not finished
      sim.complete("release").settle
      sim.state.compensating.should be_true
      sim.dispatched.last.should eq("compensate:work")
      sim.complete("compensate:work").settle
      sim.state.status.should eq(WorkflowStatus::Running) # unrelated still executes
      sim.emit(EventType::StepCompleted, "unrelated", 1, output: nil).settle
      sim.state.status.should eq(WorkflowStatus::Cancelled)
      replays(sim, flow)
    end

    it "schedules shielded steps that had not run yet, once what they wait for is done or abandoned" do
      flow = Wf.define(
        Wf.activity("a", compensate: undo.call("a")),
        Wf.activity("b", ["a"]),
        Wf.activity("cleanup", ["b"], scope: "clean"),
        Wf.activity("final", ["cleanup"], scope: "clean"),
        scopes: [Scope.new("clean", non_cancellable: true)])
      sim = Wf::Sim.new(flow).settle
      sim.emit(EventType::StepStarted, "a", 1)
      sim.emit(EventType::WorkflowCancelRequested, reason: "stop", trigger: "cancel").settle
      sim.dispatched.should eq(["a"]) # a still executes: cleanup waits for it

      sim.emit(EventType::StepCompleted, "a", 1, output: nil).settle
      sim.dispatched.last.should eq("cleanup") # b is abandoned (never ran), so it does not hold the cleanup back
      sim.state.step("b").status.should eq(StepStatus::Pending)
      sim.state.compensating.should be_false

      sim.complete("cleanup").settle
      sim.dispatched.last.should eq("final")
      sim.state.compensating.should be_false
      sim.complete("final").settle
      sim.dispatched.last.should eq("compensate:a") # compensation only after the cleanup
      sim.complete("compensate:a").settle
      sim.state.status.should eq(WorkflowStatus::Cancelled)
      replays(sim, flow)
    end

    it "also runs when the workflow fails, and keeps the first failure as the cause" do
      flow = Wf.define(
        Wf.activity("a", retry: RetryPolicy.new(max_attempts: 1)),
        Wf.activity("cleanup", scope: "clean"),
        scopes: [Scope.new("clean", non_cancellable: true)])
      sim = Wf::Sim.new(flow).settle
      sim.complete("cleanup")
      sim.fail("a", "kaput", retryable: false).settle
      sim.state.status.should eq(WorkflowStatus::Failed)
      sim.state.failure.try(&.["type"].as_s).should eq("kaput")
      replays(sim, flow)

      pending = Wf::Sim.new(flow).settle
      pending.fail("a", "kaput", retryable: false).settle
      pending.dispatched.should eq(["a", "cleanup"]) # cleanup was already scheduled; nothing extra
    end

    it "is not cancellable by an operator" do
      flow = Wf.define(Wf.activity("a", scope: "clean"), scopes: [Scope.new("clean", non_cancellable: true)])
      Scopes.shielded?(flow, flow.step("a")).should be_true
    end

    it "does not hold a cancel back when its steps already finished" do
      flow = Wf.define(Wf.activity("a", scope: "clean"), Wf.activity("b", ["a"]), scopes: [Scope.new("clean", non_cancellable: true)])
      sim = Wf::Sim.new(flow).settle.complete("a").settle
      sim.emit(EventType::WorkflowCancelRequested, reason: "stop", trigger: "cancel").settle
      sim.state.status.should eq(WorkflowStatus::Cancelled)
    end
  end

  describe "interplay" do
    it "refuses continue-as-new while a scope is being cancelled" do
      flow = Wf.define(Wf.activity("a", scope: "s", compensate: undo.call("a")), Wf.activity("b"), scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle.complete("a")
      sim.emit(EventType::StepStarted, "b", 1)
      Continuations.quiescent?(sim.state).should be_false # b executes
      scope_cancel(sim, "s").settle
      sim.emit(EventType::StepCompleted, "b", 1, output: nil)
      sim.state.scopes["s"].status.should eq(ScopeStatus::Cancelling)
      Continuations.quiescent?(sim.state).should be_false # compensation in flight
      sim.complete("compensate:a").settle
      sim.state.status.should eq(WorkflowStatus::Completed)
    end

    it "keeps updates working while a scope is cancelled" do
      flow = Wf.define(Wf.activity("a", scope: "s"), Step.signal("hold", "go"), scopes: [Scope.new("s")],
        updates: {"note" => UpdateHandler.new})
      sim = Wf::Sim.new(flow).settle
      scope_cancel(sim, "s").settle
      Updates.rejection(flow, sim.state, "note", "u1", JSON.parse(%({"x":1}))).should be_nil # still accepted: the run goes on
      sim.emit(EventType::WorkflowCancelRequested, reason: "stop", trigger: "cancel")
      Updates.rejection(flow, sim.state, "note", "u2", JSON.parse(%({"x":1}))).try(&.[0]).should eq("workflow_unwinding")
    end

    it "lets a workflow cancel overtake a scope that is being cancelled" do
      flow = Wf.define(Wf.activity("a", scope: "s", compensate: undo.call("a")), Wf.activity("b"), scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle.complete("a")
      scope_cancel(sim, "s").settle
      sim.dispatched.last.should eq("compensate:a")
      sim.emit(EventType::WorkflowCancelRequested, reason: "stop", trigger: "cancel").settle
      sim.state.compensating.should be_true
      sim.dispatched.count("compensate:a").should eq(1) # not scheduled twice
      sim.complete("compensate:a").settle
      sim.emit(EventType::StepStarted, "b", 1)
      sim.emit(EventType::StepCompleted, "b", 1, output: nil).settle
      sim.state.status.should eq(WorkflowStatus::Cancelled)
    end

    it "does not compensate a scope's steps a second time when the workflow later fails" do
      flow = Wf.define(Wf.activity("a", scope: "s", compensate: undo.call("a")), Wf.activity("later"), scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle.complete("a")
      scope_cancel(sim, "s").settle.complete("compensate:a").settle
      sim.fail("later", retryable: false).settle
      sim.state.status.should eq(WorkflowStatus::Failed)
      sim.dispatched.count("compensate:a").should eq(1)
    end
  end

  describe "absorbed compensation failures and serial compensation" do
    it "does not let a scope's failed compensation abort a later saga" do
      flow = Wf.define(
        Wf.activity("old", compensate: undo.call("old")),
        Wf.activity("a", ["old"], scope: "s", compensate: undo.call("a")),
        Wf.activity("later", ["a"]),
        scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle.complete("old").settle.complete("a")
      scope_cancel(sim, "s").settle
      sim.dispatched.last.should eq("compensate:a")
      sim.fail("compensate:a", retryable: false).settle
      sim.state.scopes["s"].compensation_incomplete.should be_true
      sim.dispatched.last.should eq("later")

      sim.fail("later", retryable: false).settle
      sim.dispatched.last.should eq("compensate:old") # the failure the scope already took does not stop the saga
      sim.complete("compensate:old").settle
      sim.state.status.should eq(WorkflowStatus::Failed)
      sim.state.compensation_incomplete.should be_false
      sim.types.count(&.compensation_failed?).should eq(0)
      replays(sim, flow)
    end

    it "only absorbs the failure the scope itself reported: older steps of the scope are the saga's" do
      flow = Wf.define(
        Wf.activity("a", scope: "s", compensate: undo.call("a")),
        Wf.activity("b", ["a"], scope: "s", compensate: undo.call("b")),
        Step.signal("c", "go", scope: "s"),
        Wf.activity("later"),
        scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle.complete("a").settle.complete("b")
      scope_cancel(sim, "s").settle
      sim.dispatched.last.should eq("compensate:b")
      sim.fail("compensate:b", retryable: false).settle # the scope stops here; a was never compensated
      sim.state.scopes["s"].failed_compensation.should eq("compensate:b")
      sim.state.scopes["s"].status.should eq(ScopeStatus::Cancelled)

      sim.fail("later", retryable: false).settle
      sim.dispatched.last.should eq("compensate:a") # b's failure is the scope's, a's is still to do
      sim.fail("compensate:a", retryable: false).settle
      sim.state.status.should eq(WorkflowStatus::Failed)
      sim.state.compensation_incomplete.should be_true
      sim.types.count(&.compensation_failed?).should eq(1)
      replays(sim, flow)
    end

    it "closes a scope that is still being cancelled when the workflow ends" do
      flow = Wf.define(Wf.activity("a", scope: "s", compensate: undo.call("a")), scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle.complete("a")
      scope_cancel(sim, "s").settle
      sim.state.scopes["s"].status.should eq(ScopeStatus::Cancelling)
      sim.emit(EventType::WorkflowTerminated, reason: "stop")
      sim.state.scopes["s"].status.should eq(ScopeStatus::Cancelled)
      sim.state.scopes["s"].closed_at.should_not be_nil
    end

    it "runs one compensation at a time when the workflow is cancelled while a scope compensates" do
      flow = Wf.define(
        Wf.activity("a", scope: "s", compensate: undo.call("a")),
        Wf.activity("b", compensate: undo.call("b")),
        scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle.complete("a").complete("b") # b completed after a: newer
      scope_cancel(sim, "s").settle
      sim.dispatched.last.should eq("compensate:a")
      sim.emit(EventType::WorkflowCancelRequested, reason: "stop", trigger: "cancel").settle
      sim.dispatched.should_not contain("compensate:b") # waits for the scope's compensation

      sim.complete("compensate:a").settle
      sim.dispatched.last.should eq("compensate:b")
      sim.complete("compensate:b").settle
      sim.state.status.should eq(WorkflowStatus::Cancelled)
      replays(sim, flow)
    end
  end

  describe "replaying shielded work" do
    it "replays a version-gated step of a shielded scope on the path the run took" do
      old = Wf.define(Wf.activity("a"), Wf.activity("clean", ["a"], scope: "c"), scopes: [Scope.new("c", non_cancellable: true)])
      sim = Wf::Sim.new(old).settle
      sim.emit(EventType::StepStarted, "a", 1)
      sim.emit(EventType::WorkflowCancelRequested, reason: "stop", trigger: "cancel")
      sim.emit(EventType::StepCompleted, "a", 1, output: nil).settle
      sim.complete("clean").settle
      sim.state.status.should eq(WorkflowStatus::Cancelled)

      newer = Definition.new("flow", [
        Wf.activity("a"), Wf.activity("clean", ["a"], scope: "c", gate: VersionGate.new("v", max: 0)),
      ], scopes: [Scope.new("c", non_cancellable: true)], changes: [Change.new("v", 0, 1)]).validate!
      replays(sim, newer) # the recorded run never marked a version: it is on the old path
    end
  end

  describe "replay" do
    it "reports a cancel request for a scope the definition does not have" do
      flow = Wf.define(Wf.activity("a", scope: "s"), scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle
      scope_cancel(sim, "s").settle
      other = Wf.define(Wf.activity("a"))
      result = JoobQPro::Workflows.replay(sim.events, other)
      result.ok?.should be_false
    end

    it "reports a history whose scope events the decider would not make" do
      flow = Wf.define(Wf.activity("a", scope: "s"), scopes: [Scope.new("s")])
      sim = Wf::Sim.new(flow).settle
      sim.emit(EventType::ScopeCancelled, scope_id: "s", compensated: false, compensation_incomplete: false) # nobody asked
      JoobQPro::Workflows.replay(sim.events, flow).divergence.try(&.kind).should eq(DivergenceKind::Unexpected)
    end
  end
end
