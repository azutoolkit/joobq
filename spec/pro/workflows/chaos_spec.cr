require "./engine_support"

include JoobQPro::Workflows

# A store whose first write of a step's completion fails, like a Redis outage would.
class FlakyCommitStore < Store
  property fail_next_completion = true

  def commit(id : String, state : State, seq : Int64, change : Change,
             starting : Starting? = nil, now : Int64 = Time.utc.to_unix_ms) : Appended
    if fail_next_completion && change.events.any?(&.type.step_completed?)
      @fail_next_completion = false
      raise Redis::Error.new("connection lost")
    end
    super
  end
end

# Failure modes the design promises to survive, exercised against a real Redis.
describe "workflow engine failure modes" do
  store = Wf.store

  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  one_step = -> { Wf.define(Step.new("only", StepKind::Activity, activity: "AddActivity", input: JSON.parse(%({"a":1,"b":2})))) }

  describe "writers" do
    it "rejects the second of two appends made from the same sequence" do
      store.start(one_step.call, "w1", JSON::Any.new(nil))
      state, seq = store.load("w1").not_nil!
      change = Store::Change.new([HistoryEvent.build(EventType::SignalReceived, name: "x", payload: 1)])

      store.commit("w1", state, seq, change).code.should eq(Store::Code::Ok)
      store.commit("w1", state, seq, change).code.should eq(Store::Code::SeqConflict)
    end

    it "records every one of many concurrent signals exactly once, in a gap-free sequence" do
      client = Client.new(store)
      store.start(Definition.new("sig", [Step.new("wait", StepKind::Signal, signal: "never")]).validate!, "w3", JSON::Any.new(nil))
      done = Channel(Bool).new(40)

      40.times do |i|
        spawn do
          done.send(client.signal("w3", "burst", i))
        rescue
          done.send(false) # a crash must fail the example, not hang it
        end
      end
      40.times.all? { done.receive }.should be_true

      events = store.events("w3", 0, 500)
      events.select(&.type.signal_received?).size.should eq(40)
      events.map(&.seq).should eq((1..events.size).map(&.to_i64).to_a)
    end

    it "refuses to append to a closed workflow" do
      store.start(one_step.call, "w4", JSON::Any.new(nil))
      client = Client.new(store)
      client.terminate("w4").should be_true

      client.signal("w4", "late").should be_false
    end

    it "starting an existing id is a no-op" do
      store.start(one_step.call, "w5", JSON::Any.new(nil)).should be_true
      store.start(one_step.call, "w5", JSON::Any.new(nil)).should be_false
      store.events("w5").size.should eq(1)
    end
  end

  describe "leases" do
    it "lets one orchestrator own a workflow at a time" do
      store.acquire("w6", "a").should be_true
      store.acquire("w6", "b").should be_false

      store.release("w6", "b") # not the owner: ignored
      store.acquire("w6", "b").should be_false

      store.release("w6", "a")
      store.acquire("w6", "b").should be_true
    end

    it "keeps a run due when it is claimed while another orchestrator still holds its lease" do
      definitions = DefinitionCache.new(store)
      definitions.register(one_step.call)
      store.start(one_step.call, "w9", JSON::Any.new(nil))
      # The holder has settled the run and not released it yet when a wake-up arrives and is claimed here.
      store.acquire("w9", "holder").should be_true
      store.drop_ready("w9")
      store.wake("w9")
      orchestrator = Orchestrator.new(store, definitions)
      orchestrator.tick.should eq(1)
      store.load("w9").not_nil![0].step("only").status.should eq(StepStatus::Pending) # refused: the holder has it
      store.release("w9", "holder")

      eventually(2.seconds) { orchestrator.tick > 0 }.should be_true
      store.load("w9").not_nil![0].step("only").status.should eq(StepStatus::Scheduled)
    end

    it "does not put off a wake-up that came after the refused claim, nor bring back a run that is gone" do
      definitions = DefinitionCache.new(store)
      store.start(one_step.call, "w10", JSON::Any.new(nil))
      store.acquire("w10", "holder").should be_true
      store.wake("w10", 5_i64)
      Orchestrator.new(store, definitions).process("w10")
      store.redis.zscore(store.key("ready"), "w10").not_nil!.to_f.should eq(5.0)

      store.acquire("ghost", "holder").should be_true
      Orchestrator.new(store, definitions).process("ghost")
      store.redis.zscore(store.key("ready"), "ghost").should be_nil
    end

    it "lets another orchestrator take over after the holder dies" do
      definitions = DefinitionCache.new(store)
      definitions.register(one_step.call)
      store.start(one_step.call, "w7", JSON::Any.new(nil))

      store.acquire("w7", "crashed-orchestrator").should be_true # holds the lease and never returns
      orchestrator = Orchestrator.new(store, definitions)

      orchestrator.process("w7")
      store.load("w7").not_nil![0].step("only").status.should eq(StepStatus::Pending) # blocked

      store.redis.pexpire(store.key("lease", "w7"), 10) # the lease lapses
      sleep 30.milliseconds
      orchestrator.process("w7")
      store.load("w7").not_nil![0].step("only").status.should eq(StepStatus::Scheduled)
    end
  end

  describe "timers" do
    it "keeps a claimed timer until it is handled, so a crash does not lose it" do
      step = Step.new("pause", StepKind::Timer, duration_ms: 100)
      store.start(Definition.new("t", [step]).validate!, "w8", JSON::Any.new(nil))
      definitions = DefinitionCache.new(store)
      definitions.register(Definition.new("t", [step]).validate!)
      Orchestrator.new(store, definitions).process("w8")

      due = Time.utc.to_unix_ms + 1000
      claimed = store.claim_timers(now: due)
      claimed.size.should eq(1)
      store.claim_timers(now: due).should be_empty # leased by the first claimer

      later = due + Store::LEASE_MS + 1 # the claimer crashed without handling it
      store.claim_timers(now: later).should eq(claimed)
    end

    it "does not fire the same timer twice" do
      step = Step.new("pause", StepKind::Timer, duration_ms: 50)
      definition = Definition.new("t", [step]).validate!
      definitions = DefinitionCache.new(store)
      definitions.register(definition)
      store.start(definition, "w9", JSON::Any.new(nil))
      Orchestrator.new(store, definitions).process("w9")
      reconciler = Reconciler.new(store, definitions)

      reconciler.tick(Time.utc.to_unix_ms + 1000)
      store.redis.zadd(store.key("timers"), 0, store.timer_member("w9", "pause")) # replayed after a crash
      reconciler.tick(Time.utc.to_unix_ms + 1000)

      store.events("w9").count(&.type.timer_fired?).should eq(1)
    end
  end

  describe "duplicate delivery" do
    it "runs an activity once even if joobq delivers its job twice" do
      definitions = DefinitionCache.new(store)
      definitions.register(one_step.call)
      store.start(one_step.call, "w10", JSON::Any.new(nil))
      Orchestrator.new(store, definitions).process("w10")

      payload = store.redis.lpop(JoobQ::Keys.queue(QUEUE)).to_s
      job = ActivityJob.from_json(payload)
      Runtime.store = store

      ActivityRunner.run(job)
      ActivityRunner.run(job) # redelivery after the first already finished

      Wf::Trace.count("add").should eq(1)
      store.events("w10").count(&.type.step_completed?).should eq(1)
    end

    it "ignores the result of a superseded attempt" do
      policy = RetryPolicy.new(max_attempts: 2, initial_ms: 0)
      step = Step.new("only", StepKind::Activity, activity: "AddActivity", input: JSON.parse(%({"a":1,"b":2})), retry: policy)
      definition = Wf.define(step)
      definitions = DefinitionCache.new(store)
      definitions.register(definition)
      store.start(definition, "w11", JSON::Any.new(nil))
      orchestrator = Orchestrator.new(store, definitions)
      orchestrator.process("w11")
      attempt_one = ActivityJob.from_json(store.redis.lpop(JoobQ::Keys.queue(QUEUE)).to_s)
      Runtime.store = store

      # attempt 1 is declared timed out and attempt 2 is scheduled...
      Client.new(store, definitions)
      store.modify("w11") { |_, _| Store::Change.new([HistoryEvent.build(EventType::StepTimedOut, step_id: "only", attempt: 1, kind: "start_to_close")]) }
      store.wake("w11")
      orchestrator.process("w11")
      store.load("w11").not_nil![0].step("only").status.should eq(StepStatus::RetryWait)
      store.events("w11").last.type.should eq(EventType::StepRetrying)

      # ...so a late attempt-1 job must not change anything.
      before = store.events("w11").size
      ActivityRunner.run(attempt_one)
      store.events("w11").size.should eq(before)
    end
  end

  describe "undecidable workflows" do
    it "fails a workflow that cannot be decided instead of retrying it forever" do
      definitions = DefinitionCache.new(store)
      store.start(one_step.call, "w12", JSON::Any.new(nil))
      store.redis.del(store.key("def", "flow", one_step.call.hash_id)) # nobody can find its definition
      orchestrator = Orchestrator.new(store, definitions)

      Orchestrator::MAX_DECIDE_FAILURES.times { orchestrator.process("w12") }

      state = store.load("w12").not_nil![0]
      state.status.should eq(WorkflowStatus::Failed)
      state.failure.try(&.["type"].as_s).should eq("engine_error")
    end

    it "counts only consecutive failures, so healthy workflows are never quarantined" do
      definitions = DefinitionCache.new(store)
      definition = one_step.call
      store.start(definition, "w13", JSON::Any.new(nil))
      orchestrator = Orchestrator.new(store, definitions)
      key = store.key("def", definition.name, definition.hash_id)
      body = store.redis.get(key).not_nil!

      (Orchestrator::MAX_DECIDE_FAILURES - 1).times do
        store.redis.del(key)
        orchestrator.process("w13")
      end
      store.redis.set(key, body)
      orchestrator.process("w13") # a good decision resets the count
      store.redis.get(store.key("poison", "w13")).should be_nil

      store.redis.del(key)
      (Orchestrator::MAX_DECIDE_FAILURES - 1).times { orchestrator.process("w13") }
      store.load("w13").not_nil![0].status.should eq(WorkflowStatus::Running)
    end
  end

  describe "wake-ups" do
    it "keeps a parent's ready entry when a child closes while the parent is being decided" do
      store.start(one_step.call, "w14", JSON::Any.new(nil))
      mark = store.wake_mark("w14")
      _, seq = store.load("w14").not_nil!
      store.redis.hincrby(store.key("meta", "w14"), "wake", 1) # a child closes mid-decision

      store.settle("w14", seq, mark)

      store.redis.zscore(store.key("ready"), "w14").should_not be_nil
    end
  end

  describe "recording outcomes" do
    it "does not turn a finished activity into a failure when recording it fails" do
      flaky = FlakyCommitStore.new(store.redis)
      definition = one_step.call
      definitions = DefinitionCache.new(flaky)
      definitions.register(definition)
      flaky.start(definition, "w15", JSON::Any.new(nil))
      Orchestrator.new(flaky, definitions).process("w15")
      Runtime.store = flaky

      ActivityRunner.run(ActivityJob.from_json(store.redis.lpop(JoobQ::Keys.queue(QUEUE)).to_s))

      store.events("w15").none?(&.type.step_failed?).should be_true
    end
  end

  describe "ids" do
    it "rejects workflow ids that would corrupt keys and members" do
      client = Client.new(store)
      client.register(one_step.call)

      expect_raises(ArgumentError) { client.start("flow", id: "bad|id") }
      expect_raises(ArgumentError) { client.start("flow", id: "has/slash") }
    end
  end
end

describe "a Redis reload" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  # DEBUG RELOAD saves the dataset and loads it back, as a restart with persistence would. Redis 7
  # allows it only when started with `--enable-debug-command yes`; the example is skipped otherwise.
  it "does not lose a running workflow: its timer and the rest of the run survive" do
    reload = -> { Wf.store.redis.command(["DEBUG", "RELOAD"]) }
    begin
      reload.call
    rescue ex : Redis::Error
      pending!("start Redis with --enable-debug-command yes to run this (#{ex.message})")
    end
    flow = Wf.define(Wf.work("before"), Step.new("pause", StepKind::Timer, ["before"], duration_ms: 1500), Wf.work("after", ["pause"]))

    Wf.with_engine(flow) do |_, client|
      id = client.start("flow")
      eventually { client.describe(id).step("pause").status.running? }.should be_true

      reload.call # the timer is pending, the engine is mid-run

      client.result(id, 20.seconds)
      client.describe(id).status.should eq(WorkflowStatus::Completed)
      client.describe(id).step("after").status.completed?.should be_true
    end
  end
end
