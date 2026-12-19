require "./engine_support"

include JoobQPro::Workflows

# joobq 0.6+ claims with a blocking dispatcher: one already waiting on the queue when it is paused still takes a job
# pushed within its 0.5 s block. Wait that out before expecting a job to stay queued.
private PAUSE_SETTLE = 700.milliseconds

describe "workflow engine (real Redis, real joobq queue)" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "runs a chain of activities, passing outputs along" do
    add1 = Step.new("first", StepKind::Activity, activity: "AddActivity", input: JSON.parse(%({"a":"${input.x}","b":2})))
    add2 = Step.new("second", StepKind::Activity, ["first"], activity: "AddActivity",
      input: JSON.parse(%({"a":"${steps.first.output}","b":10})))
    flow = Wf.define(add1, add2)

    Wf.with_engine(flow) do |_, client|
      id = client.start("flow", {x: 1})
      client.result(id, 10.seconds).to_json.should eq(%({"first":3,"second":13}))
      client.describe(id).status.should eq(WorkflowStatus::Completed)
    end
  end

  it "retries a flaky activity with backoff until it succeeds" do
    policy = RetryPolicy.new(max_attempts: 4, initial_ms: 50, backoff: 1.0)
    flaky = Step.new("flaky", StepKind::Activity, activity: "FlakyActivity",
      input: JSON.parse(%({"succeed_on":3})), retry: policy)

    Wf.with_engine(Wf.define(flaky)) do |_, client|
      id = client.start("flow")
      client.result(id, 10.seconds)["flaky"].as_s.should eq("ok on 3")
      Wf::Trace.entries.should eq(["flaky:1", "flaky:2", "flaky:3"])
    end
  end

  it "undoes completed steps newest first when a later step fails" do
    boom = Step.new("boom", StepKind::Activity, ["b"], activity: "BoomActivity")
    flow = Wf.define(Wf.work("a", undo: true), Wf.work("b", ["a"], undo: true), boom)

    Wf.with_engine(flow) do |_, client|
      id = client.start("flow")
      error = expect_raises(WorkflowFailed) { client.result(id, 10.seconds) }
      error.failure.try(&.["message"].as_s).should eq("kaput")

      Wf::Trace.entries.should eq(["do:a", "do:b", "boom", "undo:b", "undo:a"])
      client.describe(id).status.should eq(WorkflowStatus::Failed)
    end
  end

  it "fails a step at once when its activity raises core's JoobQ::NonRetryableError" do
    JoobQPro::Workflows::NonRetryableError.new("x").should be_a(JoobQ::NonRetryableError)
    policy = RetryPolicy.new(max_attempts: 4, initial_ms: 50, backoff: 1.0)
    declined = Step.new("declined", StepKind::Activity, activity: "DeclinedActivity", retry: policy)

    Wf.with_engine(Wf.define(declined)) do |_, client|
      id = client.start("flow")
      error = expect_raises(WorkflowFailed) { client.result(id, 10.seconds) }
      error.failure.try(&.["message"].as_s).should eq("declined")
      Wf::Trace.entries.should eq(["declined:1"])
    end
  end

  it "waits for a signal and completes with its payload" do
    flow = Wf.define(Wf.work("prepare"), Step.new("approval", StepKind::Signal, ["prepare"], signal: "approve"))

    Wf.with_engine(flow) do |_, client|
      id = client.start("flow")
      eventually { client.describe(id).step("approval").status.waiting? }.should be_true

      client.signal(id, "approve", {by: "ops"}).should be_true
      client.result(id, 10.seconds)["approval"].to_json.should eq(%({"by":"ops"}))
    end
  end

  it "fires a timer step after its duration" do
    flow = Wf.define(Step.new("pause", StepKind::Timer, duration_ms: 300), Wf.work("after", ["pause"]))

    Wf.with_engine(flow) do |_, client|
      started = Time.instant
      id = client.start("flow")
      client.result(id, 10.seconds)
      (Time.instant - started).should be >= 300.milliseconds
    end
  end

  it "runs a child workflow and continues with its output" do
    child = Definition.new("child", [Wf.work("inner")]).validate!
    parent = Definition.new("parent", [Step.new("kid", StepKind::ChildWorkflow, workflow: "child"), Wf.work("after", ["kid"])]).validate!

    Wf.with_engine(child, parent) do |_, client|
      id = client.start("parent")
      client.result(id, 10.seconds).to_json.should eq(%({"kid":{"inner":"inner"},"after":"after"}))
    end
  end

  it "terminates a running workflow" do
    slow = Step.new("slow", StepKind::Activity, activity: "SlowActivity", input: JSON.parse(%({"ms":1500})))

    Wf.with_engine(Wf.define(slow)) do |_, client|
      id = client.start("flow")
      eventually { client.describe(id).step("slow").status.running? }.should be_true

      client.terminate(id, "enough").should be_true
      client.describe(id).status.should eq(WorkflowStatus::Terminated)
      client.signal(id, "late").should be_false
    end
  end

  it "fails a step that exceeds its timeout" do
    slow = Step.new("slow", StepKind::Activity, activity: "SlowActivity", input: JSON.parse(%({"ms":3000})), timeout_ms: 300)

    Wf.with_engine(Wf.define(slow)) do |_, client|
      id = client.start("flow")
      error = expect_raises(WorkflowFailed) { client.result(id, 10.seconds) }
      error.failure.try(&.["type"].as_s).should eq("timeout")
    end
  end

  it "re-dispatches an activity whose joobq job was lost" do
    step = Step.new("lost", StepKind::Activity, activity: "DoActivity", input: JSON.parse(%({"name":"lost"})),
      schedule_to_start_ms: 300)

    Wf.with_engine(Wf.define(step)) do |worker, client|
      worker.queue.pause!
      sleep PAUSE_SETTLE
      id = client.start("flow")
      eventually { Wf.store.redis.llen(JoobQ::Keys.queue(QUEUE)) == 1 }.should be_true

      Wf.store.redis.del(JoobQ::Keys.queue(QUEUE)) # the job vanishes
      worker.queue.resume!

      client.result(id, 10.seconds)["lost"].as_s.should eq("lost")
    end
  end

  it "keeps re-dispatching a lost job until one survives" do
    step = Step.activity("lost", "DoActivity", input: JSON.parse(%({"name":"lost"})), schedule_to_start_ms: 200_i64)

    Wf.with_engine(Wf.define(step)) do |worker, client|
      worker.queue.pause!
      sleep PAUSE_SETTLE
      id = client.start("flow")
      2.times do # the job is lost, re-sent after the deadline, and lost again
        eventually(8.seconds) { Wf.store.redis.llen(JoobQ::Keys.queue(QUEUE)) == 1 }.should be_true
        Wf.store.redis.del(JoobQ::Keys.queue(QUEUE))
      end
      eventually(8.seconds) { Wf.store.redis.llen(JoobQ::Keys.queue(QUEUE)) == 1 }.should be_true
      worker.queue.resume!

      client.result(id, 10.seconds)["lost"].as_s.should eq("lost")
    end
  end

  it "fails the parent promptly when its child is terminated" do
    child = Definition.new("kid", [Step.activity("slow", "SlowActivity", input: JSON.parse(%({"ms":5000})))]).validate!
    parent = Definition.new("dad", [Step.child("kid", "kid")]).validate!

    Wf.with_engine(child, parent) do |_, client|
      id = client.start("dad")
      child_id = "#{id}/kid/1"
      eventually { Wf.store.exists?(child_id) && client.describe(child_id).step("slow").status.running? }.should be_true

      client.terminate(child_id).should be_true

      expect_raises(WorkflowFailed) { client.result(id, 5.seconds) }
    end
  end

  it "answers queries from the folded state and lists runs" do
    flow = Definition.new("flow", [Wf.work("a")], queries: {"first_output" => "${steps.a.output}"}).validate!

    Wf.with_engine(flow) do |_, client|
      id = client.start("flow")
      client.result(id, 10.seconds)

      client.query(id, "first_output").as_s.should eq("a")
      client.query(id, "steps").to_json.should eq(%({"a":"completed"}))
      client.list(WorkflowStatus::Completed).map(&.workflow_id).should eq([id])
      client.history(id).map(&.type).first.should eq(EventType::WorkflowStarted)
    end
  end
end
