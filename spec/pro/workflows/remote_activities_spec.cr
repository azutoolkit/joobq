require "./engine_support"

include JoobQPro::Workflows

# A definition with a `task_queue` is conducted by the engine like any other, but its activities go to that queue
# for a worker outside this process, which reports through RemoteActivities with ActivityRunner's own checks.
module Remote
  QUEUE_NAME = JoobQPro::Workflows.task_queue_name("sdk-q")

  # The next job on the remote queue, waiting up to `wait` for the engine to send one.
  def self.take(wait : Time::Span = 5.seconds) : ActivityJob
    deadline = Time.instant + wait
    loop do
      if raw = Wf.store.redis.lpop(JoobQ::Keys.queue(QUEUE_NAME))
        return ActivityJob.from_json(raw.to_s)
      end
      raise "nothing was sent to #{QUEUE_NAME}" if Time.instant > deadline
      sleep 20.milliseconds
    end
  end

  def self.step(id : String, deps = [] of String, **options) : Step
    Step.new(id, StepKind::Activity, deps, **{activity: "flow/#{id}", input: JSON.parse(%({"name":"#{id}"}))}.merge(options))
  end
end

describe "remote activities (Definition#task_queue)" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  it "leaves the JSON, and so the hash, of a definition without a task queue unchanged" do
    plain = Wf.define(Remote.step("a"))
    plain.to_json.should_not contain("task_queue")
    plain.hash_id.should eq("561b787e169e101e") # computed on 0.3.2, before the field existed
    Wf.define(Remote.step("a"), task_queue: "sdk-q").hash_id.should_not eq(plain.hash_id)
  end

  it "refuses an invalid task queue name" do
    expect_raises(DefinitionError, /invalid task queue/) { Wf.define(Remote.step("a"), task_queue: "no spaces") }
  end

  it "sends the activities to the definition's queue, wakes its workers, and runs the workflow on their outcomes" do
    flow = Wf.define(Remote.step("a"), Remote.step("b", ["a"]), task_queue: "sdk-q")
    woken = Channel(String).new(8)
    subscribed = Channel(Nil).new
    spawn do
      Redis.new(host: ENV["REDIS_HOST"]? || "localhost", port: (ENV["REDIS_PORT"]? || "6379").to_i).subscribe(ACTIVITY_CHANNEL) do |on|
        on.subscribe { |_, _| subscribed.send(nil) }
        on.message { |_, message| woken.send(message) }
      end
    end
    select
    when subscribed.receive
    when timeout(5.seconds) then raise "could not subscribe to #{ACTIVITY_CHANNEL}"
    end

    Wf.with_engine(flow) do |_, client|
      id = client.start("flow", {x: 1})
      job = Remote.take
      select
      when queue = woken.receive then queue.should eq(Remote::QUEUE_NAME)
      when timeout(5.seconds) then raise "no wake-up was published"
      end
      Wf.store.redis.llen(JoobQ::Keys.queue(QUEUE)).should eq(0) # Crystal workers never see it
      {job.step_id, job.activity, job.attempt, job.kind}.should eq({"a", "flow/a", 1, "activity"})

      RemoteActivities.begin(job, store: Wf.store).should be_true
      RemoteActivities.begin(job, store: Wf.store).should be_false # a duplicate delivery does not start it twice
      RemoteActivities.complete(job, JSON.parse(%("A")), store: Wf.store).should be_true
      RemoteActivities.complete(job, JSON.parse(%("again")), store: Wf.store).should be_false # the outcome is recorded once

      second = Remote.take
      second.step_id.should eq("b")
      RemoteActivities.begin(second, store: Wf.store).should be_true
      RemoteActivities.complete(second, JSON.parse(%("B")), store: Wf.store).should be_true

      client.result(id, 10.seconds).to_json.should eq(%({"a":"A","b":"B"}))
    end
  end

  it "retries a remote failure with the step's policy and compensates on a non-retryable one, all on the queue" do
    policy = RetryPolicy.new(max_attempts: 2, initial_ms: 10, backoff: 1.0)
    undo = Compensation.new("flow/undo", JSON.parse(%({"name":"a"})))
    flow = Wf.define(Remote.step("a", compensate: undo), Remote.step("b", ["a"], retry: policy), task_queue: "sdk-q")

    Wf.with_engine(flow) do |_, client|
      id = client.start("flow")
      a = Remote.take
      RemoteActivities.begin(a, store: Wf.store)
      RemoteActivities.complete(a, JSON.parse(%("A")), store: Wf.store)

      first = Remote.take
      RemoteActivities.begin(first, store: Wf.store)
      RemoteActivities.fail(first, "Timeout::Error", "flaky", store: Wf.store).should be_true
      retried = Remote.take
      {retried.step_id, retried.attempt}.should eq({"b", 2})
      RemoteActivities.begin(retried, store: Wf.store)
      RemoteActivities.fail(retried, "CardDeclined", "declined", retryable: false, store: Wf.store).should be_true

      compensation = Remote.take
      {compensation.kind, compensation.activity, compensation.step_id}.should eq({"compensation", "flow/undo", "compensate:a"})
      RemoteActivities.begin(compensation, store: Wf.store).should be_true
      RemoteActivities.complete(compensation, JSON.parse(%("undone")), store: Wf.store)

      error = expect_raises(WorkflowFailed) { client.result(id, 10.seconds) }
      error.failure.try(&.["message"].as_s).should eq("declined")
    end
  end

  it "keeps a remote activity's heartbeat alive and tells it once the run is cancelled" do
    flow = Wf.define(Remote.step("a", heartbeat_ms: 60_000_i64), task_queue: "sdk-q")

    Wf.with_engine(flow) do |_, client|
      id = client.start("flow")
      job = Remote.take
      RemoteActivities.begin(job, store: Wf.store)
      RemoteActivities.heartbeat(job, store: Wf.store).should be_false
      client.cancel(id, "stop")
      RemoteActivities.heartbeat(job, store: Wf.store).should be_true
    end
  end

  it "does not pin a task-queue run to a default build, and refuses an explicit one" do
    flow = Wf.define(Remote.step("a"), task_queue: "sdk-q")
    Wf.with_engine(flow) do |_, client|
      client.builds.register("b1")
      client.builds.promote("*", "b1")
      id = client.start("flow")
      client.describe(id).build_set.should be_nil
      Remote.take.build_set.should be_nil
      expect_raises(BuildError, /task queue sdk-q/) { client.start("flow", build: "b1") }
    end
  end

  it "sends a lost remote job again when its schedule-to-start deadline passes" do
    flow = Wf.define(Remote.step("a", schedule_to_start_ms: 300_i64), task_queue: "sdk-q")
    Wf.with_engine(flow) do |_, client|
      id = client.start("flow")
      lost = Remote.take # a worker took it and died before RemoteActivities.begin
      again = Remote.take(10.seconds)
      {again.step_id, again.attempt}.should eq({lost.step_id, lost.attempt})
      again.queue.should eq(Remote::QUEUE_NAME)
      RemoteActivities.begin(again, store: Wf.store).should be_true
      RemoteActivities.complete(again, JSON.parse(%("A")), store: Wf.store).should be_true
      client.result(id, 10.seconds).to_json.should eq(%({"a":"A"}))
    end
  end

  it "takes a task queue from the DSL" do
    builder = JoobQPro::Workflows::WorkflowBuilder.new("dsl-flow", task_queue: "sdk-q")
    builder.timer(:pause, for: 1.second)
    blueprint = builder.finish
    blueprint.definition.task_queue.should eq("sdk-q")
  end

  it "conducts a task-queue workflow from a conductor-only worker that leaves the shared activity queue alone" do
    flow = Wf.define(Remote.step("a"), task_queue: "sdk-q")
    redis = Wf.store.redis
    busy = %({"workflow_id":"elsewhere","step_id":"x","attempt":1})
    redis.rpush(JoobQ::Keys.processing(QUEUE), busy) # a Crystal worker elsewhere is running this one

    Wf.with_engine(flow, activity_workers: 0) do |worker, client|
      worker.conductor_only?.should be_true
      id = client.start("flow")
      job = Remote.take
      RemoteActivities.begin(job, store: Wf.store).should be_true
      RemoteActivities.complete(job, JSON.parse(%("A")), store: Wf.store).should be_true
      client.result(id, 10.seconds).to_json.should eq(%({"a":"A"}))
      redis.lrange(JoobQ::Keys.processing(QUEUE), 0, -1).should eq([busy]) # not moved back onto the queue
      JoobQ.queues[QUEUE]?.should_not be(worker.queue)
    end
  ensure
    Wf.store.redis.del(JoobQ::Keys.processing(QUEUE))
  end

  it "stops and starts a conductor cleanly, and a conductor with a build id registers no build" do
    flow = Wf.define(Remote.step("a"), task_queue: "sdk-q")
    worker = JoobQPro::Workflows::Worker.new(Wf.store, activity_workers: 0, build_id: "conductor-build")
    worker.register(flow)
    worker.start
    worker.started?.should be_true
    worker.stop.should be_true
    worker.start
    id = worker.client.start("flow")
    job = Remote.take
    RemoteActivities.begin(job, store: Wf.store).should be_true
    RemoteActivities.complete(job, JSON.parse(%("A")), store: Wf.store).should be_true
    worker.client.result(id, 10.seconds).to_json.should eq(%({"a":"A"}))
    worker.client.builds.build_ids.flat_map(&.builds).should_not contain("conductor-build")
  ensure
    worker.try(&.stop)
  end
end
