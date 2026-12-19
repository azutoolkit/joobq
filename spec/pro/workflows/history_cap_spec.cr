require "./engine_support"

include JoobQPro::Workflows

private LIMIT = 12_i64

# A step that retries (almost) for ever, so its history only grows.
private def runaway
  policy = RetryPolicy.new(max_attempts: 1_000_000, initial_ms: 1, max_ms: 1)
  step = Step.new("loop", StepKind::Activity, activity: "FlakyActivity",
    input: JSON.parse(%({"succeed_on":1000000})), retry: policy)
  Wf.define(step)
end

describe "max_history_events" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "fails a run whose history outgrows the cap with history_limit_exceeded" do
    store = Store.new(max_history_events: LIMIT)
    worker = Worker.new(store, scheduler: true)
    worker.register(runaway)
    worker.start
    client = worker.client
    id = client.start("flow")

    eventually(15.seconds) { client.describe(id).status.failed? }.should be_true
    failure = client.describe(id).failure.not_nil!
    failure["type"].as_s.should eq("history_limit_exceeded")
    failure["retryable"].as_bool.should be_false
    events = client.history(id, 0_i64, 1000)
    events.size.should be <= LIMIT + 2
    events.last.type.should eq(EventType::WorkflowFailed)
  ensure
    worker.try(&.stop)
  end

  it "refuses further writes to the failed run" do
    store = Store.new(max_history_events: LIMIT)
    worker = Worker.new(store, scheduler: true)
    worker.register(runaway)
    worker.start
    client = worker.client
    id = client.start("flow")
    eventually(15.seconds) { client.describe(id).status.failed? }.should be_true
    size = client.history(id, 0_i64, 1000).size

    client.signal(id, "late", {a: 1}).should be_false
    sleep 200.milliseconds
    client.history(id, 0_i64, 1000).size.should eq(size)
    client.describe(id).status.should eq(WorkflowStatus::Failed)
  ensure
    worker.try(&.stop)
  end
end
