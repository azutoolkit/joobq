require "./engine_support"

include JoobQPro::Workflows

private LIMIT = 1024
private BIG   = "x" * 4000

class BigActivity
  def perform(input : JSON::Any, ctx : JoobQPro::Workflows::ActivityContext) : String
    Wf::Trace.add("big")
    BIG
  end
end

class LoudActivity
  def perform(input : JSON::Any, ctx : JoobQPro::Workflows::ActivityContext) : String
    raise ArgumentError.new(BIG)
  end
end

JoobQPro::Workflows.register_activity(BigActivity)
JoobQPro::Workflows.register_activity(LoudActivity)

# A store capped at `bytes` per event.
private def with_size_cap(*definitions : Definition, bytes : Int32? = LIMIT, &)
  store = Store.new(max_event_bytes: bytes)
  worker = Worker.new(store, scheduler: true)
  definitions.each { |d| worker.register(d) }
  worker.start
  yield worker.client, store
ensure
  worker.try(&.stop)
end

describe "max_event_bytes on activity outcomes" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "fails a step whose output is over the limit once, with EventTooLarge, and compensates" do
    big = Step.new("big", StepKind::Activity, ["a"], activity: "BigActivity",
      retry: RetryPolicy.new(max_attempts: 3, initial_ms: 1, backoff: 1.0))
    flow = Wf.define(Wf.work("a", undo: true), big)

    with_size_cap(flow) do |client, _|
      id = client.start("flow")
      expect_raises(WorkflowFailed) { client.result(id, 10.seconds) }

      step = client.describe(id).step("big")
      step.status.should eq(StepStatus::Failed)
      step.attempt.should eq(1)
      step.error.not_nil!["type"].as_s.should eq("JoobQPro::Workflows::EventTooLarge")
      Wf::Trace.count("big").should eq(1)
      Wf::Trace.entries.should contain("undo:a")
    end
  end

  it "fails a step whose error message is over the limit with the message cut short" do
    loud = Step.new("loud", StepKind::Activity, activity: "LoudActivity", retry: RetryPolicy.new(max_attempts: 1))
    flow = Wf.define(loud)

    with_size_cap(flow) do |client, _|
      id = client.start("flow")
      expect_raises(WorkflowFailed) { client.result(id, 10.seconds) }

      error = client.describe(id).step("loud").error.not_nil!
      error["type"].as_s.should eq("ArgumentError")
      error["message"].as_s.bytesize.should be < LIMIT * 2
      error["message"].as_s.should start_with("xxx")
    end
  end

  it "records the same StepFailed when a remote worker completes with an oversized output" do
    queue = JoobQPro::Workflows.task_queue_name("sdk-q")
    step = Step.new("a", StepKind::Activity, activity: "flow/a", input: JSON.parse(%({"name":"a"})))
    flow = Wf.define(step, task_queue: "sdk-q")

    with_size_cap(flow) do |client, store|
      id = client.start("flow")
      eventually(5.seconds) { store.redis.llen(JoobQ::Keys.queue(queue)) > 0 }.should be_true
      job = ActivityJob.from_json(store.redis.lpop(JoobQ::Keys.queue(queue)).to_s)

      RemoteActivities.begin(job, store: store).should be_true
      RemoteActivities.complete(job, JSON.parse(BIG.to_json), store: store).should be_true
      failed = client.describe(id).step("a")
      failed.status.should eq(StepStatus::Failed)
      failed.error.not_nil!["type"].as_s.should eq("JoobQPro::Workflows::EventTooLarge")
    end
  end
end
