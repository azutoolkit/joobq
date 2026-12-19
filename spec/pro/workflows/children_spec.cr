require "./engine_support"

include JoobQPro::Workflows

private def child_of(id : String, step : String = "kid") : String
  "#{id}/#{step}/1"
end

private def running?(client : Client, id : String, step : String) : Bool
  Wf.store.exists?(id) && client.describe(id).step(step).status.running?
end

# What a parent's ending (or stopping) does to the child workflows it leaves running, and what a workflow's own
# time limit does to it.
describe "child workflows and time limits (real Redis, real joobq queue)" do
  slow = ->(ms : Int32) { Step.activity("slow", "SlowActivity", input: JSON.parse(%({"ms":#{ms}}))) }

  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  describe "a parent that is stopped" do
    it "terminates the children of a terminated parent" do
      kid = Definition.new("kid", [slow.call(5000)]).validate!
      dad = Definition.new("dad", [Step.child("kid", "kid")]).validate!

      Wf.with_engine(kid, dad) do |_, client|
        id = client.start("dad")
        eventually { running?(client, child_of(id), "slow") }.should be_true

        client.terminate(id).should be_true

        eventually { client.describe(child_of(id)).status.terminated? }.should be_true
      end
    end

    it "terminates grandchildren too" do
      grandkid = Definition.new("grandkid", [slow.call(5000)]).validate!
      kid = Definition.new("kid", [Step.child("grandkid", "grandkid")]).validate!
      dad = Definition.new("dad", [Step.child("kid", "kid")]).validate!

      Wf.with_engine(grandkid, kid, dad) do |_, client|
        id = client.start("dad")
        eventually { running?(client, child_of(child_of(id), "grandkid"), "slow") }.should be_true

        client.terminate(id)

        eventually { client.describe(child_of(child_of(id), "grandkid")).status.terminated? }.should be_true
        client.describe(child_of(id)).status.should eq(WorkflowStatus::Terminated)
      end
    end

    it "cancels the children of a cancelled parent, and they undo their own work first" do
      kid = Definition.new("kid", [Wf.work("prepare", undo: true), Step.activity("slow", "SlowActivity",
        ["prepare"], input: JSON.parse(%({"ms":800})))]).validate!
      dad = Definition.new("dad", [Step.child("kid", "kid")]).validate!

      Wf.with_engine(kid, dad) do |_, client|
        id = client.start("dad")
        eventually { running?(client, child_of(id), "slow") }.should be_true

        client.cancel(id)

        eventually(10.seconds) { client.describe(child_of(id)).status.cancelled? }.should be_true
        eventually { client.describe(id).status.cancelled? }.should be_true
        Wf::Trace.entries.should contain("undo:prepare")
      end
    end

    it "cancels the children as soon as the parent is asked to stop, not when it finally ends" do
      kid = Definition.new("kid", [Step.signal("hold", "go")]).validate!
      dad = Definition.new("dad", [Step.child("kid", "kid"), slow.call(1500)]).validate!

      Wf.with_engine(kid, dad) do |_, client|
        id = client.start("dad")
        eventually { running?(client, id, "slow") && client.describe(child_of(id)).step("hold").status.waiting? }.should be_true

        client.cancel(id)

        eventually { client.describe(child_of(id)).status.cancelled? }.should be_true
        client.describe(id).status.running?.should be_true # still waiting for its activity to end
      end
    end

    it "cancels a child that is still running when its parent fails" do
      kid = Definition.new("kid", [slow.call(800)]).validate!
      dad = Definition.new("dad", [Step.child("kid", "kid"), Step.activity("boom", "BoomActivity")]).validate!

      Wf.with_engine(kid, dad) do |_, client|
        id = client.start("dad")

        expect_raises(WorkflowFailed) { client.result(id, 10.seconds) }
        eventually(10.seconds) { client.describe(child_of(id)).status.cancelled? }.should be_true
      end
    end

    it "stops the children of a workflow that ended while no orchestrator was running" do
      store = Wf.store
      definitions = DefinitionCache.new(store)
      client = Client.new(store, definitions)
      client.register(Definition.new("kid", [slow.call(5000)]).validate!)
      client.register(Definition.new("dad", [Step.child("kid", "kid")]).validate!)
      orchestrator = Orchestrator.new(store, definitions)

      id = client.start("dad")
      orchestrator.tick # dad starts its child
      orchestrator.tick # the child schedules its activity (no worker runs it)
      client.describe(child_of(id)).step("slow").status.scheduled?.should be_true

      client.terminate(id)
      store.redis.zscore(store.key("ready"), id).should_not be_nil # left for the pass that stops its children

      eventually { orchestrator.tick > 0; client.describe(child_of(id)).status.terminated? }.should be_true
      eventually { orchestrator.tick; store.redis.zscore(store.key("ready"), id).nil? }.should be_true
    end
  end

  describe "a workflow that runs out of time" do
    it "undoes its completed steps, then ends timed out" do
      # The reconciler looks at deadlines once a second, so the limit lands between 0.6 and 1.6 s after the start:
      # the activity must outlast that for the run to be timed out rather than completed.
      flow = Definition.new("flow", [Wf.work("a", undo: true), Step.activity("slow", "SlowActivity", ["a"],
        input: JSON.parse(%({"ms":3000})))], timeout_ms: 600_i64).validate!

      Wf.with_engine(flow) do |_, client|
        id = client.start("flow")

        expect_raises(WorkflowFailed) { client.result(id, 10.seconds) }

        state = client.describe(id)
        state.status.should eq(WorkflowStatus::TimedOut)
        state.compensation_incomplete.should be_false
        Wf::Trace.entries.should eq(["do:a", "slow", "undo:a"])
        client.history(id).map(&.type).should contain(EventType::CompensationStarted)
      end
    end

    it "ends at once when it is only waiting" do
      flow = Definition.new("flow", [Step.signal("approval", "approve")], timeout_ms: 300_i64).validate!

      Wf.with_engine(flow) do |_, client|
        id = client.start("flow")

        eventually { client.describe(id).status.timed_out? }.should be_true
        client.history(id).map(&.type).last(2).should eq([EventType::WorkflowCancelRequested, EventType::WorkflowTimedOut])
      end
    end

    it "cancels the children it leaves running" do
      kid = Definition.new("kid", [slow.call(3000)]).validate!
      dad = Definition.new("dad", [Step.child("kid", "kid")], timeout_ms: 600_i64).validate!

      Wf.with_engine(kid, dad) do |_, client|
        id = client.start("dad")

        eventually(10.seconds) { client.describe(id).status.timed_out? }.should be_true
        eventually(10.seconds) { client.describe(child_of(id)).status.cancelled? }.should be_true
      end
    end

    it "leaves a workflow that is already being cancelled to finish that" do
      store = Wf.store
      definitions = DefinitionCache.new(store)
      client = Client.new(store, definitions)
      client.register(Definition.new("flow", [Step.signal("approval", "approve")], timeout_ms: 1_i64).validate!)

      id = client.start("flow")
      client.cancel(id, "operator") # no orchestrator runs, so the workflow stays open and cancelling

      Reconciler.new(store, definitions).tick(Time.utc.to_unix_ms + 60_000)

      client.history(id).count(&.type.workflow_cancel_requested?).should eq(1)
      client.describe(id).cancel_trigger.should eq("cancel")
    end
  end
end
