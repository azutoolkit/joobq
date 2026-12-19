require "./engine_support"

include JoobQPro::Workflows

module Wf
  # Notes whether the engine told it to stop, then waits for it for up to `ms`.
  class WatchActivity
    def perform(input : JSON::Any, ctx : JoobQPro::Workflows::ActivityContext) : String
      Trace.add("watch:start")
      deadline = Time.instant + input["ms"].as_i.milliseconds
      until ctx.cancel_requested? || Time.instant >= deadline
        sleep 20.milliseconds
      end
      Trace.add("watch:#{ctx.cancel_requested? ? "stopped" : "ran-out"}")
      "watched"
    end
  end

  # Records what `cancel_requested?` says when it starts.
  class ProbeActivity
    def perform(input : JSON::Any, ctx : JoobQPro::Workflows::ActivityContext) : String
      Trace.add("probe:#{input["name"]}:#{ctx.cancel_requested?}")
      "probed"
    end
  end

  JoobQPro::Workflows.register_activity(Wf::WatchActivity)
  JoobQPro::Workflows.register_activity(Wf::ProbeActivity)
end

describe "cancellation scopes (real Redis, real joobq queue)" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "cancels one scope while the rest of the workflow finishes, compensating the scope and signalling the activity" do
    flow = Definition.new("scoped", [
      Wf.work("a", undo: true, scope: "s"),
      Step.new("watch", StepKind::Activity, ["a"], activity: "WatchActivity", input: JSON.parse(%({"ms":20000})), scope: "s"),
      Wf.work("free"),
      Wf.work("done", ["watch", "free"]),
    ], scopes: [Scope.new("s")], updates: {"note" => UpdateHandler.new}).validate!

    Wf.with_engine(flow) do |_, client|
      id = client.start("scoped", nil, id: "sc-1")
      eventually { client.describe(id).step("watch").status.running? }.should be_true

      client.cancel_scope(id, "s", "no longer needed").should be_true
      client.cancel_scope(id, "s").should be_false # already being cancelled

      # the rest keeps working: an update is answered while the scope winds down
      client.update(id, "note", {x: 1}, timeout: 10.seconds).status.should eq(UpdateStatus::Completed)

      client.result(id, 20.seconds)["a"].as_s.should eq("a")
      state = client.describe(id)
      state.status.should eq(WorkflowStatus::Completed)
      state.scopes["s"].status.should eq(ScopeStatus::Cancelled)
      state.scopes["s"].cancel_reason.should eq("no longer needed")
      state.step("watch").status.should eq(StepStatus::Completed) # it was executing: waited for, and it stopped by itself
      Wf::Trace.entries.should contain("watch:stopped")
      Wf::Trace.count("undo:a").should eq(1) # the scope's completed step was compensated
      state.compensations["compensate:a"].status.should eq(StepStatus::Completed)
      client.history(id).map(&.type).count(&.scope_cancel_requested?).should eq(1)

      client.replay(id).ok?.should be_true
      client.cancel_scope(id, "s").should be_false # closed
    end
  end

  it "cancels a scope at its time limit" do
    flow = Definition.new("limited", [
      Step.signal("approval", "approve", scope: "s"),
      Wf.work("free"),
      Wf.work("after", ["approval", "free"]),
    ], scopes: [Scope.new("s", 300_i64)]).validate!

    Wf.with_engine(flow) do |_, client|
      id = client.start("limited")
      client.result(id, 20.seconds)["after"].as_s.should eq("after")
      state = client.describe(id)
      state.scopes["s"].status.should eq(ScopeStatus::Cancelled)
      state.scopes["s"].cancel_trigger.should eq("timeout")
      state.step("approval").status.should eq(StepStatus::Cancelled)
      client.history(id).find(&.type.scope_cancel_requested?).not_nil!.data["trigger"].as_s.should eq("timeout")
      client.replay(id).ok?.should be_true
    end
  end

  it "does not cancel a scope that finished before its time limit" do
    flow = Definition.new("quick", [Wf.work("a", scope: "s"), Step.signal("hold", "go", ["a"])],
      scopes: [Scope.new("s", 400_i64)]).validate!

    Wf.with_engine(flow) do |_, client|
      id = client.start("quick")
      eventually { client.describe(id).scopes["s"]?.try(&.status.completed?) || false }.should be_true
      # closing the scope took its time limit away, so a reconciler round long after the limit finds nothing to cancel
      deadlines = Wf.store.redis.zrange(Wf.store.key("deadlines"), 0, -1).map(&.to_s)
      deadlines.none?(&.includes?("|s|0|scope_timeout")).should be_true
      Reconciler.new(Wf.store, DefinitionCache.new(Wf.store)).tick(Time.utc.to_unix_ms + 3_600_000)
      client.describe(id).scopes["s"].status.should eq(ScopeStatus::Completed)
      client.history(id).map(&.type).count(&.scope_cancel_requested?).should eq(0)
    end
  end

  it "refuses unknown and non_cancellable scopes, and unknown workflows" do
    flow = Definition.new("guarded", [Step.signal("hold", "go", scope: "clean", timeout_ms: 60_000_i64)], scopes: [Scope.new("clean", non_cancellable: true)]).validate!
    Wf.with_engine(flow) do |_, client|
      id = client.start("guarded")
      expect_raises(ScopeError, /no scope nope/) { client.cancel_scope(id, "nope") }
      expect_raises(ScopeError, /non_cancellable/) { client.cancel_scope(id, "clean") }
      expect_raises(WorkflowNotFound) { client.cancel_scope("missing", "clean") }
    end
  end

  it "runs the cleanup of a non_cancellable scope when the workflow is cancelled" do
    flow = Definition.new("shielded", [
      Step.signal("go", "go"),
      Step.new("cleanup", StepKind::Activity, ["go"], activity: "ProbeActivity", input: JSON.parse(%({"name":"cleanup"})), scope: "clean"),
      Wf.work("normal", ["go"]),
    ], scopes: [Scope.new("clean", non_cancellable: true)]).validate!

    Wf.with_engine(flow) do |_, client|
      id = client.start("shielded", nil, id: "sh-1")
      eventually { client.describe(id).step("go").status.waiting? }.should be_true
      client.cancel(id).should be_true
      expect_raises(WorkflowFailed) { client.result(id, 20.seconds) }

      state = client.describe(id)
      state.status.should eq(WorkflowStatus::Cancelled)
      state.step("cleanup").status.should eq(StepStatus::Completed)
      state.step("cleanup").shielded.should be_true
      Wf::Trace.entries.should contain("probe:cleanup:false") # told nothing: it must finish
      Wf::Trace.entries.should_not contain("do:normal")       # an ordinary step never started
      client.replay(id).ok?.should be_true
    end
  end

  it "leaves a child workflow in a non_cancellable scope alone when the parent is cancelled" do
    slow_kid = Definition.new("slowkid", [Step.new("s", StepKind::Activity, activity: "SlowActivity", input: JSON.parse(%({"ms":900})))]).validate!
    parent = Definition.new("shieldparent", [
      Step.signal("go", "go"),
      Step.child("cleanup", "slowkid", scope: "clean"),
    ], scopes: [Scope.new("clean", non_cancellable: true)]).validate!

    Wf.with_engine(slow_kid, parent) do |_, client|
      id = client.start("shieldparent", nil, id: "shp")
      eventually { client.describe(id).step("cleanup").status.running? }.should be_true
      client.cancel(id).should be_true
      expect_raises(WorkflowFailed) { client.result(id, 20.seconds) }

      client.describe(id).status.should eq(WorkflowStatus::Cancelled)
      client.describe(id).step("cleanup").status.should eq(StepStatus::Completed)
      client.describe("shp/cleanup/1").status.should eq(WorkflowStatus::Completed) # it was never asked to stop
      client.replay(id).ok?.should be_true
    end
  end

  it "cancels a child workflow that runs in the scope" do
    kid = Definition.new("kid", [Step.signal("wait", "go")]).validate!
    parent = Definition.new("parent", [
      Step.child("child", "kid", scope: "s"),
      Wf.work("free"),
      Wf.work("after", ["child", "free"]),
    ], scopes: [Scope.new("s")]).validate!

    Wf.with_engine(kid, parent) do |_, client|
      id = client.start("parent", nil, id: "par")
      eventually { client.describe(id).step("child").status.running? }.should be_true
      client.cancel_scope(id, "s").should be_true

      client.result(id, 20.seconds)["after"].as_s.should eq("after")
      client.describe(id).step("child").status.should eq(StepStatus::Cancelled)
      eventually { client.describe("par/child/1").status.cancelled? }.should be_true
    end
  end

  it "follows a continue-as-new chain to the open run" do
    flow = Definition.new("chained", [Step.signal("wait", "go", scope: "s"), Wf.work("rest", ["wait"])],
      scopes: [Scope.new("s")]).validate!

    Wf.with_engine(flow) do |_, client|
      id = client.start("chained", nil, id: "ch")
      eventually { client.describe(id).step("wait").status.waiting? }.should be_true
      client.continue_as_new(id).should eq("ch--r2")
      eventually { Wf.store.exists?("ch--r2") && client.describe("ch--r2").step("wait").status.waiting? }.should be_true

      client.cancel_scope(id, "s").should be_true # id is the closed first run
      client.result("ch--r2", 20.seconds)["rest"].as_s.should eq("rest")
      client.describe("ch--r2").scopes["s"].status.should eq(ScopeStatus::Cancelled)
      client.describe("ch").scopes["s"].status.should eq(ScopeStatus::Running) # the closed run is untouched
    end
  end

  it "leaves a signal that arrives after the cancel unconsumed" do
    flow = Definition.new("sig", [Step.signal("wait", "go", scope: "s"), Step.signal("other", "other")], scopes: [Scope.new("s")]).validate!
    Wf.with_engine(flow) do |_, client|
      id = client.start("sig")
      eventually { client.describe(id).step("other").status.waiting? }.should be_true
      client.cancel_scope(id, "s").should be_true
      client.signal(id, "go", {late: true}).should be_true
      client.signal(id, "other", {ok: 1}).should be_true
      client.result(id, 15.seconds)["other"].to_json.should eq(%({"ok":1}))
      client.describe(id).signals["go"].size.should eq(1) # the cancelled step did not take it
    end
  end
end
