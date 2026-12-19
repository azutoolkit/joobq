require "./engine_support"

include JoobQPro::Workflows

private LIMIT = 2_000

# A store capped at LIMIT bytes per event, with a running engine.
private def with_size_cap(*definitions : Definition, &)
  store = Store.new(max_event_bytes: LIMIT)
  worker = Worker.new(store, scheduler: true)
  definitions.each { |d| worker.register(d) }
  worker.start
  yield worker.client, store
ensure
  worker.try(&.stop)
end

# What a refused write must leave alone: the run's seq and status.
private def snapshot(store : Store, id : String) : {Int64, WorkflowStatus}
  state, seq = store.load(id).not_nil!
  {seq, state.status}
end

private def holder : Definition
  Definition.new("hold", [Step.signal("wait", "never")]).validate!
end

private def keyword_names : Array(String)
  (0...10).map { |i| "kw#{i}" }
end

# Ten keywords of 250 bytes each: every one is valid, the single event that carries them is not.
private def oversized_attributes : Hash(String, String)
  keyword_names.to_h { |name| {name, "k" * 250} }
end

# Runs `block` and returns the EventTooLarge it raises; fails on anything else, or on no raise.
private def refused(&) : EventTooLarge
  begin
    yield
  rescue ex : EventTooLarge
    return ex
  end
  raise "the oversized write was not refused with EventTooLarge"
end

describe "max_event_bytes on the writers that were left uncapped" do
  before_each do
    pending!("Redis not reachable") unless Wf.redis_up?
    Wf.clean
  end

  after_each { Wf.clean if Wf.redis_up? }

  describe "a search attribute upsert over the limit" do
    it "gives the caller EventTooLarge naming the writer, writes nothing and leaves the run alone" do
      with_size_cap(holder) do |client, store|
        keyword_names.each { |name| JoobQPro::Workflows.register_attribute(name, AttributeType::Keyword, store) }
        id = client.start("hold")
        before = snapshot(store, id)
        events = client.history(id, 0_i64, 1000).size

        error = refused { client.upsert_search_attributes(id, oversized_attributes) }
        error.bytes.should be > LIMIT
        error.limit.should eq(LIMIT)
        error.message.to_s.should match(/search attributes/i)

        snapshot(store, id).should eq(before)
        client.history(id, 0_i64, 1000).size.should eq(events)
        client.describe(id).search_attributes.should be_empty
        store.redis.zscore(store.key("attr_dirty"), id).should be_nil

        # the run still takes a write that fits
        client.upsert_search_attributes(id, {"kw0" => "small"}).should be_true
        client.describe(id).search_attributes["kw0"].as_s.should eq("small")
      end
    end

    it "gives an activity's ctx.upsert_search_attributes the same typed error" do
      with_size_cap(holder) do |client, store|
        keyword_names.each { |name| JoobQPro::Workflows.register_attribute(name, AttributeType::Keyword, store) }
        id = client.start("hold")
        before = snapshot(store, id)
        context = ActivityContext.new(id, "wait", 1, nil, nil, nil, store: store)

        refused { context.upsert_search_attributes(oversized_attributes) }.message.to_s.should match(/search attributes/i)
        snapshot(store, id).should eq(before)
      end
    end
  end

  describe "an update whose input is over the limit" do
    it "gives the caller EventTooLarge naming the writer, writes nothing and leaves the run alone" do
      flow = Definition.new("upd", [Step.signal("wait", "never")], updates: {"rename" => UpdateHandler.new}).validate!

      with_size_cap(flow) do |client, store|
        id = client.start("upd")
        before = snapshot(store, id)
        events = client.history(id, 0_i64, 1000).size

        error = refused { client.update(id, "rename", {text: "x" * 4000}, update_id: "u-big", timeout: 5.seconds) }
        error.bytes.should be > LIMIT
        error.limit.should eq(LIMIT)
        error.message.to_s.should match(/update/i)

        snapshot(store, id).should eq(before)
        client.history(id, 0_i64, 1000).size.should eq(events)
        client.update_outcome(id, "u-big").should be_nil
        store.redis.zscore(store.key("attr_dirty"), id).should be_nil

        # the run still takes an update that fits
        client.update(id, "rename", "bob", timeout: 10.seconds).result.to_json.should eq(%("bob"))
      end
    end
  end

  describe "a remote activity failure whose type is over the limit" do
    it "is recorded without re-raising to the gateway, and the run moves on" do
      queue = JoobQPro::Workflows.task_queue_name("sdk-q")
      step = Step.new("a", StepKind::Activity, activity: "flow/a", input: JSON.parse(%({"name":"a"})),
        retry: RetryPolicy.new(max_attempts: 1))
      flow = Wf.define(step, task_queue: "sdk-q")

      with_size_cap(flow) do |client, store|
        id = client.start("flow")
        eventually(5.seconds) { store.redis.llen(JoobQ::Keys.queue(queue)) > 0 }.should be_true
        job = ActivityJob.from_json(store.redis.lpop(JoobQ::Keys.queue(queue)).to_s)
        RemoteActivities.begin(job, store: store).should be_true

        RemoteActivities.fail(job, "T" * 5000, "boom", retryable: false, store: store).should be_true

        failed = client.describe(id).step("a")
        failed.status.should eq(StepStatus::Failed)
        failed.error.not_nil!["type"].as_s.bytesize.should be < LIMIT # cut short, or a typed size failure
        expect_raises(WorkflowFailed) { client.result(id, 10.seconds) }
        client.describe(id).status.should eq(WorkflowStatus::Failed)
        client.describe(id).failure.not_nil!["type"].as_s.should_not eq("engine_error")
      end
    end

    it "is recorded the same way when it is also retryable" do
      queue = JoobQPro::Workflows.task_queue_name("sdk-q")
      step = Step.new("a", StepKind::Activity, activity: "flow/a", input: JSON.parse(%({"name":"a"})),
        retry: RetryPolicy.new(max_attempts: 1))
      flow = Wf.define(step, task_queue: "sdk-q")

      with_size_cap(flow) do |client, store|
        id = client.start("flow")
        eventually(5.seconds) { store.redis.llen(JoobQ::Keys.queue(queue)) > 0 }.should be_true
        job = ActivityJob.from_json(store.redis.lpop(JoobQ::Keys.queue(queue)).to_s)
        RemoteActivities.begin(job, store: store).should be_true

        RemoteActivities.fail(job, "T" * 5000, "boom", store: store).should be_true

        client.describe(id).step("a").status.should eq(StepStatus::Failed)
        expect_raises(WorkflowFailed) { client.result(id, 10.seconds) }
      end
    end
  end

  describe "a start input that fits by itself but not inside its WorkflowStarted event" do
    it "is refused with EventTooLarge before the run exists" do
      with_size_cap(holder) do |client, store|
        input = {text: "x" * (LIMIT - 40)}
        input.to_json.bytesize.should be < LIMIT # the raw input alone is under the limit

        error = refused { client.start("hold", input, id: "near-limit") }
        error.bytes.should be > LIMIT
        error.limit.should eq(LIMIT)
        store.exists?("near-limit").should be_false
        store.redis.zscore(store.key("ready"), "near-limit").should be_nil
      end
    end

    it "leaves no dirty visibility mark when it carries search attributes" do
      with_size_cap(holder) do |client, store|
        JoobQPro::Workflows.register_attribute("kw0", AttributeType::Keyword, store)
        refused { client.start("hold", {text: "x" * LIMIT}, id: "near-limit", search_attributes: {"kw0" => "a"}) }
        store.exists?("near-limit").should be_false
        store.redis.zscore(store.key("attr_dirty"), "near-limit").should be_nil
      end
    end
  end

  describe "a step input assembled from run data that outgrows the limit" do
    it "fails the step with a typed EventTooLarge instead of quarantining the run as engine_error" do
      # Each reference is 700 bytes and fits; the three of them in one StepScheduled do not.
      part = "p" * 700
      assembled = JSON.parse(%({"a":"${input.x}","b":"${input.x}","c":"${input.x}"}))
      step = Step.new("big", StepKind::Activity, activity: "BigInputActivity", input: assembled,
        retry: RetryPolicy.new(max_attempts: 1))
      flow = Wf.define(step)

      with_size_cap(flow) do |client, store|
        id = client.start("flow", {x: part})
        expect_raises(WorkflowFailed) { client.result(id, 10.seconds) }

        state = client.describe(id)
        state.status.should eq(WorkflowStatus::Failed)
        state.failure.not_nil!["type"].as_s.should_not eq("engine_error")
        failed = state.step("big")
        failed.status.should eq(StepStatus::Failed)
        failed.error.not_nil!["type"].as_s.should eq("JoobQPro::Workflows::EventTooLarge")
        Wf::Trace.count("big-input").should eq(0)
        failed.attempt.should eq(1)
        failed.kind.should eq("activity")
        failed.activity.should eq("BigInputActivity")
        client.replay(id).ok?.should be_true
      end
    end

    it "keeps a sibling scheduled in the same decision, replays clean and leaves nothing queued for the failed step" do
      step = big_step("big")
      after = Wf.work("after", ["big"])
      flow = Wf.define(step, Wf.work("sibling"), after)

      with_size_cap(flow) do |client, store|
        id = client.start("flow", {x: PART})
        expect_raises(WorkflowFailed) { client.result(id, 10.seconds) }

        state = client.describe(id)
        state.step("big").error.not_nil!["type"].as_s.should eq("JoobQPro::Workflows::EventTooLarge")
        state.step("big").attempt.should eq(1)
        state.step("big").kind.should eq("activity")
        state.step("after").status.should_not eq(StepStatus::Completed)
        Wf::Trace.count("big-input").should eq(0)

        replayed = client.replay(id)
        replayed.divergence.should be_nil
        replayed.ok?.should be_true
        nothing_left_for(store, id, "big")
      end
    end

    it "replays clean when the oversized step comes after a sibling and opens a scope" do
      flow = Definition.new("scoped", [Wf.work("sibling", scope: "s"), big_step("big", scope: "s")],
        scopes: [Scope.new("s")]).validate!

      with_size_cap(flow) do |client, store|
        id = client.start("scoped", {x: PART})
        expect_raises(WorkflowFailed) { client.result(id, 10.seconds) }

        failed = client.describe(id).step("big")
        failed.status.should eq(StepStatus::Failed)
        failed.error.not_nil!["type"].as_s.should eq("JoobQPro::Workflows::EventTooLarge")
        failed.scope.should eq("s")
        client.replay(id).ok?.should be_true
        nothing_left_for(store, id, "big")
      end
    end

    it "fails a child workflow step whose assembled input outgrows the limit, without starting the child" do
      child = Definition.new("kid_flow", [Wf.work("k")]).validate!
      kid = Step.new("kid", StepKind::ChildWorkflow, workflow: "kid_flow", input: ASSEMBLED)
      parent = Definition.new("parent", [kid, Wf.work("sibling")]).validate!

      with_size_cap(child, parent) do |client, store|
        id = client.start("parent", {x: PART})
        expect_raises(WorkflowFailed) { client.result(id, 10.seconds) }

        state = client.describe(id)
        state.failure.not_nil!["type"].as_s.should_not eq("engine_error")
        failed = state.step("kid")
        failed.status.should eq(StepStatus::Failed)
        failed.kind.should eq("child_workflow")
        failed.attempt.should eq(1)
        failed.error.not_nil!["type"].as_s.should eq("JoobQPro::Workflows::EventTooLarge")
        store.exists?("#{id}/kid/1").should be_false
        client.replay(id).ok?.should be_true
      end
    end

    it "leaves a change with no oversized step to the caller" do
      store = Store.new(max_event_bytes: LIMIT)
      change = Store::Change.new([HistoryEvent.build(EventType::SignalReceived, name: "s", payload: "x" * 4000)])
      store.fail_oversized_steps(change, 1_i64).should be_nil
    end
  end

  describe "ActivityRunner.cut" do
    it "cuts to at most the given bytes, ellipsis included, on a character boundary" do
      cut = ActivityRunner.cut("a" * 600, 512)
      cut.bytesize.should eq(512)
      cut.ends_with?("…").should be_true

      wide = ActivityRunner.cut("é" * 400, 512)
      wide.bytesize.should be <= 512
      wide.valid_encoding?.should be_true
      wide.ends_with?("é…").should be_true

      ActivityRunner.cut("short", 512).should eq("short")
    end
  end
end

# Each reference is 700 bytes and fits; the three of them in one event do not.
private PART      = "p" * 700
private ASSEMBLED = JSON.parse(%({"a":"${input.x}","b":"${input.x}","c":"${input.x}"}))

private def big_step(id : String, scope : String? = nil) : Step
  Step.new(id, StepKind::Activity, activity: "BigInputActivity", input: ASSEMBLED,
    retry: RetryPolicy.new(max_attempts: 1), scope: scope)
end

# The failed step's attempt left nothing to dispatch and no deadline.
private def nothing_left_for(store : Store, id : String, step_id : String) : Nil
  store.redis.lrange(JoobQ::Keys.queue(QUEUE), 0, -1).map(&.to_s).none? { |job| job.includes?(%("step_id":"#{step_id}")) }.should be_true
  DeadlineKind.values.each do |kind|
    store.redis.zscore(store.key("deadlines"), store.deadline_member(id, step_id, 1, kind)).should be_nil
  end
end

class BigInputActivity
  def perform(input : JSON::Any, ctx : JoobQPro::Workflows::ActivityContext) : String
    Wf::Trace.add("big-input")
    "ran"
  end
end

JoobQPro::Workflows.register_activity(BigInputActivity)
