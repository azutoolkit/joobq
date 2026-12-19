require "./engine_support"

include JoobQPro::Workflows

private CAP = 10_i64

# Waits for a signal nobody sends, so only the specs' own signals grow its history.
private def holder : Definition
  Definition.new("hold", [Step.signal("wait", "never")]).validate!
end

private def with_cap(definition : Definition, cap : Int64?, &)
  worker = Worker.new(Store.new(max_history_events: cap), scheduler: true)
  worker.register(definition)
  worker.start
  yield worker.client
ensure
  worker.try(&.stop)
end

private def seq_of(client : Client, id : String) : Int32
  client.history(id, 0_i64, 1000).size
end

describe "max_history_events on blind appends and closing changes" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "defaults max_history_events to 50_000" do
    Store.new.max_history_events.should eq(50_000_i64)
  end

  it "never caps a store built with max_history_events: nil" do
    with_cap(holder, nil) do |client|
      id = client.start("hold")
      (1..12).map { |i| client.signal(id, "other", {n: i}) }.all?.should be_true
      client.describe(id).status.should_not eq(WorkflowStatus::Failed)
      client.describe(id).status.running?.should be_true
      client.history(id, 0_i64, 1000).size.should be > CAP + 2
    end
  end

  it "fails a signal-waiting run at the cap and refuses the signal that crossed it" do
    with_cap(holder, CAP) do |client|
      id = client.start("hold")
      accepted = (1..12).map { |i| client.signal(id, "other", {n: i}) }

      accepted.should contain(true)
      accepted.last.should be_false
      accepted.index(false).not_nil!.should eq(accepted.rindex(true).not_nil! + 1)
      eventually(10.seconds) { client.describe(id).status.failed? }.should be_true
      client.describe(id).failure.not_nil!["type"].as_s.should eq("history_limit_exceeded")
      client.history(id, 0_i64, 1000).size.should be <= CAP + 2
    end
  end

  it "lets terminate land on a run exactly at the cap" do
    with_cap(holder, CAP) do |client|
      id = client.start("hold")
      while seq_of(client, id) < CAP
        client.signal(id, "other", {n: 1}).should be_true
      end
      seq_of(client, id).should eq(CAP)

      client.terminate(id).should be_true
      client.describe(id).status.should eq(WorkflowStatus::Terminated)
      client.history(id, 0_i64, 1000).map(&.type).should_not contain(EventType::WorkflowFailed)
    end
  end

  it "continues a loop as new before the cap, so no run of the chain fails" do
    steps = [Wf.work("a")] + (1..8).map { |i| Wf.work("s#{i}", [i == 1 ? "a" : "s#{i - 1}"]) }
    cycle = Definition.new("cycle", steps, continue_as_new: ContinuePolicy.new(max_events: 32)).validate!

    with_cap(cycle, 40_i64) do |client|
      id = client.start("cycle")
      eventually(20.seconds) { client.runs(id).size >= 4 }.should be_true

      client.terminate(id)
      client.runs(id).each { |run| client.describe(run).status.should_not eq(WorkflowStatus::Failed) }
    end
  end
end

private def failures(client : Client) : Int64
  client.history_limit_failures
end

# Fills a fresh signal-waiting run to the cap exactly.
private def run_at_cap(client : Client, prefix : String) : String
  id = client.start("hold", id: "#{prefix}-#{Random::Secure.hex(4)}")
  while seq_of(client, id) < CAP
    client.signal(id, "other", {n: 1})
  end
  id
end

describe "history_limit_failures" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "counts 0 on a fresh Redis, then one per run failed by the cap" do
    with_cap(holder, CAP) do |client|
      failures(client).should eq(0_i64)
      2.times do |n|
        id = run_at_cap(client, "cap")
        client.signal(id, "other", {n: 2}).should be_false
        failures(client).should eq(n + 1_i64)
      end
    end
  end

  it "does not count a run failed by an activity" do
    boom = Definition.new("boom", [Step.new("boom", StepKind::Activity, activity: "BoomActivity")]).validate!
    Wf.with_engine(boom) do |_, client|
      expect_raises(WorkflowFailed) { client.result(client.start("boom"), 10.seconds) }
      failures(client).should eq(0_i64)
    end
  end

  it "does not count a run quarantined as engine_error" do
    store = Wf.store
    store.start(holder, "quarantined", JSON::Any.new(nil))
    store.redis.del(store.key("def", "hold", holder.hash_id)) # nobody can find its definition
    orchestrator = Orchestrator.new(store, DefinitionCache.new(store))
    Orchestrator::MAX_DECIDE_FAILURES.times { orchestrator.process("quarantined") }

    store.load("quarantined").not_nil![0].failure.try(&.["type"].as_s).should eq("engine_error")
    failures(Client.new(store)).should eq(0_i64)
  end

  it "counts a run once when two stores write past the cap at the same time" do
    with_cap(holder, CAP) do |client|
      other = Client.new(Store.new(max_history_events: CAP))
      2.times do
        id = run_at_cap(client, "race")
        done = Channel(Bool).new(2)
        [client, other].each { |c| spawn { done.send(c.signal(id, "other", {n: 2})) } }
        2.times { done.receive.should be_false }
      end
      failures(client).should eq(2_i64)
    end
  end
end
