require "./engine_support"

include JoobQPro::Workflows

# Regressions found reviewing search attributes + schedules + lifecycle together.
R0   = 1_800_000_000_000_i64
RMIN =            60_000_i64
RHR  =         3_600_000_i64

private def ids_of(client : Client, filter : Filter) : Array(String)
  client.list(filter, limit: 200).map(&.workflow_id).sort
end

private def hold_flow : Definition
  Definition.new("hold", [Step.signal("wait", "go")]).validate!
end

describe "review fixes (real Redis)" do
  store = Wf.store

  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
    {"customer" => AttributeType::Keyword, "total" => AttributeType::Int}.each do |name, type|
      JoobQPro::Workflows.register_attribute(name, type, store)
    end
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "does not let a retried start overwrite the indexes of a run whose attributes changed since" do
    client = Client.new(store)
    client.register(hold_flow)
    client.start("hold", id: "a", search_attributes: {customer: "x"})
    client.upsert_search_attributes("a", {customer: "y"})
    client.start("hold", id: "a", search_attributes: {customer: "x"}) # the retry
    client.describe("a").search_attributes["customer"].as_s.should eq("y")
    ids_of(client, Filter.new.eq("customer", "y")).should eq(["a"])
    ids_of(client, Filter.new.eq("customer", "x")).should be_empty
  end

  it "refuses an index write that is older than what the indexes already reflect" do
    client = Client.new(store)
    client.register(hold_flow)
    client.start("hold", id: "a", search_attributes: {customer: "x"})
    client.upsert_search_attributes("a", {customer: "y"}) # reindexed at seq 2
    stale = {"customer" => JSON::Any.new("x")}
    client.visibility.sync("a", stale, 1_i64)
    ids_of(client, Filter.new.eq("customer", "y")).should eq(["a"])
    ids_of(client, Filter.new.eq("customer", "x")).should be_empty
    client.visibility.reindex("a").should be_true
  end

  it "answers a reused update id after continue-as-new instead of applying it again" do
    flow = Definition.new("up", [Step.signal("wait", "go")], updates: {"echo" => UpdateHandler.new}).validate!
    Wf.with_engine(flow, scheduler: false) do |_, client|
      id = client.start("up", id: "u")
      client.update(id, "echo", {n: 1}, update_id: "u1", timeout: 10.seconds).status.should eq(UpdateStatus::Completed)
      next_id = client.continue_as_new(id).not_nil!
      again = client.update(id, "echo", {n: 1}, update_id: "u1", timeout: 10.seconds)
      again.status.should eq(UpdateStatus::Completed)
      again.result.to_json.should eq(%({"n":1}))
      client.history(next_id).count(&.type.update_accepted?).should eq(0)
      client.update_outcome(next_id, "u1").not_nil!.completed?.should be_true
      client.update(next_id, "echo", {n: 2}, update_id: "u2", timeout: 10.seconds).status.should eq(UpdateStatus::Completed)
    end
  end

  it "settles open updates when an operator closes the run" do
    flow = Definition.new("up", [Step.signal("wait", "go")], updates: {"echo" => UpdateHandler.new}).validate!
    sim = Wf::Sim.new(flow).settle
    sim.emit(EventType::UpdateAccepted, update_id: "u1", name: "echo", input: 1)
    sim.state.updates["u1"].status.should eq(UpdateStatus::Accepted)
    sim.emit(EventType::WorkflowTerminated, reason: "stop")
    sim.state.updates["u1"].status.should eq(UpdateStatus::Failed)
    sim.state.updates["u1"].error.not_nil!["type"].as_s.should eq("workflow_closed")

    again = Wf::Sim.new(flow).settle
    again.emit(EventType::UpdateAccepted, update_id: "u1", name: "echo", input: 1)
    again.append(Continuations.event(again.state, again.state.input).with_seq(again.state.seq + 1))
    again.state.updates["u1"].status.should eq(UpdateStatus::Failed)
  end

  it "keeps a recorded version valid when the change's range grows, and refuses one that is no longer supported" do
    v1 = Definition.new("ver", [Wf.activity("a"),
                                Step.activity("old", "DoOld", ["a"], gate: VersionGate.new("c", max: 0)),
                                Step.activity("new", "DoNew", ["a"], gate: VersionGate.new("c", min: 1))],
      changes: [Change.new("c", 0, 1)]).validate!
    wider = Definition.new("ver", v1.steps, changes: [Change.new("c", 0, 2)]).validate!
    dropped = Definition.new("ver", v1.steps, changes: [Change.new("c", 2, 3)]).validate!
    sim = Wf::Sim.new(v1).settle
    sim.complete("a").settle
    sim.types.should contain(EventType::VersionMarked)

    JoobQPro::Workflows.replay(sim.events, v1).ok?.should be_true
    JoobQPro::Workflows.replay(sim.events, wider).ok?.should be_true
    refused = JoobQPro::Workflows.replay(sim.events, dropped)
    refused.divergence.not_nil!.kind.should eq(DivergenceKind::UnsupportedVersion)
  end

  it "folds an attribute upsert's remove before its set, as Visibility.apply does" do
    sim = Wf::Sim.new(hold_flow).settle
    sim.emit(EventType::SearchAttributesUpserted, set: {customer: "x"}, remove: ["customer"])
    sim.state.search_attributes["customer"].as_s.should eq("x")
    Visibility.apply({} of String => JSON::Any, {"customer" => JSON::Any.new("x")}, ["customer"])["customer"].as_s.should eq("x")
  end

  it "answers ${updates.<name>} with the update that completed last" do
    flow = Definition.new("up", [Step.signal("wait", "go")], updates: {"echo" => UpdateHandler.new}).validate!
    sim = Wf::Sim.new(flow).settle
    sim.emit(EventType::UpdateAccepted, update_id: "u1", name: "echo", input: 1)
    sim.emit(EventType::UpdateAccepted, update_id: "u2", name: "echo", input: 2)
    sim.advance(10)
    sim.emit(EventType::UpdateCompleted, update_id: "u2", name: "echo", status: "completed", result: 2)
    sim.advance(10)
    sim.emit(EventType::UpdateCompleted, update_id: "u1", name: "echo", status: "completed", result: 1)
    sim.state.context["updates"]["echo"].as_i.should eq(1)
  end

  it "does not count a jittered run as missed when it is processed exactly when due" do
    schedules = Schedules.new(store)
    schedules.client.register(hold_flow)
    scheduler = Scheduler.new(schedules)
    scheduler.resign
    schedules.create(Schedule.new("j", "hold", interval_ms: RMIN, jitter_ms: 120_000_i64, overlap: OverlapPolicy::AllowAll, now: R0), now: R0)
    schedule = schedules.get("j").not_nil!
    20.times { |i| scheduler.tick(schedule.due_at(R0 + (i + 1) * RMIN)) }
    info = schedules.describe("j", now: R0).not_nil!
    info.missed.should eq(0)
    info.runs.should eq(20)
  end

  it "looks at every held fire time, not only the first hundred" do
    schedules = Schedules.new(store)
    schedules.client.register(hold_flow)
    scheduler = Scheduler.new(schedules)
    scheduler.resign
    ids = (0...100).map { |i| "a#{i}" } + ["z"]
    ids.each { |id| schedules.create(Schedule.new(id, "hold", interval_ms: 300 * RHR, overlap: OverlapPolicy::BufferOne, now: R0), now: R0) }
    ids.each_with_index do |id, i|
      schedules.trigger(id, now: R0 + i * 10).outcome.should eq(Launch::Started)
      schedules.trigger(id, now: R0 + 1000 + i * 10).outcome.should eq(Launch::Buffered)
    end
    schedules.client.terminate(schedules.state("z")["running_id"])
    3.times { scheduler.tick(R0 + 5000) }
    schedules.state("z")["buffered"]?.should be_nil
    schedules.state("z")["fired"]?.should eq("1")
  end

  it "creates a schedule once however many creators race" do
    schedules = Schedules.new(store)
    schedules.client.register(hold_flow)
    results = Channel(Bool).new
    8.times do
      spawn do
        schedules.create(Schedule.new("race", "hold", interval_ms: RMIN, now: R0), now: R0)
        results.send(true)
      rescue ScheduleError
        results.send(false)
      end
    end
    created = 8.times.count { results.receive }
    created.should eq(1)
    schedules.count.should eq(1)
    store.redis.zscore(schedules.due_key, "race").should_not be_nil
    schedules.state("race")["next"]?.should_not be_nil
  end

  it "refuses time zones that depend on the machine" do
    expect_raises(ScheduleError, /time zone/) { Schedule.new("t", "hold", cron: "* * * * *", timezone: "Local").validate! }
    expect_raises(ScheduleError, /time zone/) { Schedule.new("t", "hold", cron: "* * * * *", timezone: "").validate! }
    Schedule.new("t", "hold", cron: "* * * * *", timezone: "Europe/Paris").validate!
  end

  it "resigns only a lease it holds" do
    schedules = Schedules.new(store)
    mine = Scheduler.new(schedules)
    other = Scheduler.new(schedules)
    other.leader?.should be_true
    mine.resign
    mine.leader?.should be_false # the lease is still the other's
    other.resign
    mine.leader?.should be_true
    mine.resign
  end

  it "does not retire a finished child its parent has not heard from" do
    client = Client.new(store)
    kid = Definition.new("kid", [Step.signal("wait", "go")]).validate!
    dad = Definition.new("dad", [Step.child("kid", "kid")]).validate!
    client.register(kid)
    client.register(dad)
    client.start("dad", id: "p")
    child = "p/kid/1"
    store.modify("p") do |_, _|
      Store::Change.new([HistoryEvent.build(EventType::ChildWorkflowStarted, step_id: "kid", attempt: 1, child_id: child, input: nil)], wake: false)
    end
    store.start(kid, child, JSON::Any.new(nil), "p")
    client.terminate(child)

    client.retire(child).should be_false # the parent still waits to hear
    store.exists?(child).should be_true
    store.modify("p") do |_, _|
      Store::Change.new([HistoryEvent.build(EventType::ChildWorkflowCompleted, step_id: "kid", status: "terminated", output: nil)], wake: false)
    end
    client.retire(child).should be_true
  end

  it "keeps a chain's root when the run predates root ids" do
    state = State.new
    state.workflow_id = "x"
    state.name = "flow"
    state.root_id = "" # a snapshot from before chains had roots
    event = Continuations.event(state, JSON::Any.new(nil))
    event.data["root_id"].as_s.should eq("x")
    event.data["new_run_id"].as_s.should eq("x--r2")
  end

  it "refuses a max_events a run could not finish under" do
    steps = [Wf.activity("a"), Wf.activity("b", ["a"])]
    expect_raises(DefinitionError, /max_events/) do
      Definition.new("flow", steps, continue_as_new: ContinuePolicy.new(max_events: 4)).validate!
    end
    Definition.new("flow", steps, continue_as_new: ContinuePolicy.new(max_events: ContinuePolicy.min_events(2))).validate!
  end

  it "rejects a cron step with nothing after the slash" do
    expect_raises(CronError, /step/) { CronExpression.parse("*/ * * * *") }
    CronExpression.parse("*/5 * * * *")
  end

  it "reads a fractional bound on a whole-number attribute as the nearest whole number inside the range" do
    client = Client.new(store)
    client.register(hold_flow)
    client.start("hold", id: "low", search_attributes: {total: 1})
    client.start("hold", id: "high", search_attributes: {total: 2})
    ids_of(client, Filter.new.range("total", min: 1.5)).should eq(["high"])
    ids_of(client, Filter.new.range("total", max: 1.5)).should eq(["low"])
  end
end
