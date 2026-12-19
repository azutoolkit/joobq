require "./engine_support"

include JoobQPro::Workflows

# Continue-as-new, updates, migration and replay on the real engine (Redis, joobq queue).
describe "workflow lifecycle (real Redis, real joobq queue)" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  describe "continue-as-new" do
    it "chains fresh runs with carried input, linked by run ids, and answers with the last run's output" do
      loop_flow = Definition.new("loop", [
        Step.activity("work", "DoActivity", input: JSON.parse(%({"name":"${input.name}"}))),
      ], continue_as_new: ContinuePolicy.new(max_runs: 3)).validate! # the input is carried unchanged
      Wf.with_engine(loop_flow) do |_, client|
        id = client.start("loop", {name: "run-1"}, id: "chain")
        client.result(id, 15.seconds)["work"].as_s.should eq("run-1")

        runs = client.runs(id)
        runs.should eq(["chain", "chain--r2", "chain--r3"])
        client.describe("chain").status.should eq(WorkflowStatus::ContinuedAsNew)
        client.describe("chain").continued_to.should eq("chain--r2")
        client.describe("chain--r2").continued_from.should eq("chain")
        client.describe("chain--r3").status.should eq(WorkflowStatus::Completed)
        runs.each { |run| client.describe(run).root_id.should eq("chain") }
        client.describe("chain--r3").run.should eq(3)
        client.current_run(id).should eq("chain--r3")
        # each run starts a fresh history
        runs.each { |run| client.history(run).size.should be < 10 }
      end
    end

    it "carries unconsumed signals into the next run, and forwards signals sent to a closed run" do
      flow = Definition.new("sig", [Step.signal("first", "go")], continue_as_new: ContinuePolicy.new(max_runs: 2)).validate!

      Wf.with_engine(flow) do |_, client|
        id = client.start("sig", {a: 1}, id: "sig-1")
        client.signal(id, "keep", {k: 1}).should be_true # nobody waits for it
        client.signal(id, "go", {g: 1}).should be_true

        eventually { client.describe("sig-1").status.continued_as_new? }.should be_true
        eventually { Wf.store.exists?("sig-1--r2") && client.describe("sig-1--r2").status.running? }.should be_true
        second = client.describe("sig-1--r2")
        second.input.to_json.should eq(%({"a":1}))
        second.signals["keep"].map(&.to_json).should eq([%({"k":1})]) # carried, not lost
        second.signals["go"]?.should be_nil

        client.signal("sig-1", "go", {g: 2}).should be_true # the closed run passes it on
        client.result(id, 15.seconds)["first"].to_json.should eq(%({"g":2}))
      end
    end

    it "continues an open run on request, and refuses while an activity is in flight" do
      flow = Definition.new("manual", [Step.signal("wait", "go")]).validate!
      slow = Definition.new("slowone", [Step.new("s", StepKind::Activity, activity: "SlowActivity", input: JSON.parse(%({"ms":800})))]).validate!

      Wf.with_engine(flow, slow) do |_, client|
        id = client.start("manual", {n: 1}, id: "m")
        next_id = client.continue_as_new(id, {n: 2})
        next_id.should eq("m--r2")
        client.describe("m").status.should eq(WorkflowStatus::ContinuedAsNew)
        client.describe("m--r2").input.to_json.should eq(%({"n":2}))
        client.continue_as_new("m").should be_nil # closed

        busy = client.start("slowone")
        eventually { client.describe(busy).step("s").status.running? }.should be_true
        client.continue_as_new(busy).should be_nil
      end
    end

    it "heals a run that closed but whose successor was never started" do
      flow = Definition.new("heal", [Step.signal("wait", "go")]).validate!

      Wf.with_engine(flow) do |_, client|
        id = client.start("heal", nil, id: "h")
        # close the run by hand, as a crash right after the closing append would leave it
        Wf.store.modify(id) { |state, _| Store::Change.new([Continuations.event(state, state.input)]) }

        eventually { Wf.store.exists?("h--r2") }.should be_true # the orchestrator starts it
        client.current_run(id).should eq("h--r2")
      end
    end
  end

  describe "updates" do
    it "runs an activity for an update, answers synchronously, and applies an update id once" do
      flow = Definition.new("upd", [Step.signal("wait", "go")], updates: {
        "calc" => UpdateHandler.new(activity: "AddActivity", input: JSON.parse(%({"a":"${update.input.a}","b":"${update.input.b}"}))),
      }).validate!

      Wf.with_engine(flow) do |_, client|
        id = client.start("upd")
        outcome = client.update(id, "calc", {a: 1, b: 2}, update_id: "u-1", timeout: 10.seconds)
        outcome.status.should eq(UpdateStatus::Completed)
        outcome.result.to_json.should eq("3")

        again = client.update(id, "calc", {a: 1, b: 2}, update_id: "u-1", timeout: 10.seconds)
        again.result.to_json.should eq("3")
        Wf::Trace.count("add").should eq(1)

        types = client.history(id).map(&.type)
        types.select { |t| t.update_accepted? || t.update_completed? }.should eq([EventType::UpdateAccepted, EventType::UpdateCompleted])
        client.update_outcome(id, "u-1").not_nil!.completed?.should be_true
      end
    end

    it "rejects a failed validation without running anything, and records the rejection once" do
      flow = Definition.new("upd", [Step.signal("wait", "go")], updates: {
        "calc" => UpdateHandler.new(validate: "${update.input.a}", message: "a is required", activity: "AddActivity"),
      }).validate!

      Wf.with_engine(flow) do |_, client|
        id = client.start("upd")
        outcome = client.update(id, "calc", {b: 2}, update_id: "bad")
        outcome.rejected?.should be_true
        outcome.reason.should eq("validation_failed")
        outcome.message.should eq("a is required")
        client.update(id, "calc", {b: 2}, update_id: "bad").rejected?.should be_true
        client.update(id, "missing", nil).reason.should eq("unknown_update")

        Wf::Trace.count("add").should eq(0)
        client.history(id).count(&.type.update_rejected?).should eq(2) # "bad" once, "missing" once
        client.describe(id).status.should eq(WorkflowStatus::Running)
      end
    end

    it "answers from an expression, and later steps read the answer" do
      flow = Definition.new("steer", [
        Step.signal("go", "go"),
        Step.activity("use", "DoActivity", ["go"], input: JSON.parse(%({"name":"${updates.rename}"}))),
      ], updates: {"rename" => UpdateHandler.new}).validate!

      Wf.with_engine(flow) do |_, client|
        id = client.start("steer")
        client.update(id, "rename", "bob", timeout: 10.seconds).result.to_json.should eq(%("bob"))
        client.signal(id, "go")
        client.result(id, 10.seconds)["use"].as_s.should eq("bob")
      end
    end

    it "fails an update whose activity outlives its timeout, and times the caller out separately" do
      flow = Definition.new("slowupd", [Step.signal("wait", "go")], updates: {
        "slow" => UpdateHandler.new(activity: "SlowActivity", input: JSON.parse(%({"ms":2500})), timeout_ms: 300_i64),
      }).validate!

      Wf.with_engine(flow) do |_, client|
        id = client.start("slowupd")
        expect_raises(UpdateTimeout) { client.update(id, "slow", nil, update_id: "late", timeout: 100.milliseconds) }

        outcome = client.update(id, "slow", nil, update_id: "late", timeout: 10.seconds) # same update, now answered
        outcome.status.should eq(UpdateStatus::Failed)
        outcome.error.try(&.["type"].as_s).should eq("timeout")
        client.describe(id).status.should eq(WorkflowStatus::Running) # an update's failure does not fail the run
      end
    end

    it "settles an open update when the workflow is terminated or ends first, and rejects updates to a finished run" do
      flow = Definition.new("endupd", [Step.signal("wait", "go")], updates: {
        "slow" => UpdateHandler.new(activity: "SlowActivity", input: JSON.parse(%({"ms":2000}))),
        "echo" => UpdateHandler.new,
      }).validate!

      Wf.with_engine(flow) do |_, client|
        id = client.start("endupd")
        waiter = Channel(UpdateOutcome).new
        spawn { waiter.send(client.update(id, "slow", nil, update_id: "open", timeout: 10.seconds)) }
        eventually { client.describe(id).updates["open"]?.try(&.status.accepted?) || false }.should be_true

        client.cancel(id)
        outcome = waiter.receive
        outcome.status.should eq(UpdateStatus::Failed)
        outcome.error.try(&.["type"].as_s).should eq("workflow_closed")
        eventually { client.describe(id).closed? }.should be_true

        client.update(id, "echo", 1).reason.should eq("workflow_closed")
      end
    end
  end

  describe "versioning and migration" do
    old_flow = Definition.new("mig", [
      Step.signal("s1", "go1"),
      Step.activity("a", "DoActivity", ["s1"], input: JSON.parse(%({"name":"old"}))),
      Step.signal("s2", "go2", ["a"]),
    ]).validate!

    patched = Definition.new("mig", [
      Step.signal("s1", "go1"),
      Step.activity("a", "DoActivity", ["s1"], input: JSON.parse(%({"name":"old"})), gate: VersionGate.new("swap", max: 0)),
      Step.activity("b", "DoActivity", ["s1"], input: JSON.parse(%({"name":"new"})), gate: VersionGate.new("swap", min: 1)),
      Step.signal("s2", "go2", ["a", "b"]),
    ], changes: [Change.new("swap", 0, 1)]).validate!

    unpatched = Definition.new("mig", [
      Step.signal("s1", "go1"),
      Step.activity("b", "DoActivity", ["s1"], input: JSON.parse(%({"name":"new"}))),
      Step.signal("s2", "go2", ["b"]),
    ]).validate!

    it "moves an in-flight run onto patched code, which keeps it on the path it took; new runs take the new path" do
      Wf.with_engine(old_flow) do |worker, client|
        id = client.start("mig")
        client.signal(id, "go1")
        eventually { client.describe(id).step("s2").status.waiting? }.should be_true
        Wf::Trace.entries.should eq(["do:old"]) # `a` ran under the old code

        migration = client.migrate(id, patched)
        migration.migrated.should be_true
        migration.replay.ok?.should be_true
        client.history(id).map(&.type).should contain(EventType::DefinitionChanged)
        eventually { client.describe(id).step("b").status.skipped? }.should be_true # the new path is closed to this run

        client.signal(id, "go2")
        client.result(id, 10.seconds)
        Wf::Trace.entries.should eq(["do:old"])
        client.describe(id).def_hash.should eq(patched.hash_id)

        fresh = client.start("mig") # starts on the registered (patched) definition
        client.signal(fresh, "go1")
        client.signal(fresh, "go2")
        client.result(fresh, 10.seconds)
        Wf::Trace.entries.should eq(["do:old", "do:new"])
        client.describe(fresh).versions["swap"].should eq(1)

        client.replay(id).ok?.should be_true
        client.replay(fresh).ok?.should be_true
      end
    end

    it "refuses to migrate a run onto code that would have decided differently, unless forced" do
      Wf.with_engine(old_flow) do |_, client|
        id = client.start("mig")
        client.signal(id, "go1")
        eventually { client.describe(id).step("s2").status.waiting? }.should be_true

        migration = client.migrate(id, unpatched)
        migration.migrated.should be_false
        divergence = migration.replay.divergence.not_nil!
        divergence.kind.should eq(DivergenceKind::Mismatch)
        divergence.recorded.not_nil!.step_id.should eq("a")
        client.describe(id).def_hash.should eq(old_flow.hash_id)

        client.migrate(id, unpatched, force: true).migrated.should be_true
      end
    end

    it "replays a recorded run against the deployed code, and notices a change that is not safe" do
      Wf.with_engine(old_flow) do |_, client|
        id = client.start("mig")
        client.signal(id, "go1")
        client.signal(id, "go2")
        client.result(id, 10.seconds)

        client.replay(id).ok?.should be_true
        client.replay(id, patched).ok?.should be_true
        result = client.replay(id, unpatched)
        result.ok?.should be_false
        result.divergence.not_nil!.reason.should contain("StepScheduled")
        result.divergence.not_nil!.recorded.not_nil!.step_id.should eq("a")
        JSON.parse(result.to_json)["divergence"]["index"].as_i.should eq(result.divergence.not_nil!.index) # fit for the API
      end
    end
  end
end
