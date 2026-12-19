require "./support"

include JoobQPro::Workflows

describe Decider do
  describe "dependencies" do
    it "runs a chain in order and completes with the outputs" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a"), Wf.activity("b", ["a"])))

      sim.settle
      sim.dispatched.should eq(["a"])

      sim.complete("a", output: 1).settle
      sim.dispatched.should eq(["a", "b"])

      sim.complete("b", output: 2).settle
      sim.state.status.should eq(WorkflowStatus::Completed)
      sim.state.output.try(&.to_json).should eq(%({"a":1,"b":2}))
    end

    it "schedules independent branches together and joins on both" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a"), Wf.activity("b"), Wf.activity("join", ["a", "b"])))

      sim.settle
      sim.dispatched.sort.should eq(["a", "b"])

      sim.complete("a").settle
      sim.dispatched.should_not contain("join")
      sim.complete("b").settle
      sim.dispatched.should contain("join")
    end

    it "feeds earlier outputs and the workflow input into later steps" do
      step_b = Wf.activity("b", ["a"], input: JSON.parse(%({"order":"${input.order}","charge":"${steps.a.output}"})))
      sim = Wf::Sim.new(Wf.define(Wf.activity("a"), step_b), input: JSON.parse(%({"order":42})))

      sim.settle.complete("a", output: "ch_1").settle

      dispatch = sim.effects.compact_map(&.as?(Effect::Dispatch)).last
      dispatch.input.to_json.should eq(%({"order":42,"charge":"ch_1"}))
    end

    it "skips a step whose condition is false and moves on" do
      conditional = Wf.activity("opt", condition: "${input.go}")
      sim = Wf::Sim.new(Wf.define(conditional, Wf.activity("after", ["opt"])), input: JSON.parse(%({"go":false})))

      sim.settle
      sim.state.step("opt").status.should eq(StepStatus::Skipped)
      sim.dispatched.should eq(["after"])
    end

    it "does nothing once closed and is idempotent between events" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a")))
      sim.settle

      sim.decide.empty?.should be_true # a is in flight: nothing new to decide
      sim.complete("a").settle
      sim.decide.empty?.should be_true # closed
    end
  end

  describe "signals shared by several steps" do
    it "gives each waiting step a different payload, in order" do
      flow = Wf.define(Step.signal("first", "go"), Step.signal("second", "go"))
      sim = Wf::Sim.new(flow).settle
      sim.emit(EventType::SignalReceived, name: "go", payload: "A").emit(EventType::SignalReceived, name: "go", payload: "B").settle

      sim.state.step("first").output.should eq(JSON::Any.new("A"))
      sim.state.step("second").output.should eq(JSON::Any.new("B"))
      sim.state.signals["go"].should be_empty
    end
  end

  describe "timeouts" do
    it "gives every activity a default timeout so a lost worker cannot stall it" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a"))).settle

      sim.effects.select(Effect::Dispatch).first.timeout_ms.should eq(Decider::DEFAULT_START_TO_CLOSE_MS)
    end

    it "keeps an explicit timeout" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a", timeout_ms: 1234_i64))).settle

      sim.effects.select(Effect::Dispatch).first.timeout_ms.should eq(1234)
    end

    it "computes huge backoffs without overflowing" do
      policy = RetryPolicy.new(max_attempts: 200, initial_ms: 1000, backoff: 2.0, max_ms: 60_000)

      policy.delay_ms(150).should eq(60_000)
    end
  end

  describe "retries" do
    retry3 = RetryPolicy.new(max_attempts: 3, initial_ms: 1000, backoff: 2.0, non_retryable: ["Fatal"])

    it "waits for the retry timer, then runs the next attempt" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a", retry: retry3)))
      sim.settle.fail("a").settle

      timer = sim.effects.compact_map(&.as?(Effect::Timer)).last
      timer.timer_id.should eq("retry:a:2")
      timer.fire_at.should eq(sim.now + 1000)
      sim.state.step("a").status.should eq(StepStatus::RetryWait)
      sim.decide.empty?.should be_true # timer has not fired

      sim.emit(EventType::TimerFired, timer_id: "retry:a:2").settle
      sim.state.step("a").attempt.should eq(2)
      sim.state.step("a").status.should eq(StepStatus::Scheduled)
    end

    it "fails the workflow when attempts are exhausted" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a", retry: RetryPolicy.new(max_attempts: 1))))

      sim.settle.fail("a").settle

      sim.state.status.should eq(WorkflowStatus::Failed)
    end

    it "does not retry a non-retryable error" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a", retry: retry3)))

      sim.settle.fail("a", type: "Fatal").settle

      sim.state.status.should eq(WorkflowStatus::Failed)
      sim.types.should_not contain(EventType::StepRetrying)
    end

    it "retries a timed-out attempt like any other failure" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a", retry: retry3)))
      sim.settle.emit(EventType::StepTimedOut, "a", 1, kind: "start_to_close").settle

      sim.types.should contain(EventType::StepRetrying)
    end
  end

  describe "signals, timers and children" do
    it "completes a signal step with the payload, whether it arrives before or after" do
      signal = Step.new("wait", StepKind::Signal, signal: "approve")
      sim = Wf::Sim.new(Wf.define(signal))
      sim.settle
      sim.decide.empty?.should be_true

      sim.emit(EventType::SignalReceived, name: "approve", payload: {by: "ops"}).settle
      sim.state.status.should eq(WorkflowStatus::Completed)
      sim.state.step("wait").output.try(&.to_json).should eq(%({"by":"ops"}))

      early = Wf::Sim.new(Wf.define(Wf.activity("a"), Step.new("wait", StepKind::Signal, ["a"], signal: "go")))
      early.emit(EventType::SignalReceived, name: "go", payload: 1).settle.complete("a").settle
      early.state.status.should eq(WorkflowStatus::Completed)
    end

    it "asks for a deadline when a signal step has a wait limit" do
      signal = Step.new("wait", StepKind::Signal, signal: "approve", timeout_ms: 5000)
      sim = Wf::Sim.new(Wf.define(signal)).settle

      deadline = sim.effects.compact_map(&.as?(Effect::Deadline)).first
      {deadline.kind, deadline.at}.should eq({DeadlineKind::SignalWait, sim.now + 5000})
    end

    it "runs a timer step until its timer fires" do
      sim = Wf::Sim.new(Wf.define(Step.new("pause", StepKind::Timer, duration_ms: 2000))).settle

      sim.effects.compact_map(&.as?(Effect::Timer)).first.fire_at.should eq(sim.now + 2000)
      sim.decide.empty?.should be_true
      sim.emit(EventType::TimerFired, timer_id: "pause").settle
      sim.state.status.should eq(WorkflowStatus::Completed)
    end

    it "starts a child with a deterministic id and follows its result" do
      child = Step.new("ship", StepKind::ChildWorkflow, workflow: "shipment", input: JSON.parse(%({"to":"${input.addr}"})))
      sim = Wf::Sim.new(Wf.define(child), input: JSON.parse(%({"addr":"X"})), id: "order-9").settle

      effect = sim.effects.compact_map(&.as?(Effect::Child)).first
      effect.child_id.should eq("order-9/ship/1")
      effect.input.to_json.should eq(%({"to":"X"}))

      sim.emit(EventType::ChildWorkflowCompleted, "ship", status: "completed", output: {tracking: "T1"}).settle
      sim.state.status.should eq(WorkflowStatus::Completed)
    end

    it "fails the workflow when the child fails" do
      child = Step.new("ship", StepKind::ChildWorkflow, workflow: "shipment")
      sim = Wf::Sim.new(Wf.define(child)).settle

      sim.emit(EventType::ChildWorkflowCompleted, "ship", status: "failed").settle
      sim.state.status.should eq(WorkflowStatus::Failed)
    end
  end

  describe "compensation (saga)" do
    undo = ->(name : String) { Compensation.new("Undo#{name.capitalize}", JSON.parse(%({"of":"${steps.#{name}.output}"}))) }

    saga = -> do
      Wf.define(
        Wf.activity("a", compensate: undo.call("a")),
        Wf.activity("b", ["a"], compensate: undo.call("b")),
        Wf.activity("c", ["b"]))
    end

    it "undoes completed steps newest first, then fails the workflow" do
      sim = Wf::Sim.new(saga.call).settle
      sim.complete("a", output: "A").settle.complete("b", output: "B").settle
      sim.fail("c", type: "Fatal", retryable: false).settle

      sim.state.compensating.should be_true
      sim.dispatched.last.should eq("compensate:b")
      sim.effects.compact_map(&.as?(Effect::Dispatch)).last.input.to_json.should eq(%({"of":"B"}))

      sim.complete("compensate:b").settle
      sim.dispatched.last.should eq("compensate:a")

      sim.complete("compensate:a").settle
      sim.state.status.should eq(WorkflowStatus::Failed)
      sim.state.failure.try(&.["type"].as_s).should eq("Fatal")
      sim.dispatched.select(&.starts_with?("compensate:")).should eq(["compensate:b", "compensate:a"])
    end

    it "runs compensations one at a time" do
      sim = Wf::Sim.new(saga.call).settle
      sim.complete("a").settle.complete("b").settle.fail("c", retryable: false).settle

      sim.decide.empty?.should be_true # compensate:b is in flight; a must wait
      sim.dispatched.count(&.starts_with?("compensate:")).should eq(1)
    end

    it "reports an incomplete compensation when an undo fails" do
      sim = Wf::Sim.new(saga.call).settle
      sim.complete("a").settle.complete("b").settle.fail("c", retryable: false).settle

      sim.fail("compensate:b", type: "UndoBroke").settle

      sim.state.status.should eq(WorkflowStatus::Failed)
      sim.state.compensation_incomplete.should be_true
    end

    it "fails immediately when nothing needs undoing" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a"))).settle.fail("a", retryable: false).settle

      sim.types.should_not contain(EventType::CompensationStarted)
      sim.state.status.should eq(WorkflowStatus::Failed)
    end

    it "compensates on cancel and ends cancelled" do
      sim = Wf::Sim.new(saga.call).settle.complete("a", output: "A").settle
      sim.emit(EventType::WorkflowCancelRequested).settle
      sim.fail("b", retryable: false).settle # the in-flight step ends (failed: nothing to undo for it)

      sim.state.compensating.should be_true
      sim.complete("compensate:a").settle
      sim.state.status.should eq(WorkflowStatus::Cancelled)
    end

    it "waits for an in-flight step to finish, then undoes it, before ending" do
      sim = Wf::Sim.new(saga.call).settle.complete("a", output: "A").settle
      sim.emit(EventType::StepStarted, "b", 1)
      sim.emit(EventType::WorkflowCancelRequested).settle
      sim.complete("compensate:a").settle

      sim.state.status.should eq(WorkflowStatus::Running) # b is still executing

      sim.complete("b", output: "B").settle # it finished after all, so it must be undone too
      sim.dispatched.last.should eq("compensate:b")
      sim.complete("compensate:b").settle
      sim.state.status.should eq(WorkflowStatus::Cancelled)
    end

    it "does not close a failed workflow under a parallel branch that is still running" do
      flow = Wf.define(Wf.activity("slow", compensate: undo.call("slow")), Wf.activity("bad"))
      sim = Wf::Sim.new(flow).settle
      sim.emit(EventType::StepStarted, "slow", 1)
      sim.fail("bad", retryable: false).settle

      sim.state.status.should eq(WorkflowStatus::Running)
      sim.complete("slow", output: "S").settle
      sim.dispatched.last.should eq("compensate:slow")
      sim.complete("compensate:slow").settle
      sim.state.status.should eq(WorkflowStatus::Failed)
    end

    it "does not wait for a job that was queued but never started" do
      flow = Wf.define(Wf.activity("queued"), Wf.activity("bad"))
      sim = Wf::Sim.new(flow).settle.fail("bad", retryable: false).settle

      sim.state.status.should eq(WorkflowStatus::Failed)
    end

    it "gives up cleanly when a compensation times out" do
      sim = Wf::Sim.new(saga.call).settle.complete("a").settle.complete("b").settle.fail("c", retryable: false).settle
      sim.emit(EventType::StepTimedOut, "compensate:b", 1, kind: "start_to_close").settle

      sim.state.status.should eq(WorkflowStatus::Failed)
      sim.state.compensation_incomplete.should be_true
    end

    it "arms a schedule-to-start deadline and a default timeout for compensations" do
      sim = Wf::Sim.new(saga.call).settle.complete("a").settle.complete("b").settle.fail("c", retryable: false).settle

      dispatch = sim.effects.select(Effect::Dispatch).last
      dispatch.timeout_ms.should eq(Decider::DEFAULT_START_TO_CLOSE_MS)
      sim.effects.select(Effect::Deadline).last.kind.should eq(DeadlineKind::ScheduleToStart)
    end

    it "undoes completed steps when a workflow times out, then ends timed out" do
      sim = Wf::Sim.new(saga.call).settle.complete("a", output: "A").settle
      sim.emit(EventType::WorkflowCancelRequested, reason: "workflow timeout", trigger: "timeout").settle
      sim.fail("b", retryable: false).settle # the step that was in flight when time ran out

      sim.state.compensating.should be_true
      sim.state.unwind_trigger.should eq("timeout")
      sim.complete("compensate:a").settle
      sim.state.status.should eq(WorkflowStatus::TimedOut)
    end

    it "ends timed out at once when nothing needs undoing" do
      sim = Wf::Sim.new(Wf.define(Step.signal("wait", "go"))).settle
      sim.emit(EventType::WorkflowCancelRequested, trigger: "timeout").settle

      sim.types.should_not contain(EventType::CompensationStarted)
      sim.state.status.should eq(WorkflowStatus::TimedOut)
    end

    it "ends the way the first request asked, whatever asks after it" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a", compensate: undo.call("a")), Wf.activity("b", ["a"]))).settle
      sim.complete("a").settle.emit(EventType::StepStarted, "b", 1)
      sim.emit(EventType::WorkflowCancelRequested, trigger: "timeout")
      sim.emit(EventType::WorkflowCancelRequested, reason: "operator").settle
      sim.complete("compensate:a").settle
      sim.complete("b").settle

      sim.state.status.should eq(WorkflowStatus::TimedOut)
    end

    it "stops scheduling new steps after a cancel request" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a"), Wf.activity("b", ["a"]))).settle
      sim.emit(EventType::WorkflowCancelRequested).complete("a").settle

      sim.dispatched.should eq(["a"])
      sim.state.status.should eq(WorkflowStatus::Cancelled)
    end
  end

  describe "recovery" do
    it "re-derives the effects that should be running from state alone" do
      definition = Wf.define(Wf.activity("a"), Step.new("kid", StepKind::ChildWorkflow, ["a"], workflow: "w"))
      sim = Wf::Sim.new(definition).settle
      Decider.pending_effects(definition, sim.state).compact_map(&.as?(Effect::Dispatch)).map(&.step_id).should eq(["a"])

      sim.complete("a").settle
      Decider.pending_effects(definition, sim.state).compact_map(&.as?(Effect::Child)).map(&.child_id).should eq(["wf-1/kid/1"])
    end
  end

  describe "purity" do
    it "decides the same from a live fold and from a snapshot of it, even with null outputs" do
      flow = Wf.define(Wf.activity("a"), Wf.activity("b", ["a"]))
      sim = Wf::Sim.new(flow).settle.complete("a", output: nil).settle
      snapshot = State.from_json(sim.state.to_json)

      live = Decider.decide(flow, sim.state, 5_i64)
      restored = Decider.decide(flow, snapshot, 5_i64)

      restored.events.map(&.to_json).should eq(live.events.map(&.to_json))
      sim.complete("b").settle
      sim.state.output.try(&.to_json).should eq(%({"a":null,"b":null}))
    end

    it "does not change the state it is given" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a"), Wf.activity("b", ["a"]))).settle
      before = sim.state.to_json

      Decider.decide(Wf.define(Wf.activity("a"), Wf.activity("b", ["a"])), sim.state, 1_i64)

      sim.state.to_json.should eq(before)
    end

    it "stamps events with the decision time" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a")))
      Decider.decide(Wf.define(Wf.activity("a")), sim.state, 42_i64).events.map(&.ts).uniq.should eq([42_i64])
    end
  end

  describe State do
    it "is a deterministic fold that survives a JSON snapshot" do
      sim = Wf::Sim.new(Wf.define(Wf.activity("a"), Wf.activity("b", ["a"]))).settle.complete("a", output: 1).settle

      State.fold(sim.events).to_json.should eq(sim.state.to_json)
      State.from_json(sim.state.to_json).to_json.should eq(sim.state.to_json)
    end
  end
end
