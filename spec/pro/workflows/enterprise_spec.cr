require "./engine_support"

include JoobQPro::Workflows

# Search attributes and schedules together with continue-as-new, replay, migration and retention.
T1  = 1_800_000_000_000_i64
MN1 =            60_000_i64

private def cycle : Definition
  Definition.new("cycle", [Step.signal("wait", "go")], continue_as_new: ContinuePolicy.new(max_runs: 3)).validate!
end

private def in_status?(client : Client, id : String, status : Symbol) : Bool
  state = client.describe(id)
  status == :running ? state.status.running? : state.status.cancelled?
rescue WorkflowNotFound
  false
end

private def found(client : Client, filter : Filter) : Array(String)
  client.list(filter, limit: 100).map(&.workflow_id).sort
end

describe "search attributes and schedules with the workflow lifecycle (real Redis)" do
  store = Wf.store

  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
    {"customer" => AttributeType::Keyword, "total" => AttributeType::Int}.each do |name, type|
      JoobQPro::Workflows.register_attribute(name, type, store)
    end
  end

  after_each { Wf.clean if Wf.redis_up? }

  describe "continue-as-new" do
    it "carries the search attributes (as upserted so far) into the next run and leaves only that run in the indexes" do
      Wf.with_engine(cycle, scheduler: false) do |_, client|
        id = client.start("cycle", {n: 1}, id: "chain", search_attributes: {customer: "acme", total: 1})
        client.upsert_search_attributes(id, {total: 5}).should be_true
        found(client, Filter.new.eq("customer", "acme")).should eq(["chain"])

        client.signal(id, "go")
        eventually { in_status?(client, "chain--r2", :running) }.should be_true

        second = client.describe("chain--r2")
        second.search_attributes.transform_values(&.raw).should eq({"customer" => "acme", "total" => 5_i64})
        client.history("chain--r2").first.data["search_attributes"]["total"].as_i.should eq(5)
        eventually { found(client, Filter.new.eq("customer", "acme")) == ["chain--r2"] }.should be_true # the superseded run goes right after the successor starts
        found(client, Filter.new.range("total", min: 5)).should eq(["chain--r2"])
        store.redis.hgetall(store.key("attr", "chain")).should be_empty
        store.redis.zrange(store.key("idx", "attr", "total") + ":n", 0, -1).map(&.to_s).should eq(["chain--r2"])

        # an upsert addressed to the chain's first id reaches its open run
        client.upsert_search_attributes("chain", {total: 7}).should be_true
        client.describe("chain--r2").search_attributes["total"].as_i.should eq(7)
        found(client, Filter.new.eq("total", 7)).should eq(["chain--r2"])
      end
    end

    it "keeps the schedule origin and its attributes through a chain, and replays every run" do
      Wf.with_engine(cycle, scheduler: false) do |worker, client|
        schedules = worker.schedules
        scheduler = Scheduler.new(schedules)
        scheduler.resign
        schedules.create(Schedule.new("nightly", "cycle", interval_ms: MN1, now: T1,
          search_attributes: {"customer" => JSON::Any.new("acme")}), now: T1)
        scheduler.tick(T1 + MN1)
        first = "sched-nightly-#{T1 + MN1}"
        eventually { client.describe(first).step("wait").status.waiting? }.should be_true

        client.signal(first, "go")
        eventually { in_status?(client, "#{first}--r2", :running) }.should be_true
        second = client.describe("#{first}--r2")
        second.schedule.not_nil!["schedule_id"].as_s.should eq("nightly")
        second.schedule.not_nil!["scheduled_at"].as_i64.should eq(T1 + MN1)
        second.search_attributes["schedule_id"].as_s.should eq("nightly")
        second.search_attributes["scheduled_at"].as_i64.should eq(T1 + MN1)
        second.search_attributes["customer"].as_s.should eq("acme")
        eventually { found(client, Filter.new.eq("schedule_id", "nightly")) == ["#{first}--r2"] }.should be_true

        client.signal(first, "go")
        client.signal(first, "go")
        client.result(first, 15.seconds)
        client.runs(first).size.should eq(3)
        client.runs(first).each { |run| client.replay(run).ok?.should be_true }
        eventually { found(client, Filter.new.eq("schedule_id", "nightly")) == ["#{first}--r3"] }.should be_true
        client.describe("#{first}--r3").schedule.not_nil!["trigger"].as_s.should eq("schedule")
      end
    end

    it "counts a continued run as still running for the overlap policy" do
      Wf.with_engine(cycle, scheduler: false) do |worker, client|
        schedules = worker.schedules
        scheduler = Scheduler.new(schedules)
        scheduler.resign
        schedules.create(Schedule.new("s", "cycle", interval_ms: MN1, overlap: OverlapPolicy::Skip, now: T1), now: T1)
        scheduler.tick(T1 + MN1)
        first = "sched-s-#{T1 + MN1}"
        client.signal(first, "go")
        eventually { in_status?(client, "#{first}--r2", :running) }.should be_true

        scheduler.tick(T1 + 2 * MN1) # the chain is still open: the fire time is skipped
        schedules.describe("s").not_nil!.skipped.should eq(1)
        client.list(Filter.new.eq("schedule_id", "s"), limit: 10).size.should eq(1)
        schedules.describe("s").not_nil!.running_workflow_id.should eq("#{first}--r2")
      end
    end

    it "cancels the open run of a chain for CancelPrevious" do
      Wf.with_engine(cycle, scheduler: false) do |worker, client|
        schedules = worker.schedules
        scheduler = Scheduler.new(schedules)
        scheduler.resign
        schedules.create(Schedule.new("c", "cycle", interval_ms: MN1, overlap: OverlapPolicy::CancelPrevious, now: T1), now: T1)
        scheduler.tick(T1 + MN1)
        first = "sched-c-#{T1 + MN1}"
        client.signal(first, "go")
        eventually { in_status?(client, "#{first}--r2", :running) }.should be_true

        scheduler.tick(T1 + 2 * MN1)
        eventually { in_status?(client, "#{first}--r2", :cancelled) }.should be_true
        client.describe("sched-c-#{T1 + 2 * MN1}").schedule.not_nil!["schedule_id"].as_s.should eq("c")
      end
    end

    it "survives a crash between closing and starting the next run: the heal brings attributes and indexes along" do
      Wf.with_engine(cycle, scheduler: false) do |_, client|
        id = client.start("cycle", id: "heal", search_attributes: {customer: "acme"})
        # close the run by hand, as the decider would, without starting its successor
        store.modify(id) { |state, _| Store::Change.new([Continuations.event(state, state.input)], wake: false) }
        store.exists?("heal--r2").should be_false
        found(client, Filter.new.eq("customer", "acme")).should eq(["heal"]) # not yet repaired

        client.current_run(id).should eq("heal--r2") # heals
        client.describe("heal--r2").search_attributes["customer"].as_s.should eq("acme")
        found(client, Filter.new.eq("customer", "acme")).should eq(["heal--r2"])
      end
    end
  end

  describe "retention of chains" do
    it "retires a chain whole once it ended, with every index entry, and never while it is open" do
      Wf.with_engine(cycle, scheduler: false) do |_, client|
        id = client.start("cycle", id: "ret", search_attributes: {customer: "acme", total: 3})
        client.signal(id, "go")
        eventually { in_status?(client, "ret--r2", :running) }.should be_true

        client.retire("ret").should be_true           # superseded: allowed, its successor exists
        client.retire("ret--r2").should be_false      # open
        client.retire_chain("ret--r2").should eq(0)   # the chain is open
        client.runs("ret--r2").should eq(["ret--r2"]) # the pruned run is not part of the chain any more

        client.signal("ret--r2", "go")
        client.signal("ret--r2", "go")
        client.result("ret--r2", 15.seconds)
        client.runs("ret--r2").should eq(["ret--r2", "ret--r3"])

        client.retire_chain("ret--r3").should eq(2)
        client.prune(Time.utc + 1.minute).should eq(0)
        store.redis.keys("#{Store::PREFIX}*").map(&.to_s).select(&.includes?("ret")).should be_empty
        store.redis.zrange(store.key("idx", "attr", "customer") + ":s", 0, -1).should be_empty
        store.redis.zrange(store.key("idx", "attr", "total") + ":n", 0, -1).should be_empty
      end
    end

    it "prunes superseded runs of an open chain, oldest first, and whole chains that ended" do
      Wf.with_engine(cycle, scheduler: false) do |_, client|
        client.start("cycle", id: "open")
        client.signal("open", "go")
        eventually { in_status?(client, "open--r2", :running) }.should be_true

        client.start("cycle", id: "done", search_attributes: {customer: "zed"})
        3.times { client.signal("done", "go") }
        client.result("done", 15.seconds)
        client.runs("done").size.should eq(3)

        client.prune(Time.utc + 1.minute).should eq(4) # `open` (superseded) and the three runs of `done`
        client.runs("open--r2").should eq(["open--r2"])
        client.describe("open--r2").status.running?.should be_true
        store.exists?("done").should be_false
        store.exists?("done--r3").should be_false
      end
    end
  end

  describe "replay and migration" do
    old_flow = Definition.new("attr_mig", [
      Step.signal("s1", "go1"),
      Step.activity("a", "DoActivity", ["s1"], input: JSON.parse(%({"name":"old"}))),
      Step.signal("s2", "go2", ["a"]),
    ]).validate!

    patched = Definition.new("attr_mig", [
      Step.signal("s1", "go1"),
      Step.activity("a", "DoActivity", ["s1"], input: JSON.parse(%({"name":"old"})), gate: VersionGate.new("swap", max: 0)),
      Step.activity("b", "DoActivity", ["s1"], input: JSON.parse(%({"name":"new"})), gate: VersionGate.new("swap", min: 1)),
      Step.signal("s2", "go2", ["a", "b"]),
    ], changes: [Change.new("swap", 0, 1)]).validate!

    it "replays histories with recorded attribute upserts and a schedule origin, and migrates without disturbing the indexes" do
      Wf.with_engine(old_flow, scheduler: false) do |_, client|
        id = client.start("attr_mig", id: "m1", search_attributes: {customer: "acme"},
          schedule: JSON.parse({schedule_id: "x", scheduled_at: T1, trigger: "manual"}.to_json))
        client.signal(id, "go1")
        client.upsert_search_attributes(id, {total: 9}).should be_true
        eventually { client.describe(id).step("s2").status.waiting? }.should be_true
        client.history(id).map(&.type).should contain(EventType::SearchAttributesUpserted)

        client.replay(id).ok?.should be_true

        migration = client.migrate(id, patched)
        migration.migrated.should be_true
        migration.replay.ok?.should be_true
        client.describe(id).search_attributes.transform_values(&.raw).should eq(
          {"customer" => "acme", "total" => 9_i64, "schedule_id" => "x", "scheduled_at" => T1})
        found(client, Filter.new.eq("customer", "acme").range("total", min: 9)).should eq([id])

        client.upsert_search_attributes(id, {total: 10}).should be_true # still writable after the migration
        client.signal(id, "go2")
        client.result(id, 10.seconds)
        client.replay(id).ok?.should be_true
        client.replay(id, patched).ok?.should be_true
        found(client, Filter.new.eq("total", 10)).should eq([id])
      end
    end
  end
end
