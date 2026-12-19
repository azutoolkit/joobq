require "./engine_support"

include JoobQPro::Workflows

module Wf
  # Records which build set's worker ran it.
  class PinEcho
    def perform(input : JSON::Any, ctx : JoobQPro::Workflows::ActivityContext) : String
      Trace.add("pinecho:#{ctx.step_id}:#{ctx.build_set || "-"}")
      ctx.build_set || "-"
    end
  end

  JoobQPro::Workflows.register_activity(Wf::PinEcho)
end

# Worker build ids, cancellation scopes and history archival together on the real engine.
describe "a pinned run with a cancelled scope, archived and replayed" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "cancels a scope on its build's worker, leaves the pin index when it closes, and is replayed from the archive" do
    archive = FileArchive.new(Wf.archive_dir)
    undo = Compensation.new("UndoActivity", JSON.parse(%({"name":"first"})))
    flow = Definition.new("pinscope", [
      Step.activity("first", "PinEcho", scope: "s", compensate: undo),
      Step.signal("hold", "go", ["first"], scope: "s"),
      Step.activity("free", "PinEcho"),
      Step.activity("done", "PinEcho", ["hold", "free"]),
    ], scopes: [Scope.new("s")]).validate!
    worker = Worker.new(Wf.store, activity_workers: 2, orchestrators: 1, scheduler: false, build_id: "pin1", archive: archive)
    worker.register(flow)
    worker.start
    begin
      client = worker.client
      client.promote_build("pinscope", "pin1")
      id = client.start("pinscope", nil, id: "ps-1")
      eventually { client.describe(id).step("hold").status.waiting? }.should be_true
      client.describe(id).build_set.should eq("pin1")
      client.pinned_counts.should eq({"pin1" => 1_i64})
      Wf::Trace.entries.should contain("pinecho:first:pin1") # ran on the pinned build's queue

      client.cancel_scope(id, "s", "not needed").should be_true
      client.result(id, 20.seconds)["done"].as_s.should eq("pin1")
      state = client.describe(id)
      state.scopes["s"].status.should eq(ScopeStatus::Cancelled)
      state.step("hold").status.should eq(StepStatus::Cancelled)
      state.compensations["compensate:first"].status.should eq(StepStatus::Completed) # on the pinned queue, by the pinned build
      Wf::Trace.count("undo:first").should eq(1)
      client.pinned_counts.should be_empty # a closed run is not pinned any more

      client.retire(id).should be_true # archived first, then deleted
      Wf.store.exists?(id).should be_false
      client.pinned_counts.should be_empty
      archived = client.archived(id).not_nil!
      archived.final_state.not_nil!.build_set.should eq("pin1")
      archived.events.map(&.type).count(&.scope_cancel_requested?).should eq(1)
      client.replay(id).ok?.should be_true # from the archive, with both event families in it
      BuildIds.new(Wf.store).build_ids("pinscope").first.pinned.should eq(0)
    ensure
      worker.stop
    end
  end

  it "keeps the build pin of an archived history out of a redacted state, and refuses to replay it" do
    archive = FileArchive.new(Wf.archive_dir, event_redactor: Redaction.strip, state_redactor: Redaction.strip_state)
    flow = Definition.new("pinredact", [Step.signal("hold", "go")]).validate!
    worker = Worker.new(Wf.store, activity_workers: 1, orchestrators: 1, scheduler: false, build_id: "pin2", archive: archive)
    worker.register(flow)
    worker.start
    begin
      client = worker.client
      client.promote_build("pinredact", "pin2")
      id = client.start("pinredact", {secret: "s3"}, id: "pr-1")
      eventually { client.describe(id).step("hold").status.waiting? }.should be_true
      client.terminate(id).should be_true
      eventually { client.describe(id).closed? }.should be_true
      client.retire(id).should be_true
      run = client.archived(id).not_nil!
      run.redacted.should be_true
      run.state.not_nil!.build_set.should eq("pin2") # an identifier, kept
      run.to_json.should_not contain("s3")
      expect_raises(ArchiveRedacted) { client.replay(id) }
    ensure
      worker.stop
    end
  end
end
