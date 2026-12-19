require "./engine_support"

include JoobQPro::Workflows

# Follow-ups to the review of the workflow features: chains under schedules and retention, redacted replay
# reasons, chain-aware operator commands, scheduler status, schedule paging and bounded replay.
F0   = 1_800_000_000_000_i64
FMIN =            60_000_i64

private def loop_flow(runs : Int32) : Definition
  Definition.new("loop", [Step.signal("wait", "go")], continue_as_new: ContinuePolicy.new(max_runs: runs)).validate!
end

private def open_run?(client : Client, id : String) : Bool
  client.describe(id).status.running?
rescue WorkflowNotFound
  false
end

# Test seam, specs only and unsynchronised (set it in one spec at a time, reset in after_each): runs before every
# Store#commit, so a spec can make a writer get in between a read and its commit.
class JoobQPro::Workflows::Store
  class_property commit_hook : Proc(String, Change, Nil)? = nil

  def commit(id : String, state : State, seq : Int64, change : Change, starting : Starting? = nil,
             now : Int64 = Time.utc.to_unix_ms) : Appended
    Store.commit_hook.try(&.call(id, change))
    previous_def
  end
end

# Closes `run` into its successor by hand, as the decider would, and starts the successor.
private def continue_by_hand(client : Client, store : Store, run : String) : String
  store.modify(run) { |state, _| Store::Change.new([Continuations.event(state, state.input)], wake: false) }
  client.current_run(run)
end

private def hold_flow : Definition
  Definition.new("hold", [Step.signal("wait", "go")]).validate!
end

describe "workflow review follow-ups (real Redis)" do
  store = Wf.store

  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each do
    Store.commit_hook = nil
    Wf.clean if Wf.redis_up?
  end

  describe "schedules and the retention of a chain" do
    it "never starts a second chain under overlap=skip while pruning aggressively" do
      schedules = Schedules.new(store)
      client = schedules.client
      client.register(loop_flow(20))
      scheduler = Scheduler.new(schedules)
      scheduler.resign
      schedules.create(Schedule.new("s", "loop", interval_ms: FMIN, overlap: OverlapPolicy::Skip, now: F0), now: F0)
      scheduler.tick(F0 + FMIN)
      first = "sched-s-#{F0 + FMIN}"
      run = first
      pruned = 0
      4.times do |n|
        run = continue_by_hand(client, store, run)
        pruned += client.prune(Time.utc + 1.minute)
        scheduler.tick(F0 + (n + 2) * FMIN) # fires while the chain is open: skipped
      end
      run.should eq("#{first}--r5")
      pruned.should eq(4)
      store.exists?(first).should be_false # the head was pruned...
      info = schedules.describe("s", now: F0).not_nil!
      info.running_workflow_id.should eq(run) # ...and the schedule still finds the open run
      {info.skipped, info.runs}.should eq({4_i64, 1_i64})
      client.list(Filter.new.eq("schedule_id", "s"), limit: 50).map(&.workflow_id).should eq([run])
    end

    it "reclaims a chain whose head was pinned by a late write of the old run id, and fires again after it ended" do
      schedules = Schedules.new(store)
      client = schedules.client
      client.register(loop_flow(20))
      scheduler = Scheduler.new(schedules)
      scheduler.resign
      schedules.create(Schedule.new("s", "loop", interval_ms: FMIN, overlap: OverlapPolicy::Skip, now: F0), now: F0)
      scheduler.tick(F0 + FMIN)
      a = "sched-s-#{F0 + FMIN}"
      b = continue_by_hand(client, store, a)
      c = continue_by_hand(client, store, b)
      # advance / trigger / drain writing the run they started after it already continued
      store.redis.hset(schedules.state_key("s"), "running_id", a)

      client.prune(Time.utc + 1.minute).should eq(2) # a and b go, c is open
      store.exists?(a).should be_false
      store.exists?(b).should be_false
      schedules.describe("s", now: F0).not_nil!.running_workflow_id.should eq(c)
      scheduler.tick(F0 + 2 * FMIN)
      schedules.describe("s", now: F0).not_nil!.skipped.should eq(1)

      client.terminate(c)
      schedules.describe("s", now: F0).not_nil!.running_workflow_id.should be_nil
      scheduler.tick(F0 + 3 * FMIN) # the chain ended: the schedule fires again
      schedules.describe("s", now: F0).not_nil!.runs.should eq(2)
      client.describe("sched-s-#{F0 + 3 * FMIN}").status.running?.should be_true
    end

    it "keeps a superseded head that a schedule names while its successor is not started, and never cuts a chain in the middle" do
      schedules = Schedules.new(store)
      client = schedules.client
      client.register(loop_flow(8))
      schedules.create(Schedule.new("s", "loop", interval_ms: FMIN, now: F0), now: F0)
      run = schedules.trigger("s", now: F0).workflow_id.not_nil!
      store.modify(run) { |state, _| Store::Change.new([Continuations.event(state, state.input)], wake: false) }
      store.exists?("#{run}--r2").should be_false # crash between closing and starting
      client.retire(run).should be_false          # the schedule's open head
      schedules.describe("s", now: F0).not_nil!.running_workflow_id.should eq(run)

      client.current_run(run).should eq("#{run}--r2")
      store.redis.hget(schedules.state_key("s"), "running_id").should eq("#{run}--r2")
      third = continue_by_hand(client, store, "#{run}--r2")
      client.retire("#{run}--r2").should be_false # its predecessor still exists: runs go oldest first
      client.retire(run).should be_true
      client.retire("#{run}--r2").should be_true
      client.describe(third).status.running?.should be_true
    end
  end

  describe "replay" do
    it "keeps payloads out of the divergence reason, and bounds what it loads" do
      secret = "hunter2-" + "x" * 300
      recorded = Wf.define(Wf.activity("a", input: JSON.parse(%({"token":"#{secret}"}))), Wf.activity("b", ["a"]))
      sim = Wf::Sim.new(recorded).settle.complete("a").settle.complete("b").settle
      changed = Wf.define(Wf.activity("a", input: JSON.parse(%({"token":"#{secret}"}))), Wf.activity("c", ["a"]), Wf.activity("b", ["c"]))
      divergence = JoobQPro::Workflows.replay(sim.events, changed).divergence.not_nil!
      divergence.reason.should_not contain("hunter2")
      divergence.reason.should contain("StepScheduled")
      divergence.reason.should contain("seq #{divergence.seq}")
      divergence.reason.should contain("index #{divergence.index}")
      divergence.recorded.should_not be_nil
      divergence.expected.should_not be_nil
    end

    it "refuses an oversized history with a typed error, before loading it" do
      client = Client.new(store)
      client.register(hold_flow)
      id = client.start("hold", id: "big")
      20.times { |i| client.signal(id, "note", {n: i, pad: "p" * 100}) }
      client.history_size(id)[0].should be >= 21

      client.replay(id).ok?.should be_true
      error = expect_raises(HistoryTooLarge, /events/) { client.replay(id, max_events: 10_i64) }
      error.events.should be >= 21
      expect_raises(HistoryTooLarge, /bytes/) { client.replay(id, max_bytes: 100_i64) }
      expect_raises(HistoryTooLarge) { client.migrate(id, max_events: 10_i64) }
      client.replay(id, max_events: nil, max_bytes: nil).ok?.should be_true
      client.migrate(id).migrated.should be_false # same definition: replayed once, nothing to do
    end

    it "reports a migration only when it was committed, replaying again when the history grew meanwhile" do
      client = Client.new(store)
      client.register(hold_flow)
      id = client.start("hold", id: "busy")
      other = Definition.new("hold", [Step.signal("wait", "go"), Step.signal("more", "more", ["wait"])]).validate!
      armed = true
      Store.commit_hook = ->(run : String, change : Store::Change) do
        if armed && run == id && change.events.any?(&.type.definition_changed?)
          armed = false
          client.signal(id, "noise") # lands between the replay and its commit
        end
        nil
      end
      migration = client.migrate(id, other, force: true)
      migration.migrated.should be_true
      client.describe(id).def_hash.should eq(other.hash_id)
      client.history(id, 0, 100).count(&.type.definition_changed?).should eq(1)
      client.history(id, 0, 100).count(&.type.signal_received?).should eq(1)
    end

    it "gives up with MigrationConflict after exactly three replays, and changes nothing" do
      client = Client.new(store)
      client.register(hold_flow)
      id = client.start("hold", id: "busy2")
      other = Definition.new("hold", [Step.signal("wait", "go"), Step.signal("more", "more", ["wait"])]).validate!
      attempts = 0
      Store.commit_hook = ->(run : String, change : Store::Change) do
        if run == id && change.events.any?(&.type.definition_changed?)
          attempts += 1
          client.signal(id, "noise")
        end
        nil
      end
      expect_raises(MigrationConflict) { client.migrate(id, other, force: true) }
      attempts.should eq(3)
      client.history(id, 0, 100).count(&.type.definition_changed?).should eq(0)
      client.describe(id).def_hash.should_not eq(other.hash_id)
    end

    it "does not report a migration when a stale pass said yes and the committed one declined" do
      client = Client.new(store)
      client.register(hold_flow)
      id = client.start("hold", id: "busy3")
      other = Definition.new("hold", [Step.signal("wait", "go"), Step.signal("more", "more", ["wait"])]).validate!
      armed = true
      Store.commit_hook = ->(run : String, change : Store::Change) do
        if armed && run == id && change.events.any?(&.type.definition_changed?)
          armed = false
          client.terminate(id) # the run closes before the commit
        end
        nil
      end
      client.migrate(id, other, force: true).migrated.should be_false
      client.history(id, 0, 100).count(&.type.definition_changed?).should eq(0)
    end
  end

  describe "operator commands on a continue-as-new chain" do
    it "terminates and cancels the open run, and reports false only when the whole chain is closed" do
      Wf.with_engine(loop_flow(5), scheduler: false) do |_, client|
        a = client.start("loop", id: "chain-a")
        client.signal(a, "go")
        eventually { open_run?(client, "chain-a--r2") }.should be_true
        client.terminate(a, "stop").should be_true
        client.describe("chain-a--r2").status.terminated?.should be_true
        client.terminate(a).should be_false
        client.cancel(a).should be_false

        b = client.start("loop", id: "chain-b")
        client.signal(b, "go")
        eventually { open_run?(client, "chain-b--r2") }.should be_true
        client.cancel(b, "no").should be_true
        eventually { client.describe("chain-b--r2").status.cancelled? }.should be_true
        expect_raises(WorkflowNotFound) { client.terminate("nope") }
      end
    end

    it "finds an update outcome from any run of the chain" do
      echo = Definition.new("echo", [Step.signal("wait", "go")],
        updates: {"say" => UpdateHandler.new},
        continue_as_new: ContinuePolicy.new(max_runs: 3)).validate!
      Wf.with_engine(echo, scheduler: false) do |_, client|
        id = client.start("echo", id: "up")
        client.update(id, "say", "hi", update_id: "u1", timeout: 10.seconds).status.completed?.should be_true
        client.signal(id, "go")
        eventually { open_run?(client, "up--r2") }.should be_true
        client.update_outcome("up", "u1").not_nil!.status.completed?.should be_true     # recorded in the earlier run
        client.update_outcome("up--r2", "u1").not_nil!.status.completed?.should be_true # carried to the later one
        client.update_outcome("up--r2", "nope").should be_nil
      end
    end
  end

  describe "scheduler status" do
    it "tells whether a leader is alive without taking the lease" do
      worker = Worker.new(store, scheduler: false)
      scheduler = Scheduler.new(worker.schedules)
      scheduler.resign
      Scheduler.leader_status(store).should eq({alive: false, ms_left: 0_i64})
      scheduler.leader?.should be_true
      status = Scheduler.leader_status(store)
      status[:alive].should be_true
      status[:ms_left].should be > 0
      status[:ms_left].should be <= Scheduler::LEADER_MS
      scheduler.leader_status[:alive].should be_true
      scheduler.resign
      Scheduler.leader_status(store)[:alive].should be_false
    end
  end

  describe "schedule listing, trigger and backfill" do
    schedules = Schedules.new(store)

    before_each { schedules.client.register(hold_flow) }

    it "fills a page when a schedule disappears and reports where the next one starts" do
      5.times { |i| schedules.create(Schedule.new("s#{i}", "hold", interval_ms: FMIN, now: F0), now: F0) }
      # s1 is deleted between listing its id and describing it: emulate with a dangling id in the index
      store.redis.hdel(schedules.cfg_key, "s1")
      page = schedules.page(0, 3, now: F0)
      page.items.map(&.schedule.id).should eq(["s0", "s2", "s3"])
      page.next_offset.should eq(4)
      rest = schedules.page(page.next_offset.not_nil!, 3, now: F0)
      rest.items.map(&.schedule.id).should eq(["s4"])
      rest.next_offset.should be_nil
      schedules.list(0, 3, now: F0).size.should eq(3)
    end

    it "refuses to trigger or backfill a paused or completed schedule unless forced" do
      schedules.create(Schedule.new("p", "hold", interval_ms: FMIN, overlap: OverlapPolicy::AllowAll, now: F0), now: F0)
      schedules.pause("p", F0)
      expect_raises(ScheduleError, /paused/) { schedules.trigger("p", now: F0 + FMIN) }
      expect_raises(ScheduleError, /paused/) { schedules.backfill("p", Time.unix_ms(F0), Time.unix_ms(F0 + FMIN)) }
      schedules.trigger("p", now: F0 + FMIN, force: true).outcome.should eq(Launch::Started)
      schedules.backfill("p", Time.unix_ms(F0), Time.unix_ms(F0 + FMIN), force: true).started.size.should eq(2)

      schedules.create(Schedule.new("c", "hold", interval_ms: FMIN, max_runs: 1, now: F0), now: F0)
      scheduler = Scheduler.new(schedules)
      scheduler.resign
      scheduler.tick(F0 + FMIN)
      schedules.describe("c", now: F0).not_nil!.completed.should be_true
      expect_raises(ScheduleError, /completed/) { schedules.trigger("c", now: F0 + 2 * FMIN) }
      schedules.trigger("c", now: F0 + 2 * FMIN, force: true).outcome.should eq(Launch::Skipped) # skip policy: run 1 is open
    end

    it "backfills every fire time by default, refuses cancel_previous, and counts what skip leaves out" do
      schedules.create(Schedule.new("b", "hold", interval_ms: FMIN, now: F0), now: F0) # its own policy is skip
      result = schedules.backfill("b", Time.unix_ms(F0), Time.unix_ms(F0 + 3 * FMIN))
      result.started.size.should eq(4)
      result.skipped.should eq(0)
      result.ids.should eq((0..3).map { |i| "sched-b-#{F0 + i * FMIN}" }) # fire-time order

      expect_raises(ScheduleError, /cancel_previous/) do
        schedules.backfill("b", Time.unix_ms(F0), Time.unix_ms(F0 + FMIN), overlap: OverlapPolicy::CancelPrevious)
      end
      schedules.create(Schedule.new("k", "hold", interval_ms: FMIN, now: F0), now: F0)
      skipping = schedules.backfill("k", Time.unix_ms(F0), Time.unix_ms(F0 + 3 * FMIN), overlap: OverlapPolicy::Skip)
      {skipping.started.size, skipping.skipped}.should eq({1, 3})
    end

    it "reports as existing a run another writer started first" do
      schedules.create(Schedule.new("e", "hold", interval_ms: FMIN, now: F0), now: F0)
      other = Schedules.new(store)
      other.client.start("hold", nil, "sched-e-#{F0}", nil, nil)
      result = schedules.backfill("e", Time.unix_ms(F0), Time.unix_ms(F0 + FMIN))
      {result.existing, result.started}.should eq({["sched-e-#{F0}"], ["sched-e-#{F0 + FMIN}"]})
      schedules.client.try_start("hold", nil, "sched-e-#{F0 + FMIN}")[1].should be_false
      schedules.client.try_start("hold", nil, "fresh")[1].should be_true
    end

    it "does not point next_offset at schedules that are gone" do
      3.times { |i| schedules.create(Schedule.new("g#{i}", "hold", interval_ms: FMIN, now: F0), now: F0) }
      store.redis.hdel(schedules.cfg_key, "g2") # dangling id at the end
      page = schedules.page(0, 2, now: F0)
      page.items.map(&.schedule.id).should eq(["g0", "g1"])
      page.next_offset.should be_nil
    end
  end

  describe "replay output" do
    it "names the step and the update in a reason, and redacts payloads on request" do
      secret = "hunter2-" + "x" * 300
      recorded = Wf.define(Wf.activity("a", input: JSON.parse(%({"token":"#{secret}"}))), Wf.activity("b", ["a"]))
      sim = Wf::Sim.new(recorded).settle.complete("a").settle.complete("b").settle
      changed = Wf.define(Wf.activity("a", input: JSON.parse(%({"token":"#{secret}"}))), Wf.activity("c", ["a"]), Wf.activity("b", ["c"]))
      result = JoobQPro::Workflows.replay(sim.events, changed)
      reason = result.divergence.not_nil!.reason
      reason.should contain("step b")
      reason.should contain("step c")
      reason.should_not contain("hunter2")

      full = result.divergence.not_nil!.recorded.not_nil!.data.to_json
      full.should_not eq("null")
      redacted = result.redacted
      redacted.to_json.should_not contain("hunter2")
      redacted.divergence.not_nil!.recorded.not_nil!.step_id.should eq("b")
      redacted.divergence.not_nil!.reason.should eq(reason)
    end

    it "uses a fixed code, not the exception message, for an event that cannot be applied" do
      flow = Wf.define(Wf.activity("a"))
      broken = [HistoryEvent.build(EventType::WorkflowStarted, ts: 1_i64, workflow_id: "x", name: "flow", def_hash: flow.hash_id).with_seq(1_i64),
                HistoryEvent.build(EventType::UpdateAccepted, ts: 2_i64).with_seq(2_i64)] # no name, no update_id
      reason = JoobQPro::Workflows.replay(broken, flow).divergence.try(&.reason)
      reason.should eq("UpdateAccepted cannot be replayed (missing_field, seq 2, index 1)")
    end
  end
end
