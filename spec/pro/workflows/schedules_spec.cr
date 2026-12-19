require "./engine_support"

include JoobQPro::Workflows

T0  = 1_800_000_000_000_i64 # a fixed "now" so specs control the clock: 2027-01-15 08:00:00 UTC
MIN =            60_000_i64

private def hold : Definition
  Definition.new("hold", [Step.signal("wait", "go")]).validate!
end

private def runs_of(client : Client, schedule_id : String) : Array(State)
  client.list(Filter.new.eq("schedule_id", schedule_id), limit: 200)
end

private def start_two(schedules, scheduler, client, policy)
  schedules.create(Schedule.new("s", "hold", interval_ms: MIN, overlap: policy, now: T0), now: T0)
  scheduler.tick(T0 + MIN)
  scheduler.tick(T0 + 2 * MIN)
end

describe "workflow schedules" do
  store = Wf.store
  schedules = Schedules.new(store)
  client = schedules.client
  scheduler = Scheduler.new(schedules)

  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
    client.register(hold)
    scheduler.resign
  end

  describe "defining" do
    it "validates what it is given" do
      expect_raises(ScheduleError, /either cron or interval_ms/) { schedules.create("s", "hold", cron: "* * * * *", interval_ms: 5000_i64) }
      expect_raises(ScheduleError, /give cron or interval_ms/) { schedules.create("s", "hold") }
      expect_raises(ScheduleError, /interval_ms must be between/) { schedules.create("s", "hold", interval_ms: 10_i64) }
      expect_raises(ScheduleError, /unknown time zone/) { schedules.create("s", "hold", cron: "* * * * *", timezone: "Mars/Olympus") }
      expect_raises(ScheduleError, /5 fields/) { schedules.create("s", "hold", cron: "* * *") }
      expect_raises(ScheduleError, /invalid schedule id/) { schedules.create("a b", "hold", cron: "* * * * *") }
      expect_raises(ScheduleError, /end_at is before start_at/) { schedules.create("s", "hold", cron: "* * * * *", start_at: 10_i64, end_at: 5_i64) }
      expect_raises(AttributeError, /not registered/) { schedules.create("s", "hold", cron: "* * * * *", search_attributes: {"nope" => JSON::Any.new(1_i64)}) }
      schedules.count.should eq(0)
    end

    it "creates, describes, lists and rejects a duplicate id" do
      schedules.create(Schedule.new("nightly", "hold", cron: "30 2 * * *", timezone: "America/New_York", now: T0), now: T0)
      schedules.create(Schedule.new("often", "hold", interval_ms: 5 * MIN, now: T0), now: T0)
      expect_raises(ScheduleError, /already exists/) { schedules.create("nightly", "hold", cron: "0 0 * * *") }

      info = schedules.describe("nightly", upcoming: 3, now: T0).not_nil!
      info.schedule.timezone.should eq("America/New_York")
      info.next_run.should eq(Time.local(2027, 1, 16, 2, 30, location: Time::Location.load("America/New_York")).to_unix_ms)
      info.upcoming.size.should eq(3)
      info.upcoming[1].should eq(info.upcoming[0] + 24 * 60 * MIN)
      info.last_run.should be_nil
      info.runs.should eq(0)

      schedules.describe("often", now: T0).not_nil!.upcoming.should eq([T0 + 5 * MIN, T0 + 10 * MIN, T0 + 15 * MIN])
      schedules.list(now: T0).map(&.schedule.id).should eq(["nightly", "often"])
      schedules.describe("nope").should be_nil
    end

    it "updates timing, pauses, resumes and deletes" do
      schedules.create(Schedule.new("s", "hold", interval_ms: 5 * MIN, now: T0), now: T0)

      changed = schedules.get("s").not_nil!
      changed.interval_ms = 10 * MIN
      changed.note = "slower"
      schedules.update(changed, now: T0 + MIN)
      schedules.describe("s", now: T0 + MIN).not_nil!.next_run.should eq(T0 + 10 * MIN)
      schedules.get("s").not_nil!.note.should eq("slower")

      schedules.pause("s", now: T0 + 2 * MIN)
      schedules.get("s").not_nil!.paused.should be_true
      store.redis.zscore(schedules.due_key, "s").should be_nil
      scheduler.tick(T0 + 20 * MIN).should eq(0)
      runs_of(client, "s").should be_empty

      schedules.resume("s", now: T0 + 30 * MIN) # the pause is not made up for
      schedules.describe("s", now: T0 + 30 * MIN).not_nil!.next_run.should eq(T0 + 40 * MIN)

      schedules.delete("s").should be_true
      schedules.get("s").should be_nil
      store.redis.zscore(schedules.due_key, "s").should be_nil
      schedules.delete("s").should be_false
      expect_raises(ScheduleNotFound) { schedules.pause("s") }
    end
  end

  describe "firing" do
    it "starts the run for a due fire time, once, and records where it came from" do
      schedules.create(Schedule.new("s", "hold", interval_ms: 5 * MIN, input: JSON.parse(%({"n":1})), now: T0), now: T0)
      scheduler.tick(T0 + 4 * MIN).should eq(0) # not yet
      scheduler.tick(T0 + 5 * MIN).should eq(1)
      scheduler.tick(T0 + 5 * MIN).should eq(0) # already handled

      id = "sched-s-#{T0 + 5 * MIN}"
      state = client.describe(id)
      state.input["n"].as_i.should eq(1)
      state.schedule.not_nil!["schedule_id"].as_s.should eq("s")
      state.schedule.not_nil!["scheduled_at"].as_i64.should eq(T0 + 5 * MIN)
      state.schedule.not_nil!["trigger"].as_s.should eq("schedule")
      state.search_attributes["schedule_id"].as_s.should eq("s")
      state.search_attributes["scheduled_at"].as_i64.should eq(T0 + 5 * MIN)
      client.history(id).first.data["schedule"]["schedule_id"].as_s.should eq("s")
      runs_of(client, "s").map(&.workflow_id).should eq([id])
      client.list(Filter.new.range("scheduled_at", min: Time.unix_ms(T0), max: Time.unix_ms(T0 + 6 * MIN))).map(&.workflow_id).should eq([id])

      info = schedules.describe("s", now: T0 + 5 * MIN).not_nil!
      info.next_run.should eq(T0 + 10 * MIN)
      info.last_run.should eq(T0 + 5 * MIN)
      info.last_workflow_id.should eq(id)
      info.last_outcome.should eq("started")
      info.running_workflow_id.should eq(id)
      info.runs.should eq(1)
    end

    it "starts the schedule's own search attributes too" do
      JoobQPro::Workflows.register_attribute("team", AttributeType::Keyword, store)
      schedules.create(Schedule.new("s", "hold", interval_ms: MIN, overlap: OverlapPolicy::AllowAll, search_attributes: {"team" => JSON::Any.new("ops")}, now: T0), now: T0)
      scheduler.tick(T0 + MIN)
      client.list(Filter.new.eq("team", "ops").eq("schedule_id", "s")).size.should eq(1)
    end

    it "starts each fire time exactly once however many schedulers race for it" do
      schedules.create(Schedule.new("s", "hold", interval_ms: MIN, overlap: OverlapPolicy::AllowAll, catchup_window_ms: 10 * MIN, now: T0), now: T0)
      now = T0 + 5 * MIN # five fire times are due

      done = Channel(Int32).new
      12.times do
        spawn do
          done.send(Scheduler.new(Schedules.new(store)).fire("s", now))
        end
      end
      handled = Array.new(12) { done.receive }.sum

      handled.should eq(5)
      runs_of(client, "s").map(&.workflow_id).sort!.should eq((1..5).map { |i| "sched-s-#{T0 + i * MIN}" }.sort!)
      schedules.describe("s", now: now).not_nil!.runs.should eq(5)
    end

    it "lets only one scheduler lead at a time" do
      other = Scheduler.new(schedules)
      scheduler.leader?.should be_true
      other.leader?.should be_false
      scheduler.leader?.should be_true # renewing
      scheduler.resign
      other.leader?.should be_true
      scheduler.leader?.should be_false
      other.resign
    end

    it "does not start anything for a non-leader tick" do
      schedules.create(Schedule.new("s", "hold", interval_ms: MIN, now: T0), now: T0)
      Scheduler.new(schedules).tap(&.leader?).tick(T0 + MIN)
      scheduler.tick(T0 + 2 * MIN).should eq(0) # someone else leads
      runs_of(client, "s").size.should eq(1)    # only the leader's fire (T0 + MIN); the second is waiting
    end

    it "retries a fire that failed to start, with the same run id" do
      schedules.create(Schedule.new("s", "missing_workflow", interval_ms: MIN, now: T0), now: T0)
      scheduler.tick(T0 + MIN).should eq(0) # the workflow type is not registered: nothing recorded, nothing lost
      schedules.describe("s", now: T0 + MIN).not_nil!.next_run.should eq(T0 + MIN)
      client.register(Definition.new("missing_workflow", [Step.signal("wait", "go")]).validate!)
      store.redis.zadd(schedules.due_key, T0 + MIN, "s") # the claim lease lapses
      scheduler.tick(T0 + MIN).should eq(1)
      client.describe("sched-s-#{T0 + MIN}").name.should eq("missing_workflow")
    end
  end

  describe "catching up" do
    it "runs missed fire times inside the window, oldest first, and drops older ones" do
      schedules.create(Schedule.new("s", "hold", interval_ms: MIN, overlap: OverlapPolicy::AllowAll, catchup_window_ms: 3 * MIN, now: T0), now: T0)
      now = T0 + 10 * MIN + 30_000 # down for ten minutes; fire times T0+1..10 min are due

      scheduler.tick(now)
      started = runs_of(client, "s").map { |s| s.schedule.not_nil!["scheduled_at"].as_i64 }.sort!
      # within the 3 minute window plus the 5 second grace of now: 8, 9, 10 (the 7th is 3.5 minutes old)
      started.should eq([8, 9, 10].map { |i| T0 + i * MIN })

      info = schedules.describe("s", now: now).not_nil!
      info.runs.should eq(3)
      info.missed.should eq(7)
      info.next_run.should eq(T0 + 11 * MIN)
    end

    it "runs nothing old with a zero window, but still runs what is only a tick late" do
      schedules.create(Schedule.new("s", "hold", interval_ms: MIN, overlap: OverlapPolicy::AllowAll, catchup_window_ms: 0_i64, now: T0), now: T0)
      scheduler.tick(T0 + 5 * MIN + 1)
      runs_of(client, "s").map(&.workflow_id).should eq(["sched-s-#{T0 + 5 * MIN}"])
      schedules.describe("s", now: T0).not_nil!.missed.should eq(4)
    end
  end

  describe "overlap" do
    it "skip: leaves the new fire time unstarted while the previous run is open" do
      start_two(schedules, scheduler, client, OverlapPolicy::Skip)
      runs_of(client, "s").map(&.workflow_id).should eq(["sched-s-#{T0 + MIN}"])
      info = schedules.describe("s", now: T0 + 2 * MIN).not_nil!
      {info.skipped, info.runs, info.last_outcome}.should eq({1, 1, "skipped"})

      client.terminate("sched-s-#{T0 + MIN}")
      scheduler.tick(T0 + 3 * MIN)
      runs_of(client, "s").size.should eq(2) # free again
    end

    it "buffer one: holds a single fire time and starts it when the previous run closes" do
      start_two(schedules, scheduler, client, OverlapPolicy::BufferOne)
      runs_of(client, "s").size.should eq(1)
      schedules.describe("s", now: T0 + 2 * MIN).not_nil!.buffered.should eq(T0 + 2 * MIN)
      scheduler.tick(T0 + 3 * MIN) # a third arrives while one is held: dropped
      info = schedules.describe("s", now: T0 + 3 * MIN).not_nil!
      {info.buffered, info.skipped}.should eq({T0 + 2 * MIN, 1})

      client.terminate("sched-s-#{T0 + MIN}")
      scheduler.tick(T0 + 3 * MIN + 1).should be >= 1
      runs_of(client, "s").map(&.workflow_id).should contain("sched-s-#{T0 + 2 * MIN}")
      schedules.describe("s", now: T0).not_nil!.buffered.should be_nil
      store.redis.zscore(schedules.buffered_key, "s").should be_nil
      client.describe("sched-s-#{T0 + 2 * MIN}").schedule.not_nil!["trigger"].as_s.should eq("buffered")
    end

    it "allow all: starts every run" do
      start_two(schedules, scheduler, client, OverlapPolicy::AllowAll)
      runs_of(client, "s").size.should eq(2)
    end

    it "cancel previous: asks the open run to cancel and starts the new one" do
      start_two(schedules, scheduler, client, OverlapPolicy::CancelPrevious)
      client.describe("sched-s-#{T0 + MIN}").cancel_requested.should be_true
      client.describe("sched-s-#{T0 + 2 * MIN}").cancel_requested.should be_false
      runs_of(client, "s").size.should eq(2)
    end
  end

  describe "jitter" do
    it "delays each run by a fixed amount below the jitter, the same for every process" do
      schedule = Schedule.new("s", "hold", interval_ms: MIN, jitter_ms: 20_000_i64, now: T0)
      delays = (1..30).map { |i| schedule.due_at(T0 + i * MIN) - (T0 + i * MIN) }
      delays.all? { |d| d >= 0 && d < 20_000 }.should be_true
      delays.uniq.size.should be > 5 # spread out
      delays.should eq((1..30).map { |i| Schedule.new("s", "hold", interval_ms: MIN, jitter_ms: 20_000_i64, now: 0_i64).due_at(T0 + i * MIN) - (T0 + i * MIN) })

      schedules.create(schedule, now: T0)
      due = schedule.due_at(T0 + MIN)
      scheduler.tick(due - 1).should eq(0)
      scheduler.tick(due).should eq(1)
    end
  end

  describe "limits" do
    it "stops after max_runs" do
      schedules.create(Schedule.new("s", "hold", interval_ms: MIN, overlap: OverlapPolicy::AllowAll, max_runs: 2_i64, catchup_window_ms: 60 * MIN, now: T0), now: T0)
      scheduler.tick(T0 + 5 * MIN)
      runs_of(client, "s").size.should eq(2)
      info = schedules.describe("s", now: T0 + 5 * MIN).not_nil!
      {info.completed, info.next_run, info.runs}.should eq({true, nil, 2})
      store.redis.zscore(schedules.due_key, "s").should be_nil
    end

    it "stops at end_at, and does not begin before start_at" do
      schedules.create(Schedule.new("s", "hold", interval_ms: MIN, overlap: OverlapPolicy::AllowAll, start_at: T0 + 3 * MIN, end_at: T0 + 5 * MIN, catchup_window_ms: 60 * MIN, now: T0), now: T0)
      schedules.describe("s", now: T0).not_nil!.next_run.should eq(T0 + 3 * MIN)
      scheduler.tick(T0 + 20 * MIN)
      runs_of(client, "s").map { |s| s.schedule.not_nil!["scheduled_at"].as_i64 }.sort!.should eq([3, 4, 5].map { |i| T0 + i * MIN })
      schedules.describe("s", now: T0).not_nil!.completed.should be_true
    end
  end

  describe "triggering and backfilling" do
    it "starts a run now without moving the schedule" do
      schedules.create(Schedule.new("s", "hold", interval_ms: 5 * MIN, now: T0), now: T0)
      launched = schedules.trigger("s", now: T0 + MIN)
      launched.outcome.should eq(Launch::Started)
      state = client.describe(launched.workflow_id.not_nil!)
      state.schedule.not_nil!["trigger"].as_s.should eq("manual")
      state.search_attributes["schedule_id"].as_s.should eq("s")

      info = schedules.describe("s", now: T0 + MIN).not_nil!
      {info.next_run, info.runs, info.last_outcome}.should eq({T0 + 5 * MIN, 0, "triggered"})
      schedules.trigger("s", now: T0 + 2 * MIN).outcome.should eq(Launch::Skipped) # overlap: skip
      schedules.trigger("s", overlap: OverlapPolicy::AllowAll, now: T0 + 3 * MIN).outcome.should eq(Launch::Started)
      expect_raises(ScheduleNotFound) { schedules.trigger("nope") }
    end

    it "backfills every fire time in a range, once" do
      schedules.create(Schedule.new("s", "hold", cron: "0 * * * *", now: T0), now: T0)
      from = Time.utc(2027, 1, 14, 0, 0)
      to = Time.utc(2027, 1, 14, 5, 0)

      all = OverlapPolicy::AllowAll
      result = schedules.backfill("s", from, to, overlap: all)
      ids = result.started
      ids.size.should eq(6) # 00:00 .. 05:00
      result.existing.should be_empty
      ids.first.should eq("sched-s-#{from.to_unix_ms}")
      runs_of(client, "s").size.should eq(6)
      client.describe(ids[2]).schedule.not_nil!["trigger"].as_s.should eq("backfill")

      again = schedules.backfill("s", from, to, overlap: all) # nothing new started
      {again.started, again.existing}.should eq({[] of String, ids})
      runs_of(client, "s").size.should eq(6)
      schedules.backfill("s", from, Time.utc(2027, 1, 14, 6, 0), overlap: all).ids.size.should eq(7)
      runs_of(client, "s").size.should eq(7)

      info = schedules.describe("s", now: T0).not_nil!
      info.runs.should eq(0) # the live counters are untouched
      expect_raises(ScheduleError, /at most/) { schedules.backfill("s", Time.utc(2020, 1, 1), Time.utc(2027, 1, 1), force: true) }
    end

    it "does not start a fire time the scheduler already ran" do
      schedules.create(Schedule.new("s", "hold", cron: "* * * * *", overlap: OverlapPolicy::AllowAll, now: T0), now: T0)
      scheduler.tick(T0 + MIN)
      runs_of(client, "s").size.should eq(1)
      result = schedules.backfill("s", Time.unix_ms(T0), Time.unix_ms(T0 + 2 * MIN)) # T0, T0+1m (existing) and T0+2m
      {result.started.size, result.existing}.should eq({2, ["sched-s-#{T0 + MIN}"]})
      runs_of(client, "s").size.should eq(3)
    end
  end

  describe "in a running worker" do
    it "fires on its own, through the whole engine" do
      definition = Definition.new("tick_flow", [Wf.work("only")]).validate!
      Wf.with_engine(definition, activity_workers: 2) do |worker, engine_client|
        worker.schedules.create("live", "tick_flow", interval_ms: 1000_i64, overlap: OverlapPolicy::AllowAll, catchup_window_ms: 0_i64)
        eventually(10.seconds) { runs_of(engine_client, "live").size >= 2 }.should be_true
        runs_of(engine_client, "live").each { |s| s.schedule.not_nil!["schedule_id"].as_s.should eq("live") }
        eventually { runs_of(engine_client, "live").any?(&.status.completed?) }.should be_true
      end
    end
  end
end
